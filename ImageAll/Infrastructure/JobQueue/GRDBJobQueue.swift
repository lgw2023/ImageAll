import Foundation
import GRDB

struct GRDBJobQueue: JobQueue, Sendable {
    let database: CatalogDatabase
    let clock: JobClock
    let retryPolicy: RetryPolicy

    func enqueue(_ command: EnqueueJobCommand) throws -> JobRecordSnapshot {
        guard command.maxAttempts > 0 else {
            throw JobQueueError.invalidClaimInput(reason: "maxAttempts must be > 0")
        }
        guard command.payloadVersion >= 1 else {
            throw JobQueueError.invalidClaimInput(reason: "payloadVersion must be >= 1")
        }
        guard !command.kind.isEmpty else {
            throw JobQueueError.invalidClaimInput(reason: "kind must be non-empty")
        }

        let nowMs = clock.nowMs

        return try database.pool.write { db in
            try JobInsertInTransaction.insertPendingJob(db, command: command, nowMs: nowMs)

            guard let snapshot = try JobRowReader.fetchSnapshot(db, jobID: command.id) else {
                throw JobQueueError.jobNotFound(command.id)
            }
            return snapshot
        }
    }

    /// Treats an active coalescing match as an idempotent enqueue and returns
    /// the already persisted job. Manual source refresh uses this so an
    /// interrupted/pending reconcile can be resumed instead of surfacing an
    /// unrelated "analysis already running" error to the user.
    func enqueueOrReuseActive(_ command: EnqueueJobCommand) throws -> JobRecordSnapshot {
        do {
            return try enqueue(command)
        } catch let JobQueueError.activeCoalescingConflict(existingJobID) {
            return try fetchJob(id: existingJobID)
        }
    }

    func fetchJob(id: UUID) throws -> JobRecordSnapshot {
        try database.pool.read { db in
            guard let snapshot = try JobRowReader.fetchSnapshot(db, jobID: id) else {
                throw JobQueueError.jobNotFound(id)
            }
            return snapshot
        }
    }

    func fetchActivityItems() throws -> [JobActivityItem] {
        try database.pool.read { db in
            // Keep checkpoints and other detail columns out of the full history sort.
            let rows = try Row.fetchAll(
                db,
                sql: """
                WITH recent_activity AS MATERIALIZED (
                    SELECT rowid AS job_rowid, id, updated_at_ms,
                           CASE
                               WHEN state IN ('pending', 'running', 'paused', 'retryableFailed') THEN 0
                               ELSE 1
                           END AS activity_order
                    FROM job
                    ORDER BY activity_order ASC, updated_at_ms DESC, id ASC
                    LIMIT 100
                )
                SELECT job.id, job.source_id, job.kind, job.state, job.control_request,
                       job.progress_completed, job.progress_total,
                       CASE WHEN job.kind = ? THEN job.checkpoint END AS checkpoint,
                       job.attempts, job.max_attempts, job.not_before_ms, job.last_error_code
                FROM recent_activity
                CROSS JOIN job ON job.rowid = recent_activity.job_rowid
                ORDER BY recent_activity.activity_order ASC, recent_activity.updated_at_ms DESC, recent_activity.id ASC
                """,
                arguments: [LibrarySlimmingAnalysisJobFactory.kind]
            )
            return try rows.map { row in
                let rawID: String = row["id"]
                guard let id = UUID(uuidString: rawID) else {
                    throw JobQueueError.unknownPersistedRawValue(field: "id", value: rawID)
                }
                let rawSourceID: String? = row["source_id"]
                let kind = JobActivityKind(persistedKind: row["kind"])
                let checkpointData: Data? = row["checkpoint"]
                let checkpoint = checkpointData.flatMap {
                    try? JSONDecoder().decode(LibrarySlimmingAnalysisJobFactory.Checkpoint.self, from: $0)
                }
                let total: Int? = row["progress_total"]
                let rawLastErrorCode: String? = row["last_error_code"]
                return JobActivityItem(
                    id: id,
                    sourceID: rawSourceID.flatMap(UUID.init(uuidString:)),
                    kind: kind,
                    state: try JobPersistenceMapping.jobState(from: row["state"]),
                    controlRequest: try JobPersistenceMapping.controlRequest(from: row["control_request"]),
                    progress: JobProgress(
                        completed: row["progress_completed"],
                        total: total
                    ),
                    progressDetail: checkpoint?.presentation(
                        memberCount: max(0, ((total ?? 1) - 1) / 2)
                    ).caption,
                    attempts: row["attempts"],
                    maxAttempts: row["max_attempts"],
                    notBeforeMs: row["not_before_ms"],
                    lastErrorCode: try rawLastErrorCode.map {
                        try JobSafeErrorCode(persisted: $0)
                    }
                )
            }
        }
    }

