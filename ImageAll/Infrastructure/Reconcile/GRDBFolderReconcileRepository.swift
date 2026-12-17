import Foundation
import GRDB

struct GRDBFolderReconcileRepository: FolderReconcileBatchPort, Sendable {
    let queue: GRDBJobQueue

    func fetchJobContext(jobID: UUID) throws -> FolderReconcileJobContext {
        let snapshot = try queue.fetchJob(id: jobID)
        return FolderReconcileJobContext(
            jobID: snapshot.id,
            kind: snapshot.kind,
            payloadVersion: snapshot.payloadVersion,
            sourceID: snapshot.sourceID,
            scanGeneration: snapshot.scanGeneration,
            startedDirtyEpoch: snapshot.startedDirtyEpoch,
            progressCompleted: snapshot.progress.completed
        )
    }

    func lookupReusableObservation(
        sourceID: UUID,
        relativePath: String,
        fileName: String,
        sizeBytes: Int64,
        modifiedAtNs: Int64,
        resourceID: Data?
    ) throws -> FolderReconcileAssetObservation? {
        try lookupReusableObservations(sourceID: sourceID, probes: [FolderReusableObservationProbe(
            relativePath: relativePath, fileName: fileName, sizeBytes: sizeBytes,
            modifiedAtNs: modifiedAtNs, resourceID: resourceID
        )])[0]
    }

    func lookupReusableObservations(
        sourceID: UUID, probes: [FolderReusableObservationProbe]
    ) throws -> [Int: FolderReconcileAssetObservation] {
        guard !probes.isEmpty else { return [:] }
        let tuples = probes.indices.map { "(\($0), ?, ?, ?)" }.joined(separator: ", ")
        var arguments: StatementArguments = []
        for item in probes {
            arguments += [item.relativePath, item.sizeBytes, item.modifiedAtNs]
        }
        arguments += [sourceID.uuidString.lowercased()]

        return try queue.database.pool.read { db in
            let rows = try Row.fetchCursor(
                db,
                sql: """
                WITH probe(ordinal, path, bytes, modified_at) AS (VALUES \(tuples))
                SELECT p.ordinal, a.media_kind, a.media_type, a.duration_ms, a.width, a.height,
                       a.media_created_at_ms, a.availability, a.video_metadata_version, a.video_technical_metadata_json,
                       location.asset_id AS location_observation_asset_id,
                       location.latitude, location.longitude
                FROM probe p
                JOIN asset a ON a.source_id = ? AND a.relative_path = p.path
                JOIN file_fingerprint f ON f.asset_id = a.id
                LEFT JOIN asset_location AS location ON location.asset_id = a.id
                WHERE a.locator_kind = 'file'
                    AND a.locator_state = 'current'
                    AND a.availability IN ('available', 'unsupported', 'unreadable')
                    AND f.size_bytes = p.bytes
                    AND f.modified_at_ns = p.modified_at
                    AND NOT EXISTS (
                        SELECT 1
                        FROM recycle_entry r
                        WHERE r.asset_id = a.id
                          AND r.state IN ('pending', 'recycled', 'restoring', 'purging')
                    )
                """,
                arguments: arguments
            )
            var observations: [Int: FolderReconcileAssetObservation] = [:]
            while let row = try rows.next() {
                let index: Int = row["ordinal"]
                observations[index] = reusableObservation(from: row, probe: probes[index])
            }
            return observations
        }
    }

    private func reusableObservation(from row: Row, probe: FolderReusableObservationProbe) -> FolderReconcileAssetObservation? {
        guard let mediaKind = MediaKind(rawValue: row["media_kind"]),
              let availability = AssetAvailability(rawValue: row["availability"])
        else { return nil }
        let videoMetadataVersion: Int = row["video_metadata_version"]
        if mediaKind == .video, videoMetadataVersion < AVFoundationFolderVideoMetadataReader.policyVersion {
            return nil
        }
        let mediaType: String = row["media_type"]
        if availability != .available,
           ApprovedSourceMediaTypes.isVectorDocumentMediaType(mediaType) {
            // A newly supported vector decoder must get a chance to
            // replace legacy unsupported/unreadable catalog rows even
            // when the source file fingerprint has not changed.
            return nil
        }
        let locationObservationAssetID: String? = row["location_observation_asset_id"]
        if mediaKind == .image, locationObservationAssetID == nil {
            // v031 intentionally leaves existing assets without a row so
            // the first later reconcile re-reads metadata exactly once.
            return nil
        }
        let latitude: Double? = row["latitude"]
        let longitude: Double? = row["longitude"]
        let location: AssetLocationCoordinate?
        if let latitude, let longitude {
            let candidate = AssetLocationCoordinate(latitude: latitude, longitude: longitude)
            location = candidate.isValid ? candidate : nil
        } else {
            location = nil
        }

        return FolderReconcileAssetObservation(
            relativePath: probe.relativePath,
            fileName: probe.fileName,
            mediaKind: mediaKind,
            mediaType: mediaType,
            durationMs: row["duration_ms"],
            width: row["width"],
            height: row["height"],
            mediaCreatedAtMs: row["media_created_at_ms"],
            location: location,
            videoMetadataVersion: videoMetadataVersion,
            videoTechnicalMetadata: VideoTechnicalMetadata.decode(row["video_technical_metadata_json"]),
            availability: availability,
            sizeBytes: probe.sizeBytes,
            modifiedAtNs: probe.modifiedAtNs,
            resourceID: probe.resourceID,
            movePathProbe: nil
        )
    }

