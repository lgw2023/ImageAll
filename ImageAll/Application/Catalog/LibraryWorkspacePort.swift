import Foundation

struct LibrarySourceSummary: Identifiable, Equatable, Sendable {
    let id: UUID
    let kind: SourceKind
    let displayName: String
    let state: SourceState
    let isPhoneImport: Bool

    init(
        id: UUID,
        kind: SourceKind = .folder,
        displayName: String,
        state: SourceState,
        isPhoneImport: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.displayName = displayName
        self.state = state
        self.isPhoneImport = isPhoneImport
    }
}

struct CatalogReconcileProgress: Equatable, Sendable {
    let sourceKind: SourceKind
    /// Scanning source id when known; used to soft-reload only the visible scope.
    let sourceID: UUID?
    let sourceDisplayName: String?
    let completed: Int
    let total: Int?

    init(
        sourceKind: SourceKind,
        sourceID: UUID? = nil,
        sourceDisplayName: String?,
        completed: Int,
        total: Int?
    ) {
        self.sourceKind = sourceKind
        self.sourceID = sourceID
        self.sourceDisplayName = sourceDisplayName
        self.completed = completed
        self.total = total
    }
}

enum ConnectPhotosOutcome: Equatable, Sendable {
    case connected(sourceID: UUID)
    case alreadyConnected(sourceID: UUID)
}

enum RebindPhotosOutcome: Equatable, Sendable {
    case rebound(previousSourceID: UUID, sourceID: UUID)
}

enum LibraryWorkspacePhase: Equatable, Sendable {
    case loading
    case empty
    case scanning
    case content
    case failed(LibraryWorkspaceSafeError)
}

enum LibraryWorkspaceSafeError: String, Equatable, Sendable {
    case connectionFailed
    case scanFailed
    case catalogFailed
}

enum AppStorageLocationSelectionResult: Equatable, Sendable {
    case cancelled
    case restartRequired(AppStorageLocationStatus)
}

enum SourceThumbnailPrewarmKind: Equatable, Sendable {
    case square
    case originalAspect
}

struct SourceThumbnailPrewarmProgress: Equatable, Sendable {
    let sourceID: UUID
    let sourceDisplayName: String
    let kind: SourceThumbnailPrewarmKind
    let completed: Int
    let total: Int
    let warmed: Int
    let failed: Int
    let reused: Int
    let ineligible: Int
    /// Zero-based number of sources completed before `sourceID` in a batch.
    let completedSourceCount: Int
    let totalSourceCount: Int

    init(
        sourceID: UUID,
        sourceDisplayName: String,
        kind: SourceThumbnailPrewarmKind = .square,
        completed: Int,
        total: Int,
        warmed: Int,
        failed: Int,
        reused: Int = 0,
        ineligible: Int = 0,
        completedSourceCount: Int = 0,
        totalSourceCount: Int = 1
    ) {
        self.sourceID = sourceID
        self.sourceDisplayName = sourceDisplayName
        self.kind = kind
        self.completed = completed
        self.total = total
        self.warmed = warmed
        self.failed = failed
        self.reused = reused
        self.ineligible = ineligible
        self.completedSourceCount = completedSourceCount
        self.totalSourceCount = max(1, totalSourceCount)
    }

    var fractionCompleted: Double {
        guard total > 0 else { return 0 }
        return min(1, Double(completed) / Double(total))
    }

    var isBatch: Bool {
        totalSourceCount > 1
    }
}

