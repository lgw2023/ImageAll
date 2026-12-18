import CryptoKit
import Darwin
import Foundation
import ImageAllRemoteProtocol

public struct RemoteHostEndpoint: Sendable, Equatable {
    public var baseURL: URL
    public var accessToken: String

    public init(baseURL: URL, accessToken: String) {
        self.baseURL = baseURL
        self.accessToken = accessToken
    }

    public init(
        host: String,
        port: Int,
        accessToken: String,
        usesTLS: Bool = false
    ) throws {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedHost: String = {
            if trimmed.contains(":"), !trimmed.hasPrefix("[") {
                return "[\(trimmed)]"
            }
            return trimmed
        }()
        let scheme = usesTLS ? "https" : "http"
        guard var components = URLComponents(string: "\(scheme)://\(normalizedHost)") else {
            throw RemoteAPIError(code: .badRequest, message: "invalid host")
        }
        components.port = port
        guard let url = components.url else {
            throw RemoteAPIError(code: .badRequest, message: "invalid host URL")
        }
        self.baseURL = url
        self.accessToken = accessToken
    }

    public init(publicHTTPSBaseURL: String, accessToken: String) throws {
        guard let normalized = RemotePublicEndpoint.normalizedHTTPSBaseURL(
            publicHTTPSBaseURL
        ),
            let url = URL(string: normalized)
        else {
            throw RemoteAPIError(code: .badRequest, message: "invalid public host URL")
        }
        self.baseURL = url
        self.accessToken = accessToken
    }

    public var usesTLS: Bool {
        baseURL.scheme?.lowercased() == "https"
    }
}

public protocol RemoteHTTPTransporting: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
    func data(for request: URLRequest, maximumBytes: Int) async throws -> (Data, URLResponse)
}

public extension RemoteHTTPTransporting {
    func data(for request: URLRequest, maximumBytes: Int) async throws -> (Data, URLResponse) {
        let result = try await data(for: request)
        guard result.0.count <= maximumBytes else { throw RemoteVideoError.responseTooLarge }
        return result
    }
}

public struct URLSessionRemoteHTTPTransport: RemoteHTTPTransporting {
    private let session: URLSession

    public init() {
        session = URLSession(
            configuration: .ephemeral,
            delegate: RemoteNoRedirectDelegate(), delegateQueue: nil
        )
    }

    public init(session: URLSession) {
        self.session = session
    }

    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request)
    }

    public func data(for request: URLRequest, maximumBytes: Int) async throws -> (Data, URLResponse) {
        let (stream, response) = try await session.bytes(for: request)
        defer { stream.task.cancel() }
        // Error JSON is needed to distinguish recoverable media states. Read it
        // through the same hard byte budget instead of discarding every non-2xx body.
        guard response.expectedContentLength <= maximumBytes else { throw RemoteVideoError.responseTooLarge }
        var data = Data()
        data.reserveCapacity(maximumBytes)
        for try await byte in stream {
            try Task.checkCancellation()
            guard data.count < maximumBytes else { throw RemoteVideoError.responseTooLarge }
            data.append(byte)
        }
        return (data, response)
    }
}

private final class RemoteNoRedirectDelegate: NSObject, URLSessionTaskDelegate,
    @unchecked Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

public struct RemoteLibraryClient: Sendable {
    private let endpoint: RemoteHostEndpoint
    private let transport: any RemoteHTTPTransporting
    private let decoder: JSONDecoder
    private let encoder: JSONEncoder
    private let sendAuthorization: Bool

    public init(
        endpoint: RemoteHostEndpoint,
        transport: any RemoteHTTPTransporting = URLSessionRemoteHTTPTransport(),
        sendAuthorization: Bool = true
    ) {
        self.endpoint = endpoint
        self.transport = transport
        self.decoder = JSONDecoder()
        self.encoder = JSONEncoder()
        self.sendAuthorization = sendAuthorization
    }

    /// Keep the pinned transport, but obtain credentials for each request and
    /// recover bounded transient failures without restarting the whole export.
    public func recoveringMigrationRequests(
        beforeAttempt: @escaping @Sendable () async throws -> Void,
        accessToken: @escaping @Sendable (String?) async throws -> String,
        onRetry: @escaping @Sendable (Int) async -> Void = { _ in }
    ) -> Self {
        Self(endpoint: endpoint, transport: RemoteMigrationRecoveryTransport(
            base: transport, beforeAttempt: beforeAttempt, accessToken: accessToken,
            onRetry: onRetry, sleep: { try await Task.sleep(for: $0) }), sendAuthorization: sendAuthorization)
    }

    public static func pinned(
        host: String,
        port: Int,
        accessToken: String,
        certificateFingerprintSHA256: String,
        sendAuthorization: Bool = true
    ) throws -> RemoteLibraryClient {
        let endpoint = try RemoteHostEndpoint(
            host: host,
            port: port,
            accessToken: accessToken,
            usesTLS: true
        )
        let session = RemotePinnedURLSessionFactory.makeSession(
            certificateFingerprintSHA256: certificateFingerprintSHA256
        )
        return RemoteLibraryClient(
            endpoint: endpoint,
            transport: URLSessionRemoteHTTPTransport(session: session),
            sendAuthorization: sendAuthorization
        )
    }

    public func fetchCapabilities() async throws -> RemoteCapabilities {
        try await getJSON(path: RemoteHTTPPaths.capabilities)
    }

    public func beginMigrationTransfer(
        migrationID: UUID, sourceInstallID: UUID? = nil
    ) async throws -> ImageAllMigrationTransferProgress {
        guard let sourceInstallID else {
            return try await postJSON(path: RemoteHTTPPaths.migrationTransfer(migrationID), body: Data())
        }
        var request = try makeRequest(path: RemoteHTTPPaths.migrationTransfer(migrationID), method: "POST")
        request.httpBody = Data()
        request.setValue(sourceInstallID.uuidString, forHTTPHeaderField: "X-ImageAll-Source-Install-ID")
        let (data, response) = try await transport.data(for: request)
        try Self.validate(response: response, data: data)
        let progress = try decoder.decode(ImageAllMigrationTransferProgress.self, from: data)
        guard progress.migrationID == migrationID, progress.sourceInstallID == sourceInstallID else {
            throw RemoteAPIError(code: .conflict, message: "Mac 未确认来源安装身份，请更新 Mac 并先同步目录与整理信息。")
        }
        return progress
    }

    public func migrationTransferProgress(
        migrationID: UUID
    ) async throws -> ImageAllMigrationTransferProgress {
        try await getJSON(path: RemoteHTTPPaths.migrationTransfer(migrationID))
    }

    /// Read-only; no transfer begin, sealing, import or publication side effects.
    public func importTaskStatus(_ query: RemoteImportTaskQuery) async throws -> RemoteImportTaskStatus {
        var request = try makeRequest(
            path: RemoteHTTPPaths.migrationTransfer(query.migrationID) + "/import-status", method: "GET")
        request.setValue(query.taskID.uuidString, forHTTPHeaderField: "X-ImageAll-Task-ID")
        request.setValue(query.sourceInstallID.uuidString, forHTTPHeaderField: "X-ImageAll-Source-Install-ID")
        request.setValue(query.sourceEpoch.uuidString, forHTTPHeaderField: "X-ImageAll-Source-Epoch")
        request.setValue(query.manifestSHA256, forHTTPHeaderField: "X-ImageAll-Manifest-SHA256")
        let (data, response) = try await transport.data(for: request)
        try Self.validate(response: response, data: data)
        let value = try decoder.decode(RemoteImportTaskStatus.self, from: data)
        guard value.query == query,
              value.phase != .browsable || (value.sourceID != nil && (value.itemCount ?? -1) >= 0) else {
            throw RemoteAPIError(code: .conflict, message: "Mac 导入状态与原任务不一致")
        }
        return value
    }

