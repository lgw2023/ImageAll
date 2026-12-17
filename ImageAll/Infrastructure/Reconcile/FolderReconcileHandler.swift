import Foundation

struct FolderReconcileSourceAccessService: Sendable {
    let repository: GRDBFolderSourceAuthorizationRepository
    let bookmarkPort: any SecurityScopedBookmarkPort
    let rootValidator: FolderRootValidator
    let clock: any JobClock
    var onScopeStart: (@Sendable () -> Void)?
    var onScopeStop: (@Sendable () -> Void)?

    func withActiveSourceRootURL<T>(sourceID: UUID, allowManagedPhoneSource: Bool = true, perform: (URL) throws -> T) throws -> T {
        try withActiveSourceRoot(sourceID: sourceID, allowManagedPhoneSource: allowManagedPhoneSource) { url, _ in
            try perform(url)
        }
    }

    func withActiveSourceRoot<T>(
        sourceID: UUID, allowManagedPhoneSource: Bool, perform: (URL, Data) throws -> T
    ) throws -> T {
        if !allowManagedPhoneSource, try repository.isManagedPhoneSource(sourceID) {
            throw FolderReconcileHandlerError.sourceUnavailable
        }
        switch try repository.lookupSource(id: sourceID) {
        case .notFound, .wrongKind:
            throw FolderReconcileHandlerError.sourceUnavailable
        case let .folder(record):
            switch record.state {
            case .active:
                break
            case .unavailable:
                throw FolderReconcileHandlerError.sourceUnavailable
            case .authorizationRequired:
                throw FolderReconcileHandlerError.authorizationRequired
            case .disabled:
                throw FolderReconcileHandlerError.sourceUnavailable
            }
            return try resolveAccess(source: record, perform: perform)
        }
    }

    private func resolveAccess<T>(
        source: StoredFolderSourceRecord,
        perform: (URL, Data) throws -> T
    ) throws -> T {
        let resolved: BookmarkResolveResult
        do {
            resolved = try bookmarkPort.resolveBookmark(source.bookmark)
        } catch {
            let observation = FolderAccessFailureClassifier.classifyBookmarkResolveFailure(error)
            try persistAccessObservation(
                sourceID: source.id,
                observation: observation
            )
            switch observation {
            case .offline:
                throw FolderReconcileHandlerError.sourceUnavailable
            case .authorizationRequired:
                throw FolderReconcileHandlerError.authorizationRequired
            }
        }

        onScopeStart?()
        let started = bookmarkPort.startAccessing(resolved.url)
        guard started else {
            onScopeStop?()
            try persistAccessObservation(
                sourceID: source.id,
                observation: FolderAccessFailureClassifier.classifyScopeStartFailure()
            )
            throw FolderReconcileHandlerError.authorizationRequired
        }
        defer {
            bookmarkPort.stopAccessing(resolved.url)
            onScopeStop?()
        }

        switch rootValidator.validateRoot(at: resolved.url) {
        case .valid:
            break
        case .invalid:
            try persistAccessObservation(
                sourceID: source.id,
                observation: FolderAccessFailureClassifier.classifyInvalidRoot()
            )
            throw FolderReconcileHandlerError.authorizationRequired
        }

        let bookmark: Data
        do {
            bookmark = try resolved.isStale
                ? refreshStaleBookmarkInCurrentScope(sourceID: source.id, resolvedURL: resolved.url)
                : source.bookmark
        } catch {
            throw FolderReconcileHandlerError.authorizationRequired
        }

        return try perform(resolved.url, bookmark)
    }

    func validateRootContinuity(at url: URL) -> FolderRootValidationOutcome {
        rootValidator.validateRoot(at: url)
    }

    private func refreshStaleBookmarkInCurrentScope(sourceID: UUID, resolvedURL: URL) throws -> Data {
        let newBookmark: Data
        do {
            newBookmark = try bookmarkPort.createReadOnlyBookmark(for: resolvedURL)
        } catch {
            try persistAccessObservation(sourceID: sourceID, observation: .authorizationRequired)
            throw FolderReconcileHandlerError.authorizationRequired
        }

        try repository.replaceStaleBookmark(
            sourceID: sourceID,
            bookmark: newBookmark,
            nowMs: clock.nowMs
        )
        return newBookmark
    }

    private func persistAccessObservation(
        sourceID: UUID,
        observation: FolderAccessFailureObservation
    ) throws {
        let state: SourceState
        switch observation {
        case .offline:
            state = .unavailable
        case .authorizationRequired:
            state = .authorizationRequired
        }
        try repository.updateSourceState(sourceID: sourceID, state: state, nowMs: clock.nowMs)
    }
}

enum FolderReconcileHandlerError: Error, Equatable {
    case sourceUnavailable
    case authorizationRequired
    case enumerationIncomplete
}