enum LibraryWorkspaceNotice: Equatable, Sendable {
    case selectionHiddenByFilter
    case presetTagsInstalled(createdCount: Int)
    case presetTagsAlreadyAvailable
    case invalidTagName
    case duplicateTag
    case invalidTagGroupName
    case duplicateTagGroup
    case systemTagGroupProtected
    case tagMutationFailed
    case tagUndoConflict
    case tagSelectionRefreshFailed
    case sourceActionFailed
    case assetAbsolutePathsCopied(copiedCount: Int, unavailableCount: Int)
    case assetAbsolutePathsUnavailable(selectedCount: Int)
    case assetAbsolutePathCopyFailed
    case sourceDeletionBlockedByRecycle(
        sourceID: UUID,
        displayName: String,
        blockers: LibrarySourceDeletionBlockers
    )
    case sourceDisabled(displayName: String)
    case sourceDeleted(displayName: String, assetCount: Int)
    case backgroundScanFailed
    case photosAuthorizationRequired
    case reviewActionFailed
    case reviewJobConflict
    case insufficientSuggestionSamples(positiveMissing: Int, negativeMissing: Int)
    case reviewMutationApplied(count: Int, tagName: String)
    case tagBatchMutationApplied(
        count: Int,
        tagDisplayName: String,
        action: LibraryTagMutationFeedbackKind
    )
    case photosAlreadyConnected
    case photosSyncQueued
    case photosFullRepairQueued
    case portableExportCompleted(bundleName: String, recordCount: Int)
    case portableExportDestinationOverlapsSource
    case portableExportIsolationIndeterminate
    case portableExportFailed
    case previewCacheCleared(removedEntries: Int, partialReclaim: Bool)
    case previewCacheActionFailed
    case photosOriginalStorageCleared(removedEntries: Int, partialReclaim: Bool)
    case photosOriginalStorageActionFailed
    case sourceThumbnailPrewarmCompleted(
        sourceDisplayName: String,
        warmed: Int,
        reused: Int,
        ineligible: Int,
        failed: Int,
        total: Int
    )
    case sourceThumbnailPrewarmCancelled(
        sourceDisplayName: String,
        completed: Int,
        total: Int
    )
    case sourceThumbnailPrewarmFailed
    case sourceOriginalAspectThumbnailPrewarmCompleted(
        sourceDisplayName: String,
        warmed: Int,
        reused: Int,
        ineligible: Int,
        failed: Int,
        total: Int
    )
    case sourceOriginalAspectThumbnailPrewarmCancelled(
        sourceDisplayName: String,
        completed: Int,
        total: Int
    )
    case sourceOriginalAspectThumbnailPrewarmFailed
    case allSourceThumbnailPrewarmCompleted(
        sourceCount: Int,
        warmed: Int,
        reused: Int,
        ineligible: Int,
        failed: Int,
        total: Int,
        failedSourceCount: Int
    )
    case allSourceOriginalAspectThumbnailPrewarmCompleted(
        sourceCount: Int,
        warmed: Int,
        reused: Int,
        ineligible: Int,
        failed: Int,
        total: Int,
        failedSourceCount: Int
    )
    case allSourceThumbnailPrewarmCancelled(
        completedSourceCount: Int,
        totalSourceCount: Int
    )
    case allSourcesRefreshQueued(sourceCount: Int)
    case sourceAccessAuthorizationBatchCompleted(sourceCount: Int)
    case sourceAccessAuthorizationBatchCancelled(completed: Int, total: Int)
    case sourceMutationAuthorizationBatchCompleted(sourceCount: Int)
    case sourceMutationAuthorizationBatchCancelled(completed: Int, total: Int)
    case appStorageLocationRequiresRestart
    case appStorageLocationActionFailed
    case jobActivityActionFailed
    case personalModelRebuildCompleted(tagCount: Int, sampleCount: Int)
    case personalModelRebuildTagSelectionRequired
    case personalModelRebuildNotReady
    case personalModelRebuildPreviewUnavailable
    case personalModelRebuildCacheUnavailable
    case personalModelRebuildServiceUnavailable
    case personalModelRebuildFailed
    case personalAdamWRebuildCompleted(tagCount: Int, sampleCount: Int)
    case personalAdamWRebuildTagSelectionRequired
    case personalAdamWRebuildNotReady
    case personalAdamWRebuildFailed
    case selectedAssetEmbeddingCached
    case selectedAssetEmbeddingBatchCompleted(
        prepared: Int,
        skipped: Int,
        cloudOnly: Int,
        failed: Int
    )
    case selectedAssetEmbeddingModelUnavailable
    case selectedAssetEmbeddingPreviewUnavailable
    case selectedAssetEmbeddingFailed
    case personalSampleSuggestionsCompleted(
        checked: Int,
        suggested: Int,
        skipped: Int
    )
    case personalSampleSuggestionsNotReady
    case personalSampleSuggestionsModelUnavailable
    case personalSampleSuggestionsFailed
    case featureKnnSuggestionsCompleted(
        tagName: String,
        candidates: Int,
        aboveThreshold: Int,
        reviewable: Int,
        skipped: Int
    )
    case personalTagLibrarySuggestionsCompleted(
        tagName: String,
        candidates: Int,
        aboveThreshold: Int,
        inserted: Int,
        skipped: Int
    )
    case personalTagLibrarySuggestionsNotReady
    case personalTagLibrarySuggestionsTagNotInModel
    case personalTagLibrarySuggestionsModelUnavailable
    case personalTagLibrarySuggestionsFailed
    case personalAdamWTagLibrarySuggestionsCompleted(
        tagName: String,
        candidates: Int,
        aboveThreshold: Int,
        inserted: Int,
        skipped: Int
    )
    case personalAdamWTagLibrarySuggestionsNotReady
    case personalAdamWTagLibrarySuggestionsTagNotInModel
    case personalAdamWTagLibrarySuggestionsFailed
    case suggestionThresholdPruned(tagName: String, methodName: String, deletedCount: Int)
    case suggestionThresholdUpdateFailed
    case originalOpenFailed
}