    func claimNext(_ input: ClaimNextInput) throws -> JobLeaseToken? {
        try claimPrefix(input, maximumCount: 1).first
    }

    func claimCompatiblePrefix(
        _ input: ClaimNextInput,
        maximumCount: Int,
        accepts: @escaping @Sendable (JobRecordSnapshot, JobRecordSnapshot) -> Bool
    ) throws -> [JobLeaseToken] {
        guard maximumCount > 1 else { return [] }
        guard !input.owner.isEmpty else {
            throw JobQueueError.invalidClaimInput(reason: "owner must be non-empty")
        }
        return try claimPrefix(input, maximumCount: maximumCount, accepts: accepts)
    }

    private func claimPrefix(
        _ input: ClaimNextInput,
        maximumCount: Int,
        accepts: (@Sendable (JobRecordSnapshot, JobRecordSnapshot) -> Bool)? = nil
    ) throws -> [JobLeaseToken] {
        guard !input.owner.isEmpty else {
            throw JobQueueError.invalidClaimInput(reason: "owner must be non-empty")
        }
        guard input.leaseDurationMs > 0 else {
            throw JobQueueError.invalidClaimInput(reason: "leaseDurationMs must be > 0")
        }
        let nowMs = clock.nowMs
        guard nowMs <= Int64.max - input.leaseDurationMs else {
            throw JobQueueError.invalidClaimInput(reason: "lease expiry overflow")
        }
        let leaseExpiresAtMs = nowMs + input.leaseDurationMs

        return try database.pool.write { db in
            let kindFilterSQL: String
            let kindArguments: [DatabaseValueConvertible]
            if let allowedKinds = input.allowedKinds, !allowedKinds.isEmpty {
                let placeholders = Array(repeating: "?", count: allowedKinds.count).joined(separator: ", ")
                kindFilterSQL = "AND kind IN (\(placeholders))"
                kindArguments = allowedKinds.sorted().map { $0 as DatabaseValueConvertible }
            } else {
                kindFilterSQL = ""
                kindArguments = []
            }

            let sourceFilterSQL: String
            let sourceArguments: [DatabaseValueConvertible]
            if let allowedSourceIDs = input.allowedSourceIDs {
                if allowedSourceIDs.isEmpty {
                    sourceFilterSQL = "AND 0"
                    sourceArguments = []
                } else {
                    let placeholders = Array(repeating: "?", count: allowedSourceIDs.count).joined(separator: ", ")
                    sourceFilterSQL = "AND source_id IN (\(placeholders))"
                    sourceArguments = allowedSourceIDs
                        .map { $0.uuidString.lowercased() }
                        .sorted()
                        .map { $0 as DatabaseValueConvertible }
                }
            } else {
                sourceFilterSQL = ""
                sourceArguments = []
            }

            let columns = accepts == nil ? "id, attempts" : "*"
            let ready = try Row.fetchAll(
                db,
                sql: """
                SELECT \(columns) FROM job
                WHERE state = 'pending'
                    AND not_before_ms <= ?
                    AND attempts < max_attempts
                    \(kindFilterSQL)
                    \(sourceFilterSQL)
                ORDER BY priority DESC, not_before_ms ASC, id ASC
                LIMIT ?
                """,
                arguments: StatementArguments([nowMs] + kindArguments + sourceArguments + [maximumCount])
            )
            let selected: [Row]
            if let accepts, ready.count > 1, let first = ready.first {
                if let head = try? JobPersistenceMapping.snapshot(from: first) {
                    let compatible = ready.dropFirst().prefix { row in
                        guard let candidate = try? JobPersistenceMapping.snapshot(from: row) else { return false }
                        return accepts(head, candidate)
                    }
                    selected = [first] + Array(compatible)
                } else {
                    selected = [first]
                }
            } else {
                selected = ready
            }

            // A relinquished lease must stay fenced when the queue retries that job.
            let owner = selected.count > 1 ? input.owner + ":" + UUID().uuidString : input.owner
            var leases: [JobLeaseToken] = []
            for row in selected {
                let jobID: String = row["id"]
                let previousAttempts: Int = row["attempts"]
                try db.execute(
                    sql: """
                    UPDATE job SET
                        state = 'running',
                        attempts = ?,
                        lease_owner = ?,
                        lease_expires_at_ms = ?,
                        last_error_code = NULL,
                        last_error_message = NULL,
                        updated_at_ms = ?
                    WHERE id = ?
                        AND state = 'pending'
                        AND attempts = ?
                        AND attempts < max_attempts
                        AND not_before_ms <= ?
                    """,
                    arguments: [previousAttempts + 1, owner, leaseExpiresAtMs, nowMs, jobID, previousAttempts, nowMs]
                )
                if db.changesCount == 1,
                   let claimed = try Row.fetchOne(db, sql: "SELECT * FROM job WHERE id = ?", arguments: [jobID])
                {
                    leases.append(try JobPersistenceMapping.leaseToken(from: claimed))
                }
            }
            return leases
        }
    }

