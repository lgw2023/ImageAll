import CryptoKit
import Foundation
import GRDB

/// ADR-045 policy identity for the per-source similarity index. Bumping `identityVersion`
/// (algorithm change) or the current `NearDuplicateSceneThresholds.featurePrintMaxL2Distance`
/// (threshold change) makes previously built indexes incompatible; callers must rebuild.
enum SourceSimilarityIndexPolicy {
    static let identityVersion = "source-similarity-index-v1"
    static let lshBitCount = 24
    static let neighborMaxHamming = 1
}

struct SourceSimilarityIndexService: SourceSimilarityIndexPort {
    let database: CatalogDatabase
    let queue: GRDBJobQueue
    let featureLoader: any SlimmingFeatureVectorLoading
    let thresholdReader: any NearDuplicateSceneThresholdReading
    let clock: any JobClock
    private let coordinator: JobExecutionCoordinator

    init(
        database: CatalogDatabase,
        queue: GRDBJobQueue,
        featureLoader: any SlimmingFeatureVectorLoading,
        thresholdReader: any NearDuplicateSceneThresholdReading = StaticNearDuplicateSceneThresholds(
            value: .factory
        ),
        clock: any JobClock
    ) {
        self.database = database
        self.queue = queue
        self.featureLoader = featureLoader
        self.thresholdReader = thresholdReader
        self.clock = clock
        let handler = SourceSimilarityIndexHandler(
            database: database,
            queue: queue,
            featureLoader: featureLoader,
            clock: clock
        )
        coordinator = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [handler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )
    }

    func status(sourceID: UUID) throws -> SourceSimilarityIndexStatus? {
        try status(sourceID: sourceID, mediaKind: .image)
    }

    func enqueueBuild(sourceID: UUID) throws -> UUID {
        try enqueueBuild(sourceID: sourceID, mediaKind: .image)
    }

    func candidateAssetIDs(
        seedAssetIDs: [UUID],
        universeAssetIDs: [UUID]
    ) throws -> SourceSimilarityCandidatePlan {
        try candidateAssetIDs(
            seedAssetIDs: seedAssetIDs,
            universeAssetIDs: universeAssetIDs,
            mediaKind: .image
        )
    }

    func status(sourceID: UUID, mediaKind: MediaKind) throws -> SourceSimilarityIndexStatus? {
        try database.pool.read { db in
            guard let row = try Self.fetchRow(
                db,
                sourceID: sourceID,
                mediaKind: mediaKind
            ) else { return nil }
            return row.status
        }
    }

    func enqueueBuild(sourceID: UUID, mediaKind: MediaKind) throws -> UUID {
        let jobID = UUID()
        let nowMs = clock.nowMs
        let command = try SourceSimilarityIndexJobFactory.makeCommand(
            jobID: jobID,
            sourceID: sourceID,
            mediaKind: mediaKind,
            notBeforeMs: nowMs
        )
        let assetCount = try database.pool.read { db in
            try Self.countAvailableAssets(db, sourceID: sourceID, mediaKind: mediaKind)
        }
        let maxL2 = thresholdReader.thresholds().clamped().featurePrintMaxL2Distance
        do {
            try database.pool.write { db in
                try JobInsertInTransaction.insertPendingJob(db, command: command, nowMs: nowMs)
                try Self.upsertBuildingRow(
                    db,
                    sourceID: sourceID,
                    mediaKind: mediaKind,
                    jobID: jobID,
                    assetCount: assetCount,
                    featurePrintMaxL2: maxL2,
                    nowMs: nowMs
                )
            }
        } catch JobQueueError.activeCoalescingConflict(let existingJobID) {
            return existingJobID
        }
        return jobID
    }

    func runPending() throws {
        try queue.settleRetryableJobs()
        let claim = ClaimNextInput(
            owner: "imageall-source-similarity-index-\(UUID().uuidString.lowercased())",
            leaseDurationMs: SourceSimilarityIndexJobFactory.leaseDurationMs,
            allowedKinds: [SourceSimilarityIndexJobFactory.kind]
        )
        while let execution = try coordinator.claimAndExecuteOnce(claim) {
            if execution.snapshot.state == .paused
                || execution.snapshot.state == .terminalFailed
                || execution.snapshot.state == .cancelled
            {
                break
            }
        }
    }