enum LibraryOriginalAssetOpenError: Error, Equatable, Sendable {
    case unavailable
    case unsafeLocator
    case previewUnavailable
}

struct LibraryAssetAbsolutePathResolution: Equatable, Sendable {
    let absolutePaths: [String]
    let unavailableAssetCount: Int
}

protocol LibraryAssetAbsolutePathResolving: Sendable {
    func resolveAbsolutePaths(assetIDs: [UUID]) throws -> LibraryAssetAbsolutePathResolution
}

struct UnavailableLibraryAssetAbsolutePathResolver: LibraryAssetAbsolutePathResolving {
    func resolveAbsolutePaths(assetIDs: [UUID]) throws -> LibraryAssetAbsolutePathResolution {
        LibraryAssetAbsolutePathResolution(
            absolutePaths: [],
            unavailableAssetCount: Set(assetIDs).count
        )
    }
}

@MainActor
protocol LibraryAssetPathClipboardWriting {
    func writeAbsolutePaths(_ paths: [String]) -> Bool
}

@MainActor
protocol LibraryOriginalAssetOpening: Sendable {
    func openOriginalAsset(assetID: UUID) async throws
}

@MainActor
struct UnavailableLibraryOriginalAssetOpener: LibraryOriginalAssetOpening {
    func openOriginalAsset(assetID _: UUID) async throws {
        throw LibraryOriginalAssetOpenError.unavailable
    }
}

@MainActor
final class LibraryVideoPlaybackResource {
    let url: URL
    private var releaseAction: (@Sendable () -> Void)?

    init(url: URL, release: @escaping @Sendable () -> Void = {}) {
        self.url = url
        releaseAction = release
    }

    func release() {
        let action = releaseAction
        releaseAction = nil
        action?()
    }

    deinit {
        releaseAction?()
    }
}

@MainActor
protocol LibraryVideoPlaybackProviding: Sendable {
    func prepareVideoPlayback(assetID: UUID) async throws -> LibraryVideoPlaybackResource
    func downloadCloudVideoForPlayback(
        assetID: UUID, expectedRevision: Int, grant: PhotosCloudDownloadGrant,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> LibraryVideoPlaybackResource
}

extension LibraryVideoPlaybackProviding {
    func downloadCloudVideoForPlayback(
        assetID: UUID, expectedRevision: Int, grant: PhotosCloudDownloadGrant,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> LibraryVideoPlaybackResource {
        throw LibraryOriginalAssetOpenError.unavailable
    }
}

@MainActor
struct UnavailableLibraryVideoPlaybackProvider: LibraryVideoPlaybackProviding {
    func prepareVideoPlayback(assetID _: UUID) async throws -> LibraryVideoPlaybackResource {
        throw LibraryOriginalAssetOpenError.unavailable
    }
}

enum CloudPreviewPresentationState: Equatable, Sendable {
    case hidden
    case available(assetID: UUID)
    case downloading(assetID: UUID, progress: Double)
    case downloaded(assetID: UUID, data: Data)
    case failed(assetID: UUID)

