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
    static let pathLimit = FolderEnumerationConfig.productionDefault.assetBatchLimit
    // A source can accumulate a second wave while another source is reconciling.
    static let pendingPathLimit = 2 * pathLimit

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

    private struct FollowUp {
        let dirtyEpoch: Int
        let containsOverlappingPaths: Bool
        // Some paths present at beginGeneration will be handled by the successor.
        let includesStartedPaths: Bool
        // An oversized wave still leaves the in-flight paths valid, but its
        // successor needs a full scan once the bounded path list is exhausted.
        let paths: [String]?
    }

    private let lock = NSLock()
    private var sessions: [UUID: Session] = [:]
    private var coverage: [UUID: Coverage] = [:]
    private var plans: [UUID: Plan] = [:]
    private var followUps: [UUID: FollowUp] = [:]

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
            followUps.removeAll()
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
            clear(sourceID)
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
                let followUp = followUps.removeValue(forKey: sourceID)
                guard let session = sessions[sourceID], session.id == sessionID,
                      batch.flags.isEmpty, let eventPaths = batch.exactFilePaths,
                      eventPaths.count == batch.eventCount,
                      !eventPaths.isEmpty, eventPaths.count <= Self.pathLimit
                else { return true }

                if let preceding, revision.insertedJobID == nil, revision.generation > 0,
                   preceding.generationBeforeScan == revision.generation - 1,
                   (followUp?.dirtyEpoch ?? preceding.dirtyEpoch) == revision.previousEpoch {
                    recordFollowUp(sourceID: sourceID, inFlight: preceding,
                                   previous: followUp, eventPaths: eventPaths, dirtyEpoch: revision.dirtyEpoch)
                    return true
                }

                let jobID: UUID
                var paths: [String]
                if let preceding, followUp == nil, revision.insertedJobID == nil,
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
                        guard paths.count < Self.pendingPathLimit else { return true }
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

    private func recordFollowUp(
        sourceID: UUID, inFlight: Plan, previous: FollowUp?, eventPaths: [String], dirtyEpoch: Int
    ) {
        var paths: [String]? = previous == nil ? [] : previous?.paths
        var containsOverlappingPaths = previous?.containsOverlappingPaths ?? false
        for eventPath in eventPaths {
            guard let path = inFlight.session.root.relativePath(for: eventPath) else { return }
            for current in inFlight.paths where
                current.compare(path, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) == .orderedSame
            {
                // A different spelling cannot prove which asset to defer.
                guard current.utf8.elementsEqual(path.utf8) else { return }
                containsOverlappingPaths = true
            }

            if paths?.contains(where: { $0.utf8.elementsEqual(path.utf8) }) == false {
                if paths?.count == Self.pendingPathLimit - inFlight.paths.count {
                    paths = nil
                } else {
                    paths?.append(path)
                }
            }
        }
        guard paths != nil || !containsOverlappingPaths else { return }
        plans[sourceID] = inFlight
        followUps[sourceID] = FollowUp(dirtyEpoch: dirtyEpoch,
            containsOverlappingPaths: containsOverlappingPaths,
            includesStartedPaths: previous?.includesStartedPaths ?? false, paths: paths)
    }

    func plan(sourceID: UUID, session: Session?, jobID: UUID, begin: FolderBeginGenerationResult) -> Plan? {
        lock.withLock {
            guard let plan = plans[sourceID], plan.session == session, plan.jobID == jobID,
                  plan.dirtyEpoch == begin.startedDirtyEpoch, plan.generationBeforeScan == begin.generation - 1,
                  begin.checkpoint.attempt == 1 else { return nil }
            guard plan.paths.count > Self.pathLimit else { return plan }

            let prefix = Plan(jobID: plan.jobID, session: plan.session,
                generationBeforeScan: plan.generationBeforeScan, dirtyEpoch: plan.dirtyEpoch,
                paths: Array(plan.paths.prefix(Self.pathLimit)))
            let existingFollowUp = followUps[sourceID]
            var remainder: [String]? = Array(plan.paths.dropFirst(Self.pathLimit))
            if let existingFollowUp {
                // An exact event may repeat a path in the remainder.
                remainder = existingFollowUp.paths.map { paths in
                    var pending = Array(plan.paths.dropFirst(Self.pathLimit))
                    for path in paths where !pending.contains(where: { $0.utf8.elementsEqual(path.utf8) }) {
                        pending.append(path)
                    }
                    return pending
                }
            }
            let overlapsPrefix = existingFollowUp?.containsOverlappingPaths == true &&
                existingFollowUp?.paths?.contains { path in
                    prefix.paths.contains { $0.utf8.elementsEqual(path.utf8) }
                } == true
            plans[sourceID] = prefix
            followUps[sourceID] = FollowUp(dirtyEpoch: existingFollowUp?.dirtyEpoch ?? plan.dirtyEpoch,
                containsOverlappingPaths: overlapsPrefix, includesStartedPaths: true, paths: remainder)
            return prefix
        }
    }

    func finishIncremental(
        sourceID: UUID, plan: Plan, unstablePaths: [String],
        commit: (_ epoch: Int?, _ deferredPaths: [String]?, _ hasUnprocessedStartedPaths: Bool) throws -> FolderCompleteGenerationResult
    ) throws -> FolderCompleteGenerationResult? {
        try lock.withLock {
            guard plans[sourceID] == plan else { return nil }
            let followUp = followUps[sourceID]
            clear(sourceID)
            // A later exact path hint transfers ownership to the successor.
            // Any other instability still requires the ordinary full scan.
            let deferredPaths = followUp?.containsOverlappingPaths == true ? followUp?.paths : nil
            guard unstablePaths.allSatisfy({ path in
                deferredPaths?.contains(where: { $0.utf8.elementsEqual(path.utf8) }) == true
            }) else { return nil }
            let result = try commit(followUp?.dirtyEpoch, deferredPaths, followUp?.includesStartedPaths == true)
            guard result.jobSnapshot.state == .completed else { return result }
            if let successor = result.successorJobID {
                if let paths = followUp?.paths, let successorDirtyEpoch = result.successorDirtyEpoch {
                    plans[sourceID] = Plan(jobID: successor, session: plan.session,
                        generationBeforeScan: result.checkpoint.generation, dirtyEpoch: successorDirtyEpoch, paths: paths)
                }
            } else if followUp == nil {
                coverage[sourceID] = Coverage(generation: result.checkpoint.generation, dirtyEpoch: result.checkpoint.startedDirtyEpoch)
            }
            return result
        }
    }

    func shouldRetryUnstableRead(sourceID: UUID, plan: Plan, unstablePaths: [String]) -> Bool {
        guard !unstablePaths.isEmpty else { return false }
        return lock.withLock {
            guard plans[sourceID] == plan else { return false }
            let followUp = followUps[sourceID]
            let deferredPaths = followUp?.containsOverlappingPaths == true ? followUp?.paths : nil
            return unstablePaths.contains { path in
                deferredPaths?.contains(where: { $0.utf8.elementsEqual(path.utf8) }) != true
            }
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
        followUps.removeValue(forKey: sourceID)
    }
}

