import Foundation
import os

/// File-backed idempotency ledger for remote mutations (tag decisions, review decisions).
/// Keyed by client-supplied `operationID`: replaying the same `operationID` with the same
/// mutation payload returns the original response instead of re-applying it; replaying it
/// with a *different* payload is a conflict (HTTP 409 at the routing layer).
///
/// Persisted as JSON under Application Support. Only callers using
/// `performWithDurableReceipt` reserve the operation before running it. The legacy
/// APIs preserve their existing best-effort receipt behavior.
actor RemoteIdempotencyStore {
    /// Identifies what request produced a response, so replays can be distinguished from
    /// operationID collisions across different mutations.
    struct MutationKey: Codable, Equatable, Sendable {
        let kind: String
        let tagID: UUID?
        let assetIDs: [UUID]
        let action: String
        let subject: String?

        /// Normalizes `assetIDs` so unordered-but-equal sets compare equal.
        init(kind: String, tagID: UUID, assetIDs: [UUID], action: String) {
            self.kind = kind
            self.tagID = tagID
            self.assetIDs = Array(Set(assetIDs)).sorted { $0.uuidString < $1.uuidString }
            self.action = action
            self.subject = nil
        }

        init(kind: String, subject: String, assetIDs: [UUID], action: String) {
            self.kind = kind
            self.tagID = nil
            self.assetIDs = Array(Set(assetIDs)).sorted { $0.uuidString < $1.uuidString }
            self.action = action
            self.subject = subject
        }
    }

    enum IdempotencyError: Error, Equatable {
        case conflict
    }

    enum DurableReceiptError: Error, Equatable {
        case unavailable
        case outcomeUnknown
    }

    private struct StoredRecord: Codable {
        let operationID: UUID
        let key: MutationKey
        // An empty payload is a durable reservation without a confirmed result.
        // Old readers still read the ledger but cannot decode this as a response.
        let responseData: Data
        let createdAtMs: Int64
    }

    private struct PersistedState: Codable {
        var records: [StoredRecord]
    }

    /// `operationID` alone is not a unique record identity: a tag decision and a review
    /// decision issued independently could coincidentally reuse the same client-generated
    /// `operationID` without being related mutations. Namespacing by `MutationKey.kind` keeps
    /// those ledgers independent while still detecting genuine conflicts within the same kind.
    private struct RecordKey: Hashable {
        let operationID: UUID
        let kind: String
    }

    private let logger = Logger(subsystem: "com.gwlee.ImageAll", category: "RemoteIdempotencyStore")
    private let storageURL: URL
    private let ledgerReadable: Bool
    private var records: [RecordKey: StoredRecord]

    init(storageURL: URL) {
        self.storageURL = storageURL
        do {
            self.records = try Self.loadRecords(from: storageURL)
            self.ledgerReadable = true
        } catch {
            self.records = [:]
            self.ledgerReadable = false
            logger.error("Remote idempotency ledger could not be read; refusing to replace it")
        }
    }

    /// Confirm the operation ID on disk before invoking an async command. A retry
    /// during suspension sees the reservation; so does a new Host instance after
    /// an interrupted command or failed response write. Neither retries the action.
    /// This does not make the command and JSON receipt a single transaction.
    func performWithDurableReceipt<Response: Codable & Sendable>(
        operationID: UUID,
        key: MutationKey,
        mutate: @Sendable () async throws -> Response
    ) async throws -> (response: Response, replayed: Bool) {
        do {
            if let response: Response = try replay(operationID: operationID, key: key) {
                return (response, true)
            }
        } catch is DecodingError {
            throw DurableReceiptError.outcomeUnknown
        }

        let recordKey = RecordKey(operationID: operationID, kind: key.kind)
        let createdAtMs = Self.nowMs()
        var prepared = records
        prepared[recordKey] = StoredRecord(
            operationID: operationID, key: key, responseData: Data(), createdAtMs: createdAtMs
        )
        do {
            try persist(prepared)
        } catch {
            logger.error("Remote idempotency reservation could not be saved")
            throw DurableReceiptError.unavailable
        }
        records = prepared

        do {
            let response = try await mutate()
            // Other operation IDs can complete while this command is suspended.
            var committed = records
            committed[recordKey] = StoredRecord(
                operationID: operationID, key: key,
                responseData: try JSONEncoder().encode(response), createdAtMs: createdAtMs
            )
            try persist(committed)
            records = committed
            return (response, false)
        } catch {
            // Throwing does not prove the command had no effect. Keep the saved
            // reservation and ask the caller to reconcile rather than replay.
            logger.error("Remote operation result could not be confirmed")
            throw DurableReceiptError.outcomeUnknown
        }
    }

    /// Executes `mutate` unless `operationID` already has a recorded response for an equal
    /// `key`, in which case that response is decoded and replayed. Throws `.conflict` if
    /// `operationID` was previously used with a *different* `key`.
    func perform<Response: Codable>(
        operationID: UUID,
        key: MutationKey,
        mutate: @Sendable () throws -> Response
    ) throws -> (response: Response, replayed: Bool) {
        if let response: Response = try replay(operationID: operationID, key: key) {
            return (response, true)
        }
        let recordKey = RecordKey(operationID: operationID, kind: key.kind)
        let response = try mutate()
        let data = try JSONEncoder().encode(response)
        records[recordKey] = StoredRecord(
            operationID: operationID,
            key: key,
            responseData: data,
            createdAtMs: Self.nowMs()
        )
        save()
        return (response, false)
    }

    /// Reads an already-recorded response without reserving a new operation. This is used
    /// by asynchronous commands that can only be persisted after the command port accepts
    /// the work. A mismatched payload remains a conflict.
    func replay<Response: Codable>(
        operationID: UUID,
        key: MutationKey,
        as _: Response.Type = Response.self
    ) throws -> Response? {
        guard ledgerReadable else { throw DurableReceiptError.unavailable }
        let recordKey = RecordKey(operationID: operationID, kind: key.kind)
        guard let existing = records[recordKey] else { return nil }
        guard existing.key == key else {
            throw IdempotencyError.conflict
        }
        guard !existing.responseData.isEmpty else { throw DurableReceiptError.outcomeUnknown }
        return try JSONDecoder().decode(Response.self, from: existing.responseData)
    }

    /// Records the response after an asynchronous command has been accepted. Re-recording
    /// the same key is harmless; using the operation ID with a different payload conflicts.
    func record<Response: Codable>(
        operationID: UUID,
        key: MutationKey,
        response: Response
    ) throws {
        guard ledgerReadable else { throw DurableReceiptError.unavailable }
        let recordKey = RecordKey(operationID: operationID, kind: key.kind)
        if let existing = records[recordKey] {
            guard existing.key == key else {
                throw IdempotencyError.conflict
            }
            guard !existing.responseData.isEmpty else { throw DurableReceiptError.outcomeUnknown }
            return
        }
        let data = try JSONEncoder().encode(response)
        records[recordKey] = StoredRecord(
            operationID: operationID,
            key: key,
            responseData: data,
            createdAtMs: Self.nowMs()
        )
        save()
    }

    /// Test/inspection hook: number of confirmed receipts, not reservations.
    func recordedOperationCount() -> Int { records.values.filter { !$0.responseData.isEmpty }.count }

    private static func loadRecords(from storageURL: URL) throws -> [RecordKey: StoredRecord] {
        let data: Data
        do {
            data = try Data(contentsOf: storageURL)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return [:]
        }
        let state = try JSONDecoder().decode(PersistedState.self, from: data)
        var decoded: [RecordKey: StoredRecord] = [:]
        for record in state.records {
            let key = RecordKey(operationID: record.operationID, kind: record.key.kind)
            guard decoded.updateValue(record, forKey: key) == nil else {
                throw DurableReceiptError.unavailable
            }
        }
        return decoded
    }

    private func save() {
        do {
            try persist(records)
        } catch {
            logger.error("Remote idempotency state save failed")
        }
    }

    private func persist(_ records: [RecordKey: StoredRecord]) throws {
        let state = PersistedState(records: Array(records.values))
        try FileManager.default.createDirectory(
            at: storageURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let data = try JSONEncoder().encode(state)
        try data.write(to: storageURL, options: .atomic)
    }

    private static func nowMs() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1000).rounded())
    }
}
