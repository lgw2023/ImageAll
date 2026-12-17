import Foundation
import GRDB

func orderedSimilarityAssetIDs(_ assetIDs: [UUID], including seeds: Set<UUID> = []) -> [UUID] {
    // Queued tasks already persist unique members in UUID order.
    var missing = seeds
    var previous: UUID?
    for id in assetIDs {
        if let previous, previous >= id {
            return Set(assetIDs).union(seeds).sorted()
        }
        if !missing.isEmpty { missing.remove(id) }
        previous = id
    }
    if missing.isEmpty { return assetIDs }
    return Set(assetIDs).union(missing).sorted()
}

struct LibrarySlimmingScanService: LibrarySlimmingScanPort {
    let database: CatalogDatabase
    let identicalScan: any IdenticalDuplicateScanPort
    let fingerprintCompletion: (any FingerprintCompletionPort)?
    let featureLoader: any SlimmingFeatureVectorLoading
    let embeddingLoader: any SlimmingEmbeddingLoading
    let thresholdReader: any NearDuplicateSceneThresholdReading
    let bucketCalendar: Calendar
    /// ADR-045 LS-P11: when set, `scanSeeds` narrows the vector-load/compare set to each
    /// seed's Feature Print LSH neighborhood whenever the whole universe is index-ready.
    let sourceIndex: (any SourceSimilarityIndexPort)?

    init(
        database: CatalogDatabase,
        identicalScan: any IdenticalDuplicateScanPort,
        fingerprintCompletion: (any FingerprintCompletionPort)?,
        featureLoader: any SlimmingFeatureVectorLoading,
        embeddingLoader: any SlimmingEmbeddingLoading,
        thresholdReader: any NearDuplicateSceneThresholdReading = StaticNearDuplicateSceneThresholds(
            value: .factory
        ),
        bucketCalendar: Calendar = .current,
        sourceIndex: (any SourceSimilarityIndexPort)? = nil
    ) {
        self.database = database
        self.identicalScan = identicalScan
        self.fingerprintCompletion = fingerprintCompletion
        self.featureLoader = featureLoader
        self.embeddingLoader = embeddingLoader
        self.thresholdReader = thresholdReader
        self.bucketCalendar = bucketCalendar
        self.sourceIndex = sourceIndex
    }

    func scanCatalog(
        onProgress: LibrarySlimmingScanProgressHandler?
    ) throws -> LibrarySlimmingScanResult {
        try scanCatalog(mediaKind: .image, onProgress: onProgress)
    }

    func scan(
        assetIDs: [UUID],
        onProgress: LibrarySlimmingScanProgressHandler?
    ) throws -> LibrarySlimmingScanResult {
        try scan(assetIDs: assetIDs, mediaKind: .image, onProgress: onProgress)
    }

    func scanSeeds(
        seedAssetIDs: [UUID],
        universeAssetIDs: [UUID],
        onProgress: LibrarySlimmingScanProgressHandler?
    ) throws -> LibrarySlimmingScanResult {
        try scanSeeds(
            seedAssetIDs: seedAssetIDs,
            universeAssetIDs: universeAssetIDs,
            mediaKind: .image,
            onProgress: onProgress
        )
    }

