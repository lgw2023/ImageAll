import AppKit
import CoreServices
import Foundation
import GRDB

/// Read-only file resource facts used by media classification and move probing.
struct FolderFileResourceSnapshot: Equatable, Sendable {
    let sizeBytes: Int64?
    let modifiedAtNs: Int64?
    let resourceID: Data?
}

protocol FolderFileResourceReading: Sendable {
    func snapshot(for url: URL) -> FolderFileResourceSnapshot
    func fileSizeBytes(for url: URL) -> Int64?
    func modifiedAtNs(for url: URL) -> Int64?
    func resourceIdentifier(for url: URL) -> Data?
}

extension FolderFileResourceReading {
    func snapshot(for url: URL) -> FolderFileResourceSnapshot {
        FolderFileResourceSnapshot(
            sizeBytes: fileSizeBytes(for: url),
            modifiedAtNs: modifiedAtNs(for: url),
            resourceID: resourceIdentifier(for: url)
        )
    }
}

struct FoundationFolderFileResourceReader: FolderFileResourceReading, Sendable {
    func snapshot(for url: URL) -> FolderFileResourceSnapshot {
        if let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .fileResourceIdentifierKey]) {
            return FolderFileResourceSnapshot(
                sizeBytes: values.fileSize.map(Int64.init),
                modifiedAtNs: values.contentModificationDate.map(Self.nanoseconds),
                resourceID: Self.identifierData(values.fileResourceIdentifier)
            )
        }
        // Some providers fail a combined request even if individual facts are readable.
        return FolderFileResourceSnapshot(
            sizeBytes: fileSizeBytes(for: url),
            modifiedAtNs: modifiedAtNs(for: url),
            resourceID: resourceIdentifier(for: url)
        )
    }

    func fileSizeBytes(for url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize
        else {
            return nil
        }
        return Int64(size)
    }

    func modifiedAtNs(for url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
              let date = values.contentModificationDate
        else {
            return nil
        }
        return Self.nanoseconds(date)
    }

    func resourceIdentifier(for url: URL) -> Data? {
        let values = try? url.resourceValues(forKeys: [.fileResourceIdentifierKey])
        return Self.identifierData(values?.fileResourceIdentifier)
    }

    private static func nanoseconds(_ date: Date) -> Int64 {
        Int64(date.timeIntervalSince1970 * 1_000_000_000)
    }

    private static func identifierData(_ object: Any?) -> Data? {
        if let data = object as? Data {
            return data
        }
        if let number = object as? NSNumber {
            return number.stringValue.data(using: .utf8)
        }
        return nil
    }
}

/// Enumeration-time resource reads for directory entries.
protocol FolderEnumerationResourceReading: Sendable {
    func resourceValues(for url: URL, keys: Set<URLResourceKey>) throws -> URLResourceValues
    func isAliasFile(for url: URL) -> Bool?
}

extension FolderEnumerationResourceReading {
    func isAliasFile(for url: URL) -> Bool? { nil }
}

struct FoundationEnumerationResourceReader: FolderEnumerationResourceReading, Sendable {
    func resourceValues(for url: URL, keys: Set<URLResourceKey>) throws -> URLResourceValues {
        try url.resourceValues(forKeys: keys)
    }
}

struct FolderSourceDirtyRevision {
    let generation: Int
    let previousEpoch: Int
    let dirtyEpoch: Int
    let insertedJobID: UUID?
}

struct FolderSourceDirtyTrigger: Sendable {
    let database: CatalogDatabase
    let clock: any JobClock
    let idGenerator: @Sendable () -> UUID

    init(
        database: CatalogDatabase,
        clock: any JobClock = SystemJobClock(),
        idGenerator: @escaping @Sendable () -> UUID = { UUID() }
    ) {
        self.database = database
        self.clock = clock
        self.idGenerator = idGenerator
    }

    @discardableResult
    func recordEventBatch(sourceID: UUID, eventCount: Int) throws -> Bool {
        try recordRevision(sourceID: sourceID, eventCount: eventCount) != nil
    }