    func returnCohortLease(_ lease: JobLeaseToken) throws {
        try database.pool.write { db in
            let id = lease.jobID.uuidString.lowercased()
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT * FROM job WHERE id = ? AND state = 'running' AND lease_owner = ? AND attempts = ?",
                arguments: [id, lease.leaseOwner, lease.attempts]
            ) else { return }
            let snapshot = try JobPersistenceMapping.snapshot(from: row)
            let nowMs = clock.nowMs
            if snapshot.controlRequest != .none {
                _ = try submitSafeBatchInTransaction(
                    db: db,
                    input: SafeBatchCommitInput(lease: lease, outcome: .continue,
                        checkpoint: snapshot.checkpoint, progress: snapshot.progress),
                    nowMs: nowMs
                )
            } else {
                try db.execute(
                    sql: """
                    UPDATE job SET state = 'pending', attempts = attempts - 1,
                        lease_owner = NULL, lease_expires_at_ms = NULL, updated_at_ms = ?
                    WHERE id = ? AND state = 'running' AND lease_owner = ? AND attempts = ?
                    """,
                    arguments: [nowMs, id, lease.leaseOwner, lease.attempts]
                )
            }
        }
    }

    func applyStateCommand(_ command: JobStateCommand) throws -> JobRecordSnapshot {
        let nowMs = clock.nowMs

        return try database.pool.write { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT * FROM job WHERE id = ?",
                arguments: [command.jobID.uuidString.lowercased()]
            ) else {
                throw JobQueueError.jobNotFound(command.jobID)
            }

            let snapshot = try JobPersistenceMapping.snapshot(from: row)

            switch command.operation {
            case .pause:
                try applyPause(db: db, snapshot: snapshot, nowMs: nowMs)
            case .cancel:
                try applyCancel(db: db, snapshot: snapshot, nowMs: nowMs)
            case let .resume(notBeforeMs):
                try applyResume(db: db, snapshot: snapshot, notBeforeMs: notBeforeMs, nowMs: nowMs)
            }

            guard let updated = try JobRowReader.fetchSnapshot(db, jobID: command.jobID) else {
                throw JobQueueError.jobNotFound(command.jobID)
            }
            return updated
        }
    }

    func submitSafeBatch(_ input: SafeBatchCommitInput) throws -> JobRecordSnapshot {
        try commitLeaseProtectedBatch(input: input) { _ in }
    }

    func controlRequest(forLease lease: JobLeaseToken) throws -> JobControlRequest {
        try database.pool.read { db in
            let row = try validatedLeaseRow(db: db, lease: lease)
            return try JobPersistenceMapping.controlRequest(from: row["control_request"])
        }
    }

    func hasBlockingReconcileWork(nowMs: Int64) throws -> Bool {
        try database.pool.read { db in
            try Bool.fetchOne(
                db,
                sql: """
                SELECT EXISTS(
                    SELECT 1 FROM job
                    WHERE kind IN (?, ?)
                        AND (
                            state IN ('pending', 'running')
                            OR (state = 'retryableFailed' AND not_before_ms <= ?)
                        )
                )
                """,
                arguments: [
                    FolderReconcileJobFactory.kind,
                    PhotosReconcileJobFactory.kind,
                    nowMs,
                ]
            ) ?? false
        }
    }

    func nextCatalogReconcileRetryAtMs() throws -> Int64? {
        try database.pool.read { db in
            try Int64.fetchOne(
                db,
                sql: """
                SELECT MIN(not_before_ms) FROM job
                WHERE kind IN (?, ?)
                    AND state = 'retryableFailed'
                    AND attempts < max_attempts
                """,
                arguments: [
                    FolderReconcileJobFactory.kind,
                    PhotosReconcileJobFactory.kind,
                ]
            )
        }
    }

    func isSourceReconcileClean(sourceID: UUID) throws -> Bool {
        try database.pool.read { db in
            try SourceReconcileFreshnessSQL.isSourceReconcileClean(sourceID: sourceID, db: db)
        }
    }

    func settleRetryableJobs() throws {
        let nowMs = clock.nowMs

        try database.pool.write { db in
            try db.execute(
                sql: """
                UPDATE job SET
                    state = 'terminalFailed',
                    last_error_code = 'attemptsExhausted',
                    last_error_message = NULL,
                    lease_owner = NULL,
                    lease_expires_at_ms = NULL,
                    control_request = 'none',
                    updated_at_ms = ?
                WHERE state = 'retryableFailed'
                    AND attempts >= max_attempts
                """,
                arguments: [nowMs]
            )

            try db.execute(
                sql: """
                UPDATE job SET
                    state = 'pending',
                    updated_at_ms = ?
                WHERE state = 'retryableFailed'
                    AND attempts < max_attempts
                    AND not_before_ms <= ?
                """,
                arguments: [nowMs, nowMs]
            )
        }
    }

    func recoverInterruptedRunningJobs() throws {
        try recoverRunningJobs(expiredOnly: false)
    }

    /// Runtime recovery for a worker that disappeared without a clean settlement.
    /// Unlike startup recovery, this leaves every still-live lease untouched.
    func recoverExpiredRunningJobs() throws {
        try recoverRunningJobs(expiredOnly: true)
    }

    private func recoverRunningJobs(expiredOnly: Bool) throws {
        let nowMs = clock.nowMs

        try database.pool.write { db in
            let expiryFilter = expiredOnly ? "AND lease_expires_at_ms <= ?" : ""
            let arguments: StatementArguments = expiredOnly
                ? StatementArguments([nowMs])
                : StatementArguments()
            let runningRows = try Row.fetchAll(
                db,
                sql: """
                SELECT * FROM job
                WHERE state = 'running'
                    \(expiryFilter)
                ORDER BY priority DESC, not_before_ms ASC, id ASC
                """,
                arguments: arguments
            )

            for row in runningRows {
                let snapshot = try JobPersistenceMapping.snapshot(from: row)
                switch snapshot.controlRequest {
                case .cancel:
                    try updateJobLeavingRunning(
                        db: db,
                        jobID: snapshot.id,
                        state: .cancelled,
                        notBeforeMs: snapshot.notBeforeMs,
                        errorCode: nil,
                        clearErrors: true,
                        nowMs: nowMs
                    )
                case .pause:
                    try updateJobLeavingRunning(
                        db: db,
                        jobID: snapshot.id,
                        state: .paused,
                        notBeforeMs: snapshot.notBeforeMs,
                        errorCode: nil,
                        clearErrors: true,
                        nowMs: nowMs
                    )
                case .none:
                    if snapshot.attempts >= snapshot.maxAttempts {
                        try updateJobLeavingRunning(
                            db: db,
                            jobID: snapshot.id,
                            state: .terminalFailed,
                            notBeforeMs: snapshot.notBeforeMs,
                            errorCode: .interrupted,
                            clearErrors: false,
                            nowMs: nowMs
                        )
                    } else {
                        let nextNotBefore = retryPolicy.nextNotBeforeMs(
                            nowMs: nowMs,
                            attempts: snapshot.attempts,
                            maxAttempts: snapshot.maxAttempts,
                            errorCode: .interrupted
                        )
                        try updateJobLeavingRunning(
                            db: db,
                            jobID: snapshot.id,
                            state: .retryableFailed,
                            notBeforeMs: nextNotBefore,
                            errorCode: .interrupted,
                            clearErrors: false,
                            nowMs: nowMs
                        )
                    }
                }
            }
        }
    }

    func commitLeaseProtectedBatch(
        input: SafeBatchCommitInput,
        businessWork: (Database) throws -> Void
    ) throws -> JobRecordSnapshot {
        try JobPersistenceMapping.validateProgress(input.progress)

        let nowMs = clock.nowMs

        return try runLeaseProtectedTransaction(lease: input.lease) { db in
            let persisted = try persistedRunningSnapshot(db: db, lease: input.lease)
            try JobPersistenceMapping.validateProgressMonotonic(input.progress, persisted: persisted.progress)
            try businessWork(db)
            return try submitSafeBatchInTransaction(db: db, input: input, nowMs: nowMs)
        }
    }

    func commitLeaseProtectedBatch(
        lease: JobLeaseToken,
        businessWork: (Database) throws -> SafeBatchCommitInput
    ) throws -> JobRecordSnapshot {
        let nowMs = clock.nowMs
        return try runLeaseProtectedTransaction(lease: lease) { db in
            let persisted = try persistedRunningSnapshot(db: db, lease: lease)
            let input = try businessWork(db)
            guard input.lease == lease else {
                throw JobQueueError.invalidClaimInput(reason: "safe batch lease mismatch")
            }
            try JobPersistenceMapping.validateProgress(input.progress)
            try JobPersistenceMapping.validateProgressMonotonic(
                input.progress,
                persisted: persisted.progress
            )
            return try submitSafeBatchInTransaction(db: db, input: input, nowMs: nowMs)
        }
    }

    func runLeaseProtectedTransaction<T>(
        lease: JobLeaseToken,
        body: (Database) throws -> T
    ) throws -> T {
        try database.pool.write { db in
            try validateLease(db: db, lease: lease)
            return try body(db)
        }
    }
}