    func candidateAssetIDs(
        seedAssetIDs: [UUID],
        universeAssetIDs: [UUID],
        mediaKind: MediaKind
    ) throws -> SourceSimilarityCandidatePlan {
        let seeds = Set(seedAssetIDs)
        guard !seeds.isEmpty else { return .fullUniverse }
        let orderedUniverse = orderedSimilarityAssetIDs(universeAssetIDs, including: seeds)
        let thresholds = thresholdReader.thresholds().clamped()
        let lookup = try database.pool.read { db in
            try Self.indexedSeedSources(db, universe: orderedUniverse, seeds: seeds, mediaKind: mediaKind, thresholds: thresholds)
        }
        guard let lookup else { return .fullUniverse }

        var anchorsBySource: [UUID: Set<UInt64>] = [:]
        for seed in seeds {
            guard let sourceKey = lookup.seedSources[seed],
                  let row = lookup.sourceRows[sourceKey],
                  let firstPlane = row.lshPlanes.first
            else {
                return .fullUniverse
            }
            guard let vector = try? featureLoader.featureVector(assetID: seed),
                  vector.count == firstPlane.count
            else {
                return .fullUniverse
            }
            let key = FeaturePrintLSH.bucketKey(vector: vector, planes: row.lshPlanes)
            anchorsBySource[row.sourceID, default: []].insert(key)
        }

        var candidates = seeds
        var scope = RecallScope(orderedUniverse)
        try database.pool.read { db in
            let batchSize = 256
            for (sourceID, anchors) in anchorsBySource {
                // All compatible indexes use the same bit count. Each bucket contributes
                // the same candidates for every seed whose neighborhood includes it.
                var neighborKeys = Set<Int64>()
                for key in anchors {
                    neighborKeys.formUnion(FeaturePrintLSH.neighborKeys(
                        key: key,
                        bitCount: SourceSimilarityIndexPolicy.lshBitCount,
                        maxHamming: SourceSimilarityIndexPolicy.neighborMaxHamming
                    ).lazy.map { Int64(bitPattern: $0) })
                }
                let keys = neighborKeys.sorted()
                let sourceKey = sourceID.uuidString.lowercased()
                if let source = lookup.sourceRows[sourceKey], source.indexedCount > orderedUniverse.count,
                   try Self.bucketRowsReachScopeSize(
                    db, sourceKey: sourceKey, mediaKind: mediaKind, keys: keys, scopeSize: orderedUniverse.count
                   ) {
                    try Self.collectScopedCandidates(
                        db, sourceKey: sourceKey, mediaKind: mediaKind, universe: orderedUniverse,
                        neighborKeys: neighborKeys, candidates: &candidates
                    )
                    continue
                }
                for start in stride(from: 0, to: keys.count, by: batchSize) {
                    let batch = keys[start..<min(start + batchSize, keys.count)]
                    let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ", ")
                    var arguments = StatementArguments([sourceKey, mediaKind.rawValue])
                    arguments += StatementArguments(batch)
                    let rows = try Row.fetchCursor(
                        db,
                        sql: """
                        SELECT bm.asset_id AS asset_id
                        FROM source_similarity_bucket_member bm
                        JOIN asset a ON a.id = bm.asset_id
                        WHERE bm.source_id = ?
                            AND bm.media_kind = ?
                            AND bm.bucket_key IN (\(placeholders))
                            AND bm.content_revision = a.content_revision
                        """,
                        arguments: arguments
                    )
                    while let row = try rows.next() {
                        let raw: String = row["asset_id"]
                        guard let assetID = UUID(uuidString: raw), scope.contains(assetID) else { continue }
                        candidates.insert(assetID)
                    }
                }
            }
        }
        return .restricted(candidates: candidates.sorted())
    }

    private struct RecallScope {
        private let orderedIDs: [UUID]
        private var members: Set<UUID>?
        private var remainingSearches = 32

        init(_ orderedIDs: [UUID]) {
            self.orderedIDs = orderedIDs
        }

        mutating func contains(_ id: UUID) -> Bool {
            // Avoid a full membership table when only a few bucket rows match.
            if let members { return members.contains(id) }
            if remainingSearches == 0 {
                let members = Set(orderedIDs)
                self.members = members
                return members.contains(id)
            }
            remainingSearches -= 1
            var lower = 0
            var upper = orderedIDs.count
            while lower < upper {
                let mid = lower + (upper - lower) / 2
                if orderedIDs[mid] < id {
                    lower = mid + 1
                } else {
                    upper = mid
                }
            }
            return lower < orderedIDs.count && orderedIDs[lower] == id
        }
    }

    private static func bucketRowsReachScopeSize(
        _ db: Database,
        sourceKey: String,
        mediaKind: MediaKind,
        keys: [Int64],
        scopeSize: Int
    ) throws -> Bool {
        // Probe the covering bucket index only until visiting the requested IDs would be cheaper.
        var remaining = scopeSize
        let batchSize = 256
        for start in stride(from: 0, to: keys.count, by: batchSize) {
            let batch = keys[start..<min(start + batchSize, keys.count)]
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ", ")
            var arguments = StatementArguments([sourceKey, mediaKind.rawValue])
            arguments += StatementArguments(batch)
            arguments += [remaining]
            let count = try Int.fetchOne(db, sql: """
                SELECT count(*) FROM (
                    SELECT 1 FROM source_similarity_bucket_member
                    WHERE source_id = ? AND media_kind = ? AND bucket_key IN (\(placeholders))
                    LIMIT ?
                )
                """, arguments: arguments) ?? 0
            remaining -= count
            if remaining == 0 { return true }
        }
        return false
    }

    private static func collectScopedCandidates(
        _ db: Database,
        sourceKey: String,
        mediaKind: MediaKind,
        universe: [UUID],
        neighborKeys: Set<Int64>,
        candidates: inout Set<UUID>
    ) throws {
        let batchSize = 512
        for start in stride(from: 0, to: universe.count, by: batchSize) {
            try autoreleasepool {
                let keys = universe[start..<min(start + batchSize, universe.count)].map { $0.uuidString.lowercased() }
                let placeholders = Array(repeating: "?", count: keys.count).joined(separator: ", ")
                var arguments = StatementArguments([sourceKey, mediaKind.rawValue])
                arguments += StatementArguments(keys)
                let rows = try Row.fetchCursor(db, sql: """
                    SELECT bm.asset_id, bm.bucket_key
                    FROM source_similarity_bucket_member bm
                    CROSS JOIN asset a ON a.id = bm.asset_id
                    WHERE bm.source_id = ? AND bm.media_kind = ? AND bm.asset_id IN (\(placeholders))
                        AND bm.content_revision = a.content_revision
                    """, arguments: arguments)
                while let row = try rows.next() {
                    guard neighborKeys.contains(row["bucket_key"]),
                          let assetID = UUID(uuidString: row["asset_id"]) else { continue }
                    candidates.insert(assetID)
                }
            }
        }
    }

    private static func isCompatible(
        row: SourceSimilarityIndexRow,
        thresholds: NearDuplicateSceneThresholds
    ) -> Bool {
        row.policyVersion == SourceSimilarityIndexPolicy.identityVersion
            && row.lshBitCount == SourceSimilarityIndexPolicy.lshBitCount
            && row.featurePrintProvider == PersonalizationConstants.provider
            && row.featurePrintRequestRevision == PersonalizationConstants.requestRevision
            && row.featurePrintPreprocessingRevision == PersonalizationConstants.preprocessingRevision
            && abs(row.featurePrintMaxL2 - thresholds.featurePrintMaxL2Distance) < 0.0001
    }

    private static func indexedSeedSources(
        _ db: Database,
        universe: [UUID],
        seeds: Set<UUID>,
        mediaKind: MediaKind,
        thresholds: NearDuplicateSceneThresholds
    ) throws -> (seedSources: [UUID: String], sourceRows: [String: SourceSimilarityIndexRow])? {
        let seedsByKey = Dictionary(uniqueKeysWithValues: seeds.map { ($0.uuidString.lowercased(), $0) })
        var seedSources: [UUID: String] = [:]
        var sourceRows: [String: SourceSimilarityIndexRow] = [:]
        let batchSize = 512
        for start in stride(from: 0, to: universe.count, by: batchSize) {
            let end = min(start + batchSize, universe.count)
            let batchIsReady = try autoreleasepool {
                let keys = universe[start..<end].map { $0.uuidString.lowercased() }
                let placeholders = Array(repeating: "?", count: keys.count).joined(separator: ", ")
                let rows = try Row.fetchCursor(db, sql: "SELECT id, source_id FROM asset WHERE id IN (\(placeholders))",
                    arguments: StatementArguments(keys))
                var matched = 0
                while let row = try rows.next() {
                    let sourceKey: String = row["source_id"]
                    if sourceRows[sourceKey] == nil {
                        guard let sourceID = UUID(uuidString: sourceKey),
                              let index = try fetchRow(db, sourceID: sourceID, mediaKind: mediaKind),
                              index.state == SourceSimilarityIndexState.ready.rawValue,
                              isCompatible(row: index, thresholds: thresholds)
                        else { return false }
                        sourceRows[sourceKey] = index
                    }
                    if let seed = seedsByKey[row["id"]] { seedSources[seed] = sourceKey }
                    matched += 1
                }
                return matched == keys.count
            }
            guard batchIsReady else { return nil }
        }
        return (seedSources, sourceRows)
    }

    fileprivate static func countAvailableAssets(
        _ db: Database,
        sourceID: UUID,
        mediaKind: MediaKind
    ) throws -> Int {
        try Int.fetchOne(
            db,
            sql: """
            SELECT COUNT(*) FROM asset
            WHERE source_id = ? AND media_kind = ?
              AND locator_state = 'current' AND availability = 'available'
            """,
            arguments: [sourceID.uuidString.lowercased(), mediaKind.rawValue]
        ) ?? 0
    }

    fileprivate static func upsertBuildingRow(
        _ db: Database,
        sourceID: UUID,
        mediaKind: MediaKind,
        jobID: UUID,
        assetCount: Int,
        featurePrintMaxL2: Double,
        nowMs: Int64
    ) throws {
        try db.execute(
            sql: """
            INSERT INTO source_similarity_index (
                source_id, media_kind, state, policy_version, feature_print_provider,
                feature_print_request_revision, feature_print_preprocessing_revision,
                feature_print_max_l2, lsh_bit_count, lsh_planes_json,
                asset_count, indexed_count, cluster_count, pending_count,
                job_id, built_at_ms, updated_at_ms, last_error
            ) VALUES (?, ?, 'building', ?, ?, ?, ?, ?, ?, ?, ?, 0, 0, ?, ?, NULL, ?, NULL)
            ON CONFLICT(source_id, media_kind) DO UPDATE SET
                state = 'building',
                policy_version = excluded.policy_version,
                feature_print_provider = excluded.feature_print_provider,
                feature_print_request_revision = excluded.feature_print_request_revision,
                feature_print_preprocessing_revision = excluded.feature_print_preprocessing_revision,
                feature_print_max_l2 = excluded.feature_print_max_l2,
                lsh_bit_count = excluded.lsh_bit_count,
                lsh_planes_json = excluded.lsh_planes_json,
                asset_count = excluded.asset_count,
                indexed_count = 0,
                cluster_count = 0,
                pending_count = excluded.pending_count,
                job_id = excluded.job_id,
                built_at_ms = NULL,
                updated_at_ms = excluded.updated_at_ms,
                last_error = NULL
            """,
            arguments: [
                sourceID.uuidString.lowercased(),
                mediaKind.rawValue,
                SourceSimilarityIndexPolicy.identityVersion,
                PersonalizationConstants.provider,
                PersonalizationConstants.requestRevision,
                PersonalizationConstants.preprocessingRevision,
                featurePrintMaxL2,
                SourceSimilarityIndexPolicy.lshBitCount,
                Data("[]".utf8),
                assetCount,
                assetCount,
                jobID.uuidString.lowercased(),
                nowMs,
            ]
        )
    }

    fileprivate static func fetchRow(
        _ db: Database,
        sourceID: UUID,
        mediaKind: MediaKind
    ) throws -> SourceSimilarityIndexRow? {
        guard let row = try Row.fetchOne(
            db,
            sql: """
            SELECT * FROM source_similarity_index
            WHERE source_id = ? AND media_kind = ?
            """,
            arguments: [sourceID.uuidString.lowercased(), mediaKind.rawValue]
        ) else {
            return nil
        }
        return try SourceSimilarityIndexRow(row: row)
    }
}