struct FolderReconcileHandler: LeaseBoundJobHandler {
    let rootAccess: FolderReconcileSourceAccessService
    let enumerationConfig: FolderEnumerationConfig
    let fileResourceReader: any FolderFileResourceReading
    let enumerationResourceReader: any FolderEnumerationResourceReading
    let interactiveIOGate: InteractiveIOPriorityGate?
    let incrementalTracker: FolderIncrementalReconcileTracker?

    var kind: String { FolderReconcileJobFactory.kind }
    var supportedPayloadVersions: Set<Int> { [FolderReconcileJobFactory.payloadVersion] }
    var supportedCheckpointVersions: Set<Int> { [1] }

    init(
        rootAccess: FolderReconcileSourceAccessService,
        enumerationConfig: FolderEnumerationConfig = .productionDefault,
        fileResourceReader: any FolderFileResourceReading = FoundationFolderFileResourceReader(),
        enumerationResourceReader: any FolderEnumerationResourceReading = FoundationEnumerationResourceReader(),
        interactiveIOGate: InteractiveIOPriorityGate? = nil,
        incrementalTracker: FolderIncrementalReconcileTracker? = nil
    ) {
        self.rootAccess = rootAccess
        self.enumerationConfig = enumerationConfig
        self.fileResourceReader = fileResourceReader
        self.enumerationResourceReader = enumerationResourceReader
        self.interactiveIOGate = interactiveIOGate
        self.incrementalTracker = incrementalTracker
    }

    func execute(
        payloadVersion: Int,
        payload: Data,
        checkpoint: JobCheckpoint?
    ) -> JobHandlerExecutionResult {
        JobHandlerExecutionResult(
            outcome: .retryableFailure(code: FolderReconcileSafeErrorCode.enumerationIncomplete),
            checkpoint: checkpoint,
            progress: JobProgress(completed: 0, total: nil)
        )
    }

    func execute(
        lease: JobLeaseToken,
        payloadVersion: Int,
        payload: Data,
        checkpoint: JobCheckpoint?,
        context: JobLeaseExecutionContext
    ) throws -> JobHandlerExecutionResult {
        let persisted = try resolvePersistedJob(lease: lease, context: context)
        switch FolderReconcilePayloadValidation.validate(
            payloadVersion: payloadVersion,
            payload: payload,
            jobSourceID: persisted.sourceID
        ) {
        case let .success(valid):
            return try runReconcile(
                lease: lease,
                sourceID: valid.sourceID,
                payloadVersion: payloadVersion,
                payload: payload,
                checkpoint: checkpoint,
                persisted: persisted,
                context: context
            )
        case let .failure(.invalid(code)):
            let outcome = FolderReconcileSafeErrorSettlement.outcome(for: code)
            _ = try context.reconcileBatch.stopIncomplete(
                FolderStopIncompleteInput(
                    lease: lease,
                    sourceID: persisted.sourceID ?? validSourceIDFromPayload(payload),
                    checkpoint: nil,
                    leaseDurationMs: context.leaseDurationMs,
                    errorCode: code,
                    outcome: outcome
                )
            )
            return JobHandlerExecutionResult(
                outcome: outcome,
                checkpoint: nil,
                progress: JobProgress(completed: persisted.progressCompleted, total: nil),
                settledByHandler: true
            )
        }
    }