    var assetID: UUID? {
        switch self {
        case .hidden:
            nil
        case let .available(assetID),
             let .downloading(assetID, _),
             let .downloaded(assetID, _),
             let .failed(assetID):
            assetID
        }
    }
}

enum LibraryTagDecisionAction: Equatable, Sendable {
    case accept
    case reject
    case clear

    var decision: TagDecisionQueryState {
        switch self {
        case .accept: .accepted
        case .reject: .rejected
        case .clear: .unknown
        }
    }
}

enum LibraryTagMutationFeedbackKind: Equatable, Sendable {
    case accepted
    case rejected
    case cleared
    case createdAndApplied
}

struct LibrarySinglePhotoNavigationPresentation: Equatable, Sendable {
    let fileName: String
    let position: Int
    let loadedCount: Int
    let canMovePrevious: Bool
    let canMoveNext: Bool
}

struct LibraryInspectorTagPresentation: Identifiable, Equatable, Sendable {
    let id: UUID
    let displayName: String
    let decision: LibraryInspectorTagDecisionState
}

enum LibraryInspectorTagDecisionState: Equatable, Sendable {
    case unknown
    case accepted
    case rejected
    case mixed

    init(_ state: TagDecisionQueryState) {
        switch state {
        case .unknown: self = .unknown
        case .accepted: self = .accepted
        case .rejected: self = .rejected
        }
    }
}

struct LibraryImagePayload: Sendable {
    let data: Data
    let contentRevision: Int?
}

protocol LibraryWorkspacePort: Sendable {
    func startCatalogSourceMonitoring(onChange: @escaping @Sendable () -> Void) throws
    func stopCatalogSourceMonitoring()
    @MainActor func choosePortableExportDirectory() -> URL?
    func exportPortableUserData(to parentDirectoryURL: URL) throws -> PortableCatalogExportResult
    func fetchPreviewCacheUsage() throws -> DerivedImageCacheUsage
    func clearPreviewCache() async throws -> DerivedImageCacheClearResult
    func fetchPhotosOriginalStorageUsage() throws -> PhotosOriginalStorageUsage
    func clearPhotosOriginalStorage() throws -> PhotosOriginalStorageClearResult
    func fetchAppStorageLocation() -> AppStorageLocationStatus
    @MainActor
    func chooseExternalAppStorageLocation() async throws -> AppStorageLocationSelectionResult
    func fetchJobActivity() throws -> [JobActivityItem]
    func applyJobActivityAction(_ action: JobActivityAction, jobID: UUID) throws
    func fetchSources() throws -> [LibrarySourceSummary]
    func fetchSourceFolders(sourceID: UUID) throws -> [LibrarySourceFolder]
    func fetchSourceFolderPage(
        sourceID: UUID,
        parentRelativePath: String?,
        offset: Int,
        limit: Int
    ) throws -> LibrarySourceFolderPage
    func sourceFolderExists(_ scope: AssetFolderScope) throws -> Bool
    func searchSourceFolders(
        sourceID: UUID,
        text: String,
        limit: Int
    ) throws -> LibrarySourceFolderPage
    func fetchGalleryOverview() throws -> GalleryOverviewSnapshot
    func cachedWorldMapSnapshot(query: WorldMapCatalogQuery) -> WorldMapCatalogSnapshot?
    func fetchWorldMapSnapshot(query: WorldMapCatalogQuery) throws -> WorldMapCatalogSnapshot
    func loadWorldMapSnapshot(query: WorldMapCatalogQuery) async throws -> WorldMapCatalogSnapshot
    func fetchWorldMapSelection(
        query: WorldMapCatalogSelectionQuery
    ) throws -> WorldMapCatalogSelection
    func fetchWorldMapLocationBackfillSnapshots() throws
        -> [WorldMapLocationBackfillSnapshot]
    func fetchWorldMapLocationBackfillSnapshots(mediaScope: WorldMapMediaScope) throws -> [WorldMapLocationBackfillSnapshot]
    func startWorldMapLocationBackfill(sourceID: UUID, mediaScope: WorldMapMediaScope) throws
    func startWorldMapLocationBackfill(sourceID: UUID) throws
    func cancelWorldMapLocationBackfill(sourceID: UUID) throws
    func fetchWorldMapPlaceTagResolutions() throws -> [WorldMapPlaceTagResolution]
    func resolveWorldMapPlaceTag(tagID: UUID) async throws -> WorldMapPlaceTagResolution
    func searchWorldMapPlaceTag(
        tagID: UUID,
        query: String
    ) async throws -> WorldMapPlaceTagResolution
    func confirmWorldMapPlaceCandidate(
        tagID: UUID,
        placeID: String
    ) throws -> WorldMapPlaceTagResolution
    func ignoreWorldMapPlaceTag(tagID: UUID) throws -> WorldMapPlaceTagResolution
    func importMedia(sourceID: UUID, inputs: [URL]) throws -> FolderMediaImportResult
    func interruptedImports(sourceID: UUID) throws -> [InterruptedFolderImport]
    func cleanInterruptedImport(sourceID: UUID, batchID: UUID) throws
    func connectFolder() async throws -> ConnectFolderOutcome
    func connectPhotos() async throws -> ConnectPhotosOutcome
    func syncPhotosLibrary(sourceID: UUID) async throws
    func requestPhotosFullRepair(sourceID: UUID) async throws
    func photosLibrarySupportedImageCount() throws -> Int
    func photosCatalogAssetCount(sourceID: UUID) throws -> Int
    func reactivatePhotosLibrary(sourceID: UUID) async throws
    /// Restores authorization for existing sources when it can be done without a picker:
    /// Photos TCC + bookmark probe for folders marked `authorizationRequired`.
    func restoreDefaultSourceAuthorizations() async throws
    func rebindPhotos(unavailableSourceID: UUID) async throws -> RebindPhotosOutcome
    func reauthorizeFolder(sourceID: UUID) async throws -> ReauthorizeFolderOutcome
    func disableFolderSource(sourceID: UUID) async throws -> DisableFolderOutcome
    func deleteLibrarySource(sourceID: UUID) async throws -> DeleteLibrarySourceOutcome
    func enqueueReconcile(sourceIDs: [UUID]) throws
    func hasPendingCatalogReconcileJobs() throws -> Bool
    func nextCatalogReconcileRetryAtMs() throws -> Int64?
    func sourceIsReconcileClean(sourceID: UUID) throws -> Bool
    func fetchCatalogReconcileProgress() throws -> CatalogReconcileProgress?
    func runPendingReconcileJobs(sourceIDs: Set<UUID>?) throws
    func runPendingPhotosReconcileJobs(sourceIDs: Set<UUID>?) throws
    func runPendingLibrarySlimmingJobs() throws
    func runPendingPersonalizationJobs() throws
    func fetchAssetPage(
        filter: AssetPageFilter,
        sort: AssetPageSort,
        cursor: AssetPageCursor?
    ) throws -> AssetPageResult
    func fetchAssetWindow(
        filter: AssetPageFilter,
        sort: AssetPageSort,
        minimumItemCount: Int
    ) throws -> AssetPageResult
    /// The analysis universe is a set. The page sort is used by paged workspace implementations.
    func fetchLibrarySlimmingAssetIDs(filter: AssetPageFilter, sort: AssetPageSort) throws -> [UUID]
    func fetchFavoriteStates(assetIDs: [UUID]) throws -> [UUID: MediaFavoriteState]
    func setFavorite(assetIDs: [UUID], isFavorite: Bool) throws -> FavoriteMutationSummary
    func retryPendingFavoriteSync(sourceIDs: Set<UUID>?) throws -> FavoriteMutationSummary
    func loadThumbnail(assetID: UUID) async throws -> Data
    func loadThumbnailPayload(assetID: UUID, contentRevision: Int?) async throws -> LibraryImagePayload
    func loadOriginalAspectThumbnailPayloadIfCached(
        assetID: UUID,
        contentRevision: Int?
    ) async throws -> LibraryImagePayload?
    func loadPreviewPayload(assetID: UUID, contentRevision: Int?) async throws -> LibraryImagePayload
    /// Reads only an existing square thumbnail. It must not decode the source,
    /// request PhotoKit pixels, download from iCloud, or create a new cache entry.
    func loadThumbnailIfCached(assetID: UUID) async throws -> Data?
    func loadOriginalAspectThumbnailIfCached(assetID: UUID) async throws -> Data?
    func cachedSquareThumbnailAssetIDs(sourceID: UUID) async throws -> Set<UUID>
    func cachedOriginalAspectThumbnailAssetIDs(sourceID: UUID) async throws -> Set<UUID>
    func prewarmOriginalAspectThumbnail(assetID: UUID) async throws -> Data
    /// Generates a square thumbnail only from an ImageAll-owned file recycle
    /// object. It must never fall back to the original folder or PhotoKit.
    func prewarmRecycledFileThumbnail(assetID: UUID) async throws -> Data
    func loadPreview(assetID: UUID) async throws -> Data
    func downloadCloudPreview(
        assetID: UUID,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> Data
    func listTags() throws -> [TagListItem]
    func listTagGroups() throws -> [TagGroupListItem]
    func installPresetTags() throws -> TagPresetInstallResult
    func installStandardOntologyPackage(
        _ package: StandardOntologyPackageInput
    ) throws -> StandardOntologyInstallResult
    func fetchSlimmingMemberSourceNames(assetIDs: [UUID]) throws -> [UUID: String]
    func fetchInspectorDetail(assetID: UUID) throws -> AssetInspectorDetail
    func recordVideoTechnicalMetadata(
        assetID: UUID, expectedRevision: Int, metadata: VideoTechnicalMetadata
    ) throws -> Bool
    func selectionAggregate(tagIDs: [UUID], assetIDs: [UUID]) throws -> [TagSelectionAggregate]
    func mutateTag(
        tagID: UUID,
        assetIDs: [UUID],
        action: LibraryTagDecisionAction
    ) throws -> TagMutationPriorStateSnapshot
    func restoreTagMutation(_ snapshot: TagMutationPriorStateSnapshot) throws
    func createTagAndAccept(
        rawName: String,
        assetIDs: [UUID]
    ) throws -> TagCreateAndApplyResult
    func renameTag(tagID: UUID, rawName: String) throws -> TagListItem
    func archiveTag(tagID: UUID) throws
    func moveTag(tagID: UUID, toGroupID: UUID) throws -> TagListItem
    func createTagGroup(rawName: String) throws -> TagGroupListItem
    func renameTagGroup(groupID: UUID, rawName: String) throws -> TagGroupListItem
    func reorderTagGroups(groupIDs: [UUID]) throws -> [TagGroupListItem]
    func deleteTagGroup(groupID: UUID) throws
}

extension LibraryWorkspacePort {
    func fetchSlimmingMemberSourceNames(assetIDs: [UUID]) throws -> [UUID: String] {
        var names: [UUID: String] = [:]
        for id in assetIDs {
            try Task.checkCancellation()
            names[id] = try? fetchInspectorDetail(assetID: id).sourceDisplayName
        }
        return names
    }