    func recordRevision(sourceID: UUID, eventCount: Int) throws -> FolderSourceDirtyRevision? {
        let delta = max(1, eventCount)
        return try database.pool.write { db in
            let sourceIDString = sourceID.uuidString.lowercased()
            guard let row = try Row.fetchOne(
                db,
                sql: """
                UPDATE source SET dirty_epoch = dirty_epoch + ?, updated_at_ms = ?
                WHERE id = ? AND kind = 'folder' AND state = 'active'
                      AND id NOT IN (SELECT source_id FROM phone_library_source)
                RETURNING scan_generation, dirty_epoch
                """,
                arguments: [delta, clock.nowMs, sourceIDString]
            ) else { return nil }
            let dirtyEpoch: Int = row["dirty_epoch"]
            return FolderSourceDirtyRevision(
                generation: row["scan_generation"], previousEpoch: dirtyEpoch - delta, dirtyEpoch: dirtyEpoch,
                insertedJobID: try enqueueIfNeeded(sourceID: sourceID, db: db)
            )
        }
    }

    @discardableResult
    func enqueueInitialReconcile(sourceID: UUID) throws -> Bool {
        try database.pool.write { db in
            let isActive = try Bool.fetchOne(
                db,
                sql: """
                SELECT EXISTS(
                    SELECT 1 FROM source
                    WHERE id = ? AND kind = 'folder' AND state = 'active'
                      AND id NOT IN (SELECT source_id FROM phone_library_source)
                )
                """,
                arguments: [sourceID.uuidString.lowercased()]
            ) ?? false
            guard isActive else { return false }
            if try SourceReconcileFreshnessSQL.isSourceReconcileClean(sourceID: sourceID, db: db) {
                return false
            }
            _ = try enqueueIfNeeded(sourceID: sourceID, db: db)
            return true
        }
    }

    private func enqueueIfNeeded(sourceID: UUID, db: Database) throws -> UUID? {
        let coalescingKey = FolderReconcileJobFactory.coalescingKey(sourceID: sourceID)
        let activeJobExists = try Bool.fetchOne(
            db,
            sql: """
            SELECT EXISTS(
                SELECT 1 FROM job
                WHERE coalescing_key = ?
                    AND state IN ('pending', 'running', 'paused', 'retryableFailed')
            )
            """,
            arguments: [coalescingKey]
        ) ?? false
        guard !activeJobExists else { return nil }
        let command = try FolderReconcileJobFactory.makeEnqueueCommand(
            jobID: idGenerator(),
            sourceID: sourceID,
            notBeforeMs: clock.nowMs
        )
        try JobInsertInTransaction.insertPendingJob(db, command: command, nowMs: clock.nowMs)
        return command.id
    }
}

struct FolderFileSystemEventFlags: OptionSet, Sendable {
    let rawValue: UInt32

    static let mustScanSubdirectories = Self(rawValue: 1 << 0)
    static let userDropped = Self(rawValue: 1 << 1)
    static let kernelDropped = Self(rawValue: 1 << 2)
    static let eventIDsWrapped = Self(rawValue: 1 << 3)
    static let rootChanged = Self(rawValue: 1 << 4)
    static let unmounted = Self(rawValue: 1 << 5)

    var indicatesRootUnavailable: Bool {
        !intersection([.rootChanged, .unmounted]).isEmpty
    }
}

struct FolderFileSystemEventBatch: Sendable {
    let eventCount: Int
    let flags: FolderFileSystemEventFlags
    let exactFilePaths: [String]?

    init(eventCount: Int, flags: FolderFileSystemEventFlags, exactFilePaths: [String]? = nil) {
        self.eventCount = eventCount
        self.flags = flags
        self.exactFilePaths = exactFilePaths
    }
}

protocol FolderFileSystemEventStream: AnyObject, Sendable {
    func stop()
}

protocol FolderFileSystemEventStreamFactory: Sendable {
    func start(
        rootURL: URL,
        onEventBatch: @escaping @Sendable (FolderFileSystemEventBatch) -> Void
    ) throws -> any FolderFileSystemEventStream
}

enum FoundationFolderFileSystemEventStreamError: Error {
    case creationFailed
    case startFailed
}