    private func runReconcile(
        lease: JobLeaseToken,
        sourceID: UUID,
        payloadVersion: Int,
        payload: Data,
        checkpoint: JobCheckpoint?,
        persisted: PersistedJobContext,
        context: JobLeaseExecutionContext
    ) throws -> JobHandlerExecutionResult {
        if let checkpoint, checkpoint.version != 1 {
            return try failWithCode(
                lease: lease,
                sourceID: sourceID,
                code: FolderReconcileSafeErrorCode.checkpointInvalid,
                persisted: persisted,
                context: context
            )
        }

        if let checkpoint {
            do {
                let decoded = try FolderReconcileCheckpointCodec.decode(checkpoint.data)
                guard FolderReconcileCheckpointCodec.validateResumable(
                    decoded,
                    scanGeneration: persisted.scanGeneration,
                    startedDirtyEpoch: persisted.startedDirtyEpoch,
                    currentAttempt: lease.attempts
                ) else {
                    return try failWithCode(
                        lease: lease,
                        sourceID: sourceID,
                        code: FolderReconcileSafeErrorCode.checkpointInvalid,
                        persisted: persisted,
                        context: context
                    )
                }
            } catch {
                return try failWithCode(
                    lease: lease,
                    sourceID: sourceID,
                    code: FolderReconcileSafeErrorCode.checkpointInvalid,
                    persisted: persisted,
                    context: context
                )
            }
        }

        let begin: FolderBeginGenerationResult
        do {
            begin = try context.reconcileBatch.beginGeneration(
                FolderBeginGenerationInput(
                    lease: lease,
                    sourceID: sourceID,
                    payloadVersion: payloadVersion,
                    payload: payload,
                    leaseDurationMs: context.leaseDurationMs
                )
            )
        } catch let error as FolderReconcileRepositoryError where error == .checkpointInvalid {
            return try failWithCode(
                lease: lease,
                sourceID: sourceID,
                code: FolderReconcileSafeErrorCode.checkpointInvalid,
                persisted: persisted,
                context: context
            )
        }

        var currentCheckpoint = begin.checkpoint
        var pendingObservations: [FolderReconcileAssetObservation] = []
        let classifier = FolderMediaClassifier(resourceReader: fileResourceReader)

        do {
            try rootAccess.withActiveSourceRoot(sourceID: sourceID, allowManagedPhoneSource: false) { rootURL, bookmark in
                let watcher = incrementalTracker?.session(sourceID: sourceID, root: FolderIncrementalRoot(rootURL))
                var isRunning = true
                if let incrementalTracker, let plan = incrementalTracker.plan(
                    sourceID: sourceID, session: watcher, jobID: lease.jobID, begin: begin
                ), let read = try readIncrementalObservations(
                    plan: plan, rootURL: rootURL, classifier: classifier,
                    retryUnstable: { paths in
                        incrementalTracker.shouldRetryUnstableRead(sourceID: sourceID, plan: plan, unstablePaths: paths)
                    },
                    atWorkBoundary: {
                        // Renew the lease and honor pause/cancel without publishing a partial burst.
                        let flushed = try flushBatch(
                            lease: lease, sourceID: sourceID, generation: begin.generation,
                            startedDirtyEpoch: begin.startedDirtyEpoch, checkpoint: currentCheckpoint,
                            observations: &pendingObservations, context: context
                        )
                        currentCheckpoint = flushed.checkpoint
                        isRunning = flushed.jobSnapshot.state == .running
                        return isRunning
                    }
                ),
                   case .valid = rootAccess.validateRootContinuity(at: rootURL) {
                    do {
                        let result = try incrementalTracker.finishIncremental(
                            sourceID: sourceID, plan: plan, unstablePaths: read.unstablePaths
                        ) { epoch, deferredPaths, hasUnprocessedStartedPaths in
                            func canPublish(_ path: String) -> Bool {
                                deferredPaths?.contains { $0.utf8.elementsEqual(path.utf8) } != true
                            }
                            let observations = read.observations.filter { canPublish($0.relativePath) }
                            let absentPaths = read.absentPaths.filter(canPublish)
                            let checkpoint = FolderReconcileCheckpointV1(
                                generation: begin.generation, startedDirtyEpoch: begin.startedDirtyEpoch,
                                attempt: lease.attempts, enumeratedEntries: observations.count + absentPaths.count,
                                candidateFiles: observations.count, committedAssets: observations.count,
                                unsupportedAssets: observations.count { $0.availability == .unsupported },
                                unreadableAssets: observations.count { $0.availability == .unreadable }
                            )
                            return try context.reconcileBatch.completeGeneration(.init(
                                lease: lease, sourceID: sourceID, generation: begin.generation,
                                startedDirtyEpoch: begin.startedDirtyEpoch, checkpoint: checkpoint,
                                leaseDurationMs: context.leaseDurationMs,
                                incremental: .init(bookmark: bookmark, observations: observations, absentPaths: absentPaths,
                                                   knownCurrentDirtyEpoch: epoch,
                                                   hasUnprocessedStartedPaths: hasUnprocessedStartedPaths)
                            ))
                        }
                        if let result {
                            currentCheckpoint = result.checkpoint
                            return
                        }
                    } catch FolderReconcileRepositoryError.incrementalUnavailable {
                        // The lease and generation remain usable for ordinary traversal.
                    }
                }
                guard isRunning else { return }

                let session = FolderDirectoryEnumerator(
                    rootURL: rootURL,
                    config: enumerationConfig,
                    resourceReader: enumerationResourceReader
                ).makeSession()

                func nextEntryWithProbe() throws -> (FolderEnumerationEntryKind, FolderReusableObservationProbe?)? {
                    try autoreleasepool {
                        guard let entry = try session.nextEntry() else { return nil }
                        guard case let .candidateFile(relativePath, fileName) = entry else { return (entry, nil) }
                        let live = fileResourceReader.snapshot(for: rootURL.appendingPathComponent(relativePath))
                        guard let sizeBytes = live.sizeBytes, let modifiedAtNs = live.modifiedAtNs else { return (entry, nil) }
                        return (entry, FolderReusableObservationProbe(
                            relativePath: relativePath, fileName: fileName, sizeBytes: sizeBytes,
                            modifiedAtNs: modifiedAtNs, resourceID: live.resourceID
                        ))
                    }
                }

                func processEntry(_ entry: FolderEnumerationEntryKind, reusableObservation: FolderReconcileAssetObservation?) throws {
                    currentCheckpoint = incrementEnumerated(currentCheckpoint)

                    switch entry {
                    case .ignored:
                        currentCheckpoint = incrementIgnored(currentCheckpoint)
                    case .unsafeRelativePath:
                        throw FolderReconcileTraversalFailure.unsafeRelativePath
                    case let .candidateFile(relativePath, fileName):
                        currentCheckpoint = incrementCandidate(currentCheckpoint)
                        if let reusableObservation {
                            pendingObservations.append(reusableObservation)
                            switch reusableObservation.availability {
                            case .unsupported:
                                currentCheckpoint = incrementCommitted(currentCheckpoint, unsupported: true)
                            case .unreadable:
                                currentCheckpoint = incrementCommitted(currentCheckpoint, unreadable: true)
                            default:
                                currentCheckpoint = incrementCommitted(currentCheckpoint)
                            }
                        } else {
                            let fileURL = rootURL.appendingPathComponent(relativePath)
                            switch classifier.classify(fileURL: fileURL, fileName: fileName) {
                            case .ignored:
                                currentCheckpoint = incrementIgnored(currentCheckpoint)
                            case let .available(metadata):
                                try requireProvenFingerprint(metadata)
                                let (observation, conflicts) = try resolveClassifiedObservation(
                                    rootURL: rootURL,
                                    relativePath: relativePath,
                                    fileName: fileName,
                                    availability: .available,
                                    metadata: metadata,
                                    batchPort: context.reconcileBatch,
                                    sourceID: sourceID,
                                    generation: begin.generation
                                )
                                currentCheckpoint = addIdentityConflicts(currentCheckpoint, by: conflicts)
                                pendingObservations.append(observation)
                                currentCheckpoint = incrementCommitted(currentCheckpoint)
                            case let .unsupported(metadata):
                                try requireProvenFingerprint(metadata)
                                let (observation, conflicts) = try resolveClassifiedObservation(
                                    rootURL: rootURL,
                                    relativePath: relativePath,
                                    fileName: fileName,
                                    availability: .unsupported,
                                    metadata: metadata,
                                    batchPort: context.reconcileBatch,
                                    sourceID: sourceID,
                                    generation: begin.generation
                                )
                                currentCheckpoint = addIdentityConflicts(currentCheckpoint, by: conflicts)
                                pendingObservations.append(observation)
                                currentCheckpoint = incrementCommitted(currentCheckpoint, unsupported: true)
                            case let .unreadable(metadata):
                                try requireProvenFingerprint(metadata)
                                let (observation, conflicts) = try resolveClassifiedObservation(
                                    rootURL: rootURL,
                                    relativePath: relativePath,
                                    fileName: fileName,
                                    availability: .unreadable,
                                    metadata: metadata,
                                    batchPort: context.reconcileBatch,
                                    sourceID: sourceID,
                                    generation: begin.generation
                                )
                                currentCheckpoint = addIdentityConflicts(currentCheckpoint, by: conflicts)
                                pendingObservations.append(observation)
                                currentCheckpoint = incrementCommitted(currentCheckpoint, unreadable: true)
                            }
                        }
                    }
                }

                while !session.isFinished {
                    var entries: [(kind: FolderEnumerationEntryKind, probeIndex: Int?)] = []
                    var probes: [FolderReusableObservationProbe] = []
                    var candidateCount = 0
                    var reachedWorkBoundary = false
                    let candidateLimit = max(1, min(
                        FolderEnumerationConfig.productionDefault.assetBatchLimit,
                        enumerationConfig.assetBatchLimit - pendingObservations.count
                    ))
                    repeat {
                        // Recycle can take over between individual source reads.
                        let next: (FolderEnumerationEntryKind, FolderReusableObservationProbe?)?
                        if let interactiveIOGate {
                            next = try interactiveIOGate.withBackgroundWork(nextEntryWithProbe)
                        } else {
                            next = try nextEntryWithProbe()
                        }
                        guard let (entry, probe) = next else { break }
                        entries.append((entry, probe == nil ? nil : probes.count))
                        if let probe { probes.append(probe) }
                        if case .candidateFile = entry { candidateCount += 1 }
                        reachedWorkBoundary = session.needsBoundaryFlush
                    } while !session.isFinished && !reachedWorkBoundary && candidateCount < candidateLimit
                    guard !entries.isEmpty else { break }

                    let reusable = try context.reconcileBatch.lookupReusableObservations(sourceID: sourceID, probes: probes)
                    for entry in entries {
                        let observation = entry.probeIndex.flatMap { reusable[$0] }
                        if let interactiveIOGate, observation == nil, case .candidateFile = entry.kind {
                            try interactiveIOGate.withBackgroundWork {
                                try autoreleasepool { try processEntry(entry.kind, reusableObservation: observation) }
                            }
                        } else {
                            try autoreleasepool { try processEntry(entry.kind, reusableObservation: observation) }
                        }
                    }

                    if pendingObservations.count >= enumerationConfig.assetBatchLimit
                        || reachedWorkBoundary
                    {
                        let flushed = try flushBatch(
                            lease: lease,
                            sourceID: sourceID,
                            generation: begin.generation,
                            startedDirtyEpoch: begin.startedDirtyEpoch,
                            checkpoint: currentCheckpoint,
                            observations: &pendingObservations,
                            context: context
                        )
                        currentCheckpoint = flushed.checkpoint
                        if flushed.jobSnapshot.state != .running {
                            return
                        }
                        session.markBoundaryFlushed()
                    }
                }

                if session.directoryHadError {
                    throw FolderReconcileTraversalFailure.incomplete
                }

                guard case .valid = rootAccess.validateRootContinuity(at: rootURL) else {
                    throw FolderReconcileTraversalFailure.incomplete
                }

                let finalFlush = try flushBatch(
                    lease: lease,
                    sourceID: sourceID,
                    generation: begin.generation,
                    startedDirtyEpoch: begin.startedDirtyEpoch,
                    checkpoint: currentCheckpoint,
                    observations: &pendingObservations,
                    context: context
                )
                currentCheckpoint = finalFlush.checkpoint

                guard case .valid = rootAccess.validateRootContinuity(at: rootURL) else {
                    throw FolderReconcileTraversalFailure.incomplete
                }

                if finalFlush.jobSnapshot.state == .running {
                    let result = try context.reconcileBatch.completeGeneration(
                        FolderCompleteGenerationInput(
                            lease: lease,
                            sourceID: sourceID,
                            generation: begin.generation,
                            startedDirtyEpoch: begin.startedDirtyEpoch,
                            checkpoint: currentCheckpoint,
                            leaseDurationMs: context.leaseDurationMs
                        )
                    )
                    if let watcher, FolderIncrementalRoot(rootURL) == watcher.root {
                        incrementalTracker?.finishedFullScan(sourceID: sourceID, session: watcher, result: result)
                    }
                }
            }
        } catch FolderReconcileTraversalFailure.unsafeRelativePath {
            return try settleIncomplete(
                lease: lease,
                sourceID: sourceID,
                checkpoint: currentCheckpoint,
                code: FolderReconcileSafeErrorCode.unsafeRelativePath,
                context: context
            )
        } catch FolderReconcileHandlerError.authorizationRequired {
            return try settleIncomplete(
                lease: lease,
                sourceID: sourceID,
                checkpoint: currentCheckpoint,
                code: FolderReconcileSafeErrorCode.authorizationRequired,
                context: context
            )
        } catch FolderReconcileHandlerError.sourceUnavailable {
            return try settleIncomplete(
                lease: lease,
                sourceID: sourceID,
                checkpoint: currentCheckpoint,
                code: FolderReconcileSafeErrorCode.sourceUnavailable,
                context: context
            )
        } catch FolderReconcileTraversalFailure.incomplete {
            return try settleIncomplete(
                lease: lease,
                sourceID: sourceID,
                checkpoint: currentCheckpoint,
                code: FolderReconcileSafeErrorCode.enumerationIncomplete,
                context: context
            )
        }

        let finalProgress = max(persisted.progressCompleted, currentCheckpoint.candidateFiles)
        return JobHandlerExecutionResult(
            outcome: .completed,
            checkpoint: try makeJobCheckpoint(currentCheckpoint),
            progress: JobProgress(completed: finalProgress, total: nil),
            settledByHandler: true
        )
    }

