import AVFoundation
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers

protocol DerivedVideoPosterGenerating: Sendable {
    func makePosterBytes(
        sourceFileDescriptorURL: URL,
        mediaType: String,
        durationMs: Int64,
        maximumPixelSize: Int
    ) throws -> Data
}

struct AVFoundationDerivedVideoPosterGenerator: DerivedVideoPosterGenerating {
    func makePosterBytes(
        sourceFileDescriptorURL: URL,
        mediaType: String,
        durationMs: Int64,
        maximumPixelSize: Int
    ) throws -> Data {
        guard let fileExtension = UTType(mediaType)?.preferredFilenameExtension,
              !fileExtension.isEmpty
        else {
            throw DerivedImageError.derivedDecodeFailed
        }
        let linkDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ImageAllVideoPoster-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: linkDirectory,
            withIntermediateDirectories: false
        )
        defer { try? FileManager.default.removeItem(at: linkDirectory) }
        let decoderURL = linkDirectory
            .appendingPathComponent("source")
            .appendingPathExtension(fileExtension)
        try FileManager.default.createSymbolicLink(
            at: decoderURL,
            withDestinationURL: sourceFileDescriptorURL
        )

        let asset = AVURLAsset(url: decoderURL)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maximumPixelSize, height: maximumPixelSize)

        let durationSeconds = max(0.001, Double(durationMs) / 1_000)
        let representativeSecond = min(30, max(1, durationSeconds * 0.1))
        let requestedSecond = min(representativeSecond, durationSeconds * 0.5)
        var actualTime = CMTime.invalid
        let image = try generator.copyCGImage(
            at: CMTime(seconds: requestedSecond, preferredTimescale: 600),
            actualTime: &actualTime
        )

        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw DerivedImageError.derivedEncodeFailed
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw DerivedImageError.derivedEncodeFailed
        }
        return data as Data
    }
}

/// Analysis input is distinct from videoPoster.v1. Changes to sampling, scale or
/// encoding must use a new identity so persisted features cannot be mixed.
enum VideoAnalysisSamplingPolicy {
    static let identity = "videoFrames.uniform5.512.jpeg80.v1"
    static let maximumFrameCount = 5
    static let maximumPixelSize = 512
    static let maximumEncodedBytes = 8 * 1_024 * 1_024

    static func timestamps(durationMs: Int64) -> [Int64] {
        guard durationMs > 0 else { return [] }
        // Stay inside the last frame and avoid repeated requests in short clips.
        let last = max(0, durationMs - min(100, durationMs))
        let fractions = [0.05, 0.25, 0.5, 0.75, 0.95]
        var result: [Int64] = []
        for fraction in fractions {
            let time = min(last, Int64(Double(durationMs) * fraction))
            if let previous = result.last, time - previous < 250 { continue }
            result.append(time)
        }
        return result
    }
}

struct VideoAnalysisFrame: Sendable {
    let requestedTimeMs: Int64
    let actualTimeMs: Int64
    let jpegBytes: Data
}

struct VideoAnalysisSamplingResult: Sendable {
    let policyIdentity: String
    let frames: [VideoAnalysisFrame]
    let attemptedFrameCount: Int
    let reusedFrameCount: Int
    let skippedRequestTimesMs: [Int64]
    let elapsedSeconds: Double
    var encodedByteCount: Int { frames.reduce(0) { $0 + $1.jpegBytes.count } }
}

enum VideoAnalysisSamplingError: Error {
    case invalidInput, noDecodableFrames, encodedBudgetExceeded
}

struct AVFoundationVideoAnalysisSampler {
    /// The caller owns the already-authorized, revision-checked local descriptor.
    /// No remote URL, Photos fetch, original mutation or persistent cache is used.
    func sample(sourceFileDescriptorURL: URL, mediaType: String, durationMs: Int64,
                checkCancellation: () throws -> Void = {},
                cachedFrames: [Int64: VideoAnalysisFrame] = [:],
                onFrame: (VideoAnalysisFrame) throws -> Void = { _ in }) throws -> VideoAnalysisSamplingResult {
        let times = VideoAnalysisSamplingPolicy.timestamps(durationMs: durationMs)
        guard sourceFileDescriptorURL.isFileURL, !times.isEmpty,
              let ext = UTType(mediaType)?.preferredFilenameExtension, !ext.isEmpty else {
            throw VideoAnalysisSamplingError.invalidInput
        }
        try checkCancellation()
        let started = ProcessInfo.processInfo.systemUptime
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ImageAllVideoAnalysis-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let decoderURL = directory.appendingPathComponent("source").appendingPathExtension(ext)
        try FileManager.default.createSymbolicLink(at: decoderURL, withDestinationURL: sourceFileDescriptorURL)
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: decoderURL))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: VideoAnalysisSamplingPolicy.maximumPixelSize,
                                       height: VideoAnalysisSamplingPolicy.maximumPixelSize)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        defer { generator.cancelAllCGImageGeneration() }
        var frames: [VideoAnalysisFrame] = []
        var skipped: [Int64] = []
        var totalBytes = 0
        var attempts = 0
        var reused = 0
        for time in times {
            try checkCancellation()
            if let cached = cachedFrames[time], cached.requestedTimeMs == time,
               cached.actualTimeMs >= 0, cached.actualTimeMs < durationMs,
               !frames.contains(where: { $0.actualTimeMs == cached.actualTimeMs }) {
                totalBytes += cached.jpegBytes.count
                guard totalBytes <= VideoAnalysisSamplingPolicy.maximumEncodedBytes else {
                    throw VideoAnalysisSamplingError.encodedBudgetExceeded
                }
                frames.append(cached)
                reused += 1
                continue
            }
            attempts += 1
            // Release decoder/image intermediates after each bounded frame.
            let frame: VideoAnalysisFrame? = try autoreleasepool {
                var actual = CMTime.invalid
                let image: CGImage
                do {
                    image = try generator.copyCGImage(at: CMTime(value: time, timescale: 1_000), actualTime: &actual)
                } catch {
                    try checkCancellation()
                    return nil
                }
                try checkCancellation()
                guard actual.isNumeric, actual.seconds.isFinite, actual.seconds >= 0,
                      actual.seconds <= Double(durationMs) / 1_000 else { return nil }
                let actualMs = Int64((actual.seconds * 1_000).rounded())
                guard !frames.contains(where: { $0.actualTimeMs == actualMs }) else { return nil }
                let bytes = NSMutableData()
                guard let destination = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil)
                else { throw DerivedImageError.derivedEncodeFailed }
                CGImageDestinationAddImage(destination, image,
                    [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
                guard CGImageDestinationFinalize(destination) else { throw DerivedImageError.derivedEncodeFailed }
                return VideoAnalysisFrame(requestedTimeMs: time, actualTimeMs: actualMs, jpegBytes: bytes as Data)
            }
            if let frame {
                totalBytes += frame.jpegBytes.count
                guard totalBytes <= VideoAnalysisSamplingPolicy.maximumEncodedBytes else {
                    throw VideoAnalysisSamplingError.encodedBudgetExceeded
                }
                try onFrame(frame)
                frames.append(frame)
            } else { skipped.append(time) }
        }
        try checkCancellation()
        guard !frames.isEmpty else { throw VideoAnalysisSamplingError.noDecodableFrames }
        return VideoAnalysisSamplingResult(policyIdentity: VideoAnalysisSamplingPolicy.identity,
            frames: frames, attemptedFrameCount: attempts, reusedFrameCount: reused, skippedRequestTimesMs: skipped,
            elapsedSeconds: ProcessInfo.processInfo.systemUptime - started)
    }
}

