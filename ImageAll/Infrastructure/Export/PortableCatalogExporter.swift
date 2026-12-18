import AppKit
import CryptoKit
import Foundation
import GRDB

protocol PortableExportDestinationPicking: Sendable {
    @MainActor func chooseParentDirectory() -> URL?
}

struct AppKitPortableExportDestinationPicker: PortableExportDestinationPicking {
    var title = "导出用户数据"
    var message = "导出未加密，会包含标签、相对路径和 Photos 标识符。请选择可信位置。"
    var canCreateDirectories = true

    @MainActor
    func chooseParentDirectory() -> URL? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.message = message
        panel.prompt = "导出到此处"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = canCreateDirectories
        panel.resolvesAliases = false
        panel.treatsFilePackagesAsDirectories = false
        return panel.runModal() == .OK ? panel.url : nil
    }
}

enum PortableExportBundleNamer {
    static func bundleName(createdAtMs: Int64) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss'Z'"
        let date = Date(timeIntervalSince1970: Double(createdAtMs) / 1_000)
        return "ImageAll-Export-\(formatter.string(from: date))"
    }
}

enum PortableCatalogExportError: Error, Equatable, Sendable {
    case invalidRequest
    case destinationCollision
    case destinationOverlapsSource
    case destinationIsolationIndeterminate
    case databaseReadFailed
    case writeFailed
    case validationFailed
    case publicationFailed
}

struct PortableExportSourceIsolationValidator: Sendable {
    let sourceRepository: GRDBFolderSourceAuthorizationRepository
    let bookmarkPort: any SecurityScopedBookmarkPort
    let relationshipChecker: any FolderRootRelationshipChecking

    func validate(parentDirectoryURL: URL, includeManagedPhoneSources: Bool = true) throws {
        let didAccessDestination = parentDirectoryURL.startAccessingSecurityScopedResource()
        defer {
            if didAccessDestination {
                parentDirectoryURL.stopAccessingSecurityScopedResource()
            }
        }
        let sources: [StoredFolderSourceRecord]
        do {
            sources = try sourceRepository.fetchAllFolderSources(includeManagedPhoneSources: includeManagedPhoneSources)
        } catch {
            throw PortableCatalogExportError.destinationIsolationIndeterminate
        }

        for source in sources {
            let sourceURL: URL
            do {
                sourceURL = try bookmarkPort.resolveBookmark(source.bookmark).url
            } catch {
                throw PortableCatalogExportError.destinationIsolationIndeterminate
            }
            guard bookmarkPort.startAccessing(sourceURL) else {
                throw PortableCatalogExportError.destinationIsolationIndeterminate
            }
            defer { bookmarkPort.stopAccessing(sourceURL) }

            switch relationshipChecker.relationship(
                between: parentDirectoryURL,
                and: sourceURL
            ) {
            case .same, .existingAncestor, .newAncestor:
                throw PortableCatalogExportError.destinationOverlapsSource
            case .disjoint:
                continue
            case .indeterminate:
                throw PortableCatalogExportError.destinationIsolationIndeterminate
            }
        }
    }
}

struct PortableCatalogExportRequest: Equatable, Sendable {
    let parentDirectoryURL: URL
    let bundleName: String
    let createdAtMs: Int64
    let appVersion: String
}

struct PortableCatalogExportResult: Equatable, Sendable {
    let bundleURL: URL
    let totalRecordCount: Int
}

struct PortableExportManifestFile: Codable, Equatable, Sendable {
    let filename: String
    let recordCount: Int
    let byteCount: Int64
    let sha256: String

    enum CodingKeys: String, CodingKey {
        case filename
        case recordCount = "record_count"
        case byteCount = "byte_count"
        case sha256
    }
}

struct PortableExportManifest: Codable, Equatable, Sendable {
    let format: String
    let formatVersion: Int
    let createdAtMs: Int64
    let appVersion: String
    let appliedMigrations: [String]
    let files: [PortableExportManifestFile]

