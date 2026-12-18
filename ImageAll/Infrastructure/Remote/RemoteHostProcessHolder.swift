import Darwin
import Foundation
import GRDB
import ImageAllRemoteProtocol
import UniformTypeIdentifiers
import os

final class RemoteMediaResource: @unchecked Sendable {
    let contentType: String
    let contentLength: Int64
    let contentRevision: Int?

    private let descriptor: Int32
    private let lock = NSLock()
    private var releaseAction: (@Sendable () -> Void)?

    init(
        descriptor: Int32,
        contentType: String,
        contentLength: Int64,
        contentRevision: Int? = nil,
        release: @escaping @Sendable () -> Void
    ) {
        self.descriptor = descriptor
        self.contentType = contentType
        self.contentLength = contentLength
        self.contentRevision = contentRevision
        releaseAction = release
    }

    func read(offset: Int64, count: Int) throws -> Data {
        guard offset >= 0, count >= 0 else {
            throw RemoteAPIError(code: .badRequest, message: "invalid media byte range")
        }
        var bytes = [UInt8](repeating: 0, count: count)
        let readCount = bytes.withUnsafeMutableBytes { buffer in
            pread(descriptor, buffer.baseAddress, buffer.count, off_t(offset))
        }
        guard readCount >= 0 else {
            throw RemoteAPIError(code: .internalError, message: "media read failed")
        }
        return Data(bytes.prefix(readCount))
    }

    func release() {
        lock.lock()
        let action = releaseAction
        releaseAction = nil
        lock.unlock()
        action?()
    }

    deinit {
        release()
    }
}

protocol RemoteMediaResourceProviding: Sendable {
    var supportsRevisionedVideoRanges: Bool { get }
    func openMediaResource(assetID: UUID) async throws -> RemoteMediaResource
    func openOriginalResource(assetID: UUID) async throws -> RemoteMediaResource
}

extension RemoteMediaResourceProviding {
    var supportsRevisionedVideoRanges: Bool { false }
    func openOriginalResource(assetID: UUID) async throws -> RemoteMediaResource {
        try await openMediaResource(assetID: assetID)
    }
}

struct UnavailableRemoteMediaResourceProvider: RemoteMediaResourceProviding {
    func openMediaResource(assetID _: UUID) async throws -> RemoteMediaResource {
        throw RemoteAPIError(code: .notFound, message: "media unavailable")
    }
}

struct ProductionRemoteMediaResourceProvider: RemoteMediaResourceProviding {
    var supportsRevisionedVideoRanges: Bool { true }
    private struct Locator: Sendable, Equatable {
        let sourceID: UUID
        let sourceKind: SourceKind
        let locatorKind: AssetLocatorKind
        let mediaKind: MediaKind
        let mediaType: String
        let contentRevision: Int
        let relativePath: String?
        let photosLocalIdentifier: String?
        let availability: AssetAvailability
    }

    let database: CatalogDatabase
    let folderAuthorization: FolderAuthorizationCoordinator
    let photosLibrary: PhotoKitPhotosLibraryAdapter

    static func mapPhotosMediaError(_ error: Error, mediaKind: MediaKind, purpose: String) -> RemoteAPIError {
        if mediaKind == .video, error as? PhotosLibraryError == .cloudOnly {
            return RemoteAPIError(code: .notFound, message: "Video original must be explicitly acquired on Mac",
                                  mediaFailureReason: .cloudVideoOriginalRequired)
        }
        if mediaKind == .video, error as? PhotosVideoResourceError == .unsupportedAssetRepresentation {
            return RemoteAPIError(code: .notFound, message: "Edited Photos video requires a local file export",
                                  mediaFailureReason: .unsupportedVideoRepresentation)
        }
        return RemoteAPIError(code: .notFound, message: "Photos \(purpose) unavailable")
    }

    func openMediaResource(assetID: UUID) async throws -> RemoteMediaResource {
        let locator = try fetchLocator(assetID: assetID)
        guard locator.availability == .available, locator.mediaKind == .video else {
            throw RemoteAPIError(code: .notFound, message: "video unavailable")
        }
        let resource = try await openResource(locator, purpose: "video")
        do {
            guard try fetchLocator(assetID: assetID) == locator else {
                throw RemoteAPIError(code: .conflict, message: "video changed while opening")
            }
            return resource
        } catch {
            resource.release()
            throw error
        }
    }

    func openOriginalResource(assetID: UUID) async throws -> RemoteMediaResource {
        let locator = try fetchLocator(assetID: assetID)
        guard locator.availability == .available else {
            throw RemoteAPIError(code: .notFound, message: "original media unavailable")
        }
        return try await openResource(locator, purpose: "original media")
    }