/// The watcher hints at paths. A second read proves that the leaf and
/// its directory chain did not change while its catalog facts were read.
struct FolderIncrementalPathIdentity: Equatable {
    private struct Entry: Equatable {
        let inode: ino_t
        let size: off_t
        let changeSeconds: Int
        let changeNanos: Int
    }

    private let entries: [Entry]
    let isPresent: Bool

    init?(root: FolderIncrementalRoot, relativePath: String) {
        guard case .success = RelativePathRules.validate(relativePath) else { return nil }
        let parts = relativePath.split(separator: "/")
        var url = URL(fileURLWithPath: root.path, isDirectory: true)
        var info = stat()
        var entries: [Entry] = []
        for (index, part) in parts.enumerated() {
            let leaf = index == parts.count - 1
            url.appendPathComponent(String(part), isDirectory: !leaf)
            if lstat(url.path, &info) != 0 {
                // Only the last component may be absent, with all its
                // parents still readable on the watched filesystem.
                guard leaf, errno == ENOENT else { return nil }
                self.entries = entries
                isPresent = false
                return
            }
            guard info.st_dev == root.device,
                  info.st_mode & S_IFMT == (leaf ? S_IFREG : S_IFDIR), !leaf || info.st_nlink == 1,
                  let values = try? url.resourceValues(forKeys: [.isAliasFileKey, .isPackageKey, .isHiddenKey, .nameKey]),
                  values.isAliasFile != true, values.isPackage != true, values.isHidden != true,
                  let name = values.name, name.utf8.elementsEqual(part.utf8)
            else { return nil }
            entries.append(Entry(inode: info.st_ino, size: info.st_size,
                                 changeSeconds: info.st_ctimespec.tv_sec, changeNanos: info.st_ctimespec.tv_nsec))
        }
        self.entries = entries
        isPresent = true
    }
}