struct SourceSimilarityIndexRow {
    let sourceID: UUID
    let mediaKind: MediaKind
    let state: String
    let policyVersion: String
    let featurePrintProvider: String
    let featurePrintRequestRevision: Int
    let featurePrintPreprocessingRevision: Int
    let featurePrintMaxL2: Double
    let lshBitCount: Int
    let lshPlanes: [[Float]]
    let assetCount: Int
    let indexedCount: Int
    let clusterCount: Int
    let pendingCount: Int
    let updatedAtMs: Int64
    let lastError: String?

    init(row: Row) throws {
        let rawSourceID: String = row["source_id"]
        guard let sourceID = UUID(uuidString: rawSourceID) else {
            throw JobQueueError.unknownPersistedRawValue(field: "source_id", value: rawSourceID)
        }
        self.sourceID = sourceID
        let rawMediaKind: String = row["media_kind"]
        guard let mediaKind = MediaKind(rawValue: rawMediaKind) else {
            throw JobQueueError.unknownPersistedRawValue(
                field: "media_kind",
                value: rawMediaKind
            )
        }
        self.mediaKind = mediaKind
        state = row["state"]
        policyVersion = row["policy_version"]
        featurePrintProvider = row["feature_print_provider"]
        featurePrintRequestRevision = row["feature_print_request_revision"]
        featurePrintPreprocessingRevision = row["feature_print_preprocessing_revision"]
        featurePrintMaxL2 = row["feature_print_max_l2"]
        lshBitCount = row["lsh_bit_count"]
        let planesData: Data = row["lsh_planes_json"]
        lshPlanes = (try? JSONDecoder().decode([[Float]].self, from: planesData)) ?? []
        assetCount = row["asset_count"]
        indexedCount = row["indexed_count"]
        clusterCount = row["cluster_count"]
        pendingCount = row["pending_count"]
        updatedAtMs = row["updated_at_ms"]
        lastError = row["last_error"]
    }

