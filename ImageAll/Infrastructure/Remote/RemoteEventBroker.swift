import Foundation
import GRDB
import os
import ImageAllRemoteProtocol

/// Fan-out hub for `RemoteEvent`s to any number of live WebSocket connections. Kept
/// independent of `RemoteHTTPServer`'s connection plumbing so the transport layer only
/// needs to subscribe/unsubscribe and forward whatever the broker publishes.
actor RemoteEventBroker {
    typealias SubscriberID = UUID
    typealias Emit = @Sendable (RemoteEvent) -> Void

    private var subscribers: [SubscriberID: Emit] = [:]
    private var pingTask: Task<Void, Never>?

    private let database: CatalogDatabase?
    private var tagObservation: AnyDatabaseCancellable?
    private var pendingTagEvent: Task<Void, Never>?

    init(database: CatalogDatabase? = nil) {
        self.database = database
    }

    // Native edits and undo bypass the HTTP routes. A region observation fires
    // only after commit, and the writer never waits on a network operation.
    private func observeTagsIfNeeded() {
        guard tagObservation == nil, let database else { return }
        let changes = DatabaseRegionObservation(
            tracking: Table("asset_tag_decision"), Table("tag"), Table("tag_group")
        )
        tagObservation = changes.start(in: database.pool) { error in
            Logger(subsystem: "com.gwlee.ImageAll", category: "RemoteEvents")
                .error("Cannot observe catalog tags: \(error.localizedDescription, privacy: .private)")
        } onChange: { [weak self] _ in
            Task { await self?.scheduleTagEvent() }
        }
    }

    private func scheduleTagEvent() {
        guard !subscribers.isEmpty, pendingTagEvent == nil else { return }
        pendingTagEvent = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            await self?.publishTagEvent()
        }
    }

    private func publishTagEvent() {
        guard !Task.isCancelled else { return }
        pendingTagEvent = nil
        publish(kind: .tagsChanged)
    }

    /// Registers a subscriber and returns a token to later `unsubscribe`. `emit` may be
    /// called concurrently from the broker's actor context for each published event.
    func subscribe(_ emit: @escaping Emit) -> SubscriberID {
        let id = SubscriberID()
        subscribers[id] = emit
        observeTagsIfNeeded()
        return id
    }

    func unsubscribe(_ id: SubscriberID) {
        subscribers.removeValue(forKey: id)
        if subscribers.isEmpty {
            tagObservation = nil
            pendingTagEvent?.cancel()
            pendingTagEvent = nil
        }
    }

    var subscriberCount: Int { subscribers.count }

    func publish(_ event: RemoteEvent) {
        for emit in subscribers.values {
            emit(event)
        }
    }

    /// Convenience for callers that only have the pieces of an event, not a full DTO.
    func publish(
        kind: RemoteEventKind,
        sourceID: UUID? = nil,
        tagID: UUID? = nil,
        jobID: UUID? = nil
    ) {
        publish(
            RemoteEvent(
                kind: kind,
                emittedAtMs: Self.nowMs(),
                sourceID: sourceID,
                tagID: tagID,
                jobID: jobID
            )
        )
    }

    /// Starts a repeating `ping` broadcast so idle WebSocket connections (and any
    /// intermediate NAT/proxy) see periodic traffic. Safe to call repeatedly; restarts
    /// the loop with the latest interval.
    func startPingLoop(interval: Duration = .seconds(20)) {
        stopPingLoop()
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { return }
                await self?.publishPing()
            }
        }
    }

    func stopPingLoop() {
        pingTask?.cancel()
        pingTask = nil
    }

    private func publishPing() {
        publish(kind: .ping)
    }

    private static func nowMs() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1000).rounded())
    }
}