    func fetchAssetWindow(
        filter: AssetPageFilter,
        sort: AssetPageSort,
        minimumItemCount: Int
    ) throws -> AssetPageResult {
        var items: [AssetGridItemProjection] = []
        var cursor: AssetPageCursor?
        repeat {
            let page = try fetchAssetPage(filter: filter, sort: sort, cursor: cursor)
            items.append(contentsOf: page.items)
            if page.items.isEmpty || page.nextCursor == cursor {
                cursor = nil
                break
            }
            cursor = page.nextCursor
        } while cursor != nil && items.count < minimumItemCount
        return AssetPageResult(items: items, nextCursor: cursor)
    }

    func fetchLibrarySlimmingAssetIDs(filter: AssetPageFilter, sort: AssetPageSort) throws -> [UUID] {
        var ids: [UUID] = []
        var cursor: AssetPageCursor?
        repeat {
            let page = try fetchAssetPage(filter: filter, sort: sort, cursor: cursor)
            ids.append(contentsOf: page.items.map(\.assetID))
            cursor = page.nextCursor
        } while cursor != nil
        return ids
    }

    func importMedia(sourceID: UUID, inputs: [URL]) throws -> FolderMediaImportResult { throw FolderMediaImportError.invalidInput }
    func interruptedImports(sourceID: UUID) throws -> [InterruptedFolderImport] { [] }
    func cleanInterruptedImport(sourceID: UUID, batchID: UUID) throws { throw FolderMediaImportError.invalidInput }
    func recordVideoTechnicalMetadata(
        assetID: UUID, expectedRevision: Int, metadata: VideoTechnicalMetadata
    ) throws -> Bool { false }