    var status: SourceSimilarityIndexStatus {
        SourceSimilarityIndexStatus(
            sourceID: sourceID,
            mediaKind: mediaKind,
            state: SourceSimilarityIndexState(rawValue: state) ?? .failed,
            assetCount: assetCount,
            indexedCount: indexedCount,
            clusterCount: clusterCount,
            pendingCount: pendingCount,
            updatedAtMs: updatedAtMs,
            lastError: lastError
        )
    }
}

enum SourceSimilarityIndexJobFactory {
    static let kind = "librarySlimming.sourceIndex.v1"
    static let payloadVersion = 1
    static let checkpointVersion = 1
    static let priority = 10
    static let maxAttempts = 3
    static let vectorBatchSize = 32
    static let leaseDurationMs: Int64 = 10 * 60 * 1_000

    struct Payload: Codable, Sendable, Equatable {
        let sourceID: UUID
        let mediaKind: MediaKind

        init(sourceID: UUID, mediaKind: MediaKind = .image) {
            self.sourceID = sourceID
            self.mediaKind = mediaKind
        }

        private enum CodingKeys: String, CodingKey {
            case sourceID
            case mediaKind
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            sourceID = try values.decode(UUID.self, forKey: .sourceID)
            mediaKind = try values.decodeIfPresent(MediaKind.self, forKey: .mediaKind) ?? .image
        }
    }

    enum Phase: String, Codable, Sendable {
        case vectors
        case clustering
    }

    struct Checkpoint: Codable, Sendable, Equatable {
        var phase: Phase
        var nextOffset: Int
        var totalAssetCount: Int
        var dimension: Int?
    }

    static func coalescingKey(sourceID: UUID, mediaKind: MediaKind = .image) -> String {
        let base = "sourceSimilarityIndex:\(sourceID.uuidString.lowercased())"
        return mediaKind == .image ? base : "\(base):\(mediaKind.rawValue)"
    }

    static func makeCommand(
        jobID: UUID,
        sourceID: UUID,
        mediaKind: MediaKind = .image,
        notBeforeMs: Int64
    ) throws -> EnqueueJobCommand {
        EnqueueJobCommand(
            id: jobID,
            kind: kind,
            payloadVersion: payloadVersion,
            payload: try JSONEncoder().encode(Payload(sourceID: sourceID, mediaKind: mediaKind)),
            sourceID: sourceID,
            coalescingKey: coalescingKey(sourceID: sourceID, mediaKind: mediaKind),
            priority: priority,
            maxAttempts: maxAttempts,
            notBeforeMs: notBeforeMs
        )
    }

    static func decodePayload(_ data: Data) throws -> Payload {
        try JSONDecoder().decode(Payload.self, from: data)
    }

