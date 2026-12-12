import Foundation
import GRDB

struct DerivedImageCacheLookupContext: Equatable, Sendable {
    let assetID: UUID
    let contentRevision: Int
    let locatorKind: String
    let locatorState: String
    let availability: String
    let sourceKind: String
    let sourceState: String
}

struct DerivedImageCacheLoadSnapshot: Equatable, Sendable {
    let lookup: DerivedImageCacheLookupContext
    let entry: DerivedImageCacheEntryRow?
}

struct DerivedImageCacheGenerationSnapshot: Equatable, Sendable {
    let context: DerivedImageAssetGenerationContext
    let entries: [DerivedImageCacheEntryRow]

    func entry(for variant: DerivedImageVariant) -> DerivedImageCacheEntryRow? {
        entries.first { $0.variant == variant }
    }
}

struct GRDBDerivedImageCacheRepository: Sendable {
    let database: CatalogDatabase
    let faultInjector: any DerivedImageRepositoryFaultInjecting

    init(
        database: CatalogDatabase,
        faultInjector: any DerivedImageRepositoryFaultInjecting = NoDerivedImageRepositoryFaultInjector()
    ) {
        self.database = database
        self.faultInjector = faultInjector
    }

    func assetExists(assetID: UUID) throws -> Bool {
        try database.pool.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM asset WHERE id = ?",
                arguments: [assetID.uuidString.lowercased()]
            ) == 1
        }
    }

    func fetchCacheLookupContext(assetID: UUID) throws -> DerivedImageCacheLookupContext? {
        try database.pool.read { db in
            try fetchCacheLookupContext(db: db, assetID: assetID)
        }
    }

    func fetchGenerationContext(assetID: UUID) throws -> DerivedImageAssetGenerationContext? {
        try database.pool.read { db in
            try fetchGenerationContext(db: db, assetID: assetID)
        }
    }

    /// One stable read snapshot for the cache hot path. It replaces separate
    /// asset-existence, lookup-context, target-entry and donor-entry reads while
    /// retaining final publish revalidation for source changes.
    func fetchLoadSnapshot(
        assetID: UUID,
        representationVersion: Int,
        variant: DerivedImageVariant
    ) throws -> DerivedImageCacheLoadSnapshot? {
        try database.pool.read { db in
            let request = SQLRequest<Row>(
                sql: """
                SELECT
                    a.id AS asset_id,
                    a.content_revision,
                    a.availability,
                    a.locator_state,
                    a.locator_kind,
                    s.state AS source_state,
                    s.kind AS source_kind,
                    e.id AS entry_id,
                    e.asset_id AS entry_asset_id,
                    e.content_revision AS entry_content_revision,
                    e.representation_version AS entry_representation_version,
                    e.variant AS entry_variant,
                    e.storage_format AS entry_storage_format,
                    e.pixel_width AS entry_pixel_width,
                    e.pixel_height AS entry_pixel_height,
                    e.byte_size AS entry_byte_size,
                    e.encoded_sha256 AS entry_encoded_sha256,
                    e.created_at_ms AS entry_created_at_ms,
                    e.last_accessed_at_ms AS entry_last_accessed_at_ms
                FROM asset a
                JOIN source s ON s.id = a.source_id
                LEFT JOIN derived_image_cache_entry e
                  ON e.asset_id = a.id
                 AND e.content_revision = a.content_revision
                 AND e.representation_version = ?
                 AND e.variant = ?
                WHERE a.id = ?
                """,
                arguments: [
                    representationVersion,
                    variant.rawValue,
                    assetID.uuidString.lowercased(),
                ],
                cached: true
            )
            guard let row = try request.fetchOne(db) else {
                return nil
            }
            return DerivedImageCacheLoadSnapshot(
                lookup: mapLookupContext(row),
                entry: try mapLoadEntry(row)
            )
        }
    }

    /// Loaded only after a target cache miss. It batches generation facts and
    /// all current donor variants so cold work does not regress to per-variant
    /// queries while keeping the warm-hit row intentionally small.
    func fetchGenerationSnapshot(
        assetID: UUID,
        representationVersion: Int
    ) throws -> DerivedImageCacheGenerationSnapshot? {
        try database.pool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT
                    a.id AS asset_id,
                    a.source_id,
                    a.content_revision,
                    a.relative_path,
                    a.file_name,
                    EXISTS(SELECT 1 FROM phone_library_asset p WHERE p.asset_id = a.id) AS is_phone_archive,
                    a.media_kind,
                    a.media_type,
                    a.duration_ms,
                    a.availability,
                    a.locator_state,
                    a.locator_kind,
                    s.state AS source_state,
                    s.kind AS source_kind,
                    f.size_bytes,
                    f.modified_at_ns,
                    f.resource_id,
                    e.id AS entry_id,
                    e.asset_id AS entry_asset_id,
                    e.content_revision AS entry_content_revision,
                    e.representation_version AS entry_representation_version,
                    e.variant AS entry_variant,
                    e.storage_format AS entry_storage_format,
                    e.pixel_width AS entry_pixel_width,
                    e.pixel_height AS entry_pixel_height,
                    e.byte_size AS entry_byte_size,
                    e.encoded_sha256 AS entry_encoded_sha256,
                    e.created_at_ms AS entry_created_at_ms,
                    e.last_accessed_at_ms AS entry_last_accessed_at_ms
                FROM asset a
                JOIN source s ON s.id = a.source_id
                LEFT JOIN file_fingerprint f ON f.asset_id = a.id
                LEFT JOIN derived_image_cache_entry e
                  ON e.asset_id = a.id
                 AND e.content_revision = a.content_revision
                 AND e.representation_version = ?
                WHERE a.id = ?
                ORDER BY e.variant ASC
                """,
                arguments: [
                    representationVersion,
                    assetID.uuidString.lowercased(),
                ]
            )
            guard let first = rows.first,
                  let context = mapGenerationContext(first)
            else {
                return nil
            }
            return DerivedImageCacheGenerationSnapshot(
                context: context,
                entries: try rows.compactMap { try mapLoadEntry($0) }
            )
        }
    }

    func fetchRecycledFileThumbnailGenerationContext(
        assetID: UUID
    ) throws -> RecycledFileThumbnailGenerationContext? {
        try database.pool.read { db in
            try fetchRecycledFileThumbnailGenerationContext(db: db, assetID: assetID)
        }
    }

    func fetchEntry(
        assetID: UUID,
        contentRevision: Int,
        representationVersion: Int,
        variant: DerivedImageVariant
    ) throws -> DerivedImageCacheEntryRow? {
        try database.pool.read { db in
            try fetchEntry(
                db: db,
                assetID: assetID,
                contentRevision: contentRevision,
                representationVersion: representationVersion,
                variant: variant
            )
        }
    }

    func fetchLatestRecycledPhotosEntry(
        assetID: UUID,
        representationVersion: Int,
        variant: DerivedImageVariant
    ) throws -> DerivedImageCacheEntryRow? {
        try database.pool.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: """
                SELECT e.*
                FROM derived_image_cache_entry e
                WHERE e.asset_id = ?
                  AND e.representation_version = ?
                  AND e.variant = ?
                  AND EXISTS (
                      SELECT 1
                      FROM recycle_entry r
                      WHERE r.asset_id = e.asset_id
                        AND r.source_kind = 'photos'
                        AND r.state = 'recycled'
                  )
                ORDER BY e.content_revision DESC, e.created_at_ms DESC, e.id ASC
                LIMIT 1
                """,
                arguments: [
                    assetID.uuidString.lowercased(),
                    representationVersion,
                    variant.rawValue,
                ]
            ) else {
                return nil
            }
            return try mapEntry(row)
        }
    }

    func fetchEntry(db: Database, assetID: UUID, contentRevision: Int, representationVersion: Int, variant: DerivedImageVariant) throws -> DerivedImageCacheEntryRow? {
        guard let row = try Row.fetchOne(
            db,
            sql: """
            SELECT *
            FROM derived_image_cache_entry
            WHERE asset_id = ?
                AND content_revision = ?
                AND representation_version = ?
                AND variant = ?
            """,
            arguments: [
                assetID.uuidString.lowercased(),
                contentRevision,
                representationVersion,
                variant.rawValue,
            ]
        ) else {
            return nil
        }
        return try mapEntry(row)
    }

    func publishedByteTotal() throws -> UInt64 {
        try database.pool.read { db in
            let total: Int64? = try Int64.fetchOne(
                db,
                sql: "SELECT COALESCE(SUM(byte_size), 0) FROM derived_image_cache_entry"
            )
            guard let total, total >= 0 else { return 0 }
            return UInt64(total)
        }
    }

    func registeredUsage() throws -> DerivedImageCacheUsage {
        try database.pool.read { db in
            // Sum each 16-bit remainder separately from the upper bits so
            // valid UInt64 totals can exceed SQLite's signed SUM range.
            guard let usage = try Row.fetchOne(
                db,
                sql: """
                SELECT COUNT(*) AS entry_count,
                       COALESCE(MIN(byte_size), 0) AS minimum_size,
                       COALESCE(SUM(byte_size >> 16), 0) AS upper_sum,
                       COALESCE(SUM(byte_size & 65535), 0) AS remainder_sum
                FROM derived_image_cache_entry
                """
            ) else {
                throw DerivedImageError.derivedCachePersistenceFailed
            }
            let minimumSize: Int64 = usage["minimum_size"]
            let upperSum: Int64 = usage["upper_sum"]
            let remainderSum: Int64 = usage["remainder_sum"]
            guard minimumSize >= 0, upperSum >= 0, remainderSum >= 0,
                  UInt64(upperSum) <= UInt64.max >> 16,
                  let registeredBytes = DerivedImageQuotaPolicy.adding(
                      UInt64(upperSum) << 16,
                      UInt64(remainderSum)
                  )
            else {
                throw DerivedImageError.derivedCachePersistenceFailed
            }

            return DerivedImageCacheUsage(
                entryCount: usage["entry_count"],
                registeredBytes: registeredBytes
            )
        }
    }

    func lruEntries(limit: Int? = nil) throws -> [DerivedImageCacheEntryRow] {
        try database.pool.read { db in
            let limitSQL = limit == nil ? "" : "LIMIT ?"
            let arguments = limit.map { StatementArguments([$0]) } ?? StatementArguments()
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT * FROM derived_image_cache_entry
                ORDER BY last_accessed_at_ms ASC, id ASC
                \(limitSQL)
                """,
                arguments: arguments
            )
            return try rows.map(mapEntry)
        }
    }

    func downloadedPreviewByteTotal() throws -> UInt64 {
        try database.pool.read { db in
            let total: Int64? = try Int64.fetchOne(
                db,
                sql: """
                SELECT COALESCE(SUM(e.byte_size), 0)
                FROM derived_image_cache_entry e
                JOIN asset a ON a.id = e.asset_id
                JOIN source s ON s.id = a.source_id
                WHERE e.variant = 'preview' AND s.kind = 'photos'
                """
            )
            guard let total, total >= 0 else { return 0 }
            return UInt64(total)
        }
    }

    func downloadedPreviewLRUEntries(limit: Int? = nil) throws -> [DerivedImageCacheEntryRow] {
        try database.pool.read { db in
            let limitSQL = limit == nil ? "" : "LIMIT ?"
            let arguments = limit.map { StatementArguments([$0]) } ?? StatementArguments()
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT e.*
                FROM derived_image_cache_entry e
                JOIN asset a ON a.id = e.asset_id
                JOIN source s ON s.id = a.source_id
                WHERE e.variant = 'preview' AND s.kind = 'photos'
                ORDER BY e.last_accessed_at_ms ASC, e.id ASC
                \(limitSQL)
                """,
                arguments: arguments
            )
            return try rows.map(mapEntry)
        }
    }

    func allEntries() throws -> [DerivedImageCacheEntryRow] {
        try lruEntries()
    }

    struct RemovalTarget: Sendable {
        let id: UUID
        let storageFormat: DerivedImageStorageFormat
    }

    func invalidateAllEntries() throws -> (
        entries: [RemovalTarget],
        registeredBytes: UInt64
    ) {
        try database.pool.write { db in
            let rows = try Row.fetchCursor(
                db,
                sql: "SELECT id, storage_format, byte_size FROM derived_image_cache_entry ORDER BY id"
            )
            var entries: [RemovalTarget] = []
            var registeredBytes: UInt64 = 0
            while let row = try rows.next() {
                let byteSize: Int64 = row["byte_size"]
                guard byteSize >= 0,
                      let next = DerivedImageQuotaPolicy.adding(registeredBytes, UInt64(byteSize)),
                      let id = UUID(uuidString: row["id"]),
                      let storageFormat = DerivedImageStorageFormat(rawValue: row["storage_format"])
                else {
                    throw DerivedImageError.derivedCachePersistenceFailed
                }
                registeredBytes = next
                entries.append(RemovalTarget(id: id, storageFormat: storageFormat))
            }
            try db.execute(sql: "DELETE FROM derived_image_cache_entry")
            return (entries, registeredBytes)
        }
    }

    func deleteEntry(id: UUID) throws {
        try database.pool.write { db in
            try db.execute(
                sql: "DELETE FROM derived_image_cache_entry WHERE id = ?",
                arguments: [id.uuidString.lowercased()]
            )
        }
    }

    func touchEntry(id: UUID, accessedAtMs: Int64) throws {
        try database.pool.write { db in
            try db.execute(
                sql: """
                UPDATE derived_image_cache_entry
                SET last_accessed_at_ms = ?
                WHERE id = ?
                """,
                arguments: [accessedAtMs, id.uuidString.lowercased()]
            )
            database.galleryOverviewWriterVersion.recordBookkeepingChanges(on: db)
            if faultInjector.shouldFault(at: .lruTouch) {
                throw DerivedImageError.derivedCachePersistenceFailed
            }
        }
    }

    func publishEntryReplacingKey(
        entry: DerivedImageCacheEntryRow,
        expected: DerivedImageAssetGenerationContext,
        replacementCandidateID: UUID? = nil
    ) throws -> PublishEntryOutcome {
        try publishEntryReplacingKey(
            entry: entry,
            expected: .generation(expected),
            replacementCandidateID: replacementCandidateID
        )
    }

    func publishEntryReplacingKey(
        entry: DerivedImageCacheEntryRow,
        expected: DerivedImageCacheLookupContext,
        replacementCandidateID: UUID? = nil
    ) throws -> PublishEntryOutcome {
        try publishEntryReplacingKey(
            entry: entry,
            expected: .lookup(expected),
            replacementCandidateID: replacementCandidateID
        )
    }

    func publishEntryReplacingKey(
        entry: DerivedImageCacheEntryRow,
        expected: RecycledFileThumbnailGenerationContext,
        replacementCandidateID: UUID? = nil
    ) throws -> PublishEntryOutcome {
        try publishEntryReplacingKey(
            entry: entry,
            expected: .recycledFile(expected),
            replacementCandidateID: replacementCandidateID
        )
    }

    private func publishEntryReplacingKey(
        entry: DerivedImageCacheEntryRow,
        expected: PublishExpectedAssetState,
        replacementCandidateID: UUID?
    ) throws -> PublishEntryOutcome {
        do {
            return try database.pool.write { db in
                guard try revalidate(db: db, expected: expected) else {
                    return .sourceChanged
                }
                if faultInjector.shouldFault(at: .revalidation) {
                    throw DerivedImageError.derivedCachePersistenceFailed
                }

                let current = try fetchEntry(
                    db: db,
                    assetID: entry.assetID,
                    contentRevision: entry.contentRevision,
                    representationVersion: entry.representationVersion,
                    variant: entry.variant
                )

                if let current {
                    if current.id == entry.id {
                        return .published(replacedEntry: nil)
                    }
                    if let candidateID = replacementCandidateID, current.id == candidateID {
                        let replacedEntry = current
                        try db.execute(
                            sql: "DELETE FROM derived_image_cache_entry WHERE id = ?",
                            arguments: [candidateID.uuidString.lowercased()]
                        )
                        if faultInjector.shouldFault(at: .insert) {
                            throw DerivedImageError.derivedCachePersistenceFailed
                        }
                        try insertEntry(db: db, entry: entry)
                        return .published(replacedEntry: replacedEntry)
                    }
                    return .lostRaceToExisting(winner: current)
                }

                try insertEntry(db: db, entry: entry)
                if faultInjector.shouldFault(at: .insert) {
                    throw DerivedImageError.derivedCachePersistenceFailed
                }
                return .published(replacedEntry: nil)
            }
        } catch let error as DatabaseError where error.resultCode == .SQLITE_CONSTRAINT {
            if let winner = try fetchEntry(
                assetID: entry.assetID,
                contentRevision: entry.contentRevision,
                representationVersion: entry.representationVersion,
                variant: entry.variant
            ) {
                return .lostRaceToExisting(winner: winner)
            }
            throw DerivedImageError.derivedCachePersistenceFailed
        }
    }

    func revalidate(db: Database, expected: DerivedImageAssetGenerationContext) throws -> Bool {
        guard let current = try fetchGenerationContext(db: db, assetID: expected.assetID) else {
            return false
        }
        return current == expected
    }

    private func revalidate(db: Database, expected: PublishExpectedAssetState) throws -> Bool {
        switch expected {
        case let .generation(context):
            return try revalidate(db: db, expected: context)
        case let .lookup(context):
            guard let current = try fetchCacheLookupContext(db: db, assetID: context.assetID) else {
                return false
            }
            return current == context && current.isEligibleForDownloadedPreview
        case let .recycledFile(context):
            guard let current = try fetchRecycledFileThumbnailGenerationContext(
                db: db,
                assetID: context.assetID
            ) else {
                return false
            }
            return current == context && current.isEligibleForGeneration
        }
    }

    private func insertEntry(db: Database, entry: DerivedImageCacheEntryRow) throws {
        try db.execute(
            sql: """
            INSERT INTO derived_image_cache_entry (
                id, asset_id, content_revision, representation_version, variant,
                storage_format, pixel_width, pixel_height, byte_size, encoded_sha256,
                created_at_ms, last_accessed_at_ms
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            arguments: [
                entry.id.uuidString.lowercased(),
                entry.assetID.uuidString.lowercased(),
                entry.contentRevision,
                entry.representationVersion,
                entry.variant.rawValue,
                entry.storageFormat.rawValue,
                entry.pixelWidth,
                entry.pixelHeight,
                entry.byteSize,
                entry.encodedSHA256,
                entry.createdAtMs,
                entry.lastAccessedAtMs,
            ]
        )
    }

    private static let generationContextSelect = """
            SELECT
                a.id AS asset_id,
                a.source_id,
                a.content_revision,
                a.relative_path,
                a.file_name,
                    EXISTS(SELECT 1 FROM phone_library_asset p WHERE p.asset_id = a.id) AS is_phone_archive,
                a.media_kind,
                a.media_type,
                a.duration_ms,
                a.availability,
                a.locator_state,
                a.locator_kind,
                s.state AS source_state,
                s.kind AS source_kind,
                f.size_bytes,
                f.modified_at_ns,
                f.resource_id
            FROM asset a
            JOIN source s ON s.id = a.source_id
            LEFT JOIN file_fingerprint f ON f.asset_id = a.id
            """

    private func fetchGenerationContext(db: Database, assetID: UUID) throws -> DerivedImageAssetGenerationContext? {
        guard let row = try Row.fetchOne(
            db,
            sql: Self.generationContextSelect + " WHERE a.id = ?",
            arguments: [assetID.uuidString.lowercased()]
        ) else {
            return nil
        }
        return mapGenerationContext(row)
    }

    func fetchGenerationContexts(_ db: Database, assetKeys: [String]) throws -> [DerivedImageAssetGenerationContext] {
        guard !assetKeys.isEmpty else { return [] }
        let placeholders = Array(repeating: "?", count: assetKeys.count).joined(separator: ",")
        let cursor = try Row.fetchCursor(
            db,
            sql: Self.generationContextSelect + " WHERE a.id IN (\(placeholders))",
            arguments: StatementArguments(assetKeys)
        )
        var contexts: [DerivedImageAssetGenerationContext] = []
        while let row = try cursor.next() {
            if let context = mapGenerationContext(row) { contexts.append(context) }
        }
        return contexts
    }

    private func fetchRecycledFileThumbnailGenerationContext(
        db: Database,
        assetID: UUID
    ) throws -> RecycledFileThumbnailGenerationContext? {
        guard let row = try Row.fetchOne(
            db,
            sql: """
            SELECT
                r.id AS recycle_entry_id,
                r.asset_id,
                r.source_kind,
                r.state,
                r.quarantine_relative_path,
                a.content_revision,
                a.media_kind,
                a.media_type,
                a.duration_ms,
                f.size_bytes,
                f.modified_at_ns
            FROM recycle_entry r
            JOIN asset a ON a.id = r.asset_id
            LEFT JOIN file_fingerprint f ON f.asset_id = a.id
            WHERE r.asset_id = ?
            ORDER BY r.created_at_ms DESC, r.rowid DESC
            LIMIT 1
            """,
            arguments: [assetID.uuidString.lowercased()]
        ) else {
            return nil
        }
        guard let entryIDString: String = row["recycle_entry_id"],
              let entryID = UUID(uuidString: entryIDString),
              let assetIDString: String = row["asset_id"],
              let mappedAssetID = UUID(uuidString: assetIDString),
              let quarantineRelativePath: String = row["quarantine_relative_path"],
              let sizeBytes: Int64 = row["size_bytes"],
              let modifiedAtNs: Int64 = row["modified_at_ns"]
        else {
            return nil
        }
        let sourceKind: String = row["source_kind"]
        let state: String = row["state"]
        guard sourceKind == RecycleSourceKind.file.rawValue,
              state == RecycleEntryState.recycled.rawValue
        else {
            return nil
        }
        return RecycledFileThumbnailGenerationContext(
            recycleEntryID: entryID,
            assetID: mappedAssetID,
            contentRevision: row["content_revision"],
            quarantineRelativePath: quarantineRelativePath,
            mediaKind: MediaKind(rawValue: row["media_kind"]) ?? .image,
            mediaType: row["media_type"],
            durationMs: row["duration_ms"],
            fingerprintSizeBytes: sizeBytes,
            fingerprintModifiedAtNs: modifiedAtNs
        )
    }

    private func fetchCacheLookupContext(db: Database, assetID: UUID) throws -> DerivedImageCacheLookupContext? {
        guard let row = try Row.fetchOne(
            db,
            sql: """
            SELECT
                a.id AS asset_id,
                a.content_revision,
                a.locator_kind,
                a.locator_state,
                a.availability,
                s.kind AS source_kind,
                s.state AS source_state
            FROM asset a
            JOIN source s ON s.id = a.source_id
            WHERE a.id = ?
            """,
            arguments: [assetID.uuidString.lowercased()]
        ) else {
            return nil
        }
        return mapLookupContext(row)
    }

    private func mapLookupContext(_ row: Row) -> DerivedImageCacheLookupContext {
        DerivedImageCacheLookupContext(
            assetID: UUID(uuidString: row["asset_id"])!,
            contentRevision: row["content_revision"],
            locatorKind: row["locator_kind"],
            locatorState: row["locator_state"],
            availability: row["availability"],
            sourceKind: row["source_kind"],
            sourceState: row["source_state"]
        )
    }

    private func mapGenerationContext(_ row: Row) -> DerivedImageAssetGenerationContext? {
        guard let relativePath: String = row["relative_path"],
              let fileName: String = row["file_name"],
              let sizeBytes: Int64 = row["size_bytes"],
              let modifiedAtNs: Int64 = row["modified_at_ns"]
        else {
            return nil
        }
        return DerivedImageAssetGenerationContext(
            assetID: UUID(uuidString: row["asset_id"])!,
            sourceID: UUID(uuidString: row["source_id"])!,
            contentRevision: row["content_revision"],
            relativePath: relativePath,
            // Imported display names are provenance, not archive storage names.
            // Only manifest-bound assets may resolve the physical leaf this way.
            fileName: (row["is_phone_archive"] as Bool) ? (RelativePathRules.fileName(from: relativePath) ?? fileName) : fileName,
            mediaKind: MediaKind(rawValue: row["media_kind"]) ?? .image,
            mediaType: row["media_type"],
            durationMs: row["duration_ms"],
            availability: row["availability"],
            locatorState: row["locator_state"],
            locatorKind: row["locator_kind"],
            sourceState: row["source_state"],
            sourceKind: row["source_kind"],
            fingerprintSizeBytes: sizeBytes,
            fingerprintModifiedAtNs: modifiedAtNs,
            fingerprintResourceID: row["resource_id"]
        )
    }

    private func mapLoadEntry(_ row: Row) throws -> DerivedImageCacheEntryRow? {
        guard let idString: String = row["entry_id"] else { return nil }
        return DerivedImageCacheEntryRow(
            id: UUID(uuidString: idString)!,
            assetID: UUID(uuidString: row["entry_asset_id"])!,
            contentRevision: row["entry_content_revision"],
            representationVersion: row["entry_representation_version"],
            variant: DerivedImageVariant(rawValue: row["entry_variant"])!,
            storageFormat: DerivedImageStorageFormat(rawValue: row["entry_storage_format"])!,
            pixelWidth: row["entry_pixel_width"],
            pixelHeight: row["entry_pixel_height"],
            byteSize: row["entry_byte_size"],
            encodedSHA256: row["entry_encoded_sha256"],
            createdAtMs: row["entry_created_at_ms"],
            lastAccessedAtMs: row["entry_last_accessed_at_ms"]
        )
    }

    private func mapEntry(_ row: Row) throws -> DerivedImageCacheEntryRow {
        DerivedImageCacheEntryRow(
            id: UUID(uuidString: row["id"])!,
            assetID: UUID(uuidString: row["asset_id"])!,
            contentRevision: row["content_revision"],
            representationVersion: row["representation_version"],
            variant: DerivedImageVariant(rawValue: row["variant"])!,
            storageFormat: DerivedImageStorageFormat(rawValue: row["storage_format"])!,
            pixelWidth: row["pixel_width"],
            pixelHeight: row["pixel_height"],
            byteSize: row["byte_size"],
            encodedSHA256: row["encoded_sha256"],
            createdAtMs: row["created_at_ms"],
            lastAccessedAtMs: row["last_accessed_at_ms"]
        )
    }
}