    func nextCatalogReconcileRetryAtMs() throws -> Int64? {
        JobActivityRetrySchedule.nextCatalogReconcileRetryAtMs(in: try fetchJobActivity())
    }

    func fetchSourceFolders(sourceID _: UUID) throws -> [LibrarySourceFolder] {
        []
    }

    func fetchSourceFolderPage(
        sourceID: UUID,
        parentRelativePath: String?,
        offset: Int,
        limit: Int
    ) throws -> LibrarySourceFolderPage {
        let matching = try fetchSourceFolders(sourceID: sourceID)
            .filter { $0.parentRelativePath == parentRelativePath }
            .sorted {
                let comparison = $0.name.localizedStandardCompare($1.name)
                if comparison != .orderedSame {
                    return comparison == .orderedAscending
                }
                return $0.relativePath < $1.relativePath
            }
        let start = min(max(offset, 0), matching.count)
        let end = min(start + max(limit, 0), matching.count)
        let folders = Array(matching[start ..< end])
        return LibrarySourceFolderPage(
            folders: folders,
            totalCount: matching.count,
            nextOffset: end < matching.count ? end : nil
        )
    }

    func sourceFolderExists(_ scope: AssetFolderScope) throws -> Bool {
        try fetchSourceFolders(sourceID: scope.sourceID).contains {
            $0.relativePath == scope.relativePath
        }
    }