    static func decodeCheckpoint(_ checkpoint: JobCheckpoint?) throws -> Checkpoint? {
        guard let checkpoint else { return nil }
        guard checkpoint.version == checkpointVersion else {
            throw JobQueueError.unsupportedCheckpointVersion(kind: kind, version: checkpoint.version)
        }
        return try JSONDecoder().decode(Checkpoint.self, from: checkpoint.data)
    }

    static func encodeCheckpoint(_ value: Checkpoint) throws -> JobCheckpoint {
        JobCheckpoint(version: checkpointVersion, data: try JSONEncoder().encode(value))
    }
}

private struct SourceSimilarityIndexHandler: LeaseBoundJobHandler {
    let database: CatalogDatabase
    let queue: GRDBJobQueue
    let featureLoader: any SlimmingFeatureVectorLoading
    let clock: any JobClock

    var kind: String { SourceSimilarityIndexJobFactory.kind }
    var supportedPayloadVersions: Set<Int> { [SourceSimilarityIndexJobFactory.payloadVersion] }
    var supportedCheckpointVersions: Set<Int> { [SourceSimilarityIndexJobFactory.checkpointVersion] }

    func execute(
        payloadVersion: Int,
        payload: Data,
        checkpoint: JobCheckpoint?
    ) -> JobHandlerExecutionResult {
        failure(checkpoint: checkpoint)
    }

    func execute(
        lease: JobLeaseToken,
        payloadVersion: Int,
        payload: Data,
        checkpoint: JobCheckpoint?,
        context: JobLeaseExecutionContext
    ) throws -> JobHandlerExecutionResult {
        _ = context
        guard payloadVersion == SourceSimilarityIndexJobFactory.payloadVersion else {
            return failure(checkpoint: checkpoint)
        }
        let decoded: SourceSimilarityIndexJobFactory.Payload
        do {
            decoded = try SourceSimilarityIndexJobFactory.decodePayload(payload)
        } catch {
            return failure(checkpoint: checkpoint)
        }
        let sourceID = decoded.sourceID
        let mediaKind = decoded.mediaKind

        do {
            var state = try SourceSimilarityIndexJobFactory.decodeCheckpoint(checkpoint)
            if state == nil {
                let total = try database.pool.read { db in
                    try SourceSimilarityIndexService.countAvailableAssets(
                        db,
                        sourceID: sourceID,
                        mediaKind: mediaKind
                    )
                }
                try database.pool.write { db in
                    try db.execute(
                        sql: """
                        DELETE FROM source_similarity_bucket_member
                        WHERE source_id = ? AND media_kind = ?
                        """,
                        arguments: [sourceID.uuidString.lowercased(), mediaKind.rawValue]
                    )
                }
                state = SourceSimilarityIndexJobFactory.Checkpoint(
                    phase: .vectors,
                    nextOffset: 0,
                    totalAssetCount: total,
                    dimension: nil
                )
            }
            var current = state!
            let progressTotal = current.totalAssetCount + 1
            var assetPager: AssetPager?
            // The persisted planes are fixed for this build. A resumed lease
            // starts here with an empty cache and reloads them from the catalog.
            var cachedPlanes: [[Float]]?

            while true {
                if try queue.controlRequest(forLease: lease) != .none {
                    return JobHandlerExecutionResult(
                        outcome: .continue,
                        checkpoint: try SourceSimilarityIndexJobFactory.encodeCheckpoint(current),
                        progress: progress(state: current, progressTotal: progressTotal)
                    )
                }
                switch current.phase {
                case .vectors:
                    let pager = assetPager ?? AssetPager(pool: database.pool)
                    assetPager = pager
                    let batch = try pager.nextBatch(sourceID: sourceID, mediaKind: mediaKind, offset: current.nextOffset)
                    if batch.isEmpty {
                        assetPager = nil
                        cachedPlanes = nil
                        current.phase = .clustering
                        current.nextOffset = 0
                        continue
                    }
                    var indexedMembers: [(member: Member, bucketKey: UInt64)] = []
                    for member in batch {
                        guard let vector = try? featureLoader.featureVector(assetID: member.assetID) else {
                            continue
                        }
                        if current.dimension == nil {
                            current.dimension = vector.count
                            try persistPlanes(
                                lease: lease,
                                sourceID: sourceID,
                                mediaKind: mediaKind,
                                dimension: vector.count
                            )
                        }
                        guard vector.count == current.dimension else { continue }
                        if cachedPlanes == nil {
                            cachedPlanes = try loadPlanes(
                                sourceID: sourceID,
                                mediaKind: mediaKind
                            )
                        }
                        guard let planes = cachedPlanes, !planes.isEmpty else { continue }
                        let key = FeaturePrintLSH.bucketKey(vector: vector, planes: planes)
                        indexedMembers.append((member, key))
                    }
                    current.nextOffset += batch.count
                    if let settled = try commitProgress(
                        lease: lease,
                        state: current,
                        progressTotal: progressTotal,
                        businessWork: { db in
                            try writeMembers(db, sourceID: sourceID, mediaKind: mediaKind, members: indexedMembers)
                        }
                    ) {
                        return settled
                    }
                case .clustering:
                    let (assignments, indexedCount) = try clusterAssignments(
                        sourceID: sourceID,
                        mediaKind: mediaKind
                    )
                    let finalCheckpoint = try SourceSimilarityIndexJobFactory.encodeCheckpoint(current)
                    let finalProgress = JobProgress(completed: progressTotal, total: progressTotal)
                    let snapshot = try queue.commitLeaseProtectedBatch(lease: lease) { db in
                        guard let persisted = try JobRowReader.fetchSnapshot(db, jobID: lease.jobID) else {
                            throw JobQueueError.jobNotFound(lease.jobID)
                        }
                        guard persisted.controlRequest == .none else {
                            return SafeBatchCommitInput(lease: lease, outcome: .continue,
                                checkpoint: finalCheckpoint, progress: persisted.progress)
                        }
                        try writeAssignments(db, sourceID: sourceID, mediaKind: mediaKind, assignments: assignments)
                        try markReady(
                            db,
                            sourceID: sourceID,
                            mediaKind: mediaKind,
                            assetCount: current.totalAssetCount,
                            indexedCount: indexedCount,
                            clusterCount: Set(assignments.groups.lazy.map(\.id)).count,
                            nowMs: clock.nowMs
                        )
                        return SafeBatchCommitInput(lease: lease, outcome: .completed,
                            checkpoint: finalCheckpoint, progress: finalProgress)
                    }
                    return JobHandlerExecutionResult(
                        outcome: snapshot.state == .completed ? .completed : .continue,
                        checkpoint: finalCheckpoint,
                        progress: snapshot.progress,
                        settledByHandler: true
                    )
                }
            }
        } catch {
            let message = String(describing: error)
            try? queue.runLeaseProtectedTransaction(lease: lease) { db in
                try markFailed(
                    db,
                    sourceID: sourceID,
                    mediaKind: mediaKind,
                    message: message,
                    nowMs: clock.nowMs
                )
            }
            let persisted = try? queue.fetchJob(id: lease.jobID)
            return JobHandlerExecutionResult(
                outcome: .nonRetryableFailure(code: .librarySlimmingSourceIndexFailed),
                checkpoint: persisted?.checkpoint ?? checkpoint,
                progress: persisted?.progress ?? JobProgress(completed: 0, total: nil)
            )
        }
    }