private enum SafeBoundaryResolution {
    case continueRunning
    case leaveRunning(state: JobState, errorCode: JobSafeErrorCode?, notBeforeMs: Int64?)
}

private extension GRDBJobQueue {
    func applyPause(db: Database, snapshot: JobRecordSnapshot, nowMs: Int64) throws {
        switch snapshot.state {
        case .pending:
            try updateJobDirect(
                db: db,
                jobID: snapshot.id,
                expectedState: .pending,
                newState: .paused,
                notBeforeMs: snapshot.notBeforeMs,
                errorCode: nil,
                clearErrors: true,
                clearLease: true,
                controlRequest: .none,
                nowMs: nowMs
            )
        case .running:
            let upgraded = JobPersistenceMapping.upgradedControl(current: snapshot.controlRequest, requested: .pause)
            if upgraded == snapshot.controlRequest {
                return
            }
            try db.execute(
                sql: """
                UPDATE job SET
                    control_request = ?,
                    updated_at_ms = ?
                WHERE id = ? AND state = 'running'
                    AND control_request = ?
                """,
                arguments: [
                    upgraded.rawValue,
                    nowMs,
                    snapshot.id.uuidString.lowercased(),
                    snapshot.controlRequest.rawValue,
                ]
            )
            guard db.changesCount == 1 else {
                throw JobQueueError.invalidTransition(currentState: snapshot.state, operation: "pause")
            }
        case .paused, .retryableFailed, .completed, .terminalFailed, .cancelled:
            throw JobQueueError.invalidTransition(currentState: snapshot.state, operation: "pause")
        }
    }