private enum PublishExpectedAssetState: Sendable {
    case generation(DerivedImageAssetGenerationContext)
    case lookup(DerivedImageCacheLookupContext)
    case recycledFile(RecycledFileThumbnailGenerationContext)
}

enum PublishEntryOutcome: Equatable {
    case published(replacedEntry: DerivedImageCacheEntryRow?)
    case lostRaceToExisting(winner: DerivedImageCacheEntryRow)
    case sourceChanged
}

extension DerivedImageAssetGenerationContext {
    var isEligibleForGeneration: Bool {
        let supportedMedia = switch mediaKind {
        case .image:
            DerivedImageRenderer.isSupportedSourceMediaType(mediaType)
        case .video:
            ApprovedSourceMediaTypes.isVideoMediaType(mediaType)
                && (durationMs ?? 0) > 0
        }
        let currentFile = locatorKind == AssetLocatorKind.file.rawValue
            && locatorState == AssetLocatorState.current.rawValue
            && availability == AssetAvailability.available.rawValue
        let activeFolder = sourceKind == SourceKind.folder.rawValue
            && sourceState == SourceState.active.rawValue
        let validPath = RelativePathRules.validate(relativePath).isSuccess
            && RelativePathRules.fileName(from: relativePath) == fileName
        let validFingerprint = fingerprintSizeBytes > 0
            && fingerprintModifiedAtNs >= 0
        return currentFile
            && activeFolder
            && supportedMedia
            && validPath
            && validFingerprint
    }