    private func openResource(
        _ locator: Locator,
        purpose: String
    ) async throws -> RemoteMediaResource {
        switch (locator.sourceKind, locator.locatorKind) {
        case (.folder, .file):
            guard let relativePath = locator.relativePath,
                  case let .success(validatedPath) = RelativePathRules.validate(relativePath)
            else {
                throw RemoteAPIError(code: .notFound, message: "unsafe \(purpose) locator")
            }
            let accessLease: FolderSourceAccessLease
            do {
                accessLease = try folderAuthorization.acquireFolderSourceAccess(
                    sourceID: locator.sourceID
                )
            } catch {
                throw RemoteAPIError(code: .notFound, message: "\(purpose) source unavailable")
            }
            do {
                let rootFD = try DerivedImageSecureIO.openDirectoryNoFollow(
                    at: accessLease.rootURL
                )
                defer { Darwin.close(rootFD) }
                let descriptor = try DerivedImageSecureIO.openRelativeReadOnlyNoFollow(
                    directoryFD: rootFD,
                    relativePath: validatedPath
                )
                do {
                    let facts = try DerivedImageSecureIO.fstatRegularFile(fd: descriptor)
                    guard facts.sizeBytes > 0 else {
                        throw RemoteAPIError(code: .notFound, message: "\(purpose) file is empty")
                    }
                    return RemoteMediaResource(
                        descriptor: descriptor,
                        contentType: Self.contentType(
                            mediaType: locator.mediaType,
                            url: URL(fileURLWithPath: validatedPath)
                        ),
                        contentLength: facts.sizeBytes,
                        contentRevision: locator.contentRevision
                    ) {
                        Darwin.close(descriptor)
                        accessLease.release()
                    }
                } catch {
                    Darwin.close(descriptor)
                    throw error
                }
            } catch {
                accessLease.release()
                throw RemoteAPIError(code: .notFound, message: "\(purpose) file unavailable")
            }
        case (.photos, .photos):
            guard let identifier = locator.photosLocalIdentifier else {
                throw RemoteAPIError(code: .notFound, message: "unsafe Photos \(purpose) locator")
            }
            let url: URL
            do {
                switch locator.mediaKind {
                case .image:
                    url = try await photosLibrary.requestOriginalImageURL(
                        localIdentifier: identifier
                    )
                case .video:
                    url = try await photosLibrary.requestOriginalVideoURL(
                        localIdentifier: identifier
                    )
                }
            } catch {
                throw Self.mapPhotosMediaError(error, mediaKind: locator.mediaKind, purpose: purpose)
            }
            do {
                let descriptor = try DerivedImageSecureIO.openReadOnlyNoFollow(at: url)
                do {
                    let facts = try DerivedImageSecureIO.fstatRegularFile(fd: descriptor)
                    guard facts.sizeBytes > 0 else {
                        throw RemoteAPIError(code: .notFound, message: "Photos \(purpose) is empty")
                    }
                    return RemoteMediaResource(
                        descriptor: descriptor,
                        contentType: Self.contentType(mediaType: locator.mediaType, url: url),
                        contentLength: facts.sizeBytes,
                        contentRevision: locator.contentRevision
                    ) {
                        Darwin.close(descriptor)
                    }
                } catch {
                    Darwin.close(descriptor)
                    throw error
                }
            } catch {
                throw RemoteAPIError(
                    code: .notFound,
                    message: "Photos \(purpose) resource unavailable"
                )
            }
        default:
            throw RemoteAPIError(code: .notFound, message: "\(purpose) unavailable")
        }
    }

    private func fetchLocator(assetID: UUID) throws -> Locator {
        try database.pool.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: """
                SELECT
                    asset.source_id,
                    source.kind AS source_kind,
                    asset.locator_kind,
                    asset.media_kind,
                    asset.media_type,
                    asset.content_revision,
                    asset.relative_path,
                    asset.photos_local_identifier,
                    asset.availability
                FROM asset
                INNER JOIN source ON source.id = asset.source_id
                WHERE asset.id = ? AND asset.locator_state = 'current'
                """,
                arguments: [assetID.uuidString.lowercased()]
            ),
                let sourceID = UUID(uuidString: row["source_id"]),
                let sourceKind = SourceKind(rawValue: row["source_kind"]),
                let locatorKind = AssetLocatorKind(rawValue: row["locator_kind"]),
                let mediaKind = MediaKind(rawValue: row["media_kind"]),
                let availability = AssetAvailability(rawValue: row["availability"])
            else {
                throw RemoteAPIError(code: .notFound, message: "video unavailable")
            }
            return Locator(
                sourceID: sourceID,
                sourceKind: sourceKind,
                locatorKind: locatorKind,
                mediaKind: mediaKind,
                mediaType: row["media_type"],
                contentRevision: row["content_revision"],
                relativePath: row["relative_path"],
                photosLocalIdentifier: row["photos_local_identifier"],
                availability: availability
            )
        }
    }

    private static func contentType(mediaType: String, url: URL?) -> String {
        if let mime = UTType(mediaType)?.preferredMIMEType {
            return mime
        }
        if let extensionName = url?.pathExtension,
           let mime = UTType(filenameExtension: extensionName)?.preferredMIMEType
        {
            return mime
        }
        return "application/octet-stream"
    }
}

/// Process-scoped remote host lifecycle. Kept out of `LibraryWorkspaceModel` on purpose.
///
/// Per ADR-044, Release builds are no longer hard-closed: the same user-facing switch as
/// Debug governs whether the host runs, but Release additionally requires an
/// already-established TLS identity (no cleartext fallback outside Debug).
enum RemoteHostProcessHolder {
    private static let logger = Logger(subsystem: "com.gwlee.ImageAll", category: "RemoteHost")
    static let enabledKey = "imageall.remoteHost.enabled"
    private static let legacyDebugTokenKey = "imageall.remoteHost.accessToken"
    private static let portKey = "imageall.remoteHost.port"
    static let publicBaseURLKey = "imageall.remoteHost.publicBaseURL"
    private static let migrationTransferBookmarkKey = "imageall.remoteHost.migrationTransferBookmark"
    private static let migrationTransferLimitKey = "imageall.remoteHost.migrationTransferMaximumGiB"
    static let migrationTransferLimitOptions = [64, 128, 256, 512, 1024, 2048, 4096]
    private static let state = State()

