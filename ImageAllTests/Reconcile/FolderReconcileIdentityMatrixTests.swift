import GRDB
import UniformTypeIdentifiers
import XCTest
@testable import ImageAll

/// Handoff 10.4 identity and asset-fact matrix.
final class FolderReconcileIdentityMatrixTests: XCTestCase {
    func testFirstScanCreatesCurrentAssetWithRevisionOne() throws {
        let fixture = FolderReconcileTestSupport.TempFixtureRoot()
        defer { fixture.cleanup() }
        let (database, sourceID, coordinator, _) = try makeScanHarness(fixture: fixture, label: "first")
        _ = try runOnce(coordinator: coordinator)
        let rows = try FolderReconcileTestSupport.fetchAssetRows(database: database, sourceID: sourceID)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].locatorState, "current")
        XCTAssertEqual(rows[0].availability, "available")
        XCTAssertEqual(rows[0].contentRevision, 1)
        XCTAssertEqual(rows[0].lastSeenGeneration, 1)
        XCTAssertNotNil(rows[0].sizeBytes)
        XCTAssertNotNil(rows[0].modifiedAtNs)
        XCTAssertNil(rows[0].sha256)
    }

    func testIdempotentRescanRetainsAssetIDRevisionAndFingerprint() throws {
        let fixture = FolderReconcileTestSupport.TempFixtureRoot()
        defer { fixture.cleanup() }
        let (database, sourceID, coordinator, queue) = try makeScanHarness(fixture: fixture, label: "idem")
        _ = try runOnce(coordinator: coordinator)
        let first = try FolderReconcileTestSupport.fetchAssetRows(database: database, sourceID: sourceID)
        let root = try XCTUnwrap(fixture.roots.first)
        let reader = FoundationFolderFileResourceReader()
        for url in [root.appendingPathComponent("a.png"), root.appendingPathComponent("missing.png")] {
            XCTAssertEqual(reader.snapshot(for: url), FolderFileResourceSnapshot(
                sizeBytes: reader.fileSizeBytes(for: url),
                modifiedAtNs: reader.modifiedAtNs(for: url),
                resourceID: reader.resourceIdentifier(for: url)
            ))
        }
        _ = try FolderReconcileTestSupport.enqueueReconcileJob(queue: queue, sourceID: sourceID, jobID: UUID())
        _ = try runOnce(coordinator: coordinator, owner: "w2")
        let second = try FolderReconcileTestSupport.fetchAssetRows(database: database, sourceID: sourceID)
        XCTAssertEqual(second.filter { $0.locatorState == "current" }.count, 1)
        XCTAssertEqual(second[0].id, first[0].id)
        XCTAssertEqual(second[0].contentRevision, 1)
        XCTAssertEqual(second[0].sizeBytes, first[0].sizeBytes)
        XCTAssertEqual(second[0].resourceID, first[0].resourceID)
        if ProcessInfo.processInfo.environment["IMAGEALL_MEASURE_FOLDER_RESCAN"] == "1" {
            try measureRepeatedScans(fixture: fixture)
            return
        }
        XCTAssertEqual(second[0].lastSeenGeneration, 2)

        // The file arrived unchanged, but its indexed catalog name needs repair.
        try database.pool.write { db in
            try db.execute(sql: "UPDATE asset SET file_name = 'outdated.png' WHERE id = ?", arguments: [first[0].id])
        }
        _ = try FolderReconcileTestSupport.enqueueReconcileJob(queue: queue, sourceID: sourceID)
        XCTAssertEqual(try runOnce(coordinator: coordinator)?.snapshot.state, .completed)
        try database.pool.write { db in
            let matches = try String.fetchAll(db, sql: """
                SELECT asset.id FROM asset_search JOIN asset ON asset.rowid = asset_search.rowid
                WHERE asset_search MATCH '"a.png"'
                """)
            XCTAssertEqual(matches, [first[0].id])
            try db.execute(sql: "INSERT INTO asset_search(asset_search, rank) VALUES ('integrity-check', 1)")
        }

    }

    private func measureRepeatedScans(fixture: FolderReconcileTestSupport.TempFixtureRoot) throws {
        let root = try fixture.makeRoot(label: "rescan-scale")
        let mediaCount = 8_192
        let data = FolderReconcileTestSupport.minimalPNGData()
        let paths = (0..<mediaCount).map { "folder-\($0 / 128)/file-\($0).png" }
        for path in paths {
            try fixture.writeFile(root: root, relativePath: path, contents: data)
        }

        let (database, sourceID, coordinator, queue) = try makeScanHarness(fixture: fixture, label: "rescan-scale", root: root)
        XCTAssertEqual(try runOnce(coordinator: coordinator)?.snapshot.state, .completed)
        let initial = try FolderReconcileTestSupport.fetchAssetRows(database: database, sourceID: sourceID)
        let originalIDs = Set(initial.map(\.id))
        XCTAssertEqual(originalIDs.count, mediaCount)
        let changedPaths = Array(paths.prefix(4))

        for round in 1...5 {
            for workload in ["unchanged", "four_edits"] {
                if workload == "four_edits" {
                    for path in changedPaths {
                        try (data + Data(repeating: 0xA5, count: round)).write(to: root.appendingPathComponent(path))
                    }
                }
                _ = try FolderReconcileTestSupport.enqueueReconcileJob(queue: queue, sourceID: sourceID, jobID: UUID())
                let start = DispatchTime.now().uptimeNanoseconds
                let result = try XCTUnwrap(runOnce(coordinator: coordinator))
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                XCTAssertEqual(result.snapshot.state, .completed)
                XCTAssertEqual(result.snapshot.progress.completed, mediaCount)

                let rows = try FolderReconcileTestSupport.fetchAssetRows(database: database, sourceID: sourceID)
                XCTAssertEqual(Set(rows.map(\.id)), originalIDs)
                XCTAssertTrue(rows.allSatisfy { $0.locatorState == "current" && $0.availability == "available" })
                let expectedEditedRevision = workload == "four_edits" ? round + 1 : round
                XCTAssertTrue(rows.allSatisfy { row in
                    row.contentRevision == (changedPaths.contains(row.relativePath) ? expectedEditedRevision : 1)
                })
                print("FOLDER_RESCAN media=\(mediaCount) round=\(round) workload=\(workload) ms=\(elapsed)")
            }
        }
    }

    func testIdempotentRescanPreservesCompletedSHA256() throws {
        let fixture = FolderReconcileTestSupport.TempFixtureRoot()
        defer { fixture.cleanup() }
        let (database, sourceID, coordinator, queue) = try makeScanHarness(
            fixture: fixture,
            label: "preserve-sha"
        )
        _ = try runOnce(coordinator: coordinator)
        let first = try XCTUnwrap(
            FolderReconcileTestSupport.fetchAssetRows(
                database: database,
                sourceID: sourceID
            ).first
        )
        let completedSHA256 = Data(repeating: 0xA5, count: 32)
        try database.pool.write { db in
            try db.execute(
                sql: "UPDATE file_fingerprint SET sha256 = ? WHERE asset_id = ?",
                arguments: [completedSHA256, first.id]
            )
        }

        _ = try FolderReconcileTestSupport.enqueueReconcileJob(
            queue: queue,
            sourceID: sourceID,
            jobID: UUID()
        )
        _ = try runOnce(coordinator: coordinator, owner: "w2")

        let rescanned = try XCTUnwrap(
            FolderReconcileTestSupport.fetchAssetRows(
                database: database,
                sourceID: sourceID
            ).first
        )
        XCTAssertEqual(rescanned.id, first.id)
        XCTAssertEqual(rescanned.contentRevision, first.contentRevision)
        XCTAssertEqual(rescanned.sha256, completedSHA256)
    }

    func testRescanClearsCompletedSHA256WhenFileMetadataChanges() throws {
        let fixture = FolderReconcileTestSupport.TempFixtureRoot()
        defer { fixture.cleanup() }
        let root = try fixture.makeRoot(label: "clear-stale-sha")
        let fileURL = try fixture.writeFile(
            root: root,
            relativePath: "a.png",
            contents: FolderReconcileTestSupport.minimalPNGData()
        )
        let (database, sourceID, coordinator, queue) = try makeScanHarness(
            fixture: fixture,
            label: "clear-stale-sha",
            root: root
        )
        _ = try runOnce(coordinator: coordinator)
        let first = try XCTUnwrap(
            FolderReconcileTestSupport.fetchAssetRows(
                database: database,
                sourceID: sourceID
            ).first
        )
        try database.pool.write { db in
            try db.execute(
                sql: "UPDATE file_fingerprint SET sha256 = ? WHERE asset_id = ?",
                arguments: [Data(repeating: 0xA5, count: 32), first.id]
            )
        }
        try (FolderReconcileTestSupport.minimalPNGData() + Data([0xFF])).write(to: fileURL)

        _ = try FolderReconcileTestSupport.enqueueReconcileJob(
            queue: queue,
            sourceID: sourceID,
            jobID: UUID()
        )
        _ = try runOnce(coordinator: coordinator, owner: "w2")

        let rescanned = try XCTUnwrap(
            FolderReconcileTestSupport.fetchAssetRows(
                database: database,
                sourceID: sourceID
            ).first { $0.locatorState == "current" }
        )
        XCTAssertNil(rescanned.sha256)
        XCTAssertEqual(rescanned.contentRevision, 2)
    }

    func testMoveReconnectPreservesAssetIDTagAndLocator() throws {
        let fixture = FolderReconcileTestSupport.TempFixtureRoot()
        defer { fixture.cleanup() }
        let root = try fixture.makeRoot(label: "move")
        try fixture.writeFile(root: root, relativePath: "old/p.png", contents: FolderReconcileTestSupport.minimalPNGData())
        let (database, sourceID, coordinator, queue) = try makeScanHarness(fixture: fixture, label: "move", root: root)
        _ = try runOnce(coordinator: coordinator)
        let before = try FolderReconcileTestSupport.fetchAssetRows(database: database, sourceID: sourceID)[0]
        try FolderReconcileTestSupport.seedActiveTag(database: database, assetID: before.id, label: "keep")
        let oldURL = root.appendingPathComponent("old/p.png")
        let newURL = root.appendingPathComponent("new/p.png")
        try FileManager.default.createDirectory(at: newURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: oldURL, to: newURL)
        _ = try FolderReconcileTestSupport.enqueueReconcileJob(queue: queue, sourceID: sourceID, jobID: UUID())
        _ = try runOnce(coordinator: coordinator, owner: "w2")
        let rows = try FolderReconcileTestSupport.fetchAssetRows(database: database, sourceID: sourceID)
        XCTAssertEqual(rows.filter { $0.locatorState == "current" }.count, 1)
        let current = rows.first { $0.locatorState == "current" }!
        XCTAssertEqual(current.id, before.id)
        XCTAssertEqual(current.relativePath, "new/p.png")
        XCTAssertEqual(current.contentRevision, 1)
        XCTAssertEqual(current.tagCount, 1)
        XCTAssertEqual(current.resourceID, before.resourceID)
    }

    func testResourceIDChangeSamePathReplacesWithHistoricalLocator() throws {
        let fixture = FolderReconcileTestSupport.TempFixtureRoot()
        defer { fixture.cleanup() }
        let root = try fixture.makeRoot(label: "replace")
        try fixture.writeFile(root: root, relativePath: "a.png", contents: FolderReconcileTestSupport.minimalPNGData())
        let (database, sourceID, coordinator, queue) = try makeScanHarness(fixture: fixture, label: "replace", root: root)
        _ = try runOnce(coordinator: coordinator)
        let first = try FolderReconcileTestSupport.fetchAssetRows(database: database, sourceID: sourceID)[0]
        try FolderReconcileTestSupport.seedActiveTag(database: database, assetID: first.id, label: "old-tag")
        try FileManager.default.removeItem(at: root.appendingPathComponent("a.png"))
        _ = try fixture.writeFile(root: root, relativePath: "a.png", contents: FolderReconcileTestSupport.minimalPNGData() + Data([0xAA]))
        _ = try FolderReconcileTestSupport.enqueueReconcileJob(queue: queue, sourceID: sourceID, jobID: UUID())
        _ = try runOnce(coordinator: coordinator, owner: "w2")
        let rows = try FolderReconcileTestSupport.fetchAssetRows(database: database, sourceID: sourceID)
        XCTAssertEqual(rows.filter { $0.locatorState == "historical" }.count, 1)
        XCTAssertEqual(rows.filter { $0.locatorState == "current" }.count, 1)
        XCTAssertNotEqual(rows.first { $0.locatorState == "current" }?.id, first.id)
        XCTAssertEqual(rows.first { $0.locatorState == "current" }?.contentRevision, 1)
        XCTAssertEqual(rows.first { $0.locatorState == "current" }?.tagCount, 0)
    }

    func testResourceIDOnlyRemountDriftRetainsAssetAndRefreshesFingerprint() throws {
        let fixture = FolderReconcileTestSupport.TempFixtureRoot()
        defer { fixture.cleanup() }
        let root = try fixture.makeRoot(label: "rid-remount")
        try fixture.writeFile(root: root, relativePath: "a.png", contents: FolderReconcileTestSupport.minimalPNGData())
        let (database, sourceID, coordinator, queue) = try makeScanHarness(
            fixture: fixture,
            label: "rid-remount",
            root: root
        )
        _ = try runOnce(coordinator: coordinator)
        let first = try FolderReconcileTestSupport.fetchAssetRows(database: database, sourceID: sourceID)[0]
        let staleResourceID = Data([0xCA, 0xFE, 0xBA, 0xBE, 0x10, 0x20, 0x30, 0x40])
        XCTAssertNotEqual(first.resourceID, staleResourceID)
        try database.pool.write { db in
            try db.execute(
                sql: "UPDATE file_fingerprint SET resource_id = ? WHERE asset_id = ?",
                arguments: [staleResourceID, first.id.lowercased()]
            )
        }
        try FolderReconcileTestSupport.seedActiveTag(database: database, assetID: first.id, label: "keep")
        _ = try FolderReconcileTestSupport.enqueueReconcileJob(queue: queue, sourceID: sourceID, jobID: UUID())
        _ = try runOnce(coordinator: coordinator, owner: "w2")
        let rows = try FolderReconcileTestSupport.fetchAssetRows(database: database, sourceID: sourceID)
        XCTAssertEqual(rows.filter { $0.locatorState == "historical" }.count, 0)
        XCTAssertEqual(rows.filter { $0.locatorState == "current" }.count, 1)
        let current = try XCTUnwrap(rows.first { $0.locatorState == "current" })
        XCTAssertEqual(current.id, first.id)
        XCTAssertEqual(current.contentRevision, 1)
        XCTAssertEqual(current.tagCount, 1)
        XCTAssertEqual(current.sizeBytes, first.sizeBytes)
        XCTAssertEqual(current.modifiedAtNs, first.modifiedAtNs)
        XCTAssertNotEqual(current.resourceID, staleResourceID)
        XCTAssertEqual(current.resourceID, first.resourceID)
    }

    func testDualNilResourceIDRetainsAssetOnRescan() throws {
        let url = try makeTempDatabaseURL()
        let database = try CatalogDatabase.open(at: url)
        let queue = FolderReconcileTestSupport.makeQueue(database: database)
        let sourceID = UUID()
        let fixture = FolderReconcileTestSupport.TempFixtureRoot()
        defer { fixture.cleanup() }
        let root = try fixture.makeRoot(label: "nil")
        let bookmark = root.path.data(using: .utf8)!
        try FolderReconcileTestSupport.seedActiveFolderSource(database: database, sourceID: sourceID, bookmark: bookmark)
        let repository = GRDBFolderReconcileRepository(queue: queue)
        _ = try FolderReconcileTestSupport.enqueueReconcileJob(queue: queue, sourceID: sourceID)
        let lease = try XCTUnwrap(try queue.claimNext(ClaimNextInput(owner: "w", leaseDurationMs: 1000)))
        let begin = try repository.beginGeneration(
            FolderReconcileTestSupport.beginGenerationInput(lease: lease, sourceID: sourceID, leaseDurationMs: 1000)
        )
        let obs = FolderReconcileAssetObservation(
            relativePath: "x.png", fileName: "x.png", mediaType: UTType.png.identifier,
            width: 2, height: 2, mediaCreatedAtMs: nil, availability: .available,
            sizeBytes: 10, modifiedAtNs: 20, resourceID: nil, movePathProbe: nil
        )
        _ = try repository.commitAssetBatch(
            FolderAssetBatchInput(
                lease: lease, sourceID: sourceID, generation: begin.generation,
                startedDirtyEpoch: begin.startedDirtyEpoch, checkpoint: begin.checkpoint,
                observations: [obs], leaseDurationMs: 1000, outcome: .continue
            )
        )
        let firstID = try database.pool.read { db in
            try String.fetchOne(db, sql: "SELECT id FROM asset WHERE locator_state = 'current'")
        }
        _ = try repository.commitAssetBatch(
            FolderAssetBatchInput(
                lease: lease, sourceID: sourceID, generation: begin.generation,
                startedDirtyEpoch: begin.startedDirtyEpoch, checkpoint: begin.checkpoint,
                observations: [obs], leaseDurationMs: 1000, outcome: .continue
            )
        )
        let secondID = try database.pool.read { db in
            try String.fetchOne(db, sql: "SELECT id FROM asset WHERE locator_state = 'current'")
        }
        XCTAssertEqual(firstID, secondID)
    }

    func testHardlinkAddsIdentityConflictAndSecondCurrentLocator() throws {
        let fixture = FolderReconcileTestSupport.TempFixtureRoot()
        defer { fixture.cleanup() }
        let root = try fixture.makeRoot(label: "hardlink")
        try fixture.writeFile(root: root, relativePath: "a.png", contents: FolderReconcileTestSupport.minimalPNGData())
        let (database, sourceID, coordinator, queue) = try makeScanHarness(fixture: fixture, label: "hardlink", root: root)
        _ = try runOnce(coordinator: coordinator)
        let primary = root.appendingPathComponent("a.png")
        try FileManager.default.linkItem(at: primary, to: root.appendingPathComponent("link.png"))
        _ = try FolderReconcileTestSupport.enqueueReconcileJob(queue: queue, sourceID: sourceID, jobID: UUID())
        let result = try XCTUnwrap(try runOnce(coordinator: coordinator, owner: "w2"))
        let rows = try FolderReconcileTestSupport.fetchAssetRows(database: database, sourceID: sourceID)
        XCTAssertEqual(rows.filter { $0.locatorState == "current" }.count, 2)
        let decoded = try FolderReconcileCheckpointCodec.decode(XCTUnwrap(result.snapshot.checkpoint?.data))
        XCTAssertGreaterThanOrEqual(decoded.identityConflicts, 1)
    }

    func testMultipleMoveCandidatesRecordsConflictViaHandler() throws {
        let fixture = FolderReconcileTestSupport.TempFixtureRoot()
        defer { fixture.cleanup() }
        let root = try fixture.makeRoot(label: "multi")
        try fixture.writeFile(root: root, relativePath: "a.png", contents: FolderReconcileTestSupport.minimalPNGData())
        let (database, sourceID, coordinator, queue) = try makeScanHarness(fixture: fixture, label: "multi", root: root)
        _ = try runOnce(coordinator: coordinator)
        let primary = root.appendingPathComponent("a.png")
        try FileManager.default.linkItem(at: primary, to: root.appendingPathComponent("link.png"))
        _ = try FolderReconcileTestSupport.enqueueReconcileJob(queue: queue, sourceID: sourceID, jobID: UUID())
        _ = try runOnce(coordinator: coordinator, owner: "w2")
        let moved = root.appendingPathComponent("moved/p.png")
        try FileManager.default.createDirectory(at: moved.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: primary, to: moved)
        try FileManager.default.removeItem(at: root.appendingPathComponent("link.png"))
        _ = try FolderReconcileTestSupport.enqueueReconcileJob(queue: queue, sourceID: sourceID, jobID: UUID())
        let result = try XCTUnwrap(try runOnce(coordinator: coordinator, owner: "w3"))
        let decoded = try FolderReconcileCheckpointCodec.decode(XCTUnwrap(result.snapshot.checkpoint?.data))
        XCTAssertGreaterThanOrEqual(decoded.identityConflicts, 1)
    }

    func testOldPathProbeErrorRecordsConflictViaHandler() throws {
        let fixture = FolderReconcileTestSupport.TempFixtureRoot()
        defer { fixture.cleanup() }
        let root = try fixture.makeRoot(label: "probe")
        try fixture.writeFile(root: root, relativePath: "old/p.png", contents: FolderReconcileTestSupport.minimalPNGData())
        let url = try makeTempDatabaseURL()
        let database = try CatalogDatabase.open(at: url)
        let queue = FolderReconcileTestSupport.makeQueue(database: database)
        let sourceID = UUID()
        let bookmark = root.path.data(using: .utf8)!
        try FolderReconcileTestSupport.seedActiveFolderSource(database: database, sourceID: sourceID, bookmark: bookmark)
        _ = try FolderReconcileTestSupport.enqueueReconcileJob(queue: queue, sourceID: sourceID)
        let (handler, _) = FolderReconcileTestSupport.makeHandler(database: database, root: root, bookmark: bookmark)
        let coordinator = FolderReconcileTestSupport.makeCoordinator(queue: queue, handler: handler)
        _ = try runOnce(coordinator: coordinator)
        let oldURL = root.appendingPathComponent("old/p.png")
        let newURL = root.appendingPathComponent("new/p.png")
        try FileManager.default.createDirectory(at: newURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: oldURL, to: newURL)
        _ = try fixture.writeFile(root: root, relativePath: "old/p.png", contents: Data([0x00]))
        let reader = ProbeFailingFileResourceReader(failResourceIDFor: oldURL)
        let (handler2, _) = FolderReconcileTestSupport.makeHandler(
            database: database,
            root: root,
            bookmark: bookmark,
            fileResourceReader: reader
        )
        let coordinator2 = FolderReconcileTestSupport.makeCoordinator(queue: queue, handler: handler2)
        _ = try FolderReconcileTestSupport.enqueueReconcileJob(queue: queue, sourceID: sourceID, jobID: UUID())
        let result = try XCTUnwrap(try coordinator2.claimAndExecuteOnce(ClaimNextInput(owner: "w2", leaseDurationMs: 1000)))
        let decoded = try FolderReconcileCheckpointCodec.decode(XCTUnwrap(result.snapshot.checkpoint?.data))
        XCTAssertGreaterThanOrEqual(decoded.identityConflicts, 1)
    }

    func testUnsupportedAssetStoresFingerprintViaHandler() throws {
        let fixture = FolderReconcileTestSupport.TempFixtureRoot()
        defer { fixture.cleanup() }
        let root = try fixture.makeRoot(label: "unsupported")
        let bmp = try XCTUnwrap(FolderReconcileTestSupport.minimalBMPData())
        try fixture.writeFile(root: root, relativePath: "a.bmp", contents: bmp)
        let (database, sourceID, coordinator, _) = try makeScanHarness(fixture: fixture, label: "unsupported", root: root, relative: "a.bmp")
        _ = try runOnce(coordinator: coordinator)
        let rows = try FolderReconcileTestSupport.fetchAssetRows(database: database, sourceID: sourceID)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].availability, "unsupported")
        XCTAssertNotNil(rows[0].sizeBytes)
        XCTAssertNotNil(rows[0].resourceID)
    }

    func testPriorResourceIDToNilSamePathMarksUnreadableConflict() throws {
        let fixture = FolderReconcileTestSupport.TempFixtureRoot()
        defer { fixture.cleanup() }
        let root = try fixture.makeRoot(label: "id-nil")
        try fixture.writeFile(root: root, relativePath: "a.png", contents: FolderReconcileTestSupport.minimalPNGData())
        let (database, sourceID, coordinator, queue) = try makeScanHarness(fixture: fixture, label: "id-nil", root: root)
        _ = try runOnce(coordinator: coordinator)
        let first = try FolderReconcileTestSupport.fetchAssetRows(database: database, sourceID: sourceID)
        XCTAssertEqual(first.count, 1)
        XCTAssertNotNil(first[0].resourceID)
        _ = try FolderReconcileTestSupport.enqueueReconcileJob(queue: queue, sourceID: sourceID, jobID: UUID())
        let (handler2, _) = FolderReconcileTestSupport.makeHandler(
            database: database,
            root: root,
            bookmark: root.path.data(using: .utf8)!,
            fileResourceReader: NilResourceIDFileResourceReader()
        )
        let coordinator2 = FolderReconcileTestSupport.makeCoordinator(queue: queue, handler: handler2)
        let result = try XCTUnwrap(try coordinator2.claimAndExecuteOnce(ClaimNextInput(owner: "w2", leaseDurationMs: 1000)))
        let decoded = try FolderReconcileCheckpointCodec.decode(XCTUnwrap(result.snapshot.checkpoint?.data))
        XCTAssertEqual(decoded.identityConflicts, 1)
        let after = try FolderReconcileTestSupport.fetchAssetRows(database: database, sourceID: sourceID)
        XCTAssertEqual(after.filter { $0.locatorState == "current" }.count, 1)
        let current = after.first { $0.locatorState == "current" }!
        XCTAssertEqual(current.id, first[0].id)
        XCTAssertEqual(current.relativePath, first[0].relativePath)
        XCTAssertEqual(current.contentRevision, first[0].contentRevision)
        XCTAssertEqual(current.sizeBytes, first[0].sizeBytes)
        XCTAssertEqual(current.modifiedAtNs, first[0].modifiedAtNs)
        XCTAssertEqual(current.resourceID, first[0].resourceID)
        XCTAssertEqual(current.availability, "unreadable")
        XCTAssertEqual(current.lastSeenGeneration, 2)
    }

    func testPriorNilResourceIDToIDSamePathMarksUnreadableConflict() throws {
        let fixture = FolderReconcileTestSupport.TempFixtureRoot()
        defer { fixture.cleanup() }
        let root = try fixture.makeRoot(label: "nil-id")
        try fixture.writeFile(root: root, relativePath: "a.png", contents: FolderReconcileTestSupport.minimalPNGData())
        let url = try makeTempDatabaseURL()
        let database = try CatalogDatabase.open(at: url)
        let queue = FolderReconcileTestSupport.makeQueue(database: database)
        let sourceID = UUID()
        let bookmark = root.path.data(using: .utf8)!
        try FolderReconcileTestSupport.seedActiveFolderSource(database: database, sourceID: sourceID, bookmark: bookmark)
        _ = try FolderReconcileTestSupport.enqueueReconcileJob(queue: queue, sourceID: sourceID)
        let (handler1, _) = FolderReconcileTestSupport.makeHandler(
            database: database,
            root: root,
            bookmark: bookmark,
            fileResourceReader: NilResourceIDFileResourceReader()
        )
        let coordinator1 = FolderReconcileTestSupport.makeCoordinator(queue: queue, handler: handler1)
        _ = try runOnce(coordinator: coordinator1)
        let first = try FolderReconcileTestSupport.fetchAssetRows(database: database, sourceID: sourceID)
        XCTAssertEqual(first.count, 1)
        XCTAssertNil(first[0].resourceID)
        _ = try FolderReconcileTestSupport.enqueueReconcileJob(queue: queue, sourceID: sourceID, jobID: UUID())
        let (handler2, _) = FolderReconcileTestSupport.makeHandler(database: database, root: root, bookmark: bookmark)
        let coordinator2 = FolderReconcileTestSupport.makeCoordinator(queue: queue, handler: handler2)
        let result = try XCTUnwrap(try coordinator2.claimAndExecuteOnce(ClaimNextInput(owner: "w2", leaseDurationMs: 1000)))
        let decoded = try FolderReconcileCheckpointCodec.decode(XCTUnwrap(result.snapshot.checkpoint?.data))
        XCTAssertEqual(decoded.identityConflicts, 1)
        let after = try FolderReconcileTestSupport.fetchAssetRows(database: database, sourceID: sourceID)
        XCTAssertEqual(after.filter { $0.locatorState == "current" }.count, 1)
        let current = after.first { $0.locatorState == "current" }!
        XCTAssertEqual(current.id, first[0].id)
        XCTAssertEqual(current.relativePath, first[0].relativePath)
        XCTAssertEqual(current.contentRevision, first[0].contentRevision)
        XCTAssertEqual(current.sizeBytes, first[0].sizeBytes)
        XCTAssertEqual(current.modifiedAtNs, first[0].modifiedAtNs)
        XCTAssertNil(current.resourceID)
        XCTAssertEqual(current.availability, "unreadable")
        XCTAssertEqual(current.lastSeenGeneration, 2)
    }

    func testDuplicateObservationBatchViaCoordinatorIsIdempotent() throws {
        let fixture = FolderReconcileTestSupport.TempFixtureRoot()
        defer { fixture.cleanup() }
        let (database, sourceID, coordinator, queue) = try makeScanHarness(fixture: fixture, label: "dup")
        _ = try runOnce(coordinator: coordinator)
        let first = try FolderReconcileTestSupport.fetchAssetRows(database: database, sourceID: sourceID)
        _ = try FolderReconcileTestSupport.enqueueReconcileJob(queue: queue, sourceID: sourceID, jobID: UUID())
        _ = try runOnce(coordinator: coordinator, owner: "w2")
        let second = try FolderReconcileTestSupport.fetchAssetRows(database: database, sourceID: sourceID)
        XCTAssertEqual(second.filter { $0.locatorState == "current" }.count, 1)
        XCTAssertEqual(second[0].id, first[0].id)
        XCTAssertEqual(second[0].contentRevision, 1)
    }

    private func makeScanHarness(
        fixture: FolderReconcileTestSupport.TempFixtureRoot,
        label: String,
        root: URL? = nil,
        relative: String = "a.png"
    ) throws -> (CatalogDatabase, UUID, JobExecutionCoordinator, GRDBJobQueue) {
        let url = try makeTempDatabaseURL()
        let database = try CatalogDatabase.open(at: url)
        let queue = FolderReconcileTestSupport.makeQueue(database: database)
        let sourceID = UUID()
        let actualRoot = try root ?? fixture.makeRoot(label: label)
        if root == nil {
            try fixture.writeFile(root: actualRoot, relativePath: relative, contents: FolderReconcileTestSupport.minimalPNGData())
        }
        let bookmark = actualRoot.path.data(using: .utf8)!
        try FolderReconcileTestSupport.seedActiveFolderSource(database: database, sourceID: sourceID, bookmark: bookmark)
        _ = try FolderReconcileTestSupport.enqueueReconcileJob(queue: queue, sourceID: sourceID)
        let (handler, _) = FolderReconcileTestSupport.makeHandler(database: database, root: actualRoot, bookmark: bookmark)
        let coordinator = FolderReconcileTestSupport.makeCoordinator(queue: queue, handler: handler)
        return (database, sourceID, coordinator, queue)
    }

    private func runOnce(coordinator: JobExecutionCoordinator, owner: String = "w") throws -> JobExecutionResult? {
        try coordinator.claimAndExecuteOnce(ClaimNextInput(owner: owner, leaseDurationMs: 1000))
    }
}
