import Foundation
import GRDB
import ImageAllRemoteProtocol

enum PhoneSourceBackupError: LocalizedError, Equatable {
    case invalid, changed, identityMismatch, destinationExists
    var errorDescription: String? {
        switch self {
        case .invalid: "信息备份缺失、损坏或版本不受支持，未恢复。"
        case .changed: "备份期间图库或分享信息发生变化，请在导入和整理完成后重试。"
        case .identityMismatch: "来源身份或关联清单不匹配，未恢复。"
        case .destinationExists: "恢复目标已存在，请使用新的目录；已有数据未覆盖。"
        }
    }
}

/// Information-only envelope around the existing SQLite snapshot format.
/// No media access or live-database replacement occurs here.
enum PhoneSourceInformationBackup {
    static let projectionPath = "RemoteHost/local-library-projections.json"
    static let manifestName = "information-backup.json"

    struct FileRecord: Codable, Equatable, Sendable {
        let path: String
        let bytes: Int64
        let sha256: String
    }
    struct ArchiveReference: Codable, Equatable, Sendable {
        let migrationID: UUID
        let installID: UUID
        let epoch: UUID
        let manifestSHA256: String
        let factsSHA256: String?
        let originalPath: String
    }
    struct Manifest: Codable, Equatable, Sendable {
        let formatVersion: Int
        let snapshotID: UUID
        let hostID: UUID
        let includesOriginals: Bool
        let files: [FileRecord]
        let projectionBindings: [RemoteLocalLibrarySyncStore.BackupBinding]
        let associations: [String: [String]]
        let archives: [ArchiveReference]
    }