    enum LifecycleResult: Equatable, Sendable {
        case running
        case stopped
        case waitingForAttachment
        case superseded
        case failed(String)
    }

    private struct Attachment: Sendable {
        let database: CatalogDatabase
        let catalog: any RemoteCatalogServing
        let review: any PersonalizationReviewPort
        let trainingWorkspace: any TrainingWorkspacePort
        let trainingCommands: any RemoteTrainingCommandPort
        let librarySlimmingAnalysis: any LibrarySlimmingAnalysisJobPort
        let librarySlimmingCommands: any RemoteLibrarySlimmingCommandPort
        let sourceManagementCommands: any RemoteSourceManagementCommandPort
        let storageMaintenanceCommands: any RemoteStorageMaintenanceCommandPort
        let generalSettingsCommands: (any RemoteGeneralSettingsCommandPort)?
        let workspaceNotices: any RemoteWorkspaceNoticePort
        let onTagCommit: @MainActor @Sendable () -> Void
        let mediaResources: any RemoteMediaResourceProviding
        let originalAssetOpener: any LibraryOriginalAssetOpening
        let hostAppVersion: String
    }

    private struct Runtime {
        let server: RemoteHTTPServer
        let localLibrarySyncStore: RemoteLocalLibrarySyncStore?
        let pairingStore: RemotePairingStore
        let accessAccountStore: RemoteAccessAccountStore
        let eventBroker: RemoteEventBroker
        let identity: RemoteHostIdentity
        let port: UInt16
        let hasPublicBaseURL: Bool
    }

    private enum StartupError: LocalizedError {
        case tlsIdentityUnavailable

        var errorDescription: String? {
            switch self {
            case .tlsIdentityUnavailable:
                return "Release 版本未能取得 Host TLS 身份"
            }
        }
    }

    enum DeviceRevocationError: Error {
        case hostUnavailable
    }

    private actor State {
        var attachment: Attachment?
        var server: RemoteHTTPServer?
        var localLibrarySyncStore: RemoteLocalLibrarySyncStore?
        var pairingStore: RemotePairingStore?
        var accessAccountStore: RemoteAccessAccountStore?
        var eventBroker: RemoteEventBroker?
        var identity: RemoteHostIdentity?
        private var configurationGeneration = 0
        private var isApplyingRuntimeConfiguration = false
        private var deviceRevocation: Task<RemotePairingStore.RevocationResult, Error>?
        // Commands accepted by an old listener may finish during reconfiguration.
        // Both listener generations share one writer for the receipt ledger.
        private lazy var idempotency = RemoteIdempotencyStore(
            storageURL: RemoteHostProcessHolder.remoteHostDirectory().appendingPathComponent("idempotency.json")
        )

        func attach(_ attachment: Attachment, enabled: Bool) async {
            self.attachment = attachment
            _ = await apply(enabled: enabled, forceRestart: true)
        }

        func apply(enabled: Bool, forceRestart: Bool) async -> LifecycleResult {
            configurationGeneration += 1
            let generation = configurationGeneration
            isApplyingRuntimeConfiguration = true
            defer {
                if generation == configurationGeneration { isApplyingRuntimeConfiguration = false }
            }

            // A reconfigured Host must load the pairing file only after an already
            // accepted settings revocation has finished writing to the current store.
            if let deviceRevocation { _ = await deviceRevocation.result }
            guard generation == configurationGeneration else { return .superseded }

            guard enabled else {
                await stopRuntime()
                return generation == configurationGeneration ? .stopped : .superseded
            }
            guard let attachment else {
                return .waitingForAttachment
            }
            if server != nil, !forceRestart {
                return .running
            }

            await stopRuntime()
            guard generation == configurationGeneration else {
                return .superseded
            }

            do {
                let runtime = try RemoteHostProcessHolder.makeRuntime(
                    attachment: attachment, retainedSyncStore: localLibrarySyncStore,
                    idempotency: idempotency
                )
                server = runtime.server
                localLibrarySyncStore = runtime.localLibrarySyncStore
                pairingStore = runtime.pairingStore
                accessAccountStore = runtime.accessAccountStore
                eventBroker = runtime.eventBroker
                identity = runtime.identity
                try await runtime.server.start()

                guard generation == configurationGeneration else {
                    await runtime.server.stop()
                    return .superseded
                }
                RemoteHostProcessHolder.logger.info(
                    "Remote host ready on port \(runtime.port, privacy: .public); tls=\(runtime.identity.usesTLS, privacy: .public); public=\(runtime.hasPublicBaseURL, privacy: .public)"
                )
                return .running
            } catch {
                if generation == configurationGeneration {
                    await stopRuntime()
                }
                RemoteHostProcessHolder.logger.error(
                    "Remote host failed to start: \(String(describing: error), privacy: .public)"
                )
                return .failed(error.localizedDescription)
            }
        }

        func applyMigrationTransferMaximum(_ bytes: Int64) async -> LifecycleResult {
            guard let server else { return .stopped }
            let generation = configurationGeneration
            do {
                let applied = try await server.updateMigrationTransferMaximumBytes(bytes)
                guard generation == configurationGeneration else { return .superseded }
                return applied ? .running : .waitingForAttachment
            } catch { return .failed(error.localizedDescription) }
        }

        private func stopRuntime() async {
            await server?.stop()
            server = nil
            pairingStore = nil
            accessAccountStore = nil
            eventBroker = nil
            identity = nil
        }

        func revokeDevice(_ deviceID: UUID) async throws -> RemotePairingStore.RevocationResult {
            // The stopped-Host directory is readable, but creating a second writer
            // could race a newly starting Host's in-memory pairing state.
            guard !isApplyingRuntimeConfiguration, deviceRevocation == nil, let pairingStore else {
                throw DeviceRevocationError.hostUnavailable
            }
            let operation = Task { try await pairingStore.revoke(deviceID: deviceID) }
            deviceRevocation = operation
            defer { deviceRevocation = nil }
            let receipt = try await operation.value
            await localLibrarySyncStore?.discardPreviews(deviceID: deviceID)
            return receipt
        }

        func syncStoreForUI() throws -> RemoteLocalLibrarySyncStore? {
            guard let hostID = RemoteHostIdentity.existingHostID() else { return nil }
            if let localLibrarySyncStore, localLibrarySyncStore.hostID == hostID {
                return localLibrarySyncStore
            }
            let loaded = try RemoteLocalLibrarySyncStore(
                hostID: hostID,
                storageURL: RemoteHostProcessHolder.remoteHostDirectory()
                    .appendingPathComponent("local-library-projections.json")
            )
            localLibrarySyncStore = loaded
            return loaded
        }

        func createInformationBackup(database: CatalogDatabase, parent: URL, appVersion: String) async throws -> URL {
            guard let store = try syncStoreForUI() else { throw PhoneSourceBackupError.identityMismatch }
            return try await store.createInformationBackup(database: database, parent: parent, appVersion: appVersion)
        }
    }