    private func readIncrementalObservations(
        plan: FolderIncrementalReconcileTracker.Plan, rootURL: URL, classifier: FolderMediaClassifier,
        retryUnstable: (([String]) -> Bool)?,
        atWorkBoundary: () throws -> Bool
    ) throws -> (observations: [FolderReconcileAssetObservation], absentPaths: [String], unstablePaths: [String])? {
        let root = plan.session.root
        let workUnitLimit = 16
        let needsBoundaries = plan.paths.count > workUnitLimit
        func canContinue(at offset: Int) throws -> Bool {
            guard needsBoundaries, offset > 0, offset.isMultiple(of: workUnitLimit) else { return true }
            return try atWorkBoundary()
        }
        var observations: [FolderReconcileAssetObservation] = []
        var absentPaths: [String] = []
        var identities: [FolderIncrementalPathIdentity] = []
        for (offset, path) in plan.paths.enumerated() {
            guard try canContinue(at: offset) else { return nil }
            func read() -> (FolderReconcileAssetObservation?, FolderIncrementalPathIdentity)? {
                guard let name = RelativePathRules.fileName(from: path),
                      !ApprovedSourceMediaTypes.shouldSkipUnsupportedFileName(name),
                      let identity = FolderIncrementalPathIdentity(root: root, relativePath: path) else { return nil }
                guard identity.isPresent else { return (nil, identity) }
                let url = rootURL.appendingPathComponent(path)
                let availability: AssetAvailability
                let metadata: FolderMediaMetadata
                switch classifier.classify(fileURL: url, fileName: name) {
                case let .available(value): (availability, metadata) = (.available, value)
                case let .unsupported(value): (availability, metadata) = (.unsupported, value)
                case let .unreadable(value): (availability, metadata) = (.unreadable, value)
                case .ignored: return nil
                }
                guard metadata.hasProvenFingerprint, metadata.resourceID != nil else { return nil }
                return (makeObservation(relativePath: path, fileName: name, availability: availability, metadata: metadata), identity)
            }

            let result: (FolderReconcileAssetObservation?, FolderIncrementalPathIdentity)?
            if let interactiveIOGate {
                result = interactiveIOGate.withBackgroundWork { autoreleasepool(invoking: read) }
            } else {
                result = autoreleasepool(invoking: read)
            }
            guard let (observation, identity) = result else { return nil }
            if let observation {
                observations.append(observation)
            } else {
                absentPaths.append(path)
            }
            identities.append(identity)
        }
        guard FolderIncrementalRoot(rootURL) == root else { return nil }
        var unstablePaths: [String] = []
        for (offset, path) in plan.paths.enumerated() {
            guard try canContinue(at: plan.paths.count + offset) else { return nil }
            let matches = autoreleasepool {
                FolderIncrementalPathIdentity(root: root, relativePath: path) == identities[offset]
            }
            if !matches { unstablePaths.append(path) }
        }
        // A write can race the first read before its event is delivered.
        // Give small batches one more read with the same identity checks.
        if !needsBoundaries, retryUnstable?(unstablePaths) == true {
            return try readIncrementalObservations(plan: plan, rootURL: rootURL, classifier: classifier,
                                                  retryUnstable: nil, atWorkBoundary: atWorkBoundary)
        }
        return (observations, absentPaths, unstablePaths)
    }