    private struct Member {
        let assetID: UUID
        let contentRevision: Int
    }

    private final class AssetPager: TransactionObserver {
        private static let pageColumns: Set<String> = [
            "id", "source_id", "media_kind", "locator_state", "availability",
        ]

        private struct Revision: Equatable {
            let assets: UInt64
            let otherConnections: Int64
        }

        private let pool: DatabasePool
        // Accessed only on the writer. The cursor belongs to the job execution.
        private var assetRevision: UInt64 = 0
        private var anchor: (id: String, revision: Revision)?

        init(pool: DatabasePool) {
            self.pool = pool
            pool.add(transactionObserver: self, extent: .observerLifetime)
        }

        func nextBatch(sourceID: UUID, mediaKind: MediaKind, offset: Int) throws -> [Member] {
            let before = try revision()
            let afterID = anchor.flatMap { $0.revision == before ? $0.id : nil }
            let page = try readPage(sourceID: sourceID, mediaKind: mediaKind, offset: offset, afterID: afterID)
            if let before, try revision() == before {
                anchor = page.lastID.map { ($0, before) }
                return page.members
            }

            // A commit may have raced the read. Re-read a speculative page using
            // the checkpoint's offset so membership changes retain their old behavior.
            anchor = nil
            if afterID == nil { return page.members }
            return try readPage(sourceID: sourceID, mediaKind: mediaKind, offset: offset, afterID: nil).members
        }

        private func revision() throws -> Revision? {
            try pool.writeWithoutTransaction { db in
                try Int64.fetchOne(db, sql: "PRAGMA main.data_version").map {
                    Revision(assets: assetRevision, otherConnections: $0)
                }
            }
        }

        private func readPage(
            sourceID: UUID, mediaKind: MediaKind, offset: Int, afterID: String?
        ) throws -> (members: [Member], lastID: String?) {
            try pool.read { db in
                var sql = """
                SELECT id, content_revision FROM asset
                WHERE source_id = ? AND media_kind = ?
                  AND locator_state = 'current' AND availability = 'available'
                """
                let limit = SourceSimilarityIndexJobFactory.vectorBatchSize
                var arguments: StatementArguments = [sourceID.uuidString.lowercased(), mediaKind.rawValue]
                if let afterID {
                    sql += " AND id > ? ORDER BY id ASC LIMIT ?"
                    arguments += [afterID, limit]
                } else {
                    sql += " ORDER BY id ASC LIMIT ? OFFSET ?"
                    arguments += [limit, offset]
                }
                let rows = try Row.fetchAll(db, sql: sql, arguments: arguments)
                let members = rows.compactMap { row -> Member? in
                    guard let assetID = UUID(uuidString: row["id"]) else { return nil }
                    return Member(assetID: assetID, contentRevision: row["content_revision"])
                }
                let lastID: String? = rows.count == members.count ? rows.last?["id"] : nil
                return (members, lastID)
            }
        }

        func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool {
            guard eventKind.tableName == "asset" else { return false }
            // Only membership and order can move the anchor. Each page still
            // reads the current content revisions from its own snapshot.
            if case let .update(_, columns) = eventKind {
                return columns.isEmpty || !columns.isDisjoint(with: Self.pageColumns)
            }
            return true
        }

