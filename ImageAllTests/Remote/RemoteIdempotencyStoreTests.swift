import Foundation
import XCTest
@testable import ImageAll

final class RemoteIdempotencyStoreTests: XCTestCase {
    private func tempStorageURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoteIdempotencyStoreTests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("idempotency.json")
    }

    private func makeKey(tagID: UUID, assetIDs: [UUID], action: String = "accept") -> RemoteIdempotencyStore.MutationKey {
        RemoteIdempotencyStore.MutationKey(kind: "tagDecision", tagID: tagID, assetIDs: assetIDs, action: action)
    }

    func testReplaysResponseForSameOperationIDAndKey() async throws {
        let store = RemoteIdempotencyStore(storageURL: tempStorageURL())
        let tagID = UUID()
        let assetID = UUID()
        let operationID = UUID()
        nonisolated(unsafe) var mutateCallCount = 0

        let first = try await store.perform(operationID: operationID, key: makeKey(tagID: tagID, assetIDs: [assetID])) {
            mutateCallCount += 1
            return 1
        }
        let second = try await store.perform(operationID: operationID, key: makeKey(tagID: tagID, assetIDs: [assetID])) {
            mutateCallCount += 1
            return 1
        }

        XCTAssertEqual(first.response, 1)
        XCTAssertFalse(first.replayed)
        XCTAssertEqual(second.response, 1)
        XCTAssertTrue(second.replayed)
        XCTAssertEqual(mutateCallCount, 1)
    }

    func testConflictWhenSameOperationIDUsedForDifferentMutation() async throws {
        let store = RemoteIdempotencyStore(storageURL: tempStorageURL())
        let tagID = UUID()
        let operationID = UUID()

        _ = try await store.perform(operationID: operationID, key: makeKey(tagID: tagID, assetIDs: [UUID()])) { 1 }

        do {
            _ = try await store.perform(operationID: operationID, key: makeKey(tagID: tagID, assetIDs: [UUID()])) { 1 }
            XCTFail("expected conflict")
        } catch let error as RemoteIdempotencyStore.IdempotencyError {
            XCTAssertEqual(error, .conflict)
        }
    }

    func testMutationKeyNormalizesUnorderedAssetIDs() {
        let tagID = UUID()
        let assetA = UUID()
        let assetB = UUID()
        let keyOne = makeKey(tagID: tagID, assetIDs: [assetA, assetB])
        let keyTwo = makeKey(tagID: tagID, assetIDs: [assetB, assetA])
        XCTAssertEqual(keyOne, keyTwo)
    }

    func testTagDecisionAndReviewDecisionWithSameOperationIDDoNotCollide() async throws {
        let store = RemoteIdempotencyStore(storageURL: tempStorageURL())
        let tagID = UUID()
        let assetID = UUID()
        let operationID = UUID()

        let tagKey = RemoteIdempotencyStore.MutationKey(kind: "tagDecision", tagID: tagID, assetIDs: [assetID], action: "accept")
        let reviewKey = RemoteIdempotencyStore.MutationKey(kind: "reviewDecision", tagID: tagID, assetIDs: [assetID], action: "accept")

        let tagResult = try await store.perform(operationID: operationID, key: tagKey) { 1 }
        let reviewResult = try await store.perform(operationID: operationID, key: reviewKey) { 2 }

        XCTAssertFalse(tagResult.replayed)
        XCTAssertFalse(reviewResult.replayed)
        XCTAssertEqual(reviewResult.response, 2)
    }

    func testDurableReceiptDoesNotEnterCommandWhenLedgerCannotBeWritten() async throws {
        let storage = tempStorageURL()
        let directory = storage.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = RemoteIdempotencyStore(storageURL: storage)
        // Obstruct the first atomic write after the store has read an absent ledger.
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        let key = makeKey(tagID: UUID(), assetIDs: [UUID()])
        do {
            let _: (response: Int, replayed: Bool) = try await store.performWithDurableReceipt(
                operationID: UUID(), key: key
            ) {
                XCTFail("command entered before durable reservation")
                return 1
            }
            XCTFail("expected reservation failure")
        } catch let error as RemoteIdempotencyStore.DurableReceiptError {
            XCTAssertEqual(error, .unavailable)
        }
    }

    func testDamagedLedgerRemainsUntouchedAndRefusesDurableCommand() async throws {
        let storage = tempStorageURL()
        let directory = storage.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let damaged = Data("not a ledger".utf8)
        try damaged.write(to: storage)
        let store = RemoteIdempotencyStore(storageURL: storage)
        let key = makeKey(tagID: UUID(), assetIDs: [UUID()])
        do {
            let _: (response: Int, replayed: Bool) = try await store.performWithDurableReceipt(
                operationID: UUID(), key: key
            ) {
                XCTFail("unreadable ledger did not stop the command")
                return 1
            }
            XCTFail("expected reservation failure")
        } catch let error as RemoteIdempotencyStore.DurableReceiptError {
            XCTAssertEqual(error, .unavailable)
        }
        XCTAssertEqual(try Data(contentsOf: storage), damaged)
    }

    func testDurableReceiptRejectsConcurrentReplayBeforeCommandReturns() async throws {
        let storage = tempStorageURL()
        defer { try? FileManager.default.removeItem(at: storage.deletingLastPathComponent()) }
        let store = RemoteIdempotencyStore(storageURL: storage)
        let key = makeKey(tagID: UUID(), assetIDs: [UUID()])
        let operationID = UUID()
        let (entered, enteredSignal) = AsyncStream<Void>.makeStream()
        let (finish, finishSignal) = AsyncStream<Void>.makeStream()
        defer { finishSignal.finish() }
        let first = Task {
            defer { enteredSignal.finish() }
            return try await store.performWithDurableReceipt(operationID: operationID, key: key) {
                enteredSignal.yield(())
                for await _ in finish { break }
                return 7
            }
        }
        var stream = entered.makeAsyncIterator()
        guard await stream.next() != nil else {
            _ = try await first.value
            XCTFail("first command did not enter")
            return
        }

        do {
            _ = try await store.performWithDurableReceipt(operationID: operationID, key: key) {
                XCTFail("concurrent retry entered the command")
                return 999
            }
            XCTFail("in-flight reservation returned a confirmed receipt")
        } catch let error as RemoteIdempotencyStore.DurableReceiptError {
            XCTAssertEqual(error, .outcomeUnknown)
        }
        finishSignal.finish()
        let confirmed = try await first.value
        XCTAssertEqual(confirmed.response, 7)
        XCTAssertFalse(confirmed.replayed)

        let reopened = RemoteIdempotencyStore(storageURL: storage)
        let replay = try await reopened.performWithDurableReceipt(operationID: operationID, key: key) {
            XCTFail("confirmed replay entered the command")
            return 999
        }
        XCTAssertEqual(replay.response, 7)
        XCTAssertTrue(replay.replayed)
    }

    func testPersistsOperationsAcrossStoreInstances() async throws {
        let storageURL = tempStorageURL()
        let tagID = UUID()
        let assetID = UUID()
        let operationID = UUID()

        let firstStore = RemoteIdempotencyStore(storageURL: storageURL)
        _ = try await firstStore.perform(operationID: operationID, key: makeKey(tagID: tagID, assetIDs: [assetID])) { 7 }

        // Simulates a Mac Host process restart: a fresh store instance reloads persisted operations.
        let secondStore = RemoteIdempotencyStore(storageURL: storageURL)
        nonisolated(unsafe) var mutateCalledAgain = false
        let replayed = try await secondStore.perform(operationID: operationID, key: makeKey(tagID: tagID, assetIDs: [assetID])) {
            mutateCalledAgain = true
            return 999
        }

        XCTAssertTrue(replayed.replayed)
        XCTAssertEqual(replayed.response, 7)
        XCTAssertFalse(mutateCalledAgain)
    }
}
