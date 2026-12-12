import AppKit
import CoreServices
import Darwin
import GRDB
import XCTest
@testable import ImageAll

final class FolderReconcileContractTests: XCTestCase {
    func testFileHintsAllowExactChangesAndRefuseUncertainTopology() {
        let file = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile)
        let modified = FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified)
        let xattr = FSEventStreamEventFlags(kFSEventStreamEventFlagItemXattrMod)
        let contentWithXattr = file | modified | xattr

        XCTAssertTrue(FoundationFolderFileSystemEventStreamFactory.allowsExactFileHint(contentWithXattr))
        XCTAssertFalse(FoundationFolderFileSystemEventStreamFactory.allowsExactFileHint(file | xattr))
        XCTAssertTrue(FoundationFolderFileSystemEventStreamFactory.allowsExactFileHint(
            file | FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated)
        ))
        XCTAssertTrue(FoundationFolderFileSystemEventStreamFactory.allowsExactFileHint(
            file | FSEventStreamEventFlags(kFSEventStreamEventFlagItemRemoved)
        ))
        for unsafeFlag in [kFSEventStreamEventFlagItemIsDir, kFSEventStreamEventFlagItemRenamed,
                           kFSEventStreamEventFlagItemIsHardlink, kFSEventStreamEventFlagKernelDropped] {
            XCTAssertFalse(FoundationFolderFileSystemEventStreamFactory.allowsExactFileHint(
                contentWithXattr | FSEventStreamEventFlags(unsafeFlag)
            ))
        }
    }

    func testExactFileAdditionsAndRemovalsUpdateFolderAncestorsAndPreserveMoveFallback() throws {
        let fixture = FolderReconcileTestSupport.TempFixtureRoot()
        defer { fixture.cleanup() }
        let root = try fixture.makeRoot(label: "exact-file-topology")
        guard let watchedRoot = FolderIncrementalRoot(root) else { throw XCTSkip("Local APFS required") }

        let sourceID = UUID()
        let bookmark = Data("topology-bookmark".utf8)
        let database = try CatalogDatabase.open(at: makeTempDatabaseURL())
        try FolderReconcileTestSupport.seedActiveFolderSource(
            database: database, sourceID: sourceID, bookmark: bookmark
        )
        let queue = FolderReconcileTestSupport.makeQueue(database: database)
        let clock = FixedJobClock(nowMs: FolderReconcileTestSupport.baseTimeMs)
        let access = FolderReconcileTestSupport.TestBookmarkPort(rootByBookmark: [bookmark: root])
        let streams = TestFolderEventStreamFactory()
        let tracker = FolderIncrementalReconcileTracker()
        let monitor = FolderSourceMonitoringCoordinator(
            repository: GRDBFolderSourceAuthorizationRepository(database: database), bookmarkPort: access,
            rootValidator: FolderRootValidator(), dirtyTrigger: FolderSourceDirtyTrigger(database: database, clock: clock),
            streamFactory: streams, clock: clock, incrementalTracker: tracker
        )
        let handler = FolderReconcileHandler(
            rootAccess: FolderReconcileTestSupport.makeSourceAccess(database: database, bookmarkPort: access),
            incrementalTracker: tracker
        )
        let execution = FolderReconcileTestSupport.makeCoordinator(queue: queue, handler: handler)
        defer { monitor.stop() }

        func runJob() throws -> FolderReconcileCheckpointV1 {
            let result = try XCTUnwrap(execution.claimAndExecuteOnce(.init(owner: "exact-topology", leaseDurationMs: 60_000)))
            XCTAssertEqual(result.snapshot.state, .completed)
            XCTAssertTrue(try queue.isSourceReconcileClean(sourceID: sourceID))
            return try FolderReconcileCheckpointCodec.decode(XCTUnwrap(result.snapshot.checkpoint).data)
        }
        func folders() throws -> [String] {
            try database.pool.read { db in
                try String.fetchAll(
                    db, sql: "SELECT relative_path FROM source_folder WHERE source_id = ? ORDER BY relative_path",
                    arguments: [sourceID.uuidString.lowercased()]
                )
            }
        }
        func rows() throws -> [FolderReconcileTestSupport.AssetRow] {
            try FolderReconcileTestSupport.fetchAssetRows(database: database, sourceID: sourceID)
        }
        func send(_ urls: [URL]) {
            let canonical = urls.map { url in
                watchedRoot.path + "/" + url.pathComponents.dropFirst(root.pathComponents.count).joined(separator: "/")
            }
            streams.send(.init(eventCount: canonical.count, flags: [], exactFilePaths: canonical))
        }

        let bytes = FolderReconcileTestSupport.minimalPNGData()
        for path in ["retained/a.png", "retained/b.png", "gone/child/old.png", "gone0/stable.png"] {
            _ = try fixture.writeFile(root: root, relativePath: path, contents: bytes)
        }
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("new/child"), withIntermediateDirectories: true
        )

        try monitor.start {}
        XCTAssertEqual(try runJob().candidateFiles, 4)
        let old = try XCTUnwrap(rows().first { $0.relativePath == "gone/child/old.png" })
        let gone = root.appendingPathComponent(old.relativePath)
        try FileManager.default.removeItem(at: gone)
        let added = root.appendingPathComponent("new/child/added.png")
        try bytes.write(to: added)
        send([gone, added])

        let delta = try runJob()
        XCTAssertEqual(delta.enumeratedEntries, 2)
        XCTAssertEqual(delta.candidateFiles, 1)
        XCTAssertEqual(try folders(), ["gone0", "new", "new/child", "retained"])
        let removed = try XCTUnwrap(rows().first { $0.id == old.id })
        XCTAssertEqual(removed.availability, AssetAvailability.missing.rawValue)
        XCTAssertEqual(removed.lastSeenGeneration, old.lastSeenGeneration)
        let inserted = try XCTUnwrap(rows().first { $0.relativePath == "new/child/added.png" })

        // Even a pair of exact path hints must fall back when a live resource
        // identifier belongs to another current asset path.
        let moved = root.appendingPathComponent("retained/moved.png")
        try FileManager.default.moveItem(at: added, to: moved)
        send([added, moved])
        XCTAssertEqual(try runJob().candidateFiles, 4)
        XCTAssertEqual(try folders(), ["gone0", "retained"])
        let movedRow = try XCTUnwrap(rows().first { $0.relativePath == "retained/moved.png" })
        XCTAssertEqual(movedRow.id, inserted.id)
        XCTAssertEqual(movedRow.availability, AssetAvailability.available.rawValue)
    }

    func testVolumeMountRestoresOfflineSourceAndStopRemovesRecoveryObserver() throws {
        let fixture = FolderReconcileTestSupport.TempFixtureRoot()
        defer { fixture.cleanup() }
        let root = try fixture.makeRoot(label: "volume-source-recovery")
        let marker = try fixture.writeFile(root: root, relativePath: "marker.png", contents: FolderReconcileTestSupport.minimalPNGData())
        let original = try Data(contentsOf: marker)
        let bookmark = Data("mount-bookmark".utf8)
        let database = try CatalogDatabase.open(at: makeTempDatabaseURL())
        let repository = GRDBFolderSourceAuthorizationRepository(database: database)
        let sourceID = UUID()
        try FolderReconcileTestSupport.seedActiveFolderSource(database: database, sourceID: sourceID, bookmark: bookmark)
        let bookmarkPort = MountTestBookmarkPort(bookmark: bookmark, root: root)
        let notifications = NotificationCenter()
        let streamFactory = TestFolderEventStreamFactory()
        let monitor = FolderSourceMonitoringCoordinator(
            repository: repository, bookmarkPort: bookmarkPort,
            rootValidator: FolderRootValidator(),
            dirtyTrigger: FolderSourceDirtyTrigger(database: database),
            streamFactory: streamFactory, volumeNotificationCenter: notifications
        )
        defer { monitor.stop() }
        let restored = expectation(description: "mounted source becomes active")
        restored.assertForOverFulfill = false
        try monitor.start(onChange: {
            if case let .folder(source) = try? repository.lookupSource(id: sourceID), source.state == .active {
                restored.fulfill()
            }
        }, enqueueInitialReconciles: false)
        XCTAssertEqual(try FolderAuthorizationTestSupport.fetchSourceState(database, sourceID: sourceID), .unavailable)
        XCTAssertEqual(streamFactory.startCount, 0)

        bookmarkPort.isMounted = true
        notifications.post(name: NSWorkspace.didMountNotification, object: nil)
        wait(for: [restored], timeout: 3)

        XCTAssertEqual(try FolderAuthorizationTestSupport.fetchSourceState(database, sourceID: sourceID), .active)
        XCTAssertEqual(streamFactory.startCount, 1)
        XCTAssertEqual(try activeFolderReconcileJobCount(database: database), 0)
        XCTAssertEqual(try Data(contentsOf: marker), original)
        monitor.stop()
        XCTAssertEqual(bookmarkPort.delegate.scopeStartCount, bookmarkPort.delegate.scopeStopCount)

        try repository.updateSourceState(sourceID: sourceID, state: .unavailable, nowMs: 2)
        notifications.post(name: NSWorkspace.didMountNotification, object: nil)
        XCTAssertEqual(try FolderAuthorizationTestSupport.fetchSourceState(database, sourceID: sourceID), .unavailable)
        XCTAssertEqual(streamFactory.startCount, 1)
    }

    func testFolderRecoveryKeepsDeniedSourceInactiveAndDoesNotOverrideConcurrentDisable() throws {
        let fixture = FolderReconcileTestSupport.TempFixtureRoot()
        defer { fixture.cleanup() }
        let root = try fixture.makeRoot(label: "denied-source-recovery")
        let bookmark = Data("denied-bookmark".utf8)
        let database = try CatalogDatabase.open(at: makeTempDatabaseURL())
        let repository = GRDBFolderSourceAuthorizationRepository(database: database)
        let sourceID = UUID()
        try FolderReconcileTestSupport.seedActiveFolderSource(database: database, sourceID: sourceID, bookmark: bookmark)
        try repository.updateSourceState(sourceID: sourceID, state: .unavailable, nowMs: 1)
        let deniedPort = MountTestBookmarkPort(bookmark: bookmark, root: root, scopeAllowed: false)
        deniedPort.isMounted = true
        let deniedStreams = TestFolderEventStreamFactory()
        let deniedMonitor = FolderSourceMonitoringCoordinator(
            repository: repository, bookmarkPort: deniedPort,
            rootValidator: FolderRootValidator(), dirtyTrigger: FolderSourceDirtyTrigger(database: database),
            streamFactory: deniedStreams
        )
        try deniedMonitor.start(onChange: {}, enqueueInitialReconciles: false)
        XCTAssertEqual(try FolderAuthorizationTestSupport.fetchSourceState(database, sourceID: sourceID), .authorizationRequired)
        XCTAssertEqual(deniedStreams.startCount, 0)
        deniedMonitor.stop()

        let bookmarkPort = FolderReconcileTestSupport.TestBookmarkPort(rootByBookmark: [bookmark: root])
        let streams = TestFolderEventStreamFactory(onStart: {
            try repository.disableFolderSource(sourceID: sourceID, nowMs: 2)
        })
        let monitor = FolderSourceMonitoringCoordinator(
            repository: repository, bookmarkPort: bookmarkPort,
            rootValidator: FolderRootValidator(), dirtyTrigger: FolderSourceDirtyTrigger(database: database),
            streamFactory: streams
        )
        defer { monitor.stop() }
        try monitor.start(onChange: {}, enqueueInitialReconciles: false)
        XCTAssertEqual(try FolderAuthorizationTestSupport.fetchSourceState(database, sourceID: sourceID), .disabled)
        XCTAssertEqual(streams.stopCount, 1)
        XCTAssertEqual(bookmarkPort.scopeStartCount, bookmarkPort.scopeStopCount)
        XCTAssertEqual(try activeFolderReconcileJobCount(database: database), 0)
    }

    func testFolderMonitorStartupRestoresRecoverableSourcesWithoutScanningOrEnablingDisabledSources() throws {
        let fixture = FolderReconcileTestSupport.TempFixtureRoot()
        defer { fixture.cleanup() }
        let root = try fixture.makeRoot(label: "startup-source-recovery")
        let database = try CatalogDatabase.open(at: makeTempDatabaseURL())
        let repository = GRDBFolderSourceAuthorizationRepository(database: database)
        let bookmark = Data("recovery-bookmark".utf8)
        var sourceIDs: [SourceState: UUID] = [:]
        for state in [SourceState.unavailable, .authorizationRequired, .disabled] {
            let sourceID = UUID()
            sourceIDs[state] = sourceID
            try FolderReconcileTestSupport.seedActiveFolderSource(
                database: database, sourceID: sourceID, bookmark: bookmark
            )
            try repository.updateSourceState(sourceID: sourceID, state: state, nowMs: 1)
        }
        let phoneSourceID = UUID()
        try FolderReconcileTestSupport.seedActiveFolderSource(
            database: database, sourceID: phoneSourceID, bookmark: bookmark
        )
        try repository.updateSourceState(sourceID: phoneSourceID, state: .unavailable, nowMs: 1)
        try database.pool.write { db in
            try db.execute(
                sql: "INSERT INTO phone_library_source (source_id, install_id, epoch, parent_path) VALUES (?, ?, ?, ?)",
                arguments: [phoneSourceID.uuidString.lowercased(), "synthetic-phone", "synthetic", root.path]
            )
        }
        let bookmarkPort = FolderReconcileTestSupport.TestBookmarkPort(rootByBookmark: [bookmark: root])
        let streams = TestFolderEventStreamFactory()
        let monitor = FolderSourceMonitoringCoordinator(
            repository: repository,
            bookmarkPort: bookmarkPort,
            rootValidator: FolderRootValidator(),
            dirtyTrigger: FolderSourceDirtyTrigger(database: database),
            streamFactory: streams
        )
        defer { monitor.stop() }

        try monitor.start(onChange: {}, enqueueInitialReconciles: false)

        for state in [SourceState.unavailable, .authorizationRequired, .disabled] {
            let sourceID = try XCTUnwrap(sourceIDs[state])
            guard case let .folder(source) = try repository.lookupSource(id: sourceID) else {
                return XCTFail("folder source missing")
            }
            XCTAssertEqual(source.state, state == .disabled ? .disabled : .active)
            XCTAssertEqual(source.scanGeneration, 0)
            XCTAssertEqual(source.dirtyEpoch, 0)
        }
        XCTAssertEqual(try FolderAuthorizationTestSupport.fetchSourceState(database, sourceID: phoneSourceID), .active)
        XCTAssertEqual(bookmarkPort.scopeStartCount, 3)
        XCTAssertEqual(streams.startCount, 2, "Start streams only for the ordinary folders")
        XCTAssertEqual(try activeFolderReconcileJobCount(database: database), 0)
        try monitor.synchronize(enqueueInitialReconciles: false)
        XCTAssertEqual(streams.startCount, 2)
        XCTAssertEqual(bookmarkPort.scopeStartCount, 4, "Only revalidate the managed source's root")
        monitor.stop()
        XCTAssertEqual(bookmarkPort.scopeStopCount, bookmarkPort.scopeStartCount)
    }

    func testFolderDirtyBatchIncrementsEpochAndCoalescesReconcileJob() throws {
        let url = try makeTempDatabaseURL()
        let database = try CatalogDatabase.open(at: url)
        let queue = FolderReconcileTestSupport.makeQueue(database: database)
        let sourceID = UUID()
        try FolderReconcileTestSupport.seedActiveFolderSource(
            database: database,
            sourceID: sourceID,
            bookmark: Data("bookmark".utf8)
        )
        _ = try FolderReconcileTestSupport.enqueueReconcileJob(
            queue: queue,
            sourceID: sourceID
        )
        let trigger = FolderSourceDirtyTrigger(
            database: database,
            clock: FixedJobClock(nowMs: FolderReconcileTestSupport.baseTimeMs)
        )

        XCTAssertTrue(try trigger.recordEventBatch(sourceID: sourceID, eventCount: 3))

        let evidence = try database.pool.read { db in
            (
                dirtyEpoch: try Int.fetchOne(
                    db,
                    sql: "SELECT dirty_epoch FROM source WHERE id = ?",
                    arguments: [sourceID.uuidString.lowercased()]
                ),
                activeJobCount: try Int.fetchOne(
                    db,
                    sql: """
                    SELECT COUNT(*) FROM job
                    WHERE coalescing_key = ?
                        AND state IN ('pending', 'running', 'paused', 'retryableFailed')
                    """,
                    arguments: [FolderReconcileJobFactory.coalescingKey(sourceID: sourceID)]
                )
            )
        }
        XCTAssertEqual(evidence.dirtyEpoch, 3)
        XCTAssertEqual(evidence.activeJobCount, 1)
    }

    func testWatchedInPlaceEditsAndFullRecovery() throws {
        let fixture = FolderReconcileTestSupport.TempFixtureRoot()
        defer { fixture.cleanup() }
        let root = try fixture.makeRoot(label: "watched-edit")
        guard FolderIncrementalRoot(root) != nil else { throw XCTSkip("Local APFS required") }
        let bookmark = Data("watched-edit-bookmark".utf8)
        let database = try CatalogDatabase.open(at: makeTempDatabaseURL())
        let sourceID = UUID()
        try FolderReconcileTestSupport.seedActiveFolderSource(database: database, sourceID: sourceID, bookmark: bookmark)
        let queue = FolderReconcileTestSupport.makeQueue(database: database)
        let clock = FixedJobClock(nowMs: FolderReconcileTestSupport.baseTimeMs)
        let bookmarkPort = FolderReconcileTestSupport.TestBookmarkPort(rootByBookmark: [bookmark: root])
        let benchmark = ProcessInfo.processInfo.environment["IMAGEALL_MEASURE_WATCHED_RECONCILE"]
        let liveEvents = benchmark?.hasPrefix("live-") == true
        let fullScan = benchmark?.hasSuffix("baseline") == true
        let streams = TestFolderEventStreamFactory()
        let eventSignal = DispatchSemaphore(value: 0)
        let streamFactory: any FolderFileSystemEventStreamFactory = liveEvents
            ? MeasuredFolderEventStreamFactory() : streams
        let tracker = fullScan ? nil : FolderIncrementalReconcileTracker()
        let monitor = FolderSourceMonitoringCoordinator(
            repository: GRDBFolderSourceAuthorizationRepository(database: database), bookmarkPort: bookmarkPort,
            rootValidator: FolderRootValidator(), dirtyTrigger: FolderSourceDirtyTrigger(database: database, clock: clock),
            streamFactory: streamFactory, clock: clock, incrementalTracker: tracker
        )
        let handler = FolderReconcileHandler(
            rootAccess: FolderReconcileTestSupport.makeSourceAccess(database: database, bookmarkPort: bookmarkPort),
            incrementalTracker: tracker
        )
        let execution = FolderReconcileTestSupport.makeCoordinator(queue: queue, handler: handler)
        defer { monitor.stop() }

        func runJob() throws -> JobRecordSnapshot {
            let result = try XCTUnwrap(execution.claimAndExecuteOnce(ClaimNextInput(
                owner: "watched-edit", leaseDurationMs: 60_000
            )))
            XCTAssertEqual(result.snapshot.state, .completed)
            XCTAssertTrue(try queue.isSourceReconcileClean(sourceID: sourceID))
            return result.snapshot
        }
        func requestFullScan() throws {
            try monitor.requestFullReconcile(sourceID: sourceID) {
                let command = try FolderReconcileJobFactory.makeEnqueueCommand(
                    jobID: UUID(), sourceID: sourceID, notBeforeMs: clock.nowMs
                )
                _ = try queue.enqueueOrReuseActive(command)
            }
        }
        func catalogRows() throws -> [FolderReconcileTestSupport.AssetRow] {
            try FolderReconcileTestSupport.fetchAssetRows(database: database, sourceID: sourceID)
        }
        func sendEdits(_ urls: [URL]) {
            streams.send(.init(eventCount: urls.count, flags: [], exactFilePaths: urls.map(\.path)))
        }

        let burstSize = benchmark.flatMap { mode in
            mode.contains("-burst-") ? mode.split(separator: "-").last.flatMap { Int($0) } : nil
        }
        let fileCount = benchmark == nil ? 6 : (benchmark?.contains("-large-") == true ? 32_768 : 8_192)
        let bytes = FolderReconcileTestSupport.minimalPNGData() + Data([0])
        let fixedDate = Date(timeIntervalSince1970: 1_750_000_000)
        let files = try (0..<fileCount).map { index in
            try fixture.writeFile(root: root, relativePath: "folder-\(index / 128)/file-\(index).png",
                                  contents: bytes, modificationDate: fixedDate)
        }
        if liveEvents {
            // Keep the large fixture's write burst outside the live watch.
            Thread.sleep(forTimeInterval: 0.6)
        }
        try monitor.start(onChange: { if liveEvents { eventSignal.signal() } })
        if liveEvents { XCTAssertEqual(eventSignal.wait(timeout: .now() + 5), .success) }
        XCTAssertEqual(try runJob().progress.completed, fileCount)
        let initialRows = try catalogRows()
        let query = GRDBAssetCatalogQueryRepository(database: database)
        let folders = try query.fetchSourceFolders(sourceID: sourceID)

        if let benchmark {
            let editCount = burstSize ?? (liveEvents ? 1 : 4)
            guard (1...fileCount).contains(editCount) else { return XCTFail("Invalid synthetic edit count") }
            let editStride = burstSize == nil ? 1 : fileCount / editCount
            let changed = (0..<editCount).map { files[$0 * editStride] }
            let changedPaths = Set(changed.map { String($0.path.dropFirst(root.path.count + 1)) })
            let initialIDs = initialRows.map(\.id)
            func dirtyEpoch() throws -> Int {
                try database.pool.read { db in
                    try XCTUnwrap(Int.fetchOne(db, sql: "SELECT dirty_epoch FROM source WHERE id = ?",
                                              arguments: [sourceID.uuidString.lowercased()]))
                }
            }
            func processCPUTimeInMicroseconds() -> Int64 {
                var usage = rusage()
                XCTAssertEqual(getrusage(RUSAGE_SELF, &usage), 0)
                return Int64(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1_000_000
                    + Int64(usage.ru_utime.tv_usec) + Int64(usage.ru_stime.tv_usec)
            }
            for round in 1...5 {
                if liveEvents {
                    Thread.sleep(forTimeInterval: 0.35)
                    XCTAssertEqual(eventSignal.wait(timeout: .now()), .timedOut, "No preceding event may enter this sample")
                }
                let expectedEpoch = try dirtyEpoch() + changed.count
                let beforeWrite = DispatchTime.now().uptimeNanoseconds
                for url in changed {
                    let handle = try FileHandle(forWritingTo: url)
                    defer { try? handle.close() }
                    try handle.seekToEnd()
                    try handle.write(contentsOf: Data([UInt8(round)]))
                    try handle.close()
                }
                let sinceWrite = DispatchTime.now().uptimeNanoseconds
                if liveEvents {
                    let deadline = DispatchTime.now() + 5
                    repeat {
                        guard eventSignal.wait(timeout: deadline) == .success else {
                            return XCTFail("FSEvents did not deliver the complete synthetic edit burst")
                        }
                    } while try dirtyEpoch() < expectedEpoch
                } else {
                    sendEdits(changed)
                }
                let cpuBeforeJob = processCPUTimeInMicroseconds()
                let queued = DispatchTime.now().uptimeNanoseconds
                let job = try runJob()
                let end = DispatchTime.now().uptimeNanoseconds
                let jobCPU = processCPUTimeInMicroseconds() - cpuBeforeJob
                let expectsFullScan = fullScan || changed.count > FolderIncrementalReconcileTracker.pathLimit
                if liveEvents && burstSize != nil && !expectsFullScan {
                    // The live stream can deliver events that require full recovery.
                    XCTAssertTrue([changed.count, fileCount].contains(job.progress.completed))
                } else {
                    XCTAssertEqual(job.progress.completed, expectsFullScan ? fileCount : changed.count)
                }
                let rows = try catalogRows()
                XCTAssertEqual(rows.map(\.id), initialIDs)
                XCTAssertTrue(rows.allSatisfy { $0.availability == "available" && $0.locatorState == "current" &&
                    $0.contentRevision == (changedPaths.contains($0.relativePath) ? round + 1 : 1)
                })
                XCTAssertEqual(try query.fetchSourceFolders(sourceID: sourceID), folders)
                print(
                    "FOLDER_WATCHED files=\(fileCount) edits=\(changed.count) route=\(benchmark) round=\(round) "
                        + "job_ns=\(end - queued) event_to_clean_ns=\(end - sinceWrite) "
                        + "write_to_clean_ns=\(end - beforeWrite) job_cpu_us=\(jobCPU) "
                        + "job_start_ns=\(queued) job_end_ns=\(end) candidates=\(job.progress.completed)"
                )
            }
            return
        }

        let first = try XCTUnwrap(initialRows.first)
        let digest = Data(repeating: 0xA5, count: 32)
        try database.pool.write { db in
            try db.execute(sql: "UPDATE file_fingerprint SET sha256 = ? WHERE asset_id = ?",
                           arguments: [digest, first.id])
        }
        let originalFingerprint = FoundationFolderFileResourceReader().snapshot(for: files[0])
        try (bytes.dropLast() + Data([1])).write(to: files[0])
        try FileManager.default.setAttributes([.modificationDate: fixedDate], ofItemAtPath: files[0].path)
        XCTAssertEqual(FoundationFolderFileResourceReader().snapshot(for: files[0]), originalFingerprint)
        try (bytes + Data([2])).write(to: files[1])
        sendEdits([files[0]])
        sendEdits([files[1], files[0]])
        XCTAssertEqual(try runJob().progress.completed, 2, "Only the two proven edits need scanning")
        let sparse = try catalogRows()
        XCTAssertEqual(sparse.map(\.id), initialRows.map(\.id))
        XCTAssertEqual(sparse.map(\.contentRevision), [2, 2, 1, 1, 1, 1])
        XCTAssertEqual(sparse.map(\.lastSeenGeneration), [2, 2, 1, 1, 1, 1])
        XCTAssertNil(sparse[0].sha256)
        XCTAssertEqual(try query.fetchSourceFolders(sourceID: sourceID), folders)

        try (bytes + Data([3])).write(to: files[2])
        sendEdits([files[2]])
        try requestFullScan()
        XCTAssertEqual(try runJob().progress.completed, fileCount, "A manual request still visits the entire folder")

        try FileManager.default.removeItem(at: files[5])
        try (bytes + Data([4])).write(to: files[3])
        sendEdits([files[3]])
        streams.send(.init(eventCount: 1, flags: [.mustScanSubdirectories, .kernelDropped]))
        XCTAssertEqual(try runJob().progress.completed, fileCount - 1)
        XCTAssertEqual(try catalogRows().last?.availability, "missing")

        // The event alone cannot justify updating a newly substituted inode.
        let oldURL = files[4]
        let temporaryFile = try fixture.writeFile(root: root, relativePath: "substitute.png", contents: bytes + Data([5]))
        try FileManager.default.removeItem(at: oldURL)
        try FileManager.default.moveItem(at: temporaryFile, to: oldURL)
        sendEdits([oldURL])
        XCTAssertEqual(try runJob().progress.completed, fileCount - 1)
        let replaced = try catalogRows().filter { $0.relativePath == "folder-0/file-4.png" }
        XCTAssertEqual(replaced.map(\.locatorState), ["current", "historical"])
        XCTAssertEqual(replaced.last?.id, initialRows[4].id)

        let limit = FolderIncrementalReconcileTracker.pendingPathLimit
        let additional = try (6...(limit + 2)).map { index in
            try fixture.writeFile(root: root, relativePath: "burst/file-\(index).png",
                                  contents: bytes, modificationDate: fixedDate)
        }
        let allPresent = Array(files.dropLast()) + additional
        XCTAssertEqual(allPresent.count, limit + 2)
        try requestFullScan()
        XCTAssertEqual(try runJob().progress.completed, allPresent.count)
        let edits = Array(additional.prefix(32))
        let repairPath = "burst/" + edits[0].lastPathComponent
        let writerCache: Int? = try database.pool.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA main.cache_size = -8192")
            return try Int.fetchOne(db, sql: "PRAGMA main.cache_size")
        }
        XCTAssertEqual(writerCache, -8192)
        try database.pool.write { db in
            try db.execute(sql: "UPDATE asset SET file_name = 'stale-name.png' WHERE relative_path = ?",
                           arguments: [repairPath])
            try db.execute(sql: """
                CREATE TABLE watched_name_write(path TEXT);
                CREATE TRIGGER watch_name_write AFTER UPDATE OF file_name ON asset
                BEGIN
                    INSERT INTO watched_name_write(path) VALUES(new.relative_path);
                END;
                """)
        }
        let beforeBurst = try catalogRows()
        for url in edits {
            try (bytes.dropLast() + Data([8])).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: fixedDate], ofItemAtPath: url.path)
        }
        sendEdits(Array(edits.prefix(16)))
        sendEdits(Array(edits.dropFirst(16)) + [edits[0]])
        XCTAssertEqual(try runJob().progress.completed, edits.count)
        try database.pool.write { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "PRAGMA main.cache_size"), writerCache)
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT path FROM watched_name_write"), [repairPath])
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT file_name FROM asset WHERE relative_path = ?",
                                             arguments: [repairPath]), edits[0].lastPathComponent)
            try db.execute(sql: "INSERT INTO asset_search(asset_search, rank) VALUES ('integrity-check', 1)")
            try db.execute(sql: "DROP TRIGGER watch_name_write; DROP TABLE watched_name_write")
        }
        let afterBurst = try catalogRows()
        let editedPaths = Set(edits.map { "burst/" + $0.lastPathComponent })
        XCTAssertEqual(afterBurst.map(\.id), beforeBurst.map(\.id))
        for (before, after) in zip(beforeBurst, afterBurst) {
            if editedPaths.contains(before.relativePath) {
                XCTAssertEqual(after.contentRevision, before.contentRevision + 1)
                XCTAssertEqual(after.modifiedAtNs, before.modifiedAtNs)
            } else {
                XCTAssertEqual(after, before)
            }
        }

        let beforeCancelFolders = try query.fetchSourceFolders(sourceID: sourceID)
        for url in edits { try (bytes + Data([9])).write(to: url) }
        sendEdits(edits)
        let recording = RecordingReconcileBatchPort(queue: queue)
        recording.afterCommit = { count in
            guard count == 1 else { return }
            try database.pool.write { db in
                try db.execute(sql: "UPDATE job SET control_request = 'cancel' WHERE state = 'running'")
            }
        }
        let controlledExecution = FolderReconcileTestSupport.makeCoordinator(
            queue: queue, handler: handler,
            leaseContextProvider: SpyJobLeaseContextProvider(queue: queue, batchPort: recording)
        )
        let cancelled = try XCTUnwrap(try controlledExecution.claimAndExecuteOnce(
            ClaimNextInput(owner: "watched-burst-cancel", leaseDurationMs: 60_000)
        ))
        XCTAssertEqual(cancelled.snapshot.state, .cancelled)
        XCTAssertEqual(recording.committedBatchSizes, [0, 0])
        XCTAssertEqual(try catalogRows(), afterBurst)
        XCTAssertEqual(try query.fetchSourceFolders(sourceID: sourceID), beforeCancelFolders)

        try requestFullScan()
        let settled = try runJob()
        let queued = Array(allPresent.prefix(limit))
        let waveSize = FolderIncrementalReconcileTracker.pathLimit
        func sendWaves(_ urls: [URL]) {
            for start in stride(from: 0, to: urls.count, by: waveSize) {
                sendEdits(Array(urls[start..<min(start + waveSize, urls.count)]))
            }
        }
        for url in queued { try (bytes + Data([10])).write(to: url) }
        let beforeQueued = try catalogRows()
        func checkQueuedAssets(_ updated: ArraySlice<URL>) throws {
            let paths = Set(updated.map { String($0.path.dropFirst(root.path.count + 1)) })
            let catalog = try catalogRows()
            XCTAssertEqual(catalog.map(\.id), beforeQueued.map(\.id))
            for (before, after) in zip(beforeQueued, catalog) {
                if before.locatorState == "current", paths.contains(before.relativePath) {
                    XCTAssertEqual(after.contentRevision, before.contentRevision + 1)
                    XCTAssertEqual(after.sizeBytes, Int64(bytes.count + 1))
                } else {
                    XCTAssertEqual(after, before)
                }
            }
        }
        sendWaves(queued)
        let firstWave = try XCTUnwrap(execution.claimAndExecuteOnce(.init(owner: "watch-queued-wave", leaseDurationMs: 60_000)))
        XCTAssertEqual(firstWave.snapshot.state, .completed)
        XCTAssertEqual(firstWave.snapshot.progress.completed, waveSize)
        let queuedEpoch = try XCTUnwrap(settled.startedDirtyEpoch) + queued.count
        XCTAssertEqual(firstWave.snapshot.startedDirtyEpoch, queuedEpoch)
        XCTAssertFalse(try queue.isSourceReconcileClean(sourceID: sourceID))
        try checkQueuedAssets(queued.prefix(waveSize))
        let lastWave = try runJob()
        XCTAssertEqual(lastWave.progress.completed, queued.count - waveSize)
        XCTAssertEqual(lastWave.startedDirtyEpoch, queuedEpoch + 1)
        try checkQueuedAssets(queued[...])
        let beyondBudget = allPresent.dropLast()
        for url in beyondBudget { try (bytes + Data([10, 11])).write(to: url) }
        sendWaves(Array(beyondBudget))
        XCTAssertEqual(try runJob().progress.completed, allPresent.count)
        XCTAssertEqual(try query.fetchSourceFolders(sourceID: sourceID), beforeCancelFolders)

        let beforeFailure = try catalogRows()
        try database.pool.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_watched_burst BEFORE UPDATE OF content_revision ON asset
                WHEN OLD.relative_path = 'burst/file-37.png'
                BEGIN
                    SELECT RAISE(ABORT, 'watched_burst_fault');
                END;
                """)
        }
        for url in edits { try (bytes + Data([12, 13, 14])).write(to: url) }
        sendEdits(edits)
        XCTAssertThrowsError(try execution.claimAndExecuteOnce(ClaimNextInput(
            owner: "watched-burst-fault", leaseDurationMs: 60_000
        ))) { error in
            XCTAssertTrue(String(describing: error).contains("watched_burst_fault"))
        }
        XCTAssertEqual(try catalogRows(), beforeFailure)
        XCTAssertFalse(try queue.isSourceReconcileClean(sourceID: sourceID))
        try database.pool.writeWithoutTransaction { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "PRAGMA main.cache_size"), writerCache)
        }
    }

    func testFolderMonitorRootLossMarksSourceUnavailableAndStopsAccess() throws {
        let fixture = FolderReconcileTestSupport.TempFixtureRoot()
        defer { fixture.cleanup() }
        let root = try fixture.makeRoot(label: "watch-root-loss")
        let bookmark = Data("watch-bookmark".utf8)
        let database = try CatalogDatabase.open(at: makeTempDatabaseURL())
        let sourceID = UUID()
        try FolderReconcileTestSupport.seedActiveFolderSource(
            database: database,
            sourceID: sourceID,
            bookmark: bookmark
        )
        let bookmarkPort = FolderReconcileTestSupport.TestBookmarkPort(
            rootByBookmark: [bookmark: root]
        )
        let streamFactory = TestFolderEventStreamFactory()
        let repository = GRDBFolderSourceAuthorizationRepository(database: database)
        let monitor = FolderSourceMonitoringCoordinator(
            repository: repository,
            bookmarkPort: bookmarkPort,
            rootValidator: FolderRootValidator(),
            dirtyTrigger: FolderSourceDirtyTrigger(database: database),
            streamFactory: streamFactory
        )
        try monitor.start(onChange: {})

        streamFactory.send(
            FolderFileSystemEventBatch(eventCount: 1, flags: [.rootChanged])
        )

        guard case let .folder(source) = try repository.lookupSource(id: sourceID) else {
            return XCTFail("folder source missing")
        }
        XCTAssertEqual(source.state, .unavailable)
        XCTAssertEqual(source.dirtyEpoch, 0)
        XCTAssertEqual(streamFactory.stopCount, 1)
        XCTAssertEqual(bookmarkPort.scopeStopCount, 1)

        try monitor.synchronize(enqueueInitialReconciles: false)
        XCTAssertEqual(try FolderAuthorizationTestSupport.fetchSourceState(database, sourceID: sourceID), .active)
        // An unmount event queued by the old watcher must not take a newly
        // restored source offline again.
        streamFactory.send(
            FolderFileSystemEventBatch(eventCount: 1, flags: [.unmounted]), callbackIndex: 0
        )
        XCTAssertEqual(try FolderAuthorizationTestSupport.fetchSourceState(database, sourceID: sourceID), .active)
        XCTAssertEqual(streamFactory.stopCount, 1)
        monitor.stop()
        XCTAssertEqual(bookmarkPort.scopeStartCount, bookmarkPort.scopeStopCount)
    }

    func testFolderMonitorCanSkipStartupReconcileAndStillObserveLaterChanges() throws {
        let fixture = FolderReconcileTestSupport.TempFixtureRoot()
        defer { fixture.cleanup() }
        let root = try fixture.makeRoot(label: "watch-without-startup-reconcile")
        let bookmark = Data("watch-bookmark".utf8)
        let database = try CatalogDatabase.open(at: makeTempDatabaseURL())
        let sourceID = UUID()
        try FolderReconcileTestSupport.seedActiveFolderSource(
            database: database,
            sourceID: sourceID,
            bookmark: bookmark
        )
        let streamFactory = TestFolderEventStreamFactory()
        let monitor = FolderSourceMonitoringCoordinator(
            repository: GRDBFolderSourceAuthorizationRepository(database: database),
            bookmarkPort: FolderReconcileTestSupport.TestBookmarkPort(
                rootByBookmark: [bookmark: root]
            ),
            rootValidator: FolderRootValidator(),
            dirtyTrigger: FolderSourceDirtyTrigger(database: database),
            streamFactory: streamFactory
        )

        try monitor.start(onChange: {}, enqueueInitialReconciles: false)

        XCTAssertEqual(try activeFolderReconcileJobCount(database: database), 0)
        streamFactory.send(FolderFileSystemEventBatch(eventCount: 1, flags: []))
        XCTAssertEqual(try activeFolderReconcileJobCount(database: database), 1)
        XCTAssertEqual(
            try database.pool.read { db in
                try Int.fetchOne(
                    db,
                    sql: "SELECT dirty_epoch FROM source WHERE id = ?",
                    arguments: [sourceID.uuidString.lowercased()]
                )
            },
            1
        )
        monitor.stop()
    }

    func testInFlightFolderEditHandsDisjointPathsToTheDurableSuccessor() throws {
        try assertInFlightFolderEdit(.disjoint)
        try assertInFlightFolderEdit(.watcherStopped)
    }

    func testInFlightFolderEditRetainsFullRecoveryForUncertainHints() throws {
        try assertInFlightFolderEdit(.alternateSpelling)
        try assertInFlightFolderEdit(.lostEvents)
    }

    func testInFlightFolderEditDefersAnExactRepeatedPathUntilTheSuccessor() throws {
        try assertInFlightFolderEdit(.samePath)
        try assertInFlightFolderEdit(.samePathWithOther)
    }

    func testSmallInFlightFolderEditRereadsBeforeTheNextEventArrives() throws {
        try assertInFlightFolderEdit(.samePathBeforeEvent)
    }

    func testInFlightFolderEditPublishesNothingOnCancellationOrSuccessorWriteFailure() throws {
        try assertInFlightFolderEdit(.cancelled)
        try assertInFlightFolderEdit(.successorWriteFailed)
        try assertInFlightFolderEdit(.samePathSuccessorWriteFailed)
    }

    private enum InFlightFolderEdit {
        case disjoint, watcherStopped, samePath, samePathWithOther, samePathBeforeEvent, alternateSpelling, lostEvents, cancelled
        case successorWriteFailed, samePathSuccessorWriteFailed

        var repeatsExactPath: Bool {
            self == .samePath || self == .samePathWithOther || self == .samePathSuccessorWriteFailed
        }

        var failsSuccessorWrite: Bool {
            self == .successorWriteFailed || self == .samePathSuccessorWriteFailed
        }
    }

    private func assertInFlightFolderEdit(_ laterEvent: InFlightFolderEdit) throws {
        let fixture = FolderReconcileTestSupport.TempFixtureRoot()
        defer { fixture.cleanup() }
        let root = try fixture.makeRoot(label: "in-flight-folder-edit")
        try XCTSkipUnless(FolderIncrementalRoot(root) != nil)
        let png = FolderReconcileTestSupport.minimalPNGData()
        let first = try fixture.writeFile(root: root, relativePath: "a.png", contents: png)
        let second = try fixture.writeFile(root: root, relativePath: "b.png", contents: png)
        _ = try fixture.writeFile(root: root, relativePath: "c.png", contents: png)

        let database = try CatalogDatabase.open(at: makeTempDatabaseURL())
        if laterEvent.failsSuccessorWrite { try FolderReconcileTestFaults.install(on: database) }
        let sourceID = UUID()
        let bookmark = Data("in-flight-bookmark".utf8)
        try FolderReconcileTestSupport.seedActiveFolderSource(database: database, sourceID: sourceID, bookmark: bookmark)
        let bookmarkPort = FolderReconcileTestSupport.TestBookmarkPort(rootByBookmark: [bookmark: root])
        let queue = FolderReconcileTestSupport.makeQueue(database: database)
        let tracker = FolderIncrementalReconcileTracker()
        let streams = TestFolderEventStreamFactory()
        let monitor = FolderSourceMonitoringCoordinator(
            repository: GRDBFolderSourceAuthorizationRepository(database: database),
            bookmarkPort: bookmarkPort, rootValidator: FolderRootValidator(),
            dirtyTrigger: FolderSourceDirtyTrigger(database: database, clock: FixedJobClock(nowMs: FolderReconcileTestSupport.baseTimeMs)),
            streamFactory: streams, incrementalTracker: tracker
        )
        defer { monitor.stop() }
        let reader = HookedFolderResourceReader()
        let handler = FolderReconcileHandler(
            rootAccess: FolderReconcileTestSupport.makeSourceAccess(database: database, bookmarkPort: bookmarkPort),
            fileResourceReader: reader, incrementalTracker: tracker
        )
        let execution = FolderReconcileTestSupport.makeCoordinator(queue: queue, handler: handler)
        let claim = ClaimNextInput(owner: "in-flight-folder-edit", leaseDurationMs: FolderReconcileTestSupport.leaseDurationMs)
        func runJob() throws -> JobRecordSnapshot {
            let result = try XCTUnwrap(try execution.claimAndExecuteOnce(claim))
            XCTAssertEqual(result.snapshot.state, .completed)
            return result.snapshot
        }
        func append(_ byte: UInt8, to file: URL) throws {
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data([byte]))
        }
        func sendEdit(_ file: URL) {
            streams.send(.init(eventCount: 1, flags: [], exactFilePaths: [file.path]))
        }
        func assets() throws -> [FolderReconcileTestSupport.AssetRow] {
            try FolderReconcileTestSupport.fetchAssetRows(database: database, sourceID: sourceID)
        }

        try monitor.start(onChange: {})
        XCTAssertEqual(try runJob().progress.completed, 3)
        let original = try assets()
        try append(1, to: first)
        sendEdit(first)
        if laterEvent == .samePathWithOther {
            try append(2, to: second)
            sendEdit(second)
        }
        let pendingJobID = try database.pool.read { db in
            try XCTUnwrap(UUID.fetchOne(db, sql: "SELECT id FROM job WHERE state = 'pending'"))
        }
        reader.onNextSnapshot(of: first) {
            if laterEvent.repeatsExactPath {
                try append(3, to: first)
                sendEdit(first)
            } else if laterEvent == .samePathBeforeEvent {
                try append(3, to: first)
            } else if laterEvent == .alternateSpelling {
                sendEdit(root.appendingPathComponent("A.png"))
            } else {
                try append(2, to: second)
                if laterEvent == .lostEvents {
                    streams.send(.init(eventCount: 1, flags: .mustScanSubdirectories))
                } else {
                    sendEdit(second)
                }
            }
            if laterEvent == .cancelled {
                _ = try queue.applyStateCommand(.init(jobID: pendingJobID, operation: .cancel))
            } else if laterEvent.failsSuccessorWrite {
                try FolderReconcileTestFaults.setMode(.failFinalSuccessor, database: database)
            }
        }

        if laterEvent == .cancelled {
            let cancelled = try XCTUnwrap(try execution.claimAndExecuteOnce(claim))
            XCTAssertEqual(cancelled.snapshot.state, .cancelled)
            XCTAssertFalse(try queue.isSourceReconcileClean(sourceID: sourceID))
            XCTAssertEqual(try assets(), original)
            XCTAssertNil(try execution.claimAndExecuteOnce(claim))

            sendEdit(second)
            XCTAssertEqual(try runJob().progress.completed, 3)
            XCTAssertTrue(try queue.isSourceReconcileClean(sourceID: sourceID))
            XCTAssertEqual(try assets().map(\.contentRevision), [2, 2, 1])
            return
        } else if laterEvent.failsSuccessorWrite {
            XCTAssertThrowsError(try execution.claimAndExecuteOnce(claim)) { error in
                XCTAssertTrue(String(describing: error).contains("reconcile_fail_final_successor"))
            }
            XCTAssertEqual(try queue.fetchJob(id: pendingJobID).state, .running)
            XCTAssertFalse(try queue.isSourceReconcileClean(sourceID: sourceID))
            XCTAssertEqual(try assets(), original)
            try FolderReconcileTestFaults.setMode(.none, database: database)
            try queue.recoverInterruptedRunningJobs()
            _ = try queue.applyStateCommand(.init(
                jobID: pendingJobID, operation: .resume(notBeforeMs: FolderReconcileTestSupport.baseTimeMs)
            ))
        }

        let completedFirst = try runJob()
        XCTAssertEqual(completedFirst.startedDirtyEpoch, laterEvent == .samePathWithOther ? 2 : 1)
        if laterEvent == .samePathBeforeEvent {
            XCTAssertEqual(completedFirst.progress.completed, 1)
            XCTAssertTrue(try queue.isSourceReconcileClean(sourceID: sourceID))
            XCTAssertNil(try execution.claimAndExecuteOnce(claim))
            let final = try assets()
            XCTAssertEqual(final.map(\.id), original.map(\.id))
            XCTAssertEqual(final[0].sizeBytes, Int64(png.count + 2))
            XCTAssertEqual(final[0].contentRevision, 2)
            XCTAssertEqual(Array(final.dropFirst()), Array(original.dropFirst()))
            return
        }
        XCTAssertFalse(try queue.isSourceReconcileClean(sourceID: sourceID))
        switch laterEvent {
        case .disjoint, .watcherStopped:
            XCTAssertEqual(completedFirst.progress.completed, 1)
            let intermediate = try assets()
            XCTAssertEqual(intermediate.map(\.contentRevision), [2, 1, 1])
            XCTAssertEqual(intermediate[1], original[1])
            XCTAssertEqual(intermediate[2], original[2])
        case .samePath:
            XCTAssertEqual(completedFirst.progress.completed, 0)
            XCTAssertEqual(try assets(), original)
        case .samePathWithOther:
            XCTAssertEqual(completedFirst.progress.completed, 1)
            let intermediate = try assets()
            XCTAssertEqual(intermediate.map(\.contentRevision), [1, 2, 1])
            XCTAssertEqual(intermediate[0], original[0])
            XCTAssertEqual(intermediate[2], original[2])
        default:
            XCTAssertEqual(completedFirst.progress.completed, 3)
        }

        if laterEvent == .watcherStopped { monitor.stop() }
        let completedSuccessor = try runJob()
        let hasSparseSuccessor = laterEvent == .disjoint || laterEvent == .samePath || laterEvent == .samePathWithOther
        XCTAssertEqual(completedSuccessor.progress.completed, hasSparseSuccessor ? 1 : 3)
        XCTAssertEqual(completedSuccessor.startedDirtyEpoch, laterEvent == .samePathWithOther ? 3 : 2)
        XCTAssertTrue(try queue.isSourceReconcileClean(sourceID: sourceID))
        XCTAssertNil(try execution.claimAndExecuteOnce(claim))
        let final = try assets()
        XCTAssertEqual(final.map(\.id), original.map(\.id))
        XCTAssertEqual(final.map(\.availability), original.map(\.availability))
        let editedSecond = laterEvent != .alternateSpelling && (!laterEvent.repeatsExactPath || laterEvent == .samePathWithOther)
        let sizes: [Int64?] = [Int64(png.count + (laterEvent.repeatsExactPath ? 2 : 1)),
                               Int64(png.count + (editedSecond ? 1 : 0)), Int64(png.count)]
        XCTAssertEqual(final.map(\.sizeBytes), sizes)
        XCTAssertEqual(final.map(\.contentRevision), editedSecond ? [2, 2, 1] : [2, 1, 1])
    }

    func testFSEventAutomaticallyReconcilesSyntheticFolderChange() throws {
        let fixture = FolderReconcileTestSupport.TempFixtureRoot()
        defer { fixture.cleanup() }
        let root = try fixture.makeRoot(label: "fsevents-reconcile")
        let firstData = FolderReconcileTestSupport.minimalPNGData()
        try firstData.write(to: root.appendingPathComponent("first.png"))
        let bookmark = Data("watch-bookmark".utf8)
        let database = try CatalogDatabase.open(at: makeTempDatabaseURL())
        let queue = FolderReconcileTestSupport.makeQueue(database: database)
        let clock = FixedJobClock(nowMs: FolderReconcileTestSupport.baseTimeMs)
        let sourceID = UUID()
        try FolderReconcileTestSupport.seedActiveFolderSource(
            database: database,
            sourceID: sourceID,
            bookmark: bookmark
        )
        let bookmarkPort = FolderReconcileTestSupport.TestBookmarkPort(
            rootByBookmark: [bookmark: root]
        )
        let access = FolderReconcileTestSupport.makeSourceAccess(
            database: database,
            bookmarkPort: bookmarkPort
        )
        let tracker = FolderIncrementalReconcileTracker()
        let handler = FolderReconcileHandler(rootAccess: access, incrementalTracker: tracker)
        let execution = FolderReconcileTestSupport.makeCoordinator(
            queue: queue,
            handler: handler
        )
        let monitor = FolderSourceMonitoringCoordinator(
            repository: GRDBFolderSourceAuthorizationRepository(database: database),
            bookmarkPort: bookmarkPort,
            rootValidator: FolderRootValidator(),
            dirtyTrigger: FolderSourceDirtyTrigger(database: database, clock: clock),
            streamFactory: FoundationFolderFileSystemEventStreamFactory(latency: 0.05),
            clock: clock,
            incrementalTracker: tracker
        )
        let workerQueue = DispatchQueue(label: "ImageAllTests.fsevents-reconcile")
        let initial = expectation(description: "initial reconcile")
        initial.assertForOverFulfill = false
        let changed = expectation(description: "event-driven reconcile")
        changed.assertForOverFulfill = false
        let edited = expectation(description: "event-driven in-place edit")
        edited.assertForOverFulfill = false
        let failure = LockedFailure()

        try monitor.start {
            workerQueue.async {
                do {
                    let claim = ClaimNextInput(
                        owner: "fsevents-test-worker",
                        leaseDurationMs: FolderReconcileTestSupport.leaseDurationMs,
                        allowedKinds: [FolderReconcileJobFactory.kind]
                    )
                    while let result = try execution.claimAndExecuteOnce(claim) {
                        guard result.snapshot.state == .completed else {
                            throw ProductionLibraryWorkspaceError.reconcileFailed
                        }
                    }
                    let rows = try database.pool.read { db in
                        try Row.fetchAll(
                            db,
                            sql: """
                            SELECT file_name, content_revision FROM asset
                            WHERE source_id = ? AND availability = 'available'
                            ORDER BY file_name
                            """,
                            arguments: [sourceID.uuidString.lowercased()]
                        )
                    }
                    let names: [String] = rows.map { $0["file_name"] }
                    if names == ["first.png"] { initial.fulfill() }
                    if names == ["first.png", "second.png"] {
                        changed.fulfill()
                        let firstRevision: Int = rows[0]["content_revision"]
                        XCTAssertEqual(firstRevision, 1)
                        let secondRevision: Int = rows[1]["content_revision"]
                        if secondRevision == 2 {
                            edited.fulfill()
                        }
                    }
                } catch {
                    failure.record(error)
                    initial.fulfill()
                    changed.fulfill()
                    edited.fulfill()
                }
            }
        }
        wait(for: [initial], timeout: 5)
        XCTAssertNil(failure.message)

        let secondData = firstData + Data([0x00])
        let secondURL = root.appendingPathComponent("second.png")
        try secondData.write(to: secondURL)

        wait(for: [changed], timeout: 5)
        let editedData = secondData + Data([0x01])
        try editedData.write(to: secondURL)
        wait(for: [edited], timeout: 5)
        monitor.stop()
        XCTAssertNil(failure.message)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("first.png")), firstData)
        XCTAssertEqual(try Data(contentsOf: secondURL), editedData)
        XCTAssertEqual(bookmarkPort.scopeStartCount, bookmarkPort.scopeStopCount)
    }

    func testStrictJSONAcceptsDeserializedIntegerOne() throws {
        let sourceID = UUID()
        let payload: [String: Any] = [
            "contract_version": 1,
            "source_id": sourceID.uuidString.lowercased(),
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(StrictJSONValidation.exactContractVersion(object["contract_version"]), 1)
        let result = FolderReconcilePayloadValidation.validate(
            payloadVersion: 1,
            payload: data,
            jobSourceID: sourceID
        )
        XCTAssertEqual(result, .success(FolderReconcilePayloadValidation.ValidPayload(sourceID: sourceID, contractVersion: 1)))
    }

    func testStrictJSONRejectsBooleanContractVersion() {
        XCTAssertNil(StrictJSONValidation.nonNegativeInteger(true))
        let payload = Data("{\"contract_version\":true,\"source_id\":\"\(UUID().uuidString.lowercased())\"}".utf8)
        let result = FolderReconcilePayloadValidation.validate(payloadVersion: 1, payload: payload, jobSourceID: UUID())
        XCTAssertEqual(result, .failure(.invalid(.folderPayloadInvalid)))
    }

    func testStrictJSONRejectsFloatingPointContractVersion() {
        let payload = Data("{\"contract_version\":1.0,\"source_id\":\"\(UUID().uuidString.lowercased())\"}".utf8)
        let result = FolderReconcilePayloadValidation.validate(payloadVersion: 1, payload: payload, jobSourceID: UUID())
        XCTAssertEqual(result, .failure(.invalid(.folderPayloadInvalid)))
    }

    func testStrictJSONRejectsNegativeInteger() {
        XCTAssertNil(StrictJSONValidation.nonNegativeInteger(NSNumber(value: -1)))
    }

    func testStrictJSONRejectsIntegerOverflow() throws {
        let json = Data("{\"contract_version\": 92233720368547758070}".utf8)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        XCTAssertNil(StrictJSONValidation.nonNegativeInteger(object["contract_version"]))
    }

    func testPayloadRejectsUppercaseUUID() {
        let uuid = UUID()
        let uppercase = uuid.uuidString.uppercased()
        let payload: [String: Any] = [
            "contract_version": 1,
            "source_id": uppercase,
        ]
        let data = try! JSONSerialization.data(withJSONObject: payload)
        let result = FolderReconcilePayloadValidation.validate(
            payloadVersion: 1,
            payload: data,
            jobSourceID: uuid
        )
        XCTAssertEqual(result, .failure(.invalid(FolderReconcileSafeErrorCode.payloadInvalid)))
    }

    func testPayloadRejectsSourceMismatch() {
        let sourceID = UUID()
        let payload: [String: Any] = [
            "contract_version": 1,
            "source_id": sourceID.uuidString.lowercased(),
        ]
        let data = try! JSONSerialization.data(withJSONObject: payload)
        let result = FolderReconcilePayloadValidation.validate(
            payloadVersion: 1,
            payload: data,
            jobSourceID: UUID()
        )
        XCTAssertEqual(result, .failure(.invalid(FolderReconcileSafeErrorCode.payloadInvalid)))
    }

    func testSafeErrorSettlementMapsAuthorizationToNonRetryable() {
        let outcome = FolderReconcileSafeErrorSettlement.outcome(for: .folderAuthorizationRequired)
        XCTAssertEqual(outcome, .nonRetryableFailure(code: .folderAuthorizationRequired))
    }

    func testSafeErrorSettlementMapsEnumerationIncompleteToRetryable() {
        let outcome = FolderReconcileSafeErrorSettlement.outcome(for: .folderEnumerationIncomplete)
        XCTAssertEqual(outcome, .retryableFailure(code: .folderEnumerationIncomplete))
    }

    func testCheckpointRejectsMismatchedAttempt() {
        let checkpoint = FolderReconcileCheckpointV1(
            generation: 1,
            startedDirtyEpoch: 0,
            attempt: 2
        )
        XCTAssertFalse(
            FolderReconcileCheckpointCodec.validateAgainstJob(
                checkpoint,
                scanGeneration: 1,
                startedDirtyEpoch: 0,
                attempt: 1
            )
        )
    }

    func testPayloadRejectsUnknownFieldBeforeDirectoryAccess() {
        let payload: [String: Any] = [
            "contract_version": 1,
            "source_id": UUID().uuidString.lowercased(),
            "extra": true,
        ]
        let data = try! JSONSerialization.data(withJSONObject: payload)
        let result = FolderReconcilePayloadValidation.validate(
            payloadVersion: 1,
            payload: data,
            jobSourceID: UUID()
        )
        XCTAssertEqual(result, .failure(.invalid(FolderReconcileSafeErrorCode.payloadInvalid)))
    }

    func testCheckpointRejectsExtraFields() {
        let json = """
        {"contract_version":1,"generation":1,"started_dirty_epoch":0,"attempt":1,
        "enumerated_entries":0,"candidate_files":0,"committed_assets":0,"ignored_entries":0,
        "unsupported_assets":0,"unreadable_assets":0,"identity_conflicts":0,"path":"x"}
        """
        XCTAssertThrowsError(try FolderReconcileCheckpointCodec.decode(Data(json.utf8)))
    }

    func testLeaseBoundHandlerSettlesWithoutCoordinatorDoubleSettle() throws {
        let url = try makeTempDatabaseURL()
        let database = try CatalogDatabase.open(at: url)
        let queue = FolderReconcileTestSupport.makeQueue(database: database)
        let sourceID = UUID()
        let fixture = FolderReconcileTestSupport.TempFixtureRoot()
        defer { fixture.cleanup() }
        let root = try fixture.makeRoot(label: "contract")
        try fixture.writeFile(root: root, relativePath: "a/photo.png", contents: FolderReconcileTestSupport.minimalPNGData())
        let bookmark = root.path.data(using: .utf8)!
        try FolderReconcileTestSupport.seedActiveFolderSource(database: database, sourceID: sourceID, bookmark: bookmark)
        let jobID = UUID()
        _ = try FolderReconcileTestSupport.enqueueReconcileJob(queue: queue, sourceID: sourceID, jobID: jobID)

        let (handler, _) = FolderReconcileTestSupport.makeHandler(
            database: database,
            root: root,
            bookmark: bookmark,
            enumerationConfig: FolderEnumerationConfig(workUnitLimit: 32, assetBatchLimit: 32)
        )
        let coordinator = FolderReconcileTestSupport.makeCoordinator(queue: queue, handler: handler)
        let result = try XCTUnwrap(
            try coordinator.claimAndExecuteOnce(
                ClaimNextInput(owner: "worker", leaseDurationMs: FolderReconcileTestSupport.leaseDurationMs)
            )
        )
        XCTAssertTrue(result.handlerInvoked)
        XCTAssertEqual(result.snapshot.state, .completed)
        XCTAssertNil(result.snapshot.lastErrorCode?.rawValue)
    }

    func testCompletedNestedFolderScanPublishesNavigableFolderIndex() throws {
        let fixture = FolderReconcileTestSupport.TempFixtureRoot()
        defer { fixture.cleanup() }
        let root = try fixture.makeRoot(label: "folder-index")
        let png = FolderReconcileTestSupport.minimalPNGData()
        let graduatingPhoto = try fixture.writeFile(
            root: root,
            relativePath: "本科/2018级/毕业照.png",
            contents: png
        )
        _ = try fixture.writeFile(root: root, relativePath: "本科/2019级/活动.png", contents: png)
        _ = try fixture.writeFile(root: root, relativePath: "研究生/论文答辩.png", contents: png)
        _ = try fixture.writeFile(root: root, relativePath: "校门.png", contents: png)

        let database = try CatalogDatabase.open(at: makeTempDatabaseURL())
        let queue = FolderReconcileTestSupport.makeQueue(database: database)
        let sourceID = UUID()
        let bookmark = Data(root.path.utf8)
        try FolderReconcileTestSupport.seedActiveFolderSource(
            database: database,
            sourceID: sourceID,
            bookmark: bookmark,
            displayName: "南大"
        )
        _ = try FolderReconcileTestSupport.enqueueReconcileJob(queue: queue, sourceID: sourceID)
        let (handler, _) = FolderReconcileTestSupport.makeHandler(
            database: database,
            root: root,
            bookmark: bookmark
        )
        let coordinator = FolderReconcileTestSupport.makeCoordinator(queue: queue, handler: handler)

        let result = try XCTUnwrap(
            coordinator.claimAndExecuteOnce(
                ClaimNextInput(owner: "folder-index", leaseDurationMs: 60_000)
            )
        )
        XCTAssertEqual(result.snapshot.state, .completed)

        let folders = try GRDBAssetCatalogQueryRepository(database: database)
            .fetchSourceFolders(sourceID: sourceID)
        XCTAssertEqual(folders.map(\.relativePath), ["本科", "本科/2018级", "本科/2019级", "研究生"])
        XCTAssertEqual(folders.map(\.parentRelativePath), [nil, "本科", "本科", nil])

        try FileManager.default.removeItem(at: graduatingPhoto)
        _ = try FolderReconcileTestSupport.enqueueReconcileJob(queue: queue, sourceID: sourceID)
        let refreshedResult = try XCTUnwrap(
            coordinator.claimAndExecuteOnce(
                ClaimNextInput(owner: "folder-index-refresh", leaseDurationMs: 60_000)
            )
        )
        XCTAssertEqual(refreshedResult.snapshot.state, .completed)
        let refreshedFolders = try GRDBAssetCatalogQueryRepository(database: database)
            .fetchSourceFolders(sourceID: sourceID)
        XCTAssertEqual(refreshedFolders.map(\.relativePath), ["本科", "本科/2019级", "研究生"])

        func rawFolderRows() throws -> [String] {
            try database.pool.read { db in
                try String.fetchAll(db, sql: """
                    SELECT hex(relative_path) || ':' || coalesce(hex(parent_relative_path), '') || ':' || hex(name)
                    FROM source_folder WHERE source_id = ? ORDER BY relative_path
                    """, arguments: [sourceID.uuidString.lowercased()])
            }
        }
        for path in ["'legacy//👩‍🎓/实际名称.png'", "'legacy/前缀' || char(0) || '/other.png'"] {
            try database.pool.write { db in
                try db.execute(sql: """
                    UPDATE asset SET relative_path = \(path), file_name = 'old-name.png'
                    WHERE source_id = ? AND file_name IN ('活动.png', 'old-name.png')
                    """, arguments: [sourceID.uuidString.lowercased()])
                try SourceFolderIndex.rebuild(in: db, sourceID: sourceID)
            }
            let distinctFolders = try rawFolderRows()
            try database.pool.write { db in try SourceFolderIndex.rebuildAll(in: db) }
            XCTAssertEqual(distinctFolders, try rawFolderRows())
        }

        if ProcessInfo.processInfo.environment["IMAGEALL_MEASURE_FOLDER_INDEX"] == "1" {
            for filesPerFolder in [800, 7, 1] {
                let scaleDatabase = try CatalogDatabase.open(at: makeTempDatabaseURL())
                let scaleSourceID = UUID()
                let id = scaleSourceID.uuidString.lowercased()
                try FolderReconcileTestSupport.seedActiveFolderSource(database: scaleDatabase, sourceID: scaleSourceID, bookmark: bookmark)
                try scaleDatabase.pool.write { db in
                    try db.execute(sql: """
                        WITH RECURSIVE items(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM items WHERE i < 100000)
                        INSERT INTO asset (id, source_id, locator_kind, locator_state, relative_path, file_name,
                                           media_type, availability, record_created_at_ms, record_updated_at_ms)
                        SELECT printf('7b7a9950-0a45-4960-9c67-%012x', i), ?, 'file', 'current',
                               printf('library/y%02d/m%02d/group%06d/asset-%06d.jpg', i%5, i%4, i/?, i),
                               printf('asset-%06d.jpg', i), 'public.jpeg', 'available', 1, 1
                        FROM items
                        """, arguments: [id, filesPerFolder])
                }
                let scaleQuery = GRDBAssetCatalogQueryRepository(database: scaleDatabase)
                try scaleDatabase.pool.write { db in try SourceFolderIndex.rebuildAll(in: db) }
                let expected = try scaleQuery.fetchSourceFolders(sourceID: scaleSourceID)
                var baseline: [UInt64] = []
                var optimized: [UInt64] = []
                for pair in 0 ..< 5 {
                    for legacy in pair.isMultiple(of: 2) ? [true, false] : [false, true] {
                        let start = DispatchTime.now().uptimeNanoseconds
                        try scaleDatabase.pool.write { db in
                            if legacy { try SourceFolderIndex.rebuildAll(in: db) }
                            else { try SourceFolderIndex.rebuild(in: db, sourceID: scaleSourceID) }
                        }
                        let elapsed = DispatchTime.now().uptimeNanoseconds - start
                        if legacy { baseline.append(elapsed) } else { optimized.append(elapsed) }
                        XCTAssertEqual(try scaleQuery.fetchSourceFolders(sourceID: scaleSourceID), expected)
                    }
                }
                print("folder_index files=100000 grouping=\(filesPerFolder) dirs=\(expected.count) baseline_ns=\(baseline) optimized_ns=\(optimized)")
            }
        }
    }

    func testFakeHandlerRegressionStillCoordinatorSettles() throws {
        let url = try makeTempDatabaseURL()
        let database = try CatalogDatabase.open(at: url)
        let queue = JobTestSupport.makeQueue(database: database)
        let handler = FakeJobHandler(kind: JobTestSupport.testKind) { _, _, _ in
            JobHandlerExecutionResult(
                outcome: .completed,
                checkpoint: JobTestSupport.testCheckpoint,
                progress: JobProgress(completed: 1, total: 1)
            )
        }
        let coordinator = JobTestSupport.makeCoordinator(queue: queue, handlers: [handler])
        _ = try JobTestSupport.enqueueDefault(queue: queue)
        let result = try XCTUnwrap(try coordinator.claimAndExecuteOnce(ClaimNextInput(owner: "w", leaseDurationMs: 1000)))
        XCTAssertEqual(result.snapshot.state, .completed)
        XCTAssertEqual(result.snapshot.checkpoint, JobTestSupport.testCheckpoint)
    }
}

private func activeFolderReconcileJobCount(database: CatalogDatabase) throws -> Int {
    try database.pool.read { db in
        try Int.fetchOne(
            db,
            sql: """
            SELECT COUNT(*) FROM job
            WHERE kind = ? AND state IN ('pending', 'running', 'paused', 'retryableFailed')
            """,
            arguments: [FolderReconcileJobFactory.kind]
        ) ?? 0
    }
}

private struct MeasuredFolderEventStreamFactory: FolderFileSystemEventStreamFactory {
    func start(
        rootURL: URL,
        onEventBatch: @escaping @Sendable (FolderFileSystemEventBatch) -> Void
    ) throws -> any FolderFileSystemEventStream {
        try FoundationFolderFileSystemEventStreamFactory().start(rootURL: rootURL) { batch in
            let hints = batch.exactFilePaths?.count ?? 0
            print("FOLDER_WATCH_BATCH count=\(batch.eventCount) hints=\(hints) flags=\(batch.flags.rawValue)")
            onEventBatch(batch)
        }
    }
}

private final class TestFolderEventStreamFactory: FolderFileSystemEventStreamFactory, @unchecked Sendable {
    private let lock = NSLock()
    private var storedStopCount = 0
    private var callbacks: [@Sendable (FolderFileSystemEventBatch) -> Void] = []
    private let onStart: (@Sendable () throws -> Void)?

    init(onStart: (@Sendable () throws -> Void)? = nil) {
        self.onStart = onStart
    }

    var startCount: Int { lock.withLock { callbacks.count } }

    var stopCount: Int {
        lock.withLock { storedStopCount }
    }

    func start(
        rootURL: URL,
        onEventBatch: @escaping @Sendable (FolderFileSystemEventBatch) -> Void
    ) throws -> any FolderFileSystemEventStream {
        try onStart?()
        lock.withLock {
            callbacks.append(onEventBatch)
        }
        return TestFolderEventStream { [weak self] in
            self?.lock.withLock { self?.storedStopCount += 1 }
        }
    }

    func send(_ batch: FolderFileSystemEventBatch, callbackIndex: Int? = nil) {
        let captured = lock.withLock { callbacks }
        if let callbackIndex {
            captured[callbackIndex](batch)
        } else {
            captured.forEach { $0(batch) }
        }
    }
}

private final class MountTestBookmarkPort: SecurityScopedBookmarkPort, @unchecked Sendable {
    let delegate: FolderReconcileTestSupport.TestBookmarkPort
    private let lock = NSLock()
    private var mounted = false
    private let scopeAllowed: Bool

    init(bookmark: Data, root: URL, scopeAllowed: Bool = true) {
        delegate = FolderReconcileTestSupport.TestBookmarkPort(rootByBookmark: [bookmark: root])
        self.scopeAllowed = scopeAllowed
    }

    var isMounted: Bool {
        get { lock.withLock { mounted } }
        set { lock.withLock { mounted = newValue } }
    }

    func createReadOnlyBookmark(for url: URL) throws -> Data { try delegate.createReadOnlyBookmark(for: url) }
    func resolveBookmark(_ bookmark: Data) throws -> BookmarkResolveResult {
        guard isMounted else { throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoSuchFileError) }
        return try delegate.resolveBookmark(bookmark)
    }
    func startAccessing(_ url: URL) -> Bool { scopeAllowed && delegate.startAccessing(url) }
    func stopAccessing(_ url: URL) { delegate.stopAccessing(url) }
}

private final class TestFolderEventStream: FolderFileSystemEventStream, @unchecked Sendable {
    private let onStop: @Sendable () -> Void
    private let lock = NSLock()
    private var stopped = false

    init(onStop: @escaping @Sendable () -> Void) {
        self.onStop = onStop
    }

    func stop() {
        let shouldStop = lock.withLock {
            guard !stopped else { return false }
            stopped = true
            return true
        }
        if shouldStop { onStop() }
    }
}

private final class HookedFolderResourceReader: FolderFileResourceReading, @unchecked Sendable {
    private let base = FoundationFolderFileResourceReader()
    private let lock = NSLock()
    private var hook: (path: String, action: () throws -> Void)?

    func onNextSnapshot(of file: URL, perform action: @escaping () throws -> Void) {
        lock.withLock { hook = (file.path, action) }
    }

    func snapshot(for url: URL) -> FolderFileResourceSnapshot {
        let action = lock.withLock { () -> (() throws -> Void)? in
            guard hook?.path == url.path else { return nil }
            defer { hook = nil }
            return hook?.action
        }
        if let action { XCTAssertNoThrow(try action()) }
        return base.snapshot(for: url)
    }

    func fileSizeBytes(for url: URL) -> Int64? { base.fileSizeBytes(for: url) }
    func modifiedAtNs(for url: URL) -> Int64? { base.modifiedAtNs(for: url) }
    func resourceIdentifier(for url: URL) -> Data? { base.resourceIdentifier(for: url) }
}

private final class LockedFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var storedMessage: String?

    var message: String? { lock.withLock { storedMessage } }

    func record(_ error: Error) {
        lock.withLock { storedMessage = String(describing: error) }
    }
}
