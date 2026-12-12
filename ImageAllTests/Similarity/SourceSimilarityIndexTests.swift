import GRDB
import UniformTypeIdentifiers
import XCTest
@testable import ImageAll

final class SourceSimilarityIndexTests: XCTestCase {
    func testPhotoAndVideoSourceIndexesUseIndependentBuckets() throws {
        let env = try SimilarityTestSupport.Environment(label: #function)
        defer { env.cleanup() }
        let photo = try env.seedAsset(
            relativePath: "photo.jpg",
            contents: try XCTUnwrap(
                SimilarityTestSupport.patternedImageData(seed: 31, uti: .jpeg)
            )
        )
        let videoA = try env.seedAsset(
            relativePath: "video-a.mp4",
            contents: Data([1]),
            mediaType: "public.mpeg-4",
            mediaKind: .video,
            durationMs: 3_000
        )
        let videoB = try env.seedAsset(
            relativePath: "video-b.mp4",
            contents: Data([2]),
            mediaType: "public.mpeg-4",
            mediaKind: .video,
            durationMs: 4_000
        )
        let vectors: [UUID: [Float]] = [
            photo.assetID: [1, 2, 3, 4],
            videoA.assetID: [1, 2, 3, 4],
            videoB.assetID: [1.0001, 2.0001, 3.0001, 4.0001],
        ]
        let service = SourceSimilarityIndexService(
            database: env.database,
            queue: JobTestSupport.makeQueue(database: env.database),
            featureLoader: DictionarySlimmingFeatureLoader(vectors: vectors),
            clock: FixedJobClock(nowMs: JobTestSupport.baseTimeMs)
        )

        _ = try service.enqueueBuild(sourceID: env.sourceID, mediaKind: .image)
        _ = try service.enqueueBuild(sourceID: env.sourceID, mediaKind: .video)
        try service.runPending()

        XCTAssertEqual(
            try service.status(sourceID: env.sourceID, mediaKind: .image)?.assetCount,
            1
        )
        XCTAssertEqual(
            try service.status(sourceID: env.sourceID, mediaKind: .video)?.assetCount,
            2
        )
        let counts = try env.database.pool.read { db in
            try Row.fetchAll(
                db,
                sql: """
                SELECT media_kind, COUNT(*) AS count
                FROM source_similarity_bucket_member
                WHERE source_id = ?
                GROUP BY media_kind
                ORDER BY media_kind
                """,
                arguments: [env.sourceID.uuidString.lowercased()]
            ).map { ($0["media_kind"] as String, $0["count"] as Int) }
        }
        XCTAssertEqual(counts.map(\.0), ["image", "video"])
        XCTAssertEqual(counts.map(\.1), [1, 2])

        let plan = try service.candidateAssetIDs(
            seedAssetIDs: [videoA.assetID],
            universeAssetIDs: [photo.assetID, videoA.assetID, videoB.assetID],
            mediaKind: .video
        )
        guard case let .restricted(candidates) = plan else {
            return XCTFail("video index should be ready")
        }
        XCTAssertFalse(candidates.contains(photo.assetID))
        XCTAssertTrue(candidates.contains(videoA.assetID))
    }

    func testBuildIndexProducesReadyStatusAndBucketMembers() throws {
        let env = try SimilarityTestSupport.Environment(label: #function)
        defer { env.cleanup() }
        let a = try env.seedAsset(
            relativePath: "idx-a.jpg",
            contents: try XCTUnwrap(SimilarityTestSupport.patternedImageData(seed: 1, uti: .jpeg))
        )
        let b = try env.seedAsset(
            relativePath: "idx-b.jpg",
            contents: try XCTUnwrap(SimilarityTestSupport.patternedImageData(seed: 2, uti: .jpeg))
        )
        let c = try env.seedAsset(
            relativePath: "idx-c.jpg",
            contents: try XCTUnwrap(SimilarityTestSupport.patternedImageData(seed: 3, uti: .jpeg))
        )

        let vectors: [UUID: [Float]] = [
            a.assetID: [1, 2, 3, 4, 5, 6, 7, 8],
            b.assetID: [1.0001, 2.0001, 3.0001, 4.0001, 5.0001, 6.0001, 7.0001, 8.0001],
            c.assetID: [-1, -2, -3, -4, -5, -6, -7, -8],
        ]
        let service = SourceSimilarityIndexService(
            database: env.database,
            queue: JobTestSupport.makeQueue(database: env.database),
            featureLoader: DictionarySlimmingFeatureLoader(vectors: vectors),
            clock: FixedJobClock(nowMs: JobTestSupport.baseTimeMs)
        )

        _ = try service.enqueueBuild(sourceID: env.sourceID)
        try service.runPending()

        let status = try XCTUnwrap(service.status(sourceID: env.sourceID))
        XCTAssertEqual(status.state, .ready)
        XCTAssertEqual(status.assetCount, 3)
        XCTAssertEqual(status.indexedCount, 3)
        XCTAssertEqual(status.pendingCount, 0)
        XCTAssertGreaterThanOrEqual(status.clusterCount, 1)

        let memberCount = try env.database.pool.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM source_similarity_bucket_member WHERE source_id = ?",
                arguments: [env.sourceID.uuidString.lowercased()]
            ) ?? 0
        }
        XCTAssertEqual(memberCount, 3)
    }