    /// Catalog compatibility for generation uses stable content facts only.
    /// `resource_id` is best-effort and can change across volume remounts while
    /// size/mtime stay identical; mid-open stability still compares resource IDs
    /// between the same file-descriptor read in `generateFresh`.
    func matchesHandleFacts(_ opened: DerivedImageOpenedFingerprint) -> Bool {
        opened.sizeBytes == fingerprintSizeBytes
            && opened.modifiedAtNs == fingerprintModifiedAtNs
    }

    func matches(_ opened: DerivedImageOpenedFingerprint) -> Bool {
        matchesHandleFacts(opened)
    }
}

extension DerivedImageCacheLookupContext {
    var isEligibleForDownloadedPreview: Bool {
        locatorKind == AssetLocatorKind.photos.rawValue
            && locatorState == AssetLocatorState.current.rawValue
            && availability == AssetAvailability.available.rawValue
            && sourceKind == SourceKind.photos.rawValue
            && sourceState == SourceState.active.rawValue
    }
}

extension RecycledFileThumbnailGenerationContext {
    var isEligibleForGeneration: Bool {
        let supportedMedia = switch mediaKind {
        case .image:
            DerivedImageRenderer.isSupportedSourceMediaType(mediaType)
        case .video:
            ApprovedSourceMediaTypes.isVideoMediaType(mediaType)
                && (durationMs ?? 0) > 0
        }
        return supportedMedia
            && RelativePathRules.validate(quarantineRelativePath).isSuccess
            && fingerprintSizeBytes > 0
            && fingerprintModifiedAtNs >= 0
    }

    func matchesHandleFacts(_ opened: DerivedImageOpenedFingerprint) -> Bool {
        opened.sizeBytes == fingerprintSizeBytes
            && opened.modifiedAtNs == fingerprintModifiedAtNs
    }
}

private extension Result where Success == String, Failure == RelativePathValidationFailure {
    var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }
}