    enum CodingKeys: String, CodingKey {
        case format
        case formatVersion = "format_version"
        case createdAtMs = "created_at_ms"
        case appVersion = "app_version"
        case appliedMigrations = "applied_migrations"
        case files
    }
}

protocol PortableExportFaultInjecting: Sendable {
    func beforeWritingFile(filename: String) throws
    func beforePublication() throws
}

extension PortableExportFaultInjecting {
    func beforeWritingFile(filename _: String) throws {}
}

struct NoPortableExportFaultInjector: PortableExportFaultInjecting {
    func beforePublication() throws {}
}

struct PortableCatalogExporter: Sendable {
    static let currentFormatVersion = 3
    private static let bufferSize = 65_536

    let database: CatalogDatabase

    func export(
        _ request: PortableCatalogExportRequest,
        faultInjector: any PortableExportFaultInjecting = NoPortableExportFaultInjector()
    ) throws -> PortableCatalogExportResult {
        try validate(request)

        let fileManager = FileManager.default
        let finalURL = request.parentDirectoryURL
            .appendingPathComponent(request.bundleName, isDirectory: true)
        let tempURL = request.parentDirectoryURL.appendingPathComponent(
            ".\(request.bundleName).tmp-\(UUID().uuidString.lowercased())",
            isDirectory: true
        )
        guard !fileManager.fileExists(atPath: finalURL.path),
              !fileManager.fileExists(atPath: tempURL.path)
        else {
            throw PortableCatalogExportError.destinationCollision
        }

        let didAccessSecurityScope = request.parentDirectoryURL.startAccessingSecurityScopedResource()
        defer {
            if didAccessSecurityScope {
                request.parentDirectoryURL.stopAccessingSecurityScopedResource()
            }
        }

        do {
            do {
                try fileManager.createDirectory(at: tempURL, withIntermediateDirectories: false)
            } catch {
                throw PortableCatalogExportError.writeFailed
            }

            let specs = PortableExportFileSpec.all.sorted { $0.filename < $1.filename }
            var manifestFiles: [PortableExportManifestFile] = []
            var appliedMigrations: [String] = []
            do {
                try database.pool.read { db in
                    appliedMigrations = try CatalogDatabase.readAppliedMigrationIDs(from: db)
                    let useSQLiteEncoding = PortableExportFileSpec.sqliteEncodingMatchesFoundation(in: db)
                    for spec in specs {
                        do {
                            try faultInjector.beforeWritingFile(filename: spec.filename)
                        } catch {
                            throw PortableCatalogExportError.writeFailed
                        }
                        manifestFiles.append(try write(spec, from: db, to: tempURL, useSQLiteEncoding: useSQLiteEncoding))
                    }
                }
            } catch let error as PortableCatalogExportError {
                throw error
            } catch {
                throw PortableCatalogExportError.databaseReadFailed
            }

            for file in manifestFiles {
                try validateWrittenFile(file, in: tempURL)
            }

            let manifest = PortableExportManifest(
                format: "imageall-portable-export",
                formatVersion: Self.currentFormatVersion,
                createdAtMs: request.createdAtMs,
                appVersion: request.appVersion,
                appliedMigrations: appliedMigrations,
                files: manifestFiles
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let manifestData: Data
            do {
                manifestData = try encoder.encode(manifest)
                try manifestData.write(
                    to: tempURL.appendingPathComponent("manifest.json"),
                    options: .atomic
                )
            } catch {
                throw PortableCatalogExportError.writeFailed
            }

            let decoded: PortableExportManifest
            do {
                decoded = try JSONDecoder().decode(
                    PortableExportManifest.self,
                    from: Data(contentsOf: tempURL.appendingPathComponent("manifest.json"))
                )
            } catch {
                throw PortableCatalogExportError.validationFailed
            }
            guard decoded == manifest,
                  decoded.files.map(\.filename) == specs.map(\.filename)
            else {
                throw PortableCatalogExportError.validationFailed
            }

            do {
                try faultInjector.beforePublication()
            } catch {
                throw PortableCatalogExportError.publicationFailed
            }
            do {
                try fileManager.moveItem(at: tempURL, to: finalURL)
            } catch {
                throw PortableCatalogExportError.publicationFailed
            }

            return PortableCatalogExportResult(
                bundleURL: finalURL,
                totalRecordCount: manifestFiles.reduce(0) { $0 + $1.recordCount }
            )
        } catch let error as PortableCatalogExportError {
            if fileManager.fileExists(atPath: tempURL.path) {
                try? fileManager.removeItem(at: tempURL)
            }
            throw error
        } catch {
            if fileManager.fileExists(atPath: tempURL.path) {
                try? fileManager.removeItem(at: tempURL)
            }
            throw PortableCatalogExportError.writeFailed
        }
    }
}

private extension PortableCatalogExporter {
    func validate(_ request: PortableCatalogExportRequest) throws {
        guard request.createdAtMs >= 0,
              !request.appVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              request.bundleName.hasPrefix("ImageAll-Export-"),
              !request.bundleName.contains("/"),
              !request.bundleName.contains("\\"),
              !request.bundleName.contains("\0"),
              request.bundleName != ".",
              request.bundleName != ".."
        else {
            throw PortableCatalogExportError.invalidRequest
        }

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: request.parentDirectoryURL.path,
            isDirectory: &isDirectory
        ), isDirectory.boolValue else {
            throw PortableCatalogExportError.invalidRequest
        }
    }

