import Darwin
import Foundation

struct FolderIncrementalRoot: Equatable, Sendable {
    let path: String
    let device: dev_t
    let inode: ino_t

    init?(_ url: URL) {
        let inputPath = url.standardizedFileURL.path
        var info = stat()
        var volume = statfs()
        guard lstat(inputPath, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              statfs(inputPath, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0,
              withUnsafeBytes(of: volume.f_fstypename, { $0.prefix { $0 != 0 }.elementsEqual("apfs".utf8) })
        else { return nil }
        // FSEvents reports the filesystem path, including aliases such as
        // /private/var, which Foundation may spell /var.
        guard let resolved = realpath(inputPath, nil) else { return nil }
        defer { free(resolved) }
        var canonicalInfo = stat()
        guard let path = String(validatingUTF8: resolved), lstat(path, &canonicalInfo) == 0,
              canonicalInfo.st_dev == info.st_dev, canonicalInfo.st_ino == info.st_ino
        else { return nil }
        self.path = path
        device = info.st_dev
        inode = info.st_ino
    }

    func relativePath(for eventPath: String) -> String? {
        let prefix = path.hasSuffix("/") ? path : path + "/"
        guard eventPath.utf8.starts(with: prefix.utf8),
              let relative = String(bytes: eventPath.utf8.dropFirst(prefix.utf8.count), encoding: .utf8),
              case .success = RelativePathRules.validate(relative),
              relative.split(separator: "/").allSatisfy({ !$0.hasPrefix(".") && !$0.lowercased().hasSuffix(".photoslibrary") })
        else { return nil }
        return relative
    }
}

/// Only a full scan inside the current watcher session can establish coverage.
/// Paths are hints for the exact automatically enqueued job, never recovery state.
final class FolderIncrementalReconcileTracker: @unchecked Sendable {
    // Keep one settled edit burst within the same bound as a full-scan asset batch.
    static let pathLimit = FolderEnumerationConfig.productionDefault.assetBatchLimit

    struct Session: Equatable, Sendable {
        let id: UUID
        let root: FolderIncrementalRoot
        var continuity = UUID()
    }

    struct Plan: Equatable, Sendable {
        let jobID: UUID
        let session: Session
        let generationBeforeScan: Int
        let dirtyEpoch: Int
        let paths: [String]
    }

    private struct Coverage {
        let generation: Int
        let dirtyEpoch: Int
    }

    private let lock = NSLock()
    private var sessions: [UUID: Session] = [:]
    private var coverage: [UUID: Coverage] = [:]
    private var plans: [UUID: Plan] = [:]

    func start(sourceID: UUID, session: Session?) {
        lock.withLock {
            sessions[sourceID] = session
            clear(sourceID)
        }
    }

    func invalidateAll() {
        lock.withLock {
            for sourceID in Array(sessions.keys) {
                sessions[sourceID]?.continuity = UUID()
            }
            coverage.removeAll()
            plans.removeAll()
        }
    }

    func session(sourceID: UUID, root: FolderIncrementalRoot?) -> Session? {
        lock.withLock {
            guard let session = sessions[sourceID], session.root == root else { return nil }
            return session
        }
    }

    func finishedFullScan(sourceID: UUID, session: Session, result: FolderCompleteGenerationResult) {
        lock.withLock {
            guard sessions[sourceID] == session,
                  result.jobSnapshot.state == .completed, result.successorJobID == nil
            else { return }
            plans.removeValue(forKey: sourceID)
            coverage[sourceID] = Coverage(generation: result.checkpoint.generation, dirtyEpoch: result.checkpoint.startedDirtyEpoch)
        }
    }

    func recordEvents(
        sourceID: UUID, sessionID: UUID, batch: FolderFileSystemEventBatch,
        persist: () throws -> FolderSourceDirtyRevision?
    ) throws -> Bool {
        try lock.withLock {
            do {
                guard let revision = try persist() else {
                    clear(sourceID)
                    return false
                }
                let baseline = coverage.removeValue(forKey: sourceID)
                let preceding = plans.removeValue(forKey: sourceID)
                guard let session = sessions[sourceID], session.id == sessionID,
                      batch.flags.isEmpty, let eventPaths = batch.modifiedFilePaths,
                      eventPaths.count == batch.eventCount,
                      !eventPaths.isEmpty, eventPaths.count <= Self.pathLimit
                else { return true }

                let jobID: UUID
                var paths: [String]
                if let preceding, revision.insertedJobID == nil,
                   preceding.dirtyEpoch == revision.previousEpoch,
                   preceding.generationBeforeScan == revision.generation {
                    jobID = preceding.jobID
                    paths = preceding.paths
                } else if let baseline, baseline.dirtyEpoch == revision.previousEpoch,
                          baseline.generation == revision.generation,
                          let queued = revision.insertedJobID {
                    jobID = queued
                    paths = []
                } else { return true }

                for eventPath in eventPaths {
                    guard let path = session.root.relativePath(for: eventPath) else { return true }
                    if !paths.contains(where: { $0.utf8.elementsEqual(path.utf8) }) {
                        guard paths.count < Self.pathLimit else { return true }
                        paths.append(path)
                    }
                }
                plans[sourceID] = Plan(jobID: jobID, session: session, generationBeforeScan: revision.generation,
                    dirtyEpoch: revision.dirtyEpoch, paths: paths)
                return true
            } catch {
                clear(sourceID)
                throw error
            }
        }
    }

    func plan(sourceID: UUID, session: Session?, jobID: UUID, begin: FolderBeginGenerationResult) -> Plan? {
        lock.withLock {
            guard let plan = plans[sourceID], plan.session == session, plan.jobID == jobID,
                  plan.dirtyEpoch == begin.startedDirtyEpoch, plan.generationBeforeScan == begin.generation - 1,
                  begin.checkpoint.attempt == 1 else { return nil }
            return plan
        }
    }

    func finishIncremental(
        sourceID: UUID, plan: Plan, commit: () throws -> FolderCompleteGenerationResult
    ) throws -> FolderCompleteGenerationResult? {
        try lock.withLock {
            guard plans[sourceID] == plan else { return nil }
            clear(sourceID)
            let result = try commit()
            if result.jobSnapshot.state == .completed, result.successorJobID == nil {
                coverage[sourceID] = Coverage(generation: result.checkpoint.generation, dirtyEpoch: result.checkpoint.startedDirtyEpoch)
            }
            return result
        }
    }

    func requestFull(sourceID: UUID, enqueue: () throws -> Void) rethrows {
        try lock.withLock {
            clear(sourceID)
            try enqueue()
        }
    }

    private func clear(_ sourceID: UUID) {
        coverage.removeValue(forKey: sourceID)
        plans.removeValue(forKey: sourceID)
    }
}

/// Refuse paths that the ordinary enumerator would skip and check the
/// physical leaf before and after metadata decoding.
struct FolderIncrementalFileIdentity: Equatable {
    private struct Entry: Equatable {
        let inode: ino_t
        let size: off_t
        let changeSeconds: Int
        let changeNanos: Int
    }

    private let entries: [Entry]

    init?(root: FolderIncrementalRoot, relativePath: String) {
        guard case .success = RelativePathRules.validate(relativePath) else { return nil }
        let parts = relativePath.split(separator: "/")
        var url = URL(fileURLWithPath: root.path, isDirectory: true)
        var info = stat()
        var entries: [Entry] = []
        for (index, part) in parts.enumerated() {
            let leaf = index == parts.count - 1
            url.appendPathComponent(String(part), isDirectory: !leaf)
            guard lstat(url.path, &info) == 0, info.st_dev == root.device,
                  info.st_mode & S_IFMT == (leaf ? S_IFREG : S_IFDIR), !leaf || info.st_nlink == 1,
                  let values = try? url.resourceValues(forKeys: [.isAliasFileKey, .isPackageKey, .isHiddenKey]),
                  values.isAliasFile != true, values.isPackage != true, values.isHidden != true
            else { return nil }
            entries.append(Entry(inode: info.st_ino, size: info.st_size,
                                 changeSeconds: info.st_ctimespec.tv_sec, changeNanos: info.st_ctimespec.tv_nsec))
        }
        self.entries = entries
    }
}