    private func requireProvenFingerprint(_ metadata: FolderMediaMetadata) throws {
        guard metadata.hasProvenFingerprint else {
            throw FolderReconcileTraversalFailure.incomplete
        }
    }

    private func resolveClassifiedObservation(
        rootURL: URL,
        relativePath: String,
        fileName: String,
        availability: AssetAvailability,
        metadata: FolderMediaMetadata,
        batchPort: any FolderReconcileBatchPort,
        sourceID: UUID,
        generation: Int
    ) throws -> (FolderReconcileAssetObservation, Int) {
        let probe: FolderMovePathProbe
        var conflicts = 0

        guard let resourceID = metadata.resourceID else {
            return (makeObservation(
                relativePath: relativePath,
                fileName: fileName,
                availability: availability,
                metadata: metadata,
                movePathProbe: nil
            ), 0)
        }

        let candidates = try batchPort.lookupMoveCandidates(
            sourceID: sourceID,
            resourceID: resourceID,
            excludingGeneration: generation
        )

        if candidates.count > 1 {
            probe = .multipleCandidates
            conflicts = 1
        } else if let candidate = candidates.first {
            probe = probeOldPath(
                rootURL: rootURL,
                candidate: candidate,
                resourceID: resourceID
            )
            switch probe {
            case .oldPathSameResourceID, .oldPathProbeError, .multipleCandidates:
                conflicts = 1
            default:
                break
            }
        } else {
            probe = .noCandidate
        }

        return (makeObservation(
            relativePath: relativePath,
            fileName: fileName,
            availability: availability,
            metadata: metadata,
            movePathProbe: probe
        ), conflicts)
    }

