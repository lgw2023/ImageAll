import AppKit
import AVFoundation
import CryptoKit
import Foundation
import GRDB
import ImageAllRemoteProtocol
import ImageIO
import XCTest
@testable import ImageAll

final class PhoneArchiveImportTests: XCTestCase {
    func testOrdinaryReceiveDirectoryIsRejectedAsOfflinePackageBeforeAnyImportWrites() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let importer = VerifiedPhoneArchiveImporter(database: fixture.database)
        XCTAssertThrowsError(try importer.importArchive(from: fixture.incoming, to: fixture.target)) {
            XCTAssertEqual($0 as? PhoneArchiveImportError, .invalidArchiveDirectory)
        }
        XCTAssertTrue(try importer.importedBatches().isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: fixture.target.path).isEmpty)
        let resource = try fixture.resource("original", bytes: Data("synthetic-original".utf8))
        try fixture.write(header: fixture.header(count: 1), items: [fixture.item(resource: resource)])
        XCTAssertNoThrow(try VerifiedPhoneArchiveImporter.validateIncomingArchiveDirectory(fixture.incoming))
        XCTAssertEqual(try importer.importArchive(from: fixture.incoming, to: fixture.target).itemCount, 1)
    }

    func testReceiveTargetAllowsIndependentYearDirectoryAndRejectsPhotosLibraryPackage() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let importer = VerifiedPhoneArchiveImporter(database: fixture.database)
        // Synthetic paths only: a year prefix is not a product-level rejection rule.
        let target = fixture.root.appendingPathComponent("2026-2", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        XCTAssertNoThrow(try importer.validateTargetDirectory(target))
        let library = fixture.root.appendingPathComponent("Synthetic.PHOTOSLIBRARY", isDirectory: true)
        let nested = library.appendingPathComponent("Nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        for rejected in [library, nested] {
            XCTAssertThrowsError(try importer.validateTargetDirectory(rejected)) {
                XCTAssertEqual($0 as? PhoneArchiveImportError, .targetIsPhotosLibrary)
            }
        }
    }

    func testOfflineVideoArchivePlaysAfterPhoneStageIsRemoved() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let sample = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("docs/evidence/time-story-phase-1-20260918/synthetic-silent.mp4")
        let bytes = try Data(contentsOf: sample)
        let resourceID = UUID()
        let directory = fixture.incoming.appendingPathComponent("resources", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let filename = "\(resourceID.uuidString.lowercased()).mp4"
        try bytes.write(to: directory.appendingPathComponent(filename))
        let digest = SHA256.hash(data: bytes)
            .map { String(format: "%02x", $0) }.joined()
        let resource = ImageAllMigrationResource(
            id: resourceID, role: "original", version: 1,
            uniformTypeIdentifier: "public.mpeg-4", required: true,
            status: .present, relativePath: "resources/\(filename)",
            byteCount: Int64(bytes.count), sha256: digest
        )
        let mediaID = UUID()
        let item = ImageAllMigrationItem(
            mediaID: mediaID, sourceLocalIdentifier: "synthetic-video",
            mediaKind: .video, createdAtMs: nil,
            favoriteTarget: nil, observedFavorite: false, factRevision: 0,
            tagDecisions: [], collections: [], resources: [resource]
        )
        let header = fixture.header(count: 1)
        try fixture.write(header: header, items: [item])
        let importer = VerifiedPhoneArchiveImporter(database: fixture.database)
        let receipt = try importer.importArchive(from: fixture.incoming, to: fixture.target)
        try FileManager.default.removeItem(at: fixture.incoming)
        XCTAssertEqual(try importer.importedItems(
            migrationID: header.migrationID, offset: 0
        ).first?.mediaKind, "video")
        let preview = try importer.verifiedPreview(
            migrationID: header.migrationID, mediaID: mediaID,
            archiveRoot: receipt.archiveURL
        )
        let copied = preview.originalURL
        XCTAssertEqual(try importer.verifiedGalleryOriginalURLs(
            migrationID: header.migrationID, archiveRoot: receipt.archiveURL
        )[mediaID], copied)
        XCTAssertNotNil(PhoneArchiveImagePreview.thumbnailData(
            at: copied, maxPixelSize: 320, isVideo: true
        ))
        XCTAssertTrue(preview.facts.tagDecisions.isEmpty)
        XCTAssertEqual(try Data(contentsOf: copied), bytes)
        let playable = try await AVURLAsset(url: copied).load(.isPlayable)
        XCTAssertTrue(playable)
    }

    func testArchivePreviewOffersVerifiedVersionsWithoutGuessingAmbiguousEdits() throws {
        for editedCount in [1, 2] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let original = try fixture.resource("original", bytes: Data("original".utf8), uti: "public.jpeg")
            let paired = try fixture.resource("pairedVideo", bytes: Data("paired".utf8), uti: "public.mpeg-4")
            // A renderable UTI must not turn adjustment data into a viewable resource.
            let adjustment = try fixture.resource("adjustmentData", bytes: Data("private-format".utf8), uti: "public.jpeg")
            let edited = try (0..<editedCount).map {
                try fixture.resource("fullSizePhoto", bytes: Data("edited-\($0)".utf8), uti: "public.jpeg")
            }
            let item = ImageAllMigrationItem(mediaID: UUID(), sourceLocalIdentifier: "synthetic-edited",
                mediaKind: .image, createdAtMs: nil, favoriteTarget: nil, observedFavorite: false,
                factRevision: 0, tagDecisions: [], collections: [], resources: [original, paired, adjustment] + edited)
            let header = fixture.header(count: 1)
            try fixture.write(header: header, items: [item])
            let importer = VerifiedPhoneArchiveImporter(database: fixture.database)
            let receipt = try importer.importArchive(from: fixture.incoming, to: fixture.target)
            try FileManager.default.removeItem(at: fixture.incoming)
            let reopened = VerifiedPhoneArchiveImporter(database: try CatalogDatabase.open(at: fixture.databaseURL))
            let preview = try reopened.verifiedPreview(migrationID: header.migrationID,
                mediaID: item.mediaID, archiveRoot: receipt.archiveURL)
            XCTAssertEqual(preview.resources.count, editedCount + 2)
            XCTAssertEqual(preview.preferredResourceID, editedCount == 1 ? edited[0].id : original.id)
            XCTAssertEqual(try Data(contentsOf: preview.originalURL), Data("original".utf8))
            XCTAssertTrue(try XCTUnwrap(preview.resources.first { $0.id == paired.id }).isVideo)
            XCTAssertFalse(try XCTUnwrap(preview.resources.first { $0.id == edited[0].id }).isVideo)
            let editedURL = try XCTUnwrap(preview.resources.first { $0.id == edited[0].id }).url
            XCTAssertEqual(try Data(contentsOf: editedURL), Data("edited-0".utf8))
            try Data("tampered".utf8).write(to: editedURL)
            XCTAssertThrowsError(try reopened.verifiedPreview(migrationID: header.migrationID,
                mediaID: item.mediaID, archiveRoot: receipt.archiveURL))
        }
    }

    func testSealedNetworkStageImportsIntoSiblingMacArchive() async throws {
        try await checkNetworkArchiveRecovery(coverage: .selectedAssetsOnly)
    }

    func testLimitedAlbumCoverageSurvivesRecoveryButCannotComplete() async throws {
        try await checkNetworkArchiveRecovery(coverage: .unavailableLimitedAuthorization)
    }

    func testFullAlbumCatalogSurvivesNetworkImportAndIndependentRecovery() async throws {
        try await checkNetworkArchiveRecovery(coverage: .selectedAssetsOnly, includeCatalog: true)
    }

    func testUnfavoritedArchiveProducesMacCleanupPreflight() async throws {
        try await checkNetworkArchiveRecovery(coverage: .selectedAssetsOnly, includeCatalog: true, favoriteProtected: false)
    }

    func testSourceOrTargetFavoriteIndependentlyProtectsCleanupPreflight() async throws {
        try await checkNetworkArchiveRecovery(coverage: .selectedAssetsOnly, includeCatalog: true,
            favoriteProtected: true, observedFavoriteOverride: false)
        try await checkNetworkArchiveRecovery(coverage: .selectedAssetsOnly, includeCatalog: true,
            favoriteProtected: false, observedFavoriteOverride: true)
    }

    private func checkNetworkArchiveRecovery(coverage: ImageAllMigrationAppleAlbumCoverage, includeCatalog: Bool = false, favoriteProtected: Bool = true, observedFavoriteOverride: Bool? = nil) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let resource = try fixture.resource(
            "original", bytes: Data("network-stage-original".utf8), originalFilename: "../原图.heic"
        )
        let metadata = ImageAllMigrationSourceMetadata(pixelWidth: 4032, pixelHeight: 3024,
            modifiedAtMs: 900, location: .init(latitude: 0, longitude: 0, horizontalAccuracyMeters: 25))
        let item = fixture.item(resource: resource, sourceMetadata: metadata)
        let catalog: [ImageAllMigrationAppleCollection]? = includeCatalog ? [
            .init(localIdentifier: "folder", title: "Travel", kind: .folder,
                  parentLocalIdentifier: nil, sourceOrdinal: 0, observedAssetCount: nil),
            .init(localIdentifier: "empty-album", title: "Empty", kind: .album,
                  parentLocalIdentifier: "folder", sourceOrdinal: 0, observedAssetCount: 0),
            .init(localIdentifier: "unselected-album", title: "Not selected", kind: .album,
                  parentLocalIdentifier: "folder", sourceOrdinal: 1, observedAssetCount: 7),
            .init(localIdentifier: "empty-folder", title: "Empty folder", kind: .folder,
                  parentLocalIdentifier: nil, sourceOrdinal: 1, observedAssetCount: nil)
        ] : nil
        let header = ImageAllMigrationHeader(migrationID: UUID(), sourceDeviceID: fixture.sourceDeviceID,
            sourceEpoch: fixture.sourceEpoch, scopeRevision: 1, inventoryWatermark: 7,
            declaredItemCount: 1, appleAlbumCoverage: coverage, appleAlbumCatalog: catalog)
        try fixture.write(header: header, items: [item])
        let deviceID = UUID()
        let store = try ImageAllMigrationTransferStore(root: fixture.target)
        _ = try await store.begin(
            migrationID: header.migrationID, authenticatedDeviceID: deviceID,
            sourceInstallID: header.sourceDeviceID
        )
        let paths = [ImageAllMigrationArchive.manifestFilename, resource.relativePath!]
        for path in paths {
            let bytes = try Data(contentsOf: fixture.incoming.appendingPathComponent(path))
            let digest = Data(SHA256.hash(data: bytes))
                .map { String(format: "%02x", $0) }.joined()
            _ = try await store.append(
                migrationID: header.migrationID, authenticatedDeviceID: deviceID,
                relativePath: path, offset: 0, bytes: bytes, sha256: digest
            )
        }
        let (stage, verification) = try await store.sealVerifiedArchive(
            migrationID: header.migrationID, authenticatedDeviceID: deviceID
        )
        XCTAssertTrue(verification.isComplete)
        let staged = try await store.sealedArchives()
        XCTAssertEqual(staged.map(\.id), [header.migrationID])
        let importer = VerifiedPhoneArchiveImporter(database: fixture.database)
        let imported = try importer.importArchive(from: stage, to: fixture.target)
        XCTAssertNotEqual(imported.archiveURL, stage)
        XCTAssertEqual(imported.manifestSHA256, verification.manifestSHA256)
        XCTAssertEqual(try Data(contentsOf: importer.verifiedOriginalURL(
            migrationID: header.migrationID, mediaID: item.mediaID,
            archiveRoot: imported.archiveURL
        )), Data("network-stage-original".utf8))

        let facts = ImageAllMigrationFactSnapshot(
            sourceDeviceID: header.sourceDeviceID, sourceEpoch: header.sourceEpoch,
            scopeRevision: header.scopeRevision, snapshotSequence: 8,
            factWatermark: 8,
            items: [.init(
                mediaID: item.mediaID, observedFavorite: observedFavoriteOverride ?? favoriteProtected, favoriteTarget: favoriteProtected,
                tagDecisions: [.init(
                    tagID: UUID(), tagName: "传输后标签", decision: .accepted
                )], collections: []
            )], syncCheckpoint: .init(
                hostID: UUID(), deviceID: UUID(),
                acknowledgedScopeRevision: header.scopeRevision,
                acknowledgedSnapshotSequence: header.inventoryWatermark,
                tagChangeCursor: 0, collectionChangeCursor: 0,
                favoriteChangeCursor: 0,
                archiveManifestSHA256: verification.manifestSHA256,
                sourceVerifiedAtMs: 1_000
            ),
            auditRecords: [.init(operationID: UUID(), sequence: 8, mediaID: item.mediaID,
                                 field: "favorite.target", value: "1", createdAtMs: 900, origin: "conflictResolution")]
        )
        let factsFile = fixture.root.appendingPathComponent("latest.imageallfacts")
        try ImageAllMigrationFacts.write(facts, to: factsFile)
        let attached = try ImageAllMigrationFacts.publish(
            from: factsFile, into: fixture.incoming
        )
        let relativeFacts = "facts/\(attached.lastPathComponent)"
        let factsBytes = try Data(contentsOf: attached)
        let factsDigest = Data(SHA256.hash(data: factsBytes))
            .map { String(format: "%02x", $0) }.joined()
        _ = try await store.append(
            migrationID: header.migrationID, authenticatedDeviceID: deviceID,
            relativePath: relativeFacts, offset: 0,
            bytes: factsBytes, sha256: factsDigest
        )
        let (_, updated) = try await store.sealVerifiedArchive(
            migrationID: header.migrationID, authenticatedDeviceID: deviceID
        )
        XCTAssertNotNil(updated.factsSHA256)
        let replay = try importer.importArchive(from: stage, to: fixture.target)
        XCTAssertTrue(replay.replayed)
        let batch = try XCTUnwrap(importer.importedBatches().first)
        XCTAssertEqual(batch.factSnapshotSequence, 8)
        let tagName = try await fixture.database.pool.read { db in
            try String.fetchOne(
                db, sql: "SELECT tag_name FROM migration_import_tag_decision"
            )
        }
        XCTAssertEqual(tagName, "传输后标签")
        XCTAssertNotNil(try ImageAllMigrationArchive.verify(
            at: imported.archiveURL
        ).factsSHA256)
        let integrity = try importer.auditImportedArchive(
            migrationID: header.migrationID, archiveRoot: imported.archiveURL
        )
        XCTAssertEqual(integrity.factSnapshotSequence, 8)
        XCTAssertNotNil(integrity.phoneSyncCheckpoint)
        let recoveryDirectory = fixture.root.appendingPathComponent(
            "independent-recovery", isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: recoveryDirectory, withIntermediateDirectories: false
        )
        let recovery = try importer.verifyIndependentRecovery(
            migrationID: header.migrationID, archiveRoot: imported.archiveURL,
            into: recoveryDirectory
        )
        XCTAssertEqual(recovery.integrity, integrity)
        let restoredImporter = VerifiedPhoneArchiveImporter(database: try CatalogDatabase.open(at: recovery.recoveredCatalogURL))
        XCTAssertEqual(try restoredImporter.verifiedPreview(migrationID: header.migrationID,
            mediaID: item.mediaID, archiveRoot: recovery.restoredArchiveURL).sourceMetadata, metadata)
        let restoredPreview = try restoredImporter.verifiedPreview(migrationID: header.migrationID,
            mediaID: item.mediaID, archiveRoot: recovery.restoredArchiveURL)
        XCTAssertEqual(restoredPreview.resources.first?.originalFilename, "../原图.heic")
        XCTAssertEqual(restoredPreview.originalURL.deletingLastPathComponent().lastPathComponent, "resources")
        XCTAssertNotEqual(restoredPreview.originalURL.lastPathComponent, "原图.heic")
        XCTAssertEqual(recovery.integrity.factSnapshot?.auditRecords, facts.auditRecords)
        XCTAssertNotEqual(recovery.restoredArchiveURL, imported.archiveURL)
        XCTAssertEqual(try Data(contentsOf: recovery.restoredArchiveURL.appendingPathComponent(
            try XCTUnwrap(resource.relativePath)
        )), Data("network-stage-original".utf8))
        XCTAssertNotNil(recovery.integrity.phoneSyncCheckpoint)
        XCTAssertTrue(try MigrationCleanupProtection.isProtected(database: importer.database,
            url: recovery.recoveredCatalogURL))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recovery.recoveredCatalogURL
            .deletingLastPathComponent().appendingPathComponent(MigrationCleanupProtection.markerName).path))
        XCTAssertEqual(try restoredImporter.importedBatches().first?.appleAlbumCoverage, coverage)
        XCTAssertEqual(try restoredImporter.importedBatches().first?.appleAlbumCatalog, catalog)
        if coverage == .unavailableLimitedAuthorization {
            XCTAssertThrowsError(try importer.recordValidation(
                migrationID: header.migrationID, archiveRoot: imported.archiveURL, recovery: recovery
            )) { XCTAssertEqual($0 as? PhoneArchiveImportError, .validationStale) }
            XCTAssertNil(try importer.latestCompletionReceipt(migrationID: header.migrationID))
            return
        }
        // A pre-V060 independent recovery must remain verifiable read-only.
        if !includeCatalog {
        try await restoredImporter.database.pool.write { db in
            try db.execute(sql: "DROP TABLE migration_import_apple_album_catalog")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = ?",
                arguments: [CatalogMigrationID.v061AddPhoneAlbumCatalog])
            try db.execute(sql: "ALTER TABLE migration_import DROP COLUMN apple_album_unavailable_reason")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = ?",
                arguments: [CatalogMigrationID.v060AddPhoneAlbumUnavailableReason])
        }
        }
        let validation = try importer.recordValidation(
            migrationID: header.migrationID, archiveRoot: imported.archiveURL,
            recovery: recovery
        )
        let recoveryWasMigrated = try await restoredImporter.database.pool.read { db in
            try db.columns(in: "migration_import").contains { $0.name == "apple_album_unavailable_reason" }
        }
        XCTAssertEqual(recoveryWasMigrated, includeCatalog, "validation must not mutate a historical recovery catalog")
        let reopenedImporter = VerifiedPhoneArchiveImporter(
            database: try CatalogDatabase.open(at: fixture.databaseURL)
        )
        let loadedValidation = try XCTUnwrap(reopenedImporter.latestValidationRecord(
            migrationID: header.migrationID
        ))
        XCTAssertEqual(loadedValidation.id, validation.id)
        XCTAssertEqual(try reopenedImporter.auditValidationRecord(loadedValidation), integrity)
        let completion = try reopenedImporter.recordCompletionReceipt(
            validation: loadedValidation
        )
        XCTAssertEqual(completion.itemCount, 1)
        XCTAssertEqual(completion.unsupportedResourceCount, 0)
        XCTAssertEqual(completion.albumCoverage, "selectedAssetsOnly")
        XCTAssertEqual(try reopenedImporter.recordCompletionReceipt(
            validation: loadedValidation
        ), completion)
        XCTAssertEqual(try reopenedImporter.latestCompletionReceipt(
            migrationID: header.migrationID
        ), completion)
        XCTAssertEqual(try reopenedImporter.auditCompletionReceipt(completion), integrity)
        if includeCatalog {
            let backupDirectory = fixture.root.appendingPathComponent("second-device-backup", isDirectory: true)
            try FileManager.default.createDirectory(at: backupDirectory, withIntermediateDirectories: false)
            let same = MigrationBackupStorageIdentity(volumeUUID: "same-volume", domains: ["same-device"])
            XCTAssertThrowsError(try reopenedImporter.createIndependentBackup(completion: completion,
                into: backupDirectory, parentBookmark: nil, storage: { _ in same }))
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: backupDirectory.path).isEmpty)
            let storage: VerifiedPhoneArchiveImporter.BackupStorageResolver = { url in
                let isBackup = url.path == backupDirectory.path || url.path.hasPrefix(backupDirectory.path + "/")
                return .init(volumeUUID: isBackup ? "backup-volume" : "source-volume",
                    domains: [isBackup ? "usb-backup" : "usb-source"])
            }
            let backup = try reopenedImporter.createIndependentBackup(completion: completion,
                into: backupDirectory, parentBookmark: nil, storage: storage)
            let preview = try reopenedImporter.prepareSourceCleanupPreflight(backup: backup, storage: storage)
            XCTAssertEqual(preview.completionReceiptID, completion.id)
            XCTAssertEqual(preview.backupReceiptID, backup.id)
            XCTAssertEqual(preview.integrity, integrity)
            let sourceRequest = RemotePhoneCleanupRecheck(id: UUID(), hostID: completion.hostID,
                deviceID: completion.deviceID, migrationID: completion.migrationID,
                sourceInstallID: completion.sourceDeviceID, sourceEpoch: completion.sourceEpoch,
                scopeRevision: completion.scopeRevision, manifestSHA256: completion.manifestSHA256,
                completionReceiptID: completion.id, backupReceiptID: backup.id,
                candidateCount: preview.candidateMediaIDs.count,
                favoriteProtectedCount: preview.favoriteProtectedMediaIDs.count, createdAtMs: 1000,
                factSnapshotSHA256: completion.factSnapshotSHA256)
            let sourceReport = RemotePhoneCleanupSourceReport(id: UUID(), request: sourceRequest,
                checkedAtMs: 2000, verifiedItemCount: completion.itemCount)
            XCTAssertEqual(try reopenedImporter.recheckCopies(for: sourceReport, backup: backup, storage: storage).integrity, integrity)
            let originalReport = try JSONSerialization.jsonObject(with: JSONEncoder().encode(sourceReport)) as! [String: Any]
            for field in ["migrationID", "backupReceiptID", "completionReceiptID", "sourceInstallID", "sourceEpoch", "deviceID", "hostID", "manifestSHA256", "factSnapshotSHA256"] {
                var changed = originalReport
                var request = changed["request"] as! [String: Any]
                request[field] = field.hasSuffix("SHA256") ? String(repeating: "e", count: 64) : UUID().uuidString
                changed["request"] = request
                let invalid = try JSONDecoder().decode(RemotePhoneCleanupSourceReport.self,
                    from: JSONSerialization.data(withJSONObject: changed))
                XCTAssertThrowsError(try reopenedImporter.recheckCopies(for: invalid, backup: backup, storage: storage), field)
            }
            let expectedProtection = favoriteProtected || (observedFavoriteOverride ?? favoriteProtected)
            XCTAssertEqual(preview.favoriteProtectedMediaIDs, expectedProtection ? [item.mediaID] : [])
            XCTAssertEqual(preview.candidateMediaIDs, expectedProtection ? [] : [item.mediaID])
            XCTAssertEqual(try reopenedImporter.latestIndependentBackup(migrationID: header.migrationID), backup)
            XCTAssertEqual(try reopenedImporter.auditIndependentBackup(backup, storage: storage), integrity)
            let afterReboot: VerifiedPhoneArchiveImporter.BackupStorageResolver = { url in
                let isBackup = url.path == backupDirectory.path || url.path.hasPrefix(backupDirectory.path + "/")
                return .init(volumeUUID: isBackup ? "backup-volume" : "source-volume",
                    domains: [isBackup ? "new-usb-backup" : "new-usb-source"])
            }
            XCTAssertEqual(try reopenedImporter.auditIndependentBackup(backup, storage: afterReboot), integrity)
            XCTAssertThrowsError(try reopenedImporter.auditIndependentBackup(backup, storage: { url in
                let isBackup = url.path == backupDirectory.path || url.path.hasPrefix(backupDirectory.path + "/")
                return .init(volumeUUID: isBackup ? "backup-volume" : "source-volume", domains: ["shared-enclosure"])
            }))
            XCTAssertThrowsError(try reopenedImporter.auditIndependentBackup(backup, storage: { url in
                let isBackup = url.path == backupDirectory.path || url.path.hasPrefix(backupDirectory.path + "/")
                return .init(volumeUUID: isBackup ? "replaced-volume" : "source-volume",
                    domains: [isBackup ? "usb-backup" : "usb-source"])
            }))
            let copiedResource = URL(fileURLWithPath: backup.backupArchivePath).appendingPathComponent(try XCTUnwrap(resource.relativePath))
            let expected = try Data(contentsOf: copiedResource)
            try Data("damaged-backup".utf8).write(to: copiedResource)
            XCTAssertThrowsError(try reopenedImporter.auditIndependentBackup(backup, storage: storage))
            XCTAssertThrowsError(try reopenedImporter.prepareSourceCleanupPreflight(backup: backup, storage: storage))
            XCTAssertThrowsError(try reopenedImporter.recheckCopies(for: sourceReport, backup: backup, storage: storage))
            try expected.write(to: copiedResource)
            XCTAssertEqual(try reopenedImporter.auditIndependentBackup(backup, storage: storage), integrity)
        }
        if let catalog {
            try await restoredImporter.database.pool.write { db in
                try db.execute(sql: "UPDATE migration_import_apple_album_catalog SET catalog_json = ? WHERE migration_id = ?",
                    arguments: [Data("[]".utf8), header.migrationID.uuidString.lowercased()])
            }
            XCTAssertThrowsError(try reopenedImporter.auditCompletionReceipt(completion))
            try await restoredImporter.database.pool.write { db in
                try db.execute(sql: "UPDATE migration_import_apple_album_catalog SET catalog_json = ? WHERE migration_id = ?",
                    arguments: [try JSONEncoder().encode(catalog), header.migrationID.uuidString.lowercased()])
            }
            XCTAssertEqual(try reopenedImporter.auditCompletionReceipt(completion), integrity)
        }
        try Data("changed-recovery".utf8).write(
            to: recovery.restoredArchiveURL.appendingPathComponent(
                try XCTUnwrap(resource.relativePath)
            )
        )
        XCTAssertThrowsError(try reopenedImporter.auditValidationRecord(loadedValidation))
        XCTAssertThrowsError(try reopenedImporter.auditCompletionReceipt(completion))
        let wrongBinding = ImageAllMigrationFactSnapshot(
            sourceDeviceID: header.sourceDeviceID, sourceEpoch: header.sourceEpoch,
            scopeRevision: header.scopeRevision, snapshotSequence: 9,
            factWatermark: 9, items: facts.items,
            syncCheckpoint: .init(
                hostID: UUID(), deviceID: UUID(),
                acknowledgedScopeRevision: header.scopeRevision,
                acknowledgedSnapshotSequence: header.inventoryWatermark,
                tagChangeCursor: 0, collectionChangeCursor: 0,
                favoriteChangeCursor: 0,
                archiveManifestSHA256: String(repeating: "a", count: 64),
                sourceVerifiedAtMs: 1_001
            )
        )
        let wrongBindingURL = fixture.root.appendingPathComponent("wrong-binding.imageallfacts")
        try ImageAllMigrationFacts.write(wrongBinding, to: wrongBindingURL)
        XCTAssertThrowsError(try importer.reconcileFacts(
            from: wrongBindingURL, migrationID: header.migrationID,
            archiveRoot: imported.archiveURL
        )) { XCTAssertEqual($0 as? PhoneArchiveImportError, .factScopeMismatch) }
        XCTAssertThrowsError(try importer.verifyIndependentRecovery(
            migrationID: header.migrationID, archiveRoot: imported.archiveURL,
            into: recoveryDirectory
        )) { XCTAssertEqual($0 as? PhoneArchiveImportError, .recoveryDestinationNotEmpty) }
        try await fixture.database.pool.write { db in
            try db.execute(sql: """
                UPDATE migration_import_tag_decision SET tag_name = '被改动'
                WHERE media_id = ?
                """, arguments: [item.mediaID.uuidString.lowercased()])
        }
        XCTAssertThrowsError(try importer.auditImportedArchive(
            migrationID: header.migrationID, archiveRoot: imported.archiveURL
        )) { XCTAssertEqual($0 as? PhoneArchiveImportError, .catalogDiverged) }
    }

    func testImportPreservesMediaResourcesAndFactsAcrossRestartAndReplay() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let mediaID = UUID()
        let original = try fixture.resource("original", bytes: Data("original-photo".utf8))
        let pair = try fixture.resource("pairedVideo", bytes: Data("paired-video".utf8))
        let tagID = UUID()
        let collectionID = UUID()
        let header = fixture.header(count: 1, appleAlbumCoverage: .selectedAssetsOnly)
        let item = ImageAllMigrationItem(
            mediaID: mediaID, sourceLocalIdentifier: "phone-local-id",
            mediaKind: .image, createdAtMs: 1_000,
            favoriteTarget: true, observedFavorite: false, factRevision: 7,
            tagDecisions: [.init(tagID: tagID, tagName: "旅途", decision: .rejected)],
            collections: [.init(collectionID: collectionID, collectionName: "相册", included: true)],
            resources: [original, pair],
            appleAlbums: [.init(
                albumLocalIdentifier: "photos-album-1", albumTitle: "周末",
                folderPath: [.init(localIdentifier: "photos-folder-1", title: "出游")],
                sourceOrdinal: 4
            )]
        )
        try fixture.write(header: header, items: [item])
        let importer = VerifiedPhoneArchiveImporter(database: fixture.database)
        let receipt = try importer.importArchive(from: fixture.incoming, to: fixture.target)
        XCTAssertFalse(receipt.replayed)
        XCTAssertEqual(receipt.itemCount, 1)
        XCTAssertEqual(receipt.resourceCount, 2)
        XCTAssertEqual(try ImageAllMigrationArchive.verify(at: receipt.archiveURL).isComplete, true)
        XCTAssertEqual(try importer.auditImportedArchive(
            migrationID: header.migrationID, archiveRoot: receipt.archiveURL
        ).resourceCount, 2)
        let batch = try XCTUnwrap(importer.importedBatches().first)
        XCTAssertEqual(batch.id, header.migrationID)
        XCTAssertEqual(batch.itemCount, 1)
        XCTAssertEqual(batch.appleAlbumCoverage, .selectedAssetsOnly)
        let listed = try XCTUnwrap(importer.importedItems(migrationID: batch.id, offset: 0).first)
        XCTAssertEqual(listed.id, mediaID)
        XCTAssertEqual(listed.resourceCount, 2)
        XCTAssertEqual(listed.tagCount, 1)
        XCTAssertEqual(listed.collectionCount, 1)
        XCTAssertEqual(listed.appleAlbumCount, 1)
        try fixture.database.pool.read { db in
            XCTAssertEqual(try String.fetchOne(
                db, sql: "SELECT source_local_identifier FROM media_item WHERE id = ?",
                arguments: [mediaID.uuidString.lowercased()]
            ), "phone-local-id")
            XCTAssertEqual(try String.fetchOne(
                db, sql: "SELECT storage_kind FROM media_replica WHERE media_id = ?",
                arguments: [mediaID.uuidString.lowercased()]
            ), "macArchive")
            XCTAssertEqual(try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM media_asset_binding"
            ), 0)
        }
        let sourceLink = try XCTUnwrap(importer.sourceLinks(
            sourceInstallID: header.sourceDeviceID, sourceEpoch: header.sourceEpoch
        )[mediaID])
        XCTAssertEqual(sourceLink.migrationID, header.migrationID)
        let matchingProjection = RemoteLocalLibraryAsset(
            id: mediaID, localIdentifier: "phone-local-id", mediaKind: .image,
            createdAtMs: 1_000, observedFavorite: false, favoriteTarget: nil,
            tagDecisions: [], collections: []
        )
        XCTAssertTrue(sourceLink.matches(matchingProjection))
        XCTAssertFalse(sourceLink.matches(.init(
            id: mediaID, localIdentifier: "other-photo", mediaKind: .image,
            createdAtMs: 1_000, observedFavorite: false, favoriteTarget: nil,
            tagDecisions: [], collections: []
        )))
        XCTAssertFalse(sourceLink.matches(.init(
            id: mediaID, localIdentifier: "phone-local-id", mediaKind: .video,
            createdAtMs: 1_000, observedFavorite: false, favoriteTarget: nil,
            tagDecisions: [], collections: []
        )))
        XCTAssertTrue(try importer.sourceLinks(
            sourceInstallID: header.sourceDeviceID, sourceEpoch: UUID()
        ).isEmpty)
        XCTAssertTrue(try importer.sourceLinks(
            sourceInstallID: UUID(), sourceEpoch: header.sourceEpoch
        ).isEmpty)
        let opened = try importer.verifiedOriginalURL(
            migrationID: batch.id, mediaID: listed.id, archiveRoot: receipt.archiveURL
        )
        XCTAssertEqual(try Data(contentsOf: opened), Data("original-photo".utf8))

        try fixture.database.pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM migration_import_item"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM migration_import_resource"), 2)
            XCTAssertEqual(try String.fetchOne(
                db, sql: "SELECT decision FROM migration_import_tag_decision"
            ), "rejected")
            XCTAssertEqual(try String.fetchOne(
                db, sql: "SELECT collection_name FROM migration_import_collection"
            ), "相册")
            XCTAssertEqual(try String.fetchOne(
                db, sql: "SELECT album_title FROM migration_import_apple_album_member"
            ), "周末")
            XCTAssertEqual(try Int64.fetchOne(
                db, sql: "SELECT source_ordinal FROM migration_import_apple_album_member"
            ), 4)
            XCTAssertEqual(try Int.fetchOne(
                db, sql: "SELECT favorite_target FROM migration_import_item"
            ), 1)
        }
        let reopened = try CatalogDatabase.open(at: fixture.databaseURL)
        let replay = try VerifiedPhoneArchiveImporter(database: reopened).importArchive(
            from: fixture.incoming, to: fixture.target
        )
        XCTAssertTrue(replay.replayed)
        XCTAssertEqual(replay.archiveURL, receipt.archiveURL)
        XCTAssertEqual(try Data(contentsOf: fixture.incoming.appendingPathComponent(original.relativePath!)),
                       Data("original-photo".utf8))
        try FileManager.default.removeItem(at: fixture.incoming)
        XCTAssertEqual(try ImageAllMigrationArchive.verify(at: receipt.archiveURL).verifiedBytes,
                       Int64("original-photo".utf8.count + "paired-video".utf8.count))
        let offlineFacts = try importer.importedFacts(
            migrationID: header.migrationID, mediaID: mediaID
        )
        XCTAssertEqual(offlineFacts.tagDecisions.first?.tagName, "旅途")
        XCTAssertEqual(offlineFacts.collections.first?.collectionName, "相册")
        XCTAssertEqual(offlineFacts.appleAlbums.first?.albumTitle, "周末")
        XCTAssertEqual(offlineFacts.favoriteTarget, true)

        let recoveryTarget = fixture.root.appendingPathComponent("recovery", isDirectory: true)
        try FileManager.default.createDirectory(at: recoveryTarget, withIntermediateDirectories: true)
        let cleanCatalog = try CatalogDatabase.open(
            at: fixture.root.appendingPathComponent("recovered-catalog.sqlite")
        )
        let restored = try VerifiedPhoneArchiveImporter(database: cleanCatalog).importArchive(
            from: receipt.archiveURL, to: recoveryTarget
        )
        XCTAssertEqual(restored.manifestSHA256, receipt.manifestSHA256)
        XCTAssertEqual(try cleanCatalog.pool.read { db in
            try String.fetchOne(db, sql: "SELECT decision FROM migration_import_tag_decision")
        }, "rejected")
        XCTAssertEqual(try cleanCatalog.pool.read { db in
            try String.fetchOne(db, sql: "SELECT folder_path_json FROM migration_import_apple_album_member")
        }, "[{\"localIdentifier\":\"photos-folder-1\",\"title\":\"出游\"}]")
        XCTAssertEqual(try cleanCatalog.pool.read { db in
            try Int64.fetchOne(db, sql: "SELECT source_ordinal FROM migration_import_apple_album_member")
        }, 4)
        XCTAssertEqual(try ImageAllMigrationArchive.verify(at: restored.archiveURL).resourceCount, 2)
    }

    func testInterruptedAfterPublicationResumesWithoutReCopying() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let header = fixture.header(count: 1)
        let item = fixture.item(resource: try fixture.resource(
            "original", bytes: Data("recoverable-original".utf8)
        ))
        try fixture.write(header: header, items: [item])
        let importer = VerifiedPhoneArchiveImporter(database: fixture.database)
        enum Injected: Error { case stop }
        XCTAssertThrowsError(try importer.importArchive(
            from: fixture.incoming, to: fixture.target,
            afterPublication: { throw Injected.stop }
        ))
        XCTAssertEqual(try fixture.database.pool.read { db in
            try String.fetchOne(db, sql: "SELECT state FROM migration_import")
        }, "prepared")
        XCTAssertEqual(try fixture.database.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM media_replica")
        }, 0)
        XCTAssertTrue(try importer.sourceLinks(
            sourceInstallID: header.sourceDeviceID, sourceEpoch: header.sourceEpoch
        ).isEmpty)
        let receipt = try importer.importArchive(from: fixture.incoming, to: fixture.target)
        XCTAssertFalse(receipt.replayed)
        XCTAssertEqual(try fixture.database.pool.read { db in
            try String.fetchOne(db, sql: "SELECT state FROM migration_import")
        }, "catalogCommitted")
    }

    func testOriginalCannotOpenAfterPublishedResourceChanges() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let resource = try fixture.resource("original", bytes: Data("verified-original".utf8))
        let item = fixture.item(resource: resource)
        let header = fixture.header(count: 1)
        try fixture.write(header: header, items: [item])
        let importer = VerifiedPhoneArchiveImporter(database: fixture.database)
        let receipt = try importer.importArchive(from: fixture.incoming, to: fixture.target)
        try Data("changed-original".utf8).write(
            to: receipt.archiveURL.appendingPathComponent(try XCTUnwrap(resource.relativePath))
        )
        XCTAssertThrowsError(try importer.verifiedOriginalURL(
            migrationID: header.migrationID, mediaID: item.mediaID, archiveRoot: receipt.archiveURL
        ))
        XCTAssertThrowsError(try importer.verifiedGalleryOriginalURLs(
            migrationID: header.migrationID, archiveRoot: receipt.archiveURL
        ))
    }

    func testAuditRejectsMissingMediaReplicaBinding() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let item = fixture.item(resource: try fixture.resource(
            "original", bytes: Data("replica-binding".utf8)
        ))
        let header = fixture.header(count: 1)
        try fixture.write(header: header, items: [item])
        let importer = VerifiedPhoneArchiveImporter(database: fixture.database)
        let receipt = try importer.importArchive(from: fixture.incoming, to: fixture.target)
        try fixture.database.pool.write { db in
            try db.execute(
                sql: "DELETE FROM media_replica WHERE media_id = ?",
                arguments: [item.mediaID.uuidString.lowercased()]
            )
        }
        XCTAssertThrowsError(try importer.auditImportedArchive(
            migrationID: header.migrationID, archiveRoot: receipt.archiveURL
        )) { XCTAssertEqual($0 as? PhoneArchiveImportError, .catalogDiverged) }
    }

    func testUserConfirmedAssetBindingIsVersionedAndCannotClaimAnotherMedia() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = fixture.item(resource: try fixture.resource(
            "original", bytes: Data("first-phone-image".utf8)
        ))
        let second = ImageAllMigrationItem(
            mediaID: UUID(), sourceLocalIdentifier: "second-phone-local-id",
            mediaKind: .image, createdAtMs: nil,
            favoriteTarget: nil, observedFavorite: false, factRevision: 0,
            tagDecisions: [], collections: [], resources: [try fixture.resource(
                "original", bytes: Data("second-phone-image".utf8)
            )]
        )
        let header = fixture.header(count: 2)
        try fixture.write(header: header, items: [first, second])
        let importer = VerifiedPhoneArchiveImporter(database: fixture.database)
        _ = try importer.importArchive(from: fixture.incoming, to: fixture.target)
        let assetID = UUID()
        try DatabaseTestSupport.makeFolderSourceWithFileAsset(
            repository: CatalogRepository(database: fixture.database), assetID: assetID
        )
        XCTAssertTrue(try importer.assetBindingCandidates(
            migrationID: header.migrationID, mediaID: first.mediaID, search: "x"
        ).isEmpty)
        let candidate = try XCTUnwrap(importer.assetBindingCandidates(
            migrationID: header.migrationID, mediaID: first.mediaID, search: "photo.jpg"
        ).first)
        XCTAssertEqual(candidate.id, assetID)
        try fixture.database.pool.write { db in
            try db.execute(sql: """
                UPDATE asset SET content_revision = content_revision + 1 WHERE id = ?
                """, arguments: [assetID.uuidString.lowercased()])
        }
        XCTAssertThrowsError(try importer.confirmAssetBinding(
            migrationID: header.migrationID, mediaID: first.mediaID, candidate: candidate
        )) { XCTAssertEqual($0 as? PhoneArchiveImportError, .assetBindingCandidateChanged) }
        let refreshedCandidate = try XCTUnwrap(importer.assetBindingCandidates(
            migrationID: header.migrationID, mediaID: first.mediaID, search: "photo.jpg"
        ).first)
        let firstReceipt = try importer.confirmAssetBinding(
            migrationID: header.migrationID, mediaID: first.mediaID, candidate: refreshedCandidate
        )
        XCTAssertFalse(firstReceipt.replayed)
        XCTAssertTrue(try importer.confirmAssetBinding(
            migrationID: header.migrationID, mediaID: first.mediaID, candidate: refreshedCandidate
        ).replayed)
        XCTAssertThrowsError(try importer.confirmAssetBinding(
            migrationID: header.migrationID, mediaID: second.mediaID, candidate: refreshedCandidate
        )) { XCTAssertEqual($0 as? PhoneArchiveImportError, .assetAlreadyBound) }
        let imported = try importer.importedItems(migrationID: header.migrationID, offset: 0)
        XCTAssertEqual(imported.first { $0.id == first.mediaID }?.assetBindingCount, 1)
        XCTAssertEqual(imported.first { $0.id == second.mediaID }?.assetBindingCount, 0)
        let bound = try importer.boundAssets(migrationID: header.migrationID, mediaID: first.mediaID)
        XCTAssertEqual(bound.map(\.id), [assetID])
        XCTAssertEqual(bound.first?.evidenceKind, "userConfirmed")
        let confirmationID = try XCTUnwrap(bound.first?.confirmationEventID)
        try fixture.database.pool.read { db in
            XCTAssertEqual(try String.fetchOne(
                db, sql: "SELECT evidence_kind FROM media_asset_binding WHERE asset_id = ?",
                arguments: [assetID.uuidString.lowercased()]
            ), "userConfirmed")
        }
        XCTAssertFalse(try importer.revokeAssetBinding(
            migrationID: header.migrationID, mediaID: first.mediaID,
            assetID: assetID, confirmationEventID: confirmationID
        ).replayed)
        XCTAssertTrue(try importer.revokeAssetBinding(
            migrationID: header.migrationID, mediaID: first.mediaID,
            assetID: assetID, confirmationEventID: confirmationID
        ).replayed)
        XCTAssertTrue(try importer.boundAssets(
            migrationID: header.migrationID, mediaID: first.mediaID
        ).isEmpty)
        XCTAssertFalse(try importer.confirmAssetBinding(
            migrationID: header.migrationID, mediaID: first.mediaID,
            candidate: refreshedCandidate
        ).replayed)
        XCTAssertThrowsError(try importer.revokeAssetBinding(
            migrationID: header.migrationID, mediaID: first.mediaID,
            assetID: assetID, confirmationEventID: confirmationID
        )) { XCTAssertEqual($0 as? PhoneArchiveImportError, .assetBindingCandidateChanged) }
        try fixture.database.pool.read { db in
            XCTAssertEqual(try String.fetchAll(db, sql: """
                SELECT event_kind FROM media_asset_binding_event
                WHERE media_id = ? AND asset_id = ? ORDER BY sequence
                """, arguments: [first.mediaID.uuidString.lowercased(), assetID.uuidString.lowercased()]
            ), ["confirmed", "revoked", "confirmed"])
        }
        try fixture.database.pool.write { db in
            try db.execute(sql: "UPDATE asset SET availability = 'missing' WHERE id = ?",
                           arguments: [assetID.uuidString.lowercased()])
        }
        XCTAssertThrowsError(try importer.confirmAssetBinding(
            migrationID: header.migrationID, mediaID: first.mediaID, candidate: refreshedCandidate
        )) { XCTAssertEqual($0 as? PhoneArchiveImportError, .assetBindingCandidateChanged) }
        let currentConfirmation = try XCTUnwrap(importer.boundAssets(
            migrationID: header.migrationID, mediaID: first.mediaID
        ).first?.confirmationEventID)
        try fixture.database.pool.write { db in
            try db.execute(sql: "DELETE FROM media_asset_binding_event WHERE id = ?",
                           arguments: [currentConfirmation.uuidString.lowercased()])
        }
        XCTAssertThrowsError(try importer.boundAssets(
            migrationID: header.migrationID, mediaID: first.mediaID
        )) { XCTAssertEqual($0 as? PhoneArchiveImportError, .catalogDiverged) }
    }

    func testBoundAssetFactComparisonKeepsTagIdentityAndSourceFactsSeparate() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let sharedID = UUID()
        let conflictingDecisionID = UUID()
        let missingDecisionID = UUID()
        let phoneAliasID = UUID()
        let macAliasID = UUID()
        let phoneMissingID = UUID()
        let macOnlyID = UUID()
        let item = ImageAllMigrationItem(
            mediaID: UUID(), sourceLocalIdentifier: "phone-comparison",
            mediaKind: .image, createdAtMs: nil,
            favoriteTarget: true, observedFavorite: false, factRevision: 1,
            tagDecisions: [
                .init(tagID: sharedID, tagName: "Trip", decision: .accepted),
                .init(tagID: conflictingDecisionID, tagName: "City", decision: .rejected),
                .init(tagID: missingDecisionID, tagName: "Walk", decision: .accepted),
                .init(tagID: phoneAliasID, tagName: "Beach", decision: .rejected),
                .init(tagID: phoneMissingID, tagName: "New", decision: .accepted),
            ],
            collections: [.init(collectionID: UUID(), collectionName: "旅途", included: true)],
            resources: [try fixture.resource("original", bytes: Data("comparison".utf8))]
        )
        let header = fixture.header(count: 1)
        try fixture.write(header: header, items: [item])
        let importer = VerifiedPhoneArchiveImporter(database: fixture.database)
        _ = try importer.importArchive(from: fixture.incoming, to: fixture.target)
        let assetID = UUID()
        try DatabaseTestSupport.makeFolderSourceWithFileAsset(
            repository: CatalogRepository(database: fixture.database), assetID: assetID
        )
        try fixture.database.pool.write { db in
            for (id, name, normalized) in [
                (sharedID, "Trip", "trip"),
                (conflictingDecisionID, "City", "city"),
                (missingDecisionID, "Walk", "walk"),
                (macAliasID, "Beach", "beach"),
                (macOnlyID, "Mac only", "mac only"),
            ] {
                try db.execute(sql: """
                    INSERT INTO tag (id, name, normalized_name, state,
                                     created_at_ms, updated_at_ms)
                    VALUES (?, ?, ?, 'active', 1, 1)
                    """, arguments: [id.uuidString.lowercased(), name, normalized])
            }
            for (id, decision) in [(sharedID, "accepted"),
                                   (conflictingDecisionID, "accepted"),
                                   (macAliasID, "accepted"),
                                   (macOnlyID, "rejected")] {
                try db.execute(sql: """
                    INSERT INTO asset_tag_decision (asset_id, tag_id, decision, updated_at_ms)
                    VALUES (?, ?, ?, 1)
                    """, arguments: [assetID.uuidString.lowercased(), id.uuidString.lowercased(), decision])
            }
            try db.execute(sql: """
                INSERT INTO asset_favorite_state (
                    asset_id, desired_value, sync_status, intent_revision,
                    requested_at_ms, updated_at_ms
                ) VALUES (?, 0, 'localOnly', 0, 1, 1)
                """, arguments: [assetID.uuidString.lowercased()])
        }
        let candidate = try XCTUnwrap(importer.assetBindingCandidates(
            migrationID: header.migrationID, mediaID: item.mediaID, search: "photo.jpg"
        ).first)
        _ = try importer.confirmAssetBinding(
            migrationID: header.migrationID, mediaID: item.mediaID, candidate: candidate
        )
        let compared = try importer.compareBoundAssetFacts(
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID
        )
        XCTAssertEqual(compared.sourceInstallID, fixture.sourceDeviceID)
        XCTAssertEqual(compared.sourceEpoch, fixture.sourceEpoch)
        XCTAssertEqual(compared.bindingConfirmationEventID, try XCTUnwrap(
            importer.boundAssets(migrationID: header.migrationID, mediaID: item.mediaID)
                .first?.confirmationEventID
        ))
        let exactTag = try XCTUnwrap(compared.tags.first { $0.phoneTagID == sharedID })
        XCTAssertEqual(try importer.validateBoundMacTagDecision(
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID,
            expectedComparison: compared, expectedTag: exactTag
        ), .accepted)
        XCTAssertEqual(compared.tags.first { $0.phoneTagID == sharedID }?.state, .same)
        XCTAssertEqual(compared.tags.first { $0.phoneTagID == conflictingDecisionID }?.state, .decisionDiffers)
        XCTAssertEqual(compared.tags.first { $0.phoneTagID == missingDecisionID }?.state, .macDecisionMissing)
        XCTAssertEqual(compared.tags.first { $0.phoneTagID == phoneAliasID }?.state, .nameAliasRequired)
        XCTAssertEqual(compared.tags.first { $0.phoneTagID == phoneMissingID }?.state, .macTagMissing)
        XCTAssertEqual(compared.macOnlyTags.map(\.tagID), [macOnlyID])
        XCTAssertEqual(compared.phoneFavoriteTarget, true)
        XCTAssertEqual(compared.macFavoriteTarget, false)
        XCTAssertEqual(compared.phoneCollectionNames, ["旅途"])
        let aliasCandidate = try XCTUnwrap(compared.tags.first {
            $0.phoneTagID == phoneAliasID
        })
        let aliasRevision = try XCTUnwrap(aliasCandidate.macTagUpdatedAtMs)
        XCTAssertThrowsError(try importer.confirmTagAlias(
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID,
            phoneTagID: phoneAliasID, phoneTagName: "Beach", macTagID: sharedID,
            macTagUpdatedAtMs: 1,
            expectedFactSnapshotSequence: compared.factSnapshotSequence
        )) { XCTAssertEqual($0 as? PhoneArchiveImportError, .tagAliasAlreadyMapped) }
        try fixture.database.pool.write { db in
            try db.execute(sql: "UPDATE tag SET updated_at_ms = 2 WHERE id = ?",
                           arguments: [macAliasID.uuidString.lowercased()])
        }
        XCTAssertThrowsError(try importer.confirmTagAlias(
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID,
            phoneTagID: phoneAliasID, phoneTagName: "Beach", macTagID: macAliasID,
            macTagUpdatedAtMs: aliasRevision,
            expectedFactSnapshotSequence: compared.factSnapshotSequence
        )) { XCTAssertEqual($0 as? PhoneArchiveImportError, .tagAliasCandidateChanged) }
        let refreshed = try importer.compareBoundAssetFacts(
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID
        )
        let refreshedAlias = try XCTUnwrap(refreshed.tags.first {
            $0.phoneTagID == phoneAliasID
        })
        let currentRevision = try XCTUnwrap(refreshedAlias.macTagUpdatedAtMs)
        XCTAssertFalse(try importer.confirmTagAlias(
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID,
            phoneTagID: phoneAliasID, phoneTagName: "Beach", macTagID: macAliasID,
            macTagUpdatedAtMs: currentRevision,
            expectedFactSnapshotSequence: refreshed.factSnapshotSequence
        ).replayed)
        XCTAssertTrue(try importer.confirmTagAlias(
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID,
            phoneTagID: phoneAliasID, phoneTagName: "Beach", macTagID: macAliasID,
            macTagUpdatedAtMs: currentRevision,
            expectedFactSnapshotSequence: refreshed.factSnapshotSequence
        ).replayed)
        let mapped = try importer.compareBoundAssetFacts(
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID
        )
        let mappedAlias = try XCTUnwrap(mapped.tags.first { $0.phoneTagID == phoneAliasID })
        XCTAssertEqual(mappedAlias.state, .decisionDiffers)
        XCTAssertEqual(mappedAlias.macTagID, macAliasID)
        XCTAssertEqual(try importer.validateBoundMacTagDecision(
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID,
            expectedComparison: mapped, expectedTag: mappedAlias
        ), .accepted)
        let outboundOperationID = UUID()
        let sharedBeforeOutbound = RemoteLocalLibrarySyncStore.SharedTagFact(
            assetID: item.mediaID, tagID: phoneAliasID, tagName: "Beach",
            decision: .rejected, revision: 1
        )
        let prepared = try importer.prepareOutboundMacTagDecision(
            operationID: outboundOperationID,
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID,
            expectedComparison: mapped, expectedTag: mappedAlias,
            phoneDeviceID: UUID(), phoneScopeRevision: 1,
            sharedFact: sharedBeforeOutbound, timestampMs: 5
        )
        XCTAssertEqual(prepared.state, .prepared)
        XCTAssertThrowsError(try importer.prepareOutboundMacTagDecision(
            operationID: UUID(),
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID,
            expectedComparison: mapped, expectedTag: mappedAlias,
            phoneDeviceID: prepared.phoneDeviceID, phoneScopeRevision: 1,
            sharedFact: sharedBeforeOutbound, timestampMs: 5
        )) { XCTAssertEqual($0 as? PhoneArchiveImportError, .tagSyncPending) }
        let reopenedCatalog = try CatalogDatabase.open(at: fixture.databaseURL)
        let reopenedImporter = VerifiedPhoneArchiveImporter(database: reopenedCatalog)
        XCTAssertEqual(try reopenedImporter.outboundTagIntents(
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID
        ).map(\.id), [outboundOperationID])
        let outboundReceipt = RemoteLocalLibrarySyncStore.MacTagOperationReceipt(
            operationID: outboundOperationID, deviceID: prepared.phoneDeviceID,
            installID: fixture.sourceDeviceID, sourceEpoch: fixture.sourceEpoch,
            scopeRevision: 1, assetID: item.mediaID, tagID: phoneAliasID,
            createdTagName: nil, decision: .accepted, expectedRevision: 1,
            resultingRevision: 2, changeSequence: 1
        )
        let committed = try reopenedImporter.finalizeOutboundMacTagDecision(
            operationID: outboundOperationID, receipt: outboundReceipt,
            timestampMs: 6
        )
        XCTAssertEqual(committed.state, .committed)
        XCTAssertEqual(committed.phoneResultingRevision, 2)
        XCTAssertEqual(try importer.outboundTagIntents(
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID
        ).count, 0)
        let phoneDeviceID = UUID()
        let applyOperationID = UUID()
        let sharedRejection = RemoteLocalLibrarySyncStore.SharedTagFact(
            assetID: item.mediaID, tagID: phoneAliasID, tagName: "Beach",
            decision: .rejected, revision: 2
        )
        let applied = try importer.applySharedPhoneTagDecisionToBoundAsset(
            operationID: applyOperationID,
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID,
            expectedComparison: mapped, expectedTag: mappedAlias,
            phoneDeviceID: phoneDeviceID, phoneScopeRevision: 1,
            sharedFact: sharedRejection, timestampMs: 2
        )
        XCTAssertFalse(applied.replayed)
        XCTAssertEqual(applied.decision, .rejected)
        XCTAssertEqual(applied.macDecisionRevision, 2)
        XCTAssertTrue(try importer.applySharedPhoneTagDecisionToBoundAsset(
            operationID: applyOperationID,
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID,
            expectedComparison: mapped, expectedTag: mappedAlias,
            phoneDeviceID: phoneDeviceID, phoneScopeRevision: 1,
            sharedFact: sharedRejection, timestampMs: 2
        ).replayed)
        XCTAssertThrowsError(try importer.applySharedPhoneTagDecisionToBoundAsset(
            operationID: applyOperationID,
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID,
            expectedComparison: mapped, expectedTag: mappedAlias,
            phoneDeviceID: phoneDeviceID, phoneScopeRevision: 1,
            sharedFact: .init(
                assetID: item.mediaID, tagID: phoneAliasID, tagName: "Beach",
                decision: .accepted, revision: 2
            ), timestampMs: 2
        )) { XCTAssertEqual($0 as? PhoneArchiveImportError, .tagSyncCandidateChanged) }
        XCTAssertThrowsError(try importer.applySharedPhoneTagDecisionToBoundAsset(
            operationID: UUID(),
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID,
            expectedComparison: mapped, expectedTag: mappedAlias,
            phoneDeviceID: phoneDeviceID, phoneScopeRevision: 1,
            sharedFact: sharedRejection, timestampMs: 3
        )) { XCTAssertEqual($0 as? PhoneArchiveImportError, .tagSyncCandidateChanged) }
        let afterRejection = try importer.compareBoundAssetFacts(
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID
        )
        let clearCandidate = try XCTUnwrap(afterRejection.tags.first {
            $0.phoneTagID == phoneAliasID
        })
        let cleared = try importer.applySharedPhoneTagDecisionToBoundAsset(
            operationID: UUID(),
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID,
            expectedComparison: afterRejection, expectedTag: clearCandidate,
            phoneDeviceID: phoneDeviceID, phoneScopeRevision: 1,
            sharedFact: .init(
                assetID: item.mediaID, tagID: phoneAliasID, tagName: "Beach",
                decision: .cleared, revision: 3
            ), timestampMs: 3
        )
        XCTAssertEqual(cleared.macDecisionRevision, 3)
        try fixture.database.pool.read { db in
            XCTAssertNil(try String.fetchOne(db, sql: """
                SELECT decision FROM asset_tag_decision
                WHERE asset_id = ? AND tag_id = ?
                """, arguments: [assetID.uuidString.lowercased(),
                                 macAliasID.uuidString.lowercased()]))
            XCTAssertEqual(try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM phone_tag_mac_application_event
                WHERE asset_id = ? AND mac_tag_id = ?
                """, arguments: [assetID.uuidString.lowercased(),
                                 macAliasID.uuidString.lowercased()]), 2)
        }
        let afterClear = try importer.compareBoundAssetFacts(
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID
        )
        let missingDecision = try XCTUnwrap(afterClear.tags.first {
            $0.phoneTagID == phoneAliasID
        })
        XCTAssertEqual(missingDecision.state, .macDecisionMissing)
        let accepted = try importer.applySharedPhoneTagDecisionToBoundAsset(
            operationID: UUID(),
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID,
            expectedComparison: afterClear, expectedTag: missingDecision,
            phoneDeviceID: phoneDeviceID, phoneScopeRevision: 1,
            sharedFact: .init(
                assetID: item.mediaID, tagID: phoneAliasID, tagName: "Beach",
                decision: .accepted, revision: 4
            ), timestampMs: 4
        )
        XCTAssertEqual(accepted.macDecisionRevision, 4)
        XCTAssertThrowsError(try importer.validateBoundMacTagDecision(
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID,
            expectedComparison: mapped, expectedTag: mappedAlias
        )) { XCTAssertEqual($0 as? PhoneArchiveImportError, .tagSyncCandidateChanged) }
        let aliasConfirmation = try XCTUnwrap(mappedAlias.aliasConfirmationEventID)
        try fixture.database.pool.write { db in
            try db.execute(sql: """
                UPDATE tag SET name = 'Coast', normalized_name = 'coast', updated_at_ms = 3
                WHERE id = ?
                """, arguments: [macAliasID.uuidString.lowercased()])
        }
        XCTAssertEqual(try importer.compareBoundAssetFacts(
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID
        ).tags.first { $0.phoneTagID == phoneAliasID }?.state, .nameDiffers)
        try fixture.database.pool.write { db in
            try db.execute(sql: """
                UPDATE tag SET name = 'Beach', normalized_name = 'beach', updated_at_ms = 4
                WHERE id = ?
                """, arguments: [macAliasID.uuidString.lowercased()])
        }
        XCTAssertFalse(try importer.revokeTagAlias(
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID,
            phoneTagID: phoneAliasID, macTagID: macAliasID,
            confirmationEventID: aliasConfirmation
        ).replayed)
        XCTAssertTrue(try importer.revokeTagAlias(
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID,
            phoneTagID: phoneAliasID, macTagID: macAliasID,
            confirmationEventID: aliasConfirmation
        ).replayed)
        XCTAssertEqual(try importer.compareBoundAssetFacts(
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID
        ).tags.first { $0.phoneTagID == phoneAliasID }?.state, .nameAliasRequired)
        XCTAssertFalse(try importer.confirmTagAlias(
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID,
            phoneTagID: phoneAliasID, phoneTagName: "Beach", macTagID: macAliasID,
            macTagUpdatedAtMs: 4,
            expectedFactSnapshotSequence: refreshed.factSnapshotSequence
        ).replayed)
        XCTAssertThrowsError(try importer.revokeTagAlias(
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID,
            phoneTagID: phoneAliasID, macTagID: macAliasID,
            confirmationEventID: aliasConfirmation
        )) { XCTAssertEqual($0 as? PhoneArchiveImportError, .tagAliasCandidateChanged) }
        try fixture.database.pool.read { db in
            XCTAssertEqual(try String.fetchAll(db, sql: """
                SELECT event_kind FROM phone_tag_alias_event
                WHERE phone_tag_id = ? ORDER BY sequence
                """, arguments: [phoneAliasID.uuidString.lowercased()]),
                ["confirmed", "revoked", "confirmed"])
        }
        let confirmationID = try XCTUnwrap(importer.boundAssets(
            migrationID: header.migrationID, mediaID: item.mediaID
        ).first?.confirmationEventID)
        let beforeRebinding = try importer.compareBoundAssetFacts(
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID
        )
        _ = try importer.revokeAssetBinding(
            migrationID: header.migrationID, mediaID: item.mediaID,
            assetID: assetID, confirmationEventID: confirmationID
        )
        XCTAssertThrowsError(try importer.compareBoundAssetFacts(
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID
        )) { XCTAssertEqual($0 as? PhoneArchiveImportError, .assetBindingCandidateChanged) }
        let reboundCandidate = try XCTUnwrap(importer.assetBindingCandidates(
            migrationID: header.migrationID, mediaID: item.mediaID, search: "photo.jpg"
        ).first)
        _ = try importer.confirmAssetBinding(
            migrationID: header.migrationID, mediaID: item.mediaID,
            candidate: reboundCandidate
        )
        XCTAssertThrowsError(try importer.validateBoundMacTagDecision(
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID,
            expectedComparison: beforeRebinding,
            expectedTag: try XCTUnwrap(beforeRebinding.tags.first {
                $0.phoneTagID == sharedID
            })
        )) { XCTAssertEqual($0 as? PhoneArchiveImportError, .tagSyncCandidateChanged) }
    }

    func testFactSnapshotReconcilesExactBatchAndRejectsStaleOrChangedReplay() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let item = fixture.item(resource: try fixture.resource(
            "original", bytes: Data("facts-original".utf8)
        ))
        let header = fixture.header(count: 1)
        try fixture.write(header: header, items: [item])
        let importer = VerifiedPhoneArchiveImporter(database: fixture.database)
        let published = try importer.importArchive(from: fixture.incoming, to: fixture.target)
        let factsURL = fixture.root.appendingPathComponent("facts.imageallfacts")
        let tag = ImageAllMigrationTagDecision(
            tagID: UUID(), tagName: "旅行", decision: .rejected
        )
        let collection = ImageAllMigrationCollectionMembership(
            collectionID: UUID(), collectionName: "夏天", included: true
        )
        func snapshot(
            sequence: Int64, mediaID: UUID = item.mediaID,
            tags: [ImageAllMigrationTagDecision] = [tag],
            collections: [ImageAllMigrationCollectionMembership] = [collection]
        ) -> ImageAllMigrationFactSnapshot {
            ImageAllMigrationFactSnapshot(
                sourceDeviceID: fixture.sourceDeviceID, sourceEpoch: fixture.sourceEpoch,
                scopeRevision: 1, snapshotSequence: sequence, factWatermark: sequence + 2,
                items: [.init(
                    mediaID: mediaID, observedFavorite: true, favoriteTarget: true,
                    tagDecisions: tags, collections: collections
                )]
            )
        }
        try ImageAllMigrationFacts.write(snapshot(sequence: 8), to: factsURL)
        let applied = try importer.reconcileFacts(from: factsURL, migrationID: header.migrationID)
        XCTAssertFalse(applied.replayed)
        XCTAssertEqual(applied.itemCount, 1)
        XCTAssertTrue(try importer.reconcileFacts(
            from: factsURL, migrationID: header.migrationID
        ).replayed)
        XCTAssertEqual(try fixture.database.pool.read { db in
            try String.fetchOne(db, sql: "SELECT decision FROM migration_import_tag_decision")
        }, "rejected")
        XCTAssertEqual(try fixture.database.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT favorite_target FROM migration_import_item")
        }, 1)

        try ImageAllMigrationFacts.write(snapshot(sequence: 7), to: factsURL)
        XCTAssertThrowsError(try importer.reconcileFacts(
            from: factsURL, migrationID: header.migrationID
        )) { XCTAssertEqual($0 as? PhoneArchiveImportError, .staleFactSnapshot) }
        try ImageAllMigrationFacts.write(snapshot(sequence: 8, tags: []), to: factsURL)
        XCTAssertThrowsError(try importer.reconcileFacts(
            from: factsURL, migrationID: header.migrationID
        )) { XCTAssertEqual($0 as? PhoneArchiveImportError, .factSnapshotConflict) }
        try ImageAllMigrationFacts.write(snapshot(sequence: 9, mediaID: UUID()), to: factsURL)
        XCTAssertThrowsError(try importer.reconcileFacts(
            from: factsURL, migrationID: header.migrationID
        )) { XCTAssertEqual($0 as? PhoneArchiveImportError, .factScopeMismatch) }

        let latestTag = ImageAllMigrationTagDecision(
            tagID: UUID(), tagName: "最新", decision: .accepted
        )
        try ImageAllMigrationFacts.write(
            snapshot(sequence: 9, tags: [latestTag], collections: []), to: factsURL
        )
        _ = try importer.reconcileFacts(from: factsURL, migrationID: header.migrationID)
        try fixture.database.pool.read { db in
            XCTAssertEqual(try String.fetchOne(
                db, sql: "SELECT tag_name FROM migration_import_tag_decision"
            ), "最新")
            XCTAssertEqual(try Int.fetchOne(
                db, sql: "SELECT count(*) FROM migration_import_collection"
            ), 0)
            XCTAssertEqual(try Int64.fetchOne(
                db, sql: "SELECT fact_snapshot_sequence FROM migration_import"
            ), 9)
        }
        XCTAssertNotNil(try ImageAllMigrationArchive.verify(
            at: published.archiveURL
        ).factsSHA256)
        try FileManager.default.removeItem(at: fixture.incoming)
        let recovery = fixture.root.appendingPathComponent("fact-recovery", isDirectory: true)
        try FileManager.default.createDirectory(at: recovery, withIntermediateDirectories: true)
        let clean = try CatalogDatabase.open(at: fixture.root.appendingPathComponent("clean-facts.sqlite"))
        let restored = try VerifiedPhoneArchiveImporter(database: clean).importArchive(
            from: published.archiveURL, to: recovery
        )
        XCTAssertEqual(restored.resourceCount, 1)
        let recoveredOriginal = try VerifiedPhoneArchiveImporter(database: clean)
            .verifiedOriginalURL(
                migrationID: header.migrationID, mediaID: item.mediaID,
                archiveRoot: restored.archiveURL
            )
        XCTAssertEqual(try Data(contentsOf: recoveredOriginal), Data("facts-original".utf8))
        try clean.pool.read { db in
            XCTAssertEqual(try Int64.fetchOne(
                db, sql: "SELECT fact_snapshot_sequence FROM migration_import"
            ), 9)
            XCTAssertEqual(try String.fetchOne(
                db, sql: "SELECT tag_name FROM migration_import_tag_decision"
            ), "最新")
            XCTAssertEqual(try String.fetchOne(
                db, sql: "SELECT decision FROM migration_import_tag_decision"
            ), "accepted")
            XCTAssertEqual(try Int.fetchOne(
                db, sql: "SELECT favorite_target FROM migration_import_item"
            ), 1)
        }
        let sidecar = try XCTUnwrap(ImageAllMigrationFacts.latestPublishedURL(
            in: published.archiveURL
        ))
        try Data("changed".utf8).write(to: sidecar)
        XCTAssertThrowsError(try ImageAllMigrationArchive.verify(at: published.archiveURL))
    }

    func testFactScopeMismatchDoesNotPublishOrMutateCatalog() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = fixture.item(resource: try fixture.resource(
            "original", bytes: Data("first".utf8)
        ))
        let second = ImageAllMigrationItem(
            mediaID: UUID(), sourceLocalIdentifier: "phone-second", mediaKind: .image,
            createdAtMs: nil, favoriteTarget: nil, observedFavorite: false,
            factRevision: 0, tagDecisions: [], collections: [],
            resources: [try fixture.resource("original", bytes: Data("second".utf8))]
        )
        let header = fixture.header(count: 2)
        try fixture.write(header: header, items: [first, second])
        let importer = VerifiedPhoneArchiveImporter(database: fixture.database)
        let published = try importer.importArchive(from: fixture.incoming, to: fixture.target)
        let changed = ImageAllMigrationFactItem(
            mediaID: first.mediaID, observedFavorite: true, favoriteTarget: true,
            tagDecisions: [.init(tagID: UUID(), tagName: "新增", decision: .accepted)],
            collections: []
        )
        let unknown = ImageAllMigrationFactItem(
            mediaID: UUID(), observedFavorite: false, favoriteTarget: nil,
            tagDecisions: [], collections: []
        )
        let snapshot = ImageAllMigrationFactSnapshot(
            sourceDeviceID: fixture.sourceDeviceID, sourceEpoch: fixture.sourceEpoch,
            scopeRevision: 1, snapshotSequence: 8, factWatermark: 9,
            items: [changed, unknown]
        )
        let factsURL = fixture.root.appendingPathComponent("wrong-facts.imageallfacts")
        try ImageAllMigrationFacts.write(snapshot, to: factsURL)
        XCTAssertThrowsError(try importer.reconcileFacts(
            from: factsURL, migrationID: header.migrationID
        )) { XCTAssertEqual($0 as? PhoneArchiveImportError, .factScopeMismatch) }
        try fixture.database.pool.read { db in
            XCTAssertEqual(try Int.fetchOne(
                db, sql: "SELECT count(*) FROM migration_import_tag_decision"
            ), 0)
            XCTAssertEqual(try Int.fetchOne(
                db, sql: "SELECT count(*) FROM migration_import_item WHERE favorite_target IS NOT NULL"
            ), 0)
            XCTAssertEqual(try Int64.fetchOne(
                db, sql: "SELECT fact_snapshot_sequence FROM migration_import"
            ), 0)
        }
        XCTAssertNil(try ImageAllMigrationArchive.verify(
            at: published.archiveURL
        ).factsSHA256)
    }

    func testFactSidecarPublishedBeforeCatalogCommitRecoversOnArchiveReplay() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let item = fixture.item(resource: try fixture.resource(
            "original", bytes: Data("recover-facts".utf8)
        ))
        let header = fixture.header(count: 1)
        try fixture.write(header: header, items: [item])
        let importer = VerifiedPhoneArchiveImporter(database: fixture.database)
        let published = try importer.importArchive(from: fixture.incoming, to: fixture.target)
        let facts = ImageAllMigrationFactSnapshot(
            sourceDeviceID: fixture.sourceDeviceID, sourceEpoch: fixture.sourceEpoch,
            scopeRevision: 1, snapshotSequence: 8, factWatermark: 9,
            items: [.init(
                mediaID: item.mediaID, observedFavorite: true, favoriteTarget: true,
                tagDecisions: [], collections: []
            )]
        )
        let url = fixture.root.appendingPathComponent("interrupted.imageallfacts")
        try ImageAllMigrationFacts.write(facts, to: url)
        enum Injected: Error { case stop }
        XCTAssertThrowsError(try importer.reconcileFacts(
            from: url, migrationID: header.migrationID,
            afterFactPublication: { throw Injected.stop }
        ))
        XCTAssertEqual(try fixture.database.pool.read { db in
            try Int64.fetchOne(db, sql: "SELECT fact_snapshot_sequence FROM migration_import")
        }, 0)
        XCTAssertNotNil(try ImageAllMigrationArchive.verify(
            at: published.archiveURL
        ).factsSHA256)
        XCTAssertTrue(try importer.importArchive(
            from: fixture.incoming, to: fixture.target
        ).replayed)
        XCTAssertEqual(try fixture.database.pool.read { db in
            try Int64.fetchOne(db, sql: "SELECT fact_snapshot_sequence FROM migration_import")
        }, 8)
        XCTAssertEqual(try fixture.database.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT favorite_target FROM migration_import_item")
        }, 1)
    }

    func testMissingOriginalCannotPublishOrCreateImportJournal() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let item = fixture.item(resource: .init(
            id: UUID(), role: "original", version: 1,
            uniformTypeIdentifier: "public.jpeg", required: true,
            status: .notLocal, relativePath: nil, byteCount: nil, sha256: nil
        ))
        try fixture.write(header: fixture.header(count: 1), items: [item])
        let importer = VerifiedPhoneArchiveImporter(database: fixture.database)
        XCTAssertThrowsError(try importer.importArchive(from: fixture.incoming, to: fixture.target)) {
            XCTAssertEqual($0 as? PhoneArchiveImportError, .incompleteArchive)
        }
        XCTAssertEqual(try fixture.database.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM migration_import")
        }, 0)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: fixture.target.path).isEmpty)
    }

    func testSecondMigrationForSamePhoneMediaIdentityRequiresReconciliation() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let item = fixture.item(resource: try fixture.resource(
            "original", bytes: Data("same-source-media".utf8)
        ))
        try fixture.write(header: fixture.header(count: 1), items: [item])
        let importer = VerifiedPhoneArchiveImporter(database: fixture.database)
        _ = try importer.importArchive(from: fixture.incoming, to: fixture.target)

        let second = fixture.root.appendingPathComponent("second", isDirectory: true)
        try FileManager.default.copyItem(at: fixture.incoming, to: second)
        try FileManager.default.removeItem(
            at: second.appendingPathComponent(ImageAllMigrationArchive.manifestFilename)
        )
        try ImageAllMigrationArchive.write(
            header: fixture.header(count: 1), items: [item], to: second
        )
        XCTAssertThrowsError(try importer.importArchive(from: second, to: fixture.target)) {
            XCTAssertEqual($0 as? PhoneArchiveImportError, .migrationIdentityConflict)
        }
        XCTAssertEqual(try fixture.database.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM migration_import_item")
        }, 1)
    }

    func testDifferentPhoneInstallCannotClaimExistingGlobalMediaID() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let item = fixture.item(resource: try fixture.resource(
            "original", bytes: Data("same-bytes-do-not-merge-identity".utf8)
        ))
        let firstHeader = fixture.header(count: 1)
        try fixture.write(header: firstHeader, items: [item])
        let importer = VerifiedPhoneArchiveImporter(database: fixture.database)
        _ = try importer.importArchive(from: fixture.incoming, to: fixture.target)

        let second = fixture.root.appendingPathComponent("other-install", isDirectory: true)
        try FileManager.default.copyItem(at: fixture.incoming, to: second)
        try FileManager.default.removeItem(
            at: second.appendingPathComponent(ImageAllMigrationArchive.manifestFilename)
        )
        let otherHeader = ImageAllMigrationHeader(
            migrationID: UUID(), sourceDeviceID: UUID(), sourceEpoch: UUID(),
            scopeRevision: firstHeader.scopeRevision,
            inventoryWatermark: firstHeader.inventoryWatermark,
            declaredItemCount: 1
        )
        try ImageAllMigrationArchive.write(header: otherHeader, items: [item], to: second)
        XCTAssertThrowsError(try importer.importArchive(from: second, to: fixture.target)) {
            XCTAssertEqual($0 as? PhoneArchiveImportError, .migrationIdentityConflict)
        }
        try fixture.database.pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM media_item"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM media_replica"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM migration_import_item"), 1)
            XCTAssertEqual(try String.fetchOne(
                db, sql: "SELECT state FROM migration_import WHERE id = ?",
                arguments: [otherHeader.migrationID.uuidString.lowercased()]
            ), "prepared")
        }
    }

    func testByteIdenticalPhoneItemsKeepSeparateMediaIdentity() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let bytes = Data("identical-bytes-distinct-user-items".utf8)
        let first = fixture.item(resource: try fixture.resource("original", bytes: bytes))
        let second = ImageAllMigrationItem(
            mediaID: UUID(), sourceLocalIdentifier: "phone-second",
            mediaKind: .image, createdAtMs: nil,
            favoriteTarget: nil, observedFavorite: false, factRevision: 0,
            tagDecisions: [], collections: [],
            resources: [try fixture.resource("original", bytes: bytes)]
        )
        let header = fixture.header(count: 2)
        try fixture.write(header: header, items: [first, second])
        let importer = VerifiedPhoneArchiveImporter(database: fixture.database)
        let receipt = try importer.importArchive(from: fixture.incoming, to: fixture.target)
        XCTAssertEqual(receipt.itemCount, 2)
        try fixture.database.pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM media_item"), 2)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM media_replica"), 2)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM media_asset_binding"), 0)
        }
        XCTAssertEqual(try importer.auditImportedArchive(
            migrationID: header.migrationID, archiveRoot: receipt.archiveURL
        ).itemCount, 2)
    }

    func testMacTagOutboundIntentFinalizesFromDurableLedgerAfterRestart() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let tagID = UUID()
        let item = ImageAllMigrationItem(
            mediaID: UUID(), sourceLocalIdentifier: "recoverable-tag",
            mediaKind: .image, createdAtMs: nil,
            favoriteTarget: nil, observedFavorite: false, factRevision: 1,
            tagDecisions: [.init(tagID: tagID, tagName: "Trip", decision: .accepted)],
            collections: [],
            resources: [try fixture.resource("original", bytes: Data("recover-tag".utf8))]
        )
        let header = fixture.header(count: 1)
        try fixture.write(header: header, items: [item])
        let importer = VerifiedPhoneArchiveImporter(database: fixture.database)
        _ = try importer.importArchive(from: fixture.incoming, to: fixture.target)
        let assetID = UUID()
        try DatabaseTestSupport.makeFolderSourceWithFileAsset(
            repository: CatalogRepository(database: fixture.database), assetID: assetID
        )
        try await fixture.database.pool.write { db in
            try db.execute(sql: """
                INSERT INTO tag (id, name, normalized_name, state,
                                 created_at_ms, updated_at_ms)
                VALUES (?, 'Trip', 'trip', 'active', 1, 1)
                """, arguments: [tagID.uuidString.lowercased()])
            try db.execute(sql: """
                INSERT INTO asset_tag_decision (asset_id, tag_id, decision, updated_at_ms)
                VALUES (?, ?, 'rejected', 1)
                """, arguments: [assetID.uuidString.lowercased(),
                                 tagID.uuidString.lowercased()])
        }
        let candidate = try XCTUnwrap(importer.assetBindingCandidates(
            migrationID: header.migrationID, mediaID: item.mediaID, search: "photo.jpg"
        ).first)
        _ = try importer.confirmAssetBinding(
            migrationID: header.migrationID, mediaID: item.mediaID, candidate: candidate
        )
        let comparison = try importer.compareBoundAssetFacts(
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID
        )
        let comparedTag = try XCTUnwrap(comparison.tags.first)
        let hostID = UUID()
        let deviceID = UUID()
        let ledgerURL = fixture.root.appendingPathComponent("shared-ledger.json")
        let store = try RemoteLocalLibrarySyncStore(hostID: hostID, storageURL: ledgerURL)
        let phoneAsset = RemoteLocalLibraryAsset(
            id: item.mediaID, localIdentifier: item.sourceLocalIdentifier,
            mediaKind: .image, createdAtMs: nil,
            observedFavorite: false, favoriteTarget: nil,
            tagDecisions: [.init(tagID: tagID, tagName: "Trip", decision: .accepted)],
            collections: []
        )
        _ = try await store.submit(.init(
            hostID: hostID, installID: fixture.sourceDeviceID,
            sourceEpoch: fixture.sourceEpoch, scopeRevision: 1,
            snapshotSequence: 1, selectedAssetIDs: [item.mediaID],
            assets: [phoneAsset]
        ), authenticatedDeviceID: deviceID)
        let projected = await store.projection(deviceID: deviceID)
        let fact = try XCTUnwrap(projected?.sharedTagFacts.first)
        let operationID = UUID()
        let intent = try importer.prepareOutboundMacTagDecision(
            operationID: operationID,
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID,
            expectedComparison: comparison, expectedTag: comparedTag,
            phoneDeviceID: deviceID, phoneScopeRevision: 1,
            sharedFact: fact, timestampMs: 10
        )
        XCTAssertEqual(intent.state, .prepared)
        let beforeCommit = try await importer.recoverPreparedOutboundMacTagDecisions {
            deviceID, operationID in
            await store.macTagOperation(deviceID: deviceID, operationID: operationID)
        }
        XCTAssertEqual(beforeCommit, .init(
            prepared: 1, committed: 0, stillPending: 1, failedVerification: 0
        ))
        _ = try await store.setTagDecisionFromMac(
            deviceID: deviceID, assetID: item.mediaID, tagID: tagID,
            decision: .rejected, expectedRevision: 1,
            expectedInstallID: fixture.sourceDeviceID,
            expectedSourceEpoch: fixture.sourceEpoch,
            expectedScopeRevision: 1, operationID: operationID
        )
        // Simulate termination before SQLite records the JSON commit.
        let recoveredCatalog = try CatalogDatabase.open(at: fixture.databaseURL)
        let recoveredImporter = VerifiedPhoneArchiveImporter(database: recoveredCatalog)
        let recoveredStore = try RemoteLocalLibrarySyncStore(
            hostID: hostID, storageURL: ledgerURL
        )
        XCTAssertEqual(try recoveredImporter.outboundTagIntents(
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID
        ).map(\.id), [operationID])
        let recoveredValue = await recoveredStore.macTagOperation(
            deviceID: deviceID, operationID: operationID
        )
        let receipt = try XCTUnwrap(recoveredValue)
        XCTAssertEqual(receipt.resultingRevision, 2)
        let wrongReceipt = RemoteLocalLibrarySyncStore.MacTagOperationReceipt(
            operationID: UUID(), deviceID: receipt.deviceID,
            installID: receipt.installID, sourceEpoch: receipt.sourceEpoch,
            scopeRevision: receipt.scopeRevision, assetID: receipt.assetID,
            tagID: receipt.tagID, createdTagName: receipt.createdTagName,
            decision: receipt.decision,
            expectedRevision: receipt.expectedRevision,
            resultingRevision: receipt.resultingRevision,
            changeSequence: receipt.changeSequence
        )
        let rejectedProof = try await recoveredImporter.recoverPreparedOutboundMacTagDecisions {
            _, _ in wrongReceipt
        }
        XCTAssertEqual(rejectedProof, .init(
            prepared: 1, committed: 0, stillPending: 1, failedVerification: 1
        ))
        let recovered = try await recoveredImporter.recoverPreparedOutboundMacTagDecisions {
            deviceID, operationID in
            await recoveredStore.macTagOperation(deviceID: deviceID, operationID: operationID)
        }
        XCTAssertEqual(recovered, .init(
            prepared: 1, committed: 1, stillPending: 0, failedVerification: 0
        ))
        XCTAssertTrue(try recoveredImporter.outboundTagIntents(
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID
        ).isEmpty)
        XCTAssertEqual(try recoveredImporter.finalizeOutboundMacTagDecision(
            operationID: operationID, receipt: receipt, timestampMs: 12
        ).state, .committed)
        let replayRecovery = try await recoveredImporter.recoverPreparedOutboundMacTagDecisions {
            deviceID, operationID in
            await recoveredStore.macTagOperation(deviceID: deviceID, operationID: operationID)
        }
        XCTAssertEqual(replayRecovery, .init(
            prepared: 0, committed: 0, stillPending: 0, failedVerification: 0
        ))

        // A cleared Mac decision is a versioned change, not a missing tag field.
        try await recoveredCatalog.pool.write { db in
            try db.execute(sql: """
                DELETE FROM asset_tag_decision WHERE asset_id = ? AND tag_id = ?
                """, arguments: [assetID.uuidString.lowercased(),
                                 tagID.uuidString.lowercased()])
        }
        let clearedComparison = try recoveredImporter.compareBoundAssetFacts(
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID
        )
        let clearedTag = try XCTUnwrap(clearedComparison.tags.first)
        XCTAssertEqual(clearedTag.state, .macDecisionMissing)
        XCTAssertEqual(try recoveredImporter.validateBoundMacTagDecision(
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID,
            expectedComparison: clearedComparison, expectedTag: clearedTag
        ), .cleared)
        let currentProjection = await recoveredStore.projection(deviceID: deviceID)
        let currentFact = try XCTUnwrap(currentProjection?.sharedTagFacts.first)
        let clearOperationID = UUID()
        let clearIntent = try recoveredImporter.prepareOutboundMacTagDecision(
            operationID: clearOperationID,
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID,
            expectedComparison: clearedComparison, expectedTag: clearedTag,
            phoneDeviceID: deviceID, phoneScopeRevision: 1,
            sharedFact: currentFact, timestampMs: 13
        )
        XCTAssertEqual(clearIntent.desiredDecision, .cleared)
        _ = try await recoveredStore.setTagDecisionFromMac(
            deviceID: deviceID, assetID: item.mediaID, tagID: tagID,
            decision: .cleared, expectedRevision: currentFact.revision,
            expectedInstallID: fixture.sourceDeviceID,
            expectedSourceEpoch: fixture.sourceEpoch,
            expectedScopeRevision: 1, operationID: clearOperationID
        )
        let clearReceiptValue = await recoveredStore.macTagOperation(
            deviceID: deviceID, operationID: clearOperationID
        )
        let clearReceipt = try XCTUnwrap(clearReceiptValue)
        XCTAssertEqual(try recoveredImporter.finalizeOutboundMacTagDecision(
            operationID: clearOperationID, receipt: clearReceipt, timestampMs: 14
        ).state, .committed)
        let clearedProjection = await recoveredStore.projection(deviceID: deviceID)
        XCTAssertEqual(clearedProjection?.sharedTagFacts.first?.decision, .cleared)

        let newMacTagID = UUID()
        try await recoveredCatalog.pool.write { db in
            try db.execute(sql: """
                INSERT INTO tag (id, name, normalized_name, state,
                                 created_at_ms, updated_at_ms)
                VALUES (?, 'New Journey', 'new journey', 'active', 15, 15)
                """, arguments: [newMacTagID.uuidString.lowercased()])
            try db.execute(sql: """
                INSERT INTO asset_tag_decision (asset_id, tag_id, decision, updated_at_ms)
                VALUES (?, ?, 'accepted', 15)
                """, arguments: [assetID.uuidString.lowercased(),
                                 newMacTagID.uuidString.lowercased()])
        }
        let newComparison = try recoveredImporter.compareBoundAssetFacts(
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID
        )
        let newTag = try XCTUnwrap(newComparison.macOnlyTags.first {
            $0.tagID == newMacTagID
        })
        let newOperationID = UUID()
        let newIntent = try recoveredImporter.prepareOutboundMacOnlyTagDecision(
            operationID: newOperationID,
            migrationID: header.migrationID, mediaID: item.mediaID, assetID: assetID,
            expectedComparison: newComparison, expectedTag: newTag,
            phoneDeviceID: deviceID, phoneScopeRevision: 1, timestampMs: 16
        )
        XCTAssertEqual(newIntent.phoneExpectedRevision, 0)
        XCTAssertNil(newIntent.phoneExpectedDecision)
        _ = try await recoveredStore.setTagDecisionFromMac(
            deviceID: deviceID, assetID: item.mediaID, tagID: newMacTagID,
            decision: .accepted, expectedRevision: 0,
            expectedInstallID: fixture.sourceDeviceID,
            expectedSourceEpoch: fixture.sourceEpoch,
            expectedScopeRevision: 1, operationID: newOperationID,
            tagNameForCreate: "New Journey"
        )
        let secondRestart = try RemoteLocalLibrarySyncStore(
            hostID: hostID, storageURL: ledgerURL
        )
        let newRecovery = try await recoveredImporter.recoverPreparedOutboundMacTagDecisions {
            deviceID, operationID in
            await secondRestart.macTagOperation(deviceID: deviceID, operationID: operationID)
        }
        XCTAssertEqual(newRecovery, .init(
            prepared: 1, committed: 1, stillPending: 0, failedVerification: 0
        ))
        let newProjection = await secondRestart.projection(deviceID: deviceID)
        XCTAssertEqual(newProjection?.sharedTagFacts.first(where: {
            $0.tagID == newMacTagID
        })?.revision, 1)
    }

    func testVerifiedPhoneSourceUsesNativeGalleryAndPreservesLocalEditsOnRestart() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let resource = try fixture.resource("original", bytes: Data("synthetic-photo".utf8), uti: "public.jpeg", originalFilename: "Holiday.jpg")
        let tagID = UUID(), collectionID = UUID()
        let item = ImageAllMigrationItem(mediaID: UUID(), sourceLocalIdentifier: "synthetic-photo",
            mediaKind: .image, createdAtMs: 123, favoriteTarget: true, observedFavorite: false,
            factRevision: 0, tagDecisions: [.init(tagID: tagID, tagName: "Travel", decision: .accepted)],
            collections: [.init(collectionID: collectionID, collectionName: "My trip", included: true)],
            resources: [resource], appleAlbums: [
                .init(albumLocalIdentifier: "album-a", albumTitle: "Holiday", folderPath: [.init(localIdentifier: "folder", title: "Trips")], sourceOrdinal: 8),
                .init(albumLocalIdentifier: "album-b", albumTitle: "Holiday", folderPath: [], sourceOrdinal: 2)
            ], sourceMetadata: .init(pixelWidth: 100, pixelHeight: 80))
        let header = ImageAllMigrationHeader(migrationID: UUID(), sourceDeviceID: fixture.sourceDeviceID,
            sourceEpoch: fixture.sourceEpoch, scopeRevision: 1, inventoryWatermark: 7, declaredItemCount: 1,
            appleAlbumCoverage: .selectedAssetsOnly, appleAlbumCatalog: [
                .init(localIdentifier: "folder", title: "Trips", kind: .folder, parentLocalIdentifier: nil, sourceOrdinal: 0, observedAssetCount: nil),
                .init(localIdentifier: "album-a", title: "Holiday", kind: .album, parentLocalIdentifier: "folder", sourceOrdinal: 0, observedAssetCount: 9),
                .init(localIdentifier: "album-b", title: "Holiday", kind: .album, parentLocalIdentifier: nil, sourceOrdinal: 1, observedAssetCount: 3),
                .init(localIdentifier: "empty", title: "Empty", kind: .album, parentLocalIdentifier: nil, sourceOrdinal: 2, observedAssetCount: 0)
            ])
        try fixture.write(header: header, items: [item])
        let importer = VerifiedPhoneArchiveImporter(database: fixture.database)
        let receipt = try importer.importArchive(from: fixture.incoming, to: fixture.target)
        let publisher = PhoneNativeLibraryPublisher(database: fixture.database)
        let taskQuery = RemoteImportTaskQuery(taskID: UUID(), migrationID: header.migrationID,
            sourceInstallID: header.sourceDeviceID, sourceEpoch: header.sourceEpoch,
            manifestSHA256: try ImageAllMigrationArchive.verify(at: receipt.archiveURL).manifestSHA256)
        XCTAssertEqual(try publisher.importTaskStatus(taskQuery)?.phase, .needsAttention)
        let sourceID = try publisher.publish(migrationID: header.migrationID, archiveRoot: receipt.archiveURL)
        let query = GRDBAssetCatalogQueryRepository(database: fixture.database)
        func page(_ filter: AssetPageFilter) throws -> AssetPageResult {
            try query.fetchAssetPage(.init(filter: filter, sort: .fileNameAscending, cursor: nil, limit: 100))
        }
        let native = try page(.init(sourceIDs: [sourceID]))
        XCTAssertEqual(native.items.count, 1)
        let assetID = try XCTUnwrap(native.items.first?.assetID)
        XCTAssertEqual(native.items.first?.fileName, "Holiday.jpg")
        XCTAssertEqual(native.items.first?.width, 100)
        XCTAssertEqual(try page(.init(sourceIDs: [sourceID], favorite: .favorited)).items.count, 1)
        XCTAssertEqual(native.items.first?.acceptedTagCount, 1)
        let folders = try query.fetchSourceFolders(sourceID: sourceID)
        XCTAssertEqual(folders.filter { $0.name == "Holiday" }.count, 2)
        for folder in folders {
            let expected = folder.name == "Empty" ? 0 : 1
            XCTAssertEqual(try page(.init(folderScope: folder.id)).items.count, expected, folder.name)
        }
        let auth = GRDBFolderSourceAuthorizationRepository(database: fixture.database)
        XCTAssertTrue(try auth.isManagedPhoneSource(sourceID))
        let access = FolderReconcileSourceAccessService(repository: auth,
            bookmarkPort: FoundationSecurityScopedBookmarkAdapter(), rootValidator: FolderRootValidator(), clock: SystemJobClock())
        XCTAssertThrowsError(try access.withActiveSourceRootURL(sourceID: sourceID, allowManagedPhoneSource: false) { _ in XCTFail("must not enumerate phone source") })
        XCTAssertThrowsError(try fixture.database.pool.write { db in
            try db.execute(sql: "INSERT INTO source_mutation_authorization VALUES (?, ?, ?)", arguments: [sourceID.uuidString.lowercased(), Data([1]), 1])
        })
        XCTAssertTrue(try auth.fetchAllFolderSources(includeManagedPhoneSources: false).isEmpty)
        try fixture.database.pool.write { db in
            try SourceFolderIndex.rebuild(in: db, sourceID: sourceID)
            try db.execute(sql: "UPDATE asset_favorite_state SET desired_value = 0 WHERE asset_id = ?", arguments: [assetID.uuidString.lowercased()])
            try db.execute(sql: "DELETE FROM asset_tag_decision WHERE asset_id = ?", arguments: [assetID.uuidString.lowercased()])
        }
        XCTAssertEqual(try query.fetchSourceFolders(sourceID: sourceID).count, folders.count)
        let ordinarySource = UUID(), ordinaryAsset = UUID()
        try DatabaseTestSupport.makeFolderSourceWithFileAsset(repository: .init(database: fixture.database), sourceID: ordinarySource, assetID: ordinaryAsset)
        try fixture.database.pool.write { db in try SourceFolderIndex.rebuildAll(in: db) }
        XCTAssertEqual(try query.fetchSourceFolders(sourceID: sourceID).count, folders.count)
        XCTAssertEqual(try page(.init(folderScope: .init(sourceID: ordinarySource, relativePath: "album"))).items.map(\.assetID), [ordinaryAsset])
        // Cold-start fast path works with originals offline, and never reapplies phone facts.
        try FileManager.default.moveItem(at: receipt.archiveURL, to: fixture.root.appendingPathComponent("offline"))
        let restarted = PhoneNativeLibraryPublisher(database: try CatalogDatabase.open(at: fixture.databaseURL))
        let observed = try XCTUnwrap(restarted.importTaskStatus(taskQuery))
        XCTAssertEqual(observed.query, taskQuery)
        XCTAssertEqual(observed.phase, .browsable)
        XCTAssertEqual(observed.sourceID, sourceID)
        XCTAssertEqual(observed.itemCount, 1)
        XCTAssertThrowsError(try restarted.importTaskStatus(.init(taskID: taskQuery.taskID,
            migrationID: header.migrationID, sourceInstallID: UUID(), sourceEpoch: header.sourceEpoch,
            manifestSHA256: taskQuery.manifestSHA256)))
        XCTAssertThrowsError(try restarted.importTaskStatus(.init(taskID: taskQuery.taskID,
            migrationID: header.migrationID, sourceInstallID: header.sourceDeviceID, sourceEpoch: header.sourceEpoch,
            manifestSHA256: String(repeating: "0", count: 64))))
        XCTAssertTrue(try restarted.unpublishedBatches().isEmpty)
        XCTAssertEqual(try restarted.publish(migrationID: header.migrationID, archiveRoot: receipt.archiveURL), sourceID)
        XCTAssertEqual(try page(.init(sourceIDs: [sourceID])).items.count, 1)
        XCTAssertEqual(try page(.init(sourceIDs: [sourceID], favorite: .favorited)).items.count, 0)
        XCTAssertEqual(try page(.init(sourceIDs: [sourceID])).items.first?.acceptedTagCount, 0)
    }

    func testNativePhoneSourceRendersThroughExistingMacThumbnailPipeline() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 48,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let bytes = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let imageResource = try fixture.resource("original", bytes: bytes, uti: "public.png", originalFilename: "Synthetic.png")
        let sample = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("docs/evidence/time-story-phase-1-20260918/synthetic-silent.mp4")
        let videoBytes = try Data(contentsOf: sample)
        let videoResource = try fixture.resource("original", bytes: videoBytes, uti: "public.mpeg-4", originalFilename: "Synthetic.mp4")
        let duration = try await AVURLAsset(url: sample).load(.duration).seconds
        let tag = UUID()
        let image = ImageAllMigrationItem(mediaID: UUID(), sourceLocalIdentifier: "synthetic-still", mediaKind: .image,
            createdAtMs: 1770000000000, favoriteTarget: nil, observedFavorite: false, factRevision: 0,
            tagDecisions: [.init(tagID: tag, tagName: "冬游", decision: .accepted)], collections: [],
            resources: [imageResource], sourceMetadata: .init(pixelWidth: 64, pixelHeight: 48))
        let video = ImageAllMigrationItem(mediaID: UUID(), sourceLocalIdentifier: "synthetic-video", mediaKind: .video,
            createdAtMs: 1770000001000, favoriteTarget: nil, observedFavorite: false, factRevision: 0,
            tagDecisions: [.init(tagID: tag, tagName: "冬游", decision: .accepted)], collections: [],
            resources: [videoResource], sourceMetadata: .init(pixelWidth: 640, pixelHeight: 360, durationSeconds: duration))
        let header = fixture.header(count: 2)
        try fixture.write(header: header, items: [image, video])
        let receipt = try VerifiedPhoneArchiveImporter(database: fixture.database).importArchive(from: fixture.incoming, to: fixture.target)
        let sourceID = try PhoneNativeLibraryPublisher(database: fixture.database).publish(migrationID: header.migrationID, archiveRoot: receipt.archiveURL)
        let access = FolderReconcileSourceAccessService(repository: .init(database: fixture.database),
            bookmarkPort: FoundationSecurityScopedBookmarkAdapter(), rootValidator: FolderRootValidator(), clock: SystemJobClock())
        let cacheRoot = fixture.root.appendingPathComponent("Caches/ImageAll", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        let cache = DerivedImageCacheService(database: fixture.database, cachesDirectory: cacheRoot, sourceAccess: access)
        let assets = try GRDBAssetCatalogQueryRepository(database: fixture.database).fetchAssetPage(
            .init(filter: .init(sourceIDs: [sourceID]), sort: .fileNameAscending, cursor: nil, limit: 100)).items
        XCTAssertEqual(assets.count, 2)
        for asset in assets {
            let generated = try await cache.loadOrGenerate(.init(assetID: asset.assetID, variant: .gridRegular))
            XCTAssertFalse(generated.encodedBytes.isEmpty)
            let cached = try await cache.loadOrGenerate(.init(assetID: asset.assetID, variant: .gridRegular))
            XCTAssertEqual(cached.origin, .cacheHit)
        }
        let images = DerivedImageTestSupport.makeLibraryAssetImageLoader(
            database: fixture.database, fileImages: cache, maximumConcurrentLoads: 2)
        let media = TimeStoryProductionMedia(images: images, videos: FolderVideoAnalysisService(
            database: fixture.database, sourceAccess: access, clock: SystemJobClock()))
        try await Self.verifyArchiveDelivery(database: fixture.database, sourceID: sourceID, media: media,
                                        output: fixture.root, videoBytes: videoBytes)
        XCTAssertEqual(try Data(contentsOf: receipt.archiveURL.appendingPathComponent(imageResource.relativePath!)), bytes)
        XCTAssertEqual(try Data(contentsOf: receipt.archiveURL.appendingPathComponent(videoResource.relativePath!)), videoBytes)
    }

    @MainActor
    private static func verifyArchiveDelivery(database: CatalogDatabase, sourceID: UUID, media: TimeStoryProductionMedia,
                                       output: URL, videoBytes: Data) async throws {
        let session = DiscoverySession(catalog: .init(database: database), media: media)
        session.choose(sourceID)
        try session.start()
        defer { session.revoke() }
        for _ in 0..<100 where session.grant == nil { try await Task.sleep(for: .milliseconds(50)) }
        let grant = try XCTUnwrap(session.grant)
        let client = LibraryDiscoveryTests.self
        let tags = try await client.agentTags(grant: grant, dates: ["--year", "2026"])
        XCTAssertEqual(tags, [.init(name: "冬游", photo: 1, video: 1)])
        let answer = try await client.runAgent(grant: grant, args: ["query", "--year", "2026", "--tag", "冬游"])
        XCTAssertTrue(answer.contains("iPhoneArchive"))
        XCTAssertFalse(answer.contains("Synthetic."))
        XCTAssertFalse(answer.contains(output.path))
        let items = session.result.matches
        XCTAssertEqual(items.map(\.fileName), ["Synthetic.png", "Synthetic.mp4"])
        XCTAssertTrue(items.allSatisfy { $0.facts.origin == .iPhoneArchive && $0.facts.canAttemptLocalRead })
        session.selected = Set(items.map(\.id))
        session.allow(.delivery)
        let json = try await client.runAgent(grant: grant, args: ["delivery", output.path])
        let files = try JSONDecoder().decode([[String: String]].self, from: Data(json.utf8))
        let copies = files.compactMap { $0["path"].map { URL(fileURLWithPath: $0) } }
        XCTAssertEqual(copies.map(\.pathExtension), ["jpg", "mp4"])
        for file in copies {
            try LibraryDiscoveryTests.checkDecodeIfConfigured(file)
            if file.pathExtension == "mp4" { XCTAssertEqual(try Data(contentsOf: file), videoBytes) }
            else { XCTAssertNotNil(NSImage(contentsOf: file)) }
        }
    }

    func testDerivedGenerationBudgetBoundsWorkAndReleasesAfterErrors() async throws {
        let budget = DerivedImageGenerationBudget(capacity: 100)
        let state = GenerationConcurrencyProbe()
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<32 { group.addTask {
                do {
                    _ = try await budget.run(estimatedBytes: 50) {
                        state.begin()
                        defer { state.end() }
                        Thread.sleep(forTimeInterval: 0.01)
                        if index % 4 == 0 { throw CocoaError(.fileReadUnknown) }
                        return index
                    }
                } catch { }
            } }
        }
        XCTAssertEqual(state.peak, 2)
        let result = try await budget.run(estimatedBytes: 1_000) { 42 }
        XCTAssertEqual(result, 42)
    }

    func testDerivedGenerationBudgetCancelsWaitingWork() async throws {
        let budget = DerivedImageGenerationBudget(capacity: 100)
        let started = expectation(description: "lease occupied")
        let release = DispatchSemaphore(value: 0)
        let holder = Task.detached {
            try await budget.run(estimatedBytes: 100) {
                started.fulfill()
                _ = release.wait(timeout: .now() + 5)
            }
        }
        await fulfillment(of: [started], timeout: 2)
        let waiter = Task.detached {
            try await budget.run(estimatedBytes: 100) { XCTFail("cancelled work must not decode") }
        }
        for _ in 0..<1_000 {
            if await budget.waitingRequestCount == 1 { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        let waiting = await budget.waitingRequestCount
        XCTAssertEqual(waiting, 1)
        waiter.cancel()
        do { try await waiter.value; XCTFail("expected cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
        release.signal()
        try await holder.value
        let result = try await budget.run(estimatedBytes: 100) { 1 }
        XCTAssertEqual(result, 1)
    }

    func testNativePhoneSourceLargeImageBurstAndWarmCache() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let bytes: Data = try autoreleasepool {
            let w = 4032, h = 3024
            let context = try XCTUnwrap(CGContext(data: nil, width: w, height: h,
                bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt32.self)
            for y in 0..<h { for x in 0..<w {
                pixels[y * w + x] = UInt32(truncatingIfNeeded: (x &* 134775813) ^ (y &* 1103515245)) | 0xff000000
            } }
            let data = NSMutableData()
            let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
            CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()),
                [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            return data as Data
        }
        let items = try (0..<24).map { index in
            ImageAllMigrationItem(mediaID: UUID(), sourceLocalIdentifier: "synthetic-large-\(index)",
                mediaKind: .image, createdAtMs: nil, favoriteTarget: nil, observedFavorite: false,
                factRevision: 0, tagDecisions: [], collections: [],
                resources: [try fixture.resource("original", bytes: bytes, uti: "public.jpeg")],
                sourceMetadata: .init(pixelWidth: 4032, pixelHeight: 3024))
        }
        let header = fixture.header(count: items.count)
        try fixture.write(header: header, items: items)
        let receipt = try VerifiedPhoneArchiveImporter(database: fixture.database).importArchive(from: fixture.incoming, to: fixture.target)
        let sourceID = try PhoneNativeLibraryPublisher(database: fixture.database).publish(migrationID: header.migrationID, archiveRoot: receipt.archiveURL)
        let access = FolderReconcileSourceAccessService(repository: .init(database: fixture.database),
            bookmarkPort: FoundationSecurityScopedBookmarkAdapter(), rootValidator: FolderRootValidator(), clock: SystemJobClock())
        let cacheRoot = fixture.root.appendingPathComponent("Caches/ImageAll", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        let cache = DerivedImageCacheService(database: fixture.database, cachesDirectory: cacheRoot, sourceAccess: access)
        let assets = try GRDBAssetCatalogQueryRepository(database: fixture.database).fetchAssetPage(
            .init(filter: .init(sourceIDs: [sourceID]), sort: .fileNameAscending, cursor: nil, limit: 100)).items
        XCTAssertEqual(assets.count, 24)
        for warm in [false, true] {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for asset in assets { group.addTask {
                    let result = try await cache.loadOrGenerate(.init(assetID: asset.assetID, variant: .gridRegular))
                    XCTAssertEqual(result.pixelWidth, 512)
                    XCTAssertEqual(result.pixelHeight, 512)
                    XCTAssertEqual(result.origin, warm ? .cacheHit : .generated)
                } }
                try await group.waitForAll()
            }
        }
        XCTAssertTrue(try PhoneNativeLibraryPublisher(database: fixture.database).unpublishedBatches().isEmpty)
    }

    func testSynthetic2866ItemPhonePublicationAndColdRestart() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        var items: [ImageAllMigrationItem] = []
        for index in 0..<2866 {
            var resources = [try fixture.resource("original", bytes: Data("synthetic-\(index)".utf8), uti: "public.jpeg")]
            if index < 1303 { resources.append(try fixture.resource("pairedVideo", bytes: Data("paired-\(index)".utf8), uti: "public.mpeg-4")) }
            items.append(.init(mediaID: UUID(), sourceLocalIdentifier: "synthetic-\(index)", mediaKind: .image,
                createdAtMs: Int64(index), favoriteTarget: nil, observedFavorite: index < 805, factRevision: 0,
                tagDecisions: [], collections: [], resources: resources,
                appleAlbums: [.init(albumLocalIdentifier: "album-\(index % 47)", albumTitle: "Album \(index % 47)", folderPath: [], sourceOrdinal: Int64(index))]))
        }
        let header = fixture.header(count: items.count, appleAlbumCoverage: .selectedAssetsOnly)
        try fixture.write(header: header, items: items)
        let receipt = try VerifiedPhoneArchiveImporter(database: fixture.database).importArchive(from: fixture.incoming, to: fixture.target)
        XCTAssertEqual(receipt.resourceCount, 4169)
        let publisher = PhoneNativeLibraryPublisher(database: fixture.database)
        let start = Date()
        let sourceID = try publisher.publish(migrationID: header.migrationID, archiveRoot: receipt.archiveURL)
        let seconds = Date().timeIntervalSince(start)
        items.removeAll()
        let coldStart = Date()
        let reopened = PhoneNativeLibraryPublisher(database: try CatalogDatabase.open(at: fixture.databaseURL))
        XCTAssertTrue(try reopened.unpublishedBatches().isEmpty)
        XCTAssertEqual(try reopened.publish(migrationID: header.migrationID, archiveRoot: receipt.archiveURL), sourceID)
        print("SYNTHETIC_PHONE_NATIVE items=2866 resources=4169 publication_seconds=\(seconds) cold_restart_seconds=\(Date().timeIntervalSince(coldStart))")
        try fixture.database.pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM asset"), 2866)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM asset_favorite_state WHERE desired_value = 1"), 805)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM source"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM phone_library_member"), 2866)
        }
    }

    func testDisjointBatchesFromSamePhoneJoinOneNativeSource() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let importer = VerifiedPhoneArchiveImporter(database: fixture.database)
        let publisher = PhoneNativeLibraryPublisher(database: fixture.database)
        var sourceIDs: [UUID] = []
        for index in 0..<2 {
            let resource = try fixture.resource("original", bytes: Data("batch-\(index)".utf8), uti: "public.jpeg")
            let header = fixture.header(count: 1)
            let item = ImageAllMigrationItem(mediaID: UUID(), sourceLocalIdentifier: "batch-\(index)", mediaKind: .image,
                createdAtMs: nil, favoriteTarget: nil, observedFavorite: false, factRevision: 0, tagDecisions: [], collections: [], resources: [resource])
            let incoming = fixture.root.appendingPathComponent("incoming-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: incoming.appendingPathComponent("resources"), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: fixture.incoming.appendingPathComponent(resource.relativePath!), to: incoming.appendingPathComponent(resource.relativePath!))
            try ImageAllMigrationArchive.write(header: header, items: [item], to: incoming)
            let receipt = try importer.importArchive(from: incoming, to: fixture.target)
            sourceIDs.append(try publisher.publish(migrationID: header.migrationID, archiveRoot: receipt.archiveURL))
        }
        XCTAssertEqual(Set(sourceIDs).count, 1)
        try fixture.database.pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM source"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM asset"), 2)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM phone_library_publication"), 2)
        }
    }

    func testCorruptPhoneArchiveNeverPublishesPartialSource() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let resource = try fixture.resource("original", bytes: Data("synthetic".utf8))
        let header = fixture.header(count: 1)
        try fixture.write(header: header, items: [fixture.item(resource: resource)])
        let receipt = try VerifiedPhoneArchiveImporter(database: fixture.database).importArchive(from: fixture.incoming, to: fixture.target)
        try Data("broken".utf8).write(to: receipt.archiveURL.appendingPathComponent(resource.relativePath!))
        let publisher = PhoneNativeLibraryPublisher(database: fixture.database)
        XCTAssertThrowsError(try publisher.publish(migrationID: header.migrationID, archiveRoot: receipt.archiveURL))
        try fixture.database.pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM phone_library_publication"), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM source"), 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM asset"), 0)
        }
    }

    func testSourceInformationBackupRoundTripAndFailureIsolation() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let tag = UUID(), collection = UUID(), host = UUID(), device = UUID()
        let resource = try fixture.resource("original", bytes: Data("original synthetic bytes".utf8))
        let item = ImageAllMigrationItem(mediaID: UUID(), sourceLocalIdentifier: "backup-photo",
            mediaKind: .image, createdAtMs: 123, favoriteTarget: true, observedFavorite: false,
            factRevision: 0, tagDecisions: [.init(tagID: tag, tagName: "Travel", decision: .accepted)],
            collections: [.init(collectionID: collection, collectionName: "Trip", included: true)],
            resources: [resource], appleAlbums: [.init(albumLocalIdentifier: "album", albumTitle: "Holiday",
                folderPath: [], sourceOrdinal: 0)], sourceMetadata: .init(pixelWidth: 100, pixelHeight: 80))
        let header = ImageAllMigrationHeader(migrationID: UUID(), sourceDeviceID: fixture.sourceDeviceID,
            sourceEpoch: fixture.sourceEpoch, scopeRevision: 1, inventoryWatermark: 7, declaredItemCount: 1,
            appleAlbumCoverage: .selectedAssetsOnly, appleAlbumCatalog: [
                .init(localIdentifier: "album", title: "Holiday", kind: .album, parentLocalIdentifier: nil, sourceOrdinal: 0, observedAssetCount: 1),
                .init(localIdentifier: "empty", title: "Empty", kind: .album, parentLocalIdentifier: nil, sourceOrdinal: 1, observedAssetCount: 0)])
        try fixture.write(header: header, items: [item])
        let receipt = try VerifiedPhoneArchiveImporter(database: fixture.database).importArchive(from: fixture.incoming, to: fixture.target)
        let sourceID = try PhoneNativeLibraryPublisher(database: fixture.database).publish(migrationID: header.migrationID, archiveRoot: receipt.archiveURL)
        let bindingID = try await fixture.database.pool.read { try String.fetchOne($0, sql: "SELECT asset_id FROM phone_library_asset") }
        let assetID = try XCTUnwrap(bindingID)
        // Mac edits must survive; the phone ledger deliberately still says favorite=true.
        try await fixture.database.pool.write { db in
            try db.execute(sql: "UPDATE asset_favorite_state SET desired_value=0")
            try db.execute(sql: "UPDATE source SET display_name='Renamed on Mac'")
        }
        let ledgerURL = fixture.root.appendingPathComponent("ledger.json")
        let store = try RemoteLocalLibrarySyncStore(hostID: host, storageURL: ledgerURL)
        _ = try await store.submit(.init(hostID: host, installID: fixture.sourceDeviceID,
            sourceEpoch: fixture.sourceEpoch, scopeRevision: 1, snapshotSequence: 1,
            selectedAssetIDs: [item.mediaID], assets: [.init(id: item.mediaID, localIdentifier: item.sourceLocalIdentifier,
                mediaKind: .image, createdAtMs: 123, observedFavorite: false, favoriteTarget: true,
                tagDecisions: [.init(tagID: tag, tagName: "Travel", decision: .accepted)], collections: [])]),
            authenticatedDeviceID: device)
        let backup = try await store.createInformationBackup(database: fixture.database, parent: fixture.root, appVersion: "synthetic-1")
        let manifest = try PhoneSourceInformationBackup.validate(backup, expectedHostID: host)
        XCTAssertFalse(manifest.includesOriginals)
        XCTAssertEqual(manifest.files.count, 3)
        XCTAssertEqual(manifest.archives.count, 1)
        XCTAssertEqual(manifest.associations["assets"]?.count, 1)
        let restored = fixture.root.appendingPathComponent("restored")
        _ = try PhoneSourceInformationBackup.restore(from: backup, to: restored, expectedHostID: host)
        let restoredURL = restored.appendingPathComponent("Catalog/ImageAll.sqlite")
        // First load then close and reopen: no import/publish on either load.
        let first = try CatalogDatabase.open(at: restoredURL)
        try first.pool.close()
        let reopened = try CatalogDatabase.open(at: restoredURL)
        defer { try? reopened.pool.close() }
        XCTAssertEqual(try PhoneNativeLibraryPublisher(database: reopened).sourceID(migrationID: header.migrationID), sourceID)
        let query = GRDBAssetCatalogQueryRepository(database: reopened)
        let page = try query.fetchAssetPage(.init(filter: .init(sourceIDs: [sourceID]), sort: .fileNameAscending, cursor: nil, limit: 100))
        XCTAssertEqual(page.items.count, 1)
        XCTAssertEqual(page.items.first?.assetID.uuidString.lowercased(), assetID)
        XCTAssertEqual(page.items.first?.width, 100)
        XCTAssertEqual(page.items.first?.acceptedTagCount, 1)
        let folders = try query.fetchSourceFolders(sourceID: sourceID)
        XCTAssertTrue(folders.contains { $0.name == "Empty" })
        try await reopened.pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT desired_value FROM asset_favorite_state WHERE asset_id=?", arguments: [assetID]), 0)
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT display_name FROM source WHERE id=?", arguments: [sourceID.uuidString.lowercased()]), "Renamed on Mac")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM phone_library_member"), 2)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM migration_import_collection WHERE included=1"), 1)
        }
        let recoveredHost = try JSONDecoder().decode(UUID.self, from: Data(contentsOf: restored.appendingPathComponent("host-identity.json")))
        XCTAssertEqual(recoveredHost, host)
        let recoveredLedger = try RemoteLocalLibrarySyncStore(hostID: recoveredHost, storageURL: restored.appendingPathComponent(PhoneSourceInformationBackup.projectionPath))
        let projection = await recoveredLedger.projection(deviceID: device)
        XCTAssertEqual(projection?.installID, fixture.sourceDeviceID)
        XCTAssertEqual(projection?.sourceEpoch, fixture.sourceEpoch)
        XCTAssertEqual(projection?.assets.first?.asset.id, item.mediaID)
        let replay = try RemoteLocalLibrarySyncStore(hostID: recoveredHost, storageURL: restored.appendingPathComponent(PhoneSourceInformationBackup.projectionPath))
        let replayed = await replay.projection(deviceID: device)
        XCTAssertEqual(replayed?.snapshotSequence, 1)
        // Original bytes are not in the information backup; a relocated archive
        // is explicitly recognized by verified identity, without rebinding.
        let relocated = fixture.root.appendingPathComponent("relocated-archive")
        try FileManager.default.copyItem(at: receipt.archiveURL, to: relocated)
        try PhoneSourceInformationBackup.verifyOriginalArchive(relocated, reference: manifest.archives[0])
        let wrong = PhoneSourceInformationBackup.ArchiveReference(migrationID: header.migrationID,
            installID: UUID(), epoch: fixture.sourceEpoch, manifestSHA256: manifest.archives[0].manifestSHA256,
            factsSHA256: manifest.archives[0].factsSHA256, originalPath: "ignored")
        XCTAssertThrowsError(try PhoneSourceInformationBackup.verifyOriginalArchive(relocated, reference: wrong))
        let absent = fixture.root.appendingPathComponent("must-not-appear")
        XCTAssertThrowsError(try PhoneSourceInformationBackup.restore(from: backup, to: absent, expectedHostID: UUID()))
        XCTAssertFalse(FileManager.default.fileExists(atPath: absent.path))
        let sentinel = restored.appendingPathComponent("sentinel")
        try Data("valid existing data".utf8).write(to: sentinel)
        XCTAssertThrowsError(try PhoneSourceInformationBackup.restore(from: backup, to: restored))
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("valid existing data".utf8))
        for mode in ["missing", "corrupt", "database", "snapshot-manifest", "wrong-source", "association"] {
            let broken = fixture.root.appendingPathComponent("broken-" + mode)
            try FileManager.default.copyItem(at: backup, to: broken)
            let projectionURL = broken.appendingPathComponent(PhoneSourceInformationBackup.projectionPath)
            if mode == "missing" { try FileManager.default.removeItem(at: projectionURL) }
            if mode == "corrupt" { try Data("corrupt".utf8).write(to: projectionURL) }
            if mode == "database" || mode == "snapshot-manifest" {
                let index = mode == "database" ? 0 : 1
                try Data("broken".utf8).write(to: broken.appendingPathComponent(manifest.files[index].path))
            }
            if mode == "wrong-source" || mode == "association" {
                let manifestURL = broken.appendingPathComponent(PhoneSourceInformationBackup.manifestName)
                var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
                if mode == "wrong-source" {
                    // An otherwise valid ledger with the same host and media ID,
                    // but another installation, must fail even with updated hashes.
                    let data = try Data(contentsOf: projectionURL)
                    let changed = String(decoding: data, as: UTF8.self).replacingOccurrences(of: fixture.sourceDeviceID.uuidString, with: UUID().uuidString)
                    try Data(changed.utf8).write(to: projectionURL)
                    var files = try XCTUnwrap(json["files"] as? [[String: Any]])
                    files[2]["bytes"] = try CatalogSnapshotHashing.fileSize(of: projectionURL)
                    files[2]["sha256"] = try CatalogSnapshotHashing.sha256Hex(of: projectionURL)
                    json["files"] = files
                    json["projectionBindings"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(
                        RemoteLocalLibrarySyncStore.backupBindings(data: Data(contentsOf: projectionURL), hostID: host)))
                } else { json["associations"] = ["sources": ["wrong"]] }
                try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]).write(to: manifestURL)
            }
            XCTAssertThrowsError(try PhoneSourceInformationBackup.restore(from: broken, to: absent), mode)
            XCTAssertFalse(FileManager.default.fileExists(atPath: absent.path), mode)
        }
        if let evidence = ProcessInfo.processInfo.environment["IMAGEALL_BACKUP_EVIDENCE_ROOT"] {
            let root = URL(fileURLWithPath: evidence)
            try FileManager.default.copyItem(at: backup, to: root.appendingPathComponent("synthetic-backup"))
            try reopened.pool.close()
            try FileManager.default.copyItem(at: restored, to: root.appendingPathComponent("synthetic-restored"))
        }
        print("INFORMATION_BACKUP_ROUNDTRIP source=batch=asset=1 album_and_collection_members=2 mac_favorite=0 tag=1 collection=1 restart=passed failures=8 original_archive=verified")
    }

    func testSourceInformationBackupColdProcessRead() async throws {
        guard let evidence = ProcessInfo.processInfo.environment["IMAGEALL_BACKUP_EVIDENCE_ROOT"] else {
            throw XCTSkip("Run after the round-trip test in a separate xctest process with its synthetic evidence directory")
        }
        let root = URL(fileURLWithPath: evidence)
        let manifest = try PhoneSourceInformationBackup.validate(root.appendingPathComponent("synthetic-backup"))
        let restored = root.appendingPathComponent("synthetic-restored")
        let host = try JSONDecoder().decode(UUID.self, from: Data(contentsOf: restored.appendingPathComponent("host-identity.json")))
        XCTAssertEqual(host, manifest.hostID)
        let database = try CatalogDatabase.open(at: restored.appendingPathComponent("Catalog/ImageAll.sqlite"))
        defer { try? database.pool.close() }
        let store = try RemoteLocalLibrarySyncStore(hostID: host, storageURL: restored.appendingPathComponent(PhoneSourceInformationBackup.projectionPath))
        let projection = await store.projection(deviceID: manifest.projectionBindings[0].deviceID)
        XCTAssertEqual(projection?.installID, manifest.archives[0].installID)
        let sourceID = try XCTUnwrap(PhoneNativeLibraryPublisher(database: database).sourceID(migrationID: manifest.archives[0].migrationID))
        let page = try GRDBAssetCatalogQueryRepository(database: database).fetchAssetPage(
            .init(filter: .init(sourceIDs: [sourceID]), sort: .fileNameAscending, cursor: nil, limit: 100))
        XCTAssertEqual(page.items.count, 1)
        XCTAssertEqual(page.items.first?.acceptedTagCount, 1)
        let favorite = try await database.pool.read { try Int.fetchOne($0, sql: "SELECT desired_value FROM asset_favorite_state") }
        XCTAssertEqual(favorite, 0)
        print("INFORMATION_BACKUP_FRESH_PROCESS source=batch=asset=1 tag=1 mac_favorite=0 projection_identity=matched")
    }

    func testSourceInformationBackupRejectsConcurrentDatabaseCommit() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try RemoteLocalLibrarySyncStore(hostID: UUID(), storageURL: fixture.root.appendingPathComponent("empty-ledger.json"))
        let path = fixture.databaseURL.path
        let dependencies = CatalogSnapshotCreationDependencies(backupProgressHook: { _ in
            let writer = try DatabaseQueue(path: path)
            try writer.write { try $0.execute(sql: "PRAGMA user_version=123") }
            try writer.close()
        })
        do {
            _ = try await store.createInformationBackup(database: fixture.database, parent: fixture.root,
                appVersion: "synthetic", dependencies: dependencies)
            XCTFail("concurrent commit must prevent publication")
        } catch { XCTAssertEqual(error as? PhoneSourceBackupError, .changed) }
        let published = try FileManager.default.contentsOfDirectory(at: fixture.root, includingPropertiesForKeys: nil)
        XCTAssertFalse(published.contains { UUID(uuidString: $0.lastPathComponent) != nil || $0.lastPathComponent.hasSuffix(".tmp") })
        let backup = try await store.createInformationBackup(database: fixture.database, parent: fixture.root, appVersion: "synthetic")
        XCTAssertTrue(try PhoneSourceInformationBackup.validate(backup).projectionBindings.isEmpty)
        try Data("{\"records\":[]}".utf8).write(to: fixture.root.appendingPathComponent("empty-ledger.json"))
        do {
            _ = try await store.createInformationBackup(database: fixture.database, parent: fixture.root, appVersion: "synthetic")
            XCTFail("external file replacement must be rejected")
        } catch { XCTAssertEqual(error as? PhoneSourceBackupError, .changed) }
        print("INFORMATION_BACKUP_CONCURRENT_COMMIT rejected=true empty_ledger=explicit projection_drift=rejected")
    }

    private final class Fixture {
        let root: URL
        let incoming: URL
        let target: URL
        let databaseURL: URL
        let database: CatalogDatabase
        let sourceDeviceID = UUID()
        let sourceEpoch = UUID()

        init() throws {
            // Exercise the production quota on the volume chosen by the isolated test runner.
            let environment = ProcessInfo.processInfo.environment
            let isolatedTemporaryPath = environment["IMAGEALL_TEST_HOST_ISOLATION"] == "1" ? environment["TMPDIR"] : nil
            let temporaryDirectory = (
                isolatedTemporaryPath.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
                    ?? FileManager.default.temporaryDirectory
            ).standardizedFileURL.resolvingSymlinksInPath()
            let fixturePath = temporaryDirectory.path
            let protectedRoots = ["/Volumes/HDD2", "/Volumes/SSD1/ImageAll/user"]
            let isProtected = protectedRoots.contains { fixturePath == $0 || fixturePath.hasPrefix($0 + "/") }
            let fixtureDirectory = try XCTUnwrap(
                isProtected ? nil : temporaryDirectory, "Archive fixtures require an isolated temporary directory"
            )
            root = fixtureDirectory.appendingPathComponent(
                "ImageAll-PhoneArchiveImport-\(UUID().uuidString)", isDirectory: true
            )
            incoming = root.appendingPathComponent("incoming", isDirectory: true)
            target = root.appendingPathComponent("target", isDirectory: true)
            databaseURL = root.appendingPathComponent("catalog.sqlite")
            try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            database = try CatalogDatabase.open(at: databaseURL)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        func header(
            count: Int, appleAlbumCoverage: ImageAllMigrationAppleAlbumCoverage? = nil
        ) -> ImageAllMigrationHeader {
            .init(migrationID: UUID(), sourceDeviceID: sourceDeviceID,
                  sourceEpoch: sourceEpoch, scopeRevision: 1,
                  inventoryWatermark: 7, declaredItemCount: count,
                  appleAlbumCoverage: appleAlbumCoverage)
        }

        func resource(_ role: String, bytes: Data, uti: String = "public.data", originalFilename: String? = nil) throws -> ImageAllMigrationResource {
            let id = UUID()
            let directory = incoming.appendingPathComponent("resources", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let name = "\(id.uuidString.lowercased()).bin"
            try bytes.write(to: directory.appendingPathComponent(name))
            let hash = Data(SHA256.hash(data: bytes))
                .map { String(format: "%02x", $0) }.joined()
            return .init(id: id, role: role, version: 1,
                         uniformTypeIdentifier: uti, required: true,
                         status: .present, relativePath: "resources/\(name)",
                         byteCount: Int64(bytes.count), sha256: hash, originalFilename: originalFilename)
        }

        func item(resource: ImageAllMigrationResource, sourceMetadata: ImageAllMigrationSourceMetadata? = nil) -> ImageAllMigrationItem {
            .init(mediaID: UUID(), sourceLocalIdentifier: "phone-local-id",
                  mediaKind: .image, createdAtMs: nil,
                  favoriteTarget: nil, observedFavorite: false, factRevision: 0,
                  tagDecisions: [], collections: [], resources: [resource], sourceMetadata: sourceMetadata)
        }

        func write(header: ImageAllMigrationHeader, items: [ImageAllMigrationItem]) throws {
            try ImageAllMigrationArchive.write(header: header, items: items, to: incoming)
        }
    }
}

private final class GenerationConcurrencyProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var active = 0
    private var maximum = 0
    func begin() { lock.lock(); active += 1; maximum = max(maximum, active); lock.unlock() }
    func end() { lock.lock(); active -= 1; lock.unlock() }
    var peak: Int { lock.lock(); defer { lock.unlock() }; return maximum }
}