    func applyCancel(db: Database, snapshot: JobRecordSnapshot, nowMs: Int64) throws {
        switch snapshot.state {
        case .pending, .paused, .retryableFailed:
            try updateJobDirect(
                db: db,
                jobID: snapshot.id,
                expectedState: snapshot.state,
                newState: .cancelled,
                notBeforeMs: snapshot.notBeforeMs,
                errorCode: nil,
                clearErrors: true,
                clearLease: true,
                controlRequest: .none,
                nowMs: nowMs
            )
        case .running:
            let upgraded = JobPersistenceMapping.upgradedControl(current: snapshot.controlRequest, requested: .cancel)
            if upgraded == snapshot.controlRequest {
                return
            }
            try db.execute(
                sql: """
                UPDATE job SET
                    control_request = ?,
                    updated_at_ms = ?
                WHERE id = ? AND state = 'running'
                    AND control_request = ?
                """,
                arguments: [
                    upgraded.rawValue,
                    nowMs,
                    snapshot.id.uuidString.lowercased(),
                    snapshot.controlRequest.rawValue,
                ]
            )
            guard db.changesCount == 1 else {
                throw JobQueueError.invalidTransition(currentState: snapshot.state, operation: "cancel")
            }
        case .completed, .terminalFailed, .cancelled:
            throw JobQueueError.invalidTransition(currentState: snapshot.state, operation: "cancel")
        }
    }

