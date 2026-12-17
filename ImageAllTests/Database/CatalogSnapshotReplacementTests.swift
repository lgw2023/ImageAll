import XCTest
@testable import ImageAll

final class CatalogSnapshotReplacementTests: XCTestCase {
    func testSuccessfulReplaceRetainsPreRestoreBackupItemWithoutDeleteFirst() throws {
        let root = try SnapshotTestSupport.makeTempRoot(testCase: self)
        let liveURL = SnapshotTestSupport.liveDatabaseURL(in: root)
        let database = try SnapshotTestSupport.openLiveDatabase(at: liveURL)
        _ = try SnapshotTestSupport.seedRepresentativeFacts(in: database)

        let backups = SnapshotTestSupport.backupsDirectoryURL(in: root)
        let descriptor = try SnapshotTestSupport.writePublishedSnapshot(
            in: backups,
            snapshotID: UUID(),
            sourceDatabase: database
        )

        try database.pool.write { db in
            try db.execute(sql: "DELETE FROM job")
        }
        try database.checkpointAndCloseForReplacement()

        let operationID = UUID()
        let result = try CatalogDatabaseRestoreCoordinator().restoreSnapshot(
            snapshotDirectoryURL: descriptor.directoryURL,
            liveDatabaseURL: liveURL,
            operationID: operationID
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: result.preRestoreBackupItemURL.path))
        let backupCounts = try SnapshotTestSupport.factCounts(at: result.preRestoreBackupItemURL)
        XCTAssertEqual(backupCounts.jobs, 0)