    static func create(database: CatalogDatabase, hostID: UUID, projectionData: Data,
                       parent: URL, appVersion: String,
                       dependencies: CatalogSnapshotCreationDependencies = .init(),
                       validateProjection: () throws -> Void) throws -> URL {
        try requireDirectory(parent)
        let id = UUID(), fm = FileManager.default
        let final = parent.appendingPathComponent(id.uuidString.lowercased())
        let work = parent.appendingPathComponent(".information-\(id).tmp")
        guard !fm.fileExists(atPath: final.path), !fm.fileExists(atPath: work.path) else {
            throw PhoneSourceBackupError.destinationExists
        }
        try fm.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: work) }
        var config = Configuration()
        config.readonly = true
        // A dedicated, unchanged connection is essential: data_version values
        // from different pooled connections cannot be compared.
        let observer = try DatabaseQueue(path: database.pool.path, configuration: config)
        defer { try? observer.close() }
        let before = try observer.read { try Int64.fetchOne($0, sql: "PRAGMA data_version") }
        let snapshot = try CatalogSnapshotCreator(sourceDatabase: database).createManualSnapshot(
            snapshotID: id, createdAtMs: Int64(Date().timeIntervalSince1970 * 1000),
            appVersion: appVersion, backupsDirectoryURL: work.appendingPathComponent("snapshot"),
            dependencies: dependencies)
        let projectionURL = work.appendingPathComponent(projectionPath)
        try fm.createDirectory(at: projectionURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try projectionData.write(to: projectionURL, options: .atomic)
        _ = try RemoteLocalLibrarySyncStore(hostID: hostID, storageURL: projectionURL)
        let bindings = try RemoteLocalLibrarySyncStore.backupBindings(data: projectionData, hostID: hostID)
        let catalogURL = snapshot.directoryURL.appendingPathComponent(CatalogSnapshotConstants.databaseFilename)
        let (associations, archives) = try inventory(catalogURL, bindings: bindings)
        try validateProjection()
        let after = try observer.read { try Int64.fetchOne($0, sql: "PRAGMA data_version") }
        guard before == after else { throw PhoneSourceBackupError.changed }
        let paths = payloadPaths(id)
        let files = try paths.map { try fileRecord(work, path: $0) }
        let manifest = Manifest(formatVersion: 1, snapshotID: id, hostID: hostID,
            includesOriginals: false, files: files, projectionBindings: bindings,
            associations: associations, archives: archives)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(manifest).write(to: work.appendingPathComponent(manifestName), options: .atomic)
        _ = try validate(work)
        try fm.moveItem(at: work, to: final)
        return final
    }

    static func validate(_ root: URL, expectedHostID: UUID? = nil) throws -> Manifest {
        try requireDirectory(root)
        let manifestURL = root.appendingPathComponent(manifestName)
        try requireRegularFile(manifestURL)
        let manifest: Manifest
        do { manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL)) }
        catch { throw PhoneSourceBackupError.invalid }
        guard manifest.formatVersion == 1, !manifest.includesOriginals,
              manifest.files.map(\.path) == payloadPaths(manifest.snapshotID) else {
            throw PhoneSourceBackupError.invalid
        }
        if let expectedHostID, manifest.hostID != expectedHostID { throw PhoneSourceBackupError.identityMismatch }
        for entry in manifest.files {
            guard try fileRecord(root, path: entry.path) == entry else { throw PhoneSourceBackupError.invalid }
        }
        let snapshot = try CatalogSnapshotCatalog.validatePublishedSnapshotDirectory(snapshotURL(root, manifest.snapshotID))
        let projectionURL = root.appendingPathComponent(projectionPath)
        _ = try RemoteLocalLibrarySyncStore(hostID: manifest.hostID, storageURL: projectionURL)
        let bindings = try RemoteLocalLibrarySyncStore.backupBindings(data: Data(contentsOf: projectionURL), hostID: manifest.hostID)
        guard bindings == manifest.projectionBindings else { throw PhoneSourceBackupError.identityMismatch }
        let (associations, archives) = try inventory(snapshot.directoryURL.appendingPathComponent(CatalogSnapshotConstants.databaseFilename), bindings: bindings)
        guard associations == manifest.associations, archives == manifest.archives else {
            throw PhoneSourceBackupError.identityMismatch
        }
        return manifest
    }

    /// Publishes one directory atomically; destination must not already exist.
    /// The staged copy is independently revalidated before any usable result appears.
    static func restore(from backup: URL, to destination: URL, expectedHostID: UUID? = nil) throws -> Manifest {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: destination.path) else { throw PhoneSourceBackupError.destinationExists }
        let parent = destination.deletingLastPathComponent()
        try requireDirectory(parent)
        let manifest = try validate(backup, expectedHostID: expectedHostID)
        let work = parent.appendingPathComponent(".restore-information-\(UUID()).tmp")
        try fm.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: work) }
        // Copy only the exact allowlist. No unknown files, links or media trees.
        for path in payloadPaths(manifest.snapshotID) + [manifestName] {
            let target = work.appendingPathComponent(path)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: backup.appendingPathComponent(path), to: target)
        }
        guard try validate(work, expectedHostID: expectedHostID) == manifest else { throw PhoneSourceBackupError.changed }
        try fm.createDirectory(at: work.appendingPathComponent("Catalog"), withIntermediateDirectories: false)
        try fm.copyItem(at: snapshotURL(work, manifest.snapshotID).appendingPathComponent(CatalogSnapshotConstants.databaseFilename),
                        to: work.appendingPathComponent("Catalog/ImageAll.sqlite"))
        let candidate = work.appendingPathComponent("Catalog/ImageAll.sqlite")
        guard try CatalogSnapshotHashing.fileSize(of: candidate) == manifest.files[0].bytes,
              try CatalogSnapshotHashing.sha256Hex(of: candidate) == manifest.files[0].sha256 else {
            throw PhoneSourceBackupError.invalid
        }
        let (associations, archives) = try inventory(candidate, bindings: manifest.projectionBindings)
        guard associations == manifest.associations, archives == manifest.archives else {
            throw PhoneSourceBackupError.identityMismatch
        }
        // Offline identity receipt, deliberately not UserDefaults or Keychain.
        try JSONEncoder().encode(manifest.hostID).write(to: work.appendingPathComponent("host-identity.json"), options: .atomic)
        try fm.moveItem(at: work, to: destination)
        return manifest
    }

    /// Explicit full verification of a user-selected original archive. Does not
    /// update paths/bookmarks or reapply the archived phone facts to Mac edits.
    static func verifyOriginalArchive(_ root: URL, reference: ArchiveReference) throws {
        let (header, verified) = try ImageAllMigrationArchive.readVerifiedHeader(at: root)
        guard header.migrationID == reference.migrationID, header.sourceDeviceID == reference.installID,
              header.sourceEpoch == reference.epoch, verified.manifestSHA256 == reference.manifestSHA256,
              verified.factsSHA256 == reference.factsSHA256 else { throw PhoneSourceBackupError.identityMismatch }
    }

    private static func payloadPaths(_ id: UUID) -> [String] {
        let prefix = "snapshot/\(id.uuidString.lowercased())/"
        return [prefix + CatalogSnapshotConstants.databaseFilename, prefix + CatalogSnapshotConstants.manifestFilename, projectionPath]
    }
    private static func snapshotURL(_ root: URL, _ id: UUID) -> URL {
        root.appendingPathComponent("snapshot/\(id.uuidString.lowercased())")
    }
    private static func fileRecord(_ root: URL, path: String) throws -> FileRecord {
        // Paths come from a fixed allowlist; reject links in all components.
        var url = root
        let components = path.split(separator: "/")
        for component in components.dropLast() {
            url.appendPathComponent(String(component))
            try requireDirectory(url)
        }
        url.appendPathComponent(String(components.last!))
        try requireRegularFile(url)
        return try .init(path: path, bytes: CatalogSnapshotHashing.fileSize(of: url), sha256: CatalogSnapshotHashing.sha256Hex(of: url))
    }
    static func requireRegularFile(_ url: URL) throws {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw PhoneSourceBackupError.invalid }
    }
    private static func requireDirectory(_ url: URL) throws {
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw PhoneSourceBackupError.invalid }
    }

    private static func inventory(_ url: URL, bindings: [RemoteLocalLibrarySyncStore.BackupBinding]) throws -> ([String: [String]], [ArchiveReference]) {
        try CatalogDatabase.withReadonlyQueue(at: url) { db in
            try CatalogDatabase.performQuickCheck(on: db)
            guard try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty else { throw PhoneSourceBackupError.invalid }
            // FKs alone cannot prove that a publication belongs to its source.
            let bad = try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM phone_library_publication p
                JOIN phone_library_source s ON s.source_id = p.source_id JOIN migration_import m ON m.id = p.migration_id
                WHERE s.install_id != m.source_device_id OR s.epoch != m.source_epoch
                  OR s.parent_path != m.target_parent_path OR p.manifest_sha256 != m.manifest_sha256
                """) ?? 0
            guard bad == 0 else { throw PhoneSourceBackupError.identityMismatch }
            let badAssets = try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM phone_library_asset p
                JOIN asset a ON a.id=p.asset_id JOIN migration_import m ON m.id=p.migration_id
                JOIN media_item i ON i.id=p.media_id
                LEFT JOIN phone_library_publication pub ON pub.migration_id=p.migration_id
                LEFT JOIN media_asset_binding b ON b.media_id=p.media_id AND b.asset_id=p.asset_id
                WHERE a.source_id IS NOT pub.source_id OR b.asset_id IS NULL
                  OR i.source_install_id != m.source_device_id OR i.source_epoch != m.source_epoch
                """) ?? 0
            guard badAssets == 0 else { throw PhoneSourceBackupError.identityMismatch }
            for binding in bindings {
                for mediaID in binding.mediaIDs {
                    if let row = try Row.fetchOne(db, sql: "SELECT source_install_id, source_epoch FROM media_item WHERE id = ?", arguments: [mediaID.uuidString.lowercased()]) {
                        guard UUID(uuidString: row["source_install_id"]) == binding.installID,
                              UUID(uuidString: row["source_epoch"]) == binding.epoch else { throw PhoneSourceBackupError.identityMismatch }
                    }
                }
            }
            // Deterministic JSON rows preserve IDs, nils and ordinals. Actual
            // facts remain solely in SQLite; this inventory is checked against it.
            let queries = [
                "sources": "SELECT json_array(source_id,install_id,epoch,parent_path) FROM phone_library_source ORDER BY source_id",
                "publications": "SELECT json_array(migration_id,source_id,manifest_sha256,fact_sequence,fact_sha256,item_count) FROM phone_library_publication ORDER BY migration_id",
                "assets": "SELECT json_array(p.asset_id,p.media_id,p.migration_id,a.source_id,a.relative_path) FROM phone_library_asset p JOIN asset a ON a.id=p.asset_id ORDER BY p.asset_id",
                "albums": "SELECT json_array(f.source_id,f.relative_path,f.source_ordinal) FROM source_folder f JOIN phone_library_source s ON s.source_id=f.source_id ORDER BY f.source_id,f.relative_path",
                "members": "SELECT json_array(source_id,relative_path,asset_id,source_ordinal) FROM phone_library_member ORDER BY source_id,relative_path,asset_id"
            ]
            var associations = [String: [String]]()
            for (key, sql) in queries { associations[key] = try String.fetchAll(db, sql: sql) }
            let archives = try Row.fetchAll(db, sql: "SELECT * FROM migration_import ORDER BY id").map { row -> ArchiveReference in
                guard let migration = UUID(uuidString: row["id"]), let install = UUID(uuidString: row["source_device_id"]),
                      let epoch = UUID(uuidString: row["source_epoch"]) else { throw PhoneSourceBackupError.identityMismatch }
                return .init(migrationID: migration, installID: install, epoch: epoch,
                    manifestSHA256: row["manifest_sha256"], factsSHA256: row["fact_snapshot_sha256"], originalPath: row["archive_path"])
            }
            return (associations, archives)
        }
    }
}
