import XCTest
@testable import ImageAll

final class JobClaimTests: XCTestCase {
    func testClaimSelectsDuePendingInPriorityOrder() throws {
        let url = try makeTempDatabaseURL()
        let database = try CatalogDatabase.open(at: url)
        let queue = JobTestSupport.makeQueue(database: database)

        let lowPriority = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let highPriority = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let laterNotBefore = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!

        _ = try JobTestSupport.enqueueDefault(
            queue: queue,
            id: lowPriority,
            priority: 1,
            notBeforeMs: JobTestSupport.baseTimeMs
        )
        _ = try JobTestSupport.enqueueDefault(
            queue: queue,
            id: highPriority,
            priority: 10,
            notBeforeMs: JobTestSupport.baseTimeMs
        )
        _ = try JobTestSupport.enqueueDefault(
            queue: queue,
            id: laterNotBefore,
            priority: 10,
            notBeforeMs: JobTestSupport.baseTimeMs + 100
        )

        let lease = try JobTestSupport.claimDefault(queue: queue)
        XCTAssertEqual(lease?.jobID, highPriority)
        XCTAssertEqual(lease?.attempts, 1)
        XCTAssertEqual(lease?.leaseOwner, "worker-1")
        XCTAssertEqual(lease?.leaseExpiresAtMs, JobTestSupport.baseTimeMs + JobTestSupport.leaseDurationMs)
    }

    func testCohortStopsAtIncompatibleJobAndFencesReturnedLease() throws {
        let database = try CatalogDatabase.open(at: makeTempDatabaseURL())
        let queue = JobTestSupport.makeQueue(database: database)
        let first = try JobTestSupport.enqueueDefault(queue: queue, priority: 4)
        let second = try JobTestSupport.enqueueDefault(queue: queue, priority: 3)
        let barrier = try JobTestSupport.enqueueDefault(queue: queue, kind: "other-kind", priority: 2)
        let later = try JobTestSupport.enqueueDefault(queue: queue, priority: 1)
        let input = ClaimNextInput(owner: "worker-1", leaseDurationMs: JobTestSupport.leaseDurationMs)

        let cohort = try queue.claimCompatiblePrefix(input, maximumCount: 4) { $0.kind == $1.kind }
        XCTAssertEqual(cohort.map(\.jobID), [first.id, second.id])
        XCTAssertEqual(try queue.fetchJob(id: barrier.id).state, .pending)
        XCTAssertEqual(try queue.fetchJob(id: later.id).state, .pending)
        let previous = try XCTUnwrap(cohort.last)
        let progress = JobProgress(completed: 1, total: 2)
        let checkpoint = JobTestSupport.testCheckpoint
        let oldWrite = SafeBatchCommitInput(lease: previous, outcome: .continue,
            checkpoint: checkpoint, progress: progress)
        _ = try queue.submitSafeBatch(oldWrite)
        try queue.returnCohortLease(previous)

        let next = try queue.claimCompatiblePrefix(input, maximumCount: 4) { $0.kind == $1.kind }
        let replacement = try XCTUnwrap(next.first)
        XCTAssertEqual(next.map(\.jobID), [second.id])
        XCTAssertEqual(replacement.attempts, previous.attempts)
        XCTAssertEqual(replacement.checkpoint, checkpoint)
        XCTAssertEqual(try queue.fetchJob(id: second.id).progress, progress)
        XCTAssertThrowsError(try queue.submitSafeBatch(oldWrite)) { error in
            XCTAssertEqual(error as? JobQueueError, .staleLease(second.id))
        }
    }

    func testClaimIncrementsAttemptsAndWritesLease() throws {
        let url = try makeTempDatabaseURL()
        let database = try CatalogDatabase.open(at: url)
        let queue = JobTestSupport.makeQueue(database: database)
        let jobID = UUID()

        _ = try JobTestSupport.enqueueDefault(queue: queue, id: jobID)
        let lease = try XCTUnwrap(try JobTestSupport.claimDefault(queue: queue))

        let snapshot = try queue.fetchJob(id: jobID)
        XCTAssertEqual(snapshot.state, .running)
        XCTAssertEqual(snapshot.attempts, 1)
        XCTAssertEqual(snapshot.leaseOwner, lease.leaseOwner)
        XCTAssertEqual(snapshot.leaseExpiresAtMs, lease.leaseExpiresAtMs)
        XCTAssertNil(snapshot.lastErrorCode)
    }