        func databaseDidChange() {
            assetRevision &+= 1
            stopObservingDatabaseChangesUntilNextTransaction()
        }

        func databaseDidChange(with event: DatabaseEvent) { databaseDidChange() }
        func databaseDidCommit(_ db: Database) {}
        func databaseDidRollback(_ db: Database) {}
    }

    private func persistPlanes(
        lease: JobLeaseToken,
        sourceID: UUID,
        mediaKind: MediaKind,
        dimension: Int
    ) throws {
        guard let row = try database.pool.read({ db in
            try SourceSimilarityIndexService.fetchRow(
                db,
                sourceID: sourceID,
                mediaKind: mediaKind
            )
        }) else {
            return
        }
        let seed = "\(row.policyVersion)|bits=\(row.lshBitCount)|dim=\(dimension)"
        let planes = FeaturePrintLSH.generatePlanes(seed: seed, bitCount: row.lshBitCount, dimension: dimension)
        let json = try JSONEncoder().encode(planes)
        try queue.runLeaseProtectedTransaction(lease: lease) { db in
            try db.execute(
                sql: """
                UPDATE source_similarity_index SET lsh_planes_json = ?, updated_at_ms = ?
                WHERE source_id = ? AND media_kind = ?
                """,
                arguments: [
                    json,
                    clock.nowMs,
                    sourceID.uuidString.lowercased(),
                    mediaKind.rawValue,
                ]
            )
        }
    }

    private func loadPlanes(sourceID: UUID, mediaKind: MediaKind) throws -> [[Float]] {
        guard let row = try database.pool.read({ db in
            try SourceSimilarityIndexService.fetchRow(
                db,
                sourceID: sourceID,
                mediaKind: mediaKind
            )
        }) else {
            return []
        }
        return row.lshPlanes
    }

    private func loadMaxL2(sourceID: UUID, mediaKind: MediaKind) throws -> Double {
        guard let row = try database.pool.read({ db in
            try SourceSimilarityIndexService.fetchRow(
                db,
                sourceID: sourceID,
                mediaKind: mediaKind
            )
        }) else {
            return NearDuplicateScenePolicy.featurePrintMaxL2Distance
        }
        return row.featurePrintMaxL2
    }

    private func writeMembers(
        _ db: Database,
        sourceID: UUID,
        mediaKind: MediaKind,
        members: [(member: Member, bucketKey: UInt64)]
    ) throws {
        guard !members.isEmpty else { return }
        let sourceKey = sourceID.uuidString.lowercased()
        let statement = try db.makeStatement(sql: """
            INSERT INTO source_similarity_bucket_member (
                source_id, media_kind, asset_id, content_revision, bucket_key, cluster_id
            ) VALUES (?, ?, ?, ?, ?, NULL)
            ON CONFLICT(source_id, media_kind, asset_id) DO UPDATE SET
                content_revision = excluded.content_revision,
                bucket_key = excluded.bucket_key,
                cluster_id = NULL
            """)
        for (member, bucketKey) in members {
            try statement.execute(arguments: [sourceKey, mediaKind.rawValue, member.assetID.uuidString.lowercased(),
                member.contentRevision, Int64(bitPattern: bucketKey)])
        }
    }

    private struct ClusterAssignments {
        var members: [UUID] = []
        var groups: [(id: String, endIndex: Int)] = []

        mutating func append(members: [UUID], id: String) {
            self.members.append(contentsOf: members)
            groups.append((id, self.members.endIndex))
        }
    }

    private func clusterAssignments(
        sourceID: UUID,
        mediaKind: MediaKind
    ) throws -> (assignments: ClusterAssignments, indexedCount: Int) {
        let maxL2 = try loadMaxL2(sourceID: sourceID, mediaKind: mediaKind)
        let pruningLimit = SimilarityVectorMath.l2PruningLimit(radius: maxL2)
        let (buckets, indexedCount) = try database.pool.read { db -> ([Int64: [UUID]], Int) in
            let rows = try Row.fetchCursor(
                db,
                sql: """
                SELECT asset_id, bucket_key
                FROM source_similarity_bucket_member
                WHERE source_id = ? AND media_kind = ?
                ORDER BY bucket_key, asset_id
                """,
                arguments: [sourceID.uuidString.lowercased(), mediaKind.rawValue]
            )
            var buckets: [Int64: [UUID]] = [:]
            var count = 0
            while let row = try rows.next() {
                let rawID: String = row["asset_id"]
                guard let assetID = UUID(uuidString: rawID) else { continue }
                buckets[row["bucket_key"], default: []].append(assetID)
                count += 1
            }
            return (buckets, count)
        }

        var clusterAssignments = ClusterAssignments()
        for assetIDs in buckets.values {
            guard assetIDs.count >= 2 else { continue }
            // The covering index already ordered the canonical UUID strings within the bucket.
            var unseen = assetIDs.compactMap { assetID -> (id: UUID, vector: [Float])? in
                guard let vector = try? featureLoader.featureVector(assetID: assetID) else { return nil }
                return (assetID, vector)
            }

            while let root = unseen.popLast() {
                var component = [root]
                var frontierIndex = 0
                // A verified edge to an unseen asset extends this component. Pairs
                // already discovered never need another edge to prove connectivity.
                while frontierIndex < component.count, !unseen.isEmpty {
                    let vector = component[frontierIndex].vector
                    var index = 0
                    while index < unseen.count {
                        if let distance = SimilarityVectorMath.l2Distance(
                            vector, unseen[index].vector, pruningLimit: pruningLimit
                        ), distance <= maxL2 {
                            unseen.swapAt(index, unseen.count - 1)
                            component.append(unseen.removeLast())
                        } else {
                            index += 1
                        }
                    }
                    frontierIndex += 1
                }
                guard component.count >= 2 else { continue }
                var sortedComponent = component.map(\.id)
                sortedComponent.sort()
                let clusterID = Self.stableClusterID(members: sortedComponent).uuidString.lowercased()
                clusterAssignments.append(members: sortedComponent, id: clusterID)
            }
        }
        return (clusterAssignments, indexedCount)
    }