    public func exportCleanupReceipt(_ query: RemoteImportTaskQuery, nonce: UUID, hostID: UUID, deviceID: UUID) async throws -> RemoteExportCleanupReceipt {
        var request = try makeRequest(
            path: RemoteHTTPPaths.migrationTransfer(query.migrationID) + "/export-cleanup-receipt", method: "GET")
        request.setValue(query.taskID.uuidString, forHTTPHeaderField: "X-ImageAll-Task-ID")
        request.setValue(query.sourceInstallID.uuidString, forHTTPHeaderField: "X-ImageAll-Source-Install-ID")
        request.setValue(query.sourceEpoch.uuidString, forHTTPHeaderField: "X-ImageAll-Source-Epoch")
        request.setValue(query.manifestSHA256, forHTTPHeaderField: "X-ImageAll-Manifest-SHA256")
        request.setValue(nonce.uuidString, forHTTPHeaderField: "X-ImageAll-Cleanup-Nonce")
        request.timeoutInterval = RemotePhotoImportRequestBudget.maximumRequestSeconds
        let (data, response) = try await transport.data(for: request)
        try Self.validate(response: response, data: data)
        let value = try decoder.decode(RemoteExportCleanupReceipt.self, from: data)
        try value.validate(query: query, nonce: nonce, hostID: hostID, deviceID: deviceID)
        return value
    }

    public func automaticCleanup(_ query: RemoteImportTaskQuery, nonce: UUID, hostID: UUID, deviceID: UUID) async throws -> RemoteExportCleanupReceipt {
        var request = try makeRequest(
            path: RemoteHTTPPaths.migrationTransfer(query.migrationID) + "/automatic-cleanup", method: "POST")
        request.setValue(query.taskID.uuidString, forHTTPHeaderField: "X-ImageAll-Task-ID")
        request.setValue(query.sourceInstallID.uuidString, forHTTPHeaderField: "X-ImageAll-Source-Install-ID")
        request.setValue(query.sourceEpoch.uuidString, forHTTPHeaderField: "X-ImageAll-Source-Epoch")
        request.setValue(query.manifestSHA256, forHTTPHeaderField: "X-ImageAll-Manifest-SHA256")
        request.setValue(nonce.uuidString, forHTTPHeaderField: "X-ImageAll-Cleanup-Nonce")
        request.timeoutInterval = RemotePhotoImportRequestBudget.maximumRequestSeconds
        let (data, response) = try await transport.data(for: request)
        try Self.validate(response: response, data: data)
        let value = try decoder.decode(RemoteExportCleanupReceipt.self, from: data)
        try value.validate(query: query, nonce: nonce, hostID: hostID, deviceID: deviceID)
        return value
    }

    public func uploadMigrationChunk(
        migrationID: UUID, relativePath: String, offset: Int64, bytes: Data,
        fileProgressOnly: Bool = false,
        onUploadStarted: (@Sendable (TimeInterval) async -> Void)? = nil
    ) async throws -> ImageAllMigrationTransferProgress {
        guard !bytes.isEmpty,
              bytes.count <= ImageAllMigrationTransferStore.defaultMaximumChunkBytes else {
            throw RemoteAPIError(code: .badRequest, message: "invalid migration chunk size")
        }
        var request = try makeRequest(
            path: RemoteHTTPPaths.migrationTransferChunks(migrationID), method: "PUT"
        )
        request.timeoutInterval = 90
        if fileProgressOnly {
            // Old receivers ignore this opt-in and return their full progress.
            request.setValue("file", forHTTPHeaderField: "X-ImageAll-Progress-Scope")
        }
        request.setValue(relativePath, forHTTPHeaderField: "X-ImageAll-File")
        request.setValue(String(offset), forHTTPHeaderField: "X-ImageAll-Offset")
        request.setValue(
            Data(SHA256.hash(data: bytes)).map { String(format: "%02x", $0) }.joined(),
            forHTTPHeaderField: "X-ImageAll-SHA256"
        )
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.httpBody = bytes
        let startedAt = onUploadStarted.map { _ in ProcessInfo.processInfo.systemUptime }
        let (data, response) = try await transport.data(for: request)
        try Self.validate(response: response, data: data)
        let progress = try decoder.decode(ImageAllMigrationTransferProgress.self, from: data)
        if let startedAt { await onUploadStarted?(startedAt) }
        return progress
    }

    public func verifyMigrationResource(
        migrationID: UUID, deviceID: UUID,
        request: ImageAllMigrationResourceVerificationRequest
    ) async throws -> ImageAllMigrationResourceVerificationReceipt {
        let receipt: ImageAllMigrationResourceVerificationReceipt = try await postJSON(
            path: RemoteHTTPPaths.migrationTransferVerifyResource(migrationID),
            body: encoder.encode(request))
        guard receipt.custodyVersion == nil, receipt.migrationID == migrationID, receipt.deviceID == deviceID,
              receipt.resource.relativePath == request.relativePath,
              receipt.resource.byteCount == request.byteCount,
              receipt.resource.sha256 == request.sha256.lowercased() else {
            throw RemoteAPIError(code: .conflict, message: "resource verification receipt mismatch")
        }
        return receipt
    }

    public func acceptMigrationResource(migrationID: UUID, deviceID: UUID,
        request: ImageAllMigrationResourceVerificationRequest) async throws -> ImageAllMigrationResourceVerificationReceipt {
        let receipt: ImageAllMigrationResourceVerificationReceipt = try await postJSON(
            path: "/v1/migration-transfers/\(migrationID.uuidString.lowercased())/accept-resource", body: encoder.encode(request))
        guard receipt.migrationID == migrationID, receipt.deviceID == deviceID,
              receipt.resource.relativePath == request.relativePath, receipt.resource.byteCount == request.byteCount,
              receipt.resource.sha256 == request.sha256.lowercased(),
              receipt.custodyVersion == nil || receipt.custodyVersion == 1 else {
            throw RemoteAPIError(code: .conflict, message: "resource custody receipt mismatch")
        }
        return receipt
    }

    /// Fetch once per resumed export. Only matching local descriptors can use
    /// these authenticated durable receipts; never interpret this as completion.
    /// Older receivers fall back to the existing per-resource verification path.
    public func migrationResumeCheckpoint(
        migrationID: UUID, deviceID: UUID, sourceInstallID: UUID, allowDurableCustody: Bool = false
    ) async throws -> [String: ImageAllMigrationResourceVerificationReceipt] {
        let checkpoint: ImageAllMigrationResumeCheckpoint
        do {
            checkpoint = try await getJSON(path: RemoteHTTPPaths.migrationTransferResume(migrationID),
                queryItems: allowDurableCustody ? [.init(name: "custody", value: "1")] : [])
        } catch let error as RemoteAPIError where error.code == .notFound {
            return [:]
        }
        guard checkpoint.migrationID == migrationID, checkpoint.deviceID == deviceID,
              checkpoint.sourceInstallID == sourceInstallID else {
            throw RemoteAPIError(code: .conflict, message: "续传回执的 Mac 批次或来源身份不一致")
        }
        var receipts: [String: ImageAllMigrationResourceVerificationReceipt] = [:]
        for receipt in checkpoint.resources {
            let resource = receipt.resource
            let parts = resource.relativePath.split(separator: "/", omittingEmptySubsequences: false)
            let name = parts.last?.split(separator: ".", omittingEmptySubsequences: false) ?? []
            guard receipt.migrationID == migrationID, receipt.deviceID == deviceID,
                  receipt.custodyVersion == nil || (allowDurableCustody && receipt.custodyVersion == 1),
                  parts.count == 2, parts[0] == "resources", name.count == 2,
                  UUID(uuidString: String(name[0]))?.uuidString.lowercased() == String(name[0]),
                  (1...12).contains(name[1].count), name[1].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
                  resource.byteCount > 0, resource.sha256.count == 64,
                  resource.sha256.allSatisfy({ $0.isASCII && $0.isHexDigit && !$0.isUppercase }),
                  receipts.updateValue(receipt, forKey: resource.relativePath) == nil else {
                throw RemoteAPIError(code: .conflict, message: "续传回执不完整或包含重复资源")
            }
        }
        return receipts
    }