        let restoredCounts = try SnapshotTestSupport.factCounts(at: result.restoredDatabaseURL)
        XCTAssertEqual(restoredCounts.jobs, 1)
        XCTAssertFalse(CatalogDatabaseSidecarHelpers.hasSidecars(at: result.restoredDatabaseURL))
        XCTAssertFalse(CatalogDatabaseSidecarHelpers.hasSidecars(at: result.preRestoreBackupItemURL))
    }

    func testInitialReplacementFailureLeavesLiveDatabaseUnchanged() throws {
        let root = try SnapshotTestSupport.makeTempRoot(testCase: self)
        let liveURL = SnapshotTestSupport.liveDatabaseURL(in: root)
        let database = try SnapshotTestSupport.openLiveDatabase(at: liveURL)
        _ = try SnapshotTestSupport.seedRepresentativeFacts(in: database)

        let backups = SnapshotTestSupport.backupsDirectoryURL(in: root)
        let descriptor = try SnapshotTestSupport.writePublishedSnapshot(
            in: backups,
            snapshotID: UUID(),
            sourceDatabase: database
        )
        try database.checkpointAndCloseForReplacement()
        let beforeBytes = try SnapshotTestSupport.databaseBytes(at: liveURL)

        XCTAssertThrowsError(
            try CatalogDatabaseRestoreCoordinator().restoreSnapshot(
                snapshotDirectoryURL: descriptor.directoryURL,
                liveDatabaseURL: liveURL,
                operationID: UUID(),
                dependencies: .init(
                    fileReplacer: FaultInjectingCatalogDatabaseFileReplacer(failInitialReplacement: true)
                )
            )
        ) { error in
            XCTAssertEqual(error as? CatalogSnapshotError, .initialReplacementFailed)
        }

        XCTAssertEqual(try SnapshotTestSupport.databaseBytes(at: liveURL), beforeBytes)
    }

    func testPostReplaceValidationFailureRollsBackAndQuarantinesCandidate() throws {
        let root = try SnapshotTestSupport.makeTempRoot(testCase: self)
        let liveURL = SnapshotTestSupport.liveDatabaseURL(in: root)
        let database = try SnapshotTestSupport.openLiveDatabase(at: liveURL)
        _ = try SnapshotTestSupport.seedRepresentativeFacts(in: database)

        let backups = SnapshotTestSupport.backupsDirectoryURL(in: root)
        let descriptor = try SnapshotTestSupport.writePublishedSnapshot(
            in: backups,
            snapshotID: UUID(),
            sourceDatabase: database
        )
        try database.pool.write { db in
            try db.execute(sql: "DELETE FROM job")
        }
        try database.checkpointAndCloseForReplacement()

        let operationID = UUID()
        let operationIDString = operationID.uuidString.lowercased()
        let beforeCounts = try SnapshotTestSupport.factCounts(at: liveURL)
        let beforeBytes = try SnapshotTestSupport.databaseBytes(at: liveURL)

        XCTAssertThrowsError(
            try CatalogDatabaseRestoreCoordinator().restoreSnapshot(
                snapshotDirectoryURL: descriptor.directoryURL,
                liveDatabaseURL: liveURL,
                operationID: operationID,
                dependencies: .init(
                    fileReplacer: CorruptingPublishedCatalogFileReplacer()
                )
            )
        ) { error in
            XCTAssertEqual(error as? CatalogSnapshotError, .postReplaceValidationFailedWithSuccessfulRollback)
        }

        XCTAssertEqual(try SnapshotTestSupport.factCounts(at: liveURL), beforeCounts)
        XCTAssertEqual(try SnapshotTestSupport.databaseBytes(at: liveURL), beforeBytes)
        let preRestoreBackupURL = liveURL.deletingLastPathComponent()
            .appendingPathComponent("ImageAll.sqlite.pre-restore-\(operationIDString)")
        XCTAssertEqual(try SnapshotTestSupport.databaseBytes(at: preRestoreBackupURL), beforeBytes)
        XCTAssertFalse(CatalogDatabaseSidecarHelpers.hasSidecars(at: liveURL))

        let quarantineURL = liveURL.deletingLastPathComponent()
            .appendingPathComponent("ImageAll.sqlite.quarantine-\(operationIDString)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: quarantineURL.path))
        XCTAssertEqual(try CatalogSnapshotHashing.fileSize(of: quarantineURL), 1_024)
        XCTAssertFalse(CatalogDatabaseSidecarHelpers.hasSidecars(at: quarantineURL))
    }

    func testRollbackThatRestoresDifferentBytesRequiresManualInterventionAndKeepsOriginal() throws {
        try assertUnverifiedRollbackRequiresManualIntervention(.corruptRestoredFile)
    }

    func testRollbackThatMatchesAnUnreadableBackupStillRequiresManualIntervention() throws {
        try assertUnverifiedRollbackRequiresManualIntervention(.corruptRetainedOriginal)
    }

    private func assertUnverifiedRollbackRequiresManualIntervention(_ fault: RollbackFault) throws {
        let root = try SnapshotTestSupport.makeTempRoot(testCase: self)
        let liveURL = SnapshotTestSupport.liveDatabaseURL(in: root)
        let database = try SnapshotTestSupport.openLiveDatabase(at: liveURL)
        _ = try SnapshotTestSupport.seedRepresentativeFacts(in: database)
        let descriptor = try SnapshotTestSupport.writePublishedSnapshot(
            in: SnapshotTestSupport.backupsDirectoryURL(in: root),
            snapshotID: UUID(),
            sourceDatabase: database
        )
        try database.checkpointAndCloseForReplacement()
        let original = try SnapshotTestSupport.databaseBytes(at: liveURL)
        let operationID = UUID()
        let suffix = operationID.uuidString.lowercased()

        XCTAssertThrowsError(
            try CatalogDatabaseRestoreCoordinator().restoreSnapshot(
                snapshotDirectoryURL: descriptor.directoryURL,
                liveDatabaseURL: liveURL,
                operationID: operationID,
                dependencies: .init(fileReplacer: CorruptingPublishedCatalogFileReplacer(rollbackFault: fault))
            )
        ) { error in
            XCTAssertEqual(error as? CatalogSnapshotError, .manualInterventionRequired)
        }

        let directory = liveURL.deletingLastPathComponent()
        let retainedURL = directory.appendingPathComponent("ImageAll.sqlite.pre-restore-\(suffix)")
        let quarantineURL = directory.appendingPathComponent("ImageAll.sqlite.quarantine-\(suffix)")
        let workDirectoryURL = directory.appendingPathComponent(".restore-\(suffix).tmp", isDirectory: true)
        XCTAssertEqual(try SnapshotTestSupport.databaseBytes(at: liveURL), CorruptingPublishedCatalogFileReplacer.invalidBytes)
        XCTAssertEqual(try CatalogSnapshotHashing.fileSize(of: quarantineURL), 1_024)
        XCTAssertTrue(FileManager.default.fileExists(atPath: workDirectoryURL.path))
        let expectedBackup = fault == .corruptRetainedOriginal
            ? CorruptingPublishedCatalogFileReplacer.invalidBytes : original
        XCTAssertEqual(try SnapshotTestSupport.databaseBytes(at: retainedURL), expectedBackup)
    }

    func testRecoveryLeavesUnexpectedSidecarAndOriginalBackupUntouched() throws {
        let root = try SnapshotTestSupport.makeTempRoot(testCase: self)
        let liveURL = SnapshotTestSupport.liveDatabaseURL(in: root)
        let database = try SnapshotTestSupport.openLiveDatabase(at: liveURL)
        _ = try SnapshotTestSupport.seedRepresentativeFacts(in: database)
        let descriptor = try SnapshotTestSupport.writePublishedSnapshot(
            in: SnapshotTestSupport.backupsDirectoryURL(in: root),
            snapshotID: UUID(),
            sourceDatabase: database
        )
        try database.checkpointAndCloseForReplacement()
        let original = try SnapshotTestSupport.databaseBytes(at: liveURL)
        let operationID = UUID()
        let suffix = operationID.uuidString.lowercased()
        let fileReplacer = FaultInjectingCatalogDatabaseFileReplacer()

        XCTAssertThrowsError(
            try CatalogDatabaseRestoreCoordinator().restoreSnapshot(
                snapshotDirectoryURL: descriptor.directoryURL,
                liveDatabaseURL: liveURL,
                operationID: operationID,
                dependencies: .init(fileReplacer: fileReplacer, postReplaceValidator: SidecarLeavingValidator())
            )
        ) { error in
            XCTAssertEqual(error as? CatalogSnapshotError, .manualInterventionRequired)
        }

        XCTAssertEqual(fileReplacer.replacementCallCount, 1)
        let directory = liveURL.deletingLastPathComponent()
        let retainedURL = directory.appendingPathComponent("ImageAll.sqlite.pre-restore-\(suffix)")
        let quarantineURL = directory.appendingPathComponent("ImageAll.sqlite.quarantine-\(suffix)")
        XCTAssertEqual(try SnapshotTestSupport.databaseBytes(at: retainedURL), original)
        XCTAssertEqual(try Data(contentsOf: CatalogDatabaseSidecarHelpers.walURL(for: liveURL)), SidecarLeavingValidator.bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: quarantineURL.path))
    }

    func testRollbackReplacementFailureReturnsManualInterventionAndPreservesArtifacts() throws {
        let root = try SnapshotTestSupport.makeTempRoot(testCase: self)
        let liveURL = SnapshotTestSupport.liveDatabaseURL(in: root)
        let database = try SnapshotTestSupport.openLiveDatabase(at: liveURL)
        _ = try SnapshotTestSupport.seedRepresentativeFacts(in: database)

        let backups = SnapshotTestSupport.backupsDirectoryURL(in: root)
        let descriptor = try SnapshotTestSupport.writePublishedSnapshot(
            in: backups,
            snapshotID: UUID(),
            sourceDatabase: database
        )
        try database.checkpointAndCloseForReplacement()

        let operationID = UUID()
        let operationIDString = operationID.uuidString.lowercased()
        let workDirectoryURL = liveURL.deletingLastPathComponent()
            .appendingPathComponent(".restore-\(operationIDString).tmp", isDirectory: true)

        XCTAssertThrowsError(
            try CatalogDatabaseRestoreCoordinator().restoreSnapshot(
                snapshotDirectoryURL: descriptor.directoryURL,
                liveDatabaseURL: liveURL,
                operationID: operationID,
                dependencies: .init(
                    fileReplacer: FaultInjectingCatalogDatabaseFileReplacer(
                        failInitialReplacement: false,
                        failRollbackReplacement: true
                    ),
                    postReplaceValidator: FaultInjectingCatalogPostReplaceValidator(shouldFail: true)
                )
            )
        ) { error in
            XCTAssertEqual(error as? CatalogSnapshotError, .manualInterventionRequired)
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: workDirectoryURL.path))

        let preRestoreBackupURL = liveURL.deletingLastPathComponent()
            .appendingPathComponent("ImageAll.sqlite.pre-restore-\(operationIDString)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: preRestoreBackupURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: liveURL.path))
    }

    func testReplacementFailureAfterInvokedDoesNotDeleteWorkDirectory() throws {
        let root = try SnapshotTestSupport.makeTempRoot(testCase: self)
        let liveURL = SnapshotTestSupport.liveDatabaseURL(in: root)
        let database = try SnapshotTestSupport.openLiveDatabase(at: liveURL)
        _ = try SnapshotTestSupport.seedRepresentativeFacts(in: database)

        let backups = SnapshotTestSupport.backupsDirectoryURL(in: root)
        let descriptor = try SnapshotTestSupport.writePublishedSnapshot(
            in: backups,
            snapshotID: UUID(),
            sourceDatabase: database
        )
        try database.checkpointAndCloseForReplacement()

        let operationID = UUID()
        let operationIDString = operationID.uuidString.lowercased()
        let workDirectoryURL = liveURL.deletingLastPathComponent()
            .appendingPathComponent(".restore-\(operationIDString).tmp", isDirectory: true)

        XCTAssertThrowsError(
            try CatalogDatabaseRestoreCoordinator().restoreSnapshot(
                snapshotDirectoryURL: descriptor.directoryURL,
                liveDatabaseURL: liveURL,
                operationID: operationID,
                dependencies: .init(
                    fileReplacer: FaultInjectingCatalogDatabaseFileReplacer(failInitialReplacement: true)
                )
            )
        ) { error in
            XCTAssertEqual(error as? CatalogSnapshotError, .initialReplacementFailed)
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: workDirectoryURL.path))
    }

    func testCheckpointAndCloseRemovesLiveSidecars() throws {
        let root = try SnapshotTestSupport.makeTempRoot(testCase: self)
        let liveURL = SnapshotTestSupport.liveDatabaseURL(in: root)
        let database = try SnapshotTestSupport.openLiveDatabase(at: liveURL)
        _ = try SnapshotTestSupport.seedRepresentativeFacts(in: database)

        XCTAssertTrue(CatalogDatabaseSidecarHelpers.hasSidecars(at: liveURL))
        try database.checkpointAndCloseForReplacement()
        XCTAssertFalse(CatalogDatabaseSidecarHelpers.hasSidecars(at: liveURL))
    }

    func testMissingRetainedBackupAfterSuccessfulReplaceReturnsManualIntervention() throws {
        let root = try SnapshotTestSupport.makeTempRoot(testCase: self)
        let liveURL = SnapshotTestSupport.liveDatabaseURL(in: root)
        let database = try SnapshotTestSupport.openLiveDatabase(at: liveURL)
        _ = try SnapshotTestSupport.seedRepresentativeFacts(in: database)

        let backups = SnapshotTestSupport.backupsDirectoryURL(in: root)
        let descriptor = try SnapshotTestSupport.writePublishedSnapshot(
            in: backups,
            snapshotID: UUID(),
            sourceDatabase: database
        )
        try database.checkpointAndCloseForReplacement()

        let operationID = UUID()
        let operationIDString = operationID.uuidString.lowercased()
        let fileReplacer = FaultInjectingCatalogDatabaseFileReplacer(
            deleteRetainedBackupAfterFirstReplace: true
        )

        XCTAssertThrowsError(
            try CatalogDatabaseRestoreCoordinator().restoreSnapshot(
                snapshotDirectoryURL: descriptor.directoryURL,
                liveDatabaseURL: liveURL,
                operationID: operationID,
                dependencies: .init(fileReplacer: fileReplacer)
            )
        ) { error in
            XCTAssertEqual(error as? CatalogSnapshotError, .manualInterventionRequired)
        }

        XCTAssertEqual(fileReplacer.replacementCallCount, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: liveURL.path))

        let preRestoreBackupURL = liveURL.deletingLastPathComponent()
            .appendingPathComponent("ImageAll.sqlite.pre-restore-\(operationIDString)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: preRestoreBackupURL.path))
    }

    func testPostReplaceCloseFailureReturnsManualInterventionWithoutRollback() throws {
        let root = try SnapshotTestSupport.makeTempRoot(testCase: self)
        let liveURL = SnapshotTestSupport.liveDatabaseURL(in: root)
        let database = try SnapshotTestSupport.openLiveDatabase(at: liveURL)
        _ = try SnapshotTestSupport.seedRepresentativeFacts(in: database)

        let backups = SnapshotTestSupport.backupsDirectoryURL(in: root)
        let descriptor = try SnapshotTestSupport.writePublishedSnapshot(
            in: backups,
            snapshotID: UUID(),
            sourceDatabase: database
        )
        try database.checkpointAndCloseForReplacement()

        let operationID = UUID()
        let operationIDString = operationID.uuidString.lowercased()
        let fileReplacer = FaultInjectingCatalogDatabaseFileReplacer()

        XCTAssertThrowsError(
            try CatalogDatabaseRestoreCoordinator().restoreSnapshot(
                snapshotDirectoryURL: descriptor.directoryURL,
                liveDatabaseURL: liveURL,
                operationID: operationID,
                dependencies: .init(
                    fileReplacer: fileReplacer,
                    postReplaceValidator: FaultInjectingCatalogPostReplaceValidator(
                        shouldFailWithCloseFailed: true
                    )
                )
            )
        ) { error in
            XCTAssertEqual(error as? CatalogSnapshotError, .manualInterventionRequired)
        }

        XCTAssertEqual(fileReplacer.replacementCallCount, 1)

        let preRestoreBackupURL = liveURL.deletingLastPathComponent()
            .appendingPathComponent("ImageAll.sqlite.pre-restore-\(operationIDString)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: preRestoreBackupURL.path))

        let quarantineURL = liveURL.deletingLastPathComponent()
            .appendingPathComponent("ImageAll.sqlite.quarantine-\(operationIDString)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: quarantineURL.path))
    }
}

private enum RollbackFault: Equatable, Sendable {
    case corruptRestoredFile
    case corruptRetainedOriginal
}

private struct CorruptingPublishedCatalogFileReplacer: CatalogDatabaseFileReplacing {
    static let invalidBytes = Data(repeating: 0xA5, count: 1_024)
    var rollbackFault: RollbackFault? = nil

    func replaceItem(
        at originalItemURL: URL,
        withItemAt newItemURL: URL,
        backupItemName: String,
        options: FileManager.ItemReplacementOptions
    ) throws -> URL {
        let result = try FoundationCatalogDatabaseFileReplacer().replaceItem(
            at: originalItemURL,
            withItemAt: newItemURL,
            backupItemName: backupItemName,
            options: options
        )
        if backupItemName.hasPrefix("ImageAll.sqlite.pre-restore-") {
            let file = try FileHandle(forWritingTo: result)
            defer { try? file.close() }
            try file.truncate(atOffset: 1_024)
            if rollbackFault == .corruptRetainedOriginal {
                let retainedURL = originalItemURL.deletingLastPathComponent().appendingPathComponent(backupItemName)
                try Self.invalidBytes.write(to: retainedURL)
            }
        } else if backupItemName.hasPrefix("ImageAll.sqlite.quarantine-"), rollbackFault == .corruptRestoredFile {
            try Self.invalidBytes.write(to: result)
        }
        return result
    }
}

private struct SidecarLeavingValidator: CatalogPostReplaceValidator {
    static let bytes = Data("synthetic unexpected WAL".utf8)

    func validateDatabase(at url: URL) throws {
        try Self.bytes.write(to: CatalogDatabaseSidecarHelpers.walURL(for: url))
        throw CatalogSnapshotError.postReplaceValidationFailed
    }
}