    func testBuildPersistsPausedBatchAndPublishesTransitiveGroupOnResume() throws {
        let env = try SimilarityTestSupport.Environment(label: #function)
        defer { env.cleanup() }
        let bytes = try XCTUnwrap(SimilarityTestSupport.patternedImageData(seed: 19, uti: .jpeg))
        let ids = try (0..<40).map { index in
            try env.seedAsset(relativePath: "index-\(index).jpg", contents: bytes).assetID
        }
        let vectors = Dictionary(uniqueKeysWithValues: ids.enumerated().map { index, id in
            let magnitude = index < 3 ? [1, 9, 17][index] : 100 + index * 40
            return (id, [Float](repeating: Float(magnitude), count: 4))
        })
        let queue = JobTestSupport.makeQueue(database: env.database)
        let clock = FixedJobClock(nowMs: JobTestSupport.baseTimeMs)
        let loader = RecordingAnalysisFeatureLoader(vectors: vectors)
        let service = SourceSimilarityIndexService(database: env.database, queue: queue, featureLoader: loader, clock: clock)
        let jobID = try service.enqueueBuild(sourceID: env.sourceID)
        loader.setCallback { visits in
            if visits == 17 || visits == ids.count + 1 {
                _ = try queue.applyStateCommand(JobStateCommand(jobID: jobID, operation: .pause))
            }
        }
        defer { loader.setCallback(nil) }

        func indexedRows() throws -> [(id: String, cluster: String?)] {
            try env.database.pool.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT asset_id, cluster_id FROM source_similarity_bucket_member
                    WHERE source_id = ? ORDER BY asset_id
                    """, arguments: [env.sourceID.uuidString.lowercased()]).map {
                    (id: $0["asset_id"], cluster: $0["cluster_id"])
                }
            }
        }

        try service.runPending()
        let firstPause = try queue.fetchJob(id: jobID)
        XCTAssertEqual(firstPause.state, .paused)
        XCTAssertEqual(firstPause.progress.completed, 32)
        XCTAssertEqual(try indexedRows().map(\.id), ids.sorted().prefix(32).map { $0.uuidString.lowercased() })

        let resume = JobStateCommand(jobID: jobID, operation: .resume(notBeforeMs: clock.nowMs))
        _ = try queue.applyStateCommand(resume)
        try service.runPending()
        let secondPause = try queue.fetchJob(id: jobID)
        XCTAssertEqual(secondPause.state, .paused)
        XCTAssertEqual(secondPause.progress.completed, ids.count)
        XCTAssertEqual(try service.status(sourceID: env.sourceID)?.state, .building)
        let pausedRows = try indexedRows()
        XCTAssertEqual(pausedRows.count, ids.count)
        XCTAssertTrue(pausedRows.allSatisfy { $0.cluster == nil })

        _ = try queue.applyStateCommand(resume)
        try service.runPending()
        XCTAssertEqual(try queue.fetchJob(id: jobID).state, .completed)
        XCTAssertEqual(try service.status(sourceID: env.sourceID)?.state, .ready)
        XCTAssertEqual(try service.status(sourceID: env.sourceID)?.clusterCount, 1)
        let clustered = try indexedRows().filter { $0.cluster != nil }
        XCTAssertEqual(clustered.map(\.id), ids.prefix(3).sorted().map { $0.uuidString.lowercased() })
        XCTAssertEqual(Set(clustered.compactMap(\.cluster)).count, 1)
    }

    func testBuildKeepsOffsetBehaviorWhenEarlierAssetsChangeBetweenBatches() throws {
        let env = try SimilarityTestSupport.Environment(label: #function)
        defer { env.cleanup() }
        let bytes = try XCTUnwrap(SimilarityTestSupport.patternedImageData(seed: 19, uti: .jpeg))
        let ids = try (0..<104).map { index in
            try env.seedAsset(relativePath: "paging-\(index).jpg", contents: bytes).assetID
        }.sorted()
        let database = env.database
        let externalWriter = try DatabaseQueue(path: env.root.appendingPathComponent("catalog.sqlite").path)
        let firstID = ids[0].uuidString.lowercased()
        let revisedID = ids[33].uuidString.lowercased()
        let loader = RecordingAnalysisFeatureLoader(vectors: Dictionary(
            uniqueKeysWithValues: ids.map { ($0, [1, 2, 3, 4]) }
        ))
        loader.setCallback { visits in
            if visits == 17 {
                try database.pool.write { db in
                    try db.execute(sql: """
                        UPDATE asset SET content_revision = content_revision + 1 WHERE id = ?
                        """, arguments: [revisedID])
                }
            } else if visits == 49 {
                try database.pool.write { db in
                    try db.execute(sql: "UPDATE asset SET availability = 'missing' WHERE id = ?", arguments: [firstID])
                }
            } else if visits == 81 {
                try externalWriter.write { db in
                    try db.execute(sql: "UPDATE asset SET availability = 'available' WHERE id = ?", arguments: [firstID])
                }
            }
        }
        let queue = JobTestSupport.makeQueue(database: database)
        let service = SourceSimilarityIndexService(database: database, queue: queue, featureLoader: loader,
            clock: FixedJobClock(nowMs: JobTestSupport.baseTimeMs))
        let jobID = try service.enqueueBuild(sourceID: env.sourceID)
        try service.runPending()

        // Only the availability changes shift the position of the previous page's last asset.
        let expected = Array(ids[0..<64]) + ids[65...96] + ids[96...]
        XCTAssertEqual(Array(loader.reads.prefix(expected.count)), expected)
        XCTAssertEqual(try queue.fetchJob(id: jobID).state, .completed)
        XCTAssertEqual(try service.status(sourceID: env.sourceID)?.indexedCount, 103)
        XCTAssertEqual(try service.status(sourceID: env.sourceID)?.pendingCount, 1)
        let indexedRevision = try database.pool.read { db in
            try Int.fetchOne(db, sql: """
                SELECT content_revision FROM source_similarity_bucket_member WHERE asset_id = ?
                """, arguments: [revisedID])
        }
        XCTAssertEqual(indexedRevision, 2)
    }

    func testCandidateAssetIDsRestrictsToNeighborBucketAndExcludesFarVector() throws {
        let env = try SimilarityTestSupport.Environment(label: #function)
        defer { env.cleanup() }
        let a = try env.seedAsset(
            relativePath: "cand-a.jpg",
            contents: try XCTUnwrap(SimilarityTestSupport.patternedImageData(seed: 5, uti: .jpeg))
        )
        let b = try env.seedAsset(
            relativePath: "cand-b.jpg",
            contents: try XCTUnwrap(SimilarityTestSupport.patternedImageData(seed: 6, uti: .jpeg))
        )
        let c = try env.seedAsset(
            relativePath: "cand-c.jpg",
            contents: try XCTUnwrap(SimilarityTestSupport.patternedImageData(seed: 7, uti: .jpeg))
        )
        let additionalSeed = try env.seedAsset(
            relativePath: "cand-seed.jpg",
            contents: try XCTUnwrap(SimilarityTestSupport.patternedImageData(seed: 8, uti: .jpeg))
        )

        let vectors: [UUID: [Float]] = [
            a.assetID: [1, 2, 3, 4, 5, 6, 7, 8],
            b.assetID: [1.0000001, 2.0000001, 3.0000001, 4.0000001, 5.0000001, 6.0000001, 7.0000001, 8.0000001],
            c.assetID: [-1, -2, -3, -4, -5, -6, -7, -8],
            additionalSeed.assetID: [1, 2, 3, 4, 5, 6, 7, 8],
        ]
        let service = SourceSimilarityIndexService(
            database: env.database,
            queue: JobTestSupport.makeQueue(database: env.database),
            featureLoader: DictionarySlimmingFeatureLoader(vectors: vectors),
            clock: FixedJobClock(nowMs: JobTestSupport.baseTimeMs)
        )
        _ = try service.enqueueBuild(sourceID: env.sourceID)
        try service.runPending()
        XCTAssertEqual(try service.status(sourceID: env.sourceID)?.state, .ready)

        let plan = try service.candidateAssetIDs(
            seedAssetIDs: [a.assetID],
            universeAssetIDs: [c.assetID, b.assetID, b.assetID]
        )
        guard case let .restricted(candidates) = plan else {
            XCTFail("expected a restricted candidate plan, got \(plan)")
            return
        }
        let candidateSet = Set(candidates)
        XCTAssertTrue(candidateSet.contains(a.assetID))
        XCTAssertTrue(candidateSet.contains(b.assetID), "near-identical vector must stay in the neighborhood")
        XCTAssertFalse(candidateSet.contains(c.assetID), "antipodal vector must fall outside the neighborhood")
        XCTAssertFalse(candidateSet.contains(additionalSeed.assetID))
        let seeds = [additionalSeed.assetID, a.assetID, additionalSeed.assetID]
        XCTAssertEqual(try service.candidateAssetIDs(seedAssetIDs: seeds, universeAssetIDs: [c.assetID, b.assetID]),
            .restricted(candidates: [a.assetID, b.assetID, additionalSeed.assetID].sorted()))
        try env.database.pool.write { db in
            try db.execute(sql: "UPDATE asset SET content_revision = content_revision + 1 WHERE id = ?",
                arguments: [b.assetID.uuidString.lowercased()])
        }
        XCTAssertEqual(try service.candidateAssetIDs(seedAssetIDs: seeds, universeAssetIDs: [b.assetID]),
            .restricted(candidates: [a.assetID, additionalSeed.assetID].sorted()))
        XCTAssertEqual(try service.candidateAssetIDs(seedAssetIDs: [a.assetID], universeAssetIDs: [a.assetID, UUID()]),
            .fullUniverse)
    }

    func testCandidateAssetIDsFallsBackToFullUniverseWhenIndexMissing() throws {
        let env = try SimilarityTestSupport.Environment(label: #function)
        defer { env.cleanup() }
        let a = try env.seedAsset(
            relativePath: "missing-a.jpg",
            contents: try XCTUnwrap(SimilarityTestSupport.patternedImageData(seed: 8, uti: .jpeg))
        )
        let b = try env.seedAsset(
            relativePath: "missing-b.jpg",
            contents: try XCTUnwrap(SimilarityTestSupport.patternedImageData(seed: 9, uti: .jpeg))
        )
        let service = SourceSimilarityIndexService(
            database: env.database,
            queue: JobTestSupport.makeQueue(database: env.database),
            featureLoader: DictionarySlimmingFeatureLoader(vectors: [:]),
            clock: FixedJobClock(nowMs: JobTestSupport.baseTimeMs)
        )

        let plan = try service.candidateAssetIDs(
            seedAssetIDs: [a.assetID],
            universeAssetIDs: [a.assetID, b.assetID]
        )
        XCTAssertEqual(plan, .fullUniverse)
    }

    func testScanSeedsUsesSourceIndexRestrictedPathAndStillFindsNeighbor() throws {
        let env = try SimilarityTestSupport.Environment(label: #function)
        defer { env.cleanup() }
        let a = try env.seedAsset(
            relativePath: "scan-a.jpg",
            contents: try XCTUnwrap(SimilarityTestSupport.patternedImageData(seed: 21, uti: .jpeg))
        )
        let b = try env.seedAsset(
            relativePath: "scan-b.jpg",
            contents: try XCTUnwrap(SimilarityTestSupport.patternedImageData(seed: 240, uti: .jpeg))
        )

        let featureVectors: [UUID: [Float]] = [
            a.assetID: [1, 2, 3, 4, 5, 6, 7, 8],
            b.assetID: [1.0000001, 2.0000001, 3.0000001, 4.0000001, 5.0000001, 6.0000001, 7.0000001, 8.0000001],
        ]
        let embeddingVectors: [UUID: [Float]] = [
            a.assetID: [1, 1, 1, 1, 1, 1, 1, 1],
            b.assetID: [1, 1, 1, 1, 1, 1, 1, 1],
        ]
        let featureLoader = DictionarySlimmingFeatureLoader(vectors: featureVectors)
        let embeddingLoader = DictionarySlimmingEmbeddingLoader(
            vectors: embeddingVectors,
            modelIdentity: .featurePrintOnly
        )
        let sourceIndex = SourceSimilarityIndexService(
            database: env.database,
            queue: JobTestSupport.makeQueue(database: env.database),
            featureLoader: featureLoader,
            clock: FixedJobClock(nowMs: JobTestSupport.baseTimeMs)
        )
        _ = try sourceIndex.enqueueBuild(sourceID: env.sourceID)
        try sourceIndex.runPending()
        XCTAssertEqual(try sourceIndex.status(sourceID: env.sourceID)?.state, .ready)

        let completion = env.makeCompletionService()
        let scanner = LibrarySlimmingScanService(
            database: env.database,
            identicalScan: IdenticalDuplicateClusterService(database: env.database),
            fingerprintCompletion: completion,
            featureLoader: featureLoader,
            embeddingLoader: embeddingLoader,
            sourceIndex: sourceIndex
        )

        let result = try scanner.scanSeeds(
            seedAssetIDs: [a.assetID],
            universeAssetIDs: [a.assetID, b.assetID]
        )
        XCTAssertTrue(result.pendingAnalysisAssetIDs.isEmpty)
        let sceneClusters = result.clusters.filter { $0.kind == .nearDuplicateScene }
        XCTAssertEqual(sceneClusters.count, 1)
        XCTAssertEqual(Set(sceneClusters.first?.memberAssetIDs ?? []), Set([a.assetID, b.assetID]))
    }
}