struct FoundationFolderFileSystemEventStreamFactory: FolderFileSystemEventStreamFactory, Sendable {
    let latency: TimeInterval

    init(latency: TimeInterval = 0.25) {
        self.latency = latency
    }

    static func allowsExactFileHint(_ rawFlags: FSEventStreamEventFlags) -> Bool {
        let file = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile)
        let changes = FSEventStreamEventFlags(
            kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved
        )
        // Coalesced file writes can carry inode or extended attribute changes.
        // Rename, link, directory and stream-loss events still require traversal.
        let allowed = file | changes | FSEventStreamEventFlags(
            kFSEventStreamEventFlagItemInodeMetaMod | kFSEventStreamEventFlagItemXattrMod
        )
        return rawFlags & file != 0 && rawFlags & changes != 0 && rawFlags & ~allowed == 0
    }

    func start(
        rootURL: URL,
        onEventBatch: @escaping @Sendable (FolderFileSystemEventBatch) -> Void
    ) throws -> any FolderFileSystemEventStream {
        try FoundationFolderFileSystemEventStream(
            rootURL: rootURL,
            latency: latency,
            onEventBatch: onEventBatch
        )
    }
}

private final class FolderFileSystemEventCallbackBox: @unchecked Sendable {
    let callback: @Sendable (FolderFileSystemEventBatch) -> Void

    init(callback: @escaping @Sendable (FolderFileSystemEventBatch) -> Void) {
        self.callback = callback
    }
}

private let folderFileSystemEventCallback: FSEventStreamCallback = {
    _, info, eventCount, eventPaths, rawFlags, _ in
    guard let info else { return }
    let callback = Unmanaged<FolderFileSystemEventCallbackBox>
        .fromOpaque(info)
        .takeUnretainedValue()
        .callback
    let eventFlags = UnsafeBufferPointer(start: rawFlags, count: eventCount)
    let flags = eventFlags.reduce(
        into: FolderFileSystemEventFlags()
    ) { aggregate, rawFlag in
        if rawFlag & FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs) != 0 {
            aggregate.insert(.mustScanSubdirectories)
        }
        if rawFlag & FSEventStreamEventFlags(kFSEventStreamEventFlagUserDropped) != 0 {
            aggregate.insert(.userDropped)
        }
        if rawFlag & FSEventStreamEventFlags(kFSEventStreamEventFlagKernelDropped) != 0 {
            aggregate.insert(.kernelDropped)
        }
        if rawFlag & FSEventStreamEventFlags(kFSEventStreamEventFlagEventIdsWrapped) != 0 {
            aggregate.insert(.eventIDsWrapped)
        }
        if rawFlag & FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged) != 0 {
            aggregate.insert(.rootChanged)
        }
        if rawFlag & FSEventStreamEventFlags(kFSEventStreamEventFlagUnmount) != 0 {
            aggregate.insert(.unmounted)
        }
    }
    let exactFilePaths: [String]?
    if (1...FolderIncrementalReconcileTracker.pathLimit).contains(eventCount),
       flags.isEmpty, eventFlags.allSatisfy(FoundationFolderFileSystemEventStreamFactory.allowsExactFileHint) {
        let paths = UnsafeBufferPointer(
            start: eventPaths.assumingMemoryBound(to: Optional<UnsafePointer<CChar>>.self), count: eventCount
        )
        exactFilePaths = paths.compactMap { $0.flatMap { String(validatingUTF8: $0) } }
    } else {
        exactFilePaths = nil
    }
    callback(FolderFileSystemEventBatch(eventCount: eventCount, flags: flags, exactFilePaths: exactFilePaths))
}

private final class FoundationFolderFileSystemEventStream: FolderFileSystemEventStream, @unchecked Sendable {
    private let lock = NSLock()
    private let deliveryQueue: DispatchQueue
    private var stream: FSEventStreamRef?
    private var callbackBox: Unmanaged<FolderFileSystemEventCallbackBox>?