/// Bounds transient original reads and decoder working sets, not cache hits or
/// request submission. Shared across services so parallel consumers cannot each
/// spend the same budget. ADR-108 supersedes ADR-058 for expensive generation.
actor DerivedImageGenerationBudget {
    static let shared = DerivedImageGenerationBudget(capacity: 256 * 1_024 * 1_024)
    private let capacity: Int64
    private var used: Int64 = 0
    private struct Waiter {
        let id: UUID
        let cost: Int64
        let continuation: CheckedContinuation<Void, Error>
    }
    private var waiters: [Waiter] = []
    var waitingRequestCount: Int { waiters.count }

    init(capacity: Int64) {
        precondition(capacity > 0)
        self.capacity = capacity
    }

    static func estimatedBytes(kind: MediaKind, mediaType: String, fileBytes: Int64) -> Int64 {
        let mib: Int64 = 1_024 * 1_024
        if kind == .video { return 128 * mib }
        // RAW decoder fallbacks may materialize the sensor image; run alone.
        if ApprovedSourceMediaTypes.isCameraRaw(mediaType) { return 256 * mib }
        return min(256 * mib, max(0, min(fileBytes, 112 * mib)) * 2 + 32 * mib)
    }

    nonisolated func run<T: Sendable>(
        estimatedBytes: Int64,
        _ operation: @Sendable () throws -> T
    ) async throws -> T {
        let cost = min(capacity, max(1, estimatedBytes))
        try await acquire(cost)
        do {
            try Task.checkCancellation()
            // Drain Foundation/ImageIO/AVFoundation temporaries before releasing
            // the lease. The encoded result is the only object that escapes.
            let value = try autoreleasepool(invoking: operation)
            await release(cost)
            return value
        } catch {
            await release(cost)
            throw error
        }
    }

    private func acquire(_ cost: Int64) async throws {
        try Task.checkCancellation()
        if waiters.isEmpty && used + cost <= capacity {
            used += cost
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiters.append(Waiter(id: id, cost: cost, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    private func cancel(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
        drain()
    }

    private func release(_ cost: Int64) {
        used -= cost
        drain()
    }

    private func drain() {
        while let first = waiters.first, used + first.cost <= capacity {
            used += first.cost
            waiters.removeFirst().continuation.resume()
        }
    }
}

actor DerivedImageInFlightCoordinator {
    struct DerivedImageCacheKey: Hashable, Sendable {
        let assetID: UUID
        let contentRevision: Int
        let representationVersion: Int
        let variant: DerivedImageVariant
        let persistence: DerivedImagePersistence
    }

    private struct Flight: Sendable {
        let id: UUID
        let task: Task<DerivedImagePayload, Error>
        var waiters: Set<UUID>
    }

    private var flights: [DerivedImageCacheKey: Flight] = [:]

    func waiterCount(for key: DerivedImageCacheKey) -> Int {
        flights[key]?.waiters.count ?? 0
    }

    func run(
        key: DerivedImageCacheKey,
        operation: @Sendable @escaping () async throws -> DerivedImagePayload
    ) async throws -> DerivedImagePayload {
        let waiterID = UUID()
        while true {
            try Task.checkCancellation()
            if let retiring = flights[key], retiring.waiters.isEmpty {
                // A decoder or file publication may still be finishing. A new
                // request takes over this key after the old work has settled.
                _ = await retiring.task.result
                continue
            }

            let flight = register(waiterID, for: key, operation: operation)
            return try await withTaskCancellationHandler {
                // Keep the caller's cache access active until the worker exits,
                // including synchronous work that cannot stop mid-operation.
                let result = await flight.task.result
                try Task.checkCancellation()
                return try result.get()
            } onCancel: {
                Task { await self.cancel(waiterID, for: key, flightID: flight.id) }
            }
        }
    }

    private func register(
        _ waiterID: UUID,
        for key: DerivedImageCacheKey,
        operation: @Sendable @escaping () async throws -> DerivedImagePayload
    ) -> Flight {
        if var flight = flights[key] {
            flight.waiters.insert(waiterID)
            flights[key] = flight
            return flight
        }
        let task = Task<DerivedImagePayload, Error> {
            defer { flights[key] = nil }
            try Task.checkCancellation()
            return try await operation()
        }
        let flight = Flight(id: UUID(), task: task, waiters: [waiterID])
        flights[key] = flight
        return flight
    }

    private func cancel(_ waiterID: UUID, for key: DerivedImageCacheKey, flightID: UUID) {
        guard var flight = flights[key], flight.id == flightID,
              flight.waiters.remove(waiterID) != nil else { return }
        flights[key] = flight
        if flight.waiters.isEmpty { flight.task.cancel() }
    }
}

/// Coalesces cache-pressure work. Concurrent image requests share one reclaim
/// pass, then each request rechecks live volume facts before publishing.
actor DerivedImageEvictionCoordinator {
    private var activeTask: Task<Void, Error>?
    private(set) var waitingRequestCount = 0

    func run(
        operation: @Sendable @escaping () async throws -> Void
    ) async throws -> Bool {
        if let activeTask {
            waitingRequestCount += 1
            defer { waitingRequestCount = max(0, waitingRequestCount - 1) }
            try await activeTask.value
            return false
        }
        let task = Task {
            try await operation()
        }
        activeTask = task
        defer { activeTask = nil }
        try await task.value
        return true
    }
}

final class DerivedImageOperationGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var maintenanceRunning = false
    private var activeAccesses = 0
    private var protectedStagingNames: Set<String> = []
    private var accessWaiters: [CheckedContinuation<Void, Never>] = []
    private var maintenanceWaiters: [CheckedContinuation<Void, Never>] = []

    func beginGeneration(stagingName: String) {
        condition.lock()
        protectedStagingNames.insert(stagingName)
        condition.unlock()
    }

    func beginAccess() async {
        await withCheckedContinuation { continuation in
            condition.lock()
            if maintenanceRunning || !maintenanceWaiters.isEmpty {
                accessWaiters.append(continuation)
                condition.unlock()
            } else {
                activeAccesses += 1
                condition.unlock()
                continuation.resume()
            }
        }
    }

    func beginSynchronousAccess() {
        condition.lock()
        while maintenanceRunning || !maintenanceWaiters.isEmpty {
            condition.wait()
        }
        activeAccesses += 1
        condition.unlock()
    }

    func endAccess() {
        var maintenanceWaiter: CheckedContinuation<Void, Never>?
        condition.lock()
        activeAccesses = max(0, activeAccesses - 1)
        if activeAccesses == 0, !maintenanceRunning, !maintenanceWaiters.isEmpty {
            maintenanceRunning = true
            maintenanceWaiter = maintenanceWaiters.removeFirst()
        }
        condition.unlock()
        maintenanceWaiter?.resume()
    }

    func endGeneration(stagingName: String) {
        condition.lock()
        protectedStagingNames.remove(stagingName)
        condition.unlock()
    }

    func protectedStagingSnapshot() -> Set<String> {
        condition.lock()
        defer { condition.unlock() }
        return protectedStagingNames
    }

    func withMaintenance<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        await acquireMaintenance()
        defer { releaseMaintenance() }
        return try await body()
    }

    private func acquireMaintenance() async {
        await withCheckedContinuation { continuation in
            condition.lock()
            if activeAccesses == 0, !maintenanceRunning {
                maintenanceRunning = true
                condition.unlock()
                continuation.resume()
            } else {
                maintenanceWaiters.append(continuation)
                condition.unlock()
            }
        }
    }

    private func releaseMaintenance() {
        var maintenanceWaiter: CheckedContinuation<Void, Never>?
        var waitingAccesses: [CheckedContinuation<Void, Never>] = []
        condition.lock()
        maintenanceRunning = false
        if activeAccesses == 0, !maintenanceWaiters.isEmpty {
            maintenanceRunning = true
            maintenanceWaiter = maintenanceWaiters.removeFirst()
        } else {
            waitingAccesses = accessWaiters
            accessWaiters.removeAll(keepingCapacity: true)
            activeAccesses += waitingAccesses.count
            condition.broadcast()
        }
        condition.unlock()
        maintenanceWaiter?.resume()
        for waiter in waitingAccesses {
            waiter.resume()
        }
    }
}

final class DerivedImageCacheService: DerivedImageCachePort, DownloadedPreviewCachePort,
    PhotoThumbnailCachePort, @unchecked Sendable
{
    private enum HitValidationResult {
        case valid(DerivedImagePayload)
        case invalid(candidate: DerivedImageCacheEntryRow)
    }

    private let database: CatalogDatabase
    private let repository: GRDBDerivedImageCacheRepository
    private let sourceAccess: FolderReconcileSourceAccessService
    private let sourceReader: DerivedImageSourceReader
    private let interactiveIOGate: InteractiveIOPriorityGate?
    private let renderer: DerivedImageRenderer
    private let videoPosterGenerator: any DerivedVideoPosterGenerating
    private let volumeReader: any DerivedImageVolumeCapacityReading
    private let clock: any JobClock
    private let store: DerivedImageCacheStore
    private let faultInjector: any DerivedImageCacheStoreFaultInjecting
    private let finalPublishCheckpoint: any DerivedImageFinalPublishCheckpointing
    private let maintenanceCheckpoint: any DerivedImageMaintenanceCheckpointing
    private let downloadedPreviewQuotaBytes: UInt64
    private let inFlight = DerivedImageInFlightCoordinator()
    private let evictionCoordinator = DerivedImageEvictionCoordinator()
    private let operationGate = DerivedImageOperationGate()

    init(
        database: CatalogDatabase,
        cachesDirectory: URL,
        sourceAccess: FolderReconcileSourceAccessService,
        sourceReader: DerivedImageSourceReader = DerivedImageSourceReader(),
        interactiveIOGate: InteractiveIOPriorityGate? = nil,
        renderer: DerivedImageRenderer = DerivedImageRenderer(),
        videoPosterGenerator: any DerivedVideoPosterGenerating = AVFoundationDerivedVideoPosterGenerator(),
        volumeReader: any DerivedImageVolumeCapacityReading = FoundationDerivedImageVolumeCapacityReader(),
        clock: any JobClock = SystemJobClock(),
        faultInjector: any DerivedImageCacheStoreFaultInjecting = NoDerivedImageCacheStoreFaultInjector(),
        repositoryFaultInjector: any DerivedImageRepositoryFaultInjecting = NoDerivedImageRepositoryFaultInjector(),
        publishCheckpoint: any DerivedImagePublishCheckpointing = NoDerivedImagePublishCheckpoint(),
        finalPublishCheckpoint: any DerivedImageFinalPublishCheckpointing = NoDerivedImageFinalPublishCheckpoint(),
        maintenanceCheckpoint: any DerivedImageMaintenanceCheckpointing = NoDerivedImageMaintenanceCheckpoint(),
        downloadedPreviewQuotaBytes: UInt64 = DownloadedPreviewCachePolicy.publishedQuotaBytes
    ) {
        self.database = database
        self.repository = GRDBDerivedImageCacheRepository(
            database: database,
            faultInjector: repositoryFaultInjector
        )
        self.sourceAccess = sourceAccess
        self.sourceReader = sourceReader
        self.interactiveIOGate = interactiveIOGate
        self.renderer = renderer
        self.videoPosterGenerator = videoPosterGenerator
        self.volumeReader = volumeReader
        self.clock = clock
        self.faultInjector = faultInjector
        self.finalPublishCheckpoint = finalPublishCheckpoint
        self.maintenanceCheckpoint = maintenanceCheckpoint
        self.downloadedPreviewQuotaBytes = downloadedPreviewQuotaBytes
        self.store = DerivedImageCacheStore(
            cachesDirectory: cachesDirectory,
            faultInjector: faultInjector,
            publishCheckpoint: publishCheckpoint
        )
    }

    func loadOrGenerate(_ request: DerivedImageRequest) async throws -> DerivedImagePayload {
        try Task.checkCancellation()
        await operationGate.beginAccess()
        defer { operationGate.endAccess() }
        do {
            try Task.checkCancellation()
            guard let snapshot = try await catalogBlocking({
                try self.repository.fetchLoadSnapshot(
                    assetID: request.assetID,
                    representationVersion: DerivedImageRepresentationVersion.production,
                    variant: request.variant
                )
            }) else {
                throw DerivedImageError.derivedAssetNotFound
            }

            let key = DerivedImageInFlightCoordinator.DerivedImageCacheKey(
                assetID: request.assetID,
                contentRevision: snapshot.lookup.contentRevision,
                representationVersion: DerivedImageRepresentationVersion.production,
                variant: request.variant,
                persistence: request.persistence
            )

            return try await inFlight.run(key: key) { [self] in
                try await self.loadOrGenerateInternal(request: request, snapshot: snapshot)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as DerivedImageError {
            throw error
        } catch DerivedImageSecureIOError.unsafePath {
            throw DerivedImageError.derivedCacheUnsafePath
        } catch {
            throw DerivedImageError.derivedCachePersistenceFailed
        }
    }

    /// Repairs a missing square thumbnail from an App-owned quarantine object.
    /// This path never resolves the original folder bookmark and is valid only
    /// while the latest lifecycle row still describes a recycled file.
    func loadOrGenerateRecycledFileThumbnail(
        assetID: UUID,
        quarantineRootURL: URL
    ) async throws -> Data {
        try Task.checkCancellation()
        await operationGate.beginAccess()
        defer { operationGate.endAccess() }
        do {
            try Task.checkCancellation()
            guard let context = try await catalogBlocking({
                try self.repository.fetchRecycledFileThumbnailGenerationContext(
                    assetID: assetID
                )
            }), context.isEligibleForGeneration else {
                throw DerivedImageError.derivedAssetIneligible
            }
            let request = DerivedImageRequest(
                assetID: assetID,
                variant: .gridRegular,
                persistence: .required
            )
            let key = DerivedImageInFlightCoordinator.DerivedImageCacheKey(
                assetID: assetID,
                contentRevision: context.contentRevision,
                representationVersion: DerivedImageRepresentationVersion.production,
                variant: request.variant,
                persistence: request.persistence
            )
            let payload = try await inFlight.run(key: key) { [self] in
                try await loadOrGenerateRecycledFileThumbnailInternal(
                    request: request,
                    context: context,
                    quarantineRootURL: quarantineRootURL
                )
            }
            return payload.encodedBytes
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as DerivedImageError {
            throw error
        } catch DerivedImageSecureIOError.unsafePath {
            throw DerivedImageError.derivedCacheUnsafePath
        } catch {
            throw DerivedImageError.derivedCachePersistenceFailed
        }
    }

    func loadCached(_ request: DerivedImageRequest) async throws -> DerivedImagePayload? {
        await operationGate.beginAccess()
        defer { operationGate.endAccess() }
        do {
            guard let snapshot = try await catalogBlocking({
                try self.repository.fetchLoadSnapshot(
                    assetID: request.assetID,
                    representationVersion: DerivedImageRepresentationVersion.production,
                    variant: request.variant
                )
            }), let entry = snapshot.entry
            else {
                return nil
            }
            let session = try store.ensureLayout()
            defer { session.closeHandles() }
            switch try await validateHitAsync(entry: entry, session: session) {
            case let .valid(payload):
                return payload
            case let .invalid(candidate):
                try await catalogBlocking { try self.repository.deleteEntry(id: candidate.id) }
                _ = try? store.deleteObjectDuringEviction(
                    entryID: candidate.id,
                    format: candidate.storageFormat,
                    session: session
                )
                return nil
            }
        } catch let error as DerivedImageError {
            throw error
        } catch DerivedImageSecureIOError.unsafePath {
            throw DerivedImageError.derivedCacheUnsafePath
        } catch {
            throw DerivedImageError.derivedCachePersistenceFailed
        }
    }

    func loadDownloadedPreview(assetID: UUID) throws -> Data? {
        try loadDownloadedPreview(assetID: assetID, contentRevision: nil)
    }

    func loadDownloadedPreview(assetID: UUID, contentRevision: Int?) throws -> Data? {
        try loadCachedPhotoImage(assetID: assetID, variant: .preview, contentRevision: contentRevision)
    }

    func loadPhotoThumbnail(assetID: UUID) throws -> Data? {
        try loadPhotoThumbnail(assetID: assetID, contentRevision: nil)
    }

    func loadPhotoThumbnail(assetID: UUID, contentRevision: Int?) throws -> Data? {
        try loadCachedPhotoImage(assetID: assetID, variant: .gridRegular, contentRevision: contentRevision)
    }

    func loadPhotoOriginalAspectThumbnail(assetID: UUID) throws -> Data? {
        try loadPhotoOriginalAspectThumbnail(assetID: assetID, contentRevision: nil)
    }

    func loadPhotoOriginalAspectThumbnail(assetID: UUID, contentRevision: Int?) throws -> Data? {
        try loadCachedPhotoImage(assetID: assetID, variant: .gridOriginal, contentRevision: contentRevision)
    }

    private func loadCachedPhotoImage(
        assetID: UUID,
        variant: DerivedImageVariant,
        contentRevision: Int?
    ) throws -> Data? {
        operationGate.beginSynchronousAccess()
        defer { operationGate.endAccess() }
        do {
            guard let snapshot = try repository.fetchLoadSnapshot(
                assetID: assetID,
                representationVersion: DerivedImageRepresentationVersion.production,
                variant: variant
            ) else {
                return nil
            }
            var entry = snapshot.entry
            if entry == nil, contentRevision == nil {
                entry = try repository.fetchLatestRecycledPhotosEntry(
                    assetID: assetID,
                    representationVersion: DerivedImageRepresentationVersion.production,
                    variant: variant
                )
            }
            guard let entry,
                  contentRevision == nil || entry.contentRevision == contentRevision
            else { return nil }
            let session = try store.ensureLayout()
            defer { session.closeHandles() }
            switch try validateHit(entry: entry, session: session) {
            case let .valid(payload):
                return payload.encodedBytes
            case let .invalid(candidate):
                try repository.deleteEntry(id: candidate.id)
                _ = try? store.deleteObjectDuringEviction(
                    entryID: candidate.id,
                    format: candidate.storageFormat,
                    session: session
                )
                return nil
            }
        } catch let error as DerivedImageError {
            throw error
        } catch DerivedImageSecureIOError.unsafePath {
            throw DerivedImageError.derivedCacheUnsafePath
        } catch {
            throw DerivedImageError.derivedCachePersistenceFailed
        }
    }

    func storeDownloadedPreview(assetID: UUID, sourceBytes: Data) async throws -> Data {
        try await storeDownloadedPreview(assetID: assetID, sourceBytes: sourceBytes, contentRevision: nil)
    }

    func storeDownloadedPreview(
        assetID: UUID,
        sourceBytes: Data,
        contentRevision: Int?
    ) async throws -> Data {
        try await storePhotoImage(
            assetID: assetID,
            sourceBytes: sourceBytes,
            contentRevision: contentRevision,
            variant: .preview,
            usesDownloadedPreviewQuota: true
        )
    }

    func storePhotoThumbnail(assetID: UUID, sourceBytes: Data) async throws -> Data {
        try await storePhotoThumbnail(assetID: assetID, sourceBytes: sourceBytes, contentRevision: nil)
    }

    func storePhotoThumbnail(
        assetID: UUID,
        sourceBytes: Data,
        contentRevision: Int?
    ) async throws -> Data {
        try await storePhotoImage(
            assetID: assetID,
            sourceBytes: sourceBytes,
            contentRevision: contentRevision,
            variant: .gridRegular,
            usesDownloadedPreviewQuota: false
        )
    }

    func storePhotoOriginalAspectThumbnail(assetID: UUID, sourceBytes: Data) async throws -> Data {
        try await storePhotoOriginalAspectThumbnail(assetID: assetID, sourceBytes: sourceBytes, contentRevision: nil)
    }

    func storePhotoOriginalAspectThumbnail(
        assetID: UUID,
        sourceBytes: Data,
        contentRevision: Int?
    ) async throws -> Data {
        try await storePhotoImage(
            assetID: assetID,
            sourceBytes: sourceBytes,
            contentRevision: contentRevision,
            variant: .gridOriginal,
            usesDownloadedPreviewQuota: false
        )
    }

    private func storePhotoImage(
        assetID: UUID,
        sourceBytes: Data,
        contentRevision: Int?,
        variant: DerivedImageVariant,
        usesDownloadedPreviewQuota: Bool
    ) async throws -> Data {
        await operationGate.beginAccess()
        defer { operationGate.endAccess() }
        do {
            guard let lookup = try await catalogBlocking({
                try self.repository.fetchCacheLookupContext(assetID: assetID)
            }) else {
                throw DerivedImageError.derivedAssetNotFound
            }
            guard lookup.isEligibleForDownloadedPreview else {
                throw DerivedImageError.derivedAssetIneligible
            }
            if let contentRevision, lookup.contentRevision != contentRevision {
                throw DerivedImageError.derivedSourceChanged
            }
            return try await storePhotoImageInternal(
                sourceBytes: sourceBytes,
                lookup: lookup,
                variant: variant,
                usesDownloadedPreviewQuota: usesDownloadedPreviewQuota
            )
        } catch let error as DerivedImageError {
            throw error
        } catch DerivedImageSecureIOError.unsafePath {
            throw DerivedImageError.derivedCacheUnsafePath
        } catch {
            throw DerivedImageError.derivedCachePersistenceFailed
        }
    }

    func performMaintenance() async throws -> DerivedImageMaintenanceResult {
        try await operationGate.withMaintenance {
            try self.performMaintenanceInternal()
        }
    }

    func cacheUsage() throws -> DerivedImageCacheUsage {
        do {
            return try repository.registeredUsage()
        } catch let error as DerivedImageError {
            throw error
        } catch {
            throw DerivedImageError.derivedCachePersistenceFailed
        }
    }

    func clearCache() async throws -> DerivedImageCacheClearResult {
        try await operationGate.withMaintenance {
            try self.clearCacheInternal()
        }
    }

    private func loadOrGenerateInternal(
        request: DerivedImageRequest,
        snapshot: DerivedImageCacheLoadSnapshot
    ) async throws -> DerivedImagePayload {
        try Task.checkCancellation()
        let session = try store.ensureLayout()
        defer { session.closeHandles() }

        var replacementCandidate: DerivedImageCacheEntryRow?
        if let entry = snapshot.entry {
            switch try await validateHitAsync(entry: entry, session: session) {
            case let .valid(payload):
                return payload
            case let .invalid(candidate):
                replacementCandidate = candidate
            }
        }

        try Task.checkCancellation()
        guard let generation = try await catalogBlocking({
            try self.repository.fetchGenerationSnapshot(
                assetID: request.assetID,
                representationVersion: DerivedImageRepresentationVersion.production
            )
        }) else {
            throw DerivedImageError.derivedAssetIneligible
        }
        // A previous identical request can publish after this caller captured
        // its hot-path snapshot but before it became the in-flight owner. Reuse
        // that exact entry from the already-required cold snapshot instead of
        // decoding the source a second time.
        if let refreshedEntry = generation.entry(for: request.variant),
           refreshedEntry.id != snapshot.entry?.id
        {
            switch try await validateHitAsync(entry: refreshedEntry, session: session) {
            case let .valid(payload):
                return payload
            case let .invalid(candidate):
                replacementCandidate = candidate
            }
        }
        let context = generation.context
        guard context.isEligibleForGeneration else {
            throw DerivedImageError.derivedAssetIneligible
        }

        // Prefer deriving grid thumbnails from an already-cached preview on SSD.
        // Folder sources on spinning disks often have preview hits from inspector
        // browsing while gridRegular is still cold; re-reading originals from HDD
        // for every visible cell stalls the grid behind a tiny concurrency gate.
        if let derived = try await materializeFromCachedLargerVariantIfPossible(
            request: request,
            context: context,
            cachedEntries: generation.entries,
            session: session,
            replacementCandidate: replacementCandidate
        ) {
            return derived
        }

        return try await generateFresh(
            request: request,
            context: context,
            session: session,
            replacementCandidate: replacementCandidate
        )
    }

    private func loadOrGenerateRecycledFileThumbnailInternal(
        request: DerivedImageRequest,
        context: RecycledFileThumbnailGenerationContext,
        quarantineRootURL: URL
    ) async throws -> DerivedImagePayload {
        try Task.checkCancellation()
        let session = try store.ensureLayout()
        defer { session.closeHandles() }

        var replacementCandidate: DerivedImageCacheEntryRow?
        if let entry = try await catalogBlocking({
            try self.repository.fetchEntry(
                assetID: context.assetID,
                contentRevision: context.contentRevision,
                representationVersion: DerivedImageRepresentationVersion.production,
                variant: request.variant
            )
        }) {
            switch try await validateHitAsync(entry: entry, session: session) {
            case let .valid(payload):
                return payload
            case let .invalid(candidate):
                replacementCandidate = candidate
            }
        }

        return try await generateRecycledFileThumbnail(
            request: request,
            context: context,
            quarantineRootURL: quarantineRootURL,
            session: session,
            replacementCandidate: replacementCandidate
        )
    }

    /// Builds a smaller grid variant from a larger cached derived image without
    /// touching the original source file (no security-scope / HDD read).
    private func materializeFromCachedLargerVariantIfPossible(
        request: DerivedImageRequest,
        context: DerivedImageAssetGenerationContext,
        cachedEntries: [DerivedImageCacheEntryRow],
        session: DerivedImageAnchoredCacheSession,
        replacementCandidate: DerivedImageCacheEntryRow?
    ) async throws -> DerivedImagePayload? {
        let donorVariants: [DerivedImageVariant]
        switch request.variant {
        case .gridSmall:
            donorVariants = [.gridRegular, .gridOriginal, .preview]
        case .gridRegular:
            donorVariants = [.preview]
        case .gridOriginal:
            donorVariants = [.preview]
        case .preview:
            return nil
        }

        for donorVariant in donorVariants {
            guard let entry = cachedEntries.first(where: { $0.variant == donorVariant }) else {
                continue
            }

            switch try await validateHitAsync(entry: entry, session: session) {
            case let .valid(payload):
                return try await publishRenderedVariant(
                    sourceBytes: payload.encodedBytes,
                    request: request,
                    context: context,
                    session: session,
                    replacementCandidate: replacementCandidate
                )
            case let .invalid(candidate):
                try await catalogBlocking { try self.repository.deleteEntry(id: candidate.id) }
                _ = try? store.deleteObjectDuringEviction(
                    entryID: candidate.id,
                    format: candidate.storageFormat,
                    session: session
                )
            }
        }
        return nil
    }

    private func publishRenderedVariant(
        sourceBytes: Data,
        request: DerivedImageRequest,
        context: DerivedImageAssetGenerationContext,
        session: DerivedImageAnchoredCacheSession,
        replacementCandidate: DerivedImageCacheEntryRow?
    ) async throws -> DerivedImagePayload {
        try Task.checkCancellation()
        let stagingName = DerivedImageCachePathLayout.stagingFileName()
        operationGate.beginGeneration(stagingName: stagingName)
        defer { operationGate.endGeneration(stagingName: stagingName) }

        let artifact = try renderer.render(sourceBytes: sourceBytes, variant: request.variant)
        try Task.checkCancellation()
        guard artifact.byteSize > 0 else {
            throw DerivedImageError.derivedEncodeFailed
        }
        guard let incomingBytes = UInt64(exactly: artifact.byteSize) else {
            throw DerivedImageError.derivedInsufficientSpace
        }
        if request.persistence == .memoryOnly {
            return DerivedImagePayload(
                entryID: UUID(),
                assetID: context.assetID,
                contentRevision: context.contentRevision,
                representationVersion: DerivedImageRepresentationVersion.production,
                variant: request.variant,
                storageFormat: artifact.storageFormat,
                pixelWidth: artifact.pixelWidth,
                pixelHeight: artifact.pixelHeight,
                encodedBytes: artifact.bytes,
                origin: .memoryOnly
            )
        }
        do {
            try await evictIfNeeded(incomingBytes: incomingBytes, session: session)
        } catch DerivedImageError.derivedInsufficientSpace
            where request.persistence == .memoryFallbackAllowed
        {
            return DerivedImagePayload(
                entryID: UUID(),
                assetID: context.assetID,
                contentRevision: context.contentRevision,
                representationVersion: DerivedImageRepresentationVersion.production,
                variant: request.variant,
                storageFormat: artifact.storageFormat,
                pixelWidth: artifact.pixelWidth,
                pixelHeight: artifact.pixelHeight,
                encodedBytes: artifact.bytes,
                origin: .memoryOnly
            )
        }

        try Task.checkCancellation()
        if faultInjector.shouldFault(at: .dbPublish) {
            throw DerivedImageError.derivedCachePersistenceFailed
        }

        let entryID = UUID()
        _ = try store.publish(
            artifact: artifact,
            entryID: entryID,
            stagingName: stagingName,
            session: session
        )

        finalPublishCheckpoint.blockAfterFinalObjectPublished(
            entryID: entryID,
            storageFormat: artifact.storageFormat,
            stagingName: stagingName
        )

        let nowMs = clock.nowMs
        let entry = DerivedImageCacheEntryRow(
            id: entryID,
            assetID: context.assetID,
            contentRevision: context.contentRevision,
            representationVersion: DerivedImageRepresentationVersion.production,
            variant: request.variant,
            storageFormat: artifact.storageFormat,
            pixelWidth: artifact.pixelWidth,
            pixelHeight: artifact.pixelHeight,
            byteSize: artifact.byteSize,
            encodedSHA256: artifact.sha256,
            createdAtMs: nowMs,
            lastAccessedAtMs: nowMs
        )

        let outcome = try await catalogBlocking {
            try self.repository.publishEntryReplacingKey(
                entry: entry,
                expected: context,
                replacementCandidateID: replacementCandidate?.id
            )
        }
        switch outcome {
        case .sourceChanged:
            _ = try? store.deleteObjectDuringEviction(
                entryID: entryID,
                format: artifact.storageFormat,
                session: session
            )
            throw DerivedImageError.derivedSourceChanged
        case let .lostRaceToExisting(winner):
            _ = try? store.deleteObjectDuringEviction(
                entryID: entryID,
                format: artifact.storageFormat,
                session: session
            )
            switch try await validateHitAsync(entry: winner, session: session) {
            case let .valid(payload):
                return payload
            case let .invalid(candidate):
                return try await publishRenderedVariant(
                    sourceBytes: sourceBytes,
                    request: request,
                    context: context,
                    session: session,
                    replacementCandidate: candidate
                )
            }
        case let .published(replacedEntry):
            if let replacedEntry {
                let shouldFaultOldDelete = faultInjector.shouldFault(at: .oldObjectDelete)
                if !shouldFaultOldDelete {
                    try? session.deleteObject(
                        entryID: replacedEntry.id,
                        format: replacedEntry.storageFormat
                    )
                }
            }
            return DerivedImagePayload(
                entryID: entry.id,
                assetID: entry.assetID,
                contentRevision: entry.contentRevision,
                representationVersion: entry.representationVersion,
                variant: entry.variant,
                storageFormat: entry.storageFormat,
                pixelWidth: entry.pixelWidth,
                pixelHeight: entry.pixelHeight,
                encodedBytes: artifact.bytes,
                origin: .generated
            )
        }
    }

    private func storePhotoImageInternal(
        sourceBytes: Data,
        lookup: DerivedImageCacheLookupContext,
        variant: DerivedImageVariant,
        usesDownloadedPreviewQuota: Bool
    ) async throws -> Data {
        let session = try store.ensureLayout()
        defer { session.closeHandles() }

        var replacementCandidate: DerivedImageCacheEntryRow?
        if let entry = try await catalogBlocking({
            try self.repository.fetchEntry(
                assetID: lookup.assetID,
                contentRevision: lookup.contentRevision,
                representationVersion: DerivedImageRepresentationVersion.production,
                variant: variant
            )
        }) {
            switch try await validateHitAsync(entry: entry, session: session) {
            case let .valid(payload):
                return payload.encodedBytes
            case let .invalid(candidate):
                replacementCandidate = candidate
            }
        }

        let artifact = try renderer.render(sourceBytes: sourceBytes, variant: variant)
        guard artifact.byteSize > 0 else {
            throw DerivedImageError.derivedEncodeFailed
        }
        guard let incomingBytes = UInt64(exactly: artifact.byteSize) else {
            return artifact.bytes
        }
        guard !usesDownloadedPreviewQuota || incomingBytes <= downloadedPreviewQuotaBytes else {
            return artifact.bytes
        }

        do {
            if usesDownloadedPreviewQuota {
                try await evictDownloadedPreviewsIfNeeded(incomingBytes: incomingBytes, session: session)
            }
            try await evictIfNeeded(incomingBytes: incomingBytes, session: session)
        } catch DerivedImageError.derivedInsufficientSpace {
            return artifact.bytes
        }

        return try await publishPhotoImage(
            artifact: artifact,
            lookup: lookup,
            variant: variant,
            session: session,
            replacementCandidate: replacementCandidate
        )
    }

    private func publishPhotoImage(
        artifact: DerivedImageEncodedArtifact,
        lookup: DerivedImageCacheLookupContext,
        variant: DerivedImageVariant,
        session: DerivedImageAnchoredCacheSession,
        replacementCandidate: DerivedImageCacheEntryRow?
    ) async throws -> Data {
        let stagingName = DerivedImageCachePathLayout.stagingFileName()
        operationGate.beginGeneration(stagingName: stagingName)
        defer { operationGate.endGeneration(stagingName: stagingName) }

        if faultInjector.shouldFault(at: .dbPublish) {
            throw DerivedImageError.derivedCachePersistenceFailed
        }
        let entryID = UUID()
        _ = try store.publish(
            artifact: artifact,
            entryID: entryID,
            stagingName: stagingName,
            session: session
        )
        finalPublishCheckpoint.blockAfterFinalObjectPublished(
            entryID: entryID,
            storageFormat: artifact.storageFormat,
            stagingName: stagingName
        )

        let nowMs = clock.nowMs
        let entry = DerivedImageCacheEntryRow(
            id: entryID,
            assetID: lookup.assetID,
            contentRevision: lookup.contentRevision,
            representationVersion: DerivedImageRepresentationVersion.production,
            variant: variant,
            storageFormat: artifact.storageFormat,
            pixelWidth: artifact.pixelWidth,
            pixelHeight: artifact.pixelHeight,
            byteSize: artifact.byteSize,
            encodedSHA256: artifact.sha256,
            createdAtMs: nowMs,
            lastAccessedAtMs: nowMs
        )
        let outcome = try await catalogBlocking {
            try self.repository.publishEntryReplacingKey(
                entry: entry,
                expected: lookup,
                replacementCandidateID: replacementCandidate?.id
            )
        }
        switch outcome {
        case .sourceChanged:
            _ = try? store.deleteObjectDuringEviction(
                entryID: entryID,
                format: artifact.storageFormat,
                session: session
            )
            throw DerivedImageError.derivedSourceChanged
        case let .lostRaceToExisting(winner):
            _ = try? store.deleteObjectDuringEviction(
                entryID: entryID,
                format: artifact.storageFormat,
                session: session
            )
            switch try await validateHitAsync(entry: winner, session: session) {
            case let .valid(payload):
                return payload.encodedBytes
            case let .invalid(candidate):
                return try await publishPhotoImage(
                    artifact: artifact,
                    lookup: lookup,
                    variant: variant,
                    session: session,
                    replacementCandidate: candidate
                )
            }
        case let .published(replacedEntry):
            if let replacedEntry,
               !faultInjector.shouldFault(at: .oldObjectDelete)
            {
                _ = try? session.deleteObject(entryID: replacedEntry.id, format: replacedEntry.storageFormat)
            }
            return artifact.bytes
        }
    }

    private func validateHit(
        entry: DerivedImageCacheEntryRow,
        session: DerivedImageAnchoredCacheSession
    ) throws -> HitValidationResult {
        guard let bytes = try store.readObjectBytes(entry: entry, session: session) else {
            return .invalid(candidate: entry)
        }
        guard try renderer.validateStoredBytes(bytes, entry: entry) else {
            return .invalid(candidate: entry)
        }
        let nowMs = clock.nowMs
        if DerivedImageLRUTouchPolicy.shouldTouch(
            lastAccessedAtMs: entry.lastAccessedAtMs,
            nowMs: nowMs
        ) {
            try repository.touchEntry(id: entry.id, accessedAtMs: nowMs)
        }
        return .valid(
            DerivedImagePayload(
                entryID: entry.id,
                assetID: entry.assetID,
                contentRevision: entry.contentRevision,
                representationVersion: entry.representationVersion,
                variant: entry.variant,
                storageFormat: entry.storageFormat,
                pixelWidth: entry.pixelWidth,
                pixelHeight: entry.pixelHeight,
                encodedBytes: bytes,
                origin: .cacheHit
            )
        )
    }

    private func validateHitAsync(
        entry: DerivedImageCacheEntryRow,
        session: DerivedImageAnchoredCacheSession
    ) async throws -> HitValidationResult {
        try await catalogBlocking {
            try self.validateHit(entry: entry, session: session)
        }
    }

    private func catalogBlocking<T: Sendable>(
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await CatalogBlockingExecutor.shared.run(
            priority: .utility,
            operation
        )
    }

    private func generateRecycledFileThumbnail(
        request: DerivedImageRequest,
        context: RecycledFileThumbnailGenerationContext,
        quarantineRootURL: URL,
        session: DerivedImageAnchoredCacheSession,
        replacementCandidate: DerivedImageCacheEntryRow? = nil
    ) async throws -> DerivedImagePayload {
        let stagingName = DerivedImageCachePathLayout.stagingFileName()
        operationGate.beginGeneration(stagingName: stagingName)
        defer { operationGate.endGeneration(stagingName: stagingName) }

        let artifact: DerivedImageEncodedArtifact
        do {
            let generateFromQuarantine = { () throws -> DerivedImageEncodedArtifact in
                try Task.checkCancellation()
                switch context.mediaKind {
                case .image:
                    let initial = try self.sourceReader.readSourceBytes(
                        rootURL: quarantineRootURL,
                        relativePath: context.quarantineRelativePath
                    )
                    try Task.checkCancellation()
                    guard context.matchesHandleFacts(initial.initialFingerprint),
                          initial.preHandleFstat.sizeBytes == initial.postHandleFstat.sizeBytes,
                          initial.preHandleFstat.modifiedAtNs
                            == initial.postHandleFstat.modifiedAtNs,
                          initial.initialFingerprint.resourceID == initial.postResourceID
                    else {
                        throw DerivedImageError.derivedSourceChanged
                    }
                    if let source = CGImageSourceCreateWithData(initial.bytes as CFData, nil),
                       let actualUTI = CGImageSourceGetType(source) as String?,
                       !ApprovedSourceMediaTypes.isCompatibleObservedMediaType(
                           actualUTI,
                           expected: context.mediaType
                       )
                    {
                        throw DerivedImageError.derivedSourceChanged
                    }
                    let rendered = try self.renderer.render(
                        sourceBytes: initial.bytes,
                        variant: request.variant,
                        expectedMediaType: context.mediaType
                    )
                    let reopened = try self.sourceReader.reopenedLocatorFingerprint(
                        rootURL: quarantineRootURL,
                        relativePath: context.quarantineRelativePath
                    )
                    guard context.matchesHandleFacts(reopened) else {
                        throw DerivedImageError.derivedSourceChanged
                    }
                    return rendered
                case .video:
                    guard let durationMs = context.durationMs, durationMs > 0 else {
                        throw DerivedImageError.derivedAssetIneligible
                    }
                    return try self.sourceReader.withOpenSourceFileDescriptorURL(
                        rootURL: quarantineRootURL,
                        relativePath: context.quarantineRelativePath
                    ) { sourceURL, initialFingerprint in
                        guard context.matchesHandleFacts(initialFingerprint) else {
                            throw DerivedImageError.derivedSourceChanged
                        }
                        let posterBytes = try self.videoPosterGenerator.makePosterBytes(
                            sourceFileDescriptorURL: sourceURL,
                            mediaType: context.mediaType,
                            durationMs: durationMs,
                            maximumPixelSize: DerivedImageRenderer.thumbnailMaxPixelSize(
                                for: request.variant
                            )
                        )
                        try Task.checkCancellation()
                        return try self.renderer.render(
                            sourceBytes: posterBytes,
                            variant: request.variant,
                            expectedMediaType: UTType.png.identifier
                        )
                    }
                }
            }
            if let interactiveIOGate {
                artifact = try interactiveIOGate.withBackgroundWork(generateFromQuarantine)
            } else {
                artifact = try generateFromQuarantine()
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch DerivedImageSecureIOError.ioFailure {
            throw DerivedImageError.derivedSourceUnavailable
        } catch DerivedImageSecureIOError.unsafePath {
            throw DerivedImageError.derivedSourceChanged
        } catch let error as DerivedImageError {
            throw error
        } catch {
            throw DerivedImageError.derivedCachePersistenceFailed
        }

        try Task.checkCancellation()
        guard artifact.byteSize > 0 else {
            throw DerivedImageError.derivedEncodeFailed
        }
        guard let incomingBytes = UInt64(exactly: artifact.byteSize) else {
            throw DerivedImageError.derivedInsufficientSpace
        }
        try await evictIfNeeded(incomingBytes: incomingBytes, session: session)

        try Task.checkCancellation()
        if faultInjector.shouldFault(at: .dbPublish) {
            throw DerivedImageError.derivedCachePersistenceFailed
        }
        let entryID = UUID()
        _ = try store.publish(
            artifact: artifact,
            entryID: entryID,
            stagingName: stagingName,
            session: session
        )
        finalPublishCheckpoint.blockAfterFinalObjectPublished(
            entryID: entryID,
            storageFormat: artifact.storageFormat,
            stagingName: stagingName
        )

        let nowMs = clock.nowMs
        let entry = DerivedImageCacheEntryRow(
            id: entryID,
            assetID: context.assetID,
            contentRevision: context.contentRevision,
            representationVersion: DerivedImageRepresentationVersion.production,
            variant: request.variant,
            storageFormat: artifact.storageFormat,
            pixelWidth: artifact.pixelWidth,
            pixelHeight: artifact.pixelHeight,
            byteSize: artifact.byteSize,
            encodedSHA256: artifact.sha256,
            createdAtMs: nowMs,
            lastAccessedAtMs: nowMs
        )
        let outcome = try await catalogBlocking {
            try self.repository.publishEntryReplacingKey(
                entry: entry,
                expected: context,
                replacementCandidateID: replacementCandidate?.id
            )
        }
        switch outcome {
        case .sourceChanged:
            _ = try? store.deleteObjectDuringEviction(
                entryID: entryID,
                format: artifact.storageFormat,
                session: session
            )
            throw DerivedImageError.derivedSourceChanged
        case let .lostRaceToExisting(winner):
            _ = try? store.deleteObjectDuringEviction(
                entryID: entryID,
                format: artifact.storageFormat,
                session: session
            )
            switch try await validateHitAsync(entry: winner, session: session) {
            case let .valid(payload):
                return payload
            case let .invalid(candidate):
                return try await generateRecycledFileThumbnail(
                    request: request,
                    context: context,
                    quarantineRootURL: quarantineRootURL,
                    session: session,
                    replacementCandidate: candidate
                )
            }
        case let .published(replacedEntry):
            if let replacedEntry,
               !faultInjector.shouldFault(at: .oldObjectDelete)
            {
                _ = try? session.deleteObject(
                    entryID: replacedEntry.id,
                    format: replacedEntry.storageFormat
                )
            }
            return DerivedImagePayload(
                entryID: entry.id,
                assetID: entry.assetID,
                contentRevision: entry.contentRevision,
                representationVersion: entry.representationVersion,
                variant: entry.variant,
                storageFormat: entry.storageFormat,
                pixelWidth: entry.pixelWidth,
                pixelHeight: entry.pixelHeight,
                encodedBytes: artifact.bytes,
                origin: .generated
            )
        }
    }

    private func generateFresh(
        request: DerivedImageRequest,
        context: DerivedImageAssetGenerationContext,
        session: DerivedImageAnchoredCacheSession,
        replacementCandidate: DerivedImageCacheEntryRow? = nil
    ) async throws -> DerivedImagePayload {
        let stagingName = DerivedImageCachePathLayout.stagingFileName()
        operationGate.beginGeneration(stagingName: stagingName)
        defer { operationGate.endGeneration(stagingName: stagingName) }

        let artifact: DerivedImageEncodedArtifact
        do {
            let generateFromSource: @Sendable () throws -> DerivedImageEncodedArtifact = {
                try Task.checkCancellation()
                return try self.sourceAccess.withActiveSourceRootURL(sourceID: context.sourceID) { rootURL in
                    switch context.mediaKind {
                    case .image:
                        let initial = try self.sourceReader.readSourceBytes(
                            rootURL: rootURL,
                            relativePath: context.relativePath
                        )
                        try Task.checkCancellation()
                        guard context.matchesHandleFacts(initial.initialFingerprint) else {
                            throw DerivedImageError.derivedSourceChanged
                        }
                        guard initial.preHandleFstat.sizeBytes == initial.postHandleFstat.sizeBytes,
                              initial.preHandleFstat.modifiedAtNs
                                == initial.postHandleFstat.modifiedAtNs,
                              initial.initialFingerprint.resourceID == initial.postResourceID
                        else {
                            throw DerivedImageError.derivedSourceChanged
                        }
                        if let source = CGImageSourceCreateWithData(initial.bytes as CFData, nil),
                           let actualUTI = CGImageSourceGetType(source) as String?,
                           !ApprovedSourceMediaTypes.isCompatibleObservedMediaType(
                               actualUTI,
                               expected: context.mediaType
                           )
                        {
                            throw DerivedImageError.derivedSourceChanged
                        }
                        let rendered = try self.renderer.render(
                            sourceBytes: initial.bytes,
                            variant: request.variant,
                            expectedMediaType: context.mediaType
                        )
                        let reopened = try self.sourceReader.reopenedLocatorFingerprint(
                            rootURL: rootURL,
                            relativePath: context.relativePath
                        )
                        guard context.matches(reopened) else {
                            throw DerivedImageError.derivedSourceChanged
                        }
                        return rendered
                    case .video:
                        guard let durationMs = context.durationMs, durationMs > 0 else {
                            throw DerivedImageError.derivedAssetIneligible
                        }
                        return try self.sourceReader.withOpenSourceFileDescriptorURL(
                            rootURL: rootURL,
                            relativePath: context.relativePath
                        ) { sourceURL, initialFingerprint in
                            guard context.matchesHandleFacts(initialFingerprint) else {
                                throw DerivedImageError.derivedSourceChanged
                            }
                            let posterBytes = try self.videoPosterGenerator.makePosterBytes(
                                sourceFileDescriptorURL: sourceURL,
                                mediaType: context.mediaType,
                                durationMs: durationMs,
                                maximumPixelSize: DerivedImageRenderer.thumbnailMaxPixelSize(
                                    for: request.variant
                                )
                            )
                            try Task.checkCancellation()
                            return try self.renderer.render(
                                sourceBytes: posterBytes,
                                variant: request.variant,
                                expectedMediaType: UTType.png.identifier
                            )
                        }
                    }
                }
            }
            artifact = try await DerivedImageGenerationBudget.shared.run(
                estimatedBytes: DerivedImageGenerationBudget.estimatedBytes(
                    kind: context.mediaKind, mediaType: context.mediaType,
                    fileBytes: context.fingerprintSizeBytes)
            ) {
                if let interactiveIOGate {
                    return try interactiveIOGate.withBackgroundWork(generateFromSource)
                }
                return try generateFromSource()
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as FolderReconcileHandlerError {
            switch error {
            case .authorizationRequired:
                throw DerivedImageError.derivedAuthorizationRequired
            case .sourceUnavailable, .enumerationIncomplete:
                throw DerivedImageError.derivedSourceUnavailable
            }
        } catch DerivedImageSecureIOError.ioFailure {
            throw DerivedImageError.derivedSourceUnavailable
        } catch DerivedImageSecureIOError.unsafePath {
            throw DerivedImageError.derivedSourceChanged
        } catch let error as DerivedImageError {
            throw error
        } catch {
            throw DerivedImageError.derivedCachePersistenceFailed
        }

        try Task.checkCancellation()
        guard artifact.byteSize > 0 else {
            throw DerivedImageError.derivedEncodeFailed
        }
        guard let incomingBytes = UInt64(exactly: artifact.byteSize) else {
            throw DerivedImageError.derivedInsufficientSpace
        }
        if request.persistence == .memoryOnly {
            return DerivedImagePayload(
                entryID: UUID(),
                assetID: context.assetID,
                contentRevision: context.contentRevision,
                representationVersion: DerivedImageRepresentationVersion.production,
                variant: request.variant,
                storageFormat: artifact.storageFormat,
                pixelWidth: artifact.pixelWidth,
                pixelHeight: artifact.pixelHeight,
                encodedBytes: artifact.bytes,
                origin: .memoryOnly
            )
        }
        do {
            try await evictIfNeeded(incomingBytes: incomingBytes, session: session)
        } catch DerivedImageError.derivedInsufficientSpace
            where request.persistence == .memoryFallbackAllowed
        {
            return DerivedImagePayload(
                entryID: UUID(),
                assetID: context.assetID,
                contentRevision: context.contentRevision,
                representationVersion: DerivedImageRepresentationVersion.production,
                variant: request.variant,
                storageFormat: artifact.storageFormat,
                pixelWidth: artifact.pixelWidth,
                pixelHeight: artifact.pixelHeight,
                encodedBytes: artifact.bytes,
                origin: .memoryOnly
            )
        }

        try Task.checkCancellation()
        if faultInjector.shouldFault(at: .dbPublish) {
            throw DerivedImageError.derivedCachePersistenceFailed
        }

        let entryID = UUID()
        _ = try store.publish(
            artifact: artifact,
            entryID: entryID,
            stagingName: stagingName,
            session: session
        )

        finalPublishCheckpoint.blockAfterFinalObjectPublished(
            entryID: entryID,
            storageFormat: artifact.storageFormat,
            stagingName: stagingName
        )

        let nowMs = clock.nowMs
        let entry = DerivedImageCacheEntryRow(
            id: entryID,
            assetID: context.assetID,
            contentRevision: context.contentRevision,
            representationVersion: DerivedImageRepresentationVersion.production,
            variant: request.variant,
            storageFormat: artifact.storageFormat,
            pixelWidth: artifact.pixelWidth,
            pixelHeight: artifact.pixelHeight,
            byteSize: artifact.byteSize,
            encodedSHA256: artifact.sha256,
            createdAtMs: nowMs,
            lastAccessedAtMs: nowMs
        )

        let outcome = try await catalogBlocking {
            try self.repository.publishEntryReplacingKey(
                entry: entry,
                expected: context,
                replacementCandidateID: replacementCandidate?.id
            )
        }
        switch outcome {
        case .sourceChanged:
            try? store.deleteObjectDuringEviction(entryID: entryID, format: artifact.storageFormat, session: session)
            throw DerivedImageError.derivedSourceChanged
        case let .lostRaceToExisting(winner):
            try? store.deleteObjectDuringEviction(entryID: entryID, format: artifact.storageFormat, session: session)
            switch try await validateHitAsync(entry: winner, session: session) {
            case let .valid(payload):
                return payload
            case let .invalid(candidate):
                return try await generateFresh(
                    request: request,
                    context: context,
                    session: session,
                    replacementCandidate: candidate
                )
            }
        case let .published(replacedEntry):
            if let replacedEntry {
                let shouldFaultOldDelete = faultInjector.shouldFault(at: .oldObjectDelete)
                if !shouldFaultOldDelete {
                    try? session.deleteObject(entryID: replacedEntry.id, format: replacedEntry.storageFormat)
                }
            }
            return DerivedImagePayload(
                entryID: entry.id,
                assetID: entry.assetID,
                contentRevision: entry.contentRevision,
                representationVersion: entry.representationVersion,
                variant: entry.variant,
                storageFormat: entry.storageFormat,
                pixelWidth: entry.pixelWidth,
                pixelHeight: entry.pixelHeight,
                encodedBytes: artifact.bytes,
                origin: .generated
            )
        }
    }

    private func evictIfNeeded(
        incomingBytes: UInt64,
        session: DerivedImageAnchoredCacheSession
    ) async throws {
        while true {
            let facts = try requireVolumeFacts(at: store.versionRoot)
            if try hasCapacity(facts: facts, incomingBytes: incomingBytes) {
                return
            }
            let performedReclaim = try await evictionCoordinator.run { [self] in
                try await evictUntilCapacityAvailable(
                    incomingBytes: incomingBytes,
                    initialFacts: facts,
                    session: session
                )
            }
            if performedReclaim { return }
        }
    }

    private func evictUntilCapacityAvailable(
        incomingBytes: UInt64,
        initialFacts: DerivedImageVolumeFacts,
        session: DerivedImageAnchoredCacheSession
    ) async throws {
        var facts = initialFacts
        while !(try hasCapacity(facts: facts, incomingBytes: incomingBytes)) {
            let candidates = try await catalogBlocking {
                try self.repository.lruEntries(limit: 128)
            }
            guard !candidates.isEmpty else {
                throw DerivedImageError.derivedInsufficientSpace
            }

            for victim in candidates {
                try await catalogBlocking { try self.repository.deleteEntry(id: victim.id) }
                let objectDeleted = (try? store.deleteObjectDuringEviction(
                    entryID: victim.id,
                    format: victim.storageFormat,
                    session: session
                )) != nil
                if objectDeleted {
                    facts = try requireVolumeFacts(at: store.versionRoot)
                    if try hasCapacity(facts: facts, incomingBytes: incomingBytes) {
                        return
                    }
                }
            }
        }
    }

    private func hasCapacity(
        facts: DerivedImageVolumeFacts,
        incomingBytes: UInt64
    ) throws -> Bool {
        guard let reserve = DerivedImageQuotaPolicy.reserveBytes(
            totalVolumeBytes: facts.totalBytes
        ), let required = DerivedImageQuotaPolicy.adding(reserve, incomingBytes) else {
            throw DerivedImageError.derivedCapacityUnavailable
        }
        return facts.availableBytes >= required
    }

    private func evictDownloadedPreviewsIfNeeded(
        incomingBytes: UInt64,
        session: DerivedImageAnchoredCacheSession
    ) async throws {
        var published = try await catalogBlocking {
            try self.repository.downloadedPreviewByteTotal()
        }
        while true {
            guard let combined = DerivedImageQuotaPolicy.adding(published, incomingBytes) else {
                throw DerivedImageError.derivedInsufficientSpace
            }
            if combined <= downloadedPreviewQuotaBytes {
                return
            }
            let candidates = try await catalogBlocking {
                try self.repository.downloadedPreviewLRUEntries(limit: 128)
            }
            guard !candidates.isEmpty else {
                throw DerivedImageError.derivedInsufficientSpace
            }
            for victim in candidates {
                try await catalogBlocking { try self.repository.deleteEntry(id: victim.id) }
                if let victimBytes = UInt64(exactly: victim.byteSize),
                   let reduced = DerivedImageQuotaPolicy.subtracting(published, victimBytes)
                {
                    published = reduced
                }
                _ = try? store.deleteObjectDuringEviction(
                    entryID: victim.id,
                    format: victim.storageFormat,
                    session: session
                )
                guard let combined = DerivedImageQuotaPolicy.adding(published, incomingBytes) else {
                    throw DerivedImageError.derivedInsufficientSpace
                }
                if combined <= downloadedPreviewQuotaBytes { return }
            }
        }
    }

    private func requireVolumeFacts(at url: URL) throws -> DerivedImageVolumeFacts {
        do {
            guard let facts = try volumeReader.volumeFacts(at: url) else {
                throw DerivedImageError.derivedCapacityUnavailable
            }
            return facts
        } catch let error as DerivedImageError {
            throw error
        } catch {
            throw DerivedImageError.derivedCapacityUnavailable
        }
    }

    private func performMaintenanceInternal() throws -> DerivedImageMaintenanceResult {
        do {
            return try performMaintenanceInternalBody()
        } catch let error as DerivedImageError {
            throw error
        } catch DerivedImageSecureIOError.unsafePath {
            throw DerivedImageError.derivedCacheUnsafePath
        } catch {
            throw DerivedImageError.derivedCachePersistenceFailed
        }
    }

    private func clearCacheInternal() throws -> DerivedImageCacheClearResult {
        do {
            maintenanceCheckpoint.blockWhileMaintenanceHeld()
            let session = try store.ensureLayout()
            defer { session.closeHandles() }
            try session.preflightForClear()

            let invalidated = try repository.invalidateAllEntries()
            let entries = invalidated.entries

            var removedObjects = 0
            var removedBytes: UInt64 = 0
            var partialReclaim = false
            for entry in entries {
                do {
                    if let byteSize = try store.deleteObjectDuringEviction(
                        entryID: entry.id,
                        format: entry.storageFormat,
                        session: session
                    ) {
                        removedObjects += 1
                        removedBytes = DerivedImageQuotaPolicy.adding(removedBytes, byteSize)
                            ?? UInt64.max
                    }
                } catch {
                    partialReclaim = true
                }
            }

            if !partialReclaim {
                do {
                    var unsafeObjects = 0
                    removedObjects += try session.sweepUnreferencedObjects(
                        referenced: [],
                        protectedStagingNames: [],
                        removedBytes: &removedBytes,
                        unsafeObjects: &unsafeObjects
                    )
                    removedObjects += try session.sweepStaging(
                        excluding: [],
                        removedBytes: &removedBytes,
                        unsafeObjects: &unsafeObjects
                    )
                    partialReclaim = unsafeObjects > 0
                } catch {
                    partialReclaim = true
                }
            }

            return DerivedImageCacheClearResult(
                removedEntries: entries.count,
                registeredBytesInvalidated: invalidated.registeredBytes,
                removedObjects: removedObjects,
                removedBytes: removedBytes,
                partialReclaim: partialReclaim
            )
        } catch let error as DerivedImageError {
            throw error
        } catch DerivedImageSecureIOError.unsafePath {
            throw DerivedImageError.derivedCacheUnsafePath
        } catch {
            throw DerivedImageError.derivedCachePersistenceFailed
        }
    }

    private func performMaintenanceInternalBody() throws -> DerivedImageMaintenanceResult {
        maintenanceCheckpoint.blockWhileMaintenanceHeld()

        let session = try store.ensureLayout()
        defer { session.closeHandles() }

        var removedEntries = 0
        var removedObjects = 0
        var removedBytes: UInt64 = 0
        var unsafeObjects = 0

        let entries = try repository.allEntries()
        var validEntries: [DerivedImageCacheEntryRow] = []
        for entry in entries {
            guard let bytes = try store.readObjectBytes(entry: entry, session: session),
                  try renderer.validateStoredBytes(bytes, entry: entry)
            else {
                try repository.deleteEntry(id: entry.id)
                if let deletedBytes = try store.removeInvalidEntryArtifacts(entry: entry, session: session) {
                    removedObjects += 1
                    removedBytes &+= deletedBytes
                }
                removedEntries += 1
                continue
            }
            validEntries.append(entry)
            _ = bytes
        }

        let referenced = store.listReferencedObjectPaths(entries: validEntries)
        let protected = operationGate.protectedStagingSnapshot()
        removedObjects += try session.sweepUnreferencedObjects(
            referenced: referenced,
            protectedStagingNames: protected,
            removedBytes: &removedBytes,
            unsafeObjects: &unsafeObjects
        )
        removedObjects += try session.sweepStaging(
            excluding: protected,
            removedBytes: &removedBytes,
            unsafeObjects: &unsafeObjects
        )
        return DerivedImageMaintenanceResult(
            removedEntries: removedEntries,
            removedObjects: removedObjects,
            removedBytes: removedBytes,
            unsafeObjects: unsafeObjects
        )
    }
}

private extension DerivedImageCacheStore {
    func deleteObjectDuringEviction(
        entryID: UUID,
        format: DerivedImageStorageFormat,
        session: DerivedImageAnchoredCacheSession
    ) throws -> UInt64? {
        if faultInjector.shouldFault(at: .evictObjectDelete) {
            throw DerivedImageError.derivedCachePersistenceFailed
        }
        return try session.deleteObject(entryID: entryID, format: format)
    }
}