    func testClaimSkipsNotBeforeFutureJobs() throws {
        let url = try makeTempDatabaseURL()
        let database = try CatalogDatabase.open(at: url)
        let queue = JobTestSupport.makeQueue(database: database)

        _ = try JobTestSupport.enqueueDefault(
            queue: queue,
            notBeforeMs: JobTestSupport.baseTimeMs + 10_000
        )

        XCTAssertNil(try JobTestSupport.claimDefault(queue: queue))
    }

    func testClaimRestrictsCandidatesToAllowedSourceIDs() throws {
        let url = try makeTempDatabaseURL()
        let database = try CatalogDatabase.open(at: url)
        let queue = JobTestSupport.makeQueue(database: database)
        let otherSourceID = UUID()
        let allowedSourceID = UUID()
        try database.pool.write { db in
            for (id, name) in [(otherSourceID, "Other"), (allowedSourceID, "Allowed")] {
                try db.execute(
                    sql: """
                    INSERT INTO source (
                        id, kind, display_name, bookmark, state,
                        created_at_ms, updated_at_ms
                    ) VALUES (?, 'photos', ?, NULL, 'active', ?, ?)
                    """,
                    arguments: [
                        id.uuidString.lowercased(),
                        name,
                        JobTestSupport.baseTimeMs,
                        JobTestSupport.baseTimeMs,
                    ]
                )
            }
        }
        let otherJobID = UUID()
        let allowedJobID = UUID()
        _ = try JobTestSupport.enqueueDefault(
            queue: queue,
            id: otherJobID,
            sourceID: otherSourceID,
            priority: 100
        )
        _ = try JobTestSupport.enqueueDefault(
            queue: queue,
            id: allowedJobID,
            sourceID: allowedSourceID,
            priority: 1
        )

        let lease = try queue.claimNext(
            ClaimNextInput(
                owner: "scoped-worker",
                leaseDurationMs: JobTestSupport.leaseDurationMs,
                allowedSourceIDs: [allowedSourceID]
            )
        )

        XCTAssertEqual(lease?.jobID, allowedJobID)
        XCTAssertEqual(try queue.fetchJob(id: otherJobID).state, .pending)
    }

    func testClaimSkipsWhenAttemptsEqualMaxAttempts() throws {
        let url = try makeTempDatabaseURL()
        let database = try CatalogDatabase.open(at: url)
        let queue = JobTestSupport.makeQueue(database: database)
        let jobID = UUID()

        _ = try JobTestSupport.enqueueDefault(queue: queue, id: jobID, maxAttempts: 2)
        try database.pool.write { db in
            try db.execute(
                sql: """
                UPDATE job SET attempts = 2, state = 'pending'
                WHERE id = ?
                """,
                arguments: [jobID.uuidString.lowercased()]
            )
        }

        XCTAssertNil(try JobTestSupport.claimDefault(queue: queue))
    }

    func testInvalidClaimInputRejected() throws {
        let url = try makeTempDatabaseURL()
        let database = try CatalogDatabase.open(at: url)
        let queue = JobTestSupport.makeQueue(database: database)

        XCTAssertThrowsError(
            try queue.claimNext(ClaimNextInput(owner: "", leaseDurationMs: 1000))
        ) { error in
            XCTAssertEqual(
                error as? JobQueueError,
                .invalidClaimInput(reason: "owner must be non-empty")
            )
        }

        XCTAssertThrowsError(
            try queue.claimNext(ClaimNextInput(owner: "worker", leaseDurationMs: 0))
        ) { error in
            XCTAssertEqual(
                error as? JobQueueError,
                .invalidClaimInput(reason: "leaseDurationMs must be > 0")
            )
        }
    }

    func testClaimLeaseExpiryOverflowRejected() throws {
        let url = try makeTempDatabaseURL()
        let database = try CatalogDatabase.open(at: url)
        let queue = JobTestSupport.makeQueue(database: database, nowMs: Int64.max - 5)
        _ = try JobTestSupport.enqueueDefault(queue: queue)

        XCTAssertThrowsError(
            try queue.claimNext(ClaimNextInput(owner: "worker", leaseDurationMs: 10))
        ) { error in
            XCTAssertEqual(
                error as? JobQueueError,
                .invalidClaimInput(reason: "lease expiry overflow")
            )
        }
    }

    func testNoRunnableJobReturnsNilNotError() throws {
        let url = try makeTempDatabaseURL()
        let database = try CatalogDatabase.open(at: url)
        let queue = JobTestSupport.makeQueue(database: database)

        XCTAssertNil(try JobTestSupport.claimDefault(queue: queue))
    }
}