    init(
        rootURL: URL,
        latency: TimeInterval,
        onEventBatch: @escaping @Sendable (FolderFileSystemEventBatch) -> Void
    ) throws {
        deliveryQueue = DispatchQueue(label: "com.imageall.folder-fsevents")
        let retainedBox = Unmanaged.passRetained(
            FolderFileSystemEventCallbackBox(callback: onEventBatch)
        )
        var context = FSEventStreamContext(
            version: 0,
            info: retainedBox.toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let createFlags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagWatchRoot
                | kFSEventStreamCreateFlagNoDefer
                | kFSEventStreamCreateFlagFileEvents
        )
        guard let createdStream = FSEventStreamCreate(
            kCFAllocatorDefault,
            folderFileSystemEventCallback,
            &context,
            [rootURL.path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            latency,
            createFlags
        ) else {
            retainedBox.release()
            throw FoundationFolderFileSystemEventStreamError.creationFailed
        }
        FSEventStreamSetDispatchQueue(createdStream, deliveryQueue)
        guard FSEventStreamStart(createdStream) else {
            FSEventStreamInvalidate(createdStream)
            FSEventStreamRelease(createdStream)
            retainedBox.release()
            throw FoundationFolderFileSystemEventStreamError.startFailed
        }
        stream = createdStream
        callbackBox = retainedBox
    }

    deinit {
        stop()
    }

    func stop() {
        let resources = lock.withLock { () -> (FSEventStreamRef, Unmanaged<FolderFileSystemEventCallbackBox>)? in
            guard let stream, let callbackBox else { return nil }
            self.stream = nil
            self.callbackBox = nil
            return (stream, callbackBox)
        }
        guard let resources else { return }
        FSEventStreamStop(resources.0)
        FSEventStreamInvalidate(resources.0)
        FSEventStreamRelease(resources.0)
        resources.1.release()
    }
}

final class FolderSourceMonitoringCoordinator: @unchecked Sendable {
    private struct StartFailure: Error {
        let sourceState: SourceState
    }

    private final class Session {
        let id: UUID
        let stream: any FolderFileSystemEventStream
        let rootURL: URL
        let bookmarkPort: any SecurityScopedBookmarkPort

        init(
            id: UUID,
            stream: any FolderFileSystemEventStream,
            rootURL: URL,
            bookmarkPort: any SecurityScopedBookmarkPort
        ) {
            self.id = id
            self.stream = stream
            self.rootURL = rootURL
            self.bookmarkPort = bookmarkPort
        }

        func stop() {
            stream.stop()
            bookmarkPort.stopAccessing(rootURL)
        }
    }

    private let repository: GRDBFolderSourceAuthorizationRepository
    private let bookmarkPort: any SecurityScopedBookmarkPort
    private let rootValidator: FolderRootValidator
    private let dirtyTrigger: FolderSourceDirtyTrigger
    private let streamFactory: any FolderFileSystemEventStreamFactory
    private let incrementalTracker: FolderIncrementalReconcileTracker?
    private let clock: any JobClock
    private let lock = NSLock()
    private let operationLock = NSRecursiveLock()
    private let volumeNotificationCenter: NotificationCenter?
    private let recoveryQueue = DispatchQueue(label: "com.imageall.folder-source-recovery", qos: .utility)
    private var mountObserver: (any NSObjectProtocol)?
    private var unmountObserver: (any NSObjectProtocol)?
    private var monitoringGeneration: UUID?
    private var sessions: [UUID: Session] = [:]
    private var onChange: (@Sendable () -> Void)?

    init(
        repository: GRDBFolderSourceAuthorizationRepository,
        bookmarkPort: any SecurityScopedBookmarkPort,
        rootValidator: FolderRootValidator,
        dirtyTrigger: FolderSourceDirtyTrigger,
        streamFactory: any FolderFileSystemEventStreamFactory,
        clock: any JobClock = SystemJobClock(),
        volumeNotificationCenter: NotificationCenter? = nil,
        incrementalTracker: FolderIncrementalReconcileTracker? = nil
    ) {
        self.repository = repository
        self.bookmarkPort = bookmarkPort
        self.rootValidator = rootValidator
        self.dirtyTrigger = dirtyTrigger
        self.streamFactory = streamFactory
        self.clock = clock
        self.volumeNotificationCenter = volumeNotificationCenter
        self.incrementalTracker = incrementalTracker
    }