    func write(
        _ spec: PortableExportFileSpec, from db: Database, to directoryURL: URL, useSQLiteEncoding: Bool
    ) throws -> PortableExportManifestFile {
        let fileURL = directoryURL.appendingPathComponent(spec.filename)
        guard FileManager.default.createFile(atPath: fileURL.path, contents: nil) else {
            throw PortableCatalogExportError.writeFailed
        }

        let handle: FileHandle
        do {
            handle = try FileHandle(forWritingTo: fileURL)
        } catch {
            throw PortableCatalogExportError.writeFailed
        }

        var recordCount = 0
        var byteCount: Int64 = 0
        var hasher = SHA256()
        func emit(_ data: Data) throws {
            guard byteCount <= Int64.max - Int64(data.count) else {
                throw PortableCatalogExportError.validationFailed
            }
            try autoreleasepool { try handle.write(contentsOf: data) }
            hasher.update(data: data)
            byteCount += Int64(data.count)
        }

        do {
            var buffer = Data(capacity: Self.bufferSize)
            let lineBreak = Data([0x0a])
            let encodedRowSQL = useSQLiteEncoding ? spec.encodedRowSQL : nil
            let cursor = try Row.fetchCursor(db, sql: encodedRowSQL ?? spec.sql)
            while let row = try cursor.next() {
                let data = try autoreleasepool {
                    if encodedRowSQL != nil, let encoded: Data = row[spec.fields.count],
                       String(data: encoded, encoding: .utf8) != nil {
                        return encoded
                    }
                    let object = try spec.jsonObject(from: row)
                    guard JSONSerialization.isValidJSONObject(object) else {
                        throw PortableCatalogExportError.validationFailed
                    }
                    return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
                }
                if data.count >= Self.bufferSize - buffer.count, !buffer.isEmpty {
                    try emit(buffer)
                    buffer.removeAll(keepingCapacity: true)
                }
                if data.count >= Self.bufferSize {
                    try emit(data)
                    try emit(lineBreak)
                } else {
                    buffer.append(data)
                    buffer.append(0x0a)
                }
                recordCount += 1
            }
            if !buffer.isEmpty {
                try emit(buffer)
            }
            try handle.synchronize()
            try handle.close()
            return PortableExportManifestFile(filename: spec.filename, recordCount: recordCount,
                byteCount: byteCount, sha256: hasher.finalize().map { String(format: "%02x", $0) }.joined())
        } catch let error as PortableCatalogExportError {
            try? handle.close()
            throw error
        } catch {
            try? handle.close()
            throw PortableCatalogExportError.writeFailed
        }
    }