    func lookupMoveCandidates(
        sourceID: UUID,
        resourceID: Data,
        excludingGeneration: Int
    ) throws -> [FolderMoveCandidate] {
        try queue.database.pool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT a.id, a.relative_path, f.size_bytes, f.modified_at_ns, f.resource_id
                FROM asset a
                JOIN file_fingerprint f ON f.asset_id = a.id
                WHERE a.source_id = ?
                    AND a.locator_kind = 'file'
                    AND a.locator_state = 'current'
                    AND f.resource_id = ?
                    AND (a.last_seen_generation IS NULL OR a.last_seen_generation < ?)
                """,
                arguments: [
                    sourceID.uuidString.lowercased(),
                    resourceID,
                    excludingGeneration,
                ]
            )
            return rows.map { row in
                FolderMoveCandidate(
                    assetID: UUID(uuidString: row["id"])!,
                    relativePath: row["relative_path"],
                    sizeBytes: row["size_bytes"] ?? 0,
                    modifiedAtNs: row["modified_at_ns"] ?? 0,
                    resourceID: row["resource_id"]
                )
            }
        }
    }

    func beginGeneration(_ input: FolderBeginGenerationInput) throws -> FolderBeginGenerationResult {
        try queue.runLeaseProtectedTransaction(lease: input.lease) { db in
            let jobRow = try requireRunningJob(db: db, lease: input.lease)
            try validateJobKindAndVersion(jobRow: jobRow)
            try validateJobSourceConsistency(jobRow: jobRow, sourceID: input.sourceID)
            try validatePayloadInTransaction(
                payloadVersion: input.payloadVersion,
                payload: input.payload,
                jobSourceID: input.sourceID
            )

            let sourceRow = try requireActiveFolderSource(db: db, sourceID: input.sourceID)

            let existingGeneration: Int? = jobRow["scan_generation"]
            let existingEpoch: Int? = jobRow["started_dirty_epoch"]

            let generation: Int
            let startedEpoch: Int

            if let existingGeneration, let existingEpoch {
                let sourceGeneration: Int = sourceRow["scan_generation"]
                guard existingGeneration == sourceGeneration else {
                    throw FolderReconcileRepositoryError.checkpointInvalid
                }
                generation = existingGeneration
                startedEpoch = existingEpoch
            } else if existingGeneration != nil || existingEpoch != nil {
                throw FolderReconcileRepositoryError.checkpointInvalid
            } else {
                let currentGeneration: Int = sourceRow["scan_generation"]
                generation = currentGeneration + 1
                startedEpoch = sourceRow["dirty_epoch"]

                try db.execute(
                    sql: "UPDATE source SET scan_generation = ?, updated_at_ms = ? WHERE id = ?",
                    arguments: [generation, queue.clock.nowMs, input.sourceID.uuidString.lowercased()]
                )
            }

            let checkpoint = FolderReconcileCheckpointV1(
                generation: generation,
                startedDirtyEpoch: startedEpoch,
                attempt: input.lease.attempts
            )

            let checkpointData = try FolderReconcileCheckpointCodec.encode(checkpoint)
            try db.execute(
                sql: """
                UPDATE job SET
                    scan_generation = ?,
                    started_dirty_epoch = ?,
                    checkpoint_version = 1,
                    checkpoint = ?,
                    updated_at_ms = ?
                WHERE id = ? AND state = 'running'
                    AND lease_owner = ? AND attempts = ?
                """,
                arguments: [
                    generation,
                    startedEpoch,
                    checkpointData,
                    queue.clock.nowMs,
                    input.lease.jobID.uuidString.lowercased(),
                    input.lease.leaseOwner,
                    input.lease.attempts,
                ]
            )

            return FolderBeginGenerationResult(
                generation: generation,
                startedDirtyEpoch: startedEpoch,
                checkpoint: checkpoint
            )
        }
    }

    func commitAssetBatch(_ input: FolderAssetBatchInput) throws -> FolderBatchCommitResult {
        var identityConflictsAdded = 0
        let progress = try monotonicProgress(for: input)
        let snapshot = try queue.commitLeaseProtectedBatch(
            input: SafeBatchCommitInput(
                lease: input.lease,
                outcome: input.outcome,
                checkpoint: try makeJobCheckpoint(input.checkpoint),
                progress: progress,
                leaseDurationMs: input.leaseDurationMs
            )
        ) { db in
            try validateBatchInput(db: db, input: input)
            guard input.observations.count <= FolderEnumerationConfig.productionDefault.assetBatchLimit else {
                throw FolderReconcileRepositoryError.batchLimitExceeded
            }
            let unchangedPaths = try markUnchangedObservationsSeen(db: db, input: input)
            for observation in input.observations {
                guard !unchangedPaths.contains(Data(observation.relativePath.utf8)) else { continue }
                let added = try upsertAssetObservation(
                    db: db,
                    sourceID: input.sourceID,
                    generation: input.generation,
                    observation: observation,
                    nowMs: queue.clock.nowMs
                )
                identityConflictsAdded += added
            }
        }
        return FolderBatchCommitResult(
            jobSnapshot: snapshot,
            checkpoint: input.checkpoint,
            identityConflictsAdded: identityConflictsAdded
        )
    }

    private func markUnchangedObservationsSeen(
        db: Database, input: FolderAssetBatchInput
    ) throws -> Set<Data> {
        let observations = input.observations
        guard !observations.isEmpty,
              observations.allSatisfy({ $0.movePathProbe == nil }),
              Set(observations.map { Data($0.relativePath.utf8) }).count == observations.count
        else { return [] }

        // Keep move probes in their original order. The rows below can only
        // retain a same-path identity, with all other catalog facts untouched.
        let tuples = Array(repeating: "(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)", count: observations.count)
        var arguments: StatementArguments = []
        for observation in observations {
            arguments += [
                observation.relativePath, observation.fileName, observation.mediaKind.rawValue,
                observation.mediaType, observation.mediaKind == .video ? observation.videoMetadataVersion : 0,
                observation.mediaKind == .video ? observation.videoTechnicalMetadata?.encodedJSON : nil,
                observation.durationMs, observation.width, observation.height, observation.mediaCreatedAtMs,
                observation.availability.rawValue, observation.sizeBytes, observation.modifiedAtNs,
                observation.resourceID,
            ]
        }
        arguments += [input.generation, queue.clock.nowMs, input.sourceID.uuidString.lowercased()]
        let paths = try String.fetchAll(
            db,
            sql: """
            WITH observed(
                path, name, kind, type, video_version, video_json, duration, width, height, media_created_at,
                availability, bytes, modified_at, resource
            ) AS (VALUES \(tuples.joined(separator: ", ")))
            UPDATE asset SET last_seen_generation = ?, record_updated_at_ms = ?
            WHERE rowid IN (
                SELECT a.rowid FROM observed o
                JOIN asset a ON a.source_id = ? AND a.relative_path = o.path
                JOIN file_fingerprint f ON f.asset_id = a.id
                WHERE a.locator_kind = 'file' AND a.locator_state = 'current'
                  AND a.availability IN ('available', 'unsupported', 'unreadable')
                  AND a.availability = o.availability
                  AND a.file_name = o.name AND a.media_kind = o.kind AND a.media_type = o.type
                  AND a.video_metadata_version = o.video_version AND a.video_technical_metadata_json IS o.video_json
                  AND a.duration_ms IS o.duration AND a.width IS o.width AND a.height IS o.height
                  AND a.media_created_at_ms IS o.media_created_at
                  AND a.file_modified_at_ms IS (o.modified_at / 1000000)
                  AND f.size_bytes = o.bytes AND f.modified_at_ns = o.modified_at AND f.resource_id IS o.resource
                  AND NOT EXISTS (
                      SELECT 1 FROM recycle_entry r WHERE r.asset_id = a.id
                        AND r.state IN ('pending', 'recycled', 'restoring', 'purging')
                  )
            )
            RETURNING relative_path
            """,
            arguments: arguments
        )
        return Set(paths.map { Data($0.utf8) })
    }

    func completeGeneration(_ input: FolderCompleteGenerationInput) throws -> FolderCompleteGenerationResult {
        var successor: (jobID: UUID, dirtyEpoch: Int)?
        let nowMs = queue.clock.nowMs
        let jobCheckpoint = try makeJobCheckpoint(input.checkpoint)

        let snapshot = try queue.runLeaseProtectedTransaction(lease: input.lease) { db in
            let jobRow = try requireRunningJob(db: db, lease: input.lease)
            try validateCompleteInput(jobRow: jobRow, input: input)
            let persistedSnapshot = try JobPersistenceMapping.snapshot(from: jobRow)
            let control = persistedSnapshot.controlRequest
            let source = control == .none ? try requireActiveFolderSource(db: db, sourceID: input.sourceID) : nil
            var dirtyEpoch: Int? = source.map { $0["dirty_epoch"] }

            if let source, let incremental = input.incremental {
                try applyIncrementalCompletion(db: db, source: source, input: input, incremental: incremental, nowMs: nowMs)
                if incremental.hasUnprocessedStartedPaths, dirtyEpoch == input.startedDirtyEpoch {
                    // The source still needs work even if no new event arrived
                    // during this generation. Keep the started epoch immutable.
                    guard input.startedDirtyEpoch < Int.max else {
                        throw FolderReconcileRepositoryError.incrementalUnavailable
                    }
                    let nextEpoch = input.startedDirtyEpoch + 1
                    try db.execute(
                        sql: "UPDATE source SET dirty_epoch = ?, updated_at_ms = ? WHERE id = ?",
                        arguments: [nextEpoch, nowMs, input.sourceID.uuidString.lowercased()]
                    )
                    dirtyEpoch = nextEpoch
                }
            } else if source != nil {
                try db.execute(
                    sql: """
                    UPDATE asset SET
                        availability = 'missing',
                        record_updated_at_ms = ?
                    WHERE source_id = ?
                        AND locator_kind = 'file'
                        AND locator_state = 'current'
                        AND availability != 'recycled'
                        AND (last_seen_generation IS NULL OR last_seen_generation < ?)
                        AND NOT EXISTS (
                            SELECT 1
                            FROM recycle_entry
                            WHERE recycle_entry.asset_id = asset.id
                              AND recycle_entry.state IN (
                                  'pending', 'recycled', 'restoring', 'purging'
                              )
                        )
                    """,
                    arguments: [
                        nowMs,
                        input.sourceID.uuidString.lowercased(),
                        input.generation,
                    ]
                )
                try SourceFolderIndex.rebuild(in: db, sourceID: input.sourceID)
            }

            let terminalState: JobState
            switch control {
            case .pause:
                terminalState = .paused
            case .cancel:
                terminalState = .cancelled
            case .none:
                terminalState = .completed
            }

            try db.execute(
                sql: """
                UPDATE job SET
                    state = ?,
                    not_before_ms = ?,
                    checkpoint_version = ?,
                    checkpoint = ?,
                    progress_completed = ?,
                    progress_total = NULL,
                    last_error_code = NULL,
                    last_error_message = NULL,
                    lease_owner = NULL,
                    lease_expires_at_ms = NULL,
                    control_request = 'none',
                    updated_at_ms = ?
                WHERE id = ? AND state = 'running'
                    AND lease_owner = ? AND attempts = ?
                """,
                arguments: [
                    terminalState.rawValue,
                    persistedSnapshot.notBeforeMs,
                    jobCheckpoint.version,
                    jobCheckpoint.data,
                    max(persistedSnapshot.progress.completed, input.checkpoint.candidateFiles),
                    nowMs,
                    input.lease.jobID.uuidString.lowercased(),
                    input.lease.leaseOwner,
                    input.lease.attempts,
                ]
            )
            guard db.changesCount == 1 else {
                throw JobQueueError.staleLease(input.lease.jobID)
            }

            if let dirtyEpoch, dirtyEpoch != input.startedDirtyEpoch {
                let command = try FolderReconcileJobFactory.makeEnqueueCommand(
                    jobID: UUID(),
                    sourceID: input.sourceID,
                    notBeforeMs: nowMs
                )
                try JobInsertInTransaction.insertPendingJob(db, command: command, nowMs: nowMs)
                successor = (command.id, dirtyEpoch)
            }

            guard let updated = try JobRowReader.fetchSnapshot(db, jobID: input.lease.jobID) else {
                throw JobQueueError.jobNotFound(input.lease.jobID)
            }
            return updated
        }

        return FolderCompleteGenerationResult(
            jobSnapshot: snapshot,
            checkpoint: input.checkpoint,
            successorJobID: successor?.jobID,
            successorDirtyEpoch: successor?.dirtyEpoch
        )
    }

    private func applyIncrementalCompletion(
        db: Database, source: Row, input: FolderCompleteGenerationInput,
        incremental: FolderCompleteGenerationInput.Incremental, nowMs: Int64
    ) throws {
        let bookmark: Data? = source["bookmark"]
        let generation: Int = source["scan_generation"]
        let dirtyEpoch: Int = source["dirty_epoch"]
        let observations = incremental.observations
        let absentPaths = incremental.absentPaths
        let observationCount = observations.count
        let pathCount = observationCount + absentPaths.count
        let expectedDirtyEpoch = incremental.knownCurrentDirtyEpoch ?? input.startedDirtyEpoch
        guard input.lease.attempts == 1, bookmark == incremental.bookmark,
              generation == input.generation, dirtyEpoch == expectedDirtyEpoch,
              expectedDirtyEpoch >= input.startedDirtyEpoch,
              pathCount <= FolderIncrementalReconcileTracker.pathLimit,
              pathCount > 0 || expectedDirtyEpoch > input.startedDirtyEpoch,
              input.checkpoint.committedAssets == observationCount,
              input.checkpoint.candidateFiles == observationCount,
              input.checkpoint.enumeratedEntries == pathCount,
              Set(observations.map { Data($0.relativePath.utf8) } + absentPaths.map { Data($0.utf8) }).count == pathCount
        else { throw FolderReconcileRepositoryError.incrementalUnavailable }

        try withObservationCacheBudget(db, observationCount: pathCount) {
            let indexedStates: Set<String> = ["available", "unsupported", "unreadable"]
            let statements = observationCount > 1 ? ObservationWriteStatements(db: db) : nil
            var addedPaths: [String] = []
            var removedPaths: [String] = []
            for observation in observations {
                try validateObservation(observation)
                guard indexedStates.contains(observation.availability.rawValue),
                      let resourceID = observation.resourceID
                else { throw FolderReconcileRepositoryError.incrementalUnavailable }

                if let existing = try fetchCurrentAsset(
                    db: db, sourceID: input.sourceID, relativePath: observation.relativePath, statements: statements
                ) {
                    guard indexedStates.contains(existing.availability),
                          existing.resourceID == resourceID,
                          let lastSeen = existing.lastSeenGeneration, lastSeen < generation,
                          existing.contentRevision < Int.max,
                          case .retain = resolveSamePathIdentity(existing: existing, observation: observation)
                    else { throw FolderReconcileRepositoryError.incrementalUnavailable }

                    try updateRetainedAsset(
                        db: db, assetID: existing.assetID, observation: observation, generation: generation,
                        contentRevision: existing.contentRevision + 1,
                        refreshLocation: fingerprintChanged(existing: existing, observation: observation),
                        nowMs: nowMs, invalidateDigest: true,
                        updateFileName: existing.fileName?.utf8.elementsEqual(observation.fileName.utf8) != true,
                        statements: statements
                    )
                } else {
                    try insertExactNewAsset(
                        db: db, sourceID: input.sourceID, observation: observation, resourceID: resourceID,
                        generation: generation, nowMs: nowMs
                    )
                    addedPaths.append(observation.relativePath)
                }
            }

            let sourceID = input.sourceID.uuidString.lowercased()
            for path in absentPaths {
                guard case .success = RelativePathRules.validate(path) else {
                    throw FolderReconcileRepositoryError.incrementalUnavailable
                }
                if try markExactMissingAsset(db: db, sourceID: sourceID, path: path, nowMs: nowMs) {
                    removedPaths.append(path)
                }
            }
            try SourceFolderIndex.applyFileChanges(
                in: db, sourceID: sourceID, addedPaths: addedPaths, removedPaths: removedPaths
            )
        }
    }

    private func insertExactNewAsset(
        db: Database, sourceID: UUID, observation: FolderReconcileAssetObservation,
        resourceID: Data, generation: Int, nowMs: Int64
    ) throws {
        let sourceKey = sourceID.uuidString.lowercased()
        // The same physical file under another current path could be a move.
        // Leave identity resolution to the existing whole-source traversal.
        guard try Bool.fetchOne(db, sql: """
            SELECT EXISTS (
                SELECT 1 FROM file_fingerprint f
                JOIN asset a ON a.id = f.asset_id
                WHERE f.resource_id = ? AND a.source_id = ?
                  AND a.locator_kind = 'file' AND a.locator_state = 'current'
            )
            """, arguments: [resourceID, sourceKey]) == false
        else { throw FolderReconcileRepositoryError.incrementalUnavailable }

        try insertNewAsset(db: db, sourceID: sourceKey, observation: observation,
                           generation: generation, nowMs: nowMs)
    }

    private func markExactMissingAsset(
        db: Database, sourceID: String, path: String, nowMs: Int64
    ) throws -> Bool {
        // Match the whole-source missing update, restricted to the verified path.
        try db.execute(
            sql: """
            UPDATE asset SET availability = 'missing', record_updated_at_ms = ?
            WHERE source_id = ? AND relative_path = ?
              AND locator_kind = 'file' AND locator_state = 'current'
              AND availability NOT IN ('recycled', 'missing')
              AND NOT EXISTS (
                  SELECT 1 FROM recycle_entry r
                  WHERE r.asset_id = asset.id
                    AND r.state IN ('pending', 'recycled', 'restoring', 'purging')
              )
            """,
            arguments: [nowMs, sourceID, path]
        )
        return db.changesCount > 0
    }

    private func withObservationCacheBudget(
        _ db: Database,
        observationCount: Int,
        write: () throws -> Void
    ) throws {
        // A large observation write can make a warm connection's cache non-reclaimable.
        // Scope the smaller budget to that write, on the serialized writer connection.
        let limitKiB = 4_096
        guard observationCount >= FolderEnumerationConfig.productionDefault.workUnitLimit,
              let original = try Int.fetchOne(db, sql: "PRAGMA main.cache_size")
        else {
            try write()
            return
        }

        let exceedsLimit: Bool
        if original > 0, let pageSize = try Int.fetchOne(db, sql: "PRAGMA main.page_size"), pageSize > 0 {
            exceedsLimit = original > limitKiB * 1_024 / pageSize
        } else {
            exceedsLimit = original < -limitKiB
        }
        guard exceedsLimit else {
            try write()
            return
        }

        try db.execute(sql: "PRAGMA main.cache_size = -\(limitKiB)")
        let result = Result { try write() }
        try db.execute(sql: "PRAGMA main.cache_size = \(original)")
        try result.get()
    }

    func stopIncomplete(_ input: FolderStopIncompleteInput) throws -> FolderBatchCommitResult {
        let progress: JobProgress
        if let checkpoint = input.checkpoint {
            progress = try monotonicProgress(lease: input.lease, checkpoint: checkpoint)
        } else {
            let persisted = try queue.fetchJob(id: input.lease.jobID)
            progress = JobProgress(completed: persisted.progress.completed, total: nil)
        }

        let jobCheckpoint: JobCheckpoint?
        if let checkpoint = input.checkpoint {
            jobCheckpoint = try makeJobCheckpoint(checkpoint)
        } else {
            jobCheckpoint = nil
        }

        let snapshot = try queue.commitLeaseProtectedBatch(
            input: SafeBatchCommitInput(
                lease: input.lease,
                outcome: input.outcome,
                checkpoint: jobCheckpoint,
                progress: progress,
                leaseDurationMs: input.leaseDurationMs
            )
        ) { db in
            try validateStopInput(db: db, input: input)
        }
        return FolderBatchCommitResult(
            jobSnapshot: snapshot,
            checkpoint: input.checkpoint,
            identityConflictsAdded: 0
        )
    }

    private func monotonicProgress(for input: FolderAssetBatchInput) throws -> JobProgress {
        try monotonicProgress(lease: input.lease, checkpoint: input.checkpoint)
    }

    private func monotonicProgress(
        lease: JobLeaseToken,
        checkpoint: FolderReconcileCheckpointV1
    ) throws -> JobProgress {
        let persisted = try queue.fetchJob(id: lease.jobID)
        let completed = max(persisted.progress.completed, checkpoint.candidateFiles)
        return JobProgress(completed: completed, total: nil)
    }

    private func validateJobKindAndVersion(jobRow: Row) throws {
        let kind: String = jobRow["kind"]
        let payloadVersion: Int = jobRow["payload_version"]
        guard kind == FolderReconcileJobFactory.kind else {
            throw FolderReconcileRepositoryError.invalidJobKind
        }
        guard payloadVersion == FolderReconcileJobFactory.payloadVersion else {
            throw FolderReconcileRepositoryError.invalidPayloadVersion
        }
    }

    private func validateJobSourceConsistency(jobRow: Row, sourceID: UUID) throws {
        guard let jobSourceIDString: String = jobRow["source_id"],
              let jobSourceID = UUID(uuidString: jobSourceIDString),
              jobSourceID == sourceID
        else {
            throw FolderReconcileRepositoryError.sourceMismatch
        }
    }

    private func validateBatchInput(db: Database, input: FolderAssetBatchInput) throws {
        guard input.outcome == .continue else {
            throw FolderReconcileRepositoryError.invalidBatchOutcome
        }
        let jobRow = try requireRunningJob(db: db, lease: input.lease)
        try validateJobKindAndVersion(jobRow: jobRow)
        try validateJobSourceConsistency(jobRow: jobRow, sourceID: input.sourceID)
        try requireActiveFolderSource(db: db, sourceID: input.sourceID)
        try validateGenerationConsistency(
            jobRow: jobRow,
            generation: input.generation,
            startedDirtyEpoch: input.startedDirtyEpoch,
            attempt: input.lease.attempts,
            checkpoint: input.checkpoint
        )
        try validateCheckpointValueDomain(input.checkpoint)
        for observation in input.observations {
            try validateObservation(observation)
        }
    }

    private func validateCompleteInput(jobRow: Row, input: FolderCompleteGenerationInput) throws {
        try validateJobKindAndVersion(jobRow: jobRow)
        try validateJobSourceConsistency(jobRow: jobRow, sourceID: input.sourceID)
        try validateGenerationConsistency(
            jobRow: jobRow,
            generation: input.generation,
            startedDirtyEpoch: input.startedDirtyEpoch,
            attempt: input.lease.attempts,
            checkpoint: input.checkpoint
        )
        try validateCheckpointValueDomain(input.checkpoint)

    }

    private func validateStopInput(db: Database, input: FolderStopIncompleteInput) throws {
        let jobRow = try requireRunningJob(db: db, lease: input.lease)
        try validateJobKindAndVersion(jobRow: jobRow)
        try validateJobSourceConsistency(jobRow: jobRow, sourceID: input.sourceID)

        guard isAllowedFolderStopCode(input.errorCode) else {
            throw FolderReconcileRepositoryError.invalidStopCode
        }
        guard input.outcome == FolderReconcileSafeErrorSettlement.outcome(for: input.errorCode) else {
            throw FolderReconcileRepositoryError.invalidStopSettlement
        }

        let jobGeneration: Int? = jobRow["scan_generation"]
        let jobEpoch: Int? = jobRow["started_dirty_epoch"]

        if let checkpoint = input.checkpoint {
            guard let jobGeneration, let jobEpoch else {
                throw FolderReconcileRepositoryError.checkpointInvalid
            }
            try validateGenerationConsistency(
                jobRow: jobRow,
                generation: checkpoint.generation,
                startedDirtyEpoch: checkpoint.startedDirtyEpoch,
                attempt: input.lease.attempts,
                checkpoint: checkpoint
            )
            try validateCheckpointValueDomain(checkpoint)
        } else {
            guard jobGeneration == nil, jobEpoch == nil else {
                throw FolderReconcileRepositoryError.checkpointInvalid
            }
        }
    }

    private func validatePayloadInTransaction(
        payloadVersion: Int,
        payload: Data,
        jobSourceID: UUID
    ) throws {
        switch FolderReconcilePayloadValidation.validate(
            payloadVersion: payloadVersion,
            payload: payload,
            jobSourceID: jobSourceID
        ) {
        case .success:
            break
        case let .failure(.invalid(code)):
            throw FolderReconcileRepositoryError.payloadInvalid(code)
        }
    }

    private func validateCheckpointValueDomain(_ checkpoint: FolderReconcileCheckpointV1) throws {
        guard checkpoint.enumeratedEntries >= 0,
              checkpoint.candidateFiles >= 0,
              checkpoint.committedAssets >= 0,
              checkpoint.ignoredEntries >= 0,
              checkpoint.unsupportedAssets >= 0,
              checkpoint.unreadableAssets >= 0,
              checkpoint.identityConflicts >= 0,
              checkpoint.generation > 0,
              checkpoint.startedDirtyEpoch >= 0,
              checkpoint.attempt > 0
        else {
            throw FolderReconcileRepositoryError.checkpointInvalid
        }
    }

    private func isAllowedFolderStopCode(_ code: JobSafeErrorCode) -> Bool {
        switch code {
        case .folderPayloadInvalid, .folderCheckpointInvalid, .folderAuthorizationRequired,
             .folderSourceUnavailable, .folderEnumerationIncomplete, .folderUnsafeRelativePath:
            return true
        default:
            return false
        }
    }

    private func validateGenerationConsistency(
        jobRow: Row,
        generation: Int,
        startedDirtyEpoch: Int,
        attempt: Int,
        checkpoint: FolderReconcileCheckpointV1
    ) throws {
        let jobGeneration: Int? = jobRow["scan_generation"]
        let jobEpoch: Int? = jobRow["started_dirty_epoch"]
        guard jobGeneration == generation,
              jobEpoch == startedDirtyEpoch,
              checkpoint.generation == generation,
              checkpoint.startedDirtyEpoch == startedDirtyEpoch,
              checkpoint.attempt == attempt
        else {
            throw FolderReconcileRepositoryError.checkpointInvalid
        }
    }

    private func validateObservation(_ observation: FolderReconcileAssetObservation) throws {
        switch RelativePathRules.validate(observation.relativePath) {
        case .success:
            break
        case .failure:
            throw FolderReconcileRepositoryError.unsafeRelativePath
        }
        guard let fileName = RelativePathRules.fileName(from: observation.relativePath),
              fileName == observation.fileName
        else {
            throw FolderReconcileRepositoryError.invalidObservation
        }
        guard observation.sizeBytes != nil, observation.modifiedAtNs != nil else {
            throw FolderReconcileRepositoryError.invalidObservation
        }
        switch observation.mediaKind {
        case .image:
            guard observation.durationMs == nil else {
                throw FolderReconcileRepositoryError.invalidObservation
            }
        case .video:
            guard let durationMs = observation.durationMs, durationMs > 0 else {
                if observation.availability == .available {
                    throw FolderReconcileRepositoryError.invalidObservation
                }
                return
            }
        }
    }

    @discardableResult
    private func upsertAssetObservation(
        db: Database,
        sourceID: UUID,
        generation: Int,
        observation: FolderReconcileAssetObservation,
        nowMs: Int64
    ) throws -> Int {
        let sourceIDString = sourceID.uuidString.lowercased()

        if let existing = try fetchCurrentAsset(db: db, sourceID: sourceID, relativePath: observation.relativePath) {
            return try applySamePathUpdate(
                db: db,
                existing: existing,
                observation: observation,
                generation: generation,
                nowMs: nowMs
            )
        }

        if let relocateAssetID = try resolveMoveReconnectInTransaction(
            db: db,
            sourceID: sourceID,
            generation: generation,
            observation: observation
        ) {
            try relocateAsset(
                db: db,
                sourceID: sourceID,
                assetID: relocateAssetID,
                observation: observation,
                generation: generation,
                nowMs: nowMs
            )
            return 0
        }

        if let probe = observation.movePathProbe, probeIndicatesConflict(probe) {
            try insertNewAsset(
                db: db,
                sourceID: sourceIDString,
                observation: observation,
                generation: generation,
                nowMs: nowMs
            )
            return 1
        }

        try insertNewAsset(
            db: db,
            sourceID: sourceIDString,
            observation: observation,
            generation: generation,
            nowMs: nowMs
        )
        return 0
    }

    @discardableResult
    private func applySamePathUpdate(
        db: Database,
        existing: ExistingAssetRecord,
        observation: FolderReconcileAssetObservation,
        generation: Int,
        nowMs: Int64
    ) throws -> Int {
        switch resolveSamePathIdentity(existing: existing, observation: observation) {
        case .preserveRecycled:
            try db.execute(
                sql: """
                UPDATE asset SET
                    last_seen_generation = ?,
                    record_updated_at_ms = ?
                WHERE id = ?
                """,
                arguments: [
                    generation,
                    nowMs,
                    existing.assetID.uuidString.lowercased(),
                ]
            )
            return 0
        case let .retain(revision):
            try updateRetainedAsset(
                db: db,
                assetID: existing.assetID,
                observation: observation,
                generation: generation,
                contentRevision: revision,
                refreshLocation: revision != existing.contentRevision,
                nowMs: nowMs
            )
            return 0
        case let .replace(newAssetID):
            try markHistorical(db: db, assetID: existing.assetID, nowMs: nowMs)
            try insertNewAsset(
                db: db,
                sourceID: existing.sourceID,
                assetID: newAssetID,
                observation: observation,
                generation: generation,
                nowMs: nowMs
            )
            return 0
        case .conflict:
            try updateConflictAsset(
                db: db,
                assetID: existing.assetID,
                generation: generation,
                nowMs: nowMs
            )
            return 1
        }
    }

    private enum SamePathResolution {
        case preserveRecycled
        case retain(contentRevision: Int)
        case replace(newAssetID: UUID)
        case conflict
    }

    private func resolveSamePathIdentity(
        existing: ExistingAssetRecord,
        observation: FolderReconcileAssetObservation
    ) -> SamePathResolution {
        if existing.availability == AssetAvailability.recycled.rawValue {
            if existing.recycleState == RecycleEntryState.recycled.rawValue
                || existing.recycleState == RecycleEntryState.purged.rawValue
            {
                return .replace(newAssetID: UUID())
            }
            return .preserveRecycled
        }
        if let recycleState = existing.recycleState,
           [
               RecycleEntryState.pending.rawValue,
               RecycleEntryState.recycled.rawValue,
               RecycleEntryState.restoring.rawValue,
               RecycleEntryState.purging.rawValue,
           ].contains(recycleState)
        {
            // The file system and catalog update are intentionally separate
            // crash-recoverable phases. Preserve the original identity while
            // a reconcile observes either side of that transition.
            return .preserveRecycled
        }
        if existing.availability == AssetAvailability.missing.rawValue {
            return .replace(newAssetID: UUID())
        }

        let oldResourceID = existing.resourceID
        let newResourceID = observation.resourceID

        if let oldResourceID, let newResourceID {
            if oldResourceID == newResourceID {
                let revision = fingerprintChanged(existing: existing, observation: observation)
                    ? existing.contentRevision + 1
                    : existing.contentRevision
                return .retain(contentRevision: revision)
            }
            // Volume remounts rewrite fileResourceIdentifier while size/mtime stay
            // identical. Retain the asset and refresh the fingerprint instead of
            // treating every path as a brand-new file.
            if !fingerprintChanged(existing: existing, observation: observation) {
                return .retain(contentRevision: existing.contentRevision)
            }
            return .replace(newAssetID: UUID())
        }

        if oldResourceID == nil, newResourceID == nil, existing.availability != AssetAvailability.missing.rawValue {
            let revision = fingerprintChanged(existing: existing, observation: observation)
                ? existing.contentRevision + 1
                : existing.contentRevision
            return .retain(contentRevision: revision)
        }

        return .conflict
    }

    private func fingerprintChanged(
        existing: ExistingAssetRecord,
        observation: FolderReconcileAssetObservation
    ) -> Bool {
        existing.sizeBytes != observation.sizeBytes || existing.modifiedAtNs != observation.modifiedAtNs
    }

    private func fetchCurrentAsset(
        db: Database,
        sourceID: UUID,
        relativePath: String,
        statements: ObservationWriteStatements? = nil
    ) throws -> ExistingAssetRecord? {
        let sql = """
        SELECT a.id AS asset_id, a.source_id, a.relative_path, a.file_name, a.locator_state, a.availability,
               a.content_revision, a.last_seen_generation,
               f.size_bytes, f.modified_at_ns, f.resource_id,
               (
                   SELECT r.state
                   FROM recycle_entry r
                   WHERE r.asset_id = a.id
                   ORDER BY r.updated_at_ms DESC, r.id DESC
                   LIMIT 1
               ) AS recycle_state
        FROM asset a
        LEFT JOIN file_fingerprint f ON f.asset_id = a.id
        WHERE a.source_id = ? AND a.relative_path = ?
            AND a.locator_kind = 'file' AND a.locator_state = 'current'
        """
        let arguments: StatementArguments = [sourceID.uuidString.lowercased(), relativePath]
        let row: Row? = if let statements {
            try Row.fetchOne(statements.prepare(sql), arguments: arguments)
        } else {
            try Row.fetchOne(db, sql: sql, arguments: arguments)
        }
        return row.map(ExistingAssetRecord.init(row:))
    }

    private func insertNewAsset(
        db: Database,
        sourceID: String,
        assetID: UUID = UUID(),
        observation: FolderReconcileAssetObservation,
        generation: Int,
        nowMs: Int64
    ) throws {
        try db.execute(
            sql: """
            INSERT INTO asset (
                id, source_id, locator_kind, relative_path, file_name, locator_state,
                media_kind, media_type, video_metadata_version, video_technical_metadata_json, duration_ms, width, height,
                media_created_at_ms, media_modified_at_ms, file_modified_at_ms,
                content_revision, last_seen_generation, availability,
                record_created_at_ms, record_updated_at_ms
            ) VALUES (?, ?, 'file', ?, ?, 'current', ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?, 1, ?, ?, ?, ?)
            """,
            arguments: [
                assetID.uuidString.lowercased(),
                sourceID,
                observation.relativePath,
                observation.fileName,
                observation.mediaKind.rawValue,
                observation.mediaType,
                observation.mediaKind == .video ? observation.videoMetadataVersion : 0,
                observation.mediaKind == .video ? observation.videoTechnicalMetadata?.encodedJSON : nil,
                observation.durationMs,
                observation.width,
                observation.height,
                observation.mediaCreatedAtMs,
                observation.modifiedAtNs.map { $0 / 1_000_000 },
                generation,
                observation.availability.rawValue,
                nowMs,
                nowMs,
            ]
        )
        try upsertFingerprint(db: db, assetID: assetID, observation: observation)
        try upsertLocation(
            db: db,
            assetID: assetID,
            observation: observation,
            nowMs: nowMs
        )
    }

    private func updateRetainedAsset(
        db: Database,
        assetID: UUID,
        observation: FolderReconcileAssetObservation,
        generation: Int,
        contentRevision: Int,
        refreshLocation: Bool,
        nowMs: Int64,
        invalidateDigest: Bool = false,
        updateFileName: Bool = true,
        statements: ObservationWriteStatements? = nil
    ) throws {
        let previousVideoVersion: Int
        if observation.mediaKind == .video {
            previousVideoVersion = try Int.fetchOne(
                db, sql: "SELECT video_metadata_version FROM asset WHERE id = ?",
                arguments: [assetID.uuidString.lowercased()]
            ) ?? 0
        } else {
            previousVideoVersion = 0
        }
        let upgradesVideoMetadata = observation.mediaKind == .video && previousVideoVersion < observation.videoMetadataVersion
        // Mentioning file_name fires the FTS trigger even if its bytes match.
        let fileNameAssignment = updateFileName ? "file_name = ?," : ""
        var arguments: StatementArguments = updateFileName ? [observation.fileName] : []
        arguments += [
            observation.mediaKind.rawValue,
            observation.mediaType,
            observation.mediaKind == .video ? observation.videoMetadataVersion : 0,
            observation.mediaKind == .video ? observation.videoTechnicalMetadata?.encodedJSON : nil,
            observation.durationMs,
            observation.width,
            observation.height,
            observation.mediaCreatedAtMs,
            observation.modifiedAtNs.map { $0 / 1_000_000 },
            contentRevision,
            generation,
            observation.availability.rawValue,
            nowMs,
            assetID.uuidString.lowercased(),
        ]
        try executeObservationWrite(
            db, statements: statements,
            sql: """
            UPDATE asset SET
                \(fileNameAssignment)
                media_kind = ?,
                media_type = ?,
                video_metadata_version = ?,
                video_technical_metadata_json = ?,
                duration_ms = ?,
                width = ?,
                height = ?,
                media_created_at_ms = ?,
                file_modified_at_ms = ?,
                content_revision = ?,
                last_seen_generation = ?,
                availability = ?,
                record_updated_at_ms = ?
            WHERE id = ?
            """,
            arguments: arguments
        )
        try upsertFingerprint(db: db, assetID: assetID, observation: observation,
                              invalidateDigest: invalidateDigest, statements: statements)
        // A stable fingerprint means this is the same content. Preserve any
        // richer Photos or manually resolved location row, including place_id,
        // instead of replacing it with the folder decoder's best-effort facts.
        let canFillUnlocated = try upgradesVideoMetadata && (Int.fetchOne(db, sql: "SELECT COUNT(*) FROM asset_location WHERE asset_id = ? AND (latitude IS NOT NULL OR longitude IS NOT NULL OR place_id IS NOT NULL)", arguments: [assetID.uuidString.lowercased()]) ?? 0) == 0
        if refreshLocation || canFillUnlocated {
            try upsertLocation(
                db: db,
                assetID: assetID,
                observation: observation,
                nowMs: nowMs,
                statements: statements
            )
        }
    }

    private func updateConflictAsset(
        db: Database,
        assetID: UUID,
        generation: Int,
        nowMs: Int64
    ) throws {
        try db.execute(
            sql: """
            UPDATE asset SET
                last_seen_generation = ?,
                availability = 'unreadable',
                record_updated_at_ms = ?
            WHERE id = ?
            """,
            arguments: [generation, nowMs, assetID.uuidString.lowercased()]
        )
    }

    private func probeIndicatesConflict(_ probe: FolderMovePathProbe) -> Bool {
        switch probe {
        case .multipleCandidates, .oldPathSameResourceID, .oldPathProbeError:
            return true
        default:
            return false
        }
    }

    private func resolveMoveReconnectInTransaction(
        db: Database,
        sourceID: UUID,
        generation: Int,
        observation: FolderReconcileAssetObservation
    ) throws -> UUID? {
        guard let resourceID = observation.resourceID,
              let sizeBytes = observation.sizeBytes,
              let modifiedAtNs = observation.modifiedAtNs
        else {
            return nil
        }
        guard let probe = observation.movePathProbe else {
            return nil
        }
        let binding: FolderMoveCandidateBinding
        switch probe {
        case let .reconnectCandidate(candidateBinding):
            binding = candidateBinding
        default:
            return nil
        }
        guard binding.resourceID == resourceID else {
            return nil
        }

        guard let existing = try fetchAssetByID(db: db, assetID: binding.assetID) else {
            return nil
        }
        let sourceIDString = sourceID.uuidString.lowercased()
        guard existing.sourceID == sourceIDString,
              existing.relativePath == binding.oldRelativePath,
              existing.resourceID == binding.resourceID,
              existing.locatorState == AssetLocatorState.current.rawValue,
              existing.lastSeenGeneration == nil || existing.lastSeenGeneration! < generation
        else {
            return nil
        }
        if let currentAtNewPath = try fetchCurrentAsset(
            db: db,
            sourceID: sourceID,
            relativePath: observation.relativePath
        ) {
            return nil
        }

        let candidates = try fetchMoveCandidatesInTransaction(
            db: db,
            sourceID: sourceID,
            resourceID: resourceID,
            excludingGeneration: generation
        )
        guard candidates.count == 1,
              let candidate = candidates.first,
              candidate.assetID == binding.assetID,
              candidate.relativePath == binding.oldRelativePath
        else {
            return nil
        }

        _ = sizeBytes
        _ = modifiedAtNs
        return binding.assetID
    }

    private func fetchMoveCandidatesInTransaction(
        db: Database,
        sourceID: UUID,
        resourceID: Data,
        excludingGeneration: Int
    ) throws -> [MoveCandidateRecord] {
        let rows = try Row.fetchAll(
            db,
            sql: """
            SELECT a.id, a.source_id, a.relative_path, a.last_seen_generation
            FROM asset a
            JOIN file_fingerprint f ON f.asset_id = a.id
            WHERE a.source_id = ?
                AND a.locator_kind = 'file'
                AND a.locator_state = 'current'
                AND f.resource_id = ?
                AND (a.last_seen_generation IS NULL OR a.last_seen_generation < ?)
            """,
            arguments: [
                sourceID.uuidString.lowercased(),
                resourceID,
                excludingGeneration,
            ]
        )
        return rows.map { row in
            MoveCandidateRecord(
                assetID: UUID(uuidString: row["id"])!,
                sourceID: row["source_id"],
                relativePath: row["relative_path"],
                lastSeenGeneration: row["last_seen_generation"]
            )
        }
    }

    private func relocateAsset(
        db: Database,
        sourceID: UUID,
        assetID: UUID,
        observation: FolderReconcileAssetObservation,
        generation: Int,
        nowMs: Int64
    ) throws {
        guard let existing = try fetchAssetByID(db: db, assetID: assetID) else {
            throw FolderReconcileRepositoryError.assetNotFound
        }
        let sourceIDString = sourceID.uuidString.lowercased()
        guard existing.sourceID == sourceIDString else {
            throw FolderReconcileRepositoryError.assetNotFound
        }
        if let observationResourceID = observation.resourceID,
           let existingResourceID = existing.resourceID,
           observationResourceID != existingResourceID
        {
            throw FolderReconcileRepositoryError.invalidObservation
        }
        if let currentAtNewPath = try fetchCurrentAsset(
            db: db,
            sourceID: sourceID,
            relativePath: observation.relativePath
        ), currentAtNewPath.assetID != assetID {
            throw FolderReconcileRepositoryError.invalidObservation
        }

        let newRevision = fingerprintChanged(existing: existing, observation: observation)
            ? existing.contentRevision + 1
            : existing.contentRevision

        try db.execute(
            sql: """
            UPDATE asset SET
                relative_path = ?,
                file_name = ?,
                media_kind = ?,
                media_type = ?,
                video_metadata_version = ?,
                video_technical_metadata_json = ?,
                duration_ms = ?,
                width = ?,
                height = ?,
                media_created_at_ms = ?,
                file_modified_at_ms = ?,
                content_revision = ?,
                last_seen_generation = ?,
                availability = ?,
                record_updated_at_ms = ?
            WHERE id = ?
            """,
            arguments: [
                observation.relativePath,
                observation.fileName,
                observation.mediaKind.rawValue,
                observation.mediaType,
                observation.mediaKind == .video ? observation.videoMetadataVersion : 0,
                observation.mediaKind == .video ? observation.videoTechnicalMetadata?.encodedJSON : nil,
                observation.durationMs,
                observation.width,
                observation.height,
                observation.mediaCreatedAtMs,
                observation.modifiedAtNs.map { $0 / 1_000_000 },
                newRevision,
                generation,
                observation.availability.rawValue,
                nowMs,
                assetID.uuidString.lowercased(),
            ]
        )
        try upsertFingerprint(db: db, assetID: assetID, observation: observation)
        try upsertLocation(
            db: db,
            assetID: assetID,
            observation: observation,
            nowMs: nowMs
        )
    }

    private func fetchAssetByID(db: Database, assetID: UUID) throws -> ExistingAssetRecord? {
        guard let row = try Row.fetchOne(
            db,
            sql: """
            SELECT a.id AS asset_id, a.source_id, a.relative_path, a.file_name, a.locator_state, a.availability,
                   a.content_revision, a.last_seen_generation,
                   f.size_bytes, f.modified_at_ns, f.resource_id,
                   (
                       SELECT r.state
                       FROM recycle_entry r
                       WHERE r.asset_id = a.id
                       ORDER BY r.updated_at_ms DESC, r.id DESC
                       LIMIT 1
                   ) AS recycle_state
            FROM asset a
            LEFT JOIN file_fingerprint f ON f.asset_id = a.id
            WHERE a.id = ?
            """,
            arguments: [assetID.uuidString.lowercased()]
        ) else {
            return nil
        }
        return ExistingAssetRecord(row: row)
    }

    private func markHistorical(db: Database, assetID: UUID, nowMs: Int64) throws {
        try db.execute(
            sql: """
            UPDATE asset SET locator_state = 'historical', record_updated_at_ms = ?
            WHERE id = ?
            """,
            arguments: [nowMs, assetID.uuidString.lowercased()]
        )
    }

    private func executeObservationWrite(
        _ db: Database,
        statements: ObservationWriteStatements?,
        sql: String,
        arguments: StatementArguments
    ) throws {
        if let statements {
            try statements.prepare(sql).execute(arguments: arguments)
        } else {
            try db.execute(sql: sql, arguments: arguments)
        }
    }

    private func upsertFingerprint(
        db: Database,
        assetID: UUID,
        observation: FolderReconcileAssetObservation,
        invalidateDigest: Bool = false,
        statements: ObservationWriteStatements? = nil
    ) throws {
        try executeObservationWrite(
            db, statements: statements,
            sql: """
            INSERT INTO file_fingerprint (asset_id, size_bytes, modified_at_ns, resource_id, sha256)
            VALUES (?, ?, ?, ?, NULL)
            ON CONFLICT(asset_id) DO UPDATE SET
                size_bytes = excluded.size_bytes,
                modified_at_ns = excluded.modified_at_ns,
                resource_id = excluded.resource_id,
                sha256 = CASE
                    WHEN ? = 0 AND file_fingerprint.size_bytes = excluded.size_bytes
                     AND file_fingerprint.modified_at_ns = excluded.modified_at_ns
                    THEN file_fingerprint.sha256
                    ELSE NULL
                END
            """,
            arguments: [
                assetID.uuidString.lowercased(),
                observation.sizeBytes!,
                observation.modifiedAtNs!,
                observation.resourceID,
                invalidateDigest,
            ]
        )
    }

    private func requireRunningJob(db: Database, lease: JobLeaseToken) throws -> Row {
        guard let row = try Row.fetchOne(
            db,
            sql: """
            SELECT * FROM job
            WHERE id = ? AND state = 'running'
                AND lease_owner = ? AND attempts = ?
            """,
            arguments: [
                lease.jobID.uuidString.lowercased(),
                lease.leaseOwner,
                lease.attempts,
            ]
        ) else {
            throw JobQueueError.staleLease(lease.jobID)
        }
        return row
    }

    private func requireActiveFolderSource(db: Database, sourceID: UUID) throws -> Row {
        guard let row = try Row.fetchOne(
            db,
            sql: "SELECT * FROM source WHERE id = ? AND kind = 'folder'",
            arguments: [sourceID.uuidString.lowercased()]
        ) else {
            throw FolderReconcileRepositoryError.sourceNotFound
        }
        let state: String = row["state"]
        guard state == SourceState.active.rawValue else {
            throw FolderReconcileRepositoryError.sourceNotActive
        }
        return row
    }

    private func makeJobCheckpoint(_ checkpoint: FolderReconcileCheckpointV1) throws -> JobCheckpoint {
        JobCheckpoint(version: 1, data: try FolderReconcileCheckpointCodec.encode(checkpoint))
    }

    private func upsertLocation(
        db: Database,
        assetID: UUID,
        observation: FolderReconcileAssetObservation,
        nowMs: Int64,
        statements: ObservationWriteStatements? = nil
    ) throws {
        let location = observation.location?.isValid == true ? observation.location : nil
        try executeObservationWrite(
            db, statements: statements,
            sql: """
            INSERT INTO asset_location (
                asset_id, latitude, longitude, altitude_m, source_kind, updated_at_ms
            ) VALUES (?, ?, ?, NULL, ?, ?)
            ON CONFLICT(asset_id) DO UPDATE SET
                latitude = excluded.latitude,
                longitude = excluded.longitude,
                altitude_m = NULL,
                source_kind = excluded.source_kind,
                place_id = NULL,
                updated_at_ms = excluded.updated_at_ms
            """,
            arguments: [
                assetID.uuidString.lowercased(),
                location?.latitude,
                location?.longitude,
                location == nil ? "none" : "embeddedGPS",
                nowMs,
            ]
        )
    }
}

/// Keeps the fixed observation statements for one incremental transaction.
private final class ObservationWriteStatements {
    private let db: Database
    private var prepared: [String: Statement] = [:]

    init(db: Database) {
        self.db = db
    }

    func prepare(_ sql: String) throws -> Statement {
        if let statement = prepared[sql] {
            return statement
        }
        let statement = try db.makeStatement(sql: sql)
        prepared[sql] = statement
        return statement
    }
}

private struct ExistingAssetRecord {
    let assetID: UUID
    let sourceID: String
    let relativePath: String
    let fileName: String?
    let locatorState: String
    let availability: String
    let contentRevision: Int
    let lastSeenGeneration: Int?
    let sizeBytes: Int64
    let modifiedAtNs: Int64
    let resourceID: Data?
    let recycleState: String?

    init(row: Row) {
        assetID = UUID(uuidString: row["asset_id"])!
        sourceID = row["source_id"]
        relativePath = row["relative_path"]
        fileName = row["file_name"]
        locatorState = row["locator_state"]
        availability = row["availability"]
        contentRevision = row["content_revision"]
        lastSeenGeneration = row["last_seen_generation"]
        sizeBytes = row["size_bytes"] ?? 0
        modifiedAtNs = row["modified_at_ns"] ?? 0
        resourceID = row["resource_id"]
        recycleState = row["recycle_state"]
    }

    init(
        assetID: UUID,
        sourceID: String,
        relativePath: String,
        fileName: String? = nil,
        locatorState: String,
        availability: String,
        contentRevision: Int,
        lastSeenGeneration: Int?,
        sizeBytes: Int64,
        modifiedAtNs: Int64,
        resourceID: Data?,
        recycleState: String? = nil
    ) {
        self.assetID = assetID
        self.sourceID = sourceID
        self.relativePath = relativePath
        self.fileName = fileName
        self.locatorState = locatorState
        self.availability = availability
        self.contentRevision = contentRevision
        self.lastSeenGeneration = lastSeenGeneration
        self.sizeBytes = sizeBytes
        self.modifiedAtNs = modifiedAtNs
        self.resourceID = resourceID
        self.recycleState = recycleState
    }
}

enum FolderReconcileRepositoryError: Error, Equatable {
    case incrementalUnavailable
    case checkpointInvalid
    case sourceNotFound
    case sourceNotActive
    case invalidJobKind
    case invalidPayloadVersion
    case sourceMismatch
    case batchLimitExceeded
    case unsafeRelativePath
    case invalidObservation
    case assetNotFound
    case invalidBatchOutcome
    case invalidStopCode
    case invalidStopSettlement
    case payloadInvalid(JobSafeErrorCode)
}

private struct MoveCandidateRecord {
    let assetID: UUID
    let sourceID: String
    let relativePath: String
    let lastSeenGeneration: Int?
}