    func applyResume(db: Database, snapshot: JobRecordSnapshot, notBeforeMs: Int64, nowMs: Int64) throws {
        let hasExhaustedAttemptBudget = snapshot.attempts >= snapshot.maxAttempts
        let isRecoverablePending = snapshot.state == .pending && hasExhaustedAttemptBudget
        guard snapshot.state == .paused
                || snapshot.state == .retryableFailed
                || isRecoverablePending
        else {
            throw JobQueueError.invalidTransition(currentState: snapshot.state, operation: "resume")
        }

        try updateJobDirect(
            db: db,
            jobID: snapshot.id,
            expectedState: snapshot.state,
            newState: .pending,
            notBeforeMs: notBeforeMs,
            errorCode: nil,
            clearErrors: true,
            clearLease: true,
            controlRequest: .none,
            resetAttempts: hasExhaustedAttemptBudget,
            nowMs: nowMs
        )
    }

    func submitSafeBatchInTransaction(
        db: Database,
        input: SafeBatchCommitInput,
        nowMs: Int64
    ) throws -> JobRecordSnapshot {
        guard let row = try Row.fetchOne(
            db,
            sql: """
            SELECT * FROM job
            WHERE id = ? AND state = 'running'
                AND lease_owner = ? AND attempts = ?
            """,
            arguments: [
                input.lease.jobID.uuidString.lowercased(),
                input.lease.leaseOwner,
                input.lease.attempts,
            ]
        ) else {
            throw JobQueueError.staleLease(input.lease.jobID)
        }

        let snapshot = try JobPersistenceMapping.snapshot(from: row)
        let maxAttempts = snapshot.maxAttempts
        let resolved = resolveSafeBoundaryOutcome(
            control: snapshot.controlRequest,
            handlerOutcome: input.outcome,
            attempts: input.lease.attempts,
            maxAttempts: maxAttempts
        )

        switch resolved {
        case .continueRunning:
            var leaseExpiresAtMs: Int64?
            if let leaseDurationMs = input.leaseDurationMs {
                guard nowMs <= Int64.max - leaseDurationMs else {
                    throw JobQueueError.invalidClaimInput(reason: "lease expiry overflow")
                }
                leaseExpiresAtMs = nowMs + leaseDurationMs
            }
            try db.execute(
                sql: """
                UPDATE job SET
                    checkpoint_version = ?,
                    checkpoint = ?,
                    progress_completed = ?,
                    progress_total = ?,
                    last_error_code = NULL,
                    last_error_message = NULL,
                    control_request = 'none',
                    lease_expires_at_ms = COALESCE(?, lease_expires_at_ms),
                    updated_at_ms = ?
                WHERE id = ? AND state = 'running'
                    AND lease_owner = ? AND attempts = ?
                """,
                arguments: [
                    input.checkpoint?.version,
                    input.checkpoint?.data,
                    input.progress.completed,
                    input.progress.total,
                    leaseExpiresAtMs,
                    nowMs,
                    input.lease.jobID.uuidString.lowercased(),
                    input.lease.leaseOwner,
                    input.lease.attempts,
                ]
            )
            database.galleryOverviewWriterVersion.recordBookkeepingChanges(on: db)
        case let .leaveRunning(state, errorCode, notBeforeMs):
            try updateJobLeavingRunningWithBatchFields(
                db: db,
                jobID: input.lease.jobID,
                state: state,
                notBeforeMs: notBeforeMs ?? snapshot.notBeforeMs,
                errorCode: errorCode,
                clearErrors: errorCode == nil,
                checkpoint: input.checkpoint,
                progress: input.progress,
                nowMs: nowMs,
                expectedLeaseOwner: input.lease.leaseOwner,
                expectedAttempts: input.lease.attempts
            )
        }

        guard let updated = try JobRowReader.fetchSnapshot(db, jobID: input.lease.jobID) else {
            throw JobQueueError.jobNotFound(input.lease.jobID)
        }
        return updated
    }