    func validateWrittenFile(_ file: PortableExportManifestFile, in directoryURL: URL) throws {
        let url = directoryURL.appendingPathComponent(file.filename)
        // The encoder supplies one JSON object per record. A second read proves the
        // complete file, including every delimiter, matches the bytes we emitted.
        do {
            guard try CatalogSnapshotHashing.fileSize(of: url) == file.byteCount,
                  try CatalogSnapshotHashing.sha256Hex(of: url) == file.sha256 else {
                throw PortableCatalogExportError.validationFailed
            }
        } catch {
            throw PortableCatalogExportError.validationFailed
        }
    }
}

enum PortableExportHashing {
    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private struct PortableExportFileSpec {
    enum FieldKind {
        case requiredString
        case optionalString
        case requiredInteger
        case optionalInteger
        case requiredNumber
        case requiredJSONObject
    }

    struct Field {
        let name: String
        let kind: FieldKind

        var sqliteTypeCheck: String? {
            // Bound SQLite's temporary JSON string even when a catalog contains oversized text.
            let text = "(typeof(\(name)) = 'text' AND length(CAST(\(name) AS BLOB)) <= 65536 AND instr(\(name), char(0)) = 0)"
            let integer = "typeof(\(name)) = 'integer'"
            switch kind {
            case .requiredString: return text
            case .optionalString: return "(\(name) IS NULL OR \(text))"
            case .requiredInteger: return integer
            case .optionalInteger: return "(\(name) IS NULL OR \(integer))"
            case .requiredNumber, .requiredJSONObject: return nil
            }
        }
    }

    let filename: String
    let sql: String
    let fields: [Field]
    let encodedRowSQL: String?

    init(filename: String, sql: String, fields: [Field]) {
        self.filename = filename
        self.sql = sql
        self.fields = fields
        encodedRowSQL = nil
    }

    init(filename: String, from relation: String, orderBy: String, fields: [Field]) {
        self.filename = filename
        self.fields = fields
        let columns = fields.map(\.name).joined(separator: ", ")
        let source = "FROM \(relation) ORDER BY \(orderBy)"
        sql = "SELECT \(columns) \(source)"

        let checks = fields.compactMap(\.sqliteTypeCheck)
        let names = fields.map(\.name).sorted()
        let keysAndNulls = names.map { "\"\($0)\":null" }.joined(separator: ",")
        let emptyRecord = Dictionary(uniqueKeysWithValues: names.map { ($0, NSNull()) })
        guard checks.count == fields.count,
              let encodedKeys = try? JSONSerialization.data(withJSONObject: emptyRecord, options: [.sortedKeys]),
              encodedKeys == Data("{\(keysAndNulls)}".utf8)
        else {
            encodedRowSQL = nil
            return
        }

        // Keep SQLite's row order explicit. NULL selects the original encoder
        // for legacy type coercions and text that GRDB truncates at a NUL.
        let arguments = names.map { "'\($0)', \($0)" }.joined(separator: ", ")
        let condition = checks.joined(separator: " AND ")
        encodedRowSQL = "SELECT \(columns), CASE WHEN \(condition) THEN \(Self.sqliteJSON(arguments)) END \(source)"
    }

    private static func sqliteJSON(_ arguments: String) -> String {
        "CAST(replace(json_object(\(arguments)), '/', char(92) || '/') AS BLOB)"
    }

    static func sqliteEncodingMatchesFoundation(in db: Database) -> Bool {
        let controls = String(String.UnicodeScalarView((1...31).compactMap(Unicode.Scalar.init)))
        let value = controls + "/\\\"\u{2028}\u{2029}照片📷"
        let expected: [String: Any] = ["maximum": Int64.max, "minimum": Int64.min, "missing": NSNull(), "text": value]
        guard let foundation = try? JSONSerialization.data(withJSONObject: expected, options: [.sortedKeys]),
              let sqlite = try? Data.fetchOne(
                db, sql: "SELECT \(sqliteJSON("'maximum', ?, 'minimum', ?, 'missing', NULL, 'text', ?"))",
                arguments: [Int64.max, Int64.min, value]
              ) else { return false }
        return sqlite == foundation
    }

    func jsonObject(from row: Row) throws -> [String: Any] {
        var object: [String: Any] = [:]
        for field in fields {
            switch field.kind {
            case .requiredString:
                guard let value: String = row[field.name] else {
                    throw PortableCatalogExportError.validationFailed
                }
                object[field.name] = value
            case .optionalString:
                let value: String? = row[field.name]
                object[field.name] = value ?? NSNull()
            case .requiredInteger:
                guard let value: Int64 = row[field.name] else {
                    throw PortableCatalogExportError.validationFailed
                }
                object[field.name] = value
            case .optionalInteger:
                let value: Int64? = row[field.name]
                object[field.name] = value ?? NSNull()
            case .requiredNumber:
                guard let value: Double = row[field.name] else {
                    throw PortableCatalogExportError.validationFailed
                }
                object[field.name] = value
            case .requiredJSONObject:
                guard let value: String = row[field.name] else {
                    throw PortableCatalogExportError.validationFailed
                }
                object[field.name] = try PortableExportJSONSanitizer.sanitizedObject(
                    encoded: value
                )
            }
        }
        return object
    }

    private static func strings(_ names: String...) -> [Field] {
        names.map { Field(name: $0, kind: .requiredString) }
    }

    private static func integers(_ names: String...) -> [Field] {
        names.map { Field(name: $0, kind: .requiredInteger) }
    }

    static let all: [PortableExportFileSpec] = [
        PortableExportFileSpec(
            filename: "sources.jsonl",
            from: "source", orderBy: "id",
            fields: strings("id", "kind", "display_name", "state")
                + integers("created_at_ms", "updated_at_ms")
        ),
        PortableExportFileSpec(
            filename: "assets.jsonl",
            from: "asset", orderBy: "id",
            fields: strings("id", "source_id", "locator_kind")
                + [Field(name: "relative_path", kind: .optionalString)]
                + [Field(name: "photos_local_identifier", kind: .optionalString)]
                + strings("locator_state")
                + [Field(name: "file_name", kind: .optionalString)]
                + strings("media_kind", "media_type")
                + [Field(name: "width", kind: .optionalInteger)]
                + [Field(name: "height", kind: .optionalInteger)]
                + [Field(name: "duration_ms", kind: .optionalInteger)]
                + [Field(name: "media_created_at_ms", kind: .optionalInteger)]
                + [Field(name: "media_modified_at_ms", kind: .optionalInteger)]
                + [Field(name: "file_modified_at_ms", kind: .optionalInteger)]
                + integers("content_revision")
                + strings("availability")
                + integers("record_created_at_ms", "record_updated_at_ms")
        ),
        PortableExportFileSpec(
            filename: "file_fingerprints.jsonl",
            from: """
                (SELECT asset_id, size_bytes, modified_at_ns,
                        CASE WHEN sha256 IS NULL THEN NULL ELSE lower(hex(sha256)) END AS sha256
                 FROM file_fingerprint)
                """,
            orderBy: "asset_id",
            fields: strings("asset_id")
                + integers("size_bytes", "modified_at_ns")
                + [Field(name: "sha256", kind: .optionalString)]
        ),
        PortableExportFileSpec(
            filename: "tags.jsonl",
            from: """
                (SELECT tag.id, tag.name, tag.normalized_name,
                        CASE WHEN binding.tag_id IS NULL THEN 'personal' ELSE 'standard' END AS kind,
                        tag.group_id, tag.state, tag.created_at_ms, tag.updated_at_ms
                 FROM tag LEFT JOIN standard_tag_binding AS binding ON binding.tag_id = tag.id)
                """,
            orderBy: "id",
            fields: strings("id", "name", "normalized_name", "kind")
                + [Field(name: "group_id", kind: .optionalString)]
                + strings("state")
                + integers("created_at_ms", "updated_at_ms")
        ),
        PortableExportFileSpec(
            filename: "tag_groups.jsonl",
            from: "tag_group", orderBy: "sort_order, id",
            fields: strings("id", "name")
                + integers("sort_order", "is_system", "created_at_ms", "updated_at_ms")
        ),
        PortableExportFileSpec(
            filename: "standard_tag_bindings.jsonl",
            from: "standard_tag_binding", orderBy: "tag_id",
            fields: strings("tag_id", "ontology_id", "ontology_revision", "concept_id")
        ),
        PortableExportFileSpec(
            filename: "decisions.jsonl",
            from: "asset_tag_decision", orderBy: "asset_id, tag_id",
            fields: strings("asset_id", "tag_id", "decision") + integers("updated_at_ms")
        ),
        PortableExportFileSpec(
            filename: "favorites.jsonl",
            from: "asset_favorite_state", orderBy: "asset_id",
            fields: strings("asset_id")
                + integers("desired_value")
                + [Field(name: "photos_observed_value", kind: .optionalInteger)]
                + strings("sync_status")
                + integers("intent_revision", "requested_at_ms")
                + [Field(name: "photos_observed_modified_at_ms", kind: .optionalInteger)]
                + [Field(name: "last_error_code", kind: .optionalString)]
                + integers("updated_at_ms")
        ),
        PortableExportFileSpec(
            filename: "tag_models.jsonl",
            from: "tag_model", orderBy: "media_kind, tag_id",
            fields: strings("media_kind", "tag_id")
                + integers("current_revision", "updated_at_ms")
        ),
        PortableExportFileSpec(
            filename: "model_revisions.jsonl",
            sql: """
                SELECT media_kind, tag_id, revision, provider, request_revision, preprocessing_revision,
                       threshold, positive_count, negative_count, neighbor_count,
                       sample_budget_per_role, created_at_ms
                FROM tag_model_revision ORDER BY media_kind, tag_id, revision
                """,
            fields: strings("media_kind", "tag_id")
                + integers("revision")
                + strings("provider")
                + integers("request_revision", "preprocessing_revision")
                + [Field(name: "threshold", kind: .requiredNumber)]
                + integers(
                    "positive_count", "negative_count", "neighbor_count",
                    "sample_budget_per_role", "created_at_ms"
                )
        ),
        PortableExportFileSpec(
            filename: "model_samples.jsonl",
            from: "tag_model_sample", orderBy: "media_kind, tag_id, model_revision, role, rank, asset_id",
            fields: strings("media_kind", "tag_id")
                + integers("model_revision")
                + strings("asset_id")
                + integers("content_revision")
                + strings("role")
                + integers("rank")
                + strings("provider")
                + integers("request_revision", "preprocessing_revision")
        ),
        PortableExportFileSpec(
            filename: "suggestion_threshold_defaults.jsonl",
            sql: """
                SELECT method, min_score, updated_at_ms
                FROM suggestion_score_threshold_default ORDER BY method
                """,
            fields: strings("method")
                + [Field(name: "min_score", kind: .requiredNumber)]
                + integers("updated_at_ms")
        ),
        PortableExportFileSpec(
            filename: "suggestion_threshold_overrides.jsonl",
            sql: """
                SELECT tag_id, method, min_score, updated_at_ms
                FROM suggestion_score_threshold_override ORDER BY tag_id, method
                """,
            fields: strings("tag_id", "method")
                + [Field(name: "min_score", kind: .requiredNumber)]
                + integers("updated_at_ms")
        ),
        PortableExportFileSpec(
            filename: "personal_models.jsonl",
            from: "personal_suggestion_model", orderBy: "media_kind, method, tag_id",
            fields: strings(
                "media_kind", "method", "tag_id", "catalog_scope_id", "bundle_id",
                "bundle_revision", "provider", "model_id", "model_revision",
                "preprocessing_revision"
            )
                + integers("element_count")
                + strings("label_vocabulary_revision", "weights_sha256", "policy_revision")
                + integers("activated_at_ms")
                + [Field(name: "published_run_id", kind: .optionalString)]
        ),
        PortableExportFileSpec(
            filename: "training_runs.jsonl",
            sql: """
                SELECT id, media_kind, method, state, created_at_ms, started_at_ms,
                       finished_at_ms, catalog_scope_id, tag_id, sample_manifest_sha256,
                       sample_summary_json AS sample_summary,
                       config_json AS config, metrics_json AS metrics,
                       artifact_kind, artifact_sha256,
                       result_summary_json AS result_summary, error_code
                FROM training_run ORDER BY created_at_ms, id
                """,
            fields: strings("id", "media_kind", "method", "state")
                + integers("created_at_ms")
                + [Field(name: "started_at_ms", kind: .optionalInteger)]
                + [Field(name: "finished_at_ms", kind: .optionalInteger)]
                + strings("catalog_scope_id")
                + [Field(name: "tag_id", kind: .optionalString)]
                + [Field(name: "sample_manifest_sha256", kind: .optionalString)]
                + [Field(name: "sample_summary", kind: .requiredJSONObject)]
                + [Field(name: "config", kind: .requiredJSONObject)]
                + [Field(name: "metrics", kind: .requiredJSONObject)]
                + [Field(name: "artifact_kind", kind: .optionalString)]
                + [Field(name: "artifact_sha256", kind: .optionalString)]
                + [Field(name: "result_summary", kind: .requiredJSONObject)]
                + [Field(name: "error_code", kind: .optionalString)]
        ),
        PortableExportFileSpec(
            filename: "training_run_samples.jsonl",
            from: "training_run_sample", orderBy: "training_run_id, tag_id, role, rank, asset_id, content_revision",
            fields: strings("training_run_id", "tag_id", "asset_id")
                + integers("content_revision")
                + strings("role")
                + integers("rank")
        ),
    ]
}

private enum PortableExportJSONSanitizer {
    private static let sensitiveKeyFragments = [
        "authorization", "bookmark", "credential", "password", "path", "secret", "token",
    ]