    private func writeAssignments(
        _ db: Database,
        sourceID: UUID,
        mediaKind: MediaKind,
        assignments: ClusterAssignments
    ) throws {
        let sourceKey = sourceID.uuidString.lowercased()
        try db.execute(sql: """
            UPDATE source_similarity_bucket_member SET cluster_id = NULL
            WHERE source_id = ? AND media_kind = ? AND cluster_id IS NOT NULL
            """, arguments: [sourceKey, mediaKind.rawValue])
        guard !assignments.groups.isEmpty else { return }
        let statement = try db.makeStatement(sql: """
            UPDATE source_similarity_bucket_member SET cluster_id = ?
            WHERE source_id = ? AND media_kind = ? AND asset_id = ?
            """)
        var startIndex = assignments.members.startIndex
        for cluster in assignments.groups {
            for assetID in assignments.members[startIndex..<cluster.endIndex] {
                try statement.execute(arguments: [cluster.id, sourceKey, mediaKind.rawValue, assetID.uuidString.lowercased()])
            }
            startIndex = cluster.endIndex
        }
    }

    private static func stableClusterID(members: [UUID]) -> UUID {
        let material = (["sourceSimilarityCluster"] + members.map { $0.uuidString.lowercased() })
            .joined(separator: "|")
        let digest = SHA256.hash(data: Data(material.utf8))
        let bytes = Array(digest)
        return UUID(
            uuid: (
                bytes[0], bytes[1], bytes[2], bytes[3],
                bytes[4], bytes[5], bytes[6], bytes[7],
                bytes[8], bytes[9], bytes[10], bytes[11],
                bytes[12], bytes[13], bytes[14], bytes[15]
            )
        )
    }

    private func markReady(
        _ db: Database,
        sourceID: UUID,
        mediaKind: MediaKind,
        assetCount: Int,
        indexedCount: Int,
        clusterCount: Int,
        nowMs: Int64
    ) throws {
        try db.execute(
            sql: """
            UPDATE source_similarity_index SET
                state = 'ready',
                asset_count = ?,
                indexed_count = ?,
                cluster_count = ?,
                pending_count = ?,
                built_at_ms = ?,
                updated_at_ms = ?,
                last_error = NULL
            WHERE source_id = ? AND media_kind = ?
            """,
            arguments: [
                assetCount,
                indexedCount,
                clusterCount,
                max(0, assetCount - indexedCount),
                nowMs,
                nowMs,
                sourceID.uuidString.lowercased(),
                mediaKind.rawValue,
            ]
        )
    }

    private func markFailed(
        _ db: Database,
        sourceID: UUID,
        mediaKind: MediaKind,
        message: String,
        nowMs: Int64
    ) throws {
        try db.execute(
            sql: """
            UPDATE source_similarity_index SET state = 'failed', last_error = ?, updated_at_ms = ?
            WHERE source_id = ? AND media_kind = ?
            """,
            arguments: [
                String(message.prefix(500)),
                nowMs,
                sourceID.uuidString.lowercased(),
                mediaKind.rawValue,
            ]
        )
    }

    private func progress(
        state: SourceSimilarityIndexJobFactory.Checkpoint,
        progressTotal: Int
    ) -> JobProgress {
        let completed: Int = switch state.phase {
        case .vectors:
            min(state.nextOffset, state.totalAssetCount)
        case .clustering:
            state.totalAssetCount
        }
        return JobProgress(completed: completed, total: progressTotal)
    }

    private func commitProgress(
        lease: JobLeaseToken,
        state: SourceSimilarityIndexJobFactory.Checkpoint,
        progressTotal: Int,
        businessWork: (Database) throws -> Void
    ) throws -> JobHandlerExecutionResult? {
        let checkpoint = try SourceSimilarityIndexJobFactory.encodeCheckpoint(state)
        let progressValue = progress(state: state, progressTotal: progressTotal)
        let snapshot = try queue.commitLeaseProtectedBatch(
            input: SafeBatchCommitInput(
                lease: lease,
                outcome: .continue,
                checkpoint: checkpoint,
                progress: progressValue,
                leaseDurationMs: SourceSimilarityIndexJobFactory.leaseDurationMs
            ),
            businessWork: businessWork
        )
        guard snapshot.state != .running else { return nil }
        return JobHandlerExecutionResult(
            outcome: .continue,
            checkpoint: checkpoint,
            progress: progressValue,
            settledByHandler: true
        )
    }

    private func failure(checkpoint: JobCheckpoint?) -> JobHandlerExecutionResult {
        JobHandlerExecutionResult(
            outcome: .nonRetryableFailure(code: .librarySlimmingSourceIndexFailed),
            checkpoint: checkpoint,
            progress: JobProgress(completed: 0, total: nil)
        )
    }
}