    func searchSourceFolders(
        sourceID: UUID,
        text: String,
        limit: Int
    ) throws -> LibrarySourceFolderPage {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            return LibrarySourceFolderPage(folders: [], totalCount: 0, nextOffset: nil)
        }
        let matching = try fetchSourceFolders(sourceID: sourceID)
            .filter {
                $0.name.localizedCaseInsensitiveContains(query)
                    || $0.relativePath.localizedCaseInsensitiveContains(query)
            }
            .sorted {
                let comparison = $0.relativePath.localizedStandardCompare($1.relativePath)
                return comparison == .orderedAscending
            }
        return LibrarySourceFolderPage(
            folders: Array(matching.prefix(max(limit, 0))),
            totalCount: matching.count,
            nextOffset: nil
        )
    }

    func startCatalogSourceMonitoring(onChange: @escaping @Sendable () -> Void) throws {}
    func stopCatalogSourceMonitoring() {}

    func fetchGalleryOverview() throws -> GalleryOverviewSnapshot {
        .empty
    }

    func fetchFavoriteStates(assetIDs: [UUID]) throws -> [UUID: MediaFavoriteState] {
        Dictionary(uniqueKeysWithValues: Set(assetIDs).map { ($0, .none(assetID: $0)) })
    }

    func setFavorite(assetIDs _: [UUID], isFavorite _: Bool) throws -> FavoriteMutationSummary {
        .zero
    }

    func retryPendingFavoriteSync(sourceIDs _: Set<UUID>?) throws -> FavoriteMutationSummary {
        .zero
    }