    private func probeOldPath(
        rootURL: URL,
        candidate: FolderMoveCandidate,
        resourceID: Data
    ) -> FolderMovePathProbe {
        let binding = FolderMoveCandidateBinding(
            assetID: candidate.assetID,
            oldRelativePath: candidate.relativePath,
            resourceID: resourceID
        )
        let oldPathURL = rootURL.appendingPathComponent(candidate.relativePath)
        guard FileManager.default.fileExists(atPath: oldPathURL.path) else {
            return .reconnectCandidate(binding)
        }
        guard let oldResourceID = fileResourceReader.resourceIdentifier(for: oldPathURL) else {
            return .oldPathProbeError(binding: binding)
        }
        if oldResourceID == resourceID {
            return .oldPathSameResourceID(binding)
        }
        return .oldPathDifferentResourceID(binding)
    }

    private struct FlushBatchResult {
        let checkpoint: FolderReconcileCheckpointV1
        let jobSnapshot: JobRecordSnapshot
    }

    @discardableResult
    private func flushBatch(
        lease: JobLeaseToken,
        sourceID: UUID,
        generation: Int,
        startedDirtyEpoch: Int,
        checkpoint: FolderReconcileCheckpointV1,
        observations: inout [FolderReconcileAssetObservation],
        context: JobLeaseExecutionContext
    ) throws -> FlushBatchResult {
        let result = try context.reconcileBatch.commitAssetBatch(
            FolderAssetBatchInput(
                lease: lease,
                sourceID: sourceID,
                generation: generation,
                startedDirtyEpoch: startedDirtyEpoch,
                checkpoint: checkpoint,
                observations: observations,
                leaseDurationMs: context.leaseDurationMs,
                outcome: .continue
            )
        )
        observations.removeAll(keepingCapacity: true)
        return FlushBatchResult(
            checkpoint: addIdentityConflicts(checkpoint, by: result.identityConflictsAdded),
            jobSnapshot: result.jobSnapshot
        )
    }

