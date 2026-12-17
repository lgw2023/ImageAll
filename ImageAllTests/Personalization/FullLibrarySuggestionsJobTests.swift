import CryptoKit
import CoreGraphics
import GRDB
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import ImageAll

final class FullLibrarySuggestionsJobTests: XCTestCase {
    func testPositiveOnlyReadinessKeepsContrastGateAndExistingJobState() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 8)
        let queue = JobTestSupport.makeQueue(database: fixture.database)
        let handler = makeHandler(
            database: fixture.database,
            loader: StubSyncFeatureVectorLoader(database: fixture.database, vectors: [:]),
            queue: queue
        )
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: queue,
            executionCoordinator: makeCoordinator(database: fixture.database, handler: handler, queue: queue),
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: DatabaseTestSupport.timestampMs)
        )
        try fixture.database.pool.write { db in
            try db.execute(
                sql: "DELETE FROM asset_tag_decision WHERE tag_id = ? AND decision = 'rejected'",
                arguments: [fixture.tagID.uuidString.lowercased()]
            )
        }
        for rejectedCount in 0...2 {
            if rejectedCount > 0 {
                try seedDecisions(database: fixture.database, tagID: fixture.tagID,
                                  accepted: [], rejected: [fixture.negativeIDs[rejectedCount - 1]])
            }
            let overview = try XCTUnwrap(service.tagOverviews().first { $0.id == fixture.tagID })
            XCTAssertEqual(overview.rejectedSampleCount, rejectedCount)
            XCTAssertEqual(overview.taskStatus, .ready)
            XCTAssertTrue(overview.canGeneratePersonalModel)
            XCTAssertEqual(overview.canGenerate || overview.canUpdate, rejectedCount == 2)
            if rejectedCount < 2 {
                XCTAssertThrowsError(try service.enqueueFullLibrarySuggestions(
                    tagID: fixture.tagID, mode: .generate, sourceIDs: nil
                )) { error in
                    XCTAssertEqual(error as? PersonalizationReviewError,
                                   .insufficientSamples(positiveMissing: 0, negativeMissing: 2 - rejectedCount))
                }
            }
        }
        _ = try service.enqueueFullLibrarySuggestions(tagID: fixture.tagID, mode: .generate, sourceIDs: nil)
        try fixture.database.pool.write { db in
            try db.execute(sql: "DELETE FROM asset_tag_decision WHERE tag_id = ?",
                           arguments: [fixture.tagID.uuidString.lowercased()])
        }
        let active = try XCTUnwrap(service.tagOverviews().first { $0.id == fixture.tagID })
        XCTAssertEqual(active.taskStatus, .waiting)
        XCTAssertTrue(active.canCancel)
    }

    func testFrozenAssetProcessingContextBatchUsesOneReadAndBeatsPerAssetReads() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 128)
        let assetIDs = try fixture.database.pool.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT id FROM asset WHERE id LIKE '21000000-%' ORDER BY id"
            ).compactMap(UUID.init(uuidString:))
        }
        XCTAssertEqual(assetIDs.count, 128)
        let repository = GRDBPersonalizationReviewRepository(database: fixture.database)
        let counter = ReviewSQLStatementCounter()
        try fixture.database.pool.read { db in
            db.trace { event in
                guard case let .statement(statement) = event else { return }
                let sql = statement.sql.uppercased()
                if sql.hasPrefix("SELECT") || sql.hasPrefix("WITH") {
                    counter.increment()
                }
            }
        }
        defer {
            try? fixture.database.pool.read { db in db.trace(options: []) }
        }

        let contexts = try repository.frozenAssetProcessingContexts(
            mediaKind: .image,
            tagID: fixture.tagID,
            assetIDs: assetIDs
        )

        XCTAssertEqual(contexts.count, assetIDs.count)
        XCTAssertEqual(counter.value, 1)
        try fixture.database.pool.read { db in db.trace(options: []) }

        func legacyRead() throws -> Int {
            try assetIDs.reduce(into: 0) { checksum, assetID in
                if let context = try repository.frozenAssetProcessingContext(
                    mediaKind: .image,
                    tagID: fixture.tagID,
                    assetID: assetID
                ) {
                    checksum &+= context.contentRevision
                    checksum &+= context.hasDecision ? 1 : 0
                }
            }
        }
        func batchedRead() throws -> Int {
            try repository.frozenAssetProcessingContexts(
                mediaKind: .image,
                tagID: fixture.tagID,
                assetIDs: assetIDs
            ).values.reduce(0) {
                $0 &+ $1.contentRevision &+ ($1.hasDecision ? 1 : 0)
            }
        }

        XCTAssertEqual(try batchedRead(), try legacyRead())
        var legacyNanoseconds: [UInt64] = []
        var batchedNanoseconds: [UInt64] = []
        for _ in 0 ..< 5 {
            var startedAt = DispatchTime.now().uptimeNanoseconds
            _ = try batchedRead()
            batchedNanoseconds.append(DispatchTime.now().uptimeNanoseconds - startedAt)
            startedAt = DispatchTime.now().uptimeNanoseconds
            _ = try legacyRead()
            legacyNanoseconds.append(DispatchTime.now().uptimeNanoseconds - startedAt)
        }
        let batchedMedian = batchedNanoseconds.sorted()[2]
        let legacyMedian = legacyNanoseconds.sorted()[2]
        let attachment = XCTAttachment(
            string: "batch_median_ns=\(batchedMedian) legacy_median_ns=\(legacyMedian)"
        )
        attachment.name = "Suggestion context five-run warm median"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertLessThan(batchedMedian * 100, legacyMedian * 80)
    }

    func testReviewStateSnapshotUsesFixedQueryCountAsTagCountGrows() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 12, preseedPredictions: 4)
        try fixture.database.pool.write { db in
            for index in 0 ..< 32 {
                try db.execute(
                    sql: """
                    INSERT INTO tag (
                        id, name, normalized_name, state, created_at_ms, updated_at_ms
                    ) VALUES (?, ?, ?, 'active', ?, ?)
                    """,
                    arguments: [
                        UUID().uuidString.lowercased(),
                        "批量标签 \(index)",
                        String(format: "batch-%02d", index),
                        fixture.cutoffMs,
                        fixture.cutoffMs,
                    ]
                )
            }
        }
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: fixture.queue,
            executionCoordinator: makeCoordinator(
                database: fixture.database,
                handler: makeHandler(
                    database: fixture.database,
                    loader: fixture.loader,
                    queue: fixture.queue
                ),
                queue: fixture.queue
            ),
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs)
        )
        let counter = ReviewSQLStatementCounter()
        try fixture.database.pool.read { db in
            db.trace { event in
                guard case let .statement(statement) = event else { return }
                let sql = statement.sql.uppercased()
                if sql.hasPrefix("SELECT") || sql.hasPrefix("WITH") {
                    counter.increment()
                }
            }
        }
        defer {
            try? fixture.database.pool.read { db in
                db.trace(options: [])
            }
        }

        let snapshot = try service.reviewStateSnapshot(mediaKind: .image, sourceIDs: nil)

        XCTAssertGreaterThanOrEqual(snapshot.tagOverviews.count, 32)
        XCTAssertEqual(counter.value, 8)
        XCTAssertEqual(try service.reviewStateSnapshot(mediaKind: .image, sourceIDs: nil), snapshot)
        XCTAssertEqual(counter.value, 8)
        XCTAssertEqual(try service.reviewStateSnapshot(mediaKind: .image, sourceIDs: []).totalPendingSuggestionCount, 0)
        XCTAssertEqual(try service.reviewStateSnapshot(mediaKind: .video, sourceIDs: nil).totalPendingSuggestionCount, 0)
        XCTAssertEqual(try service.reviewStateSnapshot(mediaKind: .image, sourceIDs: nil), snapshot)

        try fixture.database.pool.write { db in
            try db.execute(sql: "UPDATE tag SET state = 'archived' WHERE normalized_name = 'batch-00'")
        }
        let updated = try service.reviewStateSnapshot(mediaKind: .image, sourceIDs: nil)
        XCTAssertEqual(updated.tagOverviews.count, snapshot.tagOverviews.count - 1)
        XCTAssertEqual(updated.totalPendingSuggestionCount, snapshot.totalPendingSuggestionCount)
        try fixture.database.pool.read { db in
            db.trace(options: [])
        }

        if ProcessInfo.processInfo.environment["IMAGEALL_MEASURE_REVIEW_SNAPSHOT"] == "1" {
            func measureReviewSnapshot(_ expected: PersonalizationReviewStateSnapshot) throws {
                var rebuilt: [UInt64] = []
                var reused: [UInt64] = []
                for _ in 0 ..< 30 {
                    _ = try service.reviewStateSnapshot(mediaKind: .image, sourceIDs: [fixture.sourceID])
                    let start = DispatchTime.now().uptimeNanoseconds
                    let first = try service.reviewStateSnapshot(mediaKind: .image, sourceIDs: nil)
                    let middle = DispatchTime.now().uptimeNanoseconds
                    let again = try service.reviewStateSnapshot(mediaKind: .image, sourceIDs: nil)
                    let end = DispatchTime.now().uptimeNanoseconds
                    XCTAssertEqual(first, expected)
                    XCTAssertEqual(again, expected)
                    rebuilt.append(middle - start)
                    reused.append(end - middle)
                }
                print("review_snapshot tags=\(expected.tagOverviews.count) samples=\(rebuilt.count) rebuilt_ns=\(rebuilt) reused_ns=\(reused)")
            }

            try measureReviewSnapshot(updated)
            try fixture.database.pool.write { db in
                try db.execute(sql: """
                    WITH RECURSIVE labels(i) AS (
                        SELECT 1 UNION ALL SELECT i + 1 FROM labels WHERE i < 1024
                    )
                    INSERT INTO tag (id, name, normalized_name, state, created_at_ms, updated_at_ms)
                    SELECT printf('74686814-79b6-4cac-a3ab-%012x', i),
                           '合成审核标签 ' || i, 'synthetic-review-label-' || i, 'active', ?, ?
                    FROM labels
                    """, arguments: [fixture.cutoffMs, fixture.cutoffMs])
            }
            let large = try service.reviewStateSnapshot(mediaKind: .image, sourceIDs: nil)
            XCTAssertEqual(large.tagOverviews.count, updated.tagOverviews.count + 1024)
            try measureReviewSnapshot(large)
        }

        let repository = GRDBPersonalizationReviewRepository(database: fixture.database)
        func legacyRefreshRead() throws -> Int {
            var checksum = try repository.totalPendingSuggestionCount(
                mediaKind: .image,
                sourceIDs: nil
            )
            for tag in try fixture.tags.listTags(includeArchived: false) {
                let samples = try repository.sampleCounts(mediaKind: .image, tagID: tag.id)
                let pending = try repository.pendingCounts(
                    mediaKind: .image,
                    tagID: tag.id,
                    sourceIDs: nil
                )
                checksum &+= samples.accepted
                checksum &+= samples.rejected
                checksum &+= pending.total
                checksum &+= try repository.activeSuggestionJob(
                    mediaKind: .image,
                    tagID: tag.id
                ) == nil ? 0 : 1
                checksum &+= try repository.tagHasCurrentModel(
                    mediaKind: .image,
                    tagID: tag.id
                ) ? 1 : 0
                checksum &+= try repository.tagIsStandard(tagID: tag.id) ? 1 : 0
            }
            checksum &+= try repository.latestPersonalLibrarySuggestionJob(
                mediaKind: .image
            ) == nil ? 0 : 1
            checksum &+= try repository.latestStandardLibrarySuggestionJob(
                mediaKind: .image
            ) == nil ? 0 : 1
            return checksum
        }
        func batchedRefreshRead() throws -> Int {
            let value = try service.reviewStateSnapshot(mediaKind: .image, sourceIDs: nil)
            return value.tagOverviews.reduce(value.totalPendingSuggestionCount) {
                $0 &+ $1.acceptedSampleCount &+ $1.rejectedSampleCount
                    &+ $1.pendingSuggestionCount
            }
        }

        _ = try legacyRefreshRead()
        _ = try batchedRefreshRead()
        var legacyNanoseconds: [UInt64] = []
        var batchedNanoseconds: [UInt64] = []
        for _ in 0 ..< 5 {
            var startedAt = DispatchTime.now().uptimeNanoseconds
            _ = try batchedRefreshRead()
            batchedNanoseconds.append(DispatchTime.now().uptimeNanoseconds - startedAt)
            startedAt = DispatchTime.now().uptimeNanoseconds
            _ = try legacyRefreshRead()
            legacyNanoseconds.append(DispatchTime.now().uptimeNanoseconds - startedAt)
        }
        let batchedMedian = batchedNanoseconds.sorted()[2]
        let legacyMedian = legacyNanoseconds.sorted()[2]
        let attachment = XCTAttachment(
            string: "batch_median_ns=\(batchedMedian) legacy_median_ns=\(legacyMedian)"
        )
        attachment.name = "Review snapshot five-run warm median"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertLessThan(batchedMedian * 100, legacyMedian * 80)
    }

    func testReviewStateSnapshotMatchesLegacyReviewProjections() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 12, preseedPredictions: 4)
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: fixture.queue,
            executionCoordinator: makeCoordinator(
                database: fixture.database,
                handler: makeHandler(
                    database: fixture.database,
                    loader: fixture.loader,
                    queue: fixture.queue
                ),
                queue: fixture.queue
            ),
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs)
        )

        let snapshot = try service.reviewStateSnapshot(
            mediaKind: .image,
            sourceIDs: [fixture.sourceID]
        )

        XCTAssertEqual(
            snapshot.totalPendingSuggestionCount,
            try service.totalPendingSuggestionCount(
                mediaKind: .image,
                sourceIDs: [fixture.sourceID]
            )
        )
        XCTAssertEqual(
            snapshot.tagOverviews,
            try service.tagOverviews(
                mediaKind: .image,
                sourceIDs: [fixture.sourceID]
            )
        )
        XCTAssertEqual(
            snapshot.personalLibrarySuggestionJob,
            try service.personalLibrarySuggestionJob(mediaKind: .image)
        )
        XCTAssertEqual(
            snapshot.standardLibrarySuggestionJob,
            try service.standardLibrarySuggestionJob(mediaKind: .image)
        )
    }

    func testReviewServiceEnqueuesDebouncedCacheOnlyPersonalRebuild() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 8)
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: fixture.queue,
            executionCoordinator: makeCoordinator(
                database: fixture.database,
                handler: makeHandler(
                    database: fixture.database,
                    loader: fixture.loader,
                    queue: fixture.queue
                ),
                queue: fixture.queue
            ),
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs),
            personalModelRebuildEnabled: true
        )

        let jobID = try XCTUnwrap(service.enqueuePersonalModelRebuildIfReady())
        XCTAssertEqual(try service.enqueuePersonalModelRebuildIfReady(), jobID)

        let persisted = try fixture.queue.fetchJob(id: jobID)
        let payload = try PersonalModelRebuildJobCodec.decodePayload(persisted.payload)
        XCTAssertEqual(persisted.kind, PersonalModelRebuildJobFactory.kind)
        XCTAssertEqual(persisted.notBeforeMs, fixture.cutoffMs + 30_000)
        XCTAssertEqual(
            try service.nextSuggestionRetryDelayNanoseconds(),
            30_000_000_000
        )
        XCTAssertEqual(payload.catalogScopeID, try fixture.database.catalogScopeID())
        XCTAssertEqual(payload.personalTagIDs, [fixture.tagID])
        XCTAssertFalse(payload.embeddingKeys.isEmpty)
        XCTAssertEqual(
            Set(payload.embeddingKeys.map(\.assetID)),
            Set(payload.decisions.map(\.assetID))
        )
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: persisted.payload) as? [String: Any]
        )
        XCTAssertEqual(
            Set(json.keys),
            [
                "contractVersion", "catalogScopeID", "decisionSnapshotRevision",
                "personalTagIDs", "labelVocabularyRevision", "embeddingKeys",
                "decisions",
            ]
        )
        let serialized = String(decoding: persisted.payload, as: UTF8.self)
        for forbidden in ["image", "path", "bookmark", "bytes", "preview"] {
            XCTAssertFalse(serialized.localizedCaseInsensitiveContains(forbidden))
        }
    }

    func testPersonalModelRebuildFactorySplitsMultiTagSnapshotIntoSingleTagJobs() throws {
        let tagA = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let tagB = UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!
        let assetA1 = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
        let assetA2 = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
        let assetB1 = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
        let assetB2 = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!
        let catalogScopeID = "60000000-0000-4000-8000-000000000006"
        let snapshot = PersonalTrainingSnapshot(
            catalogScopeID: catalogScopeID,
            personalTagIDs: [tagA, tagB],
            decisions: [
                PersonalTrainingDecision(
                    assetID: assetA1, contentRevision: 1, tagID: tagA, state: .manualAccepted
                ),
                PersonalTrainingDecision(
                    assetID: assetA2, contentRevision: 1, tagID: tagA, state: .manualAccepted
                ),
                PersonalTrainingDecision(
                    assetID: assetB1, contentRevision: 1, tagID: tagB, state: .manualAccepted
                ),
                PersonalTrainingDecision(
                    assetID: assetB2, contentRevision: 1, tagID: tagB, state: .manualAccepted
                ),
            ]
        )

        XCTAssertNil(try PersonalModelRebuildJobFactory.payload(from: snapshot))
        let payloads = try PersonalModelRebuildJobFactory.payloads(from: snapshot)
        XCTAssertEqual(payloads.count, 2)
        XCTAssertEqual(payloads.map(\.personalTagIDs), [[tagA], [tagB]])
        XCTAssertEqual(
            Set(payloads.map(\.decisions.count)),
            [2]
        )
        let keys = Set(payloads.map {
            PersonalModelRebuildJobFactory.coalescingKey(
                catalogScopeID: $0.catalogScopeID,
                tagID: $0.personalTagIDs[0],
                decisionSnapshotRevision: $0.decisionSnapshotRevision
            )
        })
        XCTAssertEqual(keys.count, 2)
    }

    func testPersonalRebuildJobPublishesOnlyFromCacheAndActivatesCapability() async throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 8)
        let enqueueService = makePersonalModelRebuildReviewService(
            fixture: fixture,
            queue: fixture.queue,
            clock: FixedJobClock(nowMs: fixture.cutoffMs),
            client: RecordingCachedPersonalRebuildClient()
        )
        let jobID = try XCTUnwrap(enqueueService.enqueuePersonalModelRebuildIfReady())
        let executionClock = FixedJobClock(nowMs: fixture.cutoffMs + 30_000)
        let queue = JobTestSupport.makeQueue(
            database: fixture.database,
            nowMs: executionClock.nowMs,
            retryDelayMs: 0
        )
        let client = RecordingCachedPersonalRebuildClient()
        let service = makePersonalModelRebuildReviewService(
            fixture: fixture,
            queue: queue,
            clock: executionClock,
            client: client
        )

        let didWork = try await service.runPendingSuggestionJobsAsync(maxSteps: 1)
        XCTAssertTrue(didWork)

        let completed = try queue.fetchJob(id: jobID)
        XCTAssertEqual(completed.state, .completed)
        XCTAssertEqual(completed.progress, JobProgress(completed: 1, total: 1))
        let receivedValue = await client.receivedSnapshot
        let received = try XCTUnwrap(receivedValue)
        XCTAssertFalse(received.embeddingKeys.isEmpty)
        XCTAssertEqual(received.embeddingKeys.map(\.catalogScopeID), [
            String
        ](repeating: try fixture.database.catalogScopeID(), count: received.embeddingKeys.count))
        let capabilityValue = await client.activeCapability
        let capability = try XCTUnwrap(capabilityValue)
        XCTAssertTrue(
            try GRDBPersonalizationReviewRepository(database: fixture.database)
                .personalSuggestionCapabilityMatches(capability)
        )
    }

    func testStalePersonalRebuildJobCompletesWithoutCallingModelService() async throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 8)
        let enqueueService = makePersonalModelRebuildReviewService(
            fixture: fixture,
            queue: fixture.queue,
            clock: FixedJobClock(nowMs: fixture.cutoffMs),
            client: RecordingCachedPersonalRebuildClient()
        )
        let jobID = try XCTUnwrap(enqueueService.enqueuePersonalModelRebuildIfReady())
        try await fixture.database.pool.write { db in
            try db.execute(
                sql: "DELETE FROM asset_tag_decision WHERE asset_id = ? AND tag_id = ?",
                arguments: [
                    fixture.positiveIDs[0].uuidString.lowercased(),
                    fixture.tagID.uuidString.lowercased(),
                ]
            )
        }
        let executionClock = FixedJobClock(nowMs: fixture.cutoffMs + 30_000)
        let queue = JobTestSupport.makeQueue(
            database: fixture.database,
            nowMs: executionClock.nowMs,
            retryDelayMs: 0
        )
        let client = RecordingCachedPersonalRebuildClient()
        let service = makePersonalModelRebuildReviewService(
            fixture: fixture,
            queue: queue,
            clock: executionClock,
            client: client
        )

        let didWork = try await service.runPendingSuggestionJobsAsync(maxSteps: 1)
        XCTAssertTrue(didWork)

        XCTAssertEqual(try queue.fetchJob(id: jobID).state, .completed)
        let rebuildCallCount = await client.rebuildCallCount
        XCTAssertEqual(rebuildCallCount, 0)
    }

    func testPersonalRebuildCacheMissIsTerminalAndLeavesManualFallback() async throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 8)
        let enqueueService = makePersonalModelRebuildReviewService(
            fixture: fixture,
            queue: fixture.queue,
            clock: FixedJobClock(nowMs: fixture.cutoffMs),
            client: RecordingCachedPersonalRebuildClient()
        )
        let jobID = try XCTUnwrap(enqueueService.enqueuePersonalModelRebuildIfReady())
        let executionClock = FixedJobClock(nowMs: fixture.cutoffMs + 30_000)
        let queue = JobTestSupport.makeQueue(
            database: fixture.database,
            nowMs: executionClock.nowMs,
            retryDelayMs: 0
        )
        let client = RecordingCachedPersonalRebuildClient(rebuildError: .rejected(
            statusCode: 409,
            code: "personal_embedding_cache_miss"
        ))
        let service = makePersonalModelRebuildReviewService(
            fixture: fixture,
            queue: queue,
            clock: executionClock,
            client: client
        )

        let didWork = try await service.runPendingSuggestionJobsAsync(maxSteps: 1)
        XCTAssertTrue(didWork)

        let failed = try queue.fetchJob(id: jobID)
        XCTAssertEqual(failed.state, .terminalFailed)
        XCTAssertEqual(failed.lastErrorCode, .personalRebuildCacheMiss)
        let activeBundleCount = try await fixture.database.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM personal_suggestion_model") ?? 0
        }
        XCTAssertEqual(activeBundleCount, 0)
    }

    func testReviewServiceEnqueuesAndProjectsDurablePersonalLibraryJob() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 8)
        let handler = makeHandler(
            database: fixture.database,
            loader: fixture.loader,
            queue: fixture.queue
        )
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: fixture.queue,
            executionCoordinator: makeCoordinator(
                database: fixture.database,
                handler: handler,
                queue: fixture.queue
            ),
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs)
        )
        let capability = try makePersonalCapability(
            database: fixture.database,
            tagIDs: [fixture.tagID],
            bundleRevision: "bundle-r1"
        )
        let jobID = try service.enqueuePersonalLibrarySuggestions(capability: capability)
        XCTAssertEqual(
            try service.enqueuePersonalLibrarySuggestions(capability: capability),
            jobID
        )

        let persisted = try fixture.queue.fetchJob(id: jobID)
        let payload = try PersonalLibrarySuggestionsCodec.decodePayload(persisted.payload)
        XCTAssertEqual(persisted.kind, PersonalLibrarySuggestionsJobFactory.kind)
        XCTAssertTrue(payload.sourceIDs.contains(fixture.sourceID))
        XCTAssertEqual(payload.catalogCutoffMs, fixture.cutoffMs)
        XCTAssertEqual(payload.capability, capability)
        XCTAssertTrue(
            try GRDBPersonalizationReviewRepository(database: fixture.database)
                .personalSuggestionCapabilityMatches(capability)
        )
        XCTAssertEqual(
            try service.personalLibrarySuggestionJob(),
            PersonalLibrarySuggestionJobProjection(
                id: jobID,
                state: .pending,
                checkedCount: 0,
                totalCount: nil,
                suggestedCount: 0,
                skippedCount: 0,
                lastErrorCode: nil
            )
        )
    }

    func testConflictingPersonalLibraryJobDoesNotReplaceActiveBundleOrPayload() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 8)
        let handler = makeHandler(
            database: fixture.database,
            loader: fixture.loader,
            queue: fixture.queue
        )
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: fixture.queue,
            executionCoordinator: makeCoordinator(
                database: fixture.database,
                handler: handler,
                queue: fixture.queue
            ),
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs)
        )
        let firstCapability = try makePersonalCapability(
            database: fixture.database,
            tagIDs: [fixture.tagID],
            bundleRevision: "bundle-r1"
        )
        let conflictingCapability = try makePersonalCapability(
            database: fixture.database,
            tagIDs: [fixture.tagID],
            bundleRevision: "bundle-r2"
        )
        let jobID = try service.enqueuePersonalLibrarySuggestions(capability: firstCapability)

        XCTAssertThrowsError(
            try service.enqueuePersonalLibrarySuggestions(capability: conflictingCapability)
        ) { error in
            XCTAssertEqual(error as? PersonalizationReviewError, .activeJobConflict)
        }

        let review = GRDBPersonalizationReviewRepository(database: fixture.database)
        XCTAssertTrue(try review.personalSuggestionCapabilityMatches(firstCapability))
        XCTAssertFalse(try review.personalSuggestionCapabilityMatches(conflictingCapability))
        let persisted = try fixture.queue.fetchJob(id: jobID)
        XCTAssertEqual(
            try PersonalLibrarySuggestionsCodec.decodePayload(persisted.payload).capability,
            firstCapability
        )
        XCTAssertEqual(try service.personalLibrarySuggestionJob()?.id, jobID)
    }

    func testAppRuntimePersonalJobDoesNotCoalesceDifferentFrozenThreshold() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 8)
        let handler = makeHandler(
            database: fixture.database,
            loader: fixture.loader,
            queue: fixture.queue
        )
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: fixture.queue,
            executionCoordinator: makeCoordinator(
                database: fixture.database,
                handler: handler,
                queue: fixture.queue
            ),
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs)
        )
        let capability = try makePersonalCapability(
            database: fixture.database,
            tagIDs: [fixture.tagID],
            bundleRevision: "app-threshold-r1"
        )
        let firstID = try service.enqueuePersonalLibrarySuggestions(
            capability: capability,
            sourceIDs: [fixture.sourceID],
            minimumScore: 0.25,
            maximumPendingCount: 10
        )

        XCTAssertThrowsError(
            try service.enqueuePersonalLibrarySuggestions(
                capability: capability,
                sourceIDs: [fixture.sourceID],
                minimumScore: 0.5,
                maximumPendingCount: 10
            )
        ) { error in
            XCTAssertEqual(error as? PersonalizationReviewError, .activeJobConflict)
        }
        let persisted = try fixture.queue.fetchJob(id: firstID)
        let payload = try PersonalLibrarySuggestionsCodec.decodePayload(persisted.payload)
        XCTAssertEqual(payload.minimumScore, 0.25)
        XCTAssertEqual(payload.maximumPendingCount, 10)
    }

    func testPersonalLibraryProjectionPrefersActiveJobOverSameTimestampHistory() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 8)
        let handler = makeHandler(
            database: fixture.database,
            loader: fixture.loader,
            queue: fixture.queue
        )
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: fixture.queue,
            executionCoordinator: makeCoordinator(
                database: fixture.database,
                handler: handler,
                queue: fixture.queue
            ),
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs)
        )
        let capability = try makePersonalCapability(
            database: fixture.database,
            tagIDs: [fixture.tagID],
            bundleRevision: "bundle-r1"
        )
        let historicalID = try service.enqueuePersonalLibrarySuggestions(capability: capability)
        try fixture.database.pool.write { db in
            try db.execute(
                sql: "UPDATE job SET state = 'completed' WHERE id = ?",
                arguments: [historicalID.uuidString.lowercased()]
            )
        }
        let activeID = try service.enqueuePersonalLibrarySuggestions(capability: capability)
        try fixture.database.pool.write { db in
            try db.execute(
                sql: "UPDATE job SET id = ? WHERE id = ?",
                arguments: [
                    "ffffffff-ffff-4fff-bfff-ffffffffffff",
                    historicalID.uuidString.lowercased(),
                ]
            )
        }

        let projection = try XCTUnwrap(service.personalLibrarySuggestionJob())
        XCTAssertEqual(projection.id, activeID)
        XCTAssertEqual(projection.state, .pending)
    }

    func testReviewServiceAsyncRunnerExecutesPersistentPersonalLibraryHandler() async throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 6)
        let queue = JobTestSupport.makeQueue(
            database: fixture.database,
            nowMs: fixture.cutoffMs,
            retryDelayMs: 0
        )
        let capability = try makePersonalCapability(
            database: fixture.database,
            tagIDs: [fixture.tagID],
            bundleRevision: "bundle-r1"
        )
        let featureHandler = makeHandler(
            database: fixture.database,
            loader: fixture.loader,
            queue: queue
        )
        let personalHandler = PersonalLibrarySuggestionsHandler(
            dependencies: PersonalLibrarySuggestionsHandlerDependencies(
                database: fixture.database,
                queue: queue,
                images: StubPersonalLibrarySuggestionImages(),
                client: StubPersistentPersonalSuggestionClient(capability: capability),
                catalogScopeID: try fixture.database.catalogScopeID(),
                clock: FixedJobClock(nowMs: fixture.cutoffMs)
            )
        )
        let coordinator = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [featureHandler, personalHandler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: queue,
            executionCoordinator: coordinator,
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs)
        )
        let jobID = try service.enqueuePersonalLibrarySuggestions(capability: capability)

        let didRun = try await service.runPendingSuggestionJobsAsync(maxSteps: 1)
        XCTAssertTrue(didRun)

        let completed = try queue.fetchJob(id: jobID)
        XCTAssertEqual(completed.state, .completed)
        XCTAssertGreaterThan(try service.totalPendingSuggestionCount(), 0)
    }

    func testAppRuntimePersonalJobUsesBatchedPrefetchAndPublishesGlobalTopN() async throws {
        // Four of the 134 synthetic assets are explicit training decisions, so
        // the frozen prediction scope is exactly 130 = 64 + 64 + 2.
        let fixture = try makeLargeLibraryFixture(assetCount: 134)
        let queue = JobTestSupport.makeQueue(
            database: fixture.database,
            nowMs: fixture.cutoffMs,
            retryDelayMs: 0
        )
        let capability = try makePersonalCapability(
            database: fixture.database,
            tagIDs: [fixture.tagID],
            bundleRevision: "app-runtime-bundle-r1"
        )
        let embeddingCache = RecordingBatchAppEmbeddingCache()
        let suggester = RecordingBatchAppPersonalSuggester(capability: capability)
        let handler = PersonalLibrarySuggestionsHandler(
            dependencies: PersonalLibrarySuggestionsHandlerDependencies(
                database: fixture.database,
                queue: queue,
                images: StubPersonalLibrarySuggestionImages(),
                client: nil,
                catalogScopeID: try fixture.database.catalogScopeID(),
                clock: FixedJobClock(nowMs: fixture.cutoffMs),
                appSuggestersByBundleID: [capability.target.bundleID: suggester],
                embeddingCache: embeddingCache
            )
        )
        let coordinator = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [handler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: queue,
            executionCoordinator: coordinator,
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs)
        )
        let jobID = try service.enqueuePersonalLibrarySuggestions(
            capability: capability,
            sourceIDs: [fixture.sourceID],
            minimumScore: 0,
            maximumPendingCount: 5
        )

        let didRun = try await service.runPendingSuggestionJobsAsync(maxSteps: 1)
        XCTAssertTrue(didRun)

        let completed = try queue.fetchJob(id: jobID)
        let checkpoint = try PersonalLibrarySuggestionsCodec.checkpoint(
            from: completed.checkpoint
        )
        let embeddingBatchSizes = await embeddingCache.batchSizes
        let suggestionBatchSizes = await suggester.batchSizes
        XCTAssertEqual(completed.state, .completed)
        XCTAssertEqual(completed.progress.total, 130)
        XCTAssertEqual(checkpoint.checkedCount, 130)
        XCTAssertEqual(checkpoint.aboveThresholdCount, 130)
        XCTAssertEqual(checkpoint.skippedCount, 0)
        XCTAssertEqual(checkpoint.suggestedCount, 5)
        XCTAssertEqual(checkpoint.topHits.count, 5)
        XCTAssertEqual(embeddingBatchSizes, [64, 64, 2])
        XCTAssertEqual(suggestionBatchSizes, [64, 64, 2])
        XCTAssertEqual(try service.totalPendingSuggestionCount(), 5)
    }

    func testQueuedAppCohortSharesEmbeddingsAndResumesIndependentCheckpoints() async throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 134)
        let queue = JobTestSupport.makeQueue(database: fixture.database, nowMs: fixture.cutoffMs, retryDelayMs: 0)
        let otherA = try fixture.tags.createTag(rawName: "Cohort retry", timestampMs: fixture.cutoffMs)
        let otherB = try fixture.tags.createTag(rawName: "Cohort continue", timestampMs: fixture.cutoffMs)
        let capabilities = try [fixture.tagID, otherA.id, otherB.id].map {
            try makePersonalCapability(database: fixture.database, tagIDs: [$0], bundleRevision: "cohort-r1")
        }
        let jobIDs = (1...3).map { UUID(uuidString: "f0000000-0000-4000-8000-00000000000\($0)")! }
        let review = GRDBPersonalizationReviewRepository(database: fixture.database)
        for (id, capability) in zip(jobIDs, capabilities) {
            try review.activatePersonalSuggestionBundle(capability, activatedAtMs: fixture.cutoffMs)
            _ = try queue.enqueue(PersonalLibrarySuggestionsJobEnqueue.makeEnqueueCommand(
                jobID: id, sourceIDs: [fixture.sourceID], catalogCutoffMs: fixture.cutoffMs,
                capability: capability, minimumScore: 0,
                maximumPendingCount: PendingSuggestionGenerationPolicy.unlimitedCount,
                notBeforeMs: fixture.cutoffMs
            ))
        }
        let cache = RecordingBatchAppEmbeddingCache {
            let states = try jobIDs.map { try queue.fetchJob(id: $0).state }
            XCTAssertEqual(states, [.running, .running, .running])
            _ = try queue.applyStateCommand(JobStateCommand(jobID: jobIDs[0], operation: .pause))
        }
        let failure = FailOnInvocation(target: 2)
        let handler = PersonalLibrarySuggestionsHandler(dependencies: .init(
            database: fixture.database, queue: queue, images: StubPersonalLibrarySuggestionImages(),
            client: nil, catalogScopeID: try fixture.database.catalogScopeID(),
            clock: FixedJobClock(nowMs: fixture.cutoffMs),
            appSuggestersByBundleID: [
                capabilities[0].target.bundleID: RecordingBatchAppPersonalSuggester(capabilities: capabilities),
            ],
            embeddingCache: cache,
            publishFailureInjector: { try failure.checkpoint() }
        ))
        let coordinator = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [handler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )
        let service = PersonalizationReviewService(
            database: fixture.database, queue: queue, executionCoordinator: coordinator,
            tags: fixture.tags, clock: FixedJobClock(nowMs: fixture.cutoffMs)
        )

        let ran = try await service.runNextSuggestionCohortAsync()
        XCTAssertTrue(ran)
        let initial = try jobIDs.map { try queue.fetchJob(id: $0) }
        XCTAssertEqual(initial.map(\.state), [.paused, .retryableFailed, .completed])
        XCTAssertGreaterThan(initial[0].progress.completed, 0)
        XCTAssertEqual(initial[1].progress.completed, 0)

        _ = try queue.applyStateCommand(JobStateCommand(jobID: jobIDs[0], operation: .resume(notBeforeMs: fixture.cutoffMs)))
        let resumed = try await service.runNextSuggestionCohortAsync()
        XCTAssertTrue(resumed)
        for (id, capability) in zip(jobIDs, capabilities) {
            let completed = try queue.fetchJob(id: id)
            let tagID = try XCTUnwrap(capability.tagIDs.first)
            let expected = try review.frozenAssetTotal(
                sourceIDs: [fixture.sourceID], catalogCutoffMs: fixture.cutoffMs, excludingDecisionsForTagID: tagID
            )
            let checkpoint = try PersonalLibrarySuggestionsCodec.checkpoint(from: completed.checkpoint)
            XCTAssertEqual(completed.state, .completed)
            XCTAssertEqual(checkpoint.checkedCount, expected)
            XCTAssertEqual(checkpoint.suggestedCount, expected)
            let pending = try await fixture.database.pool.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM personal_prediction WHERE tag_id = ?",
                    arguments: [tagID.uuidString.lowercased()])
            }
            XCTAssertEqual(pending, expected)
        }
        let requests = await cache.batchSizes
        XCTAssertTrue(requests.allSatisfy { $0 <= AppPersonalTagLibrarySuggestionLimits.persistentBatchSize })
        XCTAssertLessThan(requests.reduce(0, +), 134 * 3)
    }

    func testCohortHonorsPauseBeforeFrontierReachesResumedJob() async throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 134)
        let queue = JobTestSupport.makeQueue(database: fixture.database, nowMs: fixture.cutoffMs)
        let secondTag = try fixture.tags.createTag(rawName: "Resumed cohort", timestampMs: fixture.cutoffMs)
        let review = GRDBPersonalizationReviewRepository(database: fixture.database)
        let tags = [fixture.tagID, secondTag.id]
        let ids = (1...2).map { UUID(uuidString: "f1000000-0000-4000-8000-00000000000\($0)")! }
        let capabilities = try tags.map {
            try makePersonalCapability(database: fixture.database, tagIDs: [$0], bundleRevision: "cohort-idle-r1")
        }

        func enqueue(_ index: Int) throws {
            let capability = capabilities[index]
            try review.activatePersonalSuggestionBundle(capability, activatedAtMs: fixture.cutoffMs)
            _ = try queue.enqueue(PersonalLibrarySuggestionsJobEnqueue.makeEnqueueCommand(
                jobID: ids[index], sourceIDs: [fixture.sourceID], catalogCutoffMs: fixture.cutoffMs,
                capability: capability, minimumScore: 0,
                maximumPendingCount: PendingSuggestionGenerationPolicy.unlimitedCount,
                notBeforeMs: fixture.cutoffMs
            ))
        }

        try enqueue(1)
        let before = try XCTUnwrap(try queue.claimNext(personalLibrarySuggestionClaim()))
        let total = try review.frozenAssetTotal(
            sourceIDs: [fixture.sourceID], catalogCutoffMs: fixture.cutoffMs, excludingDecisionsForTagID: secondTag.id
        )
        let visited = try review.frozenAssetBatch(
            sourceIDs: [fixture.sourceID], catalogCutoffMs: fixture.cutoffMs,
            afterAssetID: nil, limit: 80, excludingDecisionsForTagID: secondTag.id
        )
        XCTAssertEqual(visited.count, 80)
        let saved = PersonalLibrarySuggestionsCheckpoint(
            lastAssetID: visited.last, capability: capabilities[1],
            checkedCount: 80, suggestedCount: 0, skippedCount: 80
        )
        _ = try queue.applyStateCommand(JobStateCommand(jobID: ids[1], operation: .pause))
        _ = try queue.submitSafeBatch(SafeBatchCommitInput(
            lease: before, outcome: .continue,
            checkpoint: try PersonalLibrarySuggestionsCodec.jobCheckpoint(from: saved),
            progress: JobProgress(completed: 80, total: total)
        ))
        _ = try queue.applyStateCommand(JobStateCommand(jobID: ids[1], operation: .resume(notBeforeMs: fixture.cutoffMs)))
        try enqueue(0)

        let cache = RecordingBatchAppEmbeddingCache {
            _ = try queue.applyStateCommand(JobStateCommand(jobID: ids[1], operation: .pause))
        }
        let handler = PersonalLibrarySuggestionsHandler(dependencies: .init(
            database: fixture.database, queue: queue, images: StubPersonalLibrarySuggestionImages(),
            client: nil, catalogScopeID: try fixture.database.catalogScopeID(),
            clock: FixedJobClock(nowMs: fixture.cutoffMs),
            appSuggestersByBundleID: [
                capabilities[0].target.bundleID: RecordingBatchAppPersonalSuggester(capabilities: capabilities),
            ],
            embeddingCache: cache
        ))
        let service = PersonalizationReviewService(
            database: fixture.database, queue: queue,
            executionCoordinator: JobExecutionCoordinator(
                queue: queue, registry: MultiJobHandlerRegistry(handlers: [handler]),
                leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
            ),
            tags: fixture.tags, clock: FixedJobClock(nowMs: fixture.cutoffMs)
        )
        let ran = try await service.runNextSuggestionCohortAsync()
        XCTAssertTrue(ran)
        XCTAssertEqual(try queue.fetchJob(id: ids[0]).state, .completed)
        let paused = try queue.fetchJob(id: ids[1])
        XCTAssertEqual(paused.state, .paused)
        XCTAssertEqual(try PersonalLibrarySuggestionsCodec.checkpoint(from: paused.checkpoint), saved)
    }

    func testAppRuntimeUnboundedJobStreamsEveryHitWithCompactCheckpoint() async throws {
        // Four of the 134 synthetic assets are training decisions. The remaining
        // 130 candidates cross three persistent batches (64 + 64 + 2).
        let fixture = try makeLargeLibraryFixture(assetCount: 134)
        let queue = JobTestSupport.makeQueue(
            database: fixture.database,
            nowMs: fixture.cutoffMs,
            retryDelayMs: 0
        )
        let capability = try makePersonalCapability(
            database: fixture.database,
            tagIDs: [fixture.tagID],
            bundleRevision: "app-runtime-unbounded-r1"
        )
        let embeddingCache = RecordingBatchAppEmbeddingCache()
        let suggester = RecordingBatchAppPersonalSuggester(capability: capability)
        let handler = PersonalLibrarySuggestionsHandler(
            dependencies: PersonalLibrarySuggestionsHandlerDependencies(
                database: fixture.database,
                queue: queue,
                images: StubPersonalLibrarySuggestionImages(),
                client: nil,
                catalogScopeID: try fixture.database.catalogScopeID(),
                clock: FixedJobClock(nowMs: fixture.cutoffMs),
                appSuggestersByBundleID: [capability.target.bundleID: suggester],
                embeddingCache: embeddingCache
            )
        )
        let coordinator = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [handler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: queue,
            executionCoordinator: coordinator,
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs)
        )
        let jobID = try service.enqueuePersonalLibrarySuggestions(
            capability: capability,
            sourceIDs: [fixture.sourceID],
            minimumScore: 0,
            maximumPendingCount: PendingSuggestionGenerationPolicy.unlimitedCount
        )

        let didRun = try await service.runPendingSuggestionJobsAsync(maxSteps: 1)
        XCTAssertTrue(didRun)

        let completed = try queue.fetchJob(id: jobID)
        let checkpoint = try PersonalLibrarySuggestionsCodec.checkpoint(
            from: completed.checkpoint
        )
        XCTAssertEqual(completed.state, .completed)
        XCTAssertEqual(checkpoint.checkedCount, 130)
        XCTAssertEqual(checkpoint.aboveThresholdCount, 130)
        XCTAssertEqual(checkpoint.suggestedCount, 130)
        XCTAssertTrue(checkpoint.topHits.isEmpty)
        let embeddingBatchSizes = await embeddingCache.batchSizes
        let suggestionBatchSizes = await suggester.batchSizes
        XCTAssertEqual(embeddingBatchSizes, [64, 64, 2])
        XCTAssertEqual(suggestionBatchSizes, [64, 64, 2])
        XCTAssertEqual(try service.totalPendingSuggestionCount(), 130)
    }

    func testAppRuntimePersonalJobResumesFromCommittedBatchAfterRetryableFailure() async throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 70)
        let queue = JobTestSupport.makeQueue(
            database: fixture.database,
            nowMs: fixture.cutoffMs,
            retryDelayMs: 0
        )
        let capability = try makePersonalCapability(
            database: fixture.database,
            tagIDs: [fixture.tagID],
            bundleRevision: "app-runtime-resume-r1"
        )
        let embeddingCache = RecordingBatchAppEmbeddingCache()
        let suggester = RecordingBatchAppPersonalSuggester(capability: capability)
        let failure = FailOnInvocation(target: 2)
        let handler = PersonalLibrarySuggestionsHandler(
            dependencies: PersonalLibrarySuggestionsHandlerDependencies(
                database: fixture.database,
                queue: queue,
                images: StubPersonalLibrarySuggestionImages(),
                client: nil,
                catalogScopeID: try fixture.database.catalogScopeID(),
                clock: FixedJobClock(nowMs: fixture.cutoffMs),
                appSuggestersByBundleID: [capability.target.bundleID: suggester],
                embeddingCache: embeddingCache,
                publishFailureInjector: { try failure.checkpoint() }
            )
        )
        let coordinator = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [handler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: queue,
            executionCoordinator: coordinator,
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs)
        )
        let jobID = try service.enqueuePersonalLibrarySuggestions(
            capability: capability,
            sourceIDs: [fixture.sourceID],
            minimumScore: 0,
            maximumPendingCount: 5
        )

        let firstDidRun = try await service.runPendingSuggestionJobsAsync(maxSteps: 1)
        XCTAssertTrue(firstDidRun)
        let retryable = try queue.fetchJob(id: jobID)
        let retryCheckpoint = try PersonalLibrarySuggestionsCodec.checkpoint(
            from: retryable.checkpoint
        )
        XCTAssertEqual(retryable.state, .retryableFailed)
        XCTAssertEqual(retryCheckpoint.checkedCount, 64)
        XCTAssertEqual(retryCheckpoint.topHits.count, 5)

        let secondDidRun = try await service.runPendingSuggestionJobsAsync(maxSteps: 1)
        XCTAssertTrue(secondDidRun)
        let completed = try queue.fetchJob(id: jobID)
        let completedCheckpoint = try PersonalLibrarySuggestionsCodec.checkpoint(
            from: completed.checkpoint
        )
        let batchSizes = await embeddingCache.batchSizes
        XCTAssertEqual(completed.state, .completed)
        XCTAssertEqual(completedCheckpoint.checkedCount, 66)
        XCTAssertEqual(completedCheckpoint.suggestedCount, 5)
        XCTAssertEqual(batchSizes, [64, 2, 2])
        XCTAssertEqual(try service.totalPendingSuggestionCount(), 5)
    }

    func testReviewServiceAsyncRunnerPublishesDurableStandardLibrarySuggestions() async throws {
        try await verifyDurableStandardSuggestions(mediaKind: .image)
    }

    func testVideoStandardJobPublishesDurableSuggestionsWithoutPhotoCandidates() async throws {
        try await verifyDurableStandardSuggestions(mediaKind: .video)
    }

    private func verifyDurableStandardSuggestions(mediaKind: MediaKind) async throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 6)
        if mediaKind == .video {
            try await fixture.database.pool.write { db in
                try db.execute(sql: "UPDATE asset SET media_kind = 'video', media_type = 'public.mpeg-4', duration_ms = 2000 WHERE id = ?",
                               arguments: [fixture.positiveIDs[0].uuidString.lowercased()])
            }
        }
        let queue = JobTestSupport.makeQueue(
            database: fixture.database,
            nowMs: fixture.cutoffMs,
            retryDelayMs: 0
        )
        let package = makeStandardReviewPackage(includeAncestors: true)
        _ = try fixture.tags.installStandardOntologyPackage(
            package,
            timestampMs: fixture.cutoffMs
        )
        let target = StandardModelSuggestionTarget(
            standardPackID: package.standardPackID,
            standardPackRevision: package.standardPackRevision
        )
        let handler = StandardLibrarySuggestionsHandler(
            dependencies: StandardLibrarySuggestionsHandlerDependencies(
                database: fixture.database,
                queue: queue,
                images: StubStandardLibrarySuggestionImages(),
                client: StubPersistentStandardSuggestionClient(package: package),
                clock: FixedJobClock(nowMs: fixture.cutoffMs)
            )
        )
        let coordinator = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [handler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: fixture.queue)
        )
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: queue,
            executionCoordinator: coordinator,
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs),
            personalLibrarySuggestionsEnabled: false,
            standardLibrarySuggestionsEnabled: true
        )

        let jobID = try service.enqueueStandardLibrarySuggestions(mediaKind: mediaKind, target: target, sourceIDs: nil)
        let didRun = try await service.runPendingSuggestionJobsAsync(maxSteps: 1)

        XCTAssertTrue(didRun)
        let completed = try queue.fetchJob(id: jobID)
        XCTAssertEqual(completed.state, .completed)
        let checkpoint = try StandardLibrarySuggestionsCodec.checkpoint(from: completed.checkpoint)
        XCTAssertEqual(checkpoint.checkedCount, completed.progress.total)
        XCTAssertGreaterThan(checkpoint.checkedCount, 0)
        if mediaKind == .video {
            XCTAssertEqual(checkpoint.checkedCount, 1)
            XCTAssertEqual(try service.totalPendingSuggestionCount(mediaKind: .image, sourceIDs: nil), 0)
        }
        XCTAssertEqual(checkpoint.skippedCount, 0)
        XCTAssertGreaterThan(checkpoint.suggestedCount, 0)
        XCTAssertGreaterThan(try service.totalPendingSuggestionCount(mediaKind: mediaKind, sourceIDs: nil), 0)
    }

    func testStandardLibraryJobRejectsMismatchedModelIdentityWithoutPublishing() async throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 2)
        let queue = JobTestSupport.makeQueue(
            database: fixture.database,
            nowMs: fixture.cutoffMs,
            retryDelayMs: 0
        )
        let package = makeStandardReviewPackage()
        _ = try fixture.tags.installStandardOntologyPackage(
            package,
            timestampMs: fixture.cutoffMs
        )
        let target = StandardModelSuggestionTarget(
            standardPackID: package.standardPackID,
            standardPackRevision: package.standardPackRevision
        )
        let handler = StandardLibrarySuggestionsHandler(
            dependencies: StandardLibrarySuggestionsHandlerDependencies(
                database: fixture.database,
                queue: queue,
                images: StubStandardLibrarySuggestionImages(),
                client: MismatchedPersistentStandardSuggestionClient(package: package),
                clock: FixedJobClock(nowMs: fixture.cutoffMs)
            )
        )
        let coordinator = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [handler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: queue,
            executionCoordinator: coordinator,
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs),
            personalLibrarySuggestionsEnabled: false,
            standardLibrarySuggestionsEnabled: true
        )
        let jobID = try service.enqueueStandardLibrarySuggestions(target: target)

        let didRun = try await service.runPendingSuggestionJobsAsync(maxSteps: 1)
        XCTAssertTrue(didRun)

        let failed = try queue.fetchJob(id: jobID)
        XCTAssertEqual(failed.state, .terminalFailed)
        XCTAssertEqual(failed.lastErrorCode, .standardLibraryIdentityMismatch)
        XCTAssertEqual(
            try StandardLibrarySuggestionsCodec.checkpoint(from: failed.checkpoint).checkedCount,
            0
        )
        let predictionCount = try await fixture.database.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM standard_prediction") ?? 0
        }
        XCTAssertEqual(predictionCount, 0)
    }

    func testStandardLibraryJobSkipsAssetsWhoseContentChangesDuringInference() async throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 2)
        let queue = JobTestSupport.makeQueue(
            database: fixture.database,
            nowMs: fixture.cutoffMs,
            retryDelayMs: 0
        )
        let package = makeStandardReviewPackage()
        _ = try fixture.tags.installStandardOntologyPackage(
            package,
            timestampMs: fixture.cutoffMs
        )
        let target = StandardModelSuggestionTarget(
            standardPackID: package.standardPackID,
            standardPackRevision: package.standardPackRevision
        )
        let handler = StandardLibrarySuggestionsHandler(
            dependencies: StandardLibrarySuggestionsHandlerDependencies(
                database: fixture.database,
                queue: queue,
                images: RevisionChangingStandardLibrarySuggestionImages(
                    database: fixture.database
                ),
                client: StubPersistentStandardSuggestionClient(package: package),
                clock: FixedJobClock(nowMs: fixture.cutoffMs)
            )
        )
        let coordinator = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [handler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: queue,
            executionCoordinator: coordinator,
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs),
            personalLibrarySuggestionsEnabled: false,
            standardLibrarySuggestionsEnabled: true
        )
        let jobID = try service.enqueueStandardLibrarySuggestions(target: target)

        let didRun = try await service.runPendingSuggestionJobsAsync(maxSteps: 1)

        XCTAssertTrue(didRun)
        let completed = try queue.fetchJob(id: jobID)
        XCTAssertEqual(completed.state, .completed)
        let checkpoint = try StandardLibrarySuggestionsCodec.checkpoint(from: completed.checkpoint)
        XCTAssertEqual(checkpoint.checkedCount, completed.progress.total)
        XCTAssertEqual(checkpoint.skippedCount, checkpoint.checkedCount)
        XCTAssertEqual(checkpoint.suggestedCount, 0)
        let predictionCount = try await fixture.database.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM standard_prediction") ?? 0
        }
        XCTAssertEqual(predictionCount, 0)
    }

    func testStandardLibraryJobSkipsCloudOnlyPreviewsWithoutCallingModel() async throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 2)
        let queue = JobTestSupport.makeQueue(
            database: fixture.database,
            nowMs: fixture.cutoffMs,
            retryDelayMs: 0
        )
        let package = makeStandardReviewPackage()
        _ = try fixture.tags.installStandardOntologyPackage(
            package,
            timestampMs: fixture.cutoffMs
        )
        let target = StandardModelSuggestionTarget(
            standardPackID: package.standardPackID,
            standardPackRevision: package.standardPackRevision
        )
        let handler = StandardLibrarySuggestionsHandler(
            dependencies: StandardLibrarySuggestionsHandlerDependencies(
                database: fixture.database,
                queue: queue,
                images: CloudOnlyStandardLibrarySuggestionImages(),
                client: RejectingStandardSuggestionClient(),
                clock: FixedJobClock(nowMs: fixture.cutoffMs)
            )
        )
        let coordinator = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [handler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: queue,
            executionCoordinator: coordinator,
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs),
            personalLibrarySuggestionsEnabled: false,
            standardLibrarySuggestionsEnabled: true
        )
        let jobID = try service.enqueueStandardLibrarySuggestions(target: target)

        let didRun = try await service.runPendingSuggestionJobsAsync(maxSteps: 1)

        XCTAssertTrue(didRun)
        let completed = try queue.fetchJob(id: jobID)
        XCTAssertEqual(completed.state, .completed)
        let checkpoint = try StandardLibrarySuggestionsCodec.checkpoint(from: completed.checkpoint)
        XCTAssertEqual(checkpoint.checkedCount, completed.progress.total)
        XCTAssertEqual(checkpoint.skippedCount, checkpoint.checkedCount)
        XCTAssertEqual(checkpoint.suggestedCount, 0)
    }

    func testStandardLibraryJobRollsBackPublicationThenResumesFromCheckpoint() async throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 2)
        let queue = JobTestSupport.makeQueue(
            database: fixture.database,
            nowMs: fixture.cutoffMs,
            retryDelayMs: 0
        )
        let package = makeStandardReviewPackage()
        _ = try fixture.tags.installStandardOntologyPackage(
            package,
            timestampMs: fixture.cutoffMs
        )
        let target = StandardModelSuggestionTarget(
            standardPackID: package.standardPackID,
            standardPackRevision: package.standardPackRevision
        )
        let failure = OneShotPersonalPublishFailure()
        let handler = StandardLibrarySuggestionsHandler(
            dependencies: StandardLibrarySuggestionsHandlerDependencies(
                database: fixture.database,
                queue: queue,
                images: StubStandardLibrarySuggestionImages(),
                client: StubPersistentStandardSuggestionClient(package: package),
                clock: FixedJobClock(nowMs: fixture.cutoffMs),
                publishFailureInjector: { try failure.failOnce() }
            )
        )
        let coordinator = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [handler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: queue,
            executionCoordinator: coordinator,
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs),
            personalLibrarySuggestionsEnabled: false,
            standardLibrarySuggestionsEnabled: true
        )
        let jobID = try service.enqueueStandardLibrarySuggestions(target: target)

        let firstRun = try await service.runPendingSuggestionJobsAsync(maxSteps: 1)
        XCTAssertTrue(firstRun)
        let retryable = try queue.fetchJob(id: jobID)
        XCTAssertEqual(retryable.state, .retryableFailed)
        XCTAssertEqual(
            try StandardLibrarySuggestionsCodec.checkpoint(from: retryable.checkpoint).checkedCount,
            0
        )
        let rolledBackCount = try await fixture.database.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM standard_prediction") ?? 0
        }
        XCTAssertEqual(rolledBackCount, 0)

        let secondRun = try await service.runPendingSuggestionJobsAsync(maxSteps: 1)
        XCTAssertTrue(secondRun)
        let completed = try queue.fetchJob(id: jobID)
        XCTAssertEqual(completed.state, .completed)
        XCTAssertEqual(
            try StandardLibrarySuggestionsCodec.checkpoint(from: completed.checkpoint).checkedCount,
            completed.progress.total
        )
        let publishedCount = try await fixture.database.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM standard_prediction") ?? 0
        }
        XCTAssertGreaterThan(publishedCount, 0)
    }

    func testStandardLibraryServiceFailurePreservesPublishedSuggestionsForRetry() async throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 2)
        let queue = JobTestSupport.makeQueue(
            database: fixture.database,
            nowMs: fixture.cutoffMs,
            retryDelayMs: 1_000
        )
        let package = makeStandardReviewPackage()
        _ = try fixture.tags.installStandardOntologyPackage(
            package,
            timestampMs: fixture.cutoffMs
        )
        let target = StandardModelSuggestionTarget(
            standardPackID: package.standardPackID,
            standardPackRevision: package.standardPackRevision
        )
        let review = GRDBPersonalizationReviewRepository(database: fixture.database)
        let candidate = try XCTUnwrap(
            review.personalSuggestionCandidates(afterAssetID: nil, limit: 1).first
        )
        XCTAssertGreaterThan(
            try review.replaceStandardSuggestions(
                assetID: candidate.assetID,
                contentRevision: candidate.contentRevision,
                suggestions: [makeStandardReviewSuggestion(package: package)],
                expectedTarget: target,
                createdAtMs: fixture.cutoffMs
            ),
            0
        )
        let initialCount = try await fixture.database.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM standard_prediction") ?? 0
        }
        let handler = StandardLibrarySuggestionsHandler(
            dependencies: StandardLibrarySuggestionsHandlerDependencies(
                database: fixture.database,
                queue: queue,
                images: StubStandardLibrarySuggestionImages(),
                client: UnavailablePersistentPersonalSuggestionClient(),
                clock: FixedJobClock(nowMs: fixture.cutoffMs)
            )
        )
        let coordinator = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [handler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: queue,
            executionCoordinator: coordinator,
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs),
            personalLibrarySuggestionsEnabled: false,
            standardLibrarySuggestionsEnabled: true
        )
        let jobID = try service.enqueueStandardLibrarySuggestions(target: target)

        let didRun = try await service.runPendingSuggestionJobsAsync(maxSteps: 1)

        XCTAssertTrue(didRun)
        let retryable = try queue.fetchJob(id: jobID)
        XCTAssertEqual(retryable.state, .retryableFailed)
        XCTAssertEqual(retryable.lastErrorCode, .standardLibraryServiceUnavailable)
        let preservedCount = try await fixture.database.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM standard_prediction") ?? 0
        }
        XCTAssertEqual(preservedCount, initialCount)
    }

    func testRunnerWakesWhenFuturePersonalRetryBecomesDue() async throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 6)
        let clock = MutableJobClock(nowMs: fixture.cutoffMs)
        let queue = GRDBJobQueue(
            database: fixture.database,
            clock: clock,
            retryPolicy: FixedDelayRetryPolicy(delayMs: 800)
        )
        let capability = try makePersonalCapability(
            database: fixture.database,
            tagIDs: [fixture.tagID],
            bundleRevision: "bundle-r1"
        )
        let handler = PersonalLibrarySuggestionsHandler(
            dependencies: PersonalLibrarySuggestionsHandlerDependencies(
                database: fixture.database,
                queue: queue,
                images: StubPersonalLibrarySuggestionImages(),
                client: OneShotUnavailablePersistentPersonalSuggestionClient(
                    capability: capability
                ),
                catalogScopeID: try fixture.database.catalogScopeID(),
                clock: clock
            )
        )
        let coordinator = JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [handler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        )
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: queue,
            executionCoordinator: coordinator,
            tags: fixture.tags,
            clock: clock
        )
        let jobID = try service.enqueuePersonalLibrarySuggestions(capability: capability)
        let runner = await PersonalizationSuggestionRunner.startLoop(review: service) {}
        let advanceClock = Task {
            try? await Task.sleep(nanoseconds: 400_000_000)
            clock.setNowMs(fixture.cutoffMs + 800)
        }

        for _ in 0 ..< 50 {
            if try queue.fetchJob(id: jobID).state == .completed { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        runner.cancel()
        await runner.value
        await advanceClock.value

        XCTAssertEqual(try queue.fetchJob(id: jobID).state, .completed)
    }

    func testPersonalBundleSuggestionAppearsInExistingReviewQueueWithProvenance() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 8)
        let handler = makeHandler(
            database: fixture.database,
            loader: fixture.loader,
            queue: fixture.queue
        )
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: fixture.queue,
            executionCoordinator: makeCoordinator(
                database: fixture.database,
                handler: handler,
                queue: fixture.queue
            ),
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs)
        )
        let capability = try makePersonalCapability(
            database: fixture.database,
            tagIDs: [fixture.tagID],
            bundleRevision: "bundle-r1"
        )

        let candidates = try service.personalSuggestionCandidates(afterAssetID: nil, limit: 100)
        let candidate = try XCTUnwrap(candidates.first {
            $0.assetID.uuidString.hasPrefix("21000000-")
                && !fixture.positiveIDs.contains($0.assetID)
                && !fixture.negativeIDs.contains($0.assetID)
        })
        try service.activatePersonalSuggestionBundle(capability)
        XCTAssertEqual(
            try service.replacePersonalSuggestions(
                candidate: candidate,
                predictions: [
                    PersonalSuggestionPrediction(tagID: fixture.tagID, score: 0.75),
                ],
                expectedCapability: capability
            ),
            1
        )

        let page = try service.fetchReviewQueue(tagID: fixture.tagID, cursor: nil, limit: 10)
        let item = try XCTUnwrap(page.items.first(where: { $0.assetID == candidate.assetID }))
        XCTAssertEqual(item.suggestionOrigin, .personalModel)
        XCTAssertEqual(item.contentRevision, candidate.contentRevision)
        XCTAssertEqual(item.width, 1_200)
        XCTAssertEqual(item.height, 900)
    }

    func testVideoPersonalSuggestionsPersistReviewAcceptAndUndoWithoutChangingPhotos() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 12)
        let review = GRDBPersonalizationReviewRepository(database: fixture.database)
        let candidates = try review.personalSuggestionCandidates(
            afterAssetID: nil, limit: 100, sourceIDs: nil,
            excludingDecisionsForTagID: fixture.tagID
        )
        XCTAssertGreaterThanOrEqual(candidates.count, 2)
        let photo = candidates[0]
        let video = candidates[1]
        try fixture.database.pool.write { db in
            try db.execute(sql: "UPDATE asset SET media_kind = 'video', media_type = 'public.mpeg-4', duration_ms = 2000 WHERE id = ?",
                           arguments: [video.assetID.uuidString.lowercased()])
        }
        let photoCapability = try makePersonalCapability(database: fixture.database,
            tagIDs: [fixture.tagID], bundleRevision: "photo-isolation")
        let videoCapability = try makePersonalCapability(database: fixture.database,
            tagIDs: [fixture.tagID], bundleRevision: "video-isolation", mediaKind: .video)
        try review.activatePersonalSuggestionBundle(photoCapability, activatedAtMs: fixture.cutoffMs)
        XCTAssertEqual(try review.replacePersonalTagLibrarySuggestions(tagID: fixture.tagID,
            hits: [.init(candidate: photo, score: 0.8)], expectedCapability: photoCapability,
            maximumPendingCount: 3, createdAtMs: fixture.cutoffMs), 1)
        let photoModelsBefore = try fixture.database.pool.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM personal_suggestion_model WHERE media_kind = 'image' ORDER BY tag_id")
        }
        let photoFactsBefore = try fixture.database.pool.read { db in
            try Row.fetchAll(db, sql: "SELECT d.* FROM asset_tag_decision d JOIN asset a ON a.id = d.asset_id WHERE a.media_kind = 'image' ORDER BY d.asset_id, d.tag_id")
        }
        try review.activatePersonalSuggestionBundle(videoCapability, activatedAtMs: fixture.cutoffMs + 1)
        XCTAssertEqual(try review.replacePersonalTagLibrarySuggestions(tagID: fixture.tagID,
            hits: [.init(candidate: video, score: 0.9)], expectedCapability: videoCapability,
            maximumPendingCount: 3, createdAtMs: fixture.cutoffMs + 1), 1)
        func queued(_ kind: MediaKind) throws -> [UUID] {
            try GRDBPersonalizationReviewRepository(database: fixture.database).fetchReviewQueuePage(
                mediaKind: kind, tagID: fixture.tagID, cursor: nil, limit: 10
            ).items.map(\.assetID)
        }
        XCTAssertEqual(try queued(.video), [video.assetID])
        XCTAssertEqual(try queued(.image), [photo.assetID])
        let accepted = try fixture.tags.batchAccept(tagID: fixture.tagID,
            assetIDs: [video.assetID], timestampMs: fixture.cutoffMs + 2)
        XCTAssertTrue(try queued(.video).isEmpty)
        XCTAssertEqual(try fixture.tags.selectionAggregate(tagIDs: [fixture.tagID],
            assetIDs: [video.assetID]).first?.acceptedCount, 1)
        try fixture.tags.restorePriorStates(TagMutationPriorStateSnapshot(tagID: fixture.tagID, priorStates: accepted.priorStates), timestampMs: fixture.cutoffMs + 3)
        XCTAssertEqual(try queued(.video), [video.assetID])
        XCTAssertEqual(try fixture.tags.selectionAggregate(tagIDs: [fixture.tagID],
            assetIDs: [video.assetID]).first?.unknownCount, 1)
        XCTAssertEqual(try queued(.image), [photo.assetID])
        try fixture.database.pool.read { db in
            XCTAssertEqual(try Row.fetchAll(db, sql: "SELECT * FROM personal_suggestion_model WHERE media_kind = 'image' ORDER BY tag_id"), photoModelsBefore)
            XCTAssertEqual(try Row.fetchAll(db, sql: "SELECT d.* FROM asset_tag_decision d JOIN asset a ON a.id = d.asset_id WHERE a.media_kind = 'image' ORDER BY d.asset_id, d.tag_id"), photoFactsBefore)
        }
    }

    func testPersonalTagLibrarySuggestionsFillTopNAcrossBatchesAfterFilteringStaleHits() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 142)
        let review = GRDBPersonalizationReviewRepository(database: fixture.database)
        let capability = try makePersonalCapability(
            database: fixture.database,
            tagIDs: [fixture.tagID],
            bundleRevision: "bundle-topn"
        )
        let undecided = try review.personalSuggestionCandidates(
            afterAssetID: nil,
            limit: 200,
            sourceIDs: [fixture.sourceID],
            excludingDecisionsForTagID: fixture.tagID
        )
        XCTAssertGreaterThanOrEqual(undecided.count, 134)
        XCTAssertTrue(Set(undecided.map(\.assetID)).isDisjoint(with: Set(fixture.positiveIDs)))
        XCTAssertTrue(Set(undecided.map(\.assetID)).isDisjoint(with: Set(fixture.negativeIDs)))

        // Fill the first write batch with ineligible hits and require the cap
        // to be reached in a later batch.
        let decidedHits = fixture.positiveIDs.map { assetID in
            AppPersonalTagLibrarySuggestionHit(
                candidate: PersonalSuggestionCandidate(assetID: assetID, contentRevision: 1),
                score: 100
            )
        }
        let staleHits = undecided.prefix(66).map { candidate in
            AppPersonalTagLibrarySuggestionHit(
                candidate: PersonalSuggestionCandidate(
                    assetID: candidate.assetID, contentRevision: candidate.contentRevision + 1
                ),
                score: 50
            )
        }
        let unavailable = try XCTUnwrap(undecided.dropFirst(66).first)
        try fixture.database.pool.write { db in
            try db.execute(
                sql: "UPDATE asset SET availability = 'missing' WHERE id = ?",
                arguments: [unavailable.assetID.uuidString.lowercased()]
            )
        }
        let eligibleCandidates = undecided.dropFirst(67).prefix(67)
        let eligibleHits = eligibleCandidates.reversed().map {
            AppPersonalTagLibrarySuggestionHit(candidate: $0, score: 10)
        }
        let cap = 63
        let expected = eligibleCandidates.map { $0.assetID.uuidString.lowercased() }.sorted().prefix(cap)

        try review.activatePersonalSuggestionBundle(capability, activatedAtMs: fixture.cutoffMs)
        let inserted = try review.replacePersonalTagLibrarySuggestions(
            tagID: fixture.tagID,
            hits: decidedHits + staleHits
                + [AppPersonalTagLibrarySuggestionHit(candidate: unavailable, score: 40)]
                + eligibleHits,
            expectedCapability: capability,
            maximumPendingCount: cap,
            createdAtMs: fixture.cutoffMs
        )
        XCTAssertEqual(inserted, cap)

        let pending = try fixture.database.pool.read { db in
            try Row.fetchAll(
                db,
                sql: """
                SELECT asset_id, score
                FROM personal_prediction
                WHERE tag_id = ? AND state = 'pendingReview'
                ORDER BY score DESC, asset_id ASC
                """,
                arguments: [fixture.tagID.uuidString.lowercased()]
            )
        }
        let pendingIDs: [String] = pending.map { $0["asset_id"] }
        let pendingScores: [Double] = pending.map { $0["score"] }
        XCTAssertEqual(pendingIDs, Array(expected))
        XCTAssertEqual(pendingScores, Array(repeating: 10, count: cap))

        let page = try review.fetchReviewQueuePage(
            tagID: fixture.tagID,
            cursor: nil,
            limit: 10
        )
        XCTAssertEqual(page.items.count, 10)
        XCTAssertTrue(page.items.allSatisfy { $0.suggestionOrigin == .personalModel })
    }

    func testPersonalBundleSuggestionIsIncludedInReviewOverviewCounts() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 8)
        let handler = makeHandler(
            database: fixture.database,
            loader: fixture.loader,
            queue: fixture.queue
        )
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: fixture.queue,
            executionCoordinator: makeCoordinator(
                database: fixture.database,
                handler: handler,
                queue: fixture.queue
            ),
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs)
        )
        let capability = try makePersonalCapability(
            database: fixture.database,
            tagIDs: [fixture.tagID],
            bundleRevision: "bundle-r1"
        )
        let candidate = try XCTUnwrap(
            service.personalSuggestionCandidates(afterAssetID: nil, limit: 100).first {
                $0.assetID.uuidString.hasPrefix("21000000-")
                    && !fixture.positiveIDs.contains($0.assetID)
                    && !fixture.negativeIDs.contains($0.assetID)
            }
        )
        try service.activatePersonalSuggestionBundle(capability)
        _ = try service.replacePersonalSuggestions(
            candidate: candidate,
            predictions: [PersonalSuggestionPrediction(tagID: fixture.tagID, score: 0.75)],
            expectedCapability: capability
        )

        let overview = try XCTUnwrap(service.tagOverviews().first { $0.id == fixture.tagID })
        XCTAssertEqual(overview.pendingSuggestionCount, 1)
        XCTAssertEqual(try service.totalPendingSuggestionCount(), 1)
    }

    func testPersonalBundleSuggestionAppearsInExistingInspectorSuggestionList() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 8)
        let handler = makeHandler(database: fixture.database, loader: fixture.loader, queue: fixture.queue)
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: fixture.queue,
            executionCoordinator: makeCoordinator(
                database: fixture.database,
                handler: handler,
                queue: fixture.queue
            ),
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs)
        )
        let capability = try makePersonalCapability(
            database: fixture.database,
            tagIDs: [fixture.tagID],
            bundleRevision: "bundle-r1"
        )
        let candidate = try XCTUnwrap(
            service.personalSuggestionCandidates(afterAssetID: nil, limit: 100).first {
                $0.assetID.uuidString.hasPrefix("21000000-")
                    && !fixture.positiveIDs.contains($0.assetID)
                    && !fixture.negativeIDs.contains($0.assetID)
            }
        )
        try service.activatePersonalSuggestionBundle(capability)
        _ = try service.replacePersonalSuggestions(
            candidate: candidate,
            predictions: [PersonalSuggestionPrediction(tagID: fixture.tagID, score: 0.75)],
            expectedCapability: capability
        )

        XCTAssertEqual(
            try service.pendingSuggestionsForAsset(assetID: candidate.assetID),
            [
                AssetPendingSuggestion(
                    tagID: fixture.tagID,
                    displayName: "Family",
                    suggestionOrigin: .personalModel
                ),
            ]
        )
    }

    func testStandardSuggestionPersistsIntoExistingReviewSurfacesAndManualDecisionWins() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 8)
        let package = makeStandardReviewPackage()
        let installed = try fixture.tags.installStandardOntologyPackage(
            package,
            timestampMs: fixture.cutoffMs
        )
        let waterTag = try XCTUnwrap(installed.installedTags.first { $0.displayName == "Water" })
        let handler = makeHandler(database: fixture.database, loader: fixture.loader, queue: fixture.queue)
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: fixture.queue,
            executionCoordinator: makeCoordinator(
                database: fixture.database,
                handler: handler,
                queue: fixture.queue
            ),
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs + 1)
        )
        let candidate = try XCTUnwrap(
            service.personalSuggestionCandidates(afterAssetID: nil, limit: 100).first {
                $0.assetID.uuidString.hasPrefix("21000000-")
                    && !fixture.positiveIDs.contains($0.assetID)
                    && !fixture.negativeIDs.contains($0.assetID)
            }
        )

        XCTAssertEqual(
            try service.replaceStandardSuggestions(
                assetID: candidate.assetID,
                contentRevision: candidate.contentRevision,
                suggestions: [makeStandardReviewSuggestion(package: package)],
                expectedTarget: StandardModelSuggestionTarget(
                    standardPackID: package.standardPackID,
                    standardPackRevision: package.standardPackRevision
                )
            ),
            1
        )

        let overview = try XCTUnwrap(service.tagOverviews().first { $0.id == waterTag.id })
        XCTAssertEqual(overview.pendingSuggestionCount, 1)
        XCTAssertTrue(overview.canReview)
        XCTAssertFalse(overview.canGenerate)
        XCTAssertFalse(overview.canUpdate)
        XCTAssertEqual(try service.totalPendingSuggestionCount(), 1)
        XCTAssertEqual(
            try service.pendingSuggestionsForAsset(assetID: candidate.assetID),
            [
                AssetPendingSuggestion(
                    tagID: waterTag.id,
                    displayName: "Water",
                    suggestionOrigin: .standardModel
                ),
            ]
        )
        let page = try service.fetchReviewQueue(tagID: waterTag.id, cursor: nil, limit: 10)
        XCTAssertEqual(page.items.map(\.assetID), [candidate.assetID])
        XCTAssertEqual(page.items.first?.suggestionOrigin, .standardModel)

        _ = try fixture.tags.batchAccept(
            tagID: waterTag.id,
            assetIDs: [candidate.assetID],
            timestampMs: fixture.cutoffMs + 2
        )

        XCTAssertEqual(try service.totalPendingSuggestionCount(), 0)
        XCTAssertTrue(
            try service.fetchReviewQueue(tagID: waterTag.id, cursor: nil, limit: 10).items.isEmpty
        )
        XCTAssertTrue(
            try service.pendingSuggestionsForAsset(assetID: candidate.assetID).isEmpty
        )
    }

    func testStandardSuggestionExpandsOntologyAncestorsWithDirectProvenance() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 8)
        let package = makeStandardReviewPackage(includeAncestors: true)
        _ = try fixture.tags.installStandardOntologyPackage(
            package,
            timestampMs: fixture.cutoffMs
        )
        let handler = makeHandler(database: fixture.database, loader: fixture.loader, queue: fixture.queue)
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: fixture.queue,
            executionCoordinator: makeCoordinator(
                database: fixture.database,
                handler: handler,
                queue: fixture.queue
            ),
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs + 1)
        )
        let candidate = try XCTUnwrap(
            service.personalSuggestionCandidates(afterAssetID: nil, limit: 100).first {
                $0.assetID.uuidString.hasPrefix("21000000-")
                    && !fixture.positiveIDs.contains($0.assetID)
                    && !fixture.negativeIDs.contains($0.assetID)
            }
        )

        XCTAssertEqual(
            try service.replaceStandardSuggestions(
                assetID: candidate.assetID,
                contentRevision: candidate.contentRevision,
                suggestions: [makeStandardReviewSuggestion(package: package)],
                expectedTarget: StandardModelSuggestionTarget(
                    standardPackID: package.standardPackID,
                    standardPackRevision: package.standardPackRevision
                )
            ),
            3
        )

        try fixture.database.pool.read { db in
            XCTAssertEqual(
                try String.fetchAll(
                    db,
                    sql: """
                    SELECT binding.concept_id || ':'
                        || COALESCE(prediction.derived_from_concept_id, 'direct')
                    FROM standard_prediction prediction
                    JOIN standard_tag_binding binding ON binding.tag_id = prediction.tag_id
                    WHERE prediction.asset_id = ?
                    ORDER BY binding.concept_id
                    """,
                    arguments: [candidate.assetID.uuidString.lowercased()]
                ),
                [
                    "scene.environment:scene.water",
                    "scene.outdoor:scene.water",
                    "scene.water:direct",
                ]
            )
        }
    }

    func testStandardAncestorExpansionPrefersDirectThenHighestScore() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 8)
        let package = makeStandardReviewPackage(includeAncestors: true)
        _ = try fixture.tags.installStandardOntologyPackage(
            package,
            timestampMs: fixture.cutoffMs
        )
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: fixture.queue,
            executionCoordinator: makeCoordinator(
                database: fixture.database,
                handler: makeHandler(
                    database: fixture.database,
                    loader: fixture.loader,
                    queue: fixture.queue
                ),
                queue: fixture.queue
            ),
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs + 1)
        )
        let candidate = try XCTUnwrap(
            service.personalSuggestionCandidates(afterAssetID: nil, limit: 100).first {
                $0.assetID.uuidString.hasPrefix("21000000-")
                    && !fixture.positiveIDs.contains($0.assetID)
                    && !fixture.negativeIDs.contains($0.assetID)
            }
        )

        XCTAssertEqual(
            try service.replaceStandardSuggestions(
                assetID: candidate.assetID,
                contentRevision: candidate.contentRevision,
                suggestions: [
                    makeStandardReviewSuggestion(
                        package: package,
                        conceptID: "scene.water",
                        score: 0.9
                    ),
                    makeStandardReviewSuggestion(
                        package: package,
                        conceptID: "scene.outdoor",
                        score: 0.1
                    ),
                ],
                expectedTarget: StandardModelSuggestionTarget(
                    standardPackID: package.standardPackID,
                    standardPackRevision: package.standardPackRevision
                )
            ),
            3
        )

        try fixture.database.pool.read { db in
            XCTAssertEqual(
                try String.fetchAll(
                    db,
                    sql: """
                    SELECT binding.concept_id || ':'
                        || COALESCE(prediction.derived_from_concept_id, 'direct')
                        || ':' || printf('%.1f', prediction.score)
                    FROM standard_prediction prediction
                    JOIN standard_tag_binding binding ON binding.tag_id = prediction.tag_id
                    WHERE prediction.asset_id = ?
                    ORDER BY binding.concept_id
                    """,
                    arguments: [candidate.assetID.uuidString.lowercased()]
                ),
                [
                    "scene.environment:scene.water:0.9",
                    "scene.outdoor:direct:0.1",
                    "scene.water:direct:0.9",
                ]
            )
        }
    }

    func testStandardSuggestionIdentityMismatchRollsBackWholeReplacement() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 8)
        let package = makeStandardReviewPackage()
        _ = try fixture.tags.installStandardOntologyPackage(
            package,
            timestampMs: fixture.cutoffMs
        )
        let handler = makeHandler(database: fixture.database, loader: fixture.loader, queue: fixture.queue)
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: fixture.queue,
            executionCoordinator: makeCoordinator(
                database: fixture.database,
                handler: handler,
                queue: fixture.queue
            ),
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs + 1)
        )
        let candidate = try XCTUnwrap(
            service.personalSuggestionCandidates(afterAssetID: nil, limit: 100).first {
                $0.assetID.uuidString.hasPrefix("21000000-")
                    && !fixture.positiveIDs.contains($0.assetID)
                    && !fixture.negativeIDs.contains($0.assetID)
            }
        )
        let mismatched = makeStandardReviewSuggestion(
            package: package,
            conceptID: "scene.unknown"
        )

        XCTAssertThrowsError(
            try service.replaceStandardSuggestions(
                assetID: candidate.assetID,
                contentRevision: candidate.contentRevision,
                suggestions: [makeStandardReviewSuggestion(package: package), mismatched],
                expectedTarget: StandardModelSuggestionTarget(
                    standardPackID: package.standardPackID,
                    standardPackRevision: package.standardPackRevision
                )
            )
        ) { error in
            XCTAssertEqual(error as? PersonalizationReviewError, .persistenceFailure)
        }

        try fixture.database.pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM standard_prediction"), 0)
        }
    }

    func testPersonalSuggestionPublishFailsClosedAfterBundleTagIsArchived() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 8)
        let handler = makeHandler(database: fixture.database, loader: fixture.loader, queue: fixture.queue)
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: fixture.queue,
            executionCoordinator: makeCoordinator(
                database: fixture.database,
                handler: handler,
                queue: fixture.queue
            ),
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs)
        )
        let capability = try makePersonalCapability(
            database: fixture.database,
            tagIDs: [fixture.tagID],
            bundleRevision: "bundle-r1"
        )
        let candidate = try XCTUnwrap(
            service.personalSuggestionCandidates(afterAssetID: nil, limit: 100).first {
                $0.assetID.uuidString.hasPrefix("21000000-")
                    && !fixture.positiveIDs.contains($0.assetID)
                    && !fixture.negativeIDs.contains($0.assetID)
            }
        )
        try service.activatePersonalSuggestionBundle(capability)
        _ = try fixture.tags.archiveTag(tagID: fixture.tagID, timestampMs: fixture.cutoffMs + 1)

        XCTAssertThrowsError(
            try service.replacePersonalSuggestions(
                candidate: candidate,
                predictions: [PersonalSuggestionPrediction(tagID: fixture.tagID, score: 0.75)],
                expectedCapability: capability
            )
        )
    }

    func testActivatingNewPersonalBundleInvalidatesOldSuggestionsAndIdentity() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 8)
        let handler = makeHandler(database: fixture.database, loader: fixture.loader, queue: fixture.queue)
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: fixture.queue,
            executionCoordinator: makeCoordinator(
                database: fixture.database,
                handler: handler,
                queue: fixture.queue
            ),
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs)
        )
        let oldCapability = try makePersonalCapability(
            database: fixture.database,
            tagIDs: [fixture.tagID],
            bundleRevision: "bundle-r1"
        )
        let newCapability = try makePersonalCapability(
            database: fixture.database,
            tagIDs: [fixture.tagID],
            bundleRevision: "bundle-r2"
        )
        let candidate = try XCTUnwrap(
            service.personalSuggestionCandidates(afterAssetID: nil, limit: 100).first {
                $0.assetID.uuidString.hasPrefix("21000000-")
                    && !fixture.positiveIDs.contains($0.assetID)
                    && !fixture.negativeIDs.contains($0.assetID)
            }
        )
        try service.activatePersonalSuggestionBundle(oldCapability)
        _ = try service.replacePersonalSuggestions(
            candidate: candidate,
            predictions: [PersonalSuggestionPrediction(tagID: fixture.tagID, score: 0.75)],
            expectedCapability: oldCapability
        )
        XCTAssertEqual(try service.totalPendingSuggestionCount(), 1)

        try service.activatePersonalSuggestionBundle(newCapability)

        XCTAssertEqual(try service.totalPendingSuggestionCount(), 0)
        XCTAssertThrowsError(
            try service.replacePersonalSuggestions(
                candidate: candidate,
                predictions: [PersonalSuggestionPrediction(tagID: fixture.tagID, score: 0.75)],
                expectedCapability: oldCapability
            )
        )
    }

    func testThreePersonalOriginsRemainParallelWithStableIdentityScoreAndCounts() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 8, preseedPredictions: 1)
        let handler = makeHandler(database: fixture.database, loader: fixture.loader, queue: fixture.queue)
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: fixture.queue,
            executionCoordinator: makeCoordinator(
                database: fixture.database,
                handler: handler,
                queue: fixture.queue
            ),
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs)
        )
        let centroidCapability = try makePersonalCapability(
            database: fixture.database,
            tagIDs: [fixture.tagID],
            bundleRevision: "bundle-r1"
        )
        let adamWCapability = try makePersonalCapability(
            database: fixture.database,
            tagIDs: [fixture.tagID],
            bundleRevision: "bundle-adamw-r1",
            method: .personalAdamW
        )
        let overlappingAssetID = UUID(
            uuidString: "21000000-0000-4000-8000-000000000005"
        )!
        let candidate = try XCTUnwrap(
            service.personalSuggestionCandidates(afterAssetID: nil, limit: 100).first {
                $0.assetID == overlappingAssetID
            }
        )
        try service.activatePersonalSuggestionBundle(centroidCapability)
        _ = try service.replacePersonalSuggestions(
            candidate: candidate,
            predictions: [PersonalSuggestionPrediction(tagID: fixture.tagID, score: 0.75)],
            expectedCapability: centroidCapability
        )
        try service.activatePersonalSuggestionBundle(adamWCapability)
        _ = try service.replacePersonalSuggestions(
            candidate: candidate,
            predictions: [PersonalSuggestionPrediction(tagID: fixture.tagID, score: 0.95)],
            expectedCapability: adamWCapability
        )

        let page = try service.fetchReviewQueue(tagID: fixture.tagID, cursor: nil, limit: 10)
        let overlapping = page.items.filter { $0.assetID == overlappingAssetID }
        XCTAssertEqual(overlapping.count, 3)
        XCTAssertEqual(
            overlapping.map(\.suggestionOrigin),
            [.personalAdamW, .personalModel, .featurePrint]
        )
        XCTAssertEqual(overlapping.map(\.score), [0.95, 0.75, 0.5])
        XCTAssertEqual(Set(overlapping.map(\.id)).count, 3)
        let firstPage = try service.fetchReviewQueue(
            tagID: fixture.tagID,
            cursor: nil,
            limit: 2
        )
        let secondPage = try service.fetchReviewQueue(
            tagID: fixture.tagID,
            cursor: firstPage.nextCursor,
            limit: 10
        )
        XCTAssertEqual(
            (firstPage.items + secondPage.items)
                .filter { $0.assetID == overlappingAssetID }
                .map(\.suggestionOrigin),
            [.personalAdamW, .personalModel, .featurePrint]
        )
        let overview = try XCTUnwrap(
            service.tagOverviews().first(where: { $0.id == fixture.tagID })
        )
        XCTAssertEqual(overview.pendingSuggestionCount, 3)
        XCTAssertEqual(
            overview.pendingSuggestionCounts,
            SuggestionOriginCounts(
                featurePrint: 1,
                standardModel: 0,
                personalModel: 1,
                personalAdamW: 1
            )
        )
        XCTAssertEqual(
            try service.pendingSuggestionsForAsset(assetID: overlappingAssetID),
            [
                AssetPendingSuggestion(
                    tagID: fixture.tagID,
                    displayName: "Family",
                    suggestionOrigin: .personalAdamW
                ),
                AssetPendingSuggestion(
                    tagID: fixture.tagID,
                    displayName: "Family",
                    suggestionOrigin: .personalModel
                ),
                AssetPendingSuggestion(
                    tagID: fixture.tagID,
                    displayName: "Family",
                    suggestionOrigin: .featurePrint
                ),
            ]
        )
        XCTAssertEqual(try service.totalPendingSuggestionCount(), 3)

        let decision = try fixture.tags.batchReject(
            tagID: fixture.tagID,
            assetIDs: [overlappingAssetID],
            timestampMs: fixture.cutoffMs + 1
        )
        XCTAssertTrue(
            try service.fetchReviewQueue(
                tagID: fixture.tagID,
                cursor: nil,
                limit: 10
            ).items.isEmpty
        )
        XCTAssertTrue(
            try service.pendingSuggestionsForAsset(assetID: overlappingAssetID).isEmpty
        )
        XCTAssertEqual(try service.totalPendingSuggestionCount(), 0)
        let persistedDecision = try fixture.database.pool.read { db in
            try String.fetchOne(
                db,
                sql: """
                SELECT decision FROM asset_tag_decision
                WHERE asset_id = ? AND tag_id = ?
                """,
                arguments: [
                    overlappingAssetID.uuidString.lowercased(),
                    fixture.tagID.uuidString.lowercased(),
                ]
            )
        }
        XCTAssertEqual(persistedDecision, "rejected")

        try fixture.tags.restorePriorStates(
            TagMutationPriorStateSnapshot(
                tagID: fixture.tagID,
                priorStates: decision.priorStates
            ),
            timestampMs: fixture.cutoffMs + 2
        )
        XCTAssertEqual(
            try service.fetchReviewQueue(
                tagID: fixture.tagID,
                cursor: nil,
                limit: 10
            ).items.filter { $0.assetID == overlappingAssetID }.count,
            3
        )
    }

    func testReviewQueueTagFiltersApplyBeforePagination() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 10, preseedPredictions: 5)
        let review = GRDBPersonalizationReviewRepository(database: fixture.database)
        let candidates = try review.fetchReviewQueuePage(
            tagID: fixture.tagID, cursor: nil, limit: 20
        ).items
        XCTAssertEqual(candidates.count, 5)
        let place = try fixture.tags.createTag(
            rawName: "Place", timestampMs: fixture.cutoffMs + 1
        )
        let activity = try fixture.tags.createTag(
            rawName: "Activity", timestampMs: fixture.cutoffMs + 2
        )
        try seedDecisions(
            database: fixture.database,
            tagID: place.id,
            accepted: [candidates[0].assetID, candidates[2].assetID],
            rejected: [candidates[3].assetID]
        )
        try seedDecisions(
            database: fixture.database,
            tagID: activity.id,
            accepted: [candidates[1].assetID, candidates[2].assetID],
            rejected: []
        )
        let decisions = [
            TagDecisionFilter(tagID: place.id, decision: .accepted),
            TagDecisionFilter(tagID: activity.id, decision: .accepted),
        ]
        let anyFilter = ReviewQueueTagFilter(decisions: decisions, matchMode: .any)
        var cursor: ReviewQueueCursor?
        var found: [UUID] = []
        repeat {
            let page = try review.fetchReviewQueuePage(
                tagID: fixture.tagID,
                tagFilter: anyFilter,
                cursor: cursor,
                limit: 1
            )
            found += page.items.map(\.assetID)
            cursor = page.nextCursor
        } while cursor != nil
        XCTAssertEqual(Set(found), Set(candidates.prefix(3).map(\.assetID)))
        XCTAssertEqual(found.count, 3)

        let allFilter = ReviewQueueTagFilter(decisions: decisions, matchMode: .all)
        XCTAssertEqual(
            try review.fetchReviewQueuePage(
                tagID: fixture.tagID, tagFilter: allFilter, cursor: nil, limit: 20
            ).items.map(\.assetID),
            [candidates[2].assetID]
        )
        let excludedFilter = ReviewQueueTagFilter(
            decisions: [decisions[0]], excludedTagIDs: [activity.id]
        )
        XCTAssertEqual(
            try review.fetchReviewQueuePage(
                tagID: fixture.tagID, tagFilter: excludedFilter, cursor: nil, limit: 20
            ).items.map(\.assetID),
            [candidates[0].assetID]
        )
        let rejectedFilter = ReviewQueueTagFilter(decisions: [
            TagDecisionFilter(tagID: place.id, decision: .rejected),
        ])
        XCTAssertEqual(
            try review.fetchReviewQueuePage(
                tagID: fixture.tagID, tagFilter: rejectedFilter, cursor: nil, limit: 20
            ).items.map(\.assetID),
            [candidates[3].assetID]
        )
    }

    func testPersistentPersonalLibraryPayloadContainsOnlyCatalogAndBundleFacts() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 6)
        let capability = try makePersonalCapability(
            database: fixture.database,
            tagIDs: [fixture.tagID],
            bundleRevision: "bundle-r1"
        )
        let command = try PersonalLibrarySuggestionsJobEnqueue.makeEnqueueCommand(
            jobID: UUID(),
            sourceIDs: [fixture.sourceID],
            catalogCutoffMs: fixture.cutoffMs,
            capability: capability,
            notBeforeMs: fixture.cutoffMs
        )

        let payload = try PersonalLibrarySuggestionsCodec.decodePayload(command.payload)
        XCTAssertEqual(command.kind, PersonalLibrarySuggestionsJobFactory.kind)
        XCTAssertEqual(payload.sourceIDs, [fixture.sourceID])
        XCTAssertEqual(payload.catalogCutoffMs, fixture.cutoffMs)
        XCTAssertEqual(payload.capability, capability)
        XCTAssertEqual(payload.capability.target.mediaKind, .image)

        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: command.payload) as? [String: Any]
        )
        XCTAssertEqual(
            Set(object.keys),
            ["contractVersion", "sourceIDs", "catalogCutoffMs", "capability"]
        )
        let encoded = try XCTUnwrap(String(data: command.payload, encoding: .utf8))
        for forbidden in ["path", "bookmark", "bytes"] {
            XCTAssertFalse(encoded.localizedCaseInsensitiveContains(forbidden))
        }
    }

    func testPersistentPersonalLibraryCheckpointCountsMultipleSuggestionsForOneAsset() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 1)
        let capability = try makePersonalCapability(
            database: fixture.database,
            tagIDs: [fixture.tagID],
            bundleRevision: "bundle-r1"
        )
        let checkpoint = PersonalLibrarySuggestionsCheckpoint(
            lastAssetID: UUID(),
            capability: capability,
            checkedCount: 1,
            suggestedCount: 2,
            skippedCount: 0
        )

        XCTAssertEqual(
            try PersonalLibrarySuggestionsCodec.decodeCheckpoint(
                PersonalLibrarySuggestionsCodec.encodeCheckpoint(checkpoint)
            ),
            checkpoint
        )
    }

    func testPersistentPersonalLibraryJobRollsBackThenResumesFromItsCheckpoint() async throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 6)
        let capability = try makePersonalCapability(
            database: fixture.database,
            tagIDs: [fixture.tagID],
            bundleRevision: "bundle-r1"
        )
        let review = GRDBPersonalizationReviewRepository(database: fixture.database)
        try review.activatePersonalSuggestionBundle(
            capability,
            activatedAtMs: fixture.cutoffMs
        )
        _ = try fixture.queue.enqueue(
            PersonalLibrarySuggestionsJobEnqueue.makeEnqueueCommand(
                jobID: UUID(),
                sourceIDs: [fixture.sourceID],
                catalogCutoffMs: fixture.cutoffMs,
                capability: capability,
                notBeforeMs: JobTestSupport.baseTimeMs
            )
        )
        let images = StubPersonalLibrarySuggestionImages()
        let client = StubPersistentPersonalSuggestionClient(capability: capability)
        let failure = OneShotPersonalPublishFailure()
        let failingHandler = PersonalLibrarySuggestionsHandler(
            dependencies: PersonalLibrarySuggestionsHandlerDependencies(
                database: fixture.database,
                queue: fixture.queue,
                images: images,
                client: client,
                catalogScopeID: try fixture.database.catalogScopeID(),
                clock: FixedJobClock(nowMs: fixture.cutoffMs),
                publishFailureInjector: { try failure.failOnce() }
            )
        )
        let failingCoordinator = JobExecutionCoordinator(
            queue: fixture.queue,
            registry: MultiJobHandlerRegistry(handlers: [failingHandler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: fixture.queue)
        )

        let first = try await failingCoordinator.claimAndExecuteOnceAsync(
            personalLibrarySuggestionClaim()
        )
        let failed = try XCTUnwrap(first?.snapshot)
        XCTAssertEqual(failed.state, .retryableFailed)
        XCTAssertEqual(try review.totalPendingSuggestionCount(), 0)
        XCTAssertEqual(
            try PersonalLibrarySuggestionsCodec.checkpoint(from: failed.checkpoint),
            .empty
        )

        try fixture.queue.settleRetryableJobs()
        let handler = PersonalLibrarySuggestionsHandler(
            dependencies: PersonalLibrarySuggestionsHandlerDependencies(
                database: fixture.database,
                queue: fixture.queue,
                images: images,
                client: client,
                catalogScopeID: try fixture.database.catalogScopeID(),
                clock: FixedJobClock(nowMs: fixture.cutoffMs)
            )
        )
        let coordinator = JobExecutionCoordinator(
            queue: fixture.queue,
            registry: MultiJobHandlerRegistry(handlers: [handler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: fixture.queue)
        )
        let resumed = try await coordinator.claimAndExecuteOnceAsync(
            personalLibrarySuggestionClaim()
        )
        let completed = try XCTUnwrap(resumed?.snapshot)
        let checkpoint = try PersonalLibrarySuggestionsCodec.checkpoint(from: completed.checkpoint)

        XCTAssertEqual(completed.state, .completed)
        XCTAssertEqual(checkpoint.capability, capability)
        XCTAssertEqual(checkpoint.checkedCount, completed.progress.total)
        XCTAssertGreaterThan(try review.totalPendingSuggestionCount(), 0)
    }

    func testPersistentPersonalLibraryJobInvalidatesSuggestionsWhenBundleIdentityChanges() async throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 6)
        let capability = try makePersonalCapability(
            database: fixture.database,
            tagIDs: [fixture.tagID],
            bundleRevision: "bundle-r1"
        )
        let changedCapability = try makePersonalCapability(
            database: fixture.database,
            tagIDs: [fixture.tagID],
            bundleRevision: "bundle-r2"
        )
        let review = GRDBPersonalizationReviewRepository(database: fixture.database)
        try review.activatePersonalSuggestionBundle(
            capability,
            activatedAtMs: fixture.cutoffMs
        )
        try seedPersonalSuggestion(
            review: review,
            tagID: fixture.tagID,
            capability: capability,
            createdAtMs: fixture.cutoffMs
        )
        XCTAssertEqual(try review.totalPendingSuggestionCount(), 1)

        _ = try fixture.queue.enqueue(
            PersonalLibrarySuggestionsJobEnqueue.makeEnqueueCommand(
                jobID: UUID(),
                sourceIDs: [fixture.sourceID],
                catalogCutoffMs: fixture.cutoffMs,
                capability: capability,
                notBeforeMs: JobTestSupport.baseTimeMs
            )
        )
        let handler = PersonalLibrarySuggestionsHandler(
            dependencies: PersonalLibrarySuggestionsHandlerDependencies(
                database: fixture.database,
                queue: fixture.queue,
                images: StubPersonalLibrarySuggestionImages(),
                client: StubPersistentPersonalSuggestionClient(capability: changedCapability),
                catalogScopeID: try fixture.database.catalogScopeID(),
                clock: FixedJobClock(nowMs: fixture.cutoffMs)
            )
        )
        let coordinator = JobExecutionCoordinator(
            queue: fixture.queue,
            registry: MultiJobHandlerRegistry(handlers: [handler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: fixture.queue)
        )

        let result = try await coordinator.claimAndExecuteOnceAsync(
            personalLibrarySuggestionClaim()
        )
        let failed = try XCTUnwrap(result?.snapshot)

        XCTAssertEqual(failed.state, .terminalFailed)
        XCTAssertEqual(failed.lastErrorCode, .personalLibraryBundleMismatch)
        XCTAssertEqual(try review.totalPendingSuggestionCount(), 0)
        XCTAssertFalse(try review.personalSuggestionCapabilityMatches(capability))
    }

    func testPersistentPersonalLibraryJobPreservesSuggestionsWhenServiceIsUnavailable() async throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 6)
        let capability = try makePersonalCapability(
            database: fixture.database,
            tagIDs: [fixture.tagID],
            bundleRevision: "bundle-r1"
        )
        let review = GRDBPersonalizationReviewRepository(database: fixture.database)
        try review.activatePersonalSuggestionBundle(
            capability,
            activatedAtMs: fixture.cutoffMs
        )
        try seedPersonalSuggestion(
            review: review,
            tagID: fixture.tagID,
            capability: capability,
            createdAtMs: fixture.cutoffMs
        )

        _ = try fixture.queue.enqueue(
            PersonalLibrarySuggestionsJobEnqueue.makeEnqueueCommand(
                jobID: UUID(),
                sourceIDs: [fixture.sourceID],
                catalogCutoffMs: fixture.cutoffMs,
                capability: capability,
                notBeforeMs: JobTestSupport.baseTimeMs
            )
        )
        let handler = PersonalLibrarySuggestionsHandler(
            dependencies: PersonalLibrarySuggestionsHandlerDependencies(
                database: fixture.database,
                queue: fixture.queue,
                images: StubPersonalLibrarySuggestionImages(),
                client: UnavailablePersistentPersonalSuggestionClient(),
                catalogScopeID: try fixture.database.catalogScopeID(),
                clock: FixedJobClock(nowMs: fixture.cutoffMs)
            )
        )
        let coordinator = JobExecutionCoordinator(
            queue: fixture.queue,
            registry: MultiJobHandlerRegistry(handlers: [handler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: fixture.queue)
        )

        let result = try await coordinator.claimAndExecuteOnceAsync(
            personalLibrarySuggestionClaim()
        )
        let failed = try XCTUnwrap(result?.snapshot)

        XCTAssertEqual(failed.state, .retryableFailed)
        XCTAssertEqual(failed.lastErrorCode, .personalLibraryServiceUnavailable)
        XCTAssertEqual(try review.totalPendingSuggestionCount(), 1)
        XCTAssertTrue(try review.personalSuggestionCapabilityMatches(capability))
    }

    func testPersistentPersonalLibraryJobPausesAtOneAssetThenResumes() async throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 6)
        let capability = try makePersonalCapability(
            database: fixture.database,
            tagIDs: [fixture.tagID],
            bundleRevision: "bundle-r1"
        )
        let review = GRDBPersonalizationReviewRepository(database: fixture.database)
        try review.activatePersonalSuggestionBundle(
            capability,
            activatedAtMs: fixture.cutoffMs
        )
        let jobID = UUID()
        _ = try fixture.queue.enqueue(
            PersonalLibrarySuggestionsJobEnqueue.makeEnqueueCommand(
                jobID: jobID,
                sourceIDs: [fixture.sourceID],
                catalogCutoffMs: fixture.cutoffMs,
                capability: capability,
                notBeforeMs: JobTestSupport.baseTimeMs
            )
        )
        let client = StubPersistentPersonalSuggestionClient(capability: capability)
        let pausingHandler = PersonalLibrarySuggestionsHandler(
            dependencies: PersonalLibrarySuggestionsHandlerDependencies(
                database: fixture.database,
                queue: fixture.queue,
                images: PausingPersonalLibrarySuggestionImages(
                    queue: fixture.queue,
                    jobID: jobID
                ),
                client: client,
                catalogScopeID: try fixture.database.catalogScopeID(),
                clock: FixedJobClock(nowMs: fixture.cutoffMs)
            )
        )
        let pausingCoordinator = JobExecutionCoordinator(
            queue: fixture.queue,
            registry: MultiJobHandlerRegistry(handlers: [pausingHandler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: fixture.queue)
        )

        let first = try await pausingCoordinator.claimAndExecuteOnceAsync(
            personalLibrarySuggestionClaim()
        )
        let paused = try XCTUnwrap(first?.snapshot)
        let pausedCheckpoint = try PersonalLibrarySuggestionsCodec.checkpoint(
            from: paused.checkpoint
        )
        XCTAssertEqual(paused.state, .paused)
        XCTAssertEqual(paused.progress.completed, 1)
        XCTAssertEqual(pausedCheckpoint.checkedCount, 1)

        _ = try fixture.queue.applyStateCommand(
            JobStateCommand(
                jobID: jobID,
                operation: .resume(notBeforeMs: JobTestSupport.baseTimeMs)
            )
        )
        let resumedHandler = PersonalLibrarySuggestionsHandler(
            dependencies: PersonalLibrarySuggestionsHandlerDependencies(
                database: fixture.database,
                queue: fixture.queue,
                images: StubPersonalLibrarySuggestionImages(),
                client: client,
                catalogScopeID: try fixture.database.catalogScopeID(),
                clock: FixedJobClock(nowMs: fixture.cutoffMs)
            )
        )
        let resumedCoordinator = JobExecutionCoordinator(
            queue: fixture.queue,
            registry: MultiJobHandlerRegistry(handlers: [resumedHandler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: fixture.queue)
        )

        let resumed = try await resumedCoordinator.claimAndExecuteOnceAsync(
            personalLibrarySuggestionClaim()
        )
        let completed = try XCTUnwrap(resumed?.snapshot)
        let completedCheckpoint = try PersonalLibrarySuggestionsCodec.checkpoint(
            from: completed.checkpoint
        )
        XCTAssertEqual(completed.state, .completed)
        XCTAssertEqual(completedCheckpoint.checkedCount, completed.progress.total)
    }

    func testPhotosSamplesCountTowardSuggestionReadiness() throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()
        let photosSourceID = UUID(uuidString: "22000000-0000-4000-8000-000000000001")!
        let tagID = UUID(uuidString: "33000000-0000-4000-8000-000000000001")!
        let assetIDs = (1 ... 4).map {
            UUID(uuidString: String(format: "44000000-0000-4000-8000-%012X", $0))!
        }
        try fixture.database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO source (id, kind, display_name, bookmark, state, created_at_ms, updated_at_ms)
                VALUES (?, 'photos', 'Apple Photos', NULL, 'active', ?, ?)
                """,
                arguments: [
                    photosSourceID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs,
                    DatabaseTestSupport.timestampMs,
                ]
            )
            try db.execute(
                sql: """
                INSERT INTO tag (id, name, normalized_name, state, created_at_ms, updated_at_ms)
                VALUES (?, 'Travel', 'travel', 'active', ?, ?)
                """,
                arguments: [
                    tagID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs,
                    DatabaseTestSupport.timestampMs,
                ]
            )
            for (index, assetID) in assetIDs.enumerated() {
                try db.execute(
                    sql: """
                    INSERT INTO asset (
                        id, source_id, locator_kind, relative_path, photos_local_identifier,
                        media_type, availability, record_created_at_ms, record_updated_at_ms, file_name
                    ) VALUES (?, ?, 'photos', NULL, ?, 'public.jpeg', 'available', ?, ?, ?)
                    """,
                    arguments: [
                        assetID.uuidString.lowercased(), photosSourceID.uuidString.lowercased(),
                        "photos-local-\(index)", DatabaseTestSupport.timestampMs,
                        DatabaseTestSupport.timestampMs, "photo-\(index).jpg",
                    ]
                )
            }
        }
        try seedDecisions(
            database: fixture.database,
            tagID: tagID,
            accepted: Array(assetIDs.prefix(2)),
            rejected: Array(assetIDs.suffix(2))
        )
        let queue = JobTestSupport.makeQueue(database: fixture.database)
        let handler = makeHandler(
            database: fixture.database,
            loader: StubSyncFeatureVectorLoader(database: fixture.database, vectors: [:]),
            queue: queue
        )
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: queue,
            executionCoordinator: makeCoordinator(database: fixture.database, handler: handler, queue: queue),
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: DatabaseTestSupport.timestampMs)
        )

        let overview = try XCTUnwrap(service.tagOverviews().first(where: { $0.id == tagID }))
        XCTAssertEqual(overview.acceptedSampleCount, 2)
        XCTAssertEqual(overview.rejectedSampleCount, 2)
        XCTAssertEqual(overview.recommendedPositiveSampleGap, 2)
        XCTAssertEqual(overview.recommendedNegativeSampleGap, 2)
        XCTAssertTrue(overview.canGenerate)
    }

    func testEnqueueFreezesActiveFolderAndPhotosSources() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 4)
        let photosSourceID = UUID(uuidString: "22000000-0000-4000-8000-000000000002")!
        let activeFolderSourceIDs = try fixture.database.pool.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT id FROM source WHERE kind = 'folder' AND state = 'active'"
            ).compactMap(UUID.init(uuidString:))
        }
        try fixture.database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO source (id, kind, display_name, bookmark, state, created_at_ms, updated_at_ms)
                VALUES (?, 'photos', 'Apple Photos', NULL, 'active', ?, ?)
                """,
                arguments: [
                    photosSourceID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs,
                    DatabaseTestSupport.timestampMs,
                ]
            )
        }
        let handler = makeHandler(
            database: fixture.database,
            loader: fixture.loader,
            queue: fixture.queue
        )
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: fixture.queue,
            executionCoordinator: makeCoordinator(
                database: fixture.database,
                handler: handler,
                queue: fixture.queue
            ),
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs)
        )

        let jobID = try service.enqueueFullLibrarySuggestions(tagID: fixture.tagID, mode: .generate)
        let payload = try FullLibrarySuggestionsCodec.decodePayload(fixture.queue.fetchJob(id: jobID).payload)

        XCTAssertEqual(Set(payload.sourceIDs), Set(activeFolderSourceIDs + [photosSourceID]))
    }

    func testEnqueueFullLibrarySuggestionsRespectsRequestedSourceSubset() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 4)
        let photosSourceID = UUID(uuidString: "22000000-0000-4000-8000-0000000000A1")!
        try fixture.database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO source (id, kind, display_name, bookmark, state, created_at_ms, updated_at_ms)
                VALUES (?, 'photos', 'Apple Photos', NULL, 'active', ?, ?)
                """,
                arguments: [
                    photosSourceID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs,
                    DatabaseTestSupport.timestampMs,
                ]
            )
        }
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: fixture.queue,
            executionCoordinator: makeCoordinator(
                database: fixture.database,
                handler: makeHandler(
                    database: fixture.database,
                    loader: fixture.loader,
                    queue: fixture.queue
                ),
                queue: fixture.queue
            ),
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs)
        )

        let jobID = try service.enqueueFullLibrarySuggestions(
            tagID: fixture.tagID,
            mode: .generate,
            sourceIDs: [photosSourceID]
        )
        let payload = try FullLibrarySuggestionsCodec.decodePayload(
            fixture.queue.fetchJob(id: jobID).payload
        )
        XCTAssertEqual(payload.sourceIDs, [photosSourceID])
        let run = try XCTUnwrap(
            GRDBTrainingRunRepository(database: fixture.database).fetch(jobID: jobID)
        )
        let summary = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(run.sampleSummaryJSON.utf8))
                as? [String: Any]
        )
        XCTAssertEqual(summary["scopeKind"] as? String, "selectedSources")
        XCTAssertEqual(summary["requestedSourceCount"] as? Int, 1)
        XCTAssertEqual(summary["resolvedSourceCount"] as? Int, 1)
        XCTAssertEqual(run.tagID, fixture.tagID)
        let config = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(run.configJSON.utf8))
                as? [String: Any]
        )
        XCTAssertEqual(config["sourceIDs"] as? [String], [photosSourceID.uuidString.lowercased()])
    }

    func testEnqueueFullLibrarySuggestionsCreatesAuditableFeatureKnnRun() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 4)
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: fixture.queue,
            executionCoordinator: makeCoordinator(
                database: fixture.database,
                handler: makeHandler(
                    database: fixture.database,
                    loader: fixture.loader,
                    queue: fixture.queue
                ),
                queue: fixture.queue
            ),
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs)
        )

        let jobID = try service.enqueueFullLibrarySuggestions(
            tagID: fixture.tagID,
            mode: .generate
        )

        let runs = try GRDBTrainingRunRepository(database: fixture.database)
            .list(method: .featureKnn)
        XCTAssertEqual(runs.count, 1)
        let run = try XCTUnwrap(runs.first)
        let payload = try FullLibrarySuggestionsCodec.decodePayload(
            fixture.queue.fetchJob(id: jobID).payload
        )
        XCTAssertEqual(run.state, .queued)
        XCTAssertEqual(run.jobID, jobID)
        let manifestSHA256 = try XCTUnwrap(run.sampleManifestSHA256)
        let persistedSamples = try GRDBTrainingRunRepository(database: fixture.database)
            .fetchSamples(trainingRunID: run.id)
        XCTAssertEqual(persistedSamples.filter { $0.role == .positive }.count, payload.frozenPositiveSamples.count)
        XCTAssertEqual(persistedSamples.filter { $0.role == .negative }.count, payload.frozenNegativeSamples.count)
        XCTAssertEqual(try TrainingRunSampleManifest.sha256(persistedSamples), manifestSHA256)
        XCTAssertNil(run.startedAtMs)
        XCTAssertNil(run.finishedAtMs)
        let summary = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(run.sampleSummaryJSON.utf8))
                as? [String: Any]
        )
        XCTAssertEqual(summary["positiveCount"] as? Int, payload.frozenPositiveSamples.count)
        XCTAssertEqual(summary["negativeCount"] as? Int, payload.frozenNegativeSamples.count)
        XCTAssertEqual(summary["scopeKind"] as? String, "allActiveSources")
        XCTAssertEqual(summary["requestedSourceCount"] as? Int, 0)
        XCTAssertEqual(summary["resolvedSourceCount"] as? Int, payload.sourceIDs.count)
        XCTAssertEqual((summary["snapshotRevision"] as? String)?.count, 64)
        XCTAssertNil(summary["path"])
        XCTAssertNil(summary["bookmark"])
    }

    func testCompletedFeatureKnnJobPersistsSucceededRunAndArtifactRevision() async throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 4)
        let queue = JobTestSupport.makeQueue(
            database: fixture.database,
            nowMs: fixture.cutoffMs,
            retryDelayMs: 0
        )
        let handler = FullLibrarySuggestionsHandler(
            dependencies: FullLibrarySuggestionsHandlerDependencies(
                database: fixture.database,
                queue: queue,
                featureLoader: fixture.loader,
                clock: FixedJobClock(nowMs: fixture.cutoffMs)
            )
        )
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: queue,
            executionCoordinator: makeCoordinator(
                database: fixture.database,
                handler: handler,
                queue: queue
            ),
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs)
        )
        let jobID = try service.enqueueFullLibrarySuggestions(
            tagID: fixture.tagID,
            mode: .generate
        )

        let didWork = try await service.runPendingSuggestionJobsAsync()
        XCTAssertTrue(didWork)

        let run = try XCTUnwrap(
            GRDBTrainingRunRepository(database: fixture.database).fetch(jobID: jobID)
        )
        XCTAssertEqual(run.state, .succeeded)
        XCTAssertNotNil(run.startedAtMs)
        XCTAssertEqual(run.finishedAtMs, fixture.cutoffMs)
        XCTAssertEqual(run.artifactKind, "tagModelRevision")
        XCTAssertEqual(
            run.artifactRef,
            "tag_model/\(fixture.tagID.uuidString.lowercased())/1"
        )
        let metrics = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(run.metricsJSON.utf8))
                as? [String: Any]
        )
        XCTAssertGreaterThan(metrics["checkedCount"] as? Int ?? 0, 0)
        let result = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(run.resultSummaryJSON.utf8))
                as? [String: Any]
        )
        XCTAssertEqual(result["published"] as? Bool, true)
        XCTAssertEqual(result["partial"] as? Bool, false)
        let completion = try XCTUnwrap(service.featureSuggestionJob(jobID: jobID))
        XCTAssertEqual(completion.state, .completed)
        XCTAssertEqual(completion.candidateCount, metrics["eligibleCount"] as? Int)
        XCTAssertEqual(completion.aboveThresholdCount, metrics["suggestedCount"] as? Int)
        XCTAssertEqual(completion.skippedCount, metrics["skippedCount"] as? Int)
    }

    func testFrozenMultiFrameJobPublishesVersionTwoWithoutUsingLegacyLoader() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 8)
        try fixture.database.pool.write { db in
            try db.execute(sql: "UPDATE asset SET media_kind = 'video', media_type = 'public.mpeg-4', duration_ms = 2000")
        }
        let queue = JobTestSupport.makeQueue(database: fixture.database, nowMs: fixture.cutoffMs, retryDelayMs: 0)
        let loader = StubSyncFeatureVectorLoader(database: fixture.database, vectors: fixture.loader.vectors,
            preprocessingRevision: 2)
        let handler = FullLibrarySuggestionsHandler(dependencies: FullLibrarySuggestionsHandlerDependencies(
            database: fixture.database, queue: queue, featureLoader: fixture.loader,
            clock: FixedJobClock(nowMs: fixture.cutoffMs), multiFrameFeatureLoader: loader))
        let reviewService = PersonalizationReviewService(database: fixture.database, queue: queue,
            executionCoordinator: makeCoordinator(database: fixture.database, handler: handler, queue: queue),
            tags: fixture.tags, clock: FixedJobClock(nowMs: fixture.cutoffMs))
        let jobID = try reviewService.enqueueFullLibrarySuggestions(mediaKind: .video, tagID: fixture.tagID,
            mode: .generate, sourceIDs: [fixture.sourceID], representation: .videoMultiFrame)
        XCTAssertThrowsError(try reviewService.enqueueFullLibrarySuggestions(mediaKind: .video, tagID: fixture.tagID,
            mode: .generate, sourceIDs: [fixture.sourceID], representation: .legacy)) { error in
            XCTAssertEqual(error as? PersonalizationReviewError, .activeJobConflict)
        }
        let run = try XCTUnwrap(GRDBTrainingRunRepository(database: fixture.database).fetch(jobID: jobID))
        let config = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(run.configJSON.utf8)) as? [String: Any])
        XCTAssertEqual(config["representation"] as? Int, 2)
        XCTAssertEqual(config["preprocessingRevision"] as? Int, 2)
        let job = try queue.fetchJob(id: jobID)
        let frozen = try FullLibrarySuggestionsCodec.decodePayload(job.payload)
        XCTAssertEqual(frozen.contractVersion, 2)
        XCTAssertEqual(frozen.representation, .videoMultiFrame)
        let coordinator = makeCoordinator(database: fixture.database, handler: handler, queue: queue)
        _ = try coordinator.claimAndExecuteOnce(personalizationClaim())
        XCTAssertEqual(try queue.fetchJob(id: job.id).state, .completed)
        let versions = try fixture.database.pool.read { db in
            (try Int.fetchOne(db, sql: "SELECT preprocessing_revision FROM tag_model_revision WHERE media_kind = 'video'"),
             try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM tag_model_sample WHERE preprocessing_revision = 2"),
             try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM tag_model_sample WHERE preprocessing_revision = 1"))
        }
        XCTAssertEqual(versions.0, 2)
        XCTAssertEqual(versions.1, frozen.frozenPositiveSamples.count + frozen.frozenNegativeSamples.count)
        XCTAssertEqual(versions.2, 0)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: job.payload) as? [String: Any])
        legacy["contractVersion"] = 1
        legacy.removeValue(forKey: "representation")
        let old = try FullLibrarySuggestionsCodec.decodePayload(JSONSerialization.data(withJSONObject: legacy))
        XCTAssertEqual(old.representation, .legacy)
        legacy["contractVersion"] = 2
        XCTAssertThrowsError(try FullLibrarySuggestionsCodec.decodePayload(JSONSerialization.data(withJSONObject: legacy)))
    }

    func testVideoFeatureKnnJobUsesVideoSamplesAndKeepsPhotoSlotEmpty() async throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 8)
        try await fixture.database.pool.write { db in
            try db.execute(
                sql: """
                UPDATE asset
                SET media_kind = 'video',
                    media_type = 'public.mpeg-4',
                    duration_ms = 2_000
                """
            )
        }
        try GRDBSuggestionThresholdRepository(database: fixture.database).setOverride(
            tagID: fixture.tagID,
            method: .featureKnn,
            minScore: 0,
            updatedAtMs: fixture.cutoffMs
        )
        let queue = JobTestSupport.makeQueue(
            database: fixture.database,
            nowMs: fixture.cutoffMs,
            retryDelayMs: 0
        )
        let handler = FullLibrarySuggestionsHandler(
            dependencies: FullLibrarySuggestionsHandlerDependencies(
                database: fixture.database,
                queue: queue,
                featureLoader: fixture.loader,
                clock: FixedJobClock(nowMs: fixture.cutoffMs)
            )
        )
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: queue,
            executionCoordinator: makeCoordinator(
                database: fixture.database,
                handler: handler,
                queue: queue
            ),
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs)
        )

        let jobID = try service.enqueueFullLibrarySuggestions(
            mediaKind: .video,
            tagID: fixture.tagID,
            mode: .generate,
            sourceIDs: nil
        )
        let payload = try FullLibrarySuggestionsCodec.decodePayload(
            queue.fetchJob(id: jobID).payload
        )
        XCTAssertEqual(payload.mediaKind, .video)
        let didWork = try await service.runPendingSuggestionJobsAsync()
        XCTAssertTrue(didWork)

        let run = try XCTUnwrap(
            GRDBTrainingRunRepository(database: fixture.database).fetch(jobID: jobID)
        )
        XCTAssertEqual(run.mediaKind, .video)
        XCTAssertEqual(run.state, .succeeded)
        let metrics = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(run.metricsJSON.utf8))
                as? [String: Any]
        )
        let suggestedCount = metrics["suggestedCount"] as? Int ?? 0
        XCTAssertGreaterThan(suggestedCount, 0)
        let review = GRDBPersonalizationReviewRepository(database: fixture.database)
        XCTAssertEqual(
            try review.totalPendingSuggestionCount(
                mediaKind: .video,
                sourceIDs: nil
            ),
            suggestedCount
        )
        XCTAssertEqual(
            try review.totalPendingSuggestionCount(
                mediaKind: .image,
                sourceIDs: nil
            ),
            0,
            "视频建议不得泄漏到照片 Review"
        )
        let videoReviewPage = try review.fetchReviewQueuePage(
            mediaKind: .video,
            tagID: fixture.tagID,
            sourceIDs: nil,
            cursor: nil,
            limit: 100
        )
        XCTAssertEqual(videoReviewPage.items.count, suggestedCount)
        let modelKinds = try await fixture.database.pool.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT media_kind FROM tag_model WHERE tag_id = ? ORDER BY media_kind",
                arguments: [fixture.tagID.uuidString.lowercased()]
            )
        }
        XCTAssertEqual(modelKinds, [MediaKind.video.rawValue])

        let workspace = GRDBTrainingWorkspaceRepository(database: fixture.database)
        XCTAssertTrue(
            try workspace.snapshot(mediaKind: .image, method: nil, limit: 50)
                .slots
                .allSatisfy { !$0.isPublished }
        )
        XCTAssertEqual(
            try workspace.snapshot(mediaKind: .video, method: nil, limit: 50)
                .slots
                .first(where: { $0.method == .featureKnn })?
                .isPublished,
            true
        )
    }

    func testCancellingQueuedFeatureKnnJobFinishesRunAsCancelled() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 4)
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: fixture.queue,
            executionCoordinator: makeCoordinator(
                database: fixture.database,
                handler: makeHandler(
                    database: fixture.database,
                    loader: fixture.loader,
                    queue: fixture.queue
                ),
                queue: fixture.queue
            ),
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs)
        )
        let jobID = try service.enqueueFullLibrarySuggestions(
            tagID: fixture.tagID,
            mode: .generate
        )

        try service.cancelSuggestionJob(jobID: jobID)

        let run = try XCTUnwrap(
            GRDBTrainingRunRepository(database: fixture.database).fetch(jobID: jobID)
        )
        XCTAssertEqual(run.state, .cancelled)
        XCTAssertEqual(run.finishedAtMs, fixture.cutoffMs)
        XCTAssertNil(run.artifactRef)
    }

    func testPendingCountsAndReviewQueueFilterBySourceIDs() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 8, preseedPredictions: 2)
        let review = GRDBPersonalizationReviewRepository(database: fixture.database)
        let photosSourceID = UUID(uuidString: "22000000-0000-4000-8000-0000000000A2")!
        let photosAssetID = UUID(uuidString: "23000000-0000-4000-8000-0000000000A2")!
        let folderPendingBefore = try review.totalPendingSuggestionCount()
        XCTAssertGreaterThan(folderPendingBefore, 0)

        try fixture.database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO source (id, kind, display_name, bookmark, state, created_at_ms, updated_at_ms)
                VALUES (?, 'photos', 'Apple Photos', NULL, 'active', ?, ?)
                """,
                arguments: [
                    photosSourceID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs,
                    DatabaseTestSupport.timestampMs,
                ]
            )
            try db.execute(
                sql: """
                INSERT INTO asset (
                    id, source_id, locator_kind, relative_path, photos_local_identifier,
                    locator_state, media_type, file_name, content_revision, availability,
                    record_created_at_ms, record_updated_at_ms
                ) VALUES (?, ?, 'photos', NULL, ?, 'current', 'public.jpeg', ?, 1, 'available', ?, ?)
                """,
                arguments: [
                    photosAssetID.uuidString.lowercased(),
                    photosSourceID.uuidString.lowercased(),
                    "photos-local-\(photosAssetID.uuidString)",
                    "photo.jpg",
                    fixture.cutoffMs,
                    fixture.cutoffMs,
                ]
            )
            try db.execute(
                sql: """
                INSERT INTO prediction (
                    asset_id, tag_id, content_revision, model_revision, score, state, created_at_ms
                ) VALUES (?, ?, 1, 1, 0.8, 'pendingReview', ?)
                """,
                arguments: [
                    photosAssetID.uuidString.lowercased(),
                    fixture.tagID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs,
                ]
            )
        }

        XCTAssertEqual(try review.totalPendingSuggestionCount(), folderPendingBefore + 1)
        XCTAssertEqual(
            try review.totalPendingSuggestionCount(sourceIDs: [fixture.sourceID]),
            folderPendingBefore
        )
        XCTAssertEqual(try review.totalPendingSuggestionCount(sourceIDs: [photosSourceID]), 1)
        XCTAssertEqual(try review.totalPendingSuggestionCount(sourceIDs: []), 0)
        XCTAssertEqual(try review.pendingCount(tagID: fixture.tagID, sourceIDs: [photosSourceID]), 1)

        let photosPage = try review.fetchReviewQueuePage(
            tagID: fixture.tagID,
            sourceIDs: [photosSourceID],
            cursor: nil,
            limit: 10
        )
        XCTAssertEqual(photosPage.items.map(\.assetID), [photosAssetID])

        let folderPage = try review.fetchReviewQueuePage(
            tagID: fixture.tagID,
            sourceIDs: [fixture.sourceID],
            cursor: nil,
            limit: 10
        )
        XCTAssertFalse(folderPage.items.contains(where: { $0.assetID == photosAssetID }))
        XCTAssertEqual(folderPage.items.count, folderPendingBefore)
    }

    func testFrozenAssetPaginationIncludesPhotosWithoutDuplicatesOrPostCutoffRows() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 3)
        let review = GRDBPersonalizationReviewRepository(database: fixture.database)
        let photosSourceID = UUID(uuidString: "22000000-0000-4000-8000-000000000003")!
        let eligiblePhotosIDs = (1 ... 3).map {
            UUID(uuidString: String(format: "23000000-0000-4000-8000-%012X", $0))!
        }
        let postCutoffPhotoID = UUID(uuidString: "23000000-0000-4000-8000-000000000004")!
        let folderIDs = try review.frozenAssetBatch(
            sourceIDs: [fixture.sourceID],
            catalogCutoffMs: fixture.cutoffMs,
            afterAssetID: nil,
            limit: 1_000
        )
        try fixture.database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO source (id, kind, display_name, bookmark, state, created_at_ms, updated_at_ms)
                VALUES (?, 'photos', 'Apple Photos', NULL, 'active', ?, ?)
                """,
                arguments: [
                    photosSourceID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs,
                    DatabaseTestSupport.timestampMs,
                ]
            )
            for assetID in eligiblePhotosIDs + [postCutoffPhotoID] {
                let isPostCutoff = assetID == postCutoffPhotoID
                let timestamp = isPostCutoff ? fixture.cutoffMs + 1 : fixture.cutoffMs
                try db.execute(
                    sql: """
                    INSERT INTO asset (
                        id, source_id, locator_kind, relative_path, photos_local_identifier,
                        locator_state, media_type, file_name, content_revision, availability,
                        record_created_at_ms, record_updated_at_ms
                    ) VALUES (?, ?, 'photos', NULL, ?, 'current', 'public.jpeg', ?, 1, 'available', ?, ?)
                    """,
                    arguments: [
                        assetID.uuidString.lowercased(), photosSourceID.uuidString.lowercased(),
                        "photos-local-\(assetID.uuidString)", "photo.jpg", timestamp, timestamp,
                    ]
                )
            }
        }

        var pagedIDs: [UUID] = []
        var cursor: UUID?
        while true {
            let page = try review.frozenAssetBatch(
                sourceIDs: [fixture.sourceID, photosSourceID],
                catalogCutoffMs: fixture.cutoffMs,
                afterAssetID: cursor,
                limit: 2
            )
            guard !page.isEmpty else { break }
            pagedIDs.append(contentsOf: page)
            cursor = page.last
        }

        XCTAssertEqual(Set(pagedIDs), Set(folderIDs + eligiblePhotosIDs))
        XCTAssertEqual(pagedIDs.count, Set(pagedIDs).count)
        XCTAssertFalse(pagedIDs.contains(postCutoffPhotoID))
        XCTAssertEqual(
            try review.frozenAssetTotal(
                sourceIDs: [fixture.sourceID, photosSourceID],
                catalogCutoffMs: fixture.cutoffMs
            ),
            folderIDs.count + eligiblePhotosIDs.count
        )
    }

    func testDownloadedPhotosPreviewPublishesCurrentRevisionAndReviewQueueItemWithoutPhotoKitRead() async throws {
        let fixture = try CatalogQueryTestSupport.openQueryDatabase()
        let photosSourceID = UUID(uuidString: "27000000-0000-4000-8000-000000000001")!
        let tagID = UUID(uuidString: "28000000-0000-4000-8000-000000000001")!
        let assetIDs = (1 ... 8).map {
            UUID(uuidString: String(format: "29000000-0000-4000-8000-%012X", $0))!
        }
        let cutoffMs = DatabaseTestSupport.timestampMs
        try await fixture.database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO source (id, kind, display_name, bookmark, state, created_at_ms, updated_at_ms)
                VALUES (?, 'photos', 'Apple Photos', NULL, 'active', ?, ?)
                """,
                arguments: [
                    photosSourceID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs,
                    DatabaseTestSupport.timestampMs,
                ]
            )
            try db.execute(
                sql: """
                INSERT INTO tag (id, name, normalized_name, state, created_at_ms, updated_at_ms)
                VALUES (?, 'Photos Travel', 'photos travel', 'active', ?, ?)
                """,
                arguments: [
                    tagID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs,
                    DatabaseTestSupport.timestampMs,
                ]
            )
            for (index, assetID) in assetIDs.enumerated() {
                try db.execute(
                    sql: """
                    INSERT INTO asset (
                        id, source_id, locator_kind, relative_path, photos_local_identifier,
                        locator_state, media_type, file_name, content_revision, availability,
                        record_created_at_ms, record_updated_at_ms
                    ) VALUES (?, ?, 'photos', NULL, ?, 'current', 'public.jpeg', ?, 1, 'available', ?, ?)
                    """,
                    arguments: [
                        assetID.uuidString.lowercased(), photosSourceID.uuidString.lowercased(),
                        "photos-feature-\(index)", "photo-\(index).jpg",
                        DatabaseTestSupport.timestampMs, DatabaseTestSupport.timestampMs,
                    ]
                )
            }
        }
        try seedDecisions(
            database: fixture.database,
            tagID: tagID,
            accepted: Array(assetIDs.prefix(2)),
            rejected: Array(assetIDs.dropFirst(2).prefix(2))
        )
        let positiveImage = try XCTUnwrap(solidJPEG(red: 255, green: 0, blue: 0))
        let negativeImage = try XCTUnwrap(solidJPEG(red: 0, green: 0, blue: 255))
        let photos = JobPhotosFeaturePrintImagePort(images: [
            "photos-feature-0": .success(positiveImage),
            "photos-feature-1": .success(positiveImage),
            "photos-feature-2": .success(negativeImage),
            "photos-feature-3": .success(negativeImage),
            "photos-feature-4": .success(positiveImage),
            "photos-feature-5": .failure(.cloudOnly),
            "photos-feature-6": .failure(.authorizationDenied),
            "photos-feature-7": .success(Data([0x00, 0x01, 0x02])),
        ])
        let testRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ImageAll-\(#function)-\(UUID().uuidString)", isDirectory: true)
        let cachesDirectory = testRoot.appendingPathComponent("Caches/ImageAll", isDirectory: true)
        try FileManager.default.createDirectory(at: cachesDirectory, withIntermediateDirectories: true)
        defer {
            if FileManager.default.fileExists(atPath: testRoot.path) {
                try? FileManager.default.removeItem(at: testRoot)
            }
        }
        let sourceAccess = FolderReconcileSourceAccessService(
            repository: GRDBFolderSourceAuthorizationRepository(database: fixture.database),
            bookmarkPort: FolderReconcileTestSupport.TestBookmarkPort(rootByBookmark: [:]),
            rootValidator: FolderRootValidator(),
            clock: FixedJobClock(nowMs: DatabaseTestSupport.timestampMs)
        )
        let downloadedPreviews = DerivedImageCacheService(
            database: fixture.database,
            cachesDirectory: cachesDirectory,
            sourceAccess: sourceAccess,
            volumeReader: DerivedImageTestSupport.GenerousVolumeReader(
                availableBytes: 50 * DerivedImageTestSupport.gib,
                totalBytes: 100 * DerivedImageTestSupport.gib
            ),
            clock: FixedJobClock(nowMs: DatabaseTestSupport.timestampMs)
        )
        _ = try await downloadedPreviews.storeDownloadedPreview(
            assetID: assetIDs[5],
            sourceBytes: positiveImage
        )
        let featureLoader = FeaturePrintCacheService(
            database: fixture.database,
            cachesDirectory: cachesDirectory,
            sourceAccess: sourceAccess,
            photosImages: photos,
            downloadedPreviews: downloadedPreviews,
            clock: FixedJobClock(nowMs: DatabaseTestSupport.timestampMs)
        )
        let queue = JobTestSupport.makeQueue(database: fixture.database, retryDelayMs: 0)
        let handler = makeHandler(database: fixture.database, loader: featureLoader, queue: queue)
        let coordinator = makeCoordinator(database: fixture.database, handler: handler, queue: queue)
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: queue,
            executionCoordinator: coordinator,
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: cutoffMs)
        )

        let jobID = try service.enqueueFullLibrarySuggestions(tagID: tagID, mode: .generate)
        drainPersonalizationJobs(coordinator: coordinator, maxSteps: 10, queue: queue)

        let facts = try revisionFacts(database: fixture.database, tagID: tagID)
        let reviewPage = try service.fetchReviewQueue(tagID: tagID, cursor: nil, limit: 10)
        let job = try queue.fetchJob(id: jobID)
        XCTAssertEqual(
            job.state,
            .completed,
            "job=\(job); requested=\(photos.requestedLocalIdentifiers)"
        )
        XCTAssertEqual(facts.currentRevision, 1)
        XCTAssertEqual(reviewPage.items.map(\.assetID), [assetIDs[4], assetIDs[5]])
        XCTAssertGreaterThanOrEqual(facts.skippedCount, 2)
        XCTAssertEqual(
            Set(photos.requestedLocalIdentifiers),
            Set((0 ... 7).filter { $0 != 5 }.map { "photos-feature-\($0)" })
        )
    }

    func testPendingSuggestionGenerationPolicyIsUnbounded() {
        XCTAssertEqual(PendingSuggestionGenerationPolicy.unlimitedCount, Int.max)
    }

    func testScansMoreThanFiveHundredAssetsInSingleRevisionWithoutDuplicateCursor() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 520)
        let handler = makeHandler(database: fixture.database, loader: fixture.loader, queue: fixture.queue)
        let coordinator = makeCoordinator(database: fixture.database, handler: handler, queue: fixture.queue)
        _ = try enqueueJob(
            queue: fixture.queue,
            tagID: fixture.tagID,
            sourceIDs: [fixture.sourceID],
            cutoffMs: fixture.cutoffMs,
            database: fixture.database
        )
        drainPersonalizationJobs(coordinator: coordinator, maxSteps: 20)
        let facts = try revisionFacts(database: fixture.database, tagID: fixture.tagID)
        XCTAssertEqual(facts.revisionCount, 1)
        XCTAssertEqual(facts.predictionCount, facts.positiveCandidateCount)
        // Decided training samples are excluded from the scan candidate pool.
        XCTAssertEqual(facts.checkedCount, 516)
    }

    func testFullLibrarySuggestionsRetainOnlyHighestScoringPendingSuggestions() throws {
        let retentionLimit = 100
        let fixture = try makeLargeLibraryFixture(assetCount: 250)
        let handler = makeHandler(
            database: fixture.database,
            loader: fixture.loader,
            queue: fixture.queue,
            pendingSuggestionRetentionLimit: retentionLimit
        )
        let coordinator = makeCoordinator(database: fixture.database, handler: handler, queue: fixture.queue)
        _ = try enqueueJob(
            queue: fixture.queue,
            tagID: fixture.tagID,
            sourceIDs: [fixture.sourceID],
            cutoffMs: fixture.cutoffMs,
            database: fixture.database
        )
        drainPersonalizationJobs(coordinator: coordinator, maxSteps: 20)

        let catalog = GRDBPersonalizationRepository(database: fixture.database)
        let pending = try catalog.pendingPredictions(
            tagID: fixture.tagID,
            limit: retentionLimit
        )
        XCTAssertEqual(pending.count, retentionLimit)
        XCTAssertEqual(
            try pendingCount(database: fixture.database, tagID: fixture.tagID),
            retentionLimit
        )

        // Insert a lower-scoring outlier and a higher-scoring outlier, then prune again.
        let lowAsset = pending[pending.count / 2].assetID
        let highAsset = UUID(uuidString: "21000000-0000-4000-8000-0000000000FE")!
        try fixture.database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO asset (
                    id, source_id, locator_kind, relative_path, photos_local_identifier,
                    locator_state, media_type, file_name, content_revision, availability,
                    record_created_at_ms, record_updated_at_ms
                ) VALUES (?, ?, 'file', 'bulk/high.jpg', NULL, 'current', 'public.jpeg', 'high.jpg', 1, 'available', ?, ?)
                """,
                arguments: [
                    highAsset.uuidString.lowercased(),
                    fixture.sourceID.uuidString.lowercased(),
                    fixture.cutoffMs - 1,
                    fixture.cutoffMs - 1,
                ]
            )
            try catalog.appendPredictions(
                tagID: fixture.tagID,
                modelRevision: 1,
                predictions: [
                    PredictionRegistration(assetID: highAsset, contentRevision: 1, score: 99.0),
                ],
                createdAtMs: DatabaseTestSupport.timestampMs,
                on: db
            )
            try db.execute(
                sql: """
                UPDATE prediction
                SET score = -1
                WHERE asset_id = ? AND tag_id = ? AND model_revision = 1
                """,
                arguments: [lowAsset.uuidString.lowercased(), fixture.tagID.uuidString.lowercased()]
            )
            try catalog.retainTopPendingPredictions(
                tagID: fixture.tagID,
                modelRevision: 1,
                limit: retentionLimit,
                on: db
            )
        }

        let retainedIDs = Set(
            try catalog.pendingPredictions(
                tagID: fixture.tagID,
                limit: retentionLimit
            ).map(\.assetID)
        )
        XCTAssertTrue(retainedIDs.contains(highAsset))
        XCTAssertFalse(retainedIDs.contains(lowAsset))
        XCTAssertEqual(retainedIDs.count, retentionLimit)
    }

    func testRetainTopPendingPredictionsDoesNotLetDecidedRowsConsumeSlots() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 8, preseedPredictions: 2)
        let catalog = GRDBPersonalizationRepository(database: fixture.database)
        let decidedHigh = fixture.positiveIDs[0]
        let existingPending = try catalog.pendingPredictions(tagID: fixture.tagID, limit: 10)
        XCTAssertGreaterThanOrEqual(existingPending.count, 2)
        let undecidedA = existingPending[0].assetID
        let undecidedB = existingPending[1].assetID

        try fixture.database.pool.write { db in
            try db.execute(
                sql: """
                UPDATE prediction
                SET score = 0.4
                WHERE asset_id = ? AND tag_id = ?
                """,
                arguments: [
                    undecidedA.uuidString.lowercased(),
                    fixture.tagID.uuidString.lowercased(),
                ]
            )
            try db.execute(
                sql: """
                UPDATE prediction
                SET score = 0.3
                WHERE asset_id = ? AND tag_id = ?
                """,
                arguments: [
                    undecidedB.uuidString.lowercased(),
                    fixture.tagID.uuidString.lowercased(),
                ]
            )
            // Simulate a previously reviewed high-score zombie that must not take a Top-N slot.
            try db.execute(
                sql: """
                INSERT INTO prediction (
                    asset_id, tag_id, content_revision, model_revision, score, state, created_at_ms
                ) VALUES (?, ?, 1, 1, 0.99, 'pendingReview', ?)
                """,
                arguments: [
                    decidedHigh.uuidString.lowercased(),
                    fixture.tagID.uuidString.lowercased(),
                    fixture.cutoffMs,
                ]
            )
            try catalog.retainTopPendingPredictions(
                tagID: fixture.tagID,
                modelRevision: 1,
                limit: 1,
                on: db
            )
        }

        let pending = try catalog.pendingPredictions(tagID: fixture.tagID, limit: 10)
        XCTAssertEqual(pending.map(\.assetID), [undecidedA])
        let zombieStillPresent = try fixture.database.pool.read { db in
            try Bool.fetchOne(
                db,
                sql: """
                SELECT EXISTS(
                    SELECT 1 FROM prediction
                    WHERE asset_id = ? AND tag_id = ? AND model_revision = 1
                )
                """,
                arguments: [
                    decidedHigh.uuidString.lowercased(),
                    fixture.tagID.uuidString.lowercased(),
                ]
            )
        }
        XCTAssertEqual(zombieStillPresent, true)
    }

    func testFrozenAssetBatchExcludesAssetsWithTagDecisions() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 8)
        let review = GRDBPersonalizationReviewRepository(database: fixture.database)
        let all = try review.frozenAssetBatch(
            sourceIDs: [fixture.sourceID],
            catalogCutoffMs: fixture.cutoffMs,
            afterAssetID: nil,
            limit: 1_000
        )
        let undecided = try review.frozenAssetBatch(
            sourceIDs: [fixture.sourceID],
            catalogCutoffMs: fixture.cutoffMs,
            afterAssetID: nil,
            limit: 1_000,
            excludingDecisionsForTagID: fixture.tagID
        )
        XCTAssertFalse(undecided.isEmpty)
        XCTAssertTrue(Set(undecided).isDisjoint(with: Set(fixture.positiveIDs)))
        XCTAssertTrue(Set(undecided).isDisjoint(with: Set(fixture.negativeIDs)))
        XCTAssertEqual(
            try review.frozenAssetTotal(
                sourceIDs: [fixture.sourceID],
                catalogCutoffMs: fixture.cutoffMs,
                excludingDecisionsForTagID: fixture.tagID
            ),
            undecided.count
        )
        XCTAssertLessThan(undecided.count, all.count)
    }

    func testFirstBatchTransactionFailureRollsBackAndKeepsOldQueue() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 8, preseedPredictions: 3)
        var dependencies = makeHandlerDependencies(
            database: fixture.database,
            loader: fixture.loader,
            queue: fixture.queue
        )
        dependencies.publishFailureInjector = { throw PersonalizationCatalogError.persistenceFailure }
        let handler = FullLibrarySuggestionsHandler(dependencies: dependencies)
        let coordinator = makeCoordinator(database: fixture.database, handler: handler, queue: fixture.queue)
        _ = try enqueueJob(
            queue: fixture.queue,
            tagID: fixture.tagID,
            sourceIDs: [fixture.sourceID],
            cutoffMs: fixture.cutoffMs,
            database: fixture.database
        )
        _ = try coordinator.claimAndExecuteOnce(personalizationClaim())
        let facts = try revisionFacts(database: fixture.database, tagID: fixture.tagID)
        XCTAssertEqual(facts.revisionCount, 1)
        XCTAssertEqual(facts.currentRevision, 1)
        XCTAssertEqual(facts.predictionCount, 3)
    }

    func testPauseSurvivesRestartAndResumeContinues() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 250)
        let handler = makeHandler(database: fixture.database, loader: fixture.loader, queue: fixture.queue)
        let coordinator = makeCoordinator(database: fixture.database, handler: handler, queue: fixture.queue)
        let job = try enqueueJob(
            queue: fixture.queue,
            tagID: fixture.tagID,
            sourceIDs: [fixture.sourceID],
            cutoffMs: fixture.cutoffMs,
            database: fixture.database
        )
        _ = try fixture.queue.applyStateCommand(JobStateCommand(jobID: job.id, operation: .pause))
        let paused = try fixture.queue.fetchJob(id: job.id)
        XCTAssertEqual(paused.state, .paused)
        _ = try fixture.queue.applyStateCommand(
            JobStateCommand(jobID: job.id, operation: .resume(notBeforeMs: DatabaseTestSupport.timestampMs))
        )
        drainPersonalizationJobs(coordinator: coordinator, maxSteps: 2)
        let facts = try revisionFacts(database: fixture.database, tagID: fixture.tagID)
        XCTAssertEqual(facts.revisionCount, 1)
        // Decided training samples are excluded from the scan candidate pool.
        XCTAssertEqual(facts.checkedCount, 246)
    }

    func testCancelRetainsPublishedSuggestions() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 60)
        let handler = makeHandler(database: fixture.database, loader: fixture.loader, queue: fixture.queue)
        let coordinator = makeCoordinator(database: fixture.database, handler: handler, queue: fixture.queue)
        _ = try enqueueJob(
            queue: fixture.queue,
            tagID: fixture.tagID,
            sourceIDs: [fixture.sourceID],
            cutoffMs: fixture.cutoffMs,
            database: fixture.database
        )
        drainPersonalizationJobs(coordinator: coordinator, maxSteps: 2)
        let retainedCount = try pendingCount(database: fixture.database, tagID: fixture.tagID)
        XCTAssertGreaterThan(retainedCount, 0)
        let updateJob = try enqueueJob(
            queue: fixture.queue,
            tagID: fixture.tagID,
            sourceIDs: [fixture.sourceID],
            cutoffMs: fixture.cutoffMs + 1,
            database: fixture.database
        )
        _ = try fixture.queue.applyStateCommand(JobStateCommand(jobID: updateJob.id, operation: .cancel))
        _ = try coordinator.claimAndExecuteOnce(personalizationClaim())
        XCTAssertEqual(try pendingCount(database: fixture.database, tagID: fixture.tagID), retainedCount)
    }

    func testTwoTagsRunSeriallyAndFolderReconcileClaimsOnlyItsKind() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 40)
        let secondTag = UUID(uuidString: "30000000-0000-4000-8000-000000000099")!
        try fixture.database.pool.write { db in
            try db.execute(
                sql: "INSERT INTO tag (id, name, normalized_name, state, created_at_ms, updated_at_ms) VALUES (?, 'Pets', 'pets', 'active', ?, ?)",
                arguments: [
                    secondTag.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs,
                    DatabaseTestSupport.timestampMs,
                ]
            )
        }
        try seedDecisions(
            database: fixture.database,
            tagID: secondTag,
            accepted: fixture.positiveIDs.prefix(2).map { $0 },
            rejected: fixture.negativeIDs.prefix(2).map { $0 }
        )
        let fakeReconcile = FakeJobHandler(kind: FolderReconcileJobFactory.kind) { _, _, _ in
            JobHandlerExecutionResult(
                outcome: .completed,
                checkpoint: nil,
                progress: JobProgress(completed: 1, total: 1)
            )
        }
        let personalizationHandler = makeHandler(
            database: fixture.database,
            loader: fixture.loader,
            queue: fixture.queue
        )
        let coordinator = JobExecutionCoordinator(
            queue: fixture.queue,
            registry: MultiJobHandlerRegistry(handlers: [fakeReconcile, personalizationHandler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: fixture.queue)
        )
        _ = try fixture.queue.enqueue(
            EnqueueJobCommand(
                id: UUID(),
                kind: FolderReconcileJobFactory.kind,
                payloadVersion: 1,
                payload: Data("{}".utf8),
                sourceID: fixture.sourceID,
                coalescingKey: "folder-test",
                priority: 0,
                maxAttempts: 3,
                notBeforeMs: DatabaseTestSupport.timestampMs
            )
        )
        _ = try enqueueJob(
            queue: fixture.queue,
            tagID: fixture.tagID,
            sourceIDs: [fixture.sourceID],
            cutoffMs: fixture.cutoffMs,
            database: fixture.database
        )
        _ = try enqueueJob(
            queue: fixture.queue,
            tagID: secondTag,
            sourceIDs: [fixture.sourceID],
            cutoffMs: fixture.cutoffMs,
            database: fixture.database
        )
        let folderResult = try coordinator.claimAndExecuteOnce(
            ClaimNextInput(
                owner: "folder-worker",
                leaseDurationMs: 60_000,
                allowedKinds: [FolderReconcileJobFactory.kind]
            )
        )
        XCTAssertEqual(folderResult?.snapshot.kind, FolderReconcileJobFactory.kind)
        let firstPersonalization = try coordinator.claimAndExecuteOnce(personalizationClaim())
        XCTAssertEqual(firstPersonalization?.snapshot.kind, FullLibrarySuggestionsJobFactory.kind)
        let secondPersonalization = try fixture.queue.claimNext(personalizationClaim())
        XCTAssertNotNil(secondPersonalization)
        XCTAssertNil(
            try fixture.queue.claimNext(
                ClaimNextInput(
                    owner: "folder-worker-2",
                    leaseDurationMs: 60_000,
                    allowedKinds: [FolderReconcileJobFactory.kind]
                )
            )
        )
    }

    func testFrozenScopeExcludesAssetsIndexedAfterCutoff() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 10)
        let lateAsset = UUID(uuidString: "20000000-0000-4000-8000-000000000999")!
        try fixture.database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO asset (
                    id, source_id, locator_kind, relative_path, photos_local_identifier,
                    locator_state, media_type, media_created_at_ms, media_modified_at_ms,
                    file_name, content_revision, availability, record_created_at_ms, record_updated_at_ms
                ) VALUES (?, ?, 'file', 'late.jpg', NULL, 'current', 'public.jpeg', ?, ?, 'late.jpg', 1, 'available', ?, ?)
                """,
                arguments: [
                    lateAsset.uuidString.lowercased(),
                    fixture.sourceID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs,
                    DatabaseTestSupport.timestampMs,
                    fixture.cutoffMs + 10_000,
                    fixture.cutoffMs + 10_000,
                ]
            )
        }
        let handler = makeHandler(database: fixture.database, loader: fixture.loader, queue: fixture.queue)
        let coordinator = makeCoordinator(database: fixture.database, handler: handler, queue: fixture.queue)
        _ = try enqueueJob(
            queue: fixture.queue,
            tagID: fixture.tagID,
            sourceIDs: [fixture.sourceID],
            cutoffMs: fixture.cutoffMs,
            database: fixture.database
        )
        drainPersonalizationJobs(coordinator: coordinator, maxSteps: 5)
        let pending = try pendingAssetIDs(database: fixture.database, tagID: fixture.tagID)
        XCTAssertFalse(pending.contains(lateAsset))
    }

    func testManualDecisionImmediatelyHidesSuggestion() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 12)
        let handler = makeHandler(database: fixture.database, loader: fixture.loader, queue: fixture.queue)
        let coordinator = makeCoordinator(database: fixture.database, handler: handler, queue: fixture.queue)
        _ = try enqueueJob(
            queue: fixture.queue,
            tagID: fixture.tagID,
            sourceIDs: [fixture.sourceID],
            cutoffMs: fixture.cutoffMs,
            database: fixture.database
        )
        drainPersonalizationJobs(coordinator: coordinator, maxSteps: 5)
        let first = try XCTUnwrap(try pendingAssetIDs(database: fixture.database, tagID: fixture.tagID).first)
        _ = try fixture.tags.batchReject(tagID: fixture.tagID, assetIDs: [first], timestampMs: DatabaseTestSupport.timestampMs + 99)
        XCTAssertFalse(try pendingAssetIDs(database: fixture.database, tagID: fixture.tagID).contains(first))
    }

    func testReviewPortProjectionsIncludeRawScoreAndSupportPaging() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 30)
        let handler = makeHandler(database: fixture.database, loader: fixture.loader, queue: fixture.queue)
        let coordinator = makeCoordinator(database: fixture.database, handler: handler, queue: fixture.queue)
        _ = try enqueueJob(
            queue: fixture.queue,
            tagID: fixture.tagID,
            sourceIDs: [fixture.sourceID],
            cutoffMs: fixture.cutoffMs,
            database: fixture.database
        )
        drainPersonalizationJobs(coordinator: coordinator, maxSteps: 5)
        let review = PersonalizationReviewService(
            database: fixture.database,
            queue: fixture.queue,
            executionCoordinator: coordinator,
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: DatabaseTestSupport.timestampMs)
        )
        let page = try review.fetchReviewQueue(tagID: fixture.tagID, cursor: nil, limit: 10)
        XCTAssertEqual(page.items.count, 10)
        XCTAssertNotNil(page.nextCursor)
        XCTAssertTrue(page.items.allSatisfy { $0.score.isFinite && $0.score > 0 })
        assertProjectionExcludesSensitiveLocatorFields(page.items[0])
        if let cursor = page.nextCursor {
            assertProjectionExcludesSensitiveLocatorFields(cursor)
            let cursorMirror = Mirror(reflecting: cursor)
            XCTAssertTrue(cursorMirror.children.contains { $0.label == "token" })
        }
        let firstPageIDs = Set(page.items.map(\.assetID))
        let secondPage = try review.fetchReviewQueue(
            tagID: fixture.tagID,
            cursor: page.nextCursor,
            limit: 10
        )
        XCTAssertFalse(secondPage.items.isEmpty)
        assertProjectionExcludesSensitiveLocatorFields(secondPage.items[0])
        let secondPageIDs = Set(secondPage.items.map(\.assetID))
        XCTAssertTrue(firstPageIDs.isDisjoint(with: secondPageIDs))
        XCTAssertEqual(
            firstPageIDs.count + secondPageIDs.count,
            firstPageIDs.union(secondPageIDs).count
        )
        let total = try review.totalPendingSuggestionCount()
        XCTAssertGreaterThan(total, 10)
    }

    private func assertProjectionExcludesSensitiveLocatorFields(_ value: Any) {
        let mirror = Mirror(reflecting: value)
        let labels = Set(mirror.children.compactMap(\.label))
        XCTAssertTrue(
            labels.isDisjoint(with: ["path", "relativePath", "localIdentifier", "photosLocalIdentifier"])
        )
    }

    func testProgressivePredictionsVisibleAfterFirstBatchOnly() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 150)
        var dependencies = makeHandlerDependencies(
            database: fixture.database,
            loader: fixture.loader,
            queue: fixture.queue
        )
        let batchCounter = BatchCounter()
        let capturedJobID = try enqueueJob(
            queue: fixture.queue,
            tagID: fixture.tagID,
            sourceIDs: [fixture.sourceID],
            cutoffMs: fixture.cutoffMs,
            database: fixture.database
        ).id
        dependencies.beforeEachBatch = { _ in
            if batchCounter.increment() == 2 {
                _ = try? fixture.queue.applyStateCommand(
                    JobStateCommand(jobID: capturedJobID, operation: .pause)
                )
            }
        }
        let handler = FullLibrarySuggestionsHandler(dependencies: dependencies)
        let coordinator = makeCoordinator(database: fixture.database, handler: handler, queue: fixture.queue)
        _ = try coordinator.claimAndExecuteOnce(personalizationClaim())
        let partial = try pendingCount(database: fixture.database, tagID: fixture.tagID)
        XCTAssertGreaterThan(partial, 0)
        let paused = try fixture.queue.fetchJob(id: capturedJobID)
        XCTAssertEqual(paused.state, .paused)
        XCTAssertGreaterThan(paused.progress.completed, 0)
        XCTAssertLessThan(paused.progress.completed, 150)
    }

    func testSlowFeatureGenerationRenewsLeaseWithinDefaultScanBatch() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 8)
        let clock = MutableJobClock(nowMs: DatabaseTestSupport.timestampMs)
        let queue = GRDBJobQueue(
            database: fixture.database,
            clock: clock,
            retryPolicy: FixedDelayRetryPolicy(delayMs: 1_000)
        )
        let loader = ClockAdvancingFeatureLoader(
            base: fixture.loader,
            clock: clock,
            elapsedMsPerLoad: 10_000
        )
        let handler = FullLibrarySuggestionsHandler(
            dependencies: FullLibrarySuggestionsHandlerDependencies(
                database: fixture.database,
                queue: queue,
                featureLoader: loader,
                clock: clock
            )
        )
        let coordinator = makeCoordinator(
            database: fixture.database,
            handler: handler,
            queue: queue
        )
        let job = try enqueueJob(
            queue: queue,
            tagID: fixture.tagID,
            sourceIDs: [fixture.sourceID],
            cutoffMs: fixture.cutoffMs,
            database: fixture.database
        )

        _ = try coordinator.claimAndExecuteOnce(personalizationClaim())

        let completed = try queue.fetchJob(id: job.id)
        XCTAssertEqual(completed.state, .completed)
        // 8 bulk assets minus 4 decided training samples.
        XCTAssertEqual(completed.progress, JobProgress(completed: 4, total: 4))
    }

    func testSlowFeatureHeartbeatHonorsPauseDuringSamplePreparation() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 8)
        let clock = MutableJobClock(nowMs: DatabaseTestSupport.timestampMs)
        let queue = GRDBJobQueue(
            database: fixture.database,
            clock: clock,
            retryPolicy: FixedDelayRetryPolicy(delayMs: 1_000)
        )
        let job = try enqueueJob(
            queue: queue,
            tagID: fixture.tagID,
            sourceIDs: [fixture.sourceID],
            cutoffMs: fixture.cutoffMs,
            database: fixture.database
        )
        let loader = ClockAdvancingFeatureLoader(
            base: fixture.loader,
            clock: clock,
            elapsedMsPerLoad: 10_000,
            afterLoad: { loadCount in
                guard loadCount == 2 else { return }
                _ = try? queue.applyStateCommand(
                    JobStateCommand(jobID: job.id, operation: .pause)
                )
            }
        )
        let handler = FullLibrarySuggestionsHandler(
            dependencies: FullLibrarySuggestionsHandlerDependencies(
                database: fixture.database,
                queue: queue,
                featureLoader: loader,
                clock: clock
            )
        )
        let coordinator = makeCoordinator(
            database: fixture.database,
            handler: handler,
            queue: queue
        )

        _ = try coordinator.claimAndExecuteOnce(personalizationClaim())

        let paused = try queue.fetchJob(id: job.id)
        XCTAssertEqual(paused.state, .paused)
        // Total reflects undecided candidates only (8 - 4 decided samples).
        XCTAssertEqual(paused.progress, JobProgress(completed: 0, total: 4))
    }

    func testPauseAfterFirstBatchStopsWithPartialProgress() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 150)
        var dependencies = makeHandlerDependencies(
            database: fixture.database,
            loader: fixture.loader,
            queue: fixture.queue
        )
        let batchCounter = BatchCounter()
        let capturedJobID = try enqueueJob(
            queue: fixture.queue,
            tagID: fixture.tagID,
            sourceIDs: [fixture.sourceID],
            cutoffMs: fixture.cutoffMs,
            database: fixture.database
        ).id
        dependencies.beforeEachBatch = { _ in
            if batchCounter.increment() == 2 {
                _ = try? fixture.queue.applyStateCommand(
                    JobStateCommand(jobID: capturedJobID, operation: .pause)
                )
            }
        }
        let handler = FullLibrarySuggestionsHandler(dependencies: dependencies)
        let coordinator = makeCoordinator(database: fixture.database, handler: handler, queue: fixture.queue)
        _ = try coordinator.claimAndExecuteOnce(personalizationClaim())
        let paused = try fixture.queue.fetchJob(id: capturedJobID)
        XCTAssertEqual(paused.state, .paused)
        XCTAssertGreaterThan(try pendingCount(database: fixture.database, tagID: fixture.tagID), 0)
        XCTAssertGreaterThan(paused.progress.completed, 0)
        XCTAssertLessThan(paused.progress.completed, 150)
    }

    func testCancelAfterFirstBatchRetainsPartialSuggestionsAndAuditsPublishedRun() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 120)
        let queue = JobTestSupport.makeQueue(
            database: fixture.database,
            nowMs: fixture.cutoffMs,
            retryDelayMs: 0
        )
        var dependencies = makeHandlerDependencies(
            database: fixture.database,
            loader: fixture.loader,
            queue: queue
        )
        let batchCounter = BatchCounter()
        let capturedJobID = LockedUUIDBox()
        dependencies.beforeEachBatch = { _ in
            if batchCounter.increment() == 2, let jobID = capturedJobID.value {
                _ = try? queue.applyStateCommand(
                    JobStateCommand(jobID: jobID, operation: .cancel)
                )
            }
        }
        let handler = FullLibrarySuggestionsHandler(dependencies: dependencies)
        let coordinator = makeCoordinator(database: fixture.database, handler: handler, queue: queue)
        let service = PersonalizationReviewService(
            database: fixture.database,
            queue: queue,
            executionCoordinator: coordinator,
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: fixture.cutoffMs)
        )
        capturedJobID.value = try service.enqueueFullLibrarySuggestions(
            tagID: fixture.tagID,
            mode: .generate,
            sourceIDs: [fixture.sourceID]
        )

        XCTAssertTrue(try service.runPendingSuggestionJobs(maxSteps: 1))

        let jobID = try XCTUnwrap(capturedJobID.value)
        let job = try queue.fetchJob(id: jobID)
        let checkpoint = try FullLibrarySuggestionsCodec.checkpoint(
            from: XCTUnwrap(job.checkpoint)
        )
        XCTAssertEqual(job.state, .cancelled)
        XCTAssertTrue(checkpoint.firstBatchPublished)
        let retained = try pendingCount(database: fixture.database, tagID: fixture.tagID)
        XCTAssertGreaterThan(retained, 0)

        let run = try XCTUnwrap(
            GRDBTrainingRunRepository(database: fixture.database).fetch(jobID: jobID)
        )
        XCTAssertEqual(run.state, .cancelled)
        XCTAssertEqual(run.finishedAtMs, fixture.cutoffMs)
        XCTAssertEqual(run.artifactKind, "tagModelRevision")
        XCTAssertEqual(
            run.artifactRef,
            "tag_model/\(fixture.tagID.uuidString.lowercased())/1"
        )
        let metrics = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(run.metricsJSON.utf8))
                as? [String: Any]
        )
        XCTAssertEqual(metrics["checkedCount"] as? Int, checkpoint.checkedCount)
        XCTAssertEqual(metrics["eligibleCount"] as? Int, checkpoint.eligibleCount)
        XCTAssertEqual(metrics["suggestedCount"] as? Int, checkpoint.suggestedCount)
        XCTAssertEqual(metrics["skippedCount"] as? Int, checkpoint.skippedCount)
        let result = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(run.resultSummaryJSON.utf8))
                as? [String: Any]
        )
        XCTAssertEqual(result["published"] as? Bool, true)
        XCTAssertEqual(result["partial"] as? Bool, true)
        XCTAssertEqual(result["cancelled"] as? Bool, true)
        XCTAssertEqual(result["suggestedCount"] as? Int, checkpoint.suggestedCount)
    }

    func testCacheUnsafePathFailureIsRetryableAndPreservesCheckpoint() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 20)
        let base = fixture.loader
        let failingLoader = CacheFailureAfterSamplesLoader(base: base)
        let handler = makeHandler(database: fixture.database, loader: failingLoader, queue: fixture.queue)
        let coordinator = makeCoordinator(database: fixture.database, handler: handler, queue: fixture.queue)
        let job = try enqueueJob(
            queue: fixture.queue,
            tagID: fixture.tagID,
            sourceIDs: [fixture.sourceID],
            cutoffMs: fixture.cutoffMs,
            database: fixture.database
        )
        _ = try coordinator.claimAndExecuteOnce(personalizationClaim())
        let snapshot = try fixture.queue.fetchJob(id: job.id)
        XCTAssertEqual(snapshot.state, .retryableFailed)
        XCTAssertNotNil(snapshot.checkpoint)
    }

    func testPostCutoffAssetModificationIncreasesCheckedAndSkippedWithoutPrediction() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 12)
        let modifiedAsset = try XCTUnwrap(
            try fixture.database.pool.read { db in
                try String.fetchOne(
                    db,
                    sql: """
                    SELECT a.id FROM asset a
                    WHERE a.source_id = ? AND a.id LIKE '21000000-%'
                      AND NOT EXISTS (
                        SELECT 1 FROM asset_tag_decision d
                        WHERE d.asset_id = a.id AND d.tag_id = ?
                      )
                    ORDER BY a.id ASC LIMIT 1
                    """,
                    arguments: [
                        fixture.sourceID.uuidString.lowercased(),
                        fixture.tagID.uuidString.lowercased(),
                    ]
                )
            }.flatMap(UUID.init(uuidString:))
        )
        try fixture.database.pool.write { db in
            try db.execute(
                sql: """
                UPDATE asset SET record_updated_at_ms = ?, content_revision = content_revision + 1
                WHERE id = ?
                """,
                arguments: [
                    fixture.cutoffMs + 5_000,
                    modifiedAsset.uuidString.lowercased(),
                ]
            )
        }
        let handler = makeHandler(database: fixture.database, loader: fixture.loader, queue: fixture.queue)
        let coordinator = makeCoordinator(database: fixture.database, handler: handler, queue: fixture.queue)
        _ = try enqueueJob(
            queue: fixture.queue,
            tagID: fixture.tagID,
            sourceIDs: [fixture.sourceID],
            cutoffMs: fixture.cutoffMs,
            database: fixture.database
        )
        drainPersonalizationJobs(coordinator: coordinator, maxSteps: 5, queue: fixture.queue)
        let facts = try revisionFacts(database: fixture.database, tagID: fixture.tagID)
        let pending = try pendingAssetIDs(database: fixture.database, tagID: fixture.tagID)
        XCTAssertFalse(pending.contains(modifiedAsset))
        // 12 bulk assets minus 4 decided training samples.
        XCTAssertEqual(facts.checkedCount, 8)
        XCTAssertGreaterThanOrEqual(facts.skippedCount, 1)
    }

    func testPostEnqueueFeedbackDoesNotChangeFrozenSamples() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 20)
        let review = GRDBPersonalizationReviewRepository(database: fixture.database)
        let samplesBefore = try review.fetchFrozenSampleIdentities(tagID: fixture.tagID)
        let job = try enqueueJob(
            queue: fixture.queue,
            tagID: fixture.tagID,
            sourceIDs: [fixture.sourceID],
            cutoffMs: fixture.cutoffMs,
            database: fixture.database
        )
        let newFeedbackAsset = try XCTUnwrap(
            try fixture.database.pool.read { db in
                try String.fetchOne(
                    db,
                    sql: """
                    SELECT id FROM asset
                    WHERE source_id = ? AND id LIKE '21000000-%'
                    ORDER BY id DESC LIMIT 1
                    """,
                    arguments: [fixture.sourceID.uuidString.lowercased()]
                )
            }.flatMap(UUID.init(uuidString:))
        )
        try seedDecisions(
            database: fixture.database,
            tagID: fixture.tagID,
            accepted: [newFeedbackAsset],
            rejected: []
        )
        let handler = makeHandler(database: fixture.database, loader: fixture.loader, queue: fixture.queue)
        let coordinator = makeCoordinator(database: fixture.database, handler: handler, queue: fixture.queue)
        drainPersonalizationJobs(coordinator: coordinator, maxSteps: 5)
        let payload = try fixture.database.pool.read { db -> FullLibrarySuggestionsPayload in
            let row = try Row.fetchOne(db, sql: "SELECT payload FROM job WHERE id = ?", arguments: [job.id.uuidString.lowercased()])!
            return try FullLibrarySuggestionsCodec.decodePayload(row["payload"])
        }
        XCTAssertEqual(payload.frozenPositiveSamples, samplesBefore.positives)
        XCTAssertEqual(payload.frozenNegativeSamples, samplesBefore.negatives)
    }

    func testUpdateReplacesCurrentQueueAndPreservesManualDecisions() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 30, preseedPredictions: 5)
        let preseedPending = try pendingAssetIDs(database: fixture.database, tagID: fixture.tagID)
        let decided = try XCTUnwrap(preseedPending.first)
        _ = try fixture.tags.batchAccept(
            tagID: fixture.tagID,
            assetIDs: [decided],
            timestampMs: DatabaseTestSupport.timestampMs + 50
        )
        let handler = makeHandler(database: fixture.database, loader: fixture.loader, queue: fixture.queue)
        let coordinator = makeCoordinator(database: fixture.database, handler: handler, queue: fixture.queue)
        _ = try enqueueJob(
            queue: fixture.queue,
            tagID: fixture.tagID,
            sourceIDs: [fixture.sourceID],
            cutoffMs: fixture.cutoffMs + 1,
            database: fixture.database
        )
        drainPersonalizationJobs(coordinator: coordinator, maxSteps: 5)
        let facts = try revisionFacts(database: fixture.database, tagID: fixture.tagID)
        XCTAssertEqual(facts.currentRevision, 2)
        XCTAssertFalse(try pendingAssetIDs(database: fixture.database, tagID: fixture.tagID).contains(decided))
        let decision = try fixture.database.pool.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT decision FROM asset_tag_decision WHERE asset_id = ? AND tag_id = ?",
                arguments: [decided.uuidString.lowercased(), fixture.tagID.uuidString.lowercased()]
            )
        }
        XCTAssertEqual(decision, "accepted")
    }

    func testDisabledSourceAssetsAreSkippedNotDroppedFromProgress() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 20)
        let handler = makeHandler(database: fixture.database, loader: fixture.loader, queue: fixture.queue)
        let coordinator = makeCoordinator(database: fixture.database, handler: handler, queue: fixture.queue)
        _ = try enqueueJob(
            queue: fixture.queue,
            tagID: fixture.tagID,
            sourceIDs: [fixture.sourceID],
            cutoffMs: fixture.cutoffMs,
            database: fixture.database
        )
        try fixture.database.pool.write { db in
            try db.execute(
                sql: "UPDATE source SET state = 'disabled' WHERE id = ?",
                arguments: [fixture.sourceID.uuidString.lowercased()]
            )
        }
        drainPersonalizationJobs(coordinator: coordinator, maxSteps: 3)
        let facts = try revisionFacts(database: fixture.database, tagID: fixture.tagID)
        // Frozen total excludes decided training samples at enqueue.
        XCTAssertEqual(facts.checkedCount, 16)
        XCTAssertGreaterThan(facts.skippedCount, 0)
        XCTAssertEqual(try pendingCount(database: fixture.database, tagID: fixture.tagID), 0)
    }

    func testRetryableFailureAfterFirstBatchPreservesCommittedCheckpointAndCompletesFully() throws {
        let referenceFixture = try makeLargeLibraryFixture(assetCount: 120)
        let referenceHandler = makeHandler(
            database: referenceFixture.database,
            loader: referenceFixture.loader,
            queue: referenceFixture.queue
        )
        let referenceCoordinator = makeCoordinator(
            database: referenceFixture.database,
            handler: referenceHandler,
            queue: referenceFixture.queue
        )
        _ = try enqueueJob(
            queue: referenceFixture.queue,
            tagID: referenceFixture.tagID,
            sourceIDs: [referenceFixture.sourceID],
            cutoffMs: referenceFixture.cutoffMs,
            database: referenceFixture.database
        )
        drainPersonalizationJobs(
            coordinator: referenceCoordinator,
            maxSteps: 5,
            queue: referenceFixture.queue
        )
        let referencePredictions = Set(
            try pendingAssetIDs(database: referenceFixture.database, tagID: referenceFixture.tagID)
        )

        let fixture = try makeLargeLibraryFixture(assetCount: 120)
        let failureLoader = BatchScopedFailureLoader(base: fixture.loader)
        failureLoader.failOnBatch = 1
        var failureDependencies = makeHandlerDependencies(
            database: fixture.database,
            loader: failureLoader,
            queue: fixture.queue
        )
        failureDependencies.beforeEachBatch = { batchNumber in
            failureLoader.activeBatch = batchNumber
        }
        let failureHandler = FullLibrarySuggestionsHandler(dependencies: failureDependencies)
        let failureCoordinator = makeCoordinator(
            database: fixture.database,
            handler: failureHandler,
            queue: fixture.queue
        )
        let failureJob = try enqueueJob(
            queue: fixture.queue,
            tagID: fixture.tagID,
            sourceIDs: [fixture.sourceID],
            cutoffMs: fixture.cutoffMs,
            database: fixture.database
        )
        _ = try failureCoordinator.claimAndExecuteOnce(personalizationClaim())
        let failedSnapshot = try fixture.queue.fetchJob(id: failureJob.id)
        XCTAssertEqual(failedSnapshot.state, .retryableFailed)
        let failedCheckpoint = try FullLibrarySuggestionsCodec.checkpoint(from: XCTUnwrap(failedSnapshot.checkpoint))
        XCTAssertTrue(failedCheckpoint.firstBatchPublished)
        XCTAssertEqual(failedCheckpoint.checkedCount, 100)

        failureLoader.failOnBatch = nil
        drainPersonalizationJobs(coordinator: failureCoordinator, maxSteps: 5, queue: fixture.queue)
        let recoveredFacts = try revisionFacts(database: fixture.database, tagID: fixture.tagID)
        // 120 bulk assets minus 4 decided training samples.
        XCTAssertEqual(recoveredFacts.checkedCount, 116)
        let recoveredPredictions = Set(try pendingAssetIDs(database: fixture.database, tagID: fixture.tagID))
        XCTAssertEqual(recoveredPredictions, referencePredictions)
    }

    func testPersonalizationDoesNotClaimWhileFolderReconcileWaiting() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 10)
        let fakeReconcile = FakeJobHandler(kind: FolderReconcileJobFactory.kind) { _, _, _ in
            JobHandlerExecutionResult(
                outcome: .completed,
                checkpoint: nil,
                progress: JobProgress(completed: 1, total: 1)
            )
        }
        let personalizationHandler = makeHandler(
            database: fixture.database,
            loader: fixture.loader,
            queue: fixture.queue
        )
        let coordinator = JobExecutionCoordinator(
            queue: fixture.queue,
            registry: MultiJobHandlerRegistry(handlers: [fakeReconcile, personalizationHandler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: fixture.queue)
        )
        let reviewService = PersonalizationReviewService(
            database: fixture.database,
            queue: fixture.queue,
            executionCoordinator: coordinator,
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: DatabaseTestSupport.timestampMs)
        )
        let folderJobID = UUID()
        _ = try fixture.queue.enqueue(
            try FolderReconcileJobFactory.makeEnqueueCommand(
                jobID: folderJobID,
                sourceID: fixture.sourceID,
                notBeforeMs: DatabaseTestSupport.timestampMs
            )
        )
        _ = try enqueueJob(
            queue: fixture.queue,
            tagID: fixture.tagID,
            sourceIDs: [fixture.sourceID],
            cutoffMs: fixture.cutoffMs,
            database: fixture.database
        )
        XCTAssertFalse(try reviewService.runPendingSuggestionJobs(maxSteps: 1))
        XCTAssertEqual(try fixture.queue.fetchJob(id: folderJobID).state, .pending)

        _ = try coordinator.claimAndExecuteOnce(
            ClaimNextInput(
                owner: "folder-worker",
                leaseDurationMs: 60_000,
                allowedKinds: [FolderReconcileJobFactory.kind]
            )
        )
        XCTAssertTrue(try reviewService.runPendingSuggestionJobs(maxSteps: 1))
    }

    func testPersonalizationDoesNotClaimWhilePhotosReconcileWaiting() throws {
        let fixture = try makeLargeLibraryFixture(assetCount: 10)
        let photosSourceID = UUID(uuidString: "2A000000-0000-4000-8000-000000000001")!
        try fixture.database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO source (id, kind, display_name, bookmark, state, created_at_ms, updated_at_ms)
                VALUES (?, 'photos', 'Apple Photos', NULL, 'active', ?, ?)
                """,
                arguments: [
                    photosSourceID.uuidString.lowercased(),
                    DatabaseTestSupport.timestampMs,
                    DatabaseTestSupport.timestampMs,
                ]
            )
        }
        let fakeReconcile = FakeJobHandler(kind: PhotosReconcileJobFactory.kind) { _, _, _ in
            JobHandlerExecutionResult(
                outcome: .completed,
                checkpoint: nil,
                progress: JobProgress(completed: 1, total: 1)
            )
        }
        let personalizationHandler = makeHandler(
            database: fixture.database,
            loader: fixture.loader,
            queue: fixture.queue
        )
        let coordinator = JobExecutionCoordinator(
            queue: fixture.queue,
            registry: MultiJobHandlerRegistry(handlers: [fakeReconcile, personalizationHandler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: fixture.queue)
        )
        let reviewService = PersonalizationReviewService(
            database: fixture.database,
            queue: fixture.queue,
            executionCoordinator: coordinator,
            tags: fixture.tags,
            clock: FixedJobClock(nowMs: DatabaseTestSupport.timestampMs)
        )
        let photosJobID = UUID()
        _ = try fixture.queue.enqueue(
            try PhotosReconcileJobFactory.makeEnqueueCommand(
                jobID: photosJobID,
                sourceID: photosSourceID,
                notBeforeMs: DatabaseTestSupport.timestampMs
            )
        )
        _ = try enqueueJob(
            queue: fixture.queue,
            tagID: fixture.tagID,
            sourceIDs: [fixture.sourceID],
            cutoffMs: fixture.cutoffMs,
            database: fixture.database
        )
        XCTAssertEqual(
            try reviewService.nextSuggestionRetryDelayNanoseconds(),
            0,
            "A due personalization job must keep the runner awake while reconcile blocks it."
        )

        XCTAssertFalse(try reviewService.runPendingSuggestionJobs(maxSteps: 1))
        XCTAssertEqual(try fixture.queue.fetchJob(id: photosJobID).state, .pending)

        _ = try coordinator.claimAndExecuteOnce(
            ClaimNextInput(
                owner: "photos-worker",
                leaseDurationMs: 60_000,
                allowedKinds: [PhotosReconcileJobFactory.kind]
            )
        )
        XCTAssertTrue(try reviewService.runPendingSuggestionJobs(maxSteps: 1))
    }

    func testRunnerRefreshesWhileWorkerBlocked() async {
        let review = BlockingPersonalizationReviewPort(blockDuration: 0.6)
        let counter = RefreshCounter()
        let worker = Task {
            await PersonalizationSuggestionRunner.runOneStep(review: review) {
                counter.bump()
            }
        }
        for _ in 0 ..< 20 {
            if review.activeWorkersCount > 0 { break }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertEqual(review.activeWorkersCount, 1)
        let parallel = Task {
            await PersonalizationSuggestionRunner.runOneStep(review: review, refresh: nil)
        }
        let parallelResult = await parallel.value
        XCTAssertFalse(parallelResult)
        XCTAssertEqual(review.peakConcurrentWorkers, 1)
        for _ in 0 ..< 30 {
            if counter.value >= 1 { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertGreaterThanOrEqual(counter.value, 1)
        _ = await worker.value
    }

    func testRunnerStopsPollingAfterIdleStep() async {
        let review = IdlePersonalizationReviewPort()
        let runner = await PersonalizationSuggestionRunner.startLoop(review: review) {}

        try? await Task.sleep(nanoseconds: 700_000_000)
        runner.cancel()

        XCTAssertEqual(review.runCount, 1)
    }

    func testRunnerRetriesDueWorkAfterTemporaryBlock() async {
        let review = TemporarilyBlockedPersonalizationReviewPort()
        let runner = await PersonalizationSuggestionRunner.startLoop(review: review) {}

        await runner.value

        XCTAssertEqual(review.runCount, 3)
    }

    func testRunnerDoesNotRefreshAfterIdleStep() async {
        let review = IdlePersonalizationReviewPort()
        let counter = RefreshCounter()
        let runner = await PersonalizationSuggestionRunner.startLoop(review: review) {
            counter.bump()
        }

        await runner.value

        XCTAssertEqual(counter.value, 0)
    }
}

private final class ReviewSQLStatementCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValue = 0

    var value: Int {
        lock.withLock { storedValue }
    }

    func increment() {
        lock.withLock { storedValue += 1 }
    }
}

private struct LargeLibraryFixture {
    let database: CatalogDatabase
    let queue: GRDBJobQueue
    let tags: GRDBTagCatalogRepository
    let loader: StubSyncFeatureVectorLoader
    let sourceID: UUID
    let tagID: UUID
    let cutoffMs: Int64
    let positiveIDs: [UUID]
    let negativeIDs: [UUID]
}

private actor StubPersonalLibrarySuggestionImages: PersonalLibrarySuggestionImageLoading {
    func loadPersonalSuggestionPreview(assetID _: UUID) async throws -> Data {
        Data("preview".utf8)
    }
}

private actor RecordingBatchAppEmbeddingCache: AppSelectedAssetEmbeddingCaching {
    private(set) var batchSizes: [Int] = []
    private let identity = makeBatchAppEncoderIdentity()
    private let onFirstBatch: (@Sendable () throws -> Void)?

    init(onFirstBatch: (@Sendable () throws -> Void)? = nil) {
        self.onFirstBatch = onFirstBatch
    }

    func cacheSelectedAsset(
        assetID _: UUID,
        contentRevision _: Int,
        imageData _: @escaping @Sendable () async throws -> Data
    ) async throws -> AppCoreMLCachedEmbedding {
        cachedEmbedding()
    }

    func cacheSelectedAssets(
        _ requests: [AppSelectedAssetEmbeddingRequest]
    ) async throws -> [AppCoreMLCachedEmbedding?] {
        if batchSizes.isEmpty { try onFirstBatch?() }
        batchSizes.append(requests.count)
        return requests.map { _ in cachedEmbedding() }
    }

    private func cachedEmbedding() -> AppCoreMLCachedEmbedding {
        AppCoreMLCachedEmbedding(
            identity: identity,
            values: [Float](repeating: 0.25, count: identity.elementCount),
            vectorSHA256: String(repeating: "e", count: 64),
            origin: .cacheHit
        )
    }
}

private actor RecordingBatchAppPersonalSuggester: AppPersonalTagLibrarySuggesting {
    let capabilities: [UUID: PersonalModelSuggestionCapability]
    private(set) var batchSizes: [Int] = []

    init(capability: PersonalModelSuggestionCapability) {
        self.init(capabilities: [capability])
    }

    init(capabilities: [PersonalModelSuggestionCapability]) {
        self.capabilities = Dictionary(uniqueKeysWithValues: capabilities.map { ($0.tagIDs[0], $0) })
    }

    func capability(
        mediaKind: MediaKind,
        tagID: UUID
    ) async throws -> PersonalModelSuggestionCapability {
        guard let storedCapability = capabilities[tagID],
              mediaKind == storedCapability.target.mediaKind
        else {
            throw AppPersonalTagLibrarySuggestionError.identityMismatch
        }
        return storedCapability
    }

    func suggest(
        tagID: UUID,
        candidates: [PersonalSuggestionCandidate],
        maximumPendingCount: Int,
        minimumScore _: Double,
        embedding: @escaping @Sendable (PersonalSuggestionCandidate) async throws -> AppCoreMLEmbedding,
        progress _: (@Sendable (Int, Int, Int) -> Void)?
    ) async throws -> AppPersonalTagLibrarySuggestionBatch {
        for candidate in candidates {
            _ = try await embedding(candidate)
        }
        return try batch(tagID: tagID, candidates: candidates, maximumPendingCount: maximumPendingCount)
    }

    func suggest(
        mediaKind: MediaKind,
        tagID: UUID,
        candidates: [PersonalSuggestionCandidate],
        maximumPendingCount: Int,
        minimumScore _: Double,
        embeddingBatch: @escaping @Sendable ([PersonalSuggestionCandidate]) async throws -> [AppCoreMLEmbedding?],
        progress _: (@Sendable (Int, Int, Int) -> Void)?
    ) async throws -> AppPersonalTagLibrarySuggestionBatch {
        guard mediaKind == capabilities[tagID]?.target.mediaKind else {
            throw AppPersonalTagLibrarySuggestionError.identityMismatch
        }
        let embeddings = try await embeddingBatch(candidates)
        guard embeddings.count == candidates.count, embeddings.allSatisfy({ $0 != nil }) else {
            throw AppPersonalTagLibrarySuggestionError.identityMismatch
        }
        batchSizes.append(candidates.count)
        return try batch(tagID: tagID, candidates: candidates, maximumPendingCount: maximumPendingCount)
    }

    private func batch(
        tagID: UUID,
        candidates: [PersonalSuggestionCandidate],
        maximumPendingCount: Int
    ) throws -> AppPersonalTagLibrarySuggestionBatch {
        guard let storedCapability = capabilities[tagID] else {
            throw AppPersonalTagLibrarySuggestionError.identityMismatch
        }
        let hits = candidates.map { candidate in
            let suffix = candidate.assetID.uuidString.split(separator: "-").last ?? "0"
            let score = Double(UInt64(suffix, radix: 16) ?? 0)
            return AppPersonalTagLibrarySuggestionHit(candidate: candidate, score: score)
        }.sorted { $0.score > $1.score }
        return AppPersonalTagLibrarySuggestionBatch(
            tagID: tagID,
            capability: storedCapability,
            hits: Array(hits.prefix(maximumPendingCount)),
            checkedCount: candidates.count,
            aboveThresholdCount: candidates.count,
            skippedCount: 0
        )
    }
}

private func makeBatchAppEncoderIdentity() -> AppCoreMLModelIdentity {
    AppCoreMLModelIdentity(
        provider: "dinov2",
        modelID: "facebook/dinov2-small",
        modelRevision: "model-r1",
        preprocessingRevision: "pre-r1",
        embeddingSemantics: "dinov2-cls-token",
        postprocessingRevision: "raw-float32-v1",
        elementType: "float32",
        elementCount: 384,
        sourceModelSHA256: String(repeating: "1", count: 64),
        artifactSHA256: String(repeating: "2", count: 64),
        manifestSHA256: String(repeating: "3", count: 64),
        licenseID: "Apache-2.0",
        licenseSHA256: String(repeating: "4", count: 64)
    )
}

private final class FailOnInvocation: @unchecked Sendable {
    private let lock = NSLock()
    private let target: Int
    private var count = 0

    init(target: Int) {
        self.target = target
    }

    func checkpoint() throws {
        try lock.withLock {
            count += 1
            if count == target {
                throw TestFailure.injected
            }
        }
    }

    private enum TestFailure: Error {
        case injected
    }
}

private actor StubStandardLibrarySuggestionImages: StandardLibrarySuggestionImageLoading {
    func loadStandardSuggestionPreview(assetID _: UUID) async throws -> Data {
        Data("standard-preview".utf8)
    }
}

private actor RevisionChangingStandardLibrarySuggestionImages: StandardLibrarySuggestionImageLoading {
    let database: CatalogDatabase

    init(database: CatalogDatabase) {
        self.database = database
    }

    func loadStandardSuggestionPreview(assetID: UUID) async throws -> Data {
        try await database.pool.write { db in
            try db.execute(
                sql: """
                UPDATE asset
                SET content_revision = content_revision + 1
                WHERE id = ?
                """,
                arguments: [assetID.uuidString.lowercased()]
            )
        }
        return Data("changed-standard-preview".utf8)
    }
}

private actor CloudOnlyStandardLibrarySuggestionImages: StandardLibrarySuggestionImageLoading {
    func loadStandardSuggestionPreview(assetID _: UUID) async throws -> Data {
        throw PhotosLibraryError.cloudOnly
    }
}

private actor RejectingStandardSuggestionClient: LocalModelSuggestionClient {
    func suggestions(
        imageData _: Data,
        requestID _: String,
        target _: ModelSuggestionTarget
    ) async throws -> [LocalModelSuggestion] {
        throw LocalModelSuggestionClientError.identityMismatch
    }
}

private actor StubPersistentStandardSuggestionClient: LocalModelSuggestionClient {
    let package: StandardOntologyPackageInput

    init(package: StandardOntologyPackageInput) {
        self.package = package
    }

    func suggestions(
        imageData _: Data,
        requestID _: String,
        target: ModelSuggestionTarget
    ) async throws -> [LocalModelSuggestion] {
        guard target == .standard(
            StandardModelSuggestionTarget(
                standardPackID: package.standardPackID,
                standardPackRevision: package.standardPackRevision
            )
        ) else {
            throw LocalModelSuggestionClientError.identityMismatch
        }
        return [makeStandardReviewSuggestion(package: package)]
    }
}

private actor MismatchedPersistentStandardSuggestionClient: LocalModelSuggestionClient {
    let package: StandardOntologyPackageInput

    init(package: StandardOntologyPackageInput) {
        self.package = package
    }

    func suggestions(
        imageData _: Data,
        requestID _: String,
        target _: ModelSuggestionTarget
    ) async throws -> [LocalModelSuggestion] {
        let valid = makeStandardReviewSuggestion(package: package)
        return [
            LocalModelSuggestion(
                track: valid.track,
                conceptID: valid.conceptID,
                tagID: valid.tagID,
                score: valid.score,
                recommendedState: valid.recommendedState,
                catalogScopeID: valid.catalogScopeID,
                bundleID: valid.bundleID,
                bundleRevision: valid.bundleRevision,
                standardPackID: valid.standardPackID,
                standardPackRevision: valid.standardPackRevision,
                provider: valid.provider,
                modelID: valid.modelID,
                modelRevision: "mismatched-model",
                preprocessingRevision: valid.preprocessingRevision,
                elementCount: valid.elementCount,
                labelVocabularyRevision: valid.labelVocabularyRevision,
                weightsSHA256: valid.weightsSHA256,
                ontologyID: valid.ontologyID,
                ontologyRevision: valid.ontologyRevision,
                mappingRevision: valid.mappingRevision,
                policyRevision: valid.policyRevision
            ),
        ]
    }
}

private actor PausingPersonalLibrarySuggestionImages: PersonalLibrarySuggestionImageLoading {
    let queue: GRDBJobQueue
    let jobID: UUID
    private var didRequestPause = false

    init(queue: GRDBJobQueue, jobID: UUID) {
        self.queue = queue
        self.jobID = jobID
    }

    func loadPersonalSuggestionPreview(assetID _: UUID) async throws -> Data {
        if !didRequestPause {
            didRequestPause = true
            _ = try queue.applyStateCommand(
                JobStateCommand(jobID: jobID, operation: .pause)
            )
        }
        return Data("preview".utf8)
    }
}

private actor RecordingCachedPersonalRebuildClient: LocalModelSuggestionClient {
    let rebuildError: LocalModelSuggestionClientError?
    private(set) var receivedSnapshot: PersonalModelCachedRebuildSnapshot?
    private(set) var activeCapability: PersonalModelSuggestionCapability?
    private(set) var rebuildCallCount = 0

    init(rebuildError: LocalModelSuggestionClientError? = nil) {
        self.rebuildError = rebuildError
    }

    func serviceHealth() async throws -> LocalModelServiceHealth {
        .ready(
            serviceVersion: "test",
            provider: PersonalTrainingEncoderIdentity(
                provider: "dinov2",
                modelID: "facebook/dinov2-small",
                modelRevision: "model-r1",
                preprocessingRevision: "pre-r1",
                elementCount: 384
            )
        )
    }

    func personalCapability() async throws -> PersonalModelSuggestionCapabilityAvailability {
        activeCapability.map(PersonalModelSuggestionCapabilityAvailability.available)
            ?? .unavailable
    }

    func rebuildPersonalModelFromCache(
        requestID _: String,
        expectedActiveBundle _: PersonalModelActiveBundleIdentity?,
        snapshot: PersonalModelCachedRebuildSnapshot
    ) async throws -> PersonalModelSuggestionCapability {
        rebuildCallCount += 1
        receivedSnapshot = snapshot
        if let rebuildError {
            throw rebuildError
        }
        let capability = PersonalModelSuggestionCapability(
            target: PersonalModelSuggestionTarget(
                catalogScopeID: snapshot.catalogScopeID,
                bundleID: PersonalSuggestionMethod.linearHeadBundleID,
                bundleRevision: "bundle-cache-only-r1",
                provider: snapshot.encoder.provider,
                modelID: snapshot.encoder.modelID,
                modelRevision: snapshot.encoder.modelRevision,
                preprocessingRevision: snapshot.encoder.preprocessingRevision,
                elementCount: snapshot.encoder.elementCount,
                labelVocabularyRevision: snapshot.labelVocabularyRevision,
                weightsSHA256: String(repeating: "d", count: 64),
                policyRevision: "personal-policy-v1"
            ),
            tagIDs: snapshot.personalTagIDs
        )
        activeCapability = capability
        return capability
    }

    func suggestions(
        imageData _: Data,
        requestID _: String,
        target _: ModelSuggestionTarget
    ) async throws -> [LocalModelSuggestion] {
        throw LocalModelSuggestionClientError.invalidResponse
    }
}

private func makePersonalModelRebuildReviewService(
    fixture: LargeLibraryFixture,
    queue: GRDBJobQueue,
    clock: FixedJobClock,
    client: any LocalModelSuggestionClient
) -> PersonalizationReviewService {
    let handler = PersonalModelRebuildJobHandler(
        dependencies: PersonalModelRebuildJobHandlerDependencies(
            database: fixture.database,
            client: client,
            catalogScopeID: (try? fixture.database.catalogScopeID()) ?? "",
            clock: clock
        )
    )
    return PersonalizationReviewService(
        database: fixture.database,
        queue: queue,
        executionCoordinator: JobExecutionCoordinator(
            queue: queue,
            registry: MultiJobHandlerRegistry(handlers: [handler]),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
        ),
        tags: fixture.tags,
        clock: clock,
        personalLibrarySuggestionsEnabled: false,
        standardLibrarySuggestionsEnabled: false,
        personalModelRebuildEnabled: true
    )
}

private actor StubPersistentPersonalSuggestionClient: LocalModelSuggestionClient {
    let capability: PersonalModelSuggestionCapability

    init(capability: PersonalModelSuggestionCapability) {
        self.capability = capability
    }

    func personalCapability() async throws -> PersonalModelSuggestionCapabilityAvailability {
        .available(capability)
    }

    func suggestions(
        imageData _: Data,
        requestID _: String,
        target: ModelSuggestionTarget
    ) async throws -> [LocalModelSuggestion] {
        guard target == .personal(capability.target) else {
            throw LocalModelSuggestionClientError.identityMismatch
        }
        return capability.tagIDs.map { tagID in
            LocalModelSuggestion(
                track: .personal,
                conceptID: nil,
                tagID: tagID,
                score: 0.75,
                recommendedState: .suggested,
                catalogScopeID: capability.target.catalogScopeID,
                bundleID: capability.target.bundleID,
                bundleRevision: capability.target.bundleRevision,
                standardPackID: nil,
                standardPackRevision: nil,
                provider: capability.target.provider,
                modelID: capability.target.modelID,
                modelRevision: capability.target.modelRevision,
                preprocessingRevision: capability.target.preprocessingRevision,
                elementCount: capability.target.elementCount,
                labelVocabularyRevision: capability.target.labelVocabularyRevision,
                weightsSHA256: capability.target.weightsSHA256,
                ontologyID: nil,
                ontologyRevision: nil,
                mappingRevision: nil,
                policyRevision: capability.target.policyRevision
            )
        }
    }
}

private actor OneShotUnavailablePersistentPersonalSuggestionClient: LocalModelSuggestionClient {
    let capability: PersonalModelSuggestionCapability
    private var capabilityCallCount = 0

    init(capability: PersonalModelSuggestionCapability) {
        self.capability = capability
    }

    func personalCapability() async throws -> PersonalModelSuggestionCapabilityAvailability {
        capabilityCallCount += 1
        if capabilityCallCount == 1 {
            throw LocalModelSuggestionClientError.serviceUnavailable
        }
        return .available(capability)
    }

    func suggestions(
        imageData _: Data,
        requestID _: String,
        target: ModelSuggestionTarget
    ) async throws -> [LocalModelSuggestion] {
        guard target == .personal(capability.target) else {
            throw LocalModelSuggestionClientError.identityMismatch
        }
        return capability.tagIDs.map { tagID in
            LocalModelSuggestion(
                track: .personal,
                conceptID: nil,
                tagID: tagID,
                score: 0.75,
                recommendedState: .suggested,
                catalogScopeID: capability.target.catalogScopeID,
                bundleID: capability.target.bundleID,
                bundleRevision: capability.target.bundleRevision,
                standardPackID: nil,
                standardPackRevision: nil,
                provider: capability.target.provider,
                modelID: capability.target.modelID,
                modelRevision: capability.target.modelRevision,
                preprocessingRevision: capability.target.preprocessingRevision,
                elementCount: capability.target.elementCount,
                labelVocabularyRevision: capability.target.labelVocabularyRevision,
                weightsSHA256: capability.target.weightsSHA256,
                ontologyID: nil,
                ontologyRevision: nil,
                mappingRevision: nil,
                policyRevision: capability.target.policyRevision
            )
        }
    }
}

private actor UnavailablePersistentPersonalSuggestionClient: LocalModelSuggestionClient {
    func personalCapability() async throws -> PersonalModelSuggestionCapabilityAvailability {
        throw LocalModelSuggestionClientError.serviceUnavailable
    }

    func suggestions(
        imageData _: Data,
        requestID _: String,
        target _: ModelSuggestionTarget
    ) async throws -> [LocalModelSuggestion] {
        throw LocalModelSuggestionClientError.serviceUnavailable
    }
}

private final class OneShotPersonalPublishFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var shouldFail = true

    func failOnce() throws {
        try lock.withLock {
            guard shouldFail else { return }
            shouldFail = false
            throw PersonalizationReviewError.persistenceFailure
        }
    }
}

private func personalLibrarySuggestionClaim() -> ClaimNextInput {
    ClaimNextInput(
        owner: "personal-library-worker",
        leaseDurationMs: 60_000,
        allowedKinds: [PersonalLibrarySuggestionsJobFactory.kind]
    )
}

private func seedPersonalSuggestion(
    review: GRDBPersonalizationReviewRepository,
    tagID: UUID,
    capability: PersonalModelSuggestionCapability,
    createdAtMs: Int64
) throws {
    let candidates = try review.personalSuggestionCandidates(afterAssetID: nil, limit: 100)
    for candidate in candidates {
        let inserted = try review.replacePersonalSuggestions(
            candidate: candidate,
            predictions: [PersonalSuggestionPrediction(tagID: tagID, score: 0.9)],
            expectedCapability: capability,
            createdAtMs: createdAtMs
        )
        if inserted == 1 {
            return
        }
    }
    XCTFail("expected a candidate without an explicit decision")
}

private func makePersonalCapability(
    database: CatalogDatabase,
    tagIDs: [UUID],
    bundleRevision: String,
    method: PersonalSuggestionMethod = .personalCentroid,
    mediaKind: MediaKind = .image
) throws -> PersonalModelSuggestionCapability {
    PersonalModelSuggestionCapability(
        target: PersonalModelSuggestionTarget(
            catalogScopeID: try database.catalogScopeID(),
            mediaKind: mediaKind,
            bundleID: method == .personalCentroid
                ? PersonalSuggestionMethod.linearHeadBundleID
                : PersonalSuggestionMethod.adamWHeadBundleID,
            bundleRevision: bundleRevision,
            provider: "dinov2",
            modelID: "facebook/dinov2-small",
            modelRevision: "model-r1",
            preprocessingRevision: "pre-r1",
            elementCount: 384,
            labelVocabularyRevision: String(repeating: "a", count: 64),
            weightsSHA256: String(repeating: "b", count: 64),
            policyRevision: "policy-r1"
        ),
        tagIDs: tagIDs
    )
}

private func makeStandardReviewPackage(
    includeAncestors: Bool = false
) -> StandardOntologyPackageInput {
    StandardOntologyPackageInput(
        standardPackID: "imageall.standard.review.synthetic",
        standardPackRevision: "pack-v1",
        ontologyID: "imageall.standard.review.synthetic",
        ontologyRevision: "ontology-v1",
        localeRevision: "locale-en-v1",
        manifestSHA256: String(repeating: "a", count: 64),
        provider: "synthetic",
        modelID: "synthetic/model",
        modelRevision: "model-v1",
        preprocessingRevision: "preprocessing-v1",
        mappingRevision: "mapping-v1",
        policyRevision: "policy-v1",
        weightsSHA256: String(repeating: "b", count: 64),
        concepts: includeAncestors
            ? [
                StandardOntologyConceptInput(
                    conceptID: "scene.environment",
                    canonicalName: "Environment"
                ),
                StandardOntologyConceptInput(conceptID: "scene.outdoor", canonicalName: "Outdoor"),
                StandardOntologyConceptInput(conceptID: "scene.water", canonicalName: "Water"),
            ]
            : [StandardOntologyConceptInput(conceptID: "scene.water", canonicalName: "Water")],
        edges: includeAncestors
            ? [
                StandardOntologyEdgeInput(
                    parentConceptID: "scene.environment",
                    childConceptID: "scene.outdoor"
                ),
                StandardOntologyEdgeInput(
                    parentConceptID: "scene.outdoor",
                    childConceptID: "scene.water"
                ),
            ]
            : []
    )
}

private func makeStandardReviewSuggestion(
    package: StandardOntologyPackageInput,
    conceptID: String = "scene.water",
    score: Double = 0.9
) -> LocalModelSuggestion {
    LocalModelSuggestion(
        track: .standard,
        conceptID: conceptID,
        tagID: nil,
        score: score,
        recommendedState: .autoAssigned,
        catalogScopeID: nil,
        bundleID: nil,
        bundleRevision: nil,
        standardPackID: package.standardPackID,
        standardPackRevision: package.standardPackRevision,
        provider: package.provider,
        modelID: nil,
        modelRevision: package.modelRevision,
        preprocessingRevision: package.preprocessingRevision,
        elementCount: nil,
        labelVocabularyRevision: nil,
        weightsSHA256: nil,
        ontologyID: package.ontologyID,
        ontologyRevision: package.ontologyRevision,
        mappingRevision: package.mappingRevision,
        policyRevision: package.policyRevision
    )
}

private func makeLargeLibraryFixture(
    assetCount: Int,
    preseedPredictions: Int = 0
) throws -> LargeLibraryFixture {
    let fixture = try CatalogQueryTestSupport.openQueryDatabase()
    let sourceID = fixture.ids.sourceA
    let tagID = fixture.ids.tagFamily
    let cutoffMs = DatabaseTestSupport.timestampMs + 5_000
    try fixture.database.pool.write { db in
        try db.execute(
            sql: "UPDATE source SET state = 'active' WHERE id = ?",
            arguments: [sourceID.uuidString.lowercased()]
        )
    }
    var assetIDs: [UUID] = []
    try fixture.database.pool.write { db in
        for index in 0 ..< assetCount {
            let assetID = UUID(uuidString: String(format: "21000000-0000-4000-8000-%012X", index + 1))!
            assetIDs.append(assetID)
            try db.execute(
                sql: """
                INSERT INTO asset (
                    id, source_id, locator_kind, relative_path, photos_local_identifier,
                    locator_state, media_type, media_created_at_ms, media_modified_at_ms,
                    file_name, width, height, content_revision, availability,
                    record_created_at_ms, record_updated_at_ms
                ) VALUES (?, ?, 'file', ?, NULL, 'current', 'public.jpeg', ?, ?, ?, 1200, 900, 1, 'available', ?, ?)
                """,
                arguments: [
                    assetID.uuidString.lowercased(),
                    sourceID.uuidString.lowercased(),
                    "bulk/item-\(index).jpg",
                    DatabaseTestSupport.timestampMs,
                    DatabaseTestSupport.timestampMs,
                    "item-\(index).jpg",
                    cutoffMs - 1,
                    cutoffMs - 1,
                ]
            )
        }
    }
    try fixture.database.pool.write { db in
        try db.execute(
            sql: """
            UPDATE asset
            SET record_created_at_ms = ?, record_updated_at_ms = ?
            WHERE source_id = ?
                AND id LIKE '20000000-%'
            """,
            arguments: [
                cutoffMs + 10_000,
                cutoffMs + 10_000,
                sourceID.uuidString.lowercased(),
            ]
        )
    }
    let positives = Array(assetIDs.prefix(2)) + [fixture.ids.assetMiddle]
    let negatives = Array(assetIDs.dropFirst(2).prefix(2)) + [fixture.ids.assetDuplicateTimeA, fixture.ids.assetDuplicateTimeB]
    try seedDecisions(database: fixture.database, tagID: tagID, accepted: positives, rejected: negatives)
    var vectors: [UUID: [Float]] = [:]
    for assetID in assetIDs {
        if positives.contains(assetID) {
            vectors[assetID] = [0, 0]
        } else if negatives.contains(assetID) {
            vectors[assetID] = [10, 10]
        } else {
            vectors[assetID] = [1, 1]
        }
    }
    for sample in positives {
        vectors[sample] = [0, 0]
    }
    for sample in negatives {
        vectors[sample] = [10, 10]
    }
    if preseedPredictions > 0 {
        let loader = StubSyncFeatureVectorLoader(database: fixture.database, vectors: vectors)
        for sampleID in positives + negatives {
            _ = try loader.loadOrGenerateSync(assetID: sampleID)
        }
        let catalog = GRDBPersonalizationRepository(database: fixture.database)
        let positiveSamples = positives.map {
            PersonalizedSuggestionScoringCore.LoadedSample(
                assetID: $0, contentRevision: 1, role: .positive, values: [0, 0]
            )
        }
        let negativeSamples = negatives.map {
            PersonalizedSuggestionScoringCore.LoadedSample(
                assetID: $0, contentRevision: 1, role: .negative, values: [10, 10]
            )
        }
        let samples = PersonalizedSuggestionScoringCore.registrations(
            positives: positiveSamples,
            negatives: negativeSamples
        )
        try catalog.publishModelRevision(
            ModelRevisionRegistration(
                tagID: tagID,
                revision: 1,
                threshold: 0,
                neighborCount: 2,
                sampleBudgetPerRole: 12,
                samples: samples,
                createdAtMs: DatabaseTestSupport.timestampMs
            )
        )
        let predictions = Array(assetIDs.dropFirst(4).prefix(preseedPredictions)).map {
            PredictionRegistration(assetID: $0, contentRevision: 1, score: 0.5)
        }
        try catalog.replacePredictions(
            tagID: tagID,
            modelRevision: 1,
            candidateAssetIDs: Array(assetIDs.dropFirst(4).prefix(preseedPredictions)),
            predictions: predictions,
            createdAtMs: DatabaseTestSupport.timestampMs
        )
    }
    let queue = JobTestSupport.makeQueue(database: fixture.database, retryDelayMs: 0)
    return LargeLibraryFixture(
        database: fixture.database,
        queue: queue,
        tags: fixture.tags,
        loader: StubSyncFeatureVectorLoader(database: fixture.database, vectors: vectors),
        sourceID: sourceID,
        tagID: tagID,
        cutoffMs: cutoffMs,
        positiveIDs: positives,
        negativeIDs: negatives
    )
}

private func seedDecisions(
    database: CatalogDatabase,
    tagID: UUID,
    accepted: [UUID],
    rejected: [UUID]
) throws {
    try database.pool.write { db in
        for assetID in accepted {
            try db.execute(
                sql: """
                INSERT INTO asset_tag_decision (asset_id, tag_id, decision, updated_at_ms)
                VALUES (?, ?, 'accepted', ?)
                ON CONFLICT(asset_id, tag_id) DO UPDATE SET decision = 'accepted', updated_at_ms = excluded.updated_at_ms
                """,
                arguments: [assetID.uuidString.lowercased(), tagID.uuidString.lowercased(), DatabaseTestSupport.timestampMs]
            )
        }
        for assetID in rejected {
            try db.execute(
                sql: """
                INSERT INTO asset_tag_decision (asset_id, tag_id, decision, updated_at_ms)
                VALUES (?, ?, 'rejected', ?)
                ON CONFLICT(asset_id, tag_id) DO UPDATE SET decision = 'rejected', updated_at_ms = excluded.updated_at_ms
                """,
                arguments: [assetID.uuidString.lowercased(), tagID.uuidString.lowercased(), DatabaseTestSupport.timestampMs + 1]
            )
        }
    }
}

private final class JobPhotosFeaturePrintImagePort: PhotosFeaturePrintImagePort, @unchecked Sendable {
    private let lock = NSLock()
    private let images: [String: Result<Data, PhotosLibraryError>]
    private var requested: [String] = []

    init(images: [String: Result<Data, PhotosLibraryError>]) {
        self.images = images
    }

    var requestedLocalIdentifiers: [String] {
        lock.withLock { requested }
    }

    func requestLocalFeatureImage(localIdentifier: String) throws -> Data {
        lock.withLock { requested.append(localIdentifier) }
        guard let result = images[localIdentifier] else {
            throw PhotosLibraryError.libraryUnavailable
        }
        return try result.get()
    }
}

private func solidJPEG(red: UInt8, green: UInt8, blue: UInt8) -> Data? {
    let width = 64
    let height = 64
    var pixels: [UInt8] = []
    pixels.reserveCapacity(width * height * 4)
    for _ in 0 ..< (width * height) {
        pixels.append(contentsOf: [red, green, blue, 255])
    }
    guard let provider = CGDataProvider(data: Data(pixels) as CFData),
          let image = CGImage(
              width: width,
              height: height,
              bitsPerComponent: 8,
              bitsPerPixel: 32,
              bytesPerRow: width * 4,
              space: CGColorSpaceCreateDeviceRGB(),
              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
              provider: provider,
              decode: nil,
              shouldInterpolate: false,
              intent: .defaultIntent
          )
    else { return nil }
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(
        data,
        UTType.jpeg.identifier as CFString,
        1,
        nil
    ) else { return nil }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { return nil }
    return data as Data
}

private final class BatchScopedFailureLoader: SyncFeatureVectorLoading, @unchecked Sendable {
    let base: StubSyncFeatureVectorLoader
    private let lock = NSLock()
    var activeBatch = -1
    var failOnBatch: Int?

    init(base: StubSyncFeatureVectorLoader) {
        self.base = base
    }

    func loadOrGenerateSync(assetID: UUID) throws -> FeatureVectorPayload {
        lock.lock()
        let shouldFail = failOnBatch.map { activeBatch >= $0 } ?? false
        lock.unlock()
        if shouldFail {
            throw FeaturePrintError.cacheUnsafePath
        }
        return try base.loadOrGenerateSync(assetID: assetID)
    }
}

private final class BlockingPersonalizationReviewPort: PersonalizationReviewPort, @unchecked Sendable {
    private let lock = NSLock()
    private var activeWorkers = 0
    private(set) var peakConcurrentWorkers = 0
    let blockDuration: TimeInterval

    init(blockDuration: TimeInterval) {
        self.blockDuration = blockDuration
    }

    var activeWorkersCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return activeWorkers
    }

    func totalPendingSuggestionCount(sourceIDs _: [UUID]?) throws -> Int { 0 }
    func tagOverviews(sourceIDs _: [UUID]?) throws -> [SuggestionTagOverview] { [] }
    func fetchReviewQueue(
        tagID _: UUID,
        sourceIDs _: [UUID]?,
        cursor _: ReviewQueueCursor?,
        limit _: Int
    ) throws -> ReviewQueuePage {
        ReviewQueuePage(items: [], nextCursor: nil)
    }
    func pendingSuggestionsForAsset(assetID _: UUID) throws -> [AssetPendingSuggestion] { [] }
    func enqueueFullLibrarySuggestions(
        tagID _: UUID,
        mode _: PersonalizationReviewEnqueueMode,
        sourceIDs _: [UUID]?
    ) throws -> UUID {
        UUID()
    }
    func pauseSuggestionJob(jobID _: UUID) throws {}
    func resumeSuggestionJob(jobID _: UUID) throws {}
    func cancelSuggestionJob(jobID _: UUID) throws {}

    func runPendingSuggestionJobs(maxSteps: Int?) throws -> Bool {
        lock.lock()
        activeWorkers += 1
        peakConcurrentWorkers = max(peakConcurrentWorkers, activeWorkers)
        lock.unlock()
        defer {
            lock.lock()
            activeWorkers -= 1
            lock.unlock()
        }
        Thread.sleep(forTimeInterval: blockDuration)
        return true
    }
}

private final class IdlePersonalizationReviewPort: PersonalizationReviewPort, @unchecked Sendable {
    private let lock = NSLock()
    private var storedRunCount = 0

    var runCount: Int {
        lock.withLock { storedRunCount }
    }

    func totalPendingSuggestionCount(sourceIDs _: [UUID]?) throws -> Int { 0 }
    func tagOverviews(sourceIDs _: [UUID]?) throws -> [SuggestionTagOverview] { [] }
    func fetchReviewQueue(
        tagID _: UUID,
        sourceIDs _: [UUID]?,
        cursor _: ReviewQueueCursor?,
        limit _: Int
    ) throws -> ReviewQueuePage {
        ReviewQueuePage(items: [], nextCursor: nil)
    }
    func pendingSuggestionsForAsset(assetID _: UUID) throws -> [AssetPendingSuggestion] { [] }
    func enqueueFullLibrarySuggestions(
        tagID _: UUID,
        mode _: PersonalizationReviewEnqueueMode,
        sourceIDs _: [UUID]?
    ) throws -> UUID { UUID() }
    func pauseSuggestionJob(jobID _: UUID) throws {}
    func resumeSuggestionJob(jobID _: UUID) throws {}
    func cancelSuggestionJob(jobID _: UUID) throws {}
    func runPendingSuggestionJobs(maxSteps: Int?) throws -> Bool {
        lock.withLock { storedRunCount += 1 }
        return false
    }
}

private final class TemporarilyBlockedPersonalizationReviewPort:
    PersonalizationReviewPort,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var storedRunCount = 0

    var runCount: Int {
        lock.withLock { storedRunCount }
    }

    func totalPendingSuggestionCount(sourceIDs _: [UUID]?) throws -> Int { 0 }
    func tagOverviews(sourceIDs _: [UUID]?) throws -> [SuggestionTagOverview] { [] }
    func fetchReviewQueue(
        tagID _: UUID,
        sourceIDs _: [UUID]?,
        cursor _: ReviewQueueCursor?,
        limit _: Int
    ) throws -> ReviewQueuePage {
        ReviewQueuePage(items: [], nextCursor: nil)
    }
    func pendingSuggestionsForAsset(assetID _: UUID) throws -> [AssetPendingSuggestion] { [] }
    func enqueueFullLibrarySuggestions(
        tagID _: UUID,
        mode _: PersonalizationReviewEnqueueMode,
        sourceIDs _: [UUID]?
    ) throws -> UUID { UUID() }
    func pauseSuggestionJob(jobID _: UUID) throws {}
    func resumeSuggestionJob(jobID _: UUID) throws {}
    func cancelSuggestionJob(jobID _: UUID) throws {}
    func runPendingSuggestionJobs(maxSteps _: Int?) throws -> Bool {
        lock.withLock {
            storedRunCount += 1
            return storedRunCount == 2
        }
    }
    func nextSuggestionRetryDelayNanoseconds() throws -> UInt64? {
        lock.withLock { storedRunCount < 2 ? 0 : nil }
    }
}

private final class RefreshCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func bump() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}

private final class CacheFailureAfterSamplesLoader: SyncFeatureVectorLoading, @unchecked Sendable {
    let base: StubSyncFeatureVectorLoader
    private var loadCount = 0

    init(base: StubSyncFeatureVectorLoader) {
        self.base = base
    }

    func loadOrGenerateSync(assetID: UUID) throws -> FeatureVectorPayload {
        loadCount += 1
        if loadCount > 7 {
            throw FeaturePrintError.cacheUnsafePath
        }
        return try base.loadOrGenerateSync(assetID: assetID)
    }
}

private final class ClockAdvancingFeatureLoader: SyncFeatureVectorLoading, @unchecked Sendable {
    private let base: StubSyncFeatureVectorLoader
    private let clock: MutableJobClock
    private let elapsedMsPerLoad: Int64
    private let afterLoad: (@Sendable (Int) -> Void)?
    private let lock = NSLock()
    private var loadCount = 0

    init(
        base: StubSyncFeatureVectorLoader,
        clock: MutableJobClock,
        elapsedMsPerLoad: Int64,
        afterLoad: (@Sendable (Int) -> Void)? = nil
    ) {
        self.base = base
        self.clock = clock
        self.elapsedMsPerLoad = elapsedMsPerLoad
        self.afterLoad = afterLoad
    }

    func loadOrGenerateSync(assetID: UUID) throws -> FeatureVectorPayload {
        let result = try base.loadOrGenerateSync(assetID: assetID)
        clock.setNowMs(clock.nowMs + elapsedMsPerLoad)
        let currentCount = lock.withLock {
            loadCount += 1
            return loadCount
        }
        afterLoad?(currentCount)
        return result
    }
}

private struct StubSyncFeatureVectorLoader: SyncFeatureVectorLoading {
    let database: CatalogDatabase
    let vectors: [UUID: [Float]]
    var preprocessingRevision: Int = 1

    func loadOrGenerateSync(assetID: UUID) throws -> FeatureVectorPayload {
        let values = vectors[assetID] ?? [9, 9]
        let contentRevision = try database.pool.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT content_revision FROM asset WHERE id = ?",
                arguments: [assetID.uuidString.lowercased()]
            )
        }
        guard let contentRevision else { throw FeaturePrintError.assetNotFound }
        let data = values.withUnsafeBufferPointer { buffer in
            Data(bytes: buffer.baseAddress!, count: buffer.count * MemoryLayout<Float>.size)
        }
        let digest = Data(SHA256.hash(data: data))
        let identity = FeatureIdentity(assetID: assetID, preprocessingRevision: preprocessingRevision, contentRevision: contentRevision)
        let canonical = assetID.uuidString.lowercased()
        let shard = String(canonical.replacingOccurrences(of: "-", with: "").prefix(2))
        try GRDBPersonalizationRepository(database: database).registerFeature(
            FeatureRegistration(
                identity: identity,
                elementCount: values.count,
                byteCount: data.count,
                vectorSHA256: digest,
                cacheKey: "objects/\(shard)/\(canonical)-stub.fprint",
                createdAtMs: DatabaseTestSupport.timestampMs
            )
        )
        return FeatureVectorPayload(
            identity: identity,
            elementCount: values.count,
            vectorData: data,
            vectorSHA256: digest,
            origin: .generated
        )
    }
}

private func makeHandlerDependencies(
    database: CatalogDatabase,
    loader: any SyncFeatureVectorLoading,
    queue: GRDBJobQueue,
    pendingSuggestionRetentionLimit: Int? = nil
) -> FullLibrarySuggestionsHandlerDependencies {
    FullLibrarySuggestionsHandlerDependencies(
        database: database,
        queue: queue,
        featureLoader: loader,
        clock: FixedJobClock(nowMs: DatabaseTestSupport.timestampMs),
        pendingSuggestionRetentionLimit: { pendingSuggestionRetentionLimit }
    )
}

private func makeHandler(
    database: CatalogDatabase,
    loader: any SyncFeatureVectorLoading,
    queue: GRDBJobQueue,
    pendingSuggestionRetentionLimit: Int? = nil
) -> FullLibrarySuggestionsHandler {
    FullLibrarySuggestionsHandler(dependencies: makeHandlerDependencies(
        database: database,
        loader: loader,
        queue: queue,
        pendingSuggestionRetentionLimit: pendingSuggestionRetentionLimit
    ))
}

private final class BatchCounter: @unchecked Sendable {
    private var value = 0
    private let lock = NSLock()

    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
}

private final class LockedUUIDBox: @unchecked Sendable {
    private var storedValue: UUID?
    private let lock = NSLock()

    var value: UUID? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storedValue
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            storedValue = newValue
        }
    }
}

private func makeCoordinator(
    database: CatalogDatabase,
    handler: FullLibrarySuggestionsHandler,
    queue: GRDBJobQueue? = nil
) -> JobExecutionCoordinator {
    let queue = queue ?? JobTestSupport.makeQueue(database: database)
    return JobExecutionCoordinator(
        queue: queue,
        registry: MultiJobHandlerRegistry(handlers: [handler]),
        leaseContextProvider: GRDBJobLeaseContextProvider(queue: queue)
    )
}

private func enqueueJob(
    queue: GRDBJobQueue,
    tagID: UUID,
    sourceIDs: [UUID],
    cutoffMs: Int64,
    database: CatalogDatabase
) throws -> JobRecordSnapshot {
    let review = GRDBPersonalizationReviewRepository(database: database)
    let samples = try review.fetchFrozenSampleIdentities(tagID: tagID)
    let modelRevision = try review.nextModelRevision(tagID: tagID)
    return try queue.enqueue(
        try FullLibrarySuggestionsJobEnqueue.makeEnqueueCommand(
            jobID: UUID(),
            tagID: tagID,
            sourceIDs: sourceIDs,
            catalogCutoffMs: cutoffMs,
            modelRevision: modelRevision,
            frozenPositiveSamples: samples.positives,
            frozenNegativeSamples: samples.negatives,
            notBeforeMs: DatabaseTestSupport.timestampMs
        )
    )
}

private func personalizationClaim() -> ClaimNextInput {
    ClaimNextInput(
        owner: "personalization-worker-\(UUID().uuidString.lowercased())",
        leaseDurationMs: 60_000,
        allowedKinds: [FullLibrarySuggestionsJobFactory.kind]
    )
}

private func drainPersonalizationJobs(
    coordinator: JobExecutionCoordinator,
    maxSteps: Int,
    queue: GRDBJobQueue? = nil
) {
    for _ in 0 ..< maxSteps {
        if let queue {
            try? queue.settleRetryableJobs()
        }
        guard (try? coordinator.claimAndExecuteOnce(personalizationClaim())) != nil else { break }
    }
}

private struct RevisionFacts {
    let revisionCount: Int
    let currentRevision: Int?
    let predictionCount: Int
    let positiveCandidateCount: Int
    let checkedCount: Int
    let skippedCount: Int
}

private func revisionFacts(database: CatalogDatabase, tagID: UUID) throws -> RevisionFacts {
    try database.pool.read { db in
        let revisionCount = try Int.fetchOne(
            db,
            sql: "SELECT COUNT(*) FROM tag_model_revision WHERE tag_id = ?",
            arguments: [tagID.uuidString.lowercased()]
        ) ?? 0
        let currentRevision = try Int.fetchOne(
            db,
            sql: "SELECT current_revision FROM tag_model WHERE tag_id = ?",
            arguments: [tagID.uuidString.lowercased()]
        )
        let predictionCount = try Int.fetchOne(
            db,
            sql: "SELECT COUNT(*) FROM prediction WHERE tag_id = ? AND model_revision = ?",
            arguments: [tagID.uuidString.lowercased(), currentRevision ?? 0]
        ) ?? 0
        let positiveCandidateCount = try Int.fetchOne(
            db,
            sql: "SELECT COUNT(*) FROM prediction WHERE tag_id = ? AND model_revision = ? AND score > 0",
            arguments: [tagID.uuidString.lowercased(), currentRevision ?? 0]
        ) ?? 0
        let checkedCount = try Int.fetchOne(
            db,
            sql: """
            SELECT progress_completed FROM job
            WHERE coalescing_key = ?
            ORDER BY updated_at_ms DESC LIMIT 1
            """,
            arguments: [FullLibrarySuggestionsJobFactory.coalescingKey(tagID: tagID)]
        ) ?? 0
        let skippedCount: Int
        if let checkpointRow = try Row.fetchOne(
            db,
            sql: """
            SELECT checkpoint FROM job
            WHERE coalescing_key = ?
            ORDER BY updated_at_ms DESC LIMIT 1
            """,
            arguments: [FullLibrarySuggestionsJobFactory.coalescingKey(tagID: tagID)]
        ), let checkpointData: Data = checkpointRow["checkpoint"] {
            let jobCheckpoint = JobCheckpoint(version: FullLibrarySuggestionsJobFactory.checkpointVersion, data: checkpointData)
            skippedCount = (try? FullLibrarySuggestionsCodec.checkpoint(from: jobCheckpoint).skippedCount) ?? 0
        } else {
            skippedCount = 0
        }
        return RevisionFacts(
            revisionCount: revisionCount,
            currentRevision: currentRevision,
            predictionCount: predictionCount,
            positiveCandidateCount: positiveCandidateCount,
            checkedCount: checkedCount,
            skippedCount: skippedCount
        )
    }
}

private func pendingCount(database: CatalogDatabase, tagID: UUID) throws -> Int {
    try GRDBPersonalizationReviewRepository(database: database).pendingCount(tagID: tagID)
}

private func pendingAssetIDs(database: CatalogDatabase, tagID: UUID) throws -> [UUID] {
    try GRDBPersonalizationRepository(database: database)
        .pendingPredictions(tagID: tagID, limit: 500)
        .map(\.assetID)
}