    func cachedWorldMapSnapshot(query _: WorldMapCatalogQuery) -> WorldMapCatalogSnapshot? {
        nil
    }

    func fetchWorldMapSnapshot(query _: WorldMapCatalogQuery) throws -> WorldMapCatalogSnapshot {
        .empty
    }

    func loadWorldMapSnapshot(query: WorldMapCatalogQuery) async throws -> WorldMapCatalogSnapshot {
        try Task.checkCancellation()
        let snapshot = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
            try fetchWorldMapSnapshot(query: query)
        }
        try Task.checkCancellation()
        return snapshot
    }

    func fetchWorldMapSelection(
        query _: WorldMapCatalogSelectionQuery
    ) throws -> WorldMapCatalogSelection {
        .empty
    }

    func fetchWorldMapLocationBackfillSnapshots() throws
        -> [WorldMapLocationBackfillSnapshot]
    {
        []
    }

    func fetchWorldMapLocationBackfillSnapshots(mediaScope: WorldMapMediaScope) throws -> [WorldMapLocationBackfillSnapshot] {
        guard mediaScope == .photos else { throw WorldMapCatalogError.invalidQuery }
        return try fetchWorldMapLocationBackfillSnapshots()
    }

    func startWorldMapLocationBackfill(sourceID: UUID, mediaScope: WorldMapMediaScope) throws {
        guard mediaScope == .photos else { throw WorldMapCatalogError.invalidQuery }
        try startWorldMapLocationBackfill(sourceID: sourceID)
    }

    func startWorldMapLocationBackfill(sourceID _: UUID) throws {}

    func cancelWorldMapLocationBackfill(sourceID _: UUID) throws {}

    func fetchWorldMapPlaceTagResolutions() throws -> [WorldMapPlaceTagResolution] {
        []
    }

    func resolveWorldMapPlaceTag(tagID _: UUID) async throws -> WorldMapPlaceTagResolution {
        throw WorldMapPlaceResolutionError.tagUnavailable
    }

    func searchWorldMapPlaceTag(
        tagID _: UUID,
        query _: String
    ) async throws -> WorldMapPlaceTagResolution {
        throw WorldMapPlaceResolutionError.tagUnavailable
    }

    func confirmWorldMapPlaceCandidate(
        tagID _: UUID,
        placeID _: String
    ) throws -> WorldMapPlaceTagResolution {
        throw WorldMapPlaceResolutionError.candidateUnavailable
    }

    func ignoreWorldMapPlaceTag(tagID _: UUID) throws -> WorldMapPlaceTagResolution {
        throw WorldMapPlaceResolutionError.tagUnavailable
    }

    func loadOriginalAspectThumbnailIfCached(assetID _: UUID) async throws -> Data? {
        nil
    }

    func loadThumbnailIfCached(assetID _: UUID) async throws -> Data? {
        nil
    }

    func cachedSquareThumbnailAssetIDs(sourceID _: UUID) async throws -> Set<UUID> {
        []
    }

    func cachedOriginalAspectThumbnailAssetIDs(sourceID _: UUID) async throws -> Set<UUID> {
        []
    }

    func prewarmOriginalAspectThumbnail(assetID _: UUID) async throws -> Data {
        throw DerivedImageError.derivedAssetIneligible
    }

    func prewarmRecycledFileThumbnail(assetID _: UUID) async throws -> Data {
        throw DerivedImageError.derivedAssetIneligible
    }

    func fetchAppStorageLocation() -> AppStorageLocationStatus {
        let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0].appendingPathComponent("ImageAll", isDirectory: true)
        let directory = FileManager.default.urls(
            for: .cachesDirectory,
            in: .userDomainMask
        )[0].appendingPathComponent("ImageAll", isDirectory: true)
        return AppStorageLocationStatus(
            applicationSupportDirectoryURL: applicationSupport,
            cachesDirectoryURL: directory,
            preferredExternalRootURL: nil,
            usesExternalStorage: false,
            requiresRestart: false
        )
    }

    @MainActor
    func chooseExternalAppStorageLocation() async throws -> AppStorageLocationSelectionResult {
        .cancelled
    }

}
