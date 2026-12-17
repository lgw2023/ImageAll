import Foundation
import GRDB

struct CatalogDatabaseRestoreSuccess: Equatable, Sendable {
    let restoredDatabaseURL: URL
    let preRestoreBackupItemURL: URL
}

struct CatalogDatabaseRestoreCoordinator: Sendable {
    func restoreSnapshot(
        snapshotDirectoryURL: URL,
        liveDatabaseURL: URL,
        operationID: UUID,
        dependencies: CatalogDatabaseRestoreDependencies = .init()
    ) throws -> CatalogDatabaseRestoreSuccess {
        let fileManager = dependencies.fileManager
        let operationIDString = operationID.uuidString.lowercased()

        let descriptor = try CatalogSnapshotCatalog.validatePublishedSnapshotDirectory(
            snapshotDirectoryURL,
            fileManager: fileManager
        )

        let snapshotDatabaseURL = snapshotDirectoryURL.appendingPathComponent(CatalogSnapshotConstants.databaseFilename)
        let liveDatabaseDirectoryURL = liveDatabaseURL.deletingLastPathComponent()
        let workDirectoryURL = liveDatabaseDirectoryURL.appendingPathComponent(
            ".restore-\(operationIDString).tmp",
            isDirectory: true
        )
        let workDatabaseURL = workDirectoryURL.appendingPathComponent(CatalogSnapshotConstants.databaseFilename)

        do {
            try CatalogDatabaseSidecarHelpers.requireNoSidecars(at: liveDatabaseURL, fileManager: fileManager)
        } catch {
            throw CatalogSnapshotError.replacementPreconditionNotMet
        }

        var workDirectoryCreated = false
        var replacementInvoked = false
        do {
            if fileManager.fileExists(atPath: workDirectoryURL.path) {
                throw CatalogSnapshotError.candidatePreparationFailed
            }

            do {
                try fileManager.createDirectory(at: workDirectoryURL, withIntermediateDirectories: true)
            } catch {
                throw CatalogSnapshotError.candidatePreparationFailed
            }
            workDirectoryCreated = true

            do {
                try fileManager.copyItem(at: snapshotDatabaseURL, to: workDatabaseURL)
            } catch {
                throw CatalogSnapshotError.candidatePreparationFailed
            }

            let needsMigration = descriptor.manifest.appliedMigrations != CatalogMigrationID.knownOrdered
            try CatalogDatabase.prepareWorkCopyForReplacement(
                at: workDatabaseURL,
                expectedManifestMigrations: descriptor.manifest.appliedMigrations,
                runMigration: needsMigration
            )

            do {
                guard try dependencies.sameVolumeChecker(workDatabaseURL, liveDatabaseURL) else {
                    throw CatalogSnapshotError.differentVolume
                }
            } catch let error as CatalogSnapshotError {
                throw error
            } catch {
                throw CatalogSnapshotError.differentVolume
            }

            let preRestoreBackupName = "ImageAll.sqlite.pre-restore-\(operationIDString)"
            let fileReplacer = dependencies.fileReplacer

            replacementInvoked = true
            let resultingURL: URL
            do {
                resultingURL = try fileReplacer.replaceItem(
                    at: liveDatabaseURL,
                    withItemAt: workDatabaseURL,
                    backupItemName: preRestoreBackupName,
                    options: [.withoutDeletingBackupItem]
                )
            } catch let error as CatalogSnapshotError {
                throw error
            } catch {
                throw CatalogSnapshotError.initialReplacementFailed
            }

            let preRestoreBackupItemURL = liveDatabaseDirectoryURL.appendingPathComponent(preRestoreBackupName)
            do {
                try verifyReplacementPath(resultingURL, matches: liveDatabaseURL)
                try verifyRegularFile(at: resultingURL, fileManager: fileManager)
                try verifyRegularFile(at: preRestoreBackupItemURL, fileManager: fileManager)
            } catch {
                throw CatalogSnapshotError.manualInterventionRequired
            }

            do {
                try dependencies.postReplaceValidator.validateDatabase(at: resultingURL)
                try CatalogDatabaseSidecarHelpers.requireNoSidecars(at: resultingURL, fileManager: fileManager)
            } catch let error as CatalogSnapshotError where error == .closeFailed {
                throw CatalogSnapshotError.manualInterventionRequired
            } catch {
                try performRollbackAfterPostReplaceFailure(
                    liveDatabaseURL: liveDatabaseURL,
                    preRestoreBackupItemURL: preRestoreBackupItemURL,
                    workDirectoryURL: workDirectoryURL,
                    operationIDString: operationIDString,
                    fileManager: fileManager,
                    fileReplacer: fileReplacer
                )
                throw CatalogSnapshotError.postReplaceValidationFailedWithSuccessfulRollback
            }

            if fileManager.fileExists(atPath: workDirectoryURL.path) {
                try? fileManager.removeItem(at: workDirectoryURL)
            }

            return CatalogDatabaseRestoreSuccess(
                restoredDatabaseURL: resultingURL,
                preRestoreBackupItemURL: preRestoreBackupItemURL
            )
        } catch {
            if !replacementInvoked, workDirectoryCreated, fileManager.fileExists(atPath: workDirectoryURL.path) {
                try? fileManager.removeItem(at: workDirectoryURL)
            }
            throw error
        }
    }