    static func sanitizedObject(encoded: String) throws -> Any {
        let value: Any
        do {
            value = try JSONSerialization.jsonObject(with: Data(encoded.utf8))
        } catch {
            throw PortableCatalogExportError.validationFailed
        }
        guard value is [String: Any] else {
            throw PortableCatalogExportError.validationFailed
        }
        return sanitize(value)
    }

    private static func sanitize(_ value: Any) -> Any {
        if let dictionary = value as? [String: Any] {
            return dictionary.reduce(into: [String: Any]()) { result, entry in
                let normalizedKey = entry.key.lowercased()
                guard !sensitiveKeyFragments.contains(where: normalizedKey.contains) else {
                    return
                }
                result[entry.key] = sanitize(entry.value)
            }
        }
        if let array = value as? [Any] {
            return array.map(sanitize)
        }
        if let string = value as? String, isAbsolutePathLike(string) {
            return "[redacted]"
        }
        return value
    }

    private static func isAbsolutePathLike(_ value: String) -> Bool {
        if value.hasPrefix("/") || value.hasPrefix("~/") || value.hasPrefix("file://") {
            return true
        }
        let scalars = Array(value.unicodeScalars)
        return scalars.count >= 3
            && CharacterSet.letters.contains(scalars[0])
            && scalars[1] == ":"
            && (scalars[2] == "\\" || scalars[2] == "/")
    }
}