    func scanCatalog(
        mediaKind: MediaKind,
        onProgress: LibrarySlimmingScanProgressHandler?
    ) throws -> LibrarySlimmingScanResult {
        let assetIDs = try database.pool.read { db -> [UUID] in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT a.id
                FROM asset a
                JOIN asset_locator l ON l.asset_id = a.id
                JOIN source s ON s.id = a.source_id
                WHERE l.state = ?
                  AND a.availability = ?
                  AND s.state = ?
                  AND a.media_kind = ?
                ORDER BY a.id ASC
                """,
                arguments: [
                    AssetLocatorState.current.rawValue,
                    AssetAvailability.available.rawValue,
                    SourceState.active.rawValue,
                    mediaKind.rawValue,
                ]
            )
            return rows.compactMap { row in
                UUID(uuidString: row["id"])
            }
        }
        return try scan(assetIDs: assetIDs, mediaKind: mediaKind, onProgress: onProgress)
    }

    func scanSeeds(
        seedAssetIDs: [UUID],
        universeAssetIDs: [UUID],
        mediaKind: MediaKind,
        onProgress: LibrarySlimmingScanProgressHandler? = nil
    ) throws -> LibrarySlimmingScanResult {
        let seedIDs = Set(seedAssetIDs)
        let requestedSeeds = seedIDs.sorted()
        let requestedUniverse = orderedSimilarityAssetIDs(universeAssetIDs, including: seedIDs)
        let universe = try retainingRequestedMedia(
            assetIDs: requestedUniverse,
            mediaKind: mediaKind
        )
        let seeds: [UUID]
        if universe.count == requestedUniverse.count {
            seeds = requestedSeeds
        } else {
            let universeSet = Set(universe)
            seeds = requestedSeeds.filter(universeSet.contains)
        }
        guard !seeds.isEmpty else {
            return LibrarySlimmingScanResult(
                clusters: [],
                pendingAnalysisAssetIDs: [],
                analyzedAssetCount: 0,
                policyVersion: thresholdReader.thresholds().policyVersion
            )
        }

        let thresholds = thresholdReader.thresholds().clamped()

        (featureLoader as? SlimmingBudgetResetting)?
            .resetScanBudgets(forAssetCount: universe.count)
        (embeddingLoader as? SlimmingBudgetResetting)?
            .resetScanBudgets(forAssetCount: universe.count)

        try prepareFingerprints(assetIDs: universe, onProgress: onProgress)

        onProgress?(
            LibrarySlimmingScanProgress(phase: .clustering, completed: 0, total: 1)
        )

        let seedSet = Set(seeds)
        let identical = try identicalScan.clusterIdenticalDuplicates(
            assetIDs: universe,
            mediaKind: mediaKind
        )
        let identicalWithSeeds = identical.filter { cluster in
            cluster.memberAssetIDs.contains(where: seedSet.contains)
        }
        var claimed = Set<UUID>()
        for cluster in identicalWithSeeds {
            claimed.formUnion(cluster.memberAssetIDs)
        }

        let unclaimedSeeds = seeds.filter { !claimed.contains($0) }
        let vectorCandidates: [UUID]
        if unclaimedSeeds.isEmpty {
            vectorCandidates = []
        } else if let sourceIndex,
                  !thresholds.usesExhaustiveFeaturePrintRecall,
                  case let .restricted(candidates) = try sourceIndex.candidateAssetIDs(
                    seedAssetIDs: unclaimedSeeds,
                    universeAssetIDs: universe,
                    mediaKind: mediaKind
                  )
        {
            let restricted = Set(candidates).union(unclaimedSeeds).subtracting(claimed)
            vectorCandidates = universe.filter { restricted.contains($0) }
        } else {
            vectorCandidates = universe.filter { !claimed.contains($0) }
        }
        let (featurePrints, embeddings, pending) = try loadVectors(
            assetIDs: vectorCandidates,
            onProgress: onProgress
        )

        let sceneModelIdentity = withPolicyVersion(
            embeddingLoader.embeddingModelIdentity() ?? .featurePrintOnly,
            policyVersion: thresholds.policyVersion
        )
        // Seed mode intentionally does not bucket — preserve cross-day recall.
        let sceneClusters = NearDuplicateSceneClusterService().clusterAroundSeeds(
            seedAssetIDs: unclaimedSeeds,
            featurePrints: featurePrints,
            embeddings: embeddings,
            modelIdentity: sceneModelIdentity,
            thresholds: thresholds
        )

        let identicalMapped = mapIdenticalClusters(
            identicalWithSeeds,
            mediaKind: mediaKind,
            policyVersion: thresholds.policyVersion
        )
        onProgress?(
            LibrarySlimmingScanProgress(phase: .clustering, completed: 1, total: 1)
        )

        let seedPending = seeds.filter { seed in
            pending.contains(seed) || (!claimed.contains(seed)
                && featurePrints[seed] == nil)
        }
        let clusters = (identicalMapped + sceneClusters).sorted(by: Self.clusterSort)
        return LibrarySlimmingScanResult(
            clusters: clusters,
            pendingAnalysisAssetIDs: seedPending,
            analyzedAssetCount: universe.count,
            policyVersion: thresholds.policyVersion
        )
    }

    func scan(
        assetIDs: [UUID],
        mediaKind: MediaKind,
        onProgress: LibrarySlimmingScanProgressHandler? = nil
    ) throws -> LibrarySlimmingScanResult {
        let requestedIDs = orderedSimilarityAssetIDs(assetIDs)
        let uniqueIDs = try retainingRequestedMedia(
            assetIDs: requestedIDs,
            mediaKind: mediaKind
        )
        let thresholds = thresholdReader.thresholds().clamped()
        (featureLoader as? SlimmingBudgetResetting)?
            .resetScanBudgets(forAssetCount: uniqueIDs.count)
        (embeddingLoader as? SlimmingBudgetResetting)?
            .resetScanBudgets(forAssetCount: uniqueIDs.count)

        guard !uniqueIDs.isEmpty else {
            return LibrarySlimmingScanResult(
                clusters: [],
                pendingAnalysisAssetIDs: [],
                analyzedAssetCount: 0,
                policyVersion: thresholds.policyVersion
            )
        }

        try prepareFingerprints(assetIDs: uniqueIDs, onProgress: onProgress)

        onProgress?(
            LibrarySlimmingScanProgress(phase: .clustering, completed: 0, total: 1)
        )
        let identical = try identicalScan.clusterIdenticalDuplicates(
            assetIDs: uniqueIDs,
            mediaKind: mediaKind
        )
        var claimed = Set<UUID>()
        for cluster in identical {
            claimed.formUnion(cluster.memberAssetIDs)
        }

        let vectorCandidates = uniqueIDs.filter { !claimed.contains($0) }
        let (featurePrints, embeddings, pending) = try loadVectors(
            assetIDs: vectorCandidates,
            onProgress: onProgress
        )

        let sceneModelIdentity = withPolicyVersion(
            embeddingLoader.embeddingModelIdentity() ?? .featurePrintOnly,
            policyVersion: thresholds.policyVersion
        )
        let sceneClusters = try clusterScenes(
            assetIDs: vectorCandidates,
            featurePrints: featurePrints,
            embeddings: embeddings,
            modelIdentity: sceneModelIdentity,
            thresholds: thresholds,
            onProgress: onProgress
        )

        let identicalMapped = mapIdenticalClusters(
            identical,
            mediaKind: mediaKind,
            policyVersion: thresholds.policyVersion
        )
        onProgress?(
            LibrarySlimmingScanProgress(phase: .clustering, completed: 1, total: 1)
        )

        let clusters = (identicalMapped + sceneClusters).sorted(by: Self.clusterSort)
        return LibrarySlimmingScanResult(
            clusters: clusters,
            pendingAnalysisAssetIDs: pending.sorted(),
            analyzedAssetCount: uniqueIDs.count,
            policyVersion: thresholds.policyVersion
        )
    }

    private func clusterScenes(
        assetIDs: [UUID],
        featurePrints: [UUID: [Float]],
        embeddings: [UUID: [Float]],
        modelIdentity: SlimmingVectorModelIdentity,
        thresholds: NearDuplicateSceneThresholds,
        onProgress: LibrarySlimmingScanProgressHandler?
    ) throws -> [SlimmingCluster] {
        let service = NearDuplicateSceneClusterService()
        guard thresholds.usesCaptureDayBuckets(assetCount: assetIDs.count) else {
            return service.cluster(
                featurePrints: featurePrints,
                embeddings: embeddings,
                modelIdentity: modelIdentity,
                thresholds: thresholds,
                onProgress: { completed, total in
                    onProgress?(
                        LibrarySlimmingScanProgress(
                            phase: .clustering,
                            completed: completed,
                            total: total
                        )
                    )
                }
            )
        }

        let createdAtByAsset = try loadMediaCreatedAtMs(assetIDs: assetIDs)
        var buckets: [String: [UUID]] = [:]
        for assetID in assetIDs {
            let key = SlimmingCaptureDayBucketing.bucketKey(
                mediaCreatedAtMs: createdAtByAsset[assetID],
                calendar: bucketCalendar
            )
            buckets[key, default: []].append(assetID)
        }

        let clusteringTotal = buckets.values.reduce(into: 0) { total, members in
            if members.count >= 2 {
                total += members.count
            }
        }
        var clusteringCompleted = 0
        onProgress?(
            LibrarySlimmingScanProgress(
                phase: .clustering,
                completed: 0,
                total: max(clusteringTotal, 1)
            )
        )
        var clusters: [SlimmingCluster] = []
        for key in buckets.keys.sorted() {
            guard let members = buckets[key], members.count >= 2 else { continue }
            let bucketFeaturePrints = Dictionary(uniqueKeysWithValues: members.compactMap { assetID in
                featurePrints[assetID].map { (assetID, $0) }
            })
            let bucketEmbeddings = Dictionary(uniqueKeysWithValues: members.compactMap { assetID in
                embeddings[assetID].map { (assetID, $0) }
            })
            let completedBeforeBucket = clusteringCompleted
            clusters.append(
                contentsOf: service.cluster(
                    featurePrints: bucketFeaturePrints,
                    embeddings: bucketEmbeddings,
                    modelIdentity: modelIdentity,
                    thresholds: thresholds,
                    onProgress: { completed, _ in
                        onProgress?(
                            LibrarySlimmingScanProgress(
                                phase: .clustering,
                                completed: completedBeforeBucket + completed,
                                total: max(clusteringTotal, 1)
                            )
                        )
                    }
                )
            )
            clusteringCompleted += members.count
        }
        onProgress?(
            LibrarySlimmingScanProgress(
                phase: .clustering,
                completed: max(clusteringTotal, 1),
                total: max(clusteringTotal, 1)
            )
        )
        return clusters
    }

    private func loadMediaCreatedAtMs(assetIDs: [UUID]) throws -> [UUID: Int64] {
        guard !assetIDs.isEmpty else { return [:] }
        return try database.pool.read { db in
            var result: [UUID: Int64] = [:]
            let batchSize = 512
            for offset in stride(from: 0, to: assetIDs.count, by: batchSize) {
                try autoreleasepool {
                    let keys = assetIDs[offset..<min(offset + batchSize, assetIDs.count)].map { $0.uuidString.lowercased() }
                    let placeholders = Array(repeating: "?", count: keys.count).joined(separator: ", ")
                    let rows = try Row.fetchCursor(db, sql: """
                        SELECT id, media_created_at_ms FROM asset
                        WHERE id IN (\(placeholders)) AND media_created_at_ms IS NOT NULL
                        """, arguments: StatementArguments(keys))
                    while let row = try rows.next() {
                        guard let id = UUID(uuidString: row["id"]) else { continue }
                        result[id] = row["media_created_at_ms"] as Int64
                    }
                }
            }
            return result
        }
    }

    /// Production scans only compare the requested media domain. Unknown IDs are
    /// retained for dictionary-backed unit scanners, while catalog-backed assets
    /// from the opposite domain are rejected.
    private func retainingRequestedMedia(
        assetIDs: [UUID],
        mediaKind: MediaKind
    ) throws -> [UUID] {
        guard !assetIDs.isEmpty else { return [] }
        let incompatible = try database.pool.read { db -> Set<UUID> in
            var result: Set<UUID> = []
            for offset in stride(from: 0, to: assetIDs.count, by: 512) {
                try autoreleasepool {
                    let batch = assetIDs[offset..<min(offset + 512, assetIDs.count)].map { $0.uuidString.lowercased() }
                    let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ", ")
                    let rows = try Row.fetchCursor(db,
                        sql: "SELECT id, media_kind FROM asset WHERE id IN (\(placeholders))",
                        arguments: StatementArguments(batch))
                    while let row = try rows.next() {
                        guard let kind = MediaKind(rawValue: row["media_kind"]), kind != mediaKind,
                              let id = UUID(uuidString: row["id"])
                        else { continue }
                        result.insert(id)
                    }
                }
            }
            return result
        }
        guard !incompatible.isEmpty else { return assetIDs }
        return assetIDs.filter { !incompatible.contains($0) }
    }

    private func withPolicyVersion(
        _ identity: SlimmingVectorModelIdentity,
        policyVersion: String
    ) -> SlimmingVectorModelIdentity {
        SlimmingVectorModelIdentity(
            featurePrintProvider: identity.featurePrintProvider,
            featurePrintRequestRevision: identity.featurePrintRequestRevision,
            featurePrintPreprocessingRevision: identity.featurePrintPreprocessingRevision,
            embeddingProvider: identity.embeddingProvider,
            embeddingModelID: identity.embeddingModelID,
            embeddingModelRevision: identity.embeddingModelRevision,
            embeddingPreprocessingRevision: identity.embeddingPreprocessingRevision,
            perceptualAlgoVersion: identity.perceptualAlgoVersion,
            policyVersion: policyVersion
        )
    }

    private func prepareFingerprints(
        assetIDs: [UUID],
        onProgress: LibrarySlimmingScanProgressHandler?
    ) throws {
        guard let fingerprintCompletion else { return }
        try fingerprintCompletion.validatePrerequisites(assetIDs: assetIDs)
        let total = assetIDs.count
        let batchSize = 128
        for offset in stride(from: 0, to: total, by: batchSize) {
            let indices = offset..<min(offset + batchSize, total)
            let completed = (try? fingerprintCompletion.completedAssetIDs(in: Array(assetIDs[indices]))) ?? []
            for index in indices {
                onProgress?(
                    LibrarySlimmingScanProgress(
                        phase: .preparingFingerprints,
                        completed: index,
                        total: total
                    )
                )
                let assetID = assetIDs[index]
                guard !completed.contains(assetID) else { continue }
                do {
                    _ = try fingerprintCompletion.completeAsset(assetID: assetID)
                } catch FingerprintCompletionError.photosOriginalStorageNotConfigured {
                    throw FingerprintCompletionError.photosOriginalStorageNotConfigured
                } catch {
                    continue
                }
            }
        }
        onProgress?(
            LibrarySlimmingScanProgress(
                phase: .preparingFingerprints,
                completed: total,
                total: total
            )
        )
    }

    private func loadVectors(
        assetIDs: [UUID],
        onProgress: LibrarySlimmingScanProgressHandler?
    ) throws -> (featurePrints: [UUID: [Float]], embeddings: [UUID: [Float]], pending: [UUID]) {
        var pending: [UUID] = []
        var featurePrints: [UUID: [Float]] = [:]
        var embeddings: [UUID: [Float]] = [:]

        let vectorTotal = assetIDs.count
        for (index, assetID) in assetIDs.enumerated() {
            onProgress?(
                LibrarySlimmingScanProgress(
                    phase: .loadingFeaturePrints,
                    completed: index,
                    total: vectorTotal
                )
            )
            guard let feature = try featureLoader.featureVector(assetID: assetID) else {
                pending.append(assetID)
                continue
            }
            featurePrints[assetID] = feature
        }
        onProgress?(
            LibrarySlimmingScanProgress(
                phase: .loadingFeaturePrints,
                completed: vectorTotal,
                total: vectorTotal
            )
        )

        let embeddingCandidates = assetIDs.filter { featurePrints[$0] != nil }
        let embeddingTotal = embeddingCandidates.count
        for (index, assetID) in embeddingCandidates.enumerated() {
            onProgress?(
                LibrarySlimmingScanProgress(
                    phase: .loadingEmbeddings,
                    completed: index,
                    total: embeddingTotal
                )
            )
            guard let embedding = try embeddingLoader.embedding(assetID: assetID) else {
                pending.append(assetID)
                continue
            }
            embeddings[assetID] = embedding
        }
        onProgress?(
            LibrarySlimmingScanProgress(
                phase: .loadingEmbeddings,
                completed: embeddingTotal,
                total: embeddingTotal
            )
        )
        return (featurePrints, embeddings, pending)
    }

    private func mapIdenticalClusters(
        _ identical: [IdenticalDuplicateCluster],
        mediaKind: MediaKind = .image,
        policyVersion: String
    ) -> [SlimmingCluster] {
        let identicalModelIdentity = SlimmingVectorModelIdentity(
            featurePrintProvider: nil,
            featurePrintRequestRevision: nil,
            featurePrintPreprocessingRevision: nil,
            embeddingProvider: nil,
            embeddingModelID: nil,
            embeddingModelRevision: nil,
            embeddingPreprocessingRevision: nil,
            perceptualAlgoVersion: IdenticalDuplicatePolicy.perceptualAlgoVersion(for: mediaKind),
            policyVersion: policyVersion
        )
        return identical.map { cluster -> SlimmingCluster in
            let kind: SlimmingClusterKind = switch cluster.kind {
            case .byteIdentical: .byteIdentical
            case .perceptualDuplicate: .perceptualDuplicate
            }
            let score: Double = switch cluster.kind {
            case .byteIdentical:
                1.0
            case .perceptualDuplicate:
                max(0, 1.0 - Double(cluster.score) / 64.0)
            }
            return SlimmingCluster(
                id: NearDuplicateSceneClusterService.stableClusterID(
                    kind: kind,
                    members: cluster.memberAssetIDs
                ),
                kind: kind,
                memberAssetIDs: cluster.memberAssetIDs,
                representativeAssetID: cluster.representativeAssetID,
                score: score,
                modelIdentity: identicalModelIdentity
            )
        }
    }

    private static func clusterSort(_ lhs: SlimmingCluster, _ rhs: SlimmingCluster) -> Bool {
        let leftRank = kindRank(lhs.kind)
        let rightRank = kindRank(rhs.kind)
        if leftRank != rightRank { return leftRank < rightRank }
        if lhs.memberAssetIDs.count != rhs.memberAssetIDs.count {
            return lhs.memberAssetIDs.count > rhs.memberAssetIDs.count
        }
        if lhs.score != rhs.score { return lhs.score > rhs.score }
        return lhs.representativeAssetID < rhs.representativeAssetID
    }

    private static func kindRank(_ kind: SlimmingClusterKind) -> Int {
        switch kind {
        case .byteIdentical: 0
        case .perceptualDuplicate: 1
        case .nearDuplicateScene: 2
        }
    }
}

final class BudgetedFeaturePrintSlimmingLoader: SlimmingFeatureVectorLoading, SlimmingBudgetResetting,
    @unchecked Sendable
{
    private let service: any SyncFeatureVectorLoading
    private let lock = NSLock()
    private var generationBudget = 0
    private var generationsUsed = 0

    init(service: any SyncFeatureVectorLoading) {
        self.service = service
    }

    func resetScanBudgets(forAssetCount assetCount: Int) {
        let budgets = SlimmingScanBudgetPolicy.budgets(forAssetCount: assetCount)
        lock.lock()
        generationBudget = budgets.featurePrintGenerations
        generationsUsed = 0
        lock.unlock()
    }

    func featureVector(assetID: UUID) throws -> [Float]? {
        if let cached = try service.loadCachedSync(assetID: assetID) {
            return try PersonalizedSuggestionScoringCore.decode(cached)
        }

        lock.lock()
        let allowed = generationsUsed < generationBudget
        if allowed { generationsUsed += 1 }
        lock.unlock()
        guard allowed else { return nil }

        do {
            let payload = try service.loadOrGenerateSync(assetID: assetID)
            return try PersonalizedSuggestionScoringCore.decode(payload)
        } catch {
            return nil
        }
    }
}

/// Returns embeddings only when the optional loader can supply them; otherwise nil → pending.
struct OptionalSlimmingEmbeddingLoader: SlimmingEmbeddingLoading, SlimmingBudgetResetting {
    let base: (any SlimmingEmbeddingLoading)?

    func resetScanBudgets(forAssetCount assetCount: Int) {
        (base as? SlimmingBudgetResetting)?.resetScanBudgets(forAssetCount: assetCount)
    }

    func embeddingModelIdentity() -> SlimmingVectorModelIdentity? {
        base?.embeddingModelIdentity()
    }

    func embedding(assetID: UUID) throws -> [Float]? {
        guard let base else { return nil }
        return try base.embedding(assetID: assetID)
    }
}

struct DictionarySlimmingFeatureLoader: SlimmingFeatureVectorLoading {
    let vectors: [UUID: [Float]]

    func featureVector(assetID: UUID) throws -> [Float]? {
        vectors[assetID]
    }
}

struct DictionarySlimmingEmbeddingLoader: SlimmingEmbeddingLoading {
    let vectors: [UUID: [Float]]
    let modelIdentity: SlimmingVectorModelIdentity?

    init(
        vectors: [UUID: [Float]],
        modelIdentity: SlimmingVectorModelIdentity? = nil
    ) {
        self.vectors = vectors
        self.modelIdentity = modelIdentity
    }

    func embeddingModelIdentity() -> SlimmingVectorModelIdentity? {
        modelIdentity
    }

    func embedding(assetID: UUID) throws -> [Float]? {
        vectors[assetID]
    }
}

struct LibrarySlimmingAnalysisJobSnapshot: Sendable, Equatable {
    let jobID: UUID
    let state: JobState
    let controlRequest: JobControlRequest
    let progress: JobProgress
    let result: LibrarySlimmingScanResult?
    let seedAssetIDs: [UUID]
    let scanProgress: LibrarySlimmingScanProgress?

    init(
        jobID: UUID,
        state: JobState,
        controlRequest: JobControlRequest,
        progress: JobProgress,
        result: LibrarySlimmingScanResult?,
        seedAssetIDs: [UUID] = [],
        scanProgress: LibrarySlimmingScanProgress? = nil
    ) {
        self.jobID = jobID
        self.state = state
        self.controlRequest = controlRequest
        self.progress = progress
        self.result = result
        self.seedAssetIDs = seedAssetIDs
        self.scanProgress = scanProgress
    }
}

struct LibrarySlimmingAnalysisJobSummary: Sendable, Equatable, Identifiable {
    var id: UUID { jobID }
    let jobID: UUID
    let mode: LibrarySlimmingAnalyzeMode
    let mediaKind: MediaKind
    let state: JobState
    let controlRequest: JobControlRequest
    let progress: JobProgress
    let attempts: Int
    let maxAttempts: Int
    let memberCount: Int
    let seedCount: Int
    let clusterCount: Int
    let hasResult: Bool
    let createdAtMs: Int64
    let updatedAtMs: Int64
    let sourceNames: [String]
    let lastErrorCode: JobSafeErrorCode?
    let scanProgress: LibrarySlimmingScanProgress?

    init(
        jobID: UUID,
        mode: LibrarySlimmingAnalyzeMode,
        mediaKind: MediaKind = .image,
        state: JobState,
        controlRequest: JobControlRequest,
        progress: JobProgress,
        attempts: Int,
        maxAttempts: Int,
        memberCount: Int,
        seedCount: Int,
        clusterCount: Int,
        hasResult: Bool,
        createdAtMs: Int64,
        updatedAtMs: Int64,
        sourceNames: [String] = [],
        lastErrorCode: JobSafeErrorCode? = nil,
        scanProgress: LibrarySlimmingScanProgress? = nil
    ) {
        self.jobID = jobID
        self.mode = mode
        self.mediaKind = mediaKind
        self.state = state
        self.controlRequest = controlRequest
        self.progress = progress
        self.attempts = attempts
        self.maxAttempts = maxAttempts
        self.memberCount = memberCount
        self.seedCount = seedCount
        self.clusterCount = clusterCount
        self.hasResult = hasResult
        self.createdAtMs = createdAtMs
        self.updatedAtMs = updatedAtMs
        self.sourceNames = sourceNames
        self.lastErrorCode = lastErrorCode
        self.scanProgress = scanProgress
    }
}

enum LibrarySlimmingClusterReviewDisposition: String, Codable, Sendable, Equatable {
    case confirmed
    case ignored
}

protocol LibrarySlimmingAnalysisJobPort: Sendable {
    func enqueue(
        mode: LibrarySlimmingAnalyzeMode,
        assetIDs: [UUID],
        seedAssetIDs: [UUID]
    ) throws -> LibrarySlimmingAnalysisJobSnapshot
    func enqueue(
        mode: LibrarySlimmingAnalyzeMode,
        assetIDs: [UUID],
        seedAssetIDs: [UUID],
        mediaKind: MediaKind
    ) throws -> LibrarySlimmingAnalysisJobSnapshot
    func runPending() throws
    func pause(jobID: UUID) throws -> LibrarySlimmingAnalysisJobSnapshot
    func resume(jobID: UUID) throws -> LibrarySlimmingAnalysisJobSnapshot
    func snapshot(jobID: UUID) throws -> LibrarySlimmingAnalysisJobSnapshot
    func latestActiveOrCompleted() throws -> LibrarySlimmingAnalysisJobSnapshot?
    func listJobs() throws -> [LibrarySlimmingAnalysisJobSummary]
    func listJobs(mediaKind: MediaKind) throws -> [LibrarySlimmingAnalysisJobSummary]
    func clusterReviewDispositions(
        jobID: UUID
    ) throws -> [UUID: LibrarySlimmingClusterReviewDisposition]
    func setClusterReviewDisposition(
        jobID: UUID,
        clusterID: UUID,
        disposition: LibrarySlimmingClusterReviewDisposition?
    ) throws
    func delete(jobID: UUID) throws
}

extension LibrarySlimmingAnalysisJobPort {
    func enqueue(
        mode: LibrarySlimmingAnalyzeMode,
        assetIDs: [UUID],
        seedAssetIDs: [UUID],
        mediaKind _: MediaKind
    ) throws -> LibrarySlimmingAnalysisJobSnapshot {
        try enqueue(mode: mode, assetIDs: assetIDs, seedAssetIDs: seedAssetIDs)
    }

    func listJobs(mediaKind: MediaKind) throws -> [LibrarySlimmingAnalysisJobSummary] {
        try listJobs().filter { $0.mediaKind == mediaKind }
    }

    func clusterReviewDispositions(
        jobID _: UUID
    ) throws -> [UUID: LibrarySlimmingClusterReviewDisposition] {
        [:]
    }

    func setClusterReviewDisposition(
        jobID _: UUID,
        clusterID _: UUID,
        disposition _: LibrarySlimmingClusterReviewDisposition?
    ) throws {}
}

enum LibrarySlimmingAnalysisJobFactory {
    static let kind = "librarySlimming.analysis.v1"
    static let payloadVersion = 1
    static let checkpointVersion = 1
    static let priority = 10
    static let maxAttempts = 10
    static let fingerprintBatchSize = 16
    static let completedFingerprintBatchSize = 512
    static let vectorBatchSize = 16
    static let vectorCheckpointVisitLimit = 128
    static let automaticCompletionPasses = 3
    static let leaseDurationMs: Int64 = 10 * 60 * 1_000

    struct Payload: Codable, Sendable, Equatable {
        let mode: LibrarySlimmingAnalyzeMode
        let mediaKind: MediaKind
        let originalVideoDigestPolicy: String?

        init(mode: LibrarySlimmingAnalyzeMode, mediaKind: MediaKind = .image,
            originalVideoDigestPolicy: String? = nil) {
            self.mode = mode
            self.mediaKind = mediaKind
            self.originalVideoDigestPolicy = originalVideoDigestPolicy
        }

        private enum CodingKeys: String, CodingKey {
            case mode
            case mediaKind
            case originalVideoDigestPolicy
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            mode = try values.decode(LibrarySlimmingAnalyzeMode.self, forKey: .mode)
            mediaKind = try values.decodeIfPresent(MediaKind.self, forKey: .mediaKind) ?? .image
            originalVideoDigestPolicy = try values.decodeIfPresent(String.self, forKey: .originalVideoDigestPolicy)
            if let originalVideoDigestPolicy, ![OriginalVideoDigestService.policy, OriginalVideoDigestService.analysisPolicy].contains(originalVideoDigestPolicy) {
                throw DecodingError.dataCorruptedError(forKey: .originalVideoDigestPolicy, in: values,
                    debugDescription: "unsupported original video digest policy")
            }
        }
    }

    enum Phase: String, Codable, Sendable {
        case fingerprints
        case vectors
        case clustering
    }

    struct Checkpoint: Codable, Sendable, Equatable {
        var phase: Phase
        var nextOrdinal: Int
        var completionPass: Int
        var completedFloor: Int
        var scanProgress: LibrarySlimmingScanProgress? = nil

        func presentation(memberCount: Int) -> LibrarySlimmingScanProgress {
            var value: LibrarySlimmingScanProgress
            switch phase {
            case .fingerprints:
                value = scanProgress ?? .init(
                    phase: .preparingFingerprints,
                    completed: min(nextOrdinal, memberCount),
                    total: memberCount
                )
            case .vectors:
                value = .init(
                    phase: .loadingFeaturePrints,
                    completed: min(nextOrdinal, memberCount),
                    total: memberCount
                )
            case .clustering:
                value = scanProgress ?? .init(phase: .clustering, completed: 0, total: 1)
            }
            value.completionPass = completionPass
            return value
        }
    }

    static func makeCommand(
        jobID: UUID,
        mode: LibrarySlimmingAnalyzeMode,
        mediaKind: MediaKind = .image,
        notBeforeMs: Int64
    ) throws -> EnqueueJobCommand {
        // Each analysis is an independent durable record. No coalescing key
        // so multiple history / in-flight jobs can coexist without cancelling
        // each other; claim/execute still serializes work via the job queue.
        EnqueueJobCommand(
            id: jobID,
            kind: kind,
            payloadVersion: payloadVersion,
            payload: try JSONEncoder().encode(Payload(mode: mode, mediaKind: mediaKind,
                originalVideoDigestPolicy: mediaKind == .video ? OriginalVideoDigestService.analysisPolicy : nil)),
            sourceID: nil,
            coalescingKey: nil,
            priority: priority,
            maxAttempts: maxAttempts,
            notBeforeMs: notBeforeMs
        )
    }

    static func decodePayload(_ data: Data) throws -> Payload {
        try JSONDecoder().decode(Payload.self, from: data)
    }

    static func decodeCheckpoint(_ checkpoint: JobCheckpoint?) throws -> Checkpoint {
        guard let checkpoint else {
            return Checkpoint(
                phase: .fingerprints,
                nextOrdinal: 0,
                completionPass: 1,
                completedFloor: 0
            )
        }
        guard checkpoint.version == checkpointVersion else {
            throw JobQueueError.unsupportedCheckpointVersion(
                kind: kind,
                version: checkpoint.version
            )
        }
        return try JSONDecoder().decode(Checkpoint.self, from: checkpoint.data)
    }

    static func encodeCheckpoint(_ value: Checkpoint) throws -> JobCheckpoint {
        JobCheckpoint(version: checkpointVersion, data: try JSONEncoder().encode(value))
    }
}

struct LibrarySlimmingAnalysisService: LibrarySlimmingAnalysisJobPort {
    private let history = CatalogReadSnapshotCache<[LibrarySlimmingAnalysisJobSummary]>()
    let database: CatalogDatabase
    let queue: GRDBJobQueue
    let clock: any JobClock
    private let leaseDurationMs: Int64
    private let coordinator: JobExecutionCoordinator
    private let fingerprintCompletion: any FingerprintCompletionPort

    init(
        database: CatalogDatabase,
        queue: GRDBJobQueue,
        fingerprintCompletion: any FingerprintCompletionPort,
        featureLoader: any SlimmingFeatureVectorLoading,
        embeddingLoader: any SlimmingEmbeddingLoading,
        scanner: any LibrarySlimmingScanPort,
        clock: any JobClock,
        leaseDurationMs: Int64 = LibrarySlimmingAnalysisJobFactory.leaseDurationMs
    ) {
        self.database = database
        self.queue = queue
        self.clock = clock
        self.leaseDurationMs = leaseDurationMs
        self.fingerprintCompletion = fingerprintCompletion
        let handler = LibrarySlimmingAnalysisHandler(
            database: database,
            queue: queue,
            fingerprintCompletion: fingerprintCompletion,
            featureLoader: featureLoader,
            embeddingLoader: embeddingLoader,
            scanner: scanner,
            clock: clock,
            leaseDurationMs: leaseDurationMs
        )
        coordinator = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [handler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )
    }

    func enqueue(
        mode: LibrarySlimmingAnalyzeMode,
        assetIDs: [UUID],
        seedAssetIDs: [UUID]
    ) throws -> LibrarySlimmingAnalysisJobSnapshot {
        try enqueue(
            mode: mode,
            assetIDs: assetIDs,
            seedAssetIDs: seedAssetIDs,
            mediaKind: .image
        )
    }

    func enqueue(
        mode: LibrarySlimmingAnalyzeMode,
        assetIDs: [UUID],
        seedAssetIDs: [UUID],
        mediaKind: MediaKind
    ) throws -> LibrarySlimmingAnalysisJobSnapshot {
        let seeds = Set(seedAssetIDs)
        let members = Set(assetIDs).union(seeds).sorted()
        guard !members.isEmpty else {
            throw FingerprintCompletionError.notFound
        }
        try fingerprintCompletion.validatePrerequisites(assetIDs: members)
        let jobID = UUID()
        let nowMs = clock.nowMs
        let command = try LibrarySlimmingAnalysisJobFactory.makeCommand(
            jobID: jobID,
            mode: mode,
            mediaKind: mediaKind,
            notBeforeMs: nowMs
        )
        try database.pool.write { db in
            // The resumable job and its frozen analysis universe are one
            // durable unit. A crash must never expose a claimable empty job.
            try JobInsertInTransaction.insertPendingJob(db, command: command, nowMs: nowMs)
            let jobKey = jobID.uuidString.lowercased()
            let batchSize = 256
            for offset in stride(from: 0, to: members.count, by: batchSize) {
                try autoreleasepool {
                    let ordinals = offset..<min(offset + batchSize, members.count)
                    let values = Array(repeating: "(?, ?, ?)", count: ordinals.count).joined(separator: ", ")
                    var arguments: [(any DatabaseValueConvertible)?] = []
                    arguments.reserveCapacity(ordinals.count * 3 + 2)
                    for ordinal in ordinals {
                        let assetID = members[ordinal]
                        arguments += [assetID.uuidString.lowercased(), ordinal, seeds.contains(assetID) ? 1 : 0]
                    }
                    arguments += [jobKey, mediaKind.rawValue]
                    let insert = try db.cachedStatement(sql: """
                        WITH requested(asset_id, ordinal, is_seed) AS (VALUES \(values))
                        INSERT INTO library_slimming_scan_member (job_id, asset_id, ordinal, is_seed)
                        SELECT ?, a.id, r.ordinal, r.is_seed
                        FROM requested r
                        CROSS JOIN asset a ON a.id = r.asset_id
                        WHERE a.media_kind = ?
                        """)
                    try insert.execute(arguments: StatementArguments(arguments))
                    guard db.changesCount == ordinals.count else {
                        throw FingerprintCompletionError.ineligible
                    }
                }
            }
        }
        return try snapshot(jobID: jobID)
    }

    func runPending() throws {
        try queue.recoverExpiredRunningJobs()
        try reconcileActiveRetryBudgets()
        try queue.settleRetryableJobs()
        let claim = ClaimNextInput(
            owner: "imageall-library-slimming-analysis-\(UUID().uuidString.lowercased())",
            leaseDurationMs: leaseDurationMs,
            allowedKinds: [LibrarySlimmingAnalysisJobFactory.kind]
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

    func pause(jobID: UUID) throws -> LibrarySlimmingAnalysisJobSnapshot {
        _ = try queue.applyStateCommand(
            JobStateCommand(jobID: jobID, operation: .pause)
        )
        return try snapshot(jobID: jobID)
    }

    func resume(jobID: UUID) throws -> LibrarySlimmingAnalysisJobSnapshot {
        try queue.recoverExpiredRunningJobs()
        try reconcileActiveRetryBudgets(jobID: jobID)
        let current = try queue.fetchJob(id: jobID)
        if current.state == .pending, current.attempts < current.maxAttempts {
            return try snapshot(jobID: jobID)
        }
        _ = try queue.applyStateCommand(
            JobStateCommand(
                jobID: jobID,
                operation: .resume(notBeforeMs: clock.nowMs)
            )
        )
        return try snapshot(jobID: jobID)
    }

    func snapshot(jobID: UUID) throws -> LibrarySlimmingAnalysisJobSnapshot {
        let job = try queue.fetchJob(id: jobID)
        let persisted = try database.pool.read { db -> (LibrarySlimmingScanResult?, [UUID]) in
            let result: LibrarySlimmingScanResult?
            if let data: Data = try Data.fetchOne(
                db,
                sql: "SELECT result_json FROM library_slimming_scan_result WHERE job_id = ?",
                arguments: [jobID.uuidString.lowercased()]
            ) {
                result = try JSONDecoder().decode(LibrarySlimmingScanResult.self, from: data)
            } else {
                result = nil
            }
            let rawSeedIDs = try String.fetchAll(
                db,
                sql: """
                SELECT asset_id
                FROM library_slimming_scan_member
                WHERE job_id = ? AND is_seed = 1
                ORDER BY ordinal ASC
                """,
                arguments: [jobID.uuidString.lowercased()]
            )
            return (result, rawSeedIDs.compactMap { UUID(uuidString: $0) })
        }
        return LibrarySlimmingAnalysisJobSnapshot(
            jobID: job.id,
            state: job.state,
            controlRequest: job.controlRequest,
            progress: job.progress,
            result: persisted.0,
            seedAssetIDs: persisted.1,
            scanProgress: job.state == .completed ? nil
                : try LibrarySlimmingAnalysisJobFactory.decodeCheckpoint(job.checkpoint)
                    .presentation(memberCount: max(0, ((job.progress.total ?? 1) - 1) / 2))
        )
    }

    func latestActiveOrCompleted() throws -> LibrarySlimmingAnalysisJobSnapshot? {
        let jobID = try database.pool.read { db -> UUID? in
            guard let raw: String = try String.fetchOne(
                db,
                sql: """
                SELECT id
                FROM job
                WHERE kind = ?
                ORDER BY
                    CASE WHEN state IN ('pending', 'running', 'paused', 'retryableFailed')
                        THEN 0 ELSE 1 END,
                    updated_at_ms DESC,
                    id DESC
                LIMIT 1
                """,
                arguments: [LibrarySlimmingAnalysisJobFactory.kind]
            ) else {
                return nil
            }
            return UUID(uuidString: raw)
        }
        guard let jobID else { return nil }
        return try snapshot(jobID: jobID)
    }

    func listJobs() throws -> [LibrarySlimmingAnalysisJobSummary] {
        try queue.recoverExpiredRunningJobs()
        try reconcileActiveRetryBudgets()
        // Lease recovery and retry reconciliation are time dependent, even on cache hits.
        return try history.fetch(from: database.pool) { db in
            let sourceRows = try Row.fetchAll(
                db,
                sql: """
                SELECT
                    member.job_id AS job_id,
                    source.display_name AS display_name,
                    MIN(member.ordinal) AS first_ordinal
                FROM library_slimming_scan_member member
                INNER JOIN asset ON asset.id = member.asset_id
                INNER JOIN source ON source.id = asset.source_id
                INNER JOIN job ON job.id = member.job_id
                WHERE job.kind = ?
                GROUP BY member.job_id, source.id, source.display_name
                ORDER BY member.job_id, first_ordinal, source.id
                """,
                arguments: [LibrarySlimmingAnalysisJobFactory.kind]
            )
            var sourceNamesByJobID: [String: [String]] = [:]
            for sourceRow in sourceRows {
                let jobID: String = sourceRow["job_id"]
                let displayName: String = sourceRow["display_name"]
                sourceNamesByJobID[jobID, default: []].append(displayName)
            }

            let rows = try Row.fetchCursor(
                db,
                sql: """
                SELECT
                    job.id AS id,
                    job.payload AS payload,
                    job.checkpoint AS checkpoint,
                    job.state AS state,
                    job.control_request AS control_request,
                    job.progress_completed AS progress_completed,
                    job.progress_total AS progress_total,
                    job.attempts AS attempts,
                    job.max_attempts AS max_attempts,
                    job.last_error_code AS last_error_code,
                    job.created_at_ms AS created_at_ms,
                    job.updated_at_ms AS updated_at_ms,
                    (
                        SELECT COUNT(*)
                        FROM library_slimming_scan_member m
                        WHERE m.job_id = job.id
                    ) AS member_count,
                    (
                        SELECT COUNT(*)
                        FROM library_slimming_scan_member m
                        WHERE m.job_id = job.id AND m.is_seed = 1
                    ) AS seed_count
                FROM job
                WHERE job.kind = ?
                ORDER BY job.created_at_ms DESC, job.id DESC
                """,
                arguments: [LibrarySlimmingAnalysisJobFactory.kind]
            )
            // Keep large result blobs out of the history sort and release each
            // decoded result before reading the next one in this snapshot.
            let lookup = try db.cachedStatement(
                sql: "SELECT result_json FROM library_slimming_scan_result WHERE job_id = ?"
            )
            var summaries: [LibrarySlimmingAnalysisJobSummary] = []
            while let row = try rows.next() {
                let summary = try autoreleasepool { () throws -> LibrarySlimmingAnalysisJobSummary in
                    let rawID: String = row["id"]
                    guard let jobID = UUID(uuidString: rawID) else {
                        throw JobQueueError.unknownPersistedRawValue(field: "id", value: rawID)
                    }
                    let payloadData: Data = row["payload"]
                    let payload = try LibrarySlimmingAnalysisJobFactory.decodePayload(payloadData)
                    let checkpointData: Data? = row["checkpoint"]
                    let checkpoint = try checkpointData.map {
                        try JSONDecoder().decode(LibrarySlimmingAnalysisJobFactory.Checkpoint.self, from: $0)
                    }
                    let resultData = try Data.fetchOne(lookup, arguments: [rawID])
                    let clusterCount: Int
                    if let resultData,
                       let result = try? JSONDecoder().decode(
                           LibrarySlimmingScanResult.self,
                           from: resultData
                       )
                    {
                        clusterCount = result.clusters.count
                    } else {
                        clusterCount = 0
                    }
                    return LibrarySlimmingAnalysisJobSummary(
                        jobID: jobID,
                        mode: payload.mode,
                        mediaKind: payload.mediaKind,
                        state: try JobPersistenceMapping.jobState(from: row["state"]),
                        controlRequest: try JobPersistenceMapping.controlRequest(
                            from: row["control_request"]
                        ),
                        progress: JobProgress(
                            completed: row["progress_completed"],
                            total: row["progress_total"]
                        ),
                        attempts: row["attempts"],
                        maxAttempts: row["max_attempts"],
                        memberCount: row["member_count"],
                        seedCount: row["seed_count"],
                        clusterCount: clusterCount,
                        hasResult: resultData != nil,
                        createdAtMs: row["created_at_ms"],
                        updatedAtMs: row["updated_at_ms"],
                        sourceNames: sourceNamesByJobID[rawID, default: []],
                        lastErrorCode: try (row["last_error_code"] as String?).map {
                            try JobSafeErrorCode(persisted: $0)
                        },
                        scanProgress: checkpoint?.presentation(memberCount: row["member_count"])
                    )
                }
                summaries.append(summary)
            }
            return summaries
        }
    }

    func listJobs(mediaKind: MediaKind) throws -> [LibrarySlimmingAnalysisJobSummary] {
        try listJobs().filter { $0.mediaKind == mediaKind }
    }

    func clusterReviewDispositions(
        jobID: UUID
    ) throws -> [UUID: LibrarySlimmingClusterReviewDisposition] {
        try database.pool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT cluster_id, disposition
                FROM library_slimming_cluster_review
                WHERE job_id = ?
                ORDER BY updated_at_ms DESC, cluster_id ASC
                """,
                arguments: [jobID.uuidString.lowercased()]
            )
            var dispositions: [UUID: LibrarySlimmingClusterReviewDisposition] = [:]
            for row in rows {
                let rawClusterID: String = row["cluster_id"]
                let rawDisposition: String = row["disposition"]
                guard let clusterID = UUID(uuidString: rawClusterID),
                      let disposition = LibrarySlimmingClusterReviewDisposition(
                          rawValue: rawDisposition
                      )
                else {
                    throw JobQueueError.unknownPersistedRawValue(
                        field: "library_slimming_cluster_review",
                        value: "\(rawClusterID):\(rawDisposition)"
                    )
                }
                dispositions[clusterID] = disposition
            }
            return dispositions
        }
    }

    func setClusterReviewDisposition(
        jobID: UUID,
        clusterID: UUID,
        disposition: LibrarySlimmingClusterReviewDisposition?
    ) throws {
        try database.pool.write { db in
            let normalizedJobID = jobID.uuidString.lowercased()
            let exists = try Int.fetchOne(
                db,
                sql: "SELECT EXISTS(SELECT 1 FROM job WHERE id = ? AND kind = ?)",
                arguments: [normalizedJobID, LibrarySlimmingAnalysisJobFactory.kind]
            ) == 1
            guard exists else {
                throw JobQueueError.jobNotFound(jobID)
            }
            let normalizedClusterID = clusterID.uuidString.lowercased()
            if let disposition {
                try db.execute(
                    sql: """
                    INSERT INTO library_slimming_cluster_review (
                        job_id, cluster_id, disposition, updated_at_ms
                    ) VALUES (?, ?, ?, ?)
                    ON CONFLICT(job_id, cluster_id) DO UPDATE SET
                        disposition = excluded.disposition,
                        updated_at_ms = excluded.updated_at_ms
                    """,
                    arguments: [
                        normalizedJobID,
                        normalizedClusterID,
                        disposition.rawValue,
                        clock.nowMs,
                    ]
                )
            } else {
                try db.execute(
                    sql: """
                    DELETE FROM library_slimming_cluster_review
                    WHERE job_id = ? AND cluster_id = ?
                    """,
                    arguments: [normalizedJobID, normalizedClusterID]
                )
            }
        }
    }

    private func reconcileActiveRetryBudgets(jobID: UUID? = nil) throws {
        var filterArguments: [DatabaseValueConvertible] = [
            LibrarySlimmingAnalysisJobFactory.kind,
            LibrarySlimmingAnalysisJobFactory.maxAttempts,
        ]
        let jobFilter: String
        if let jobID {
            jobFilter = "AND id = ?"
            filterArguments.append(jobID.uuidString.lowercased())
        } else {
            jobFilter = ""
        }
        let needsUpgrade = try database.pool.read { db in
            try Int.fetchOne(
                db,
                sql: """
                SELECT EXISTS(
                    SELECT 1
                    FROM job
                    WHERE kind = ?
                        AND state IN ('pending', 'running', 'paused', 'retryableFailed')
                        AND max_attempts < ?
                        \(jobFilter)
                )
                """,
                arguments: StatementArguments(filterArguments)
            ) == 1
        }
        guard needsUpgrade else { return }

        try database.pool.write { db in
            let arguments = [LibrarySlimmingAnalysisJobFactory.maxAttempts] + filterArguments
            try db.execute(
                sql: """
                UPDATE job
                SET max_attempts = ?
                WHERE kind = ?
                    AND state IN ('pending', 'running', 'paused', 'retryableFailed')
                    AND max_attempts < ?
                    \(jobFilter)
                """,
                arguments: StatementArguments(arguments)
            )
        }
    }

    func delete(jobID: UUID) throws {
        let deleted = try database.pool.write { db -> Int in
            let state: String? = try String.fetchOne(
                db,
                sql: "SELECT state FROM job WHERE id = ? AND kind = ?",
                arguments: [
                    jobID.uuidString.lowercased(),
                    LibrarySlimmingAnalysisJobFactory.kind,
                ]
            )
            guard let state else {
                throw JobQueueError.jobNotFound(jobID)
            }
            guard state != JobState.running.rawValue else {
                throw JobQueueError.invalidTransition(
                    currentState: .running,
                    operation: "delete"
                )
            }
            try db.execute(
                sql: "DELETE FROM job WHERE id = ? AND kind = ? AND state != ?",
                arguments: [
                    jobID.uuidString.lowercased(),
                    LibrarySlimmingAnalysisJobFactory.kind,
                    JobState.running.rawValue,
                ]
            )
            return db.changesCount
        }
        guard deleted > 0 else {
            throw JobQueueError.jobNotFound(jobID)
        }
    }
}