    func validateLease(db: Database, lease: JobLeaseToken) throws {
        _ = try validatedLeaseRow(db: db, lease: lease)
    }

    private func validatedLeaseRow(db: Database, lease: JobLeaseToken) throws -> Row {
        guard let row = try Row.fetchOne(
            db,
            sql: """
            SELECT state, lease_owner, attempts, lease_expires_at_ms, control_request FROM job WHERE id = ?
            """,
            arguments: [lease.jobID.uuidString.lowercased()]
        ) else {
            throw JobQueueError.jobNotFound(lease.jobID)
        }

        let stateRaw: String = row["state"]
        let state = try JobPersistenceMapping.jobState(from: stateRaw)
        guard state == .running else {
            throw JobQueueError.jobNotRunning(lease.jobID)
        }

        let leaseOwner: String? = row["lease_owner"]
        let attempts: Int = row["attempts"]
        guard leaseOwner == lease.leaseOwner, attempts == lease.attempts else {
            throw JobQueueError.staleLease(lease.jobID)
        }

        let leaseExpiresAtMs: Int64? = row["lease_expires_at_ms"]
        let nowMs = clock.nowMs
        guard let leaseExpiresAtMs, nowMs < leaseExpiresAtMs else {
            throw JobQueueError.expiredLease(lease.jobID)
        }
        return row
    }

    func resolveSafeBoundaryOutcome(
        control: JobControlRequest,
        handlerOutcome: JobHandlerOutcome,
        attempts: Int,
        maxAttempts: Int
    ) -> SafeBoundaryResolution {
        switch control {
        case .cancel:
            return .leaveRunning(state: .cancelled, errorCode: nil, notBeforeMs: nil)
        case .pause:
            return .leaveRunning(state: .paused, errorCode: nil, notBeforeMs: nil)
        case .none:
            switch handlerOutcome {
            case .continue:
                return .continueRunning
            case .completed:
                return .leaveRunning(state: .completed, errorCode: nil, notBeforeMs: nil)
            case let .retryableFailure(code):
                if attempts < maxAttempts {
                    let notBefore = retryPolicy.nextNotBeforeMs(
                        nowMs: clock.nowMs,
                        attempts: attempts,
                        maxAttempts: maxAttempts,
                        errorCode: code
                    )
                    return .leaveRunning(state: .retryableFailed, errorCode: code, notBeforeMs: notBefore)
                }
                return .leaveRunning(state: .terminalFailed, errorCode: code, notBeforeMs: nil)
            case let .nonRetryableFailure(code):
                return .leaveRunning(state: .terminalFailed, errorCode: code, notBeforeMs: nil)
            }
        }
    }

    func updateJobDirect(
        db: Database,
        jobID: UUID,
        expectedState: JobState,
        newState: JobState,
        notBeforeMs: Int64,
        errorCode: JobSafeErrorCode?,
        clearErrors: Bool,
        clearLease: Bool,
        controlRequest: JobControlRequest,
        resetAttempts: Bool = false,
        nowMs: Int64
    ) throws {
        let errorCodeValue = clearErrors ? nil : errorCode?.rawValue
        let leaseOwner: String? = clearLease ? nil : nil
        let leaseExpires: Int64? = clearLease ? nil : nil

        try db.execute(
            sql: """
            UPDATE job SET
                state = ?,
                not_before_ms = ?,
                last_error_code = ?,
                last_error_message = NULL,
                lease_owner = ?,
                lease_expires_at_ms = ?,
                control_request = ?,
                attempts = CASE WHEN ? THEN 0 ELSE attempts END,
                updated_at_ms = ?
            WHERE id = ? AND state = ?
            """,
            arguments: [
                newState.rawValue,
                notBeforeMs,
                errorCodeValue,
                leaseOwner,
                leaseExpires,
                controlRequest.rawValue,
                resetAttempts ? 1 : 0,
                nowMs,
                jobID.uuidString.lowercased(),
                expectedState.rawValue,
            ]
        )

        guard db.changesCount == 1 else {
            throw JobQueueError.invalidTransition(currentState: expectedState, operation: "stateUpdate")
        }
    }