    /// Attach catalog + review ports and start the companion host when enabled. New installs
    /// default to enabled; the Settings switch can stop/start this same process immediately.
    static func attach(
        database: CatalogDatabase,
        catalog: any RemoteCatalogServing,
        review: any PersonalizationReviewPort,
        trainingWorkspace: any TrainingWorkspacePort,
        trainingCommands: any RemoteTrainingCommandPort,
        librarySlimmingAnalysis: any LibrarySlimmingAnalysisJobPort,
        librarySlimmingCommands: any RemoteLibrarySlimmingCommandPort,
        sourceManagementCommands: any RemoteSourceManagementCommandPort,
        storageMaintenanceCommands: any RemoteStorageMaintenanceCommandPort,
        generalSettingsCommands: (any RemoteGeneralSettingsCommandPort)? = nil,
        workspaceNotices: any RemoteWorkspaceNoticePort,
        onTagCommit: @escaping @MainActor @Sendable () -> Void,
        mediaResources: any RemoteMediaResourceProviding = UnavailableRemoteMediaResourceProvider(),
        originalAssetOpener: any LibraryOriginalAssetOpening,
        hostAppVersion: String
    ) {
        let attachment = Attachment(
            database: database,
            catalog: catalog,
            review: review,
            trainingWorkspace: trainingWorkspace,
            trainingCommands: trainingCommands,
            librarySlimmingAnalysis: librarySlimmingAnalysis,
            librarySlimmingCommands: librarySlimmingCommands,
            sourceManagementCommands: sourceManagementCommands,
            storageMaintenanceCommands: storageMaintenanceCommands,
            generalSettingsCommands: generalSettingsCommands,
            workspaceNotices: workspaceNotices,
            onTagCommit: onTagCommit,
            mediaResources: mediaResources,
            originalAssetOpener: originalAssetOpener,
            hostAppVersion: hostAppVersion,
        )
        Task {
            await state.attach(attachment, enabled: isEnabled())
        }
    }

    static func isEnabled(
        defaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if defaults.object(forKey: enabledKey) != nil {
            return defaults.bool(forKey: enabledKey)
        }
        if let environmentValue = environment["IMAGEALL_REMOTE_HOST"] {
            return ["1", "true", "yes"].contains(environmentValue.lowercased())
        }
        return true
    }

    static func setEnabled(_ enabled: Bool) async -> LifecycleResult {
        UserDefaults.standard.set(enabled, forKey: enabledKey)
        let result = await state.apply(enabled: enabled, forceRestart: false)
        if result == .stopped {
            logger.info("Remote host stopped from Settings")
        }
        return result
    }

    static func reloadConfiguration() async -> LifecycleResult {
        await state.apply(enabled: isEnabled(), forceRestart: true)
    }

    static func migrationTransferMaximumGiB(defaults: UserDefaults = .standard) -> Int {
        let value = defaults.integer(forKey: migrationTransferLimitKey)
        return migrationTransferLimitOptions.contains(value) ? value : 64
    }

    static func migrationTransferMaximumBytes(defaults: UserDefaults = .standard) -> Int64 {
        Int64(migrationTransferMaximumGiB(defaults: defaults)) * 1_024 * 1_024 * 1_024
    }

    static func saveMigrationTransferMaximumGiB(_ value: Int, defaults: UserDefaults) throws {
        guard migrationTransferLimitOptions.contains(value) else {
            throw RemoteAPIError(code: .badRequest, message: "请选择支持的批次容量上限")
        }
        defaults.set(value, forKey: migrationTransferLimitKey)
    }

    static func configureMigrationTransferMaximumGiB(_ value: Int) async throws -> LifecycleResult {
        try saveMigrationTransferMaximumGiB(value, defaults: .standard)
        return await state.applyMigrationTransferMaximum(migrationTransferMaximumBytes())
    }