private struct LibrarySlimmingAnalysisHandler: LeaseBoundJobHandler {
    let database: CatalogDatabase
    let queue: GRDBJobQueue
    let fingerprintCompletion: any FingerprintCompletionPort
    let featureLoader: any SlimmingFeatureVectorLoading
    let embeddingLoader: any SlimmingEmbeddingLoading
    let scanner: any LibrarySlimmingScanPort
    let clock: any JobClock
    let leaseDurationMs: Int64

    var kind: String { LibrarySlimmingAnalysisJobFactory.kind }
    var supportedPayloadVersions: Set<Int> { [LibrarySlimmingAnalysisJobFactory.payloadVersion] }
    var supportedCheckpointVersions: Set<Int> {
        [LibrarySlimmingAnalysisJobFactory.checkpointVersion]
    }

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
        guard payloadVersion == LibrarySlimmingAnalysisJobFactory.payloadVersion else {
            return failure(checkpoint: checkpoint)
        }
        do {
            let payload = try LibrarySlimmingAnalysisJobFactory.decodePayload(payload)
            var state = try LibrarySlimmingAnalysisJobFactory.decodeCheckpoint(checkpoint)
            let total = try memberCount(jobID: lease.jobID)
            let progressTotal = total * 2 + 1
            let fingerprintBatchSize = LibrarySlimmingAnalysisJobFactory.fingerprintBatchSize
            var fingerprintReadLimit = fingerprintBatchSize
            let vectorCheckpointInterval = Duration.milliseconds(min(250, max(1, leaseDurationMs / 3)))
            var vectorCheckpointDeadline = ContinuousClock.now.advanced(by: vectorCheckpointInterval)
            var vectorVisitsSinceCheckpoint = 0

            while true {
                if try queue.controlRequest(forLease: lease) != .none {
                    return JobHandlerExecutionResult(
                        outcome: .continue,
                        checkpoint: try LibrarySlimmingAnalysisJobFactory.encodeCheckpoint(state),
                        progress: progress(state: state, total: total, progressTotal: progressTotal)
                    )
                }
                switch state.phase {
                case .fingerprints:
                    let batch = try memberBatch(
                        jobID: lease.jobID,
                        fromOrdinal: state.nextOrdinal,
                        limit: fingerprintReadLimit
                    )
                    if batch.isEmpty {
                        state.phase = .vectors
                        state.scanProgress = nil
                        state.nextOrdinal = 0
                        vectorCheckpointDeadline = ContinuousClock.now.advanced(by: vectorCheckpointInterval)
                        vectorVisitsSinceCheckpoint = 0
                        (featureLoader as? SlimmingBudgetResetting)?
                            .resetScanBudgets(forAssetCount: total)
                        (embeddingLoader as? SlimmingBudgetResetting)?
                            .resetScanBudgets(forAssetCount: total)
                        continue
                    }
                    // Explicit video analysis still checks the independent original-byte evidence.
                    let completed: Set<UUID> = payload.originalVideoDigestPolicy == nil
                        ? ((try? fingerprintCompletion.completedAssetIDs(in: batch.map(\.assetID))) ?? [])
                        : []
                    let processed: ArraySlice<Member>
                    if let firstPending = batch.firstIndex(where: { !completed.contains($0.assetID) }) {
                        // A warm prefix can settle immediately. A batch beginning with real
                        // work keeps the original replay and cancellation boundary.
                        processed = batch.prefix(firstPending > 0 ? firstPending : fingerprintBatchSize)
                        fingerprintReadLimit = fingerprintBatchSize
                    } else {
                        processed = batch[...]
                        fingerprintReadLimit = LibrarySlimmingAnalysisJobFactory.completedFingerprintBatchSize
                    }
                    state.scanProgress = nil
                    for member in processed where !completed.contains(member.assetID) {
                        state.nextOrdinal = member.ordinal
                        let currentCheckpoint = try LibrarySlimmingAnalysisJobFactory.encodeCheckpoint(state)
                        let currentProgress = progress(state: state, total: total, progressTotal: progressTotal)
                        let heartbeat = LibrarySlimmingAnalysisLeaseHeartbeat(queue: queue, clock: clock,
                            lease: lease, checkpoint: currentCheckpoint, progress: currentProgress,
                            leaseDurationMs: leaseDurationMs)
                        heartbeat.start()
                        defer { heartbeat.stop() }
                        do {
                            if payload.originalVideoDigestPolicy != nil {
                                try fingerprintCompletion.completeExplicitAnalysisAsset(assetID: member.assetID,
                                    includePhotosOriginals: payload.originalVideoDigestPolicy == OriginalVideoDigestService.analysisPolicy
                                        && state.completionPass == 1,
                                    checkCancellation: {
                                        switch heartbeat.status() {
                                        case .active:
                                            if try queue.controlRequest(forLease: lease) != .none { throw CancellationError() }
                                        case .settled: throw CancellationError()
                                        case let .failed(error): throw error
                                        }
                                    }, onByteProgress: { completedBytes, totalBytes in
                                        heartbeat.report(.init(phase: .preparingFingerprints,
                                            completed: member.ordinal, total: total,
                                            completedBytes: completedBytes, totalBytes: totalBytes))
                                    })
                            } else {
                                _ = try fingerprintCompletion.completeAsset(assetID: member.assetID)
                            }
                        } catch is CancellationError {
                            heartbeat.stop()
                            let settled: Bool
                            switch heartbeat.status() {
                            case .settled: settled = true
                            case .active: settled = false
                            case let .failed(error): throw error
                            }
                            return JobHandlerExecutionResult(outcome: .continue,
                                checkpoint: currentCheckpoint, progress: currentProgress, settledByHandler: settled)
                        } catch FingerprintCompletionError.photosOriginalStorageNotConfigured {
                            throw FingerprintCompletionError.photosOriginalStorageNotConfigured
                        } catch {
                            // Ineligible/changed assets retain no new original evidence.
                        }
                        heartbeat.stop()
                        switch heartbeat.status() {
                        case .active: break
                        case .settled:
                            return JobHandlerExecutionResult(outcome: .continue,
                                checkpoint: currentCheckpoint, progress: currentProgress, settledByHandler: true)
                        case let .failed(error): throw error
                        }
                    }
                    state.nextOrdinal = (processed.last?.ordinal ?? state.nextOrdinal) + 1
                    if let settled = try commitProgress(
                        lease: lease,
                        state: state,
                        total: total,
                        progressTotal: progressTotal
                    ) {
                        return settled
                    }
                case .vectors:
                    let batch = try memberBatch(
                        jobID: lease.jobID,
                        fromOrdinal: state.nextOrdinal,
                        limit: LibrarySlimmingAnalysisJobFactory.vectorBatchSize
                    )
                    if batch.isEmpty {
                        state.phase = .clustering
                        state.nextOrdinal = 0
                        if let settled = try commitProgress(
                            lease: lease,
                            state: state,
                            total: total,
                            progressTotal: progressTotal
                        ) {
                            return settled
                        }
                        continue
                    }
                    for member in batch {
                        guard (try? featureLoader.featureVector(assetID: member.assetID)) != nil else {
                            continue
                        }
                        _ = try? embeddingLoader.embedding(assetID: member.assetID)
                    }
                    state.nextOrdinal = (batch.last?.ordinal ?? state.nextOrdinal) + 1
                    vectorVisitsSinceCheckpoint += batch.count
                    // Poll the lease at the original input boundaries. Cache fills are
                    // already durable, so progress can share a bounded checkpoint window.
                    if vectorVisitsSinceCheckpoint >= LibrarySlimmingAnalysisJobFactory.vectorCheckpointVisitLimit
                        || ContinuousClock.now >= vectorCheckpointDeadline
                    {
                        if let settled = try commitProgress(
                            lease: lease,
                            state: state,
                            total: total,
                            progressTotal: progressTotal
                        ) {
                            return settled
                        }
                        vectorCheckpointDeadline = ContinuousClock.now.advanced(by: vectorCheckpointInterval)
                        vectorVisitsSinceCheckpoint = 0
                    }
                case .clustering:
                    state.scanProgress = nil
                    if let settled = try commitProgress(
                        lease: lease,
                        state: state,
                        total: total,
                        progressTotal: progressTotal
                    ) {
                        return settled
                    }
                    let (assetIDs, seeds) = try allMemberIDs(jobID: lease.jobID)
                    let clusteringCheckpoint =
                        try LibrarySlimmingAnalysisJobFactory.encodeCheckpoint(state)
                    let clusteringProgress = progress(
                        state: state,
                        total: total,
                        progressTotal: progressTotal
                    )
                    let heartbeat = LibrarySlimmingAnalysisLeaseHeartbeat(
                        queue: queue,
                        clock: clock,
                        lease: lease,
                        checkpoint: clusteringCheckpoint,
                        progress: clusteringProgress,
                        leaseDurationMs: leaseDurationMs
                    )
                    heartbeat.start()
                    let scanProgress: LibrarySlimmingScanProgressHandler = { progress in
                        heartbeat.report(progress)
                    }
                    var result: LibrarySlimmingScanResult
                    do {
                        if payload.mode == .seeds {
                            result = try scanner.scanSeeds(
                                seedAssetIDs: seeds,
                                universeAssetIDs: assetIDs,
                                mediaKind: payload.mediaKind,
                                onProgress: scanProgress
                            )
                        } else {
                            result = try scanner.scan(
                                assetIDs: assetIDs,
                                mediaKind: payload.mediaKind,
                                onProgress: scanProgress
                            )
                        }
                    } catch {
                        heartbeat.stop()
                        throw error
                    }
                    heartbeat.stop()
                    switch heartbeat.status() {
                    case .active:
                        break
                    case .settled:
                        return JobHandlerExecutionResult(
                            outcome: .continue,
                            checkpoint: clusteringCheckpoint,
                            progress: clusteringProgress,
                            settledByHandler: true
                        )
                    case let .failed(error):
                        throw error
                    }
                    if !result.pendingAnalysisAssetIDs.isEmpty,
                       state.completionPass
                        < LibrarySlimmingAnalysisJobFactory.automaticCompletionPasses
                    {
                        fingerprintReadLimit = fingerprintBatchSize
                        state = .init(
                            phase: .fingerprints,
                            nextOrdinal: 0,
                            completionPass: state.completionPass + 1,
                            completedFloor: total * 2
                        )
                        if let settled = try commitProgress(
                            lease: lease,
                            state: state,
                            total: total,
                            progressTotal: progressTotal
                        ) {
                            return settled
                        }
                        continue
                    }
                    if payload.originalVideoDigestPolicy == OriginalVideoDigestService.analysisPolicy {
                        result.photosOriginalVideoSummary = try PhotosOriginalVideoDigestService.summary(
                            database: database, assetIDs: assetIDs)
                    }
                    let encodedResult = try JSONEncoder().encode(result)
                    let finalCheckpoint = try LibrarySlimmingAnalysisJobFactory.encodeCheckpoint(state)
                    let finalProgress = JobProgress(
                        completed: progressTotal,
                        total: progressTotal
                    )
                    _ = try queue.commitLeaseProtectedBatch(
                        input: SafeBatchCommitInput(
                            lease: lease,
                            outcome: .completed,
                            checkpoint: finalCheckpoint,
                            progress: finalProgress,
                            leaseDurationMs: leaseDurationMs
                        )
                    ) { db in
                        try db.execute(
                            sql: """
                            INSERT INTO library_slimming_scan_result (
                                job_id, result_json, updated_at_ms
                            ) VALUES (?, ?, ?)
                            ON CONFLICT(job_id) DO UPDATE SET
                                result_json = excluded.result_json,
                                updated_at_ms = excluded.updated_at_ms
                            """,
                            arguments: [
                                lease.jobID.uuidString.lowercased(),
                                encodedResult,
                                clock.nowMs,
                            ]
                        )
                    }
                    return JobHandlerExecutionResult(
                        outcome: .completed,
                        checkpoint: finalCheckpoint,
                        progress: finalProgress,
                        settledByHandler: true
                    )
                }
            }
        } catch {
            let persisted = try? queue.fetchJob(id: lease.jobID)
            return JobHandlerExecutionResult(
                outcome: .retryableFailure(code: .librarySlimmingAnalysisFailed),
                checkpoint: persisted?.checkpoint ?? checkpoint,
                progress: persisted?.progress ?? JobProgress(completed: 0, total: nil)
            )
        }
    }

    private struct Member {
        let ordinal: Int
        let assetID: UUID
    }

    private func memberCount(jobID: UUID) throws -> Int {
        try database.pool.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM library_slimming_scan_member WHERE job_id = ?",
                arguments: [jobID.uuidString.lowercased()]
            ) ?? 0
        }
    }

    private func memberBatch(jobID: UUID, fromOrdinal: Int, limit: Int) throws -> [Member] {
        try database.pool.read { db in
            let rows = try Row.fetchCursor(
                db,
                sql: """
                SELECT ordinal, asset_id
                FROM library_slimming_scan_member
                WHERE job_id = ? AND ordinal >= ?
                ORDER BY ordinal
                LIMIT ?
                """,
                arguments: [jobID.uuidString.lowercased(), fromOrdinal, limit]
            )
            var members: [Member] = []
            while let row = try rows.next() {
                guard let assetID = UUID(uuidString: row["asset_id"]) else { continue }
                members.append(Member(ordinal: row["ordinal"], assetID: assetID))
            }
            return members
        }
    }

    private func allMemberIDs(jobID: UUID) throws -> (assets: [UUID], seeds: [UUID]) {
        try database.pool.read { db in
            let rows = try Row.fetchCursor(
                db,
                sql: """
                SELECT asset_id, is_seed
                FROM library_slimming_scan_member
                WHERE job_id = ?
                ORDER BY ordinal
                """,
                arguments: [jobID.uuidString.lowercased()]
            )
            var assets: [UUID] = []
            var seeds: [UUID] = []
            while let row = try rows.next() {
                guard let id = UUID(uuidString: row["asset_id"]) else { continue }
                assets.append(id)
                if (row["is_seed"] as Int) == 1 { seeds.append(id) }
            }
            return (assets, seeds)
        }
    }

    private func progress(
        state: LibrarySlimmingAnalysisJobFactory.Checkpoint,
        total: Int,
        progressTotal: Int
    ) -> JobProgress {
        let completed: Int = switch state.phase {
        case .fingerprints:
            min(state.nextOrdinal, total)
        case .vectors:
            total + min(state.nextOrdinal, total)
        case .clustering:
            total * 2
        }
        return JobProgress(
            completed: max(state.completedFloor, completed),
            total: progressTotal
        )
    }

    private func commitProgress(
        lease: JobLeaseToken,
        state: LibrarySlimmingAnalysisJobFactory.Checkpoint,
        total: Int,
        progressTotal: Int
    ) throws -> JobHandlerExecutionResult? {
        let checkpoint = try LibrarySlimmingAnalysisJobFactory.encodeCheckpoint(state)
        let progress = progress(state: state, total: total, progressTotal: progressTotal)
        let snapshot = try queue.submitSafeBatch(
            SafeBatchCommitInput(
                lease: lease,
                outcome: .continue,
                checkpoint: checkpoint,
                progress: progress,
                leaseDurationMs: leaseDurationMs
            )
        )
        guard snapshot.state != .running else { return nil }
        return JobHandlerExecutionResult(
            outcome: .continue,
            checkpoint: checkpoint,
            progress: progress,
            settledByHandler: true
        )
    }

    private func failure(checkpoint: JobCheckpoint?) -> JobHandlerExecutionResult {
        JobHandlerExecutionResult(
            outcome: .nonRetryableFailure(code: .librarySlimmingAnalysisFailed),
            checkpoint: checkpoint,
            progress: JobProgress(completed: 0, total: nil)
        )
    }
}