    func persistedRunningSnapshot(db: Database, lease: JobLeaseToken) throws -> JobRecordSnapshot {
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
        return try JobPersistenceMapping.snapshot(from: row)
    }

    func updateJobLeavingRunningWithBatchFields(
        db: Database,
        jobID: UUID,
        state: JobState,
        notBeforeMs: Int64,
        errorCode: JobSafeErrorCode?,
        clearErrors: Bool,
        checkpoint: JobCheckpoint?,
        progress: JobProgress,
        nowMs: Int64,
        expectedLeaseOwner: String,
        expectedAttempts: Int
    ) throws {
        try db.execute(
            sql: """
            UPDATE job SET
                state = ?,
                not_before_ms = ?,
                last_error_code = ?,
                last_error_message = NULL,
                lease_owner = NULL,
                lease_expires_at_ms = NULL,
                control_request = 'none',
                checkpoint_version = ?,
                checkpoint = ?,
                progress_completed = ?,
                progress_total = ?,
                updated_at_ms = ?
            WHERE id = ? AND state = 'running'
                AND lease_owner = ? AND attempts = ?
            """,
            arguments: [
                state.rawValue,
                notBeforeMs,
                clearErrors ? nil : errorCode?.rawValue,
                checkpoint?.version,
                checkpoint?.data,
                progress.completed,
                progress.total,
                nowMs,
                jobID.uuidString.lowercased(),
                expectedLeaseOwner,
                expectedAttempts,
            ]
        )

        guard db.changesCount == 1 else {
            throw JobQueueError.staleLease(jobID)
        }
    }

    func updateJobLeavingRunning(
        db: Database,
        jobID: UUID,
        state: JobState,
        notBeforeMs: Int64,
        errorCode: JobSafeErrorCode?,
        clearErrors: Bool,
        nowMs: Int64,
        expectedLeaseOwner: String? = nil,
        expectedAttempts: Int? = nil
    ) throws {
        var sql = """
            UPDATE job SET
                state = ?,
                not_before_ms = ?,
                last_error_code = ?,
                last_error_message = NULL,
                lease_owner = NULL,
                lease_expires_at_ms = NULL,
                control_request = 'none',
                updated_at_ms = ?
            """
        var arguments: [DatabaseValueConvertible?] = [
            state.rawValue,
            notBeforeMs,
            clearErrors ? nil : errorCode?.rawValue,
            nowMs,
        ]

        sql += " WHERE id = ? AND state = 'running'"
        arguments.append(jobID.uuidString.lowercased())

        if let expectedLeaseOwner, let expectedAttempts {
            sql += " AND lease_owner = ? AND attempts = ?"
            arguments.append(expectedLeaseOwner)
            arguments.append(expectedAttempts)
        }

        try db.execute(sql: sql, arguments: StatementArguments(arguments))

        guard db.changesCount == 1 else {
            throw JobQueueError.staleLease(jobID)
        }
    }
}

enum SourceReconcileFreshnessSQL {
    static func isSourceReconcileClean(sourceID: UUID, db: Database) throws -> Bool {
        guard let row = try Row.fetchOne(
            db,
            sql: """
            SELECT s.dirty_epoch,
                   (
                       SELECT j.started_dirty_epoch
                       FROM job j
                       WHERE j.source_id = s.id
                           AND j.kind IN (?, ?)
                           AND j.state = 'completed'
                       ORDER BY j.updated_at_ms DESC, j.scan_generation DESC
                       LIMIT 1
                   ) AS last_completed_dirty_epoch
            FROM source s
            WHERE s.id = ?
            """,
            arguments: [
                FolderReconcileJobFactory.kind,
                PhotosReconcileJobFactory.kind,
                sourceID.uuidString.lowercased(),
            ]
        ) else {
            return false
        }
        let dirtyEpoch: Int = row["dirty_epoch"]
        let lastCompletedDirtyEpoch: Int? = row["last_completed_dirty_epoch"]
        return ScanGenerationRules.isSourceReconcileClean(
            dirtyEpoch: dirtyEpoch,
            lastCompletedJobStartedDirtyEpoch: lastCompletedDirtyEpoch
        )
    }
}