    private func settleIncomplete(
        lease: JobLeaseToken,
        sourceID: UUID,
        checkpoint: FolderReconcileCheckpointV1,
        code: JobSafeErrorCode,
        context: JobLeaseExecutionContext
    ) throws -> JobHandlerExecutionResult {
        let outcome = FolderReconcileSafeErrorSettlement.outcome(for: code)
        _ = try context.reconcileBatch.stopIncomplete(
            FolderStopIncompleteInput(
                lease: lease,
                sourceID: sourceID,
                checkpoint: checkpoint,
                leaseDurationMs: context.leaseDurationMs,
                errorCode: code,
                outcome: outcome
            )
        )
        return JobHandlerExecutionResult(
            outcome: outcome,
            checkpoint: try? makeJobCheckpoint(checkpoint),
            progress: JobProgress(completed: checkpoint.candidateFiles, total: nil),
            settledByHandler: true
        )
    }

    private func makeObservation(
        relativePath: String,
        fileName: String,
        availability: AssetAvailability,
        metadata: FolderMediaMetadata,
        movePathProbe: FolderMovePathProbe? = nil
    ) -> FolderReconcileAssetObservation {
        FolderReconcileAssetObservation(
            relativePath: relativePath,
            fileName: fileName,
            mediaKind: metadata.mediaKind,
            mediaType: metadata.mediaType,
            durationMs: metadata.durationMs,
            width: metadata.width,
            height: metadata.height,
            mediaCreatedAtMs: metadata.mediaCreatedAtMs,
            location: metadata.location,
            videoMetadataVersion: metadata.videoMetadataVersion,
            videoTechnicalMetadata: metadata.videoTechnicalMetadata,
            availability: availability,
            sizeBytes: metadata.sizeBytes,
            modifiedAtNs: metadata.modifiedAtNs,
            resourceID: metadata.resourceID,
            movePathProbe: movePathProbe
        )
    }

    private func addIdentityConflicts(_ checkpoint: FolderReconcileCheckpointV1, by count: Int) -> FolderReconcileCheckpointV1 {
        FolderReconcileCheckpointV1(
            generation: checkpoint.generation,
            startedDirtyEpoch: checkpoint.startedDirtyEpoch,
            attempt: checkpoint.attempt,
            enumeratedEntries: checkpoint.enumeratedEntries,
            candidateFiles: checkpoint.candidateFiles,
            committedAssets: checkpoint.committedAssets,
            ignoredEntries: checkpoint.ignoredEntries,
            unsupportedAssets: checkpoint.unsupportedAssets,
            unreadableAssets: checkpoint.unreadableAssets,
            identityConflicts: checkpoint.identityConflicts + count
        )
    }

    private func incrementEnumerated(_ checkpoint: FolderReconcileCheckpointV1) -> FolderReconcileCheckpointV1 {
        FolderReconcileCheckpointV1(
            generation: checkpoint.generation,
            startedDirtyEpoch: checkpoint.startedDirtyEpoch,
            attempt: checkpoint.attempt,
            enumeratedEntries: checkpoint.enumeratedEntries + 1,
            candidateFiles: checkpoint.candidateFiles,
            committedAssets: checkpoint.committedAssets,
            ignoredEntries: checkpoint.ignoredEntries,
            unsupportedAssets: checkpoint.unsupportedAssets,
            unreadableAssets: checkpoint.unreadableAssets,
            identityConflicts: checkpoint.identityConflicts
        )
    }