    deinit {
        stop()
    }

    func start(
        onChange: @escaping @Sendable () -> Void,
        enqueueInitialReconciles: Bool = true
    ) throws {
        operationLock.lock()
        defer { operationLock.unlock() }
        lock.withLock { self.onChange = onChange }
        if mountObserver == nil, let volumeNotificationCenter {
            let generation = UUID()
            monitoringGeneration = generation
            mountObserver = volumeNotificationCenter.addObserver(
                forName: NSWorkspace.didMountNotification, object: nil, queue: nil
            ) { [weak self] _ in
                self?.incrementalTracker?.invalidateAll()
                self?.recoveryQueue.async { [weak self] in
                    guard let self else { return }
                    self.operationLock.withLock {
                        guard self.monitoringGeneration == generation else { return }
                        try? self.synchronize(enqueueInitialReconciles: false)
                    }
                }
            }
            unmountObserver = volumeNotificationCenter.addObserver(
                forName: NSWorkspace.didUnmountNotification, object: nil, queue: nil
            ) { [weak self] _ in
                self?.incrementalTracker?.invalidateAll()
            }
        }
        try synchronize(enqueueInitialReconciles: enqueueInitialReconciles)
    }

    func synchronize(enqueueInitialReconciles: Bool = true) throws {
        operationLock.lock()
        defer { operationLock.unlock() }
        var sources: [StoredFolderSourceRecord] = []
        for (source, isManagedPhoneSource) in try repository.fetchFolderMonitoringSources()
            where source.state != .disabled
        {
            if isManagedPhoneSource {
                // Restore only root access on volume events. Never watch/enumerate archive contents.
                let state: SourceState
                do {
                    let resolved = try bookmarkPort.resolveBookmark(source.bookmark)
                    guard bookmarkPort.startAccessing(resolved.url) else { throw StartFailure(sourceState: .authorizationRequired) }
                    defer { bookmarkPort.stopAccessing(resolved.url) }
                    guard case .valid = rootValidator.validateRoot(at: resolved.url) else { throw StartFailure(sourceState: .unavailable) }
                    if resolved.isStale {
                        try repository.replaceStaleBookmark(sourceID: source.id,
                            bookmark: bookmarkPort.createReadOnlyBookmark(for: resolved.url), nowMs: clock.nowMs)
                    }
                    state = .active
                } catch { state = (error as? StartFailure)?.sourceState ?? .unavailable }
                if try repository.updateObservedAccessState(sourceID: source.id, state: state, nowMs: clock.nowMs) { notifyChange() }
            } else { sources.append(source) }
        }
        let activeIDs = Set(sources.filter { $0.state == .active }.map(\.id))
        let removedSessions = lock.withLock {
            let removed = sessions.filter { !activeIDs.contains($0.key) }
            sessions = sessions.filter { activeIDs.contains($0.key) }
            return removed
        }
        for (sourceID, session) in removedSessions {
            incrementalTracker?.start(sourceID: sourceID, session: nil)
            session.stop()
        }

        for source in sources {
            let alreadyWatching = lock.withLock { sessions[source.id] != nil }
            guard !alreadyWatching else { continue }
            do {
                let session = try makeSession(for: source)
                let restored: Bool
                do {
                    if source.state == .active {
                        restored = false
                    } else {
                        restored = try repository.updateObservedAccessState(
                            sourceID: source.id, state: .active, nowMs: clock.nowMs
                        )
                    }
                } catch {
                    session.stop()
                    throw error
                }
                guard isActiveFolderSource(source.id) else {
                    session.stop()
                    continue
                }
                lock.withLock { sessions[source.id] = session }
                if let incrementalTracker, let root = FolderIncrementalRoot(session.rootURL) {
                    incrementalTracker.start(sourceID: source.id, session: .init(id: session.id, root: root))
                }
                if restored { notifyChange() }
                // Soft auth restore may activate many large folders at once. Keep
                // security-scoped sessions alive for reads, but skip the initial
                // reconcile storm that freezes sidebar navigation.
                guard enqueueInitialReconciles else { continue }
                if try dirtyTrigger.enqueueInitialReconcile(sourceID: source.id) {
                    notifyChange()
                }
            } catch {
                let sourceState = (error as? StartFailure)?.sourceState ?? .unavailable
                let changed = try? repository.updateObservedAccessState(
                    sourceID: source.id,
                    state: sourceState,
                    nowMs: clock.nowMs
                )
                if changed == true { notifyChange() }
            }
        }
    }

