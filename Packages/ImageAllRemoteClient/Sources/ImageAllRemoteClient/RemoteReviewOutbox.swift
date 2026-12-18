import Foundation
import ImageAllRemoteProtocol

/// Contains only scoped decision intents, never credentials or media.
public struct RemoteReviewOutbox: Sendable {
    let directory: URL
    public init(directory: URL) { self.directory = directory }

    private func file(host: UUID, device: UUID) -> URL {
        directory.appendingPathComponent("\(host.uuidString)-\(device.uuidString).json")
    }

    public func load(host: UUID, device: UUID) throws -> [RemotePendingReview] {
        let url = file(host: host, device: device)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let edits = try JSONDecoder().decode([RemotePendingReview].self, from: Data(contentsOf: url))
        guard edits.allSatisfy({ $0.hostID == host && $0.deviceID == device && $0.revision > 0 && $0.action != .clear })
        else { throw CocoaError(.fileReadCorruptFile) }
        return edits
    }

    public func save(_ edits: [RemotePendingReview], host: UUID, device: UUID) throws {
        guard edits.count <= 1000, edits.allSatisfy({ $0.hostID == host && $0.deviceID == device && $0.revision > 0 && $0.action != .clear })
        else { throw CocoaError(.fileWriteUnknown) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(edits).write(to: file(host: host, device: device), options: .atomic)
    }
}