    private func incrementIgnored(_ checkpoint: FolderReconcileCheckpointV1) -> FolderReconcileCheckpointV1 {
        FolderReconcileCheckpointV1(
            generation: checkpoint.generation,
            startedDirtyEpoch: checkpoint.startedDirtyEpoch,
            attempt: checkpoint.attempt,
            enumeratedEntries: checkpoint.enumeratedEntries,
            candidateFiles: checkpoint.candidateFiles,
            committedAssets: checkpoint.committedAssets,
            ignoredEntries: checkpoint.ignoredEntries + 1,
            unsupportedAssets: checkpoint.unsupportedAssets,
            unreadableAssets: checkpoint.unreadableAssets,
            identityConflicts: checkpoint.identityConflicts
        )
    }

    private func incrementCandidate(_ checkpoint: FolderReconcileCheckpointV1) -> FolderReconcileCheckpointV1 {
        FolderReconcileCheckpointV1(
            generation: checkpoint.generation,
            startedDirtyEpoch: checkpoint.startedDirtyEpoch,
            attempt: checkpoint.attempt,
            enumeratedEntries: checkpoint.enumeratedEntries,
            candidateFiles: checkpoint.candidateFiles + 1,
            committedAssets: checkpoint.committedAssets,
            ignoredEntries: checkpoint.ignoredEntries,
            unsupportedAssets: checkpoint.unsupportedAssets,
            unreadableAssets: checkpoint.unreadableAssets,
            identityConflicts: checkpoint.identityConflicts
        )
    }

    private func incrementCommitted(
        _ checkpoint: FolderReconcileCheckpointV1,
        unsupported: Bool = false,
        unreadable: Bool = false
    ) -> FolderReconcileCheckpointV1 {
        FolderReconcileCheckpointV1(
            generation: checkpoint.generation,
            startedDirtyEpoch: checkpoint.startedDirtyEpoch,
            attempt: checkpoint.attempt,
            enumeratedEntries: checkpoint.enumeratedEntries,
            candidateFiles: checkpoint.candidateFiles,
            committedAssets: checkpoint.committedAssets + 1,
            ignoredEntries: checkpoint.ignoredEntries,
            unsupportedAssets: checkpoint.unsupportedAssets + (unsupported ? 1 : 0),
            unreadableAssets: checkpoint.unreadableAssets + (unreadable ? 1 : 0),
            identityConflicts: checkpoint.identityConflicts
        )
    }

    private func failWithCode(
        lease: JobLeaseToken,
        sourceID: UUID,
        code: JobSafeErrorCode,
        persisted: PersistedJobContext,
        context: JobLeaseExecutionContext
    ) throws -> JobHandlerExecutionResult {
        let outcome = FolderReconcileSafeErrorSettlement.outcome(for: code)
        let checkpoint = persisted.scanGeneration.map { generation in
            FolderReconcileCheckpointV1(
                generation: generation,
                startedDirtyEpoch: persisted.startedDirtyEpoch ?? 0,
                attempt: lease.attempts
            )
        }
        _ = try context.reconcileBatch.stopIncomplete(
            FolderStopIncompleteInput(
                lease: lease,
                sourceID: sourceID,
                checkpoint: checkpoint,
                leaseDurationMs: context.leaseDurationMs,
                errorCode: code,
                outcome: outcome
            )
        )
        return JobHandlerExecutionResult(
            outcome: outcome,
            checkpoint: checkpoint.flatMap { try? makeJobCheckpoint($0) },
            progress: JobProgress(completed: persisted.progressCompleted, total: nil),
            settledByHandler: true
        )
    }

    private func makeJobCheckpoint(_ checkpoint: FolderReconcileCheckpointV1) throws -> JobCheckpoint {
        JobCheckpoint(version: 1, data: try FolderReconcileCheckpointCodec.encode(checkpoint))
    }

    private func resolvePersistedJob(
        lease: JobLeaseToken,
        context: JobLeaseExecutionContext
    ) throws -> PersistedJobContext {
        let job = try context.jobLookup.fetchJobContext(jobID: lease.jobID)
        return PersistedJobContext(
            sourceID: job.sourceID,
            scanGeneration: job.scanGeneration,
            startedDirtyEpoch: job.startedDirtyEpoch,
            progressCompleted: job.progressCompleted
        )
    }

    private func validSourceIDFromPayload(_ payload: Data) -> UUID {
        guard let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let sourceIDString = object["source_id"] as? String,
              let sourceID = UUID(uuidString: sourceIDString)
        else {
            return UUID()
        }
        return sourceID
    }
}

enum FolderFileResourceProbe {
    static func resourceIdentifier(at url: URL, reader: any FolderFileResourceReading = FoundationFolderFileResourceReader()) -> Data? {
        reader.resourceIdentifier(for: url)
    }
}

private enum FolderReconcileTraversalFailure: Error {
    case unsafeRelativePath
    case incomplete
}

private struct PersistedJobContext {
    let sourceID: UUID?
    let scanGeneration: Int?
    let startedDirtyEpoch: Int?
    let progressCompleted: Int
}