private final class LibrarySlimmingAnalysisLeaseHeartbeat: @unchecked Sendable {
    enum Status {
        case active
        case settled
        case failed(Error)
    }

    private let queue: GRDBJobQueue
    private let clock: any JobClock
    private let lease: JobLeaseToken
    private var checkpoint: JobCheckpoint
    private let progress: JobProgress
    private let leaseDurationMs: Int64
    private let minimumRenewIntervalMs: Int64
    private let lock = NSLock()
    private var lastProgressPublishedAtMs: Int64
    private var progressIsDirty = false
    private var reportedProgress: LibrarySlimmingScanProgress?
    private var lastRenewedAtMs: Int64
    private var storedStatus: Status = .active
    private var timer: DispatchSourceTimer?
    private var isStopped = false

    init(
        queue: GRDBJobQueue,
        clock: any JobClock,
        lease: JobLeaseToken,
        checkpoint: JobCheckpoint,
        progress: JobProgress,
        leaseDurationMs: Int64
    ) {
        self.queue = queue
        self.clock = clock
        self.lease = lease
        self.checkpoint = checkpoint
        self.progress = progress
        self.leaseDurationMs = leaseDurationMs
        minimumRenewIntervalMs = max(100, leaseDurationMs / 3)
        lastProgressPublishedAtMs = clock.nowMs - 1_000
        lastRenewedAtMs = clock.nowMs
    }