    public func sealMigrationTransfer(
        migrationID: UUID
    ) async throws -> ImageAllMigrationTransferSealReceipt {
        try await postJSON(
            path: RemoteHTTPPaths.migrationTransferSeal(migrationID), body: Data()
        )
    }

    /// Uploads one prepared resource, manifest, or fact sidecar without requiring
    /// a complete local archive. The receiver's offset supports retry after an
    /// interrupted upload. This is a durable byte-count acknowledgement only;
    /// callers must still seal and compare the complete archive before claiming
    /// verification. This method never deletes or modifies the source file.
    /// The optional first-chunk callback reports the upload start after its ACK.
    /// A fully committed file takes no new upload sample.
    @discardableResult
    public func uploadMigrationFile(
        at file: URL, migrationID: UUID, relativePath: String,
        byteCount: Int64, sha256: String, sourceInstallID: UUID? = nil,
        beforeChunk: @Sendable () async throws -> Void = {},
        onFirstChunkUploadStarted: (@Sendable (TimeInterval) async -> Void)? = nil,
        onCommittedBytes: @Sendable (Int64) async -> Void = { _ in }
    ) async throws -> ImageAllMigrationTransferProgress {
        guard byteCount > 0, sha256.count == 64,
              sha256.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            throw RemoteAPIError(code: .badRequest, message: "invalid migration file descriptor")
        }
        let handle = try Self.openMigrationFile(file)
        defer { try? handle.close() }
        guard try handle.seekToEnd() == UInt64(byteCount) else {
            throw RemoteAPIError(code: .conflict, message: "source file size changed")
        }
        try handle.seek(toOffset: 0)
        try Task.checkCancellation()
        try await beforeChunk()
        var progress = try await beginMigrationTransfer(migrationID: migrationID, sourceInstallID: sourceInstallID)
        let initialProgress = progress
        func committedOffset(_ value: ImageAllMigrationTransferProgress) throws -> Int64 {
            guard value.migrationID == migrationID,
                  value.maximumChunkBytes > 0,
                  value.maximumChunkBytes <= ImageAllMigrationTransferStore.defaultMaximumChunkBytes,
                  Set(value.files.map(\.relativePath)).count == value.files.count,
                  value.files.allSatisfy({ $0.committedBytes >= 0 }) else {
                throw RemoteAPIError(code: .conflict, message: "invalid receiver progress")
            }
            let committed = value.files.first { $0.relativePath == relativePath }?.committedBytes ?? 0
            guard committed <= byteCount else {
                throw RemoteAPIError(code: .conflict, message: "receiver offset exceeds source file")
            }
            return committed
        }
        let committed = try committedOffset(progress)
        var used: Int64 = 0
        guard progress.maximumSessionBytes > 0 else {
            throw RemoteAPIError(code: .conflict, message: "invalid receiver capacity")
        }
        for entry in progress.files {
            guard entry.committedBytes <= Int64.max - used else {
                throw RemoteAPIError(code: .conflict, message: "invalid receiver byte count")
            }
            used += entry.committedBytes
        }
        let remaining = byteCount - committed
        if remaining > 0, used > progress.maximumSessionBytes
            || remaining > progress.maximumSessionBytes - used {
            let limit = ByteCountFormatter.string(fromByteCount: progress.maximumSessionBytes, countStyle: .binary)
            throw RemoteAPIError(code: .badRequest,
                message: "当前文件超过此批次剩余接收额度（上限 \(limit)）；请在 Mac 调高每批接收上限后重试原批次。")
        }
        var offset: Int64 = 0
        var digest = SHA256()
        while offset < byteCount {
            try Task.checkCancellation()
            try await beforeChunk()
            // Read the skipped prefix too, so resumed sources are checked against
            // their expected whole-file digest. Keep memory bounded independently
            // of a host's advertised maximum.
            let boundary = offset < committed ? committed : byteCount
            let count = Int(min(Int64(min(progress.maximumChunkBytes, ImageAllMigrationTransferStore.defaultMaximumChunkBytes)), boundary - offset))
            guard let bytes = try Self.readMigrationBytes(handle, upToCount: count), bytes.count == count else {
                throw RemoteAPIError(code: .conflict, message: "source file changed during transfer")
            }
            digest.update(data: bytes)
            if offset >= committed {
                progress = try await uploadMigrationChunk(
                    migrationID: migrationID, relativePath: relativePath, offset: offset, bytes: bytes,
                    fileProgressOnly: true, onUploadStarted: offset == committed ? onFirstChunkUploadStarted : nil
                )
                guard try committedOffset(progress) == offset + Int64(bytes.count) else {
                    throw RemoteAPIError(code: .conflict, message: "receiver did not commit chunk")
                }
                await onCommittedBytes(Int64(bytes.count))
            }
            offset += Int64(bytes.count)
        }
        try Task.checkCancellation()
        try await beforeChunk()
        guard try Self.readMigrationBytes(handle, upToCount: 1)?.isEmpty != false,
              Self.migrationHex(digest.finalize()) == sha256.lowercased() else {
            throw RemoteAPIError(code: .conflict, message: "source file digest changed during transfer")
        }
        return progress.includingEarlierFiles(from: initialProgress)
    }

    private static func openMigrationFile(_ file: URL) throws -> FileHandle {
        guard file.isFileURL else {
            throw RemoteAPIError(code: .badRequest, message: "source must be a local file")
        }
        let descriptor = file.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) }
        guard descriptor >= 0 else {
            throw RemoteAPIError(code: .badRequest, message: "cannot open regular source file")
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(descriptor)
            throw RemoteAPIError(code: .badRequest, message: "source is not a regular file")
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    private static func migrationHex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Large resumed prefixes may be hashed without a suspending network call.
    /// Drain Foundation's autoreleased NSData per read; ARC alone does not bound
    /// those temporaries for the lifetime of the enclosing async task.
    private static func readMigrationBytes(_ handle: FileHandle, upToCount count: Int) throws -> Data? {
        try autoreleasepool { try handle.read(upToCount: count) }
    }

    private static func migrationFileDigest(at file: URL) throws -> (bytes: Int64, sha256: String) {
        let handle = try openMigrationFile(file)
        defer { try? handle.close() }
        var digest = SHA256()
        var count: Int64 = 0
        while let bytes = try readMigrationBytes(handle, upToCount: 64 * 1_024), !bytes.isEmpty {
            try Task.checkCancellation()
            digest.update(data: bytes)
            count += Int64(bytes.count)
        }
        return (count, migrationHex(digest.finalize()))
    }

    /// Read back a lost durable handoff ACK without Photos access or uploads.
    public func migrationHandoffReceipt(migrationID: UUID) async throws -> ImageAllMigrationTransferSealReceipt? {
        try await getJSON(path: "/v1/migration-transfers/\(migrationID.uuidString.lowercased())/handoff")
    }

    public func handoffMigrationTransfer(migrationID: UUID, manifestSHA256: String) async throws -> ImageAllMigrationTransferSealReceipt {
        let receipt: ImageAllMigrationTransferSealReceipt = try await postJSON(
            path: "/v1/migration-transfers/\(migrationID.uuidString.lowercased())/handoff",
            body: encoder.encode(ImageAllMigrationHandoffRequest(manifestSHA256: manifestSHA256)))
        guard receipt.hostProcessingVersion == 1, receipt.migrationID == migrationID,
              receipt.manifestSHA256 == manifestSHA256 else {
            throw RemoteAPIError(code: .conflict, message: "Mac 未确认接管任务，请更新 Mac 后重试。")
        }
        return receipt
    }

    /// Finalize a resource-first transfer. Only the manifest and fact sidecars
    /// need remain on the phone. The receiver independently validates the whole
    /// archive before the returned receipt is compared with this exact plan.
    public func finishPreparedMigration(
        at planningRoot: URL, header: ImageAllMigrationHeader, items: [ImageAllMigrationItem],
        handoffToMac: Bool = false,
        beforeChunk: @Sendable () async throws -> Void = {}
    ) async throws -> ImageAllMigrationTransferSealReceipt {
        try Task.checkCancellation()
        try await beforeChunk()
        if header.appleAlbumCatalog != nil {
            let capabilities = try await fetchCapabilities()
            guard (capabilities.migrationAlbumCatalogVersion ?? 0) >= 1 else {
                throw RemoteAPIError(code: .conflict, message: "请更新 Mac 后再提交用户相册目录。")
            }
        }
        _ = try ImageAllMigrationArchive.validatedAlbumCatalog(header)
        guard header.declaredItemCount == items.count else {
            throw RemoteAPIError(code: .badRequest, message: "migration plan count mismatch")
        }
        var totalBytes: Int64 = 0
        var resourceCount = 0
        for resource in items.flatMap(\.resources) {
            guard resource.status == .present, let size = resource.byteCount, size > 0,
                  size <= Int64.max - totalBytes else {
                throw RemoteAPIError(code: .badRequest, message: "migration plan is incomplete")
            }
            totalBytes += size
            resourceCount += 1
        }
        let facts = try ImageAllMigrationFacts.inspectPublished(
            at: planningRoot, sourceDeviceID: header.sourceDeviceID, sourceEpoch: header.sourceEpoch,
            scopeRevision: header.scopeRevision, inventoryWatermark: header.inventoryWatermark,
            minimumFactWatermark: items.map(\.factRevision).max() ?? 0,
            mediaIDs: Set(items.map(\.mediaID)))
        let manifest = planningRoot.appendingPathComponent(ImageAllMigrationArchive.manifestFilename)
        let manifestDigest = try Self.migrationFileDigest(at: manifest)
        guard try ImageAllMigrationStreamRecord.manifestSHA256(header: header, items: items)
                == manifestDigest.sha256 else {
            throw RemoteAPIError(code: .conflict, message: "manifest differs from captured plan")
        }
        var paths = [ImageAllMigrationArchive.manifestFilename]
        let factsDirectory = planningRoot.appendingPathComponent(ImageAllMigrationFacts.sidecarDirectoryName)
        if facts.latestURL != nil {
            paths += try FileManager.default.contentsOfDirectory(atPath: factsDirectory.path)
                .sorted().map { "\(ImageAllMigrationFacts.sidecarDirectoryName)/\($0)" }
        }
        for path in paths {
            let file = planningRoot.appendingPathComponent(path)
            let digest = try Self.migrationFileDigest(at: file)
            _ = try await uploadMigrationFile(at: file, migrationID: header.migrationID,
                relativePath: path, byteCount: digest.bytes, sha256: digest.sha256,
                sourceInstallID: header.sourceDeviceID, beforeChunk: beforeChunk)
        }
        try Task.checkCancellation()
        try await beforeChunk()
        let receipt = handoffToMac
            ? try await handoffMigrationTransfer(migrationID: header.migrationID, manifestSHA256: manifestDigest.sha256)
            : try await sealMigrationTransfer(migrationID: header.migrationID)
        guard receipt.migrationID == header.migrationID,
              receipt.manifestSHA256 == manifestDigest.sha256,
              receipt.itemCount == items.count, receipt.resourceCount == resourceCount,
              receipt.verifiedBytes == totalBytes, receipt.factsSHA256 == facts.sha256 else {
            throw RemoteAPIError(code: .conflict, message: "receiver archive differs from streaming plan")
        }
        return receipt
    }

    /// Sends a previously exported local package file by file. Resume always
    /// uses the receiver's committed offsets; the final receipt proves only
    /// verified staging on Mac, not catalog import or migration completion.
    public func uploadMigrationArchive(
        at archiveRoot: URL, pairedDeviceID: UUID? = nil,
        beforeChunk: @Sendable () async throws -> Void = {}
    ) async throws -> ImageAllMigrationTransferSealReceipt {
        try Task.checkCancellation()
        try await beforeChunk()
        let (header, firstVerification) = try ImageAllMigrationArchive.readVerifiedHeader(
            at: archiveRoot
        )
        guard firstVerification.isComplete else {
            throw RemoteAPIError(code: .badRequest, message: "archive has missing resources")
        }
        let capabilities = try await fetchCapabilities()
        if header.appleAlbumCatalog != nil, (capabilities.migrationAlbumCatalogVersion ?? 0) < 1 {
            throw RemoteAPIError(code: .conflict, message: "请更新 Mac 后再上传包含完整用户相册目录的归档。")
        }
        guard capabilities.capabilities.contains(.migrationTransfer) else {
            throw RemoteAPIError(code: .notFound, message: "host cannot receive migration archives")
        }
        let manager = FileManager.default
        var paths = [ImageAllMigrationArchive.manifestFilename]
        for directoryName in ["resources", ImageAllMigrationFacts.sidecarDirectoryName] {
            let directory = archiveRoot.appendingPathComponent(directoryName, isDirectory: true)
            if manager.fileExists(atPath: directory.path) {
                paths += try manager.contentsOfDirectory(atPath: directory.path)
                    .sorted().map { "\(directoryName)/\($0)" }
            }
        }
        for path in paths {
            let file = archiveRoot.appendingPathComponent(path)
            let digest = try Self.migrationFileDigest(at: file)
            _ = try await uploadMigrationFile(
                at: file, migrationID: header.migrationID, relativePath: path,
                byteCount: digest.bytes, sha256: digest.sha256, sourceInstallID: header.sourceDeviceID,
                beforeChunk: beforeChunk
            )
            if path.hasPrefix("resources/"), let pairedDeviceID,
               capabilities.capabilities.contains(.migrationResourceVerification) {
                try Task.checkCancellation()
                try await beforeChunk()
                _ = try await verifyMigrationResource(
                    migrationID: header.migrationID, deviceID: pairedDeviceID,
                    request: .init(relativePath: path, byteCount: digest.bytes, sha256: digest.sha256))
            }
        }
        guard try ImageAllMigrationArchive.verify(at: archiveRoot) == firstVerification else {
            throw RemoteAPIError(code: .conflict, message: "archive changed during transfer")
        }
        try Task.checkCancellation()
        try await beforeChunk()
        let receipt = try await sealMigrationTransfer(migrationID: header.migrationID)
        guard receipt.migrationID == header.migrationID,
              receipt.manifestSHA256 == firstVerification.manifestSHA256,
              receipt.itemCount == firstVerification.itemCount,
              receipt.resourceCount == firstVerification.resourceCount,
              receipt.verifiedBytes == firstVerification.verifiedBytes,
              receipt.factsSHA256 == firstVerification.factsSHA256 else {
            throw RemoteAPIError(code: .conflict, message: "receiver archive differs from source")
        }
        return receipt
    }

    public func fetchPhoneCleanupRecheck() async throws -> RemotePhoneCleanupInbox {
        let inbox: RemotePhoneCleanupInbox = try await getJSON(path: RemoteHTTPPaths.phoneCleanupRecheck)
        guard inbox.request.map({ $0.isValid && $0.hostID == inbox.hostID && $0.deviceID == inbox.deviceID }) ?? true,
              inbox.sourceReport.map({ $0.isValid && $0.request == inbox.request }) ?? true else {
            throw RemoteAPIError(code: .badRequest, message: "invalid cleanup recheck response")
        }
        return inbox
    }

    public func submitPhoneSourceRetirement(_ report: RemotePhoneSourceRetirement) async throws -> RemotePhoneSourceRetirementReceipt {
        guard report.isValid else { throw RemoteAPIError(code: .badRequest, message: "invalid source retirement") }
        let receipt: RemotePhoneSourceRetirementReceipt = try await postJSON(path: RemoteHTTPPaths.phoneSourceRetirement,
            body: encoder.encode(report))
        guard receipt.report == report, receipt.receivedAtMs >= 0 else {
            throw RemoteAPIError(code: .conflict, message: "source retirement receipt mismatch")
        }
        return receipt
    }

    public func startPhoneCopyAudit(_ request: RemotePhoneCopyAuditRequest) async throws -> RemotePhoneCopyAudit {
        guard request.sourceReport.isValid else { throw RemoteAPIError(code: .badRequest, message: "invalid copy audit request") }
        let result: RemotePhoneCopyAudit = try await postJSON(path: RemoteHTTPPaths.phoneCleanupCopyAudit,
            body: encoder.encode(request))
        guard result.isValid, result.request == request else {
            throw RemoteAPIError(code: .conflict, message: "copy audit response mismatch")
        }
        return result
    }

    public func fetchPhoneCopyAudit(_ request: RemotePhoneCopyAuditRequest) async throws -> RemotePhoneCopyAudit {
        let result: RemotePhoneCopyAudit = try await getJSON(path: RemoteHTTPPaths.phoneCleanupCopyAudit,
            queryItems: [.init(name: "id", value: request.id.uuidString)])
        guard result.isValid, result.request == request else {
            throw RemoteAPIError(code: .conflict, message: "copy audit response mismatch")
        }
        return result
    }

    public func submitPhoneCleanupSourceReport(_ report: RemotePhoneCleanupSourceReport) async throws -> RemotePhoneCleanupSourceReport {
        guard report.isValid else { throw RemoteAPIError(code: .badRequest, message: "invalid source report") }
        let receipt: RemotePhoneCleanupSourceReport = try await postJSON(
            path: RemoteHTTPPaths.phoneCleanupSourceReport, body: encoder.encode(report))
        guard receipt == report else { throw RemoteAPIError(code: .conflict, message: "source report receipt mismatch") }
        return receipt
    }

    public func submitLocalLibraryPreview(_ preview: RemoteLocalLibraryPreview) async throws {
        let accepted: UUID = try await postJSON(path: RemoteHTTPPaths.localLibraryPreview, body: encoder.encode(preview))
        guard accepted == preview.assetID else {
            throw RemoteAPIError(code: .conflict, message: "预览回执与当前项目不一致")
        }
    }

    public func submitLocalLibrarySnapshot(
        _ request: RemoteLocalLibrarySnapshotRequest
    ) async throws -> RemoteLocalLibrarySnapshotReceipt {
        try await postJSON(
            path: RemoteHTTPPaths.localLibrarySnapshot,
            body: encoder.encode(request)
        )
    }

    public func submitLocalLibrarySnapshotInChunks(
        _ request: RemoteLocalLibrarySnapshotRequest, deviceID: UUID,
        beforeChunk: @Sendable () async throws -> Void = {}
    ) async throws -> RemoteLocalLibrarySnapshotReceipt {
        let canonical = JSONEncoder()
        canonical.outputFormatting = [.sortedKeys]
        let bytes = try canonical.encode(request)
        guard bytes.count <= RemoteLocalLibrarySnapshotChunk.maximumSnapshotBytes else {
            throw RemoteAPIError(code: .badRequest, message: "snapshot exceeds negotiated transfer capacity")
        }
        let lookup = try RemoteLocalLibrarySnapshotReceiptLookup(request: request)
        var offset = 0
        while offset < bytes.count {
            try Task.checkCancellation()
            try await beforeChunk()
            let end = min(offset + RemoteLocalLibrarySnapshotChunk.maximumChunkBytes, bytes.count)
            let chunk = RemoteLocalLibrarySnapshotChunk(snapshot: lookup, totalBytes: bytes.count,
                                                        offset: offset, bytes: bytes.subdata(in: offset..<end))
            let progress: RemoteLocalLibrarySnapshotChunkReceipt = try await postJSON(
                path: RemoteHTTPPaths.localLibrarySnapshotChunk, body: encoder.encode(chunk)
            )
            guard progress.hostID == request.hostID, progress.deviceID == deviceID,
                  progress.requestSHA256 == lookup.requestSHA256,
                  progress.receivedBytes >= end, progress.receivedBytes <= bytes.count,
                  progress.receivedBytes == bytes.count
                    || progress.receivedBytes % RemoteLocalLibrarySnapshotChunk.maximumChunkBytes == 0 else {
                throw RemoteAPIError(code: .conflict, message: "snapshot chunk receipt mismatch")
            }
            if let receipt = progress.snapshotReceipt {
                guard progress.receivedBytes == bytes.count, receipt.hostID == request.hostID,
                      receipt.deviceID == deviceID, receipt.sourceEpoch == request.sourceEpoch,
                      receipt.snapshotSequence == request.snapshotSequence else {
                    throw RemoteAPIError(code: .conflict, message: "snapshot commit receipt mismatch")
                }
                return receipt
            }
            guard progress.receivedBytes < bytes.count else {
                throw RemoteAPIError(code: .conflict, message: "snapshot complete without commit receipt")
            }
            offset = progress.receivedBytes
        }
        throw RemoteAPIError(code: .internalError, message: "snapshot transfer incomplete")
    }

    public func lookupLocalLibrarySnapshotReceipt(
        _ lookup: RemoteLocalLibrarySnapshotReceiptLookup
    ) async throws -> RemoteLocalLibrarySnapshotReceiptLookupResult {
        try await postJSON(
            path: RemoteHTTPPaths.localLibrarySnapshotReceipt,
            body: encoder.encode(lookup)
        )
    }

    public func submitLocalLibraryTagDecision(
        _ request: RemoteLocalLibraryTagDecisionRequest
    ) async throws -> RemoteLocalLibraryTagDecisionReceipt {
        try await postJSON(
            path: RemoteHTTPPaths.localLibraryTagDecision,
            body: encoder.encode(request)
        )
    }

    public func submitLocalLibraryCollectionMembership(
        _ request: RemoteLocalLibraryCollectionMembershipRequest
    ) async throws -> RemoteLocalLibraryCollectionMembershipReceipt {
        try await postJSON(
            path: RemoteHTTPPaths.localLibraryCollectionMembership,
            body: encoder.encode(request)
        )
    }

    public func renameLocalLibraryCollection(
        _ request: RemoteLocalCollectionRenameRequest
    ) async throws -> RemoteLocalCollectionRenameReceipt {
        try await postJSON(path: RemoteHTTPPaths.localLibraryCollectionRename, body: encoder.encode(request))
    }

    public func submitLocalLibraryFavoriteTarget(
        _ request: RemoteLocalLibraryFavoriteTargetRequest
    ) async throws -> RemoteLocalLibraryFavoriteTargetReceipt {
        try await postJSON(
            path: RemoteHTTPPaths.localLibraryFavoriteTarget,
            body: encoder.encode(request)
        )
    }

    public func fetchLocalLibraryTagChanges(
        sourceEpoch: UUID, scopeRevision: Int64, afterCursor: Int64
    ) async throws -> RemoteLocalLibraryTagChangesPage {
        try await getJSON(
            path: RemoteHTTPPaths.localLibraryTagChanges,
            queryItems: [
                URLQueryItem(name: "sourceEpoch", value: sourceEpoch.uuidString),
                URLQueryItem(name: "scopeRevision", value: String(scopeRevision)),
                URLQueryItem(name: "afterCursor", value: String(afterCursor))
            ]
        )
    }

    public func fetchLocalLibraryCollectionChanges(
        sourceEpoch: UUID, scopeRevision: Int64, afterCursor: Int64
    ) async throws -> RemoteLocalLibraryCollectionChangesPage {
        try await getJSON(
            path: RemoteHTTPPaths.localLibraryCollectionChanges,
            queryItems: [
                URLQueryItem(name: "sourceEpoch", value: sourceEpoch.uuidString),
                URLQueryItem(name: "scopeRevision", value: String(scopeRevision)),
                URLQueryItem(name: "afterCursor", value: String(afterCursor))
            ]
        )
    }

    public func fetchLocalLibraryFavoriteChanges(
        sourceEpoch: UUID, scopeRevision: Int64, afterCursor: Int64
    ) async throws -> RemoteLocalLibraryFavoriteChangesPage {
        try await getJSON(
            path: RemoteHTTPPaths.localLibraryFavoriteChanges,
            queryItems: [
                URLQueryItem(name: "sourceEpoch", value: sourceEpoch.uuidString),
                URLQueryItem(name: "scopeRevision", value: String(scopeRevision)),
                URLQueryItem(name: "afterCursor", value: String(afterCursor))
            ]
        )
    }

    public func fetchSources() async throws -> [RemoteSourceSummary] {
        try await getJSON(path: RemoteHTTPPaths.sources)
    }

    public func fetchTags() async throws -> [RemoteTagSummary] {
        try await getJSON(path: RemoteHTTPPaths.tags)
    }

    public func fetchTagGroups() async throws -> [RemoteTagGroupSummary] {
        try await getJSON(path: RemoteHTTPPaths.tagGroups)
    }

    public func installPresetTags(
        _ request: RemoteInstallPresetTagsRequest
    ) async throws -> RemoteInstallPresetTagsResponse {
        try await postJSON(
            path: RemoteHTTPPaths.tagsInstallPresets,
            body: encoder.encode(request)
        )
    }

    public func fetchAssets(_ request: RemoteAssetPageRequest) async throws -> RemoteAssetPage {
        var items: [URLQueryItem] = [
            URLQueryItem(name: "sort", value: request.sort.rawValue),
            URLQueryItem(name: "limit", value: String(request.limit)),
        ]
        if !request.sourceIDs.isEmpty {
            items.append(
                URLQueryItem(
                    name: "sourceIDs",
                    value: request.sourceIDs.map(\.uuidString).joined(separator: ",")
                )
            )
        }
        if let searchText = request.searchText, !searchText.isEmpty {
            items.append(URLQueryItem(name: "q", value: searchText))
        }
        if let cursor = request.cursor, !cursor.isEmpty {
            items.append(URLQueryItem(name: "cursor", value: cursor))
        }
        if let selection = request.worldMapSelection {
            items.append(contentsOf: [
                URLQueryItem(name: "worldMapCellDegrees", value: String(selection.cellDegrees)),
                URLQueryItem(name: "worldMapLongitudeBucket", value: String(selection.longitudeBucket)),
                URLQueryItem(name: "worldMapLatitudeBucket", value: String(selection.latitudeBucket)),
                URLQueryItem(name: "worldMapMaximumAssets", value: String(selection.maximumAssets)),
            ])
            if let scope = selection.mediaScope {
                items.append(URLQueryItem(name: "worldMapMediaScope", value: scope.rawValue))
            }
            if let bounds = selection.bounds {
                items.append(contentsOf: [
                    URLQueryItem(name: "worldMapWest", value: String(bounds.west)),
                    URLQueryItem(name: "worldMapSouth", value: String(bounds.south)),
                    URLQueryItem(name: "worldMapEast", value: String(bounds.east)),
                    URLQueryItem(name: "worldMapNorth", value: String(bounds.north)),
                ])
            }
        }
        let acceptedTagIDs = request.tagDecisionFilters
            .filter { $0.decision == .accepted }
            .map(\.tagID.uuidString)
        if !acceptedTagIDs.isEmpty {
            items.append(URLQueryItem(name: "acceptedTagIDs", value: acceptedTagIDs.joined(separator: ",")))
        }
        let rejectedTagIDs = request.tagDecisionFilters
            .filter { $0.decision == .rejected }
            .map(\.tagID.uuidString)
        if !rejectedTagIDs.isEmpty {
            items.append(URLQueryItem(name: "rejectedTagIDs", value: rejectedTagIDs.joined(separator: ",")))
        }
        if !request.excludedTagIDs.isEmpty {
            items.append(URLQueryItem(
                name: "excludedTagIDs",
                value: request.excludedTagIDs.map(\.uuidString).joined(separator: ",")
            ))
        }
        if !request.tagDecisionFilters.isEmpty
            || !request.excludedTagIDs.isEmpty
            || request.tagMatchMode != .all
        {
            items.append(URLQueryItem(name: "tagMatchMode", value: request.tagMatchMode.rawValue))
        }
        if !request.availabilities.isEmpty {
            items.append(URLQueryItem(
                name: "availabilities",
                value: request.availabilities.map(\.rawValue).joined(separator: ",")
            ))
        }
        if !request.mediaKinds.isEmpty {
            items.append(URLQueryItem(
                name: "mediaKinds",
                value: request.mediaKinds.map(\.rawValue).joined(separator: ",")
            ))
        }
        if !request.mediaTypes.isEmpty {
            items.append(URLQueryItem(name: "mediaTypes", value: request.mediaTypes.joined(separator: ",")))
        }
        if let duration = request.videoDuration, duration != .any {
            items.append(URLQueryItem(name: "videoDuration", value: duration.rawValue))
        }
        if let orientation = request.videoOrientation, orientation != .any {
            items.append(URLQueryItem(name: "videoOrientation", value: orientation.rawValue))
        }
        if request.tagPresence != .any {
            items.append(URLQueryItem(name: "tagPresence", value: request.tagPresence.rawValue))
        }
        return try await getJSON(path: RemoteHTTPPaths.assets, queryItems: items)
    }

    public func fetchTagLibrarySuggestions(mediaKind: RemoteAssetMediaKind) async throws -> RemoteTagLibrarySuggestionSnapshot {
        let result: RemoteTagLibrarySuggestionSnapshot = try await getJSON(path: RemoteHTTPPaths.tagLibrarySuggestions,
            queryItems: [URLQueryItem(name: "mediaKind", value: mediaKind.rawValue)])
        guard result.mediaKind == mediaKind, result.activities.allSatisfy({ $0.mediaKind == mediaKind }) else {
            throw RemoteAPIError(code: .conflict, message: "tag suggestion media mismatch")
        }
        return result
    }

    public func submitTagLibrarySuggestions(_ request: RemoteTagLibrarySuggestionRequest) async throws -> RemoteTagLibrarySuggestionResponse {
        let result: RemoteTagLibrarySuggestionResponse = try await postJSON(path: RemoteHTTPPaths.tagLibrarySuggestionRequests,
            body: JSONEncoder().encode(request))
        guard result.activity.operationID == request.operationID, result.activity.mediaKind == request.mediaKind,
              result.activity.tagID == request.tagID, result.activity.method == request.method else {
            throw RemoteAPIError(code: .conflict, message: "tag suggestion response identity mismatch")
        }
        return result
    }

    public func cancelTagLibrarySuggestions(activity: RemoteTagLibrarySuggestionActivity) async throws -> RemoteTagLibrarySuggestionActionResponse {
        let result: RemoteTagLibrarySuggestionActionResponse = try await postJSON(
            path: RemoteHTTPPaths.tagLibrarySuggestionAction(operationID: activity.operationID),
            body: JSONEncoder().encode(RemoteTagLibrarySuggestionActionRequest(action: .cancel)))
        guard result.activity.operationID == activity.operationID, result.activity.mediaKind == activity.mediaKind,
              result.activity.tagID == activity.tagID, result.activity.method == activity.method else {
            throw RemoteAPIError(code: .conflict, message: "tag suggestion cancellation identity mismatch")
        }
        return result
    }

    public func fetchTrainingSetup(mediaKind: RemoteAssetMediaKind) async throws -> RemoteTrainingSetupSnapshot {
        let result: RemoteTrainingSetupSnapshot = try await getJSON(path: RemoteHTTPPaths.trainingSetup,
            queryItems: [URLQueryItem(name: "mediaKind", value: mediaKind.rawValue)])
        guard result.mediaKind == mediaKind else {
            throw RemoteAPIError(code: .conflict, message: "training setup media mismatch")
        }
        return result
    }

    public func fetchTrainingActivities(mediaKind: RemoteAssetMediaKind) async throws -> [RemoteTrainingActivity] {
        let result: [RemoteTrainingActivity] = try await getJSON(path: RemoteHTTPPaths.trainingActivities,
            queryItems: [URLQueryItem(name: "mediaKind", value: mediaKind.rawValue)])
        guard result.allSatisfy({ $0.mediaKind == mediaKind }) else {
            throw RemoteAPIError(code: .conflict, message: "training activity media mismatch")
        }
        return result
    }

    public func launchTraining(_ request: RemoteTrainingLaunchRequest) async throws -> RemoteTrainingLaunchResponse {
        let result: RemoteTrainingLaunchResponse = try await postJSON(path: RemoteHTTPPaths.trainingLaunch,
            body: JSONEncoder().encode(request))
        guard result.operationID == request.operationID, result.method == request.method else {
            throw RemoteAPIError(code: .conflict, message: "training receipt identity mismatch")
        }
        return result
    }

    public func cancelTraining(operationID: UUID, mediaKind: RemoteAssetMediaKind) async throws -> RemoteTrainingActivityActionResponse {
        let result: RemoteTrainingActivityActionResponse = try await postJSON(
            path: RemoteHTTPPaths.trainingActivityAction(operationID: operationID),
            body: JSONEncoder().encode(RemoteTrainingActivityActionRequest(action: .cancel)))
        guard result.activity.operationID == operationID, result.activity.mediaKind == mediaKind else {
            throw RemoteAPIError(code: .conflict, message: "training cancellation identity mismatch")
        }
        return result
    }

    public func fetchSampleSuggestions(mediaKind: RemoteAssetMediaKind) async throws -> RemoteSampleSuggestionSnapshot {
        let result: RemoteSampleSuggestionSnapshot = try await getJSON(path: RemoteHTTPPaths.sampleSuggestions,
            queryItems: [URLQueryItem(name: "mediaKind", value: mediaKind.rawValue)])
        guard result.mediaKind == mediaKind, result.activities.allSatisfy({ $0.mediaKind == mediaKind }) else {
            throw RemoteAPIError(code: .conflict, message: "sample media identity mismatch")
        }
        return result
    }

    /// A selected-assets command must never fall back to the API's empty-list whole-library meaning.
    public func submitSelectedSampleSuggestions(assetIDs: [UUID], mediaKind: RemoteAssetMediaKind,
        operationID: UUID
    ) async throws -> RemoteSampleSuggestionResponse {
        guard !assetIDs.isEmpty, Set(assetIDs).count == assetIDs.count else {
            throw RemoteAPIError(code: .conflict, message: "请选择非空且不重复的媒体集合")
        }
        return try await submitSampleSuggestions(.init(operationID: operationID,
            mediaKind: mediaKind, assetIDs: assetIDs))
    }

    public func submitSampleSuggestions(_ request: RemoteSampleSuggestionRequest) async throws -> RemoteSampleSuggestionResponse {
        let result: RemoteSampleSuggestionResponse = try await postJSON(path: RemoteHTTPPaths.sampleSuggestionRequests,
            body: JSONEncoder().encode(request))
        guard result.activity.operationID == request.operationID, result.activity.mediaKind == request.mediaKind else {
            throw RemoteAPIError(code: .conflict, message: "sample response identity mismatch")
        }
        return result
    }

    public func cancelSampleSuggestions(operationID: UUID) async throws -> RemoteSampleSuggestionActionResponse {
        let result: RemoteSampleSuggestionActionResponse = try await postJSON(path: RemoteHTTPPaths.sampleSuggestionAction(operationID: operationID),
            body: JSONEncoder().encode(RemoteSampleSuggestionActionRequest(action: .cancel)))
        guard result.activity.operationID == operationID else {
            throw RemoteAPIError(code: .conflict, message: "sample cancellation identity mismatch")
        }
        return result
    }

    public func fetchLibrarySuggestions(mediaKind: RemoteAssetMediaKind) async throws -> RemoteLibrarySuggestionSnapshot {
        let result: RemoteLibrarySuggestionSnapshot = try await getJSON(
            path: RemoteHTTPPaths.librarySuggestions,
            queryItems: [URLQueryItem(name: "mediaKind", value: mediaKind.rawValue)]
        )
        guard result.mediaKind == mediaKind else {
            throw RemoteAPIError(code: .conflict, message: "suggestion media identity mismatch")
        }
        return result
    }

    public func analyzeAssetLocalSuggestions(
        assetID: UUID, request: RemoteAssetLocalSuggestionRequest
    ) async throws -> RemoteAssetLocalSuggestionResponse {
        let result: RemoteAssetLocalSuggestionResponse = try await postJSON(
            path: RemoteHTTPPaths.assetDetail(assetID: assetID) + "/local-suggestions",
            body: JSONEncoder().encode(request)
        )
        guard result.assetID == assetID, result.operationID == request.operationID,
              result.track == request.track else {
            throw RemoteAPIError(code: .conflict, message: "suggestion response identity mismatch")
        }
        return result
    }

    public func fetchAssetDetail(assetID: UUID) async throws -> RemoteAssetDetail {
        try await getJSON(path: RemoteHTTPPaths.assetDetail(assetID: assetID))
    }

    /// A bounded authenticated read. Credentials never enter the AVPlayer URL.
    public func readVideoRange(
        assetID: UUID, contentRevision: Int, offset: Int64, count: Int
    ) async throws -> RemoteVideoChunk {
        guard contentRevision >= 0, offset >= 0, count > 0,
              count <= RemoteVideoChunk.maximumBytes,
              offset <= Int64.max - Int64(count) else { throw RemoteVideoError.invalidRange }
        try Task.checkCancellation()
        var request = try makeRequest(
            path: "/v1/assets/\(assetID.uuidString.lowercased())/media", method: "GET",
            queryItems: [URLQueryItem(name: "revision", value: String(contentRevision))]
        )
        request.setValue("bytes=\(offset)-\(offset + Int64(count) - 1)", forHTTPHeaderField: "Range")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await transport.data(for: request, maximumBytes: max(count, 8 * 1_024))
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw RemoteVideoError.invalidResponse }
        guard http.statusCode == 206 else {
            if http.statusCode == 401 || http.statusCode == 403 { throw RemoteVideoError.authorizationRequired }
            if http.statusCode == 409 { throw RemoteVideoError.contentChanged }
            if http.statusCode == 404 {
                if data.count <= 8 * 1_024,
                   let error = try? JSONDecoder().decode(RemoteAPIError.self, from: data) {
                    switch error.mediaFailureReason {
                    case .cloudVideoOriginalRequired: throw RemoteVideoError.cloudOriginalRequired
                    case .unsupportedVideoRepresentation: throw RemoteVideoError.unsupportedRepresentation
                    case nil: break
                    }
                }
                throw RemoteVideoError.unavailable
            }
            throw RemoteVideoError.invalidResponse
        }
        guard http.value(forHTTPHeaderField: "X-ImageAll-Content-Revision") == String(contentRevision) else {
            throw RemoteVideoError.contentChanged
        }
        return try RemoteVideoChunk(data: data, response: http, requestedOffset: offset, requestedCount: count)
    }

    public func loadThumbnail(assetID: UUID, targetPixelWidth: Int = 320) async throws -> Data {
        try await loadBinary(
            path: RemoteHTTPPaths.thumbnail(assetID: assetID),
            queryItems: [URLQueryItem(name: "w", value: String(targetPixelWidth))]
        )
    }

    public func loadPreview(assetID: UUID, targetPixelWidth: Int = 1280) async throws -> Data {
        try await loadBinary(
            path: RemoteHTTPPaths.preview(assetID: assetID),
            queryItems: [URLQueryItem(name: "w", value: String(targetPixelWidth))]
        )
    }

    /// Downloads the same bounded standard preview exposed by the Mac inspector.
    /// Callers must only invoke this from an explicit user action.
    public func downloadCloudPreview(assetID: UUID) async throws -> Data {
        try await loadBinary(
            path: RemoteHTTPPaths.cloudPreview(assetID: assetID),
            method: "POST"
        )
    }

    public func fetchTagSelection(
        _ request: RemoteTagSelectionRequest
    ) async throws -> [RemoteTagSelectionAggregate] {
        let body = try encoder.encode(request)
        return try await postJSON(path: RemoteHTTPPaths.tagSelection, body: body)
    }

    public func applyTagDecision(
        _ request: RemoteBatchTagDecisionRequest
    ) async throws -> RemoteBatchTagDecisionResponse {
        let body = try encoder.encode(request)
        return try await postJSON(path: RemoteHTTPPaths.tagDecisionsBatch, body: body)
    }

    public func createTagAndApply(
        _ request: RemoteCreateTagAndApplyRequest
    ) async throws -> RemoteCreateTagAndApplyResponse {
        try await postJSON(path: RemoteHTTPPaths.tagsCreateAndApply, body: encoder.encode(request))
    }

    public func undoTagDecision(
        _ request: RemoteUndoTagDecisionRequest
    ) async throws -> RemoteUndoTagDecisionResponse {
        try await postJSON(path: RemoteHTTPPaths.tagDecisionsUndo, body: encoder.encode(request))
    }

    public func renameTag(
        tagID: UUID, request: RemoteRenameTagRequest
    ) async throws -> RemoteTagMutationResponse {
        try await postJSON(path: RemoteHTTPPaths.tagRename(tagID: tagID), body: encoder.encode(request))
    }

    public func archiveTag(
        tagID: UUID, request: RemoteArchiveTagRequest
    ) async throws -> RemoteTagMutationResponse {
        try await postJSON(path: RemoteHTTPPaths.tagArchive(tagID: tagID), body: encoder.encode(request))
    }

    public func moveTag(
        tagID: UUID, request: RemoteMoveTagRequest
    ) async throws -> RemoteTagMutationResponse {
        try await postJSON(path: RemoteHTTPPaths.tagMove(tagID: tagID), body: encoder.encode(request))
    }

    public func createTagGroup(
        _ request: RemoteCreateTagGroupRequest
    ) async throws -> RemoteTagGroupMutationResponse {
        try await postJSON(path: RemoteHTTPPaths.tagGroups, body: encoder.encode(request))
    }

    public func renameTagGroup(
        groupID: UUID, request: RemoteRenameTagGroupRequest
    ) async throws -> RemoteTagGroupMutationResponse {
        try await postJSON(
            path: RemoteHTTPPaths.tagGroupRename(groupID: groupID), body: encoder.encode(request)
        )
    }

    public func deleteTagGroup(
        groupID: UUID, request: RemoteDeleteTagGroupRequest
    ) async throws -> RemoteTagGroupMutationResponse {
        try await postJSON(
            path: RemoteHTTPPaths.tagGroupDelete(groupID: groupID), body: encoder.encode(request)
        )
    }

    public func fetchReviewOverview(
        mediaKind: RemoteAssetMediaKind, sourceIDs: [UUID] = []
    ) async throws -> RemoteReviewOverview {
        var items = [URLQueryItem(name: "mediaKind", value: mediaKind.rawValue)]
        if !sourceIDs.isEmpty {
            items.append(URLQueryItem(
                name: "sourceIDs", value: sourceIDs.map(\.uuidString).joined(separator: ",")
            ))
        }
        return try await getJSON(path: RemoteHTTPPaths.reviewOverview, queryItems: items)
    }

    public func fetchReviewQueue(
        _ request: RemoteReviewQueueRequest
    ) async throws -> RemoteReviewQueuePage {
        var items: [URLQueryItem] = [
            URLQueryItem(name: "tagID", value: request.tagID.uuidString),
            URLQueryItem(name: "mediaKind", value: request.mediaKind.rawValue),
            URLQueryItem(name: "limit", value: String(request.limit)),
        ]
        if !request.sourceIDs.isEmpty {
            items.append(
                URLQueryItem(
                    name: "sourceIDs",
                    value: request.sourceIDs.map(\.uuidString).joined(separator: ",")
                )
            )
        }
        if let cursor = request.cursor, !cursor.isEmpty {
            items.append(URLQueryItem(name: "cursor", value: cursor))
        }
        return try await getJSON(path: RemoteHTTPPaths.reviewQueue, queryItems: items)
    }

    public func submitPendingReview(_ edit: RemotePendingReview) async throws -> RemoteBatchReviewDecisionResponse {
        try await postJSON(path: RemoteHTTPPaths.pendingReviewDecision, body: encoder.encode(edit))
    }

    public func applyReviewDecision(
        _ request: RemoteBatchReviewDecisionRequest
    ) async throws -> RemoteBatchReviewDecisionResponse {
        let body = try encoder.encode(request)
        return try await postJSON(path: RemoteHTTPPaths.reviewDecisionsBatch, body: body)
    }

    public func fetchJobs() async throws -> [RemoteJobSummary] {
        try await getJSON(path: RemoteHTTPPaths.jobs)
    }

    public func applyJobAction(jobID: UUID, action: RemoteJobAction) async throws {
        let body = try encoder.encode(RemoteJobActionRequest(action: action))
        var request = try makeRequest(path: RemoteHTTPPaths.jobAction(jobID: jobID), method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let (data, response) = try await transport.data(for: request)
        try Self.validate(response: response, data: data)
    }

    public func completePairing(
        _ request: RemotePairingCompleteRequest
    ) async throws -> RemoteSessionTokens {
        let body = try encoder.encode(request)
        return try await RemoteLibraryClient(
            endpoint: RemoteHostEndpoint(baseURL: endpoint.baseURL, accessToken: ""),
            transport: transport,
            sendAuthorization: false
        ).postJSON(path: RemoteHTTPPaths.pairingComplete, body: body)
    }

    public func refreshSession(
        _ request: RemoteTokenRefreshRequest
    ) async throws -> RemoteSessionTokens {
        let body = try encoder.encode(request)
        return try await RemoteLibraryClient(
            endpoint: RemoteHostEndpoint(baseURL: endpoint.baseURL, accessToken: ""),
            transport: transport,
            sendAuthorization: false
        ).postJSON(path: RemoteHTTPPaths.pairingRefresh, body: body)
    }

    private func loadBinary(
        path: String,
        method: String = "GET",
        queryItems: [URLQueryItem] = []
    ) async throws -> Data {
        let request = try makeRequest(path: path, method: method, queryItems: queryItems)
        let (data, response) = try await transport.data(for: request)
        try Self.validate(response: response, data: data)
        return data
    }

    private func getJSON<T: Decodable>(
        path: String,
        queryItems: [URLQueryItem] = []
    ) async throws -> T {
        let request = try makeRequest(path: path, method: "GET", queryItems: queryItems)
        let (data, response) = try await transport.data(for: request)
        try Self.validate(response: response, data: data)
        return try decoder.decode(T.self, from: data)
    }

    private func postJSON<T: Decodable>(path: String, body: Data) async throws -> T {
        var request = try makeRequest(path: path, method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let (data, response) = try await transport.data(for: request)
        try Self.validate(response: response, data: data)
        return try decoder.decode(T.self, from: data)
    }

    private func makeRequest(
        path: String,
        method: String,
        queryItems: [URLQueryItem] = []
    ) throws -> URLRequest {
        guard var components = URLComponents(url: endpoint.baseURL, resolvingAgainstBaseURL: false) else {
            throw RemoteAPIError(code: .badRequest, message: "invalid base URL")
        }
        let trimmed = path.hasPrefix("/") ? path : "/" + path
        let basePath = components.path.hasSuffix("/")
            ? String(components.path.dropLast())
            : components.path
        components.path = basePath + trimmed
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        guard let url = components.url else {
            throw RemoteAPIError(code: .badRequest, message: "invalid request URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = RemotePhotoImportRequestBudget.processingSeconds(method: method, path: trimmed) ?? 15
        if trimmed.hasPrefix("/v1/migration-transfers/") {
            // Enforced by URLSession even if the network changes after the
            // caller's path check or while a chunk is in flight.
            request.allowsCellularAccess = false
        }
        if sendAuthorization, !endpoint.accessToken.isEmpty {
            request.setValue(
                RemoteHTTPHeaders.bearerPrefix + endpoint.accessToken,
                forHTTPHeaderField: RemoteHTTPHeaders.authorization
            )
        }
        return request
    }

    private static func validate(response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else {
            throw RemoteAPIError(code: .internalError, message: "invalid response")
        }
        guard (200..<300).contains(http.statusCode) else {
            if let apiError = try? JSONDecoder().decode(RemoteAPIError.self, from: data) {
                throw apiError
            }
            throw RemoteAPIError(
                code: .internalError,
                message: "HTTP \(http.statusCode)"
            )
        }
    }
}