    func stop() {
        operationLock.lock()
        defer { operationLock.unlock() }
        monitoringGeneration = nil
        if let mountObserver {
            volumeNotificationCenter?.removeObserver(mountObserver)
            self.mountObserver = nil
        }
        if let unmountObserver {
            volumeNotificationCenter?.removeObserver(unmountObserver)
            self.unmountObserver = nil
        }
        let stoppedSessions = lock.withLock {
            let stopped = sessions
            sessions.removeAll()
            onChange = nil
            return stopped
        }
        for (sourceID, session) in stoppedSessions {
            incrementalTracker?.start(sourceID: sourceID, session: nil)
            session.stop()
        }
    }

    func requestFullReconcile(sourceID: UUID, enqueue: () throws -> Void) rethrows {
        if let incrementalTracker {
            try incrementalTracker.requestFull(sourceID: sourceID, enqueue: enqueue)
        } else {
            try enqueue()
        }
    }

    private func makeSession(for source: StoredFolderSourceRecord) throws -> Session {
        let resolved: BookmarkResolveResult
        do {
            resolved = try bookmarkPort.resolveBookmark(source.bookmark)
        } catch {
            let observation = FolderAccessFailureClassifier.classifyBookmarkResolveFailure(error)
            throw StartFailure(
                sourceState: observation == .offline ? .unavailable : .authorizationRequired
            )
        }
        guard bookmarkPort.startAccessing(resolved.url) else {
            throw StartFailure(sourceState: .authorizationRequired)
        }

        do {
            guard case .valid = rootValidator.validateRoot(at: resolved.url) else {
                throw StartFailure(sourceState: .authorizationRequired)
            }
            if resolved.isStale {
                let refreshed = try bookmarkPort.createReadOnlyBookmark(for: resolved.url)
                try repository.replaceStaleBookmark(
                    sourceID: source.id,
                    bookmark: refreshed,
                    nowMs: clock.nowMs
                )
            }
            let sessionID = UUID()
            let stream = try streamFactory.start(rootURL: resolved.url) { [weak self] batch in
                self?.handle(batch: batch, sourceID: source.id, sessionID: sessionID)
            }
            return Session(id: sessionID, stream: stream, rootURL: resolved.url, bookmarkPort: bookmarkPort)
        } catch {
            bookmarkPort.stopAccessing(resolved.url)
            throw error
        }
    }

    private func handle(batch: FolderFileSystemEventBatch, sourceID: UUID, sessionID: UUID) {
        operationLock.lock()
        defer { operationLock.unlock() }
        guard lock.withLock({ sessions[sourceID]?.id == sessionID }) else { return }
        if batch.flags.indicatesRootUnavailable {
            incrementalTracker?.start(sourceID: sourceID, session: nil)
            try? repository.updateObservedAccessState(
                sourceID: sourceID,
                state: .unavailable,
                nowMs: clock.nowMs
            )
            let session = lock.withLock { sessions.removeValue(forKey: sourceID) }
            session?.stop()
            notifyChange()
            return
        }

        let changed: Bool?
        if let incrementalTracker {
            changed = try? incrementalTracker.recordEvents(sourceID: sourceID, sessionID: sessionID, batch: batch) {
                try dirtyTrigger.recordRevision(sourceID: sourceID, eventCount: batch.eventCount)
            }
        } else {
            changed = try? dirtyTrigger.recordEventBatch(sourceID: sourceID, eventCount: batch.eventCount)
        }
        if changed == true { notifyChange() }
    }

    private func notifyChange() {
        lock.withLock { onChange }?()
    }

    private func isActiveFolderSource(_ sourceID: UUID) -> Bool {
        guard case let .folder(source) = try? repository.lookupSource(id: sourceID) else {
            return false
        }
        return source.state == .active
    }
}