    func start() {
        lock.lock()
        guard timer == nil, !isStopped, case .active = storedStatus else {
            lock.unlock()
            return
        }
        let interval = DispatchTimeInterval.milliseconds(Int(minimumRenewIntervalMs))
        let source = DispatchSource.makeTimerSource(
            queue: DispatchQueue(
                label: "com.gwlee.ImageAll.library-slimming-lease-heartbeat"
            )
        )
        source.schedule(
            deadline: .now() + interval,
            repeating: interval,
            leeway: .milliseconds(max(1, Int(minimumRenewIntervalMs / 10)))
        )
        source.setEventHandler { [weak self] in
            self?.renewIfDue()
        }
        timer = source
        source.resume()
        lock.unlock()
    }

    func stop() {
        lock.lock()
        isStopped = true
        let source = timer
        timer = nil
        source?.setEventHandler {}
        source?.cancel()
        lock.unlock()
    }

    func report(_ progress: LibrarySlimmingScanProgress) {
        lock.lock()
        if !isStopped, case .active = storedStatus {
            reportedProgress = progress
            progressIsDirty = true
        }
        lock.unlock()
        renewIfDue()
    }

    func renewIfDue() {
        lock.lock()
        defer { lock.unlock() }
        guard !isStopped, case .active = storedStatus else { return }
        let nowMs = clock.nowMs
        let publishProgress = progressIsDirty && nowMs - lastProgressPublishedAtMs >= 1_000
        guard publishProgress || nowMs - lastRenewedAtMs >= minimumRenewIntervalMs else { return }
        do {
            if progressIsDirty {
                var state = try LibrarySlimmingAnalysisJobFactory.decodeCheckpoint(checkpoint)
                state.scanProgress = reportedProgress
                checkpoint = try LibrarySlimmingAnalysisJobFactory.encodeCheckpoint(state)
            }
            let snapshot = try queue.submitSafeBatch(
                SafeBatchCommitInput(
                    lease: lease,
                    outcome: .continue,
                    checkpoint: checkpoint,
                    progress: progress,
                    leaseDurationMs: leaseDurationMs
                )
            )
            lastRenewedAtMs = nowMs
            lastProgressPublishedAtMs = nowMs
            progressIsDirty = false
            if snapshot.state != .running {
                storedStatus = .settled
            }
        } catch {
            storedStatus = .failed(error)
        }
    }

    func status() -> Status {
        lock.lock()
        defer { lock.unlock() }
        return storedStatus
    }
}