    static func migrationTransferTargetURL(defaults: UserDefaults = .standard) -> URL? {
        guard let data = defaults.data(forKey: migrationTransferBookmarkKey) else { return nil }
        var stale = false
        return try? URL(
            resolvingBookmarkData: data, options: [.withSecurityScope],
            relativeTo: nil, bookmarkDataIsStale: &stale
        )
    }

    static func configureMigrationTransferTarget(_ directory: URL) async throws -> LifecycleResult {
        if let previous = migrationTransferTargetURL(), previous.standardizedFileURL != directory.standardizedFileURL {
            let receiver = try PhoneHostImportReceivers.shared.receiver(at: previous)
            guard try await receiver.hostJobs().allSatisfy({ $0.phase == .complete }) else {
                throw RemoteAPIError(code: .conflict,
                    message: "原接收目录还有 Mac 本地任务，请先在“设备与导入”完成或重试，再切换接收目录。手机无需保持连接。")
            }
        }
        let bookmark = try directory.bookmarkData(
            options: [.withSecurityScope], includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        UserDefaults.standard.set(bookmark, forKey: migrationTransferBookmarkKey)
        return await reloadConfiguration()
    }

    static func currentAccessToken() -> String? {
#if DEBUG
        UserDefaults.standard.string(forKey: legacyDebugTokenKey)
#else
        nil
#endif
    }

    static func configuredPublicBaseURL(
        defaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        let raw = environment["IMAGEALL_REMOTE_PUBLIC_BASE_URL"]
            ?? defaults.string(forKey: publicBaseURLKey)
        return RemotePublicEndpoint.normalizedHTTPSBaseURL(raw)
    }

    // MARK: - Mac UI surface (Debug/Settings panel)

    /// Starts (or restarts) a pairing session and returns the offer to render as a QR code
    /// / passcode. Returns `nil` if the host is not currently running.
    static func startPairingSession(
        ttl: TimeInterval = RemotePairingStore.defaultOfferLifetime
    ) async -> RemotePairingOffer? {
        guard let pairingStore = await state.pairingStore else { return nil }
        return await pairingStore.issueOffer(ttl: ttl)
    }

    static func sourceRecoveryOffer(deviceID: UUID, install: UUID, epoch: UUID) async throws -> RemotePairingOffer {
        guard let pairing = await state.pairingStore, let sync = try await state.syncStoreForUI(),
              let projection = await sync.projection(deviceID: deviceID),
              projection.installID == install, projection.sourceEpoch == epoch else {
            throw RemoteAPIError(code: .conflict, message: "原设备与来源的整理记录不匹配。")
        }
        return try await pairing.issueSourceRecovery(deviceID: deviceID)
    }

    static func cancelSourceRecovery(_ token: String) async {
        await state.pairingStore?.cancelSourceRecovery(token: token)
    }

    static func runningPairingStore() async -> RemotePairingStore? {
        await state.pairingStore
    }

    static func currentOffer() async -> RemotePairingOffer? {
        await state.pairingStore?.currentOffer()
    }

    static func cancelPairingSession() async {
        await state.pairingStore?.cancelOffer()
    }

    static func connectedDeviceIDs() async -> Set<UUID> {
        guard let server = await state.server else { return [] }
        return await server.connectedDeviceIDs()
    }

    static func pairedDevices() async -> [RemotePairedDeviceSummary] {
        if let running = await state.pairingStore { return await running.listDevices() }
        guard let hostID = RemoteHostIdentity.existingHostID() else { return [] }
        let persisted = RemotePairingStore(
            hostContext: .init(
                hostID: hostID,
                hostDisplayName: RemoteHTTPServer.defaultAdvertisementName(),
                listenPort: Int(RemoteHTTPServer.defaultPort),
                usesTLS: false,
                certificateFingerprintSHA256: ""
            ),
            storageURL: remoteHostDirectory().appendingPathComponent("pairing.json")
        )
        return await persisted.listDevices()
    }

    struct PhoneDirectory: Sendable {
        static let live = PhoneDirectory(devices: { await pairedDevices() },
                                         store: { try await state.syncStoreForUI() })

        let devices: @Sendable () async -> [RemotePairedDeviceSummary]
        let store: @Sendable () async throws -> RemoteLocalLibrarySyncStore?

        private func pairedStore(_ deviceID: UUID) async throws -> RemoteLocalLibrarySyncStore {
            guard (await devices()).contains(where: { $0.deviceID == deviceID }),
                  let store = try await store() else {
                throw RemoteAPIError(code: .unauthorized, message: "paired phone unavailable")
            }
            return store
        }

        func previewIDs(_ deviceID: UUID, _ sequence: Int64) async -> Set<UUID> {
            (try? await pairedStore(deviceID).previewIDs(deviceID: deviceID, sequence: sequence)) ?? []
        }

        func preview(_ deviceID: UUID, _ sequence: Int64, _ assetID: UUID) async -> Data? {
            try? await pairedStore(deviceID).preview(deviceID: deviceID, sequence: sequence, assetID: assetID)
        }

        func setTag(_ scope: RemoteLocalLibrarySyncStore.Projection,
                    _ fact: RemoteLocalLibrarySyncStore.SharedTagFact,
                    _ decision: RemoteLocalLibraryDecision) async throws -> RemoteLocalLibrarySyncStore.Projection {
            try await pairedStore(scope.deviceID).setTagDecisionFromMac(
                deviceID: scope.deviceID, assetID: fact.assetID, tagID: fact.tagID,
                decision: decision, expectedRevision: fact.revision,
                expectedInstallID: scope.installID, expectedSourceEpoch: scope.sourceEpoch,
                expectedScopeRevision: scope.scopeRevision
            )
        }
    }

    /// Reads the last committed phone projection even when the Host listener is stopped.
    /// This does not open PhotoKit or create a new Host identity.
    static func sharedPhoneProjections() async throws -> [RemoteLocalLibrarySyncStore.Projection] {
        guard let store = try await state.syncStoreForUI() else { return [] }
        return await store.projections()
    }

    static func createInformationBackup(database: CatalogDatabase, parent: URL, appVersion: String) async throws -> URL {
        try await state.createInformationBackup(database: database, parent: parent, appVersion: appVersion)
    }

    static func publishPhoneCleanupRecheck(_ preview: PhoneArchiveSourceCleanupPreflight) async throws -> RemotePhoneCleanupRecheck {
        guard let checkpoint = preview.integrity.phoneSyncCheckpoint,
              (await pairedDevices()).contains(where: { $0.deviceID == checkpoint.deviceID }),
              let store = try await state.syncStoreForUI() else {
            throw RemoteAPIError(code: .unauthorized, message: "原手机配对已失效")
        }
        return try await store.publishCleanupRecheck(preview)
    }

    static func phoneSourceRetirementReceipts(migrationID: UUID) async throws -> [RemotePhoneSourceRetirementReceipt] {
        guard let store = try await state.syncStoreForUI() else { return [] }
        return await store.sourceRetirementReceipts(migrationID: migrationID)
    }

    static func phoneCleanupSourceReport(for preview: PhoneArchiveSourceCleanupPreflight) async throws -> RemotePhoneCleanupSourceReport? {
        guard let checkpoint = preview.integrity.phoneSyncCheckpoint,
              (await pairedDevices()).contains(where: { $0.deviceID == checkpoint.deviceID }),
              let store = try await state.syncStoreForUI() else {
            throw RemoteAPIError(code: .unauthorized, message: "原手机配对已失效")
        }
        let inbox = await store.cleanupRecheck(authenticatedDeviceID: checkpoint.deviceID)
        guard let request = inbox.request,
              request.completionReceiptID == preview.completionReceiptID,
              request.backupReceiptID == preview.backupReceiptID,
              request.migrationID == preview.integrity.migrationID,
              let facts = preview.integrity.factSnapshot,
              request.factSnapshotSHA256 == (try RemotePhoneCleanupRecheck.factDigest(facts)) else {
            throw RemoteAPIError(code: .conflict, message: "核对请求已失效或不属于当前回执，请重新预检并请求手机核对")
        }
        return inbox.sourceReport
    }

    static func matchesMigrationCheckpoint(
        _ snapshot: ImageAllMigrationFactSnapshot, manifestSHA256: String
    ) async throws -> Bool {
        guard let checkpoint = snapshot.syncCheckpoint,
              (await pairedDevices()).contains(where: { $0.deviceID == checkpoint.deviceID }),
              let store = try await state.syncStoreForUI() else { return false }
        return await store.matchesMigrationCheckpoint(
            snapshot, manifestSHA256: manifestSHA256
        )
    }

    static func setSharedPhoneTagDecision(
        deviceID: UUID, assetID: UUID, tagID: UUID,
        decision: RemoteLocalLibraryDecision, expectedRevision: Int64,
        expectedInstallID: UUID? = nil, expectedSourceEpoch: UUID? = nil,
        expectedScopeRevision: Int64? = nil,
        operationID: UUID? = nil,
        tagNameForCreate: String? = nil
    ) async throws -> RemoteLocalLibrarySyncStore.Projection {
        guard (await pairedDevices()).contains(where: { $0.deviceID == deviceID }),
              let store = try await state.syncStoreForUI() else {
            throw RemoteAPIError(code: .unauthorized, message: "paired phone unavailable")
        }
        return try await store.setTagDecisionFromMac(
            deviceID: deviceID, assetID: assetID, tagID: tagID,
            decision: decision, expectedRevision: expectedRevision,
            expectedInstallID: expectedInstallID,
            expectedSourceEpoch: expectedSourceEpoch,
            expectedScopeRevision: expectedScopeRevision,
            operationID: operationID,
            tagNameForCreate: tagNameForCreate
        )
    }

    static func sharedPhoneMacTagOperation(
        deviceID: UUID, operationID: UUID
    ) async throws -> RemoteLocalLibrarySyncStore.MacTagOperationReceipt? {
        guard let store = try await state.syncStoreForUI() else { return nil }
        return await store.macTagOperation(
            deviceID: deviceID, operationID: operationID
        )
    }

    static func setSharedPhoneCollectionMembership(
        deviceID: UUID, assetID: UUID, collectionID: UUID,
        included: Bool, expectedRevision: Int64
    ) async throws -> RemoteLocalLibrarySyncStore.Projection {
        guard (await pairedDevices()).contains(where: { $0.deviceID == deviceID }),
              let store = try await state.syncStoreForUI() else {
            throw RemoteAPIError(code: .unauthorized, message: "paired phone unavailable")
        }
        return try await store.setCollectionMembershipFromMac(
            deviceID: deviceID, assetID: assetID, collectionID: collectionID,
            included: included, expectedRevision: expectedRevision
        )
    }

    static func createSharedPhoneCollection(
        deviceID: UUID, assetID: UUID, collectionID: UUID,
        collectionName: String, expectedInstallID: UUID,
        expectedSourceEpoch: UUID, expectedScopeRevision: Int64,
        expectedSnapshotSequence: Int64
    ) async throws -> RemoteLocalLibrarySyncStore.Projection {
        guard (await pairedDevices()).contains(where: { $0.deviceID == deviceID }),
              let store = try await state.syncStoreForUI() else {
            throw RemoteAPIError(code: .unauthorized, message: "paired phone unavailable")
        }
        return try await store.createCollectionFromMac(
            deviceID: deviceID, assetID: assetID, collectionID: collectionID,
            collectionName: collectionName, expectedInstallID: expectedInstallID,
            expectedSourceEpoch: expectedSourceEpoch,
            expectedScopeRevision: expectedScopeRevision,
            expectedSnapshotSequence: expectedSnapshotSequence
        )
    }

    static func renameSharedPhoneCollection(
        deviceID: UUID, collectionID: UUID,
        expectedName: String, newName: String,
        expectedSourceEpoch: UUID, expectedScopeRevision: Int64,
        expectedSnapshotSequence: Int64, expectedChangeCursor: Int64
    ) async throws -> RemoteLocalLibrarySyncStore.Projection {
        guard (await pairedDevices()).contains(where: { $0.deviceID == deviceID }),
              let store = try await state.syncStoreForUI() else {
            throw RemoteAPIError(code: .unauthorized, message: "paired phone unavailable")
        }
        return try await store.renameCollectionFromMac(
            deviceID: deviceID, collectionID: collectionID,
            expectedName: expectedName, newName: newName,
            expectedSourceEpoch: expectedSourceEpoch,
            expectedScopeRevision: expectedScopeRevision,
            expectedSnapshotSequence: expectedSnapshotSequence, expectedChangeCursor: expectedChangeCursor
        )
    }

    static func setSharedPhoneFavoriteTarget(
        deviceID: UUID, assetID: UUID, target: Bool,
        expectedRevision: Int64
    ) async throws -> RemoteLocalLibrarySyncStore.Projection {
        guard (await pairedDevices()).contains(where: { $0.deviceID == deviceID }),
              let store = try await state.syncStoreForUI() else {
            throw RemoteAPIError(code: .unauthorized, message: "paired phone unavailable")
        }
        return try await store.setFavoriteTargetFromMac(
            deviceID: deviceID, assetID: assetID,
            target: target, expectedRevision: expectedRevision
        )
    }

    static func revoke(deviceID: UUID) async throws -> RemotePairingStore.RevocationResult {
        try await state.revokeDevice(deviceID)
    }

    static func accessAccounts() async -> [RemoteAccessAccountSummary] {
        let store: RemoteAccessAccountStore
        if let runningStore = await state.accessAccountStore {
            store = runningStore
        } else {
            store = makeAccessAccountStore()
        }
        return await store.listAccounts()
    }

    @discardableResult
    static func upsertAccessAccount(
        username: String,
        password: String
    ) async throws -> RemoteAccessAccountSummary {
        let store: RemoteAccessAccountStore
        if let runningStore = await state.accessAccountStore {
            store = runningStore
        } else {
            store = makeAccessAccountStore()
        }
        return try await store.upsert(username: username, password: password)
    }

    static func removeAccessAccount(username: String) async throws {
        let store: RemoteAccessAccountStore
        if let runningStore = await state.accessAccountStore {
            store = runningStore
        } else {
            store = makeAccessAccountStore()
        }
        try await store.remove(username: username)
    }

    struct IdentitySummary: Equatable {
        let hostID: UUID
        let usesTLS: Bool
        let certificateFingerprintSHA256: String
    }

    static func identitySummary() async -> IdentitySummary? {
        guard let identity = await state.identity else { return nil }
        return IdentitySummary(
            hostID: identity.hostID,
            usesTLS: identity.usesTLS,
            certificateFingerprintSHA256: identity.certificateFingerprintSHA256
        )
    }

    static func isRunning() async -> Bool {
        await state.server != nil
    }

    // MARK: - Internals

    private static func makeRuntime(
        attachment: Attachment,
        retainedSyncStore: RemoteLocalLibrarySyncStore?,
        idempotency: RemoteIdempotencyStore
    ) throws -> Runtime {
        let defaults = UserDefaults.standard
        let identity = RemoteHostIdentity.loadOrCreate(defaults: defaults)

#if !DEBUG
        guard identity.usesTLS else {
            throw StartupError.tlsIdentityUnavailable
        }
#endif

        let configuredPort = defaults.object(forKey: portKey) as? Int
            ?? Int(RemoteHTTPServer.defaultPort)
        let port = UInt16(exactly: configuredPort) ?? RemoteHTTPServer.defaultPort
        let publicBaseURL = configuredPublicBaseURL(defaults: defaults)
        let hostContext = RemotePairingStore.HostContext(
            hostID: identity.hostID,
            hostDisplayName: RemoteHTTPServer.defaultAdvertisementName(),
            listenPort: Int(port),
            usesTLS: identity.usesTLS,
            certificateFingerprintSHA256: identity.certificateFingerprintSHA256,
            publicBaseURL: publicBaseURL
        )
        let pairingStore = RemotePairingStore(
            hostContext: hostContext,
            storageURL: remoteHostDirectory().appendingPathComponent("pairing.json"),
            legacyDebugToken: existingOrCreateLegacyDebugToken(defaults: defaults)
        )
        let localLibrarySyncStore: RemoteLocalLibrarySyncStore?
        do {
            localLibrarySyncStore = try (retainedSyncStore?.hostID == identity.hostID
                ? retainedSyncStore : nil) ?? RemoteLocalLibrarySyncStore(
                hostID: identity.hostID,
                storageURL: remoteHostDirectory().appendingPathComponent("local-library-projections.json")
            )
        } catch {
            // Keep existing Companion routes available. The sync capability stays hidden;
            // never reset or overwrite a projection file that cannot be decoded.
            logger.error("Local library sync disabled: projection store unavailable")
            localLibrarySyncStore = nil
        }
        var migrationTransferStore: ImageAllMigrationTransferStore?
        var migrationTransferScopeURL: URL?
        if let target = migrationTransferTargetURL(defaults: defaults),
           target.startAccessingSecurityScopedResource() {
            do {
                migrationTransferStore = try PhoneHostImportReceivers.shared.receiver(
                    at: target, maximumBytes: migrationTransferMaximumBytes(defaults: defaults))
                migrationTransferScopeURL = target
            } catch {
                target.stopAccessingSecurityScopedResource()
                logger.error("Migration transfer receiver unavailable")
            }
        }
        let accessAccountStore = makeAccessAccountStore()
        let eventBroker = RemoteEventBroker(database: attachment.database)
        let facade = RemoteCatalogFacade(
            catalog: attachment.catalog,
            review: attachment.review,
            trainingWorkspace: attachment.trainingWorkspace,
            trainingCommands: attachment.trainingCommands,
            librarySlimmingAnalysis: attachment.librarySlimmingAnalysis,
            librarySlimmingCommands: attachment.librarySlimmingCommands,
            sourceManagementCommands: attachment.sourceManagementCommands,
            storageMaintenanceCommands: attachment.storageMaintenanceCommands,
            generalSettingsCommands: attachment.generalSettingsCommands,
            workspaceNotices: attachment.workspaceNotices,
            onTagCommit: attachment.onTagCommit,
            idempotency: idempotency,
            hostAppVersion: attachment.hostAppVersion,
            listenPort: Int(port),
            hostID: identity.hostID,
            usesTLS: identity.usesTLS,
            certificateFingerprintSHA256: identity.usesTLS
                ? identity.certificateFingerprintSHA256
                : nil
        )
        return Runtime(
            server: RemoteHTTPServer(
                facade: facade,
                pairingStore: pairingStore,
                localLibrarySyncStore: localLibrarySyncStore,
                phoneCopyAuditor: { report in
                    try await PhoneArchiveImportProcessHolder.recheckCopiesForPhone(report)
                },
                migrationTransferStore: migrationTransferStore,
                migrationHandoffAccepted: { [receiver = migrationTransferStore, target = migrationTransferScopeURL] in
                    guard let receiver, let target else { return }
                    await PhoneHostImportProcess.wake(receiver: receiver, target: target)
                },
                automaticCleanupProvider: { [receiver = migrationTransferStore] query, nonce, deviceID in
                    guard let receiver else { throw ImageAllMigrationCleanupError.busy }
                    return try await PhoneImportTaskActivity.automaticCleanup(query, nonce: nonce, hostID: identity.hostID, deviceID: deviceID, receiver: receiver)
                },
                exportCleanupReceiptProvider: { query, nonce, deviceID in
                    try await PhoneImportTaskActivity.exportCleanupReceipt(query, nonce: nonce, hostID: identity.hostID, deviceID: deviceID)
                },
                importTaskStatusProvider: { query in
                    try await PhoneImportTaskActivity.status(query)
                },
                migrationTransferScopeURL: migrationTransferScopeURL,
                accessAccountStore: accessAccountStore,
                eventBroker: eventBroker,
                mediaResources: attachment.mediaResources,
                originalAssetOpener: attachment.originalAssetOpener,
                secIdentity: identity.secIdentity,
                port: port,
                localWebPort: RemoteHTTPServer.defaultLocalWebPort,
                hostID: identity.hostID
            ),
            localLibrarySyncStore: localLibrarySyncStore,
            pairingStore: pairingStore,
            accessAccountStore: accessAccountStore,
            eventBroker: eventBroker,
            identity: identity,
            port: port,
            hasPublicBaseURL: publicBaseURL != nil
        )
    }

    static var localWebURL: URL {
        URL(string: "http://127.0.0.1:\(RemoteHTTPServer.defaultLocalWebPort)")!
    }

    private static func remoteHostDirectory() -> URL {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )) ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("ImageAll", isDirectory: true)
            .appendingPathComponent("RemoteHost", isDirectory: true)
    }

    private static func makeAccessAccountStore() -> RemoteAccessAccountStore {
        RemoteAccessAccountStore(
            storageURL: remoteHostDirectory().appendingPathComponent("access-accounts.json")
        )
    }

    private static func existingOrCreateLegacyDebugToken(defaults: UserDefaults) -> String? {
#if DEBUG
        if let existing = defaults.string(forKey: legacyDebugTokenKey), !existing.isEmpty {
            return existing
        }
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        defaults.set(token, forKey: legacyDebugTokenKey)
        return token
#else
        return nil
#endif
    }
}