    private func verifyRegularFile(at url: URL, fileManager: FileManager) throws {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw CatalogSnapshotError.manualInterventionRequired
        }
        let values: URLResourceValues
        do {
            values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        } catch {
            throw CatalogSnapshotError.manualInterventionRequired
        }
        guard values.isSymbolicLink != true, values.isRegularFile == true else {
            throw CatalogSnapshotError.manualInterventionRequired
        }
    }

    private func verifyReplacementPath(_ result: URL, matches expected: URL) throws {
        guard result.isFileURL,
              result.standardizedFileURL.resolvingSymlinksInPath().path ==
                expected.standardizedFileURL.resolvingSymlinksInPath().path else {
            throw CatalogSnapshotError.manualInterventionRequired
        }
    }

    private func performRollbackAfterPostReplaceFailure(
        liveDatabaseURL: URL,
        preRestoreBackupItemURL: URL,
        workDirectoryURL: URL,
        operationIDString: String,
        fileManager: FileManager,
        fileReplacer: any CatalogDatabaseFileReplacing
    ) throws {
        let liveDatabaseDirectoryURL = liveDatabaseURL.deletingLastPathComponent()
        let quarantineBackupName = "ImageAll.sqlite.quarantine-\(operationIDString)"
        let quarantineBackupItemURL = liveDatabaseDirectoryURL.appendingPathComponent(quarantineBackupName)
        let rollbackCopyURL = workDirectoryURL.appendingPathComponent("rollback-ImageAll.sqlite")

        do {
            // Replacing a file can consume its source. Use a separate working copy so that
            // failure at any point still leaves the retained original available for recovery.
            // Unexpected sidecars could contain uncheckpointed pages. Preserve them rather
            // than discarding them to make replacement possible.
            try CatalogDatabaseSidecarHelpers.requireNoSidecars(at: liveDatabaseURL, fileManager: fileManager)
            try verifyRegularFile(at: preRestoreBackupItemURL, fileManager: fileManager)
            try CatalogDatabaseSidecarHelpers.requireNoSidecars(at: preRestoreBackupItemURL, fileManager: fileManager)
            let expectedChecksum = try CatalogSnapshotHashing.sha256Hex(of: preRestoreBackupItemURL)
            try fileManager.copyItem(at: preRestoreBackupItemURL, to: rollbackCopyURL)

            let restoredURL = try fileReplacer.replaceItem(
                at: liveDatabaseURL,
                withItemAt: rollbackCopyURL,
                backupItemName: quarantineBackupName,
                options: [.withoutDeletingBackupItem]
            )

            try verifyReplacementPath(restoredURL, matches: liveDatabaseURL)
            try verifyRegularFile(at: restoredURL, fileManager: fileManager)
            try verifyRegularFile(at: quarantineBackupItemURL, fileManager: fileManager)
            try CatalogDatabaseSidecarHelpers.requireNoSidecars(at: restoredURL, fileManager: fileManager)
            try CatalogDatabaseSidecarHelpers.requireNoSidecars(at: quarantineBackupItemURL, fileManager: fileManager)
            guard try CatalogSnapshotHashing.sha256Hex(of: restoredURL) == expectedChecksum else {
                throw CatalogSnapshotError.integrityCheckFailed
            }
            // Do not migrate or open the database for writing: an old schema is valid here.
            // A successful return requires a readable, nonempty SQLite catalogue and closed queue.
            try CatalogDatabase.withReadonlyQueue(at: restoredURL) { db in
                guard let pageCount = try Int.fetchOne(db, sql: "PRAGMA page_count"),
                      pageCount > 0 else {
                    throw CatalogSnapshotError.integrityCheckFailed
                }
                try CatalogDatabase.performQuickCheck(on: db)
            }
            try CatalogDatabaseSidecarHelpers.requireNoSidecars(at: restoredURL, fileManager: fileManager)
        } catch {
            // Do not retry replacement or remove the retained original, quarantine, or work folder.
            throw CatalogSnapshotError.manualInterventionRequired
        }
    }
}
