import AppKit
import Foundation

struct CompositionRoot {
    @MainActor
    func makeStartupModel(
        modelActivationCoordinator: AppModelActivationCoordinator? = nil,
        modelSettings: AppModelSettingsModel? = nil,
        idlePrewarmSettings: IdleThumbnailPrewarmSettingsModel? = nil,
        toolbarDisplayModeSettings: ToolbarDisplayModeSettingsModel? = nil,
        dependencies: CatalogBootstrapDependencies = Self.makeProductionDependencies()
    ) -> CatalogStartupModel {
        let environment = ProcessInfo.processInfo.environment
        let isolatesTestHost = environment["IMAGEALL_TEST_HOST_ISOLATION"] == "1"
            || environment.keys.contains("XCTestConfigurationFilePath")
        return CatalogStartupModel(
            dependencies: dependencies,
            workspaceFactory: { token in
                guard !isolatesTestHost else { return nil }
                return Self.makeWorkspaceModel(
                    runtime: token.runtime,
                    modelActivationCoordinator: modelActivationCoordinator,
                    modelSettings: modelSettings,
                    idlePrewarmSettings: idlePrewarmSettings,
                    toolbarDisplayModeSettings: toolbarDisplayModeSettings
                )
            }
        )
    }

    static func makeProductionDependencies(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> CatalogBootstrapDependencies {
        let pathsResolver: any AppPathsResolving
#if DEBUG
        if let developmentRoot = environment["IMAGEALL_DEVELOPMENT_ROOT"] {
            let trimmedRoot = developmentRoot.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedRoot.isEmpty,
               NSString(string: trimmedRoot).isAbsolutePath,
               URL(fileURLWithPath: trimmedRoot, isDirectory: true).standardizedFileURL.path != "/"
            {
                pathsResolver = TemporaryAppPathsResolver(
                    rootURL: URL(fileURLWithPath: trimmedRoot, isDirectory: true)
                )
            } else {
                pathsResolver = RejectedDevelopmentAppPathsResolver()
            }
        } else if environment.keys.contains("XCTestConfigurationFilePath") {
            pathsResolver = TemporaryAppPathsResolver(
                rootURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent(
                        "ImageAll-XCTest-Host-\(ProcessInfo.processInfo.processIdentifier)",
                        isDirectory: true
                    )
            )
        } else {
            pathsResolver = FoundationAppPathsResolver()
        }
#else
        pathsResolver = FoundationAppPathsResolver()
#endif
        return CatalogBootstrapDependencies(
            pathsResolver: pathsResolver,
            appVersionProvider: { BundleAppVersionProvider().currentVersion() }
        )
    }

    struct WorkspaceModelRuntimes {
        let appPersonalModelRebuilder: AppPersonalModelRebuildRuntime
        let appPersonalAdamWModelRebuilder: AppPersonalModelRebuildRuntime
        let appPersonalSampleSuggester: AppPersonalSampleSuggestionRuntime
        let appPersonalTagLibrarySuggester: AppPersonalTagLibrarySuggestionRuntime
        let appPersonalAdamWTagLibrarySuggester: AppPersonalTagLibrarySuggestionRuntime
        let selectedAssetEmbeddingCache: AppSelectedAssetEmbeddingCacheRuntime

        init?(runtime: CatalogRuntime, catalogScopeID: String?,
              activation: AppModelActivationCoordinator?, clock: any JobClock) {
            guard let activation, let catalogScopeID, let catalogScopeUUID = UUID(uuidString: catalogScopeID) else {
                return nil
            }
            appPersonalModelRebuilder = AppPersonalModelRebuildRuntime(
                expectedCatalogScopeID: catalogScopeID,
                activationCoordinator: activation,
                cachesDirectory: runtime.paths.cachesDirectory,
                applicationSupportDirectory: runtime.paths.applicationSupportDirectory,
                family: .centroid,
                database: runtime.database,
                clock: clock
            )
            appPersonalAdamWModelRebuilder = AppPersonalModelRebuildRuntime(
                expectedCatalogScopeID: catalogScopeID,
                activationCoordinator: activation,
                cachesDirectory: runtime.paths.cachesDirectory,
                applicationSupportDirectory: runtime.paths.applicationSupportDirectory,
                family: .adamW,
                database: runtime.database,
                clock: clock
            )
            appPersonalSampleSuggester = AppPersonalSampleSuggestionRuntime(
                expectedCatalogScopeID: catalogScopeID,
                activationCoordinator: activation,
                applicationSupportDirectory: runtime.paths.applicationSupportDirectory,
                database: runtime.database
            )
            appPersonalTagLibrarySuggester = AppPersonalTagLibrarySuggestionRuntime(
                expectedCatalogScopeID: catalogScopeID,
                activationCoordinator: activation,
                applicationSupportDirectory: runtime.paths.applicationSupportDirectory,
                family: .centroid,
                database: runtime.database
            )
            appPersonalAdamWTagLibrarySuggester = AppPersonalTagLibrarySuggestionRuntime(
                expectedCatalogScopeID: catalogScopeID,
                activationCoordinator: activation,
                applicationSupportDirectory: runtime.paths.applicationSupportDirectory,
                family: .adamW,
                database: runtime.database
            )
            selectedAssetEmbeddingCache = AppSelectedAssetEmbeddingCacheRuntime(
                catalogScopeID: catalogScopeUUID,
                activationCoordinator: activation,
                cachesDirectory: runtime.paths.cachesDirectory
            )
        }
    }

    @MainActor
    private static func makeWorkspaceModel(
        runtime: CatalogRuntime,
        modelActivationCoordinator: AppModelActivationCoordinator?,
        modelSettings: AppModelSettingsModel?,
        idlePrewarmSettings: IdleThumbnailPrewarmSettingsModel?,
        toolbarDisplayModeSettings: ToolbarDisplayModeSettingsModel?
    ) -> LibraryWorkspaceModel {
        let clock = SystemJobClock()
        // A personal-head rebuild lives in this App process, unlike queued
        // Feature KNN work. Any non-terminal personal row left by the previous
        // process is therefore interrupted, not still running.
        _ = try? GRDBTrainingRunRepository(database: runtime.database)
            .failInterruptedPersonalRuns(finishedAtMs: clock.nowMs)
        let sourceRepository = GRDBFolderSourceAuthorizationRepository(database: runtime.database)
        let bookmark = FoundationSecurityScopedBookmarkAdapter()
        let rootValidator = FolderRootValidator()
        let authorization = FolderAuthorizationCoordinator(
            dependencies: FolderAuthorizationDependencies(
                repository: sourceRepository,
                picker: AppKitFolderDirectoryPicker(
                    panelFactory: {
                        AppKitFolderDirectoryPicker.makeSourceImportPanel()
                    }
                ),
                bookmarkPort: bookmark,
                rootValidator: rootValidator,
                relationshipChecker: FoundationFolderRootRelationshipChecker(),
                clock: clock,
                idGenerator: { UUID() }
            )
        )
        let sourceAccess = FolderReconcileSourceAccessService(
            repository: sourceRepository,
            bookmarkPort: bookmark,
            rootValidator: rootValidator,
            clock: clock
        )
        let quarantineRootURL = QuarantinePathLayout.rootURL(
            applicationSupportDirectory: runtime.paths.applicationSupportDirectory
        )
        let legacyPhotosOriginalRootURL = runtime.paths.applicationSupportDirectory
            .appendingPathComponent("Photos Originals/v1", isDirectory: true)
        let photosOriginalStorageResolution =
            UserDefaultsPhotosOriginalStorageLocationStore(
                bookmarks: FoundationAppStorageBookmarkAdapter()
            ).resolve()
        let photosOriginalCache = PhotosOriginalCacheService(
            database: runtime.database,
            configuredRootURL: photosOriginalStorageResolution.writeRootURL,
            legacyRootURLs: photosOriginalStorageResolution.readRootURLs
                + [legacyPhotosOriginalRootURL],
            accessLease: photosOriginalStorageResolution.accessLease,
            clock: clock
        )
        let interactiveIOGate = InteractiveIOPriorityGate()
        let photosAccess = PhotoKitPhotosLibraryAdapter(
            interactiveIOGate: interactiveIOGate
        )
        let photosMutation = PhotoKitPhotosLibraryMutationAdapter()
        let appOwnedAssetPixelCachePurger = AppOwnedAssetPixelCachePurger(
            database: runtime.database,
            derivedCachesDirectory: runtime.paths.cachesDirectory,
            photosOriginalCache: photosOriginalCache
        )
        let librarySlimmingRecycle = LibrarySlimmingRecycleService(
            database: runtime.database,
            mutationAccess: FolderMutationAccessService(
                database: runtime.database,
                bookmarkPort: bookmark
            ),
            quarantineRootURL: quarantineRootURL,
            clock: clock,
            jobQueue: runtime.jobQueue,
            photosMutation: photosMutation,
            originalVideoDigest: OriginalVideoDigestService(
                database: runtime.database, sourceAccess: sourceAccess, clock: clock),
            photosVideoOriginals: photosAccess,
            pixelCachePurger: appOwnedAssetPixelCachePurger,
            interactiveIOGate: interactiveIOGate
        )
        let librarySlimmingMutationAuthorization = FolderMutationAuthorizationCoordinator(
            database: runtime.database,
            picker: AppKitFolderDirectoryPicker(
                panelFactory: {
                    AppKitFolderDirectoryPicker.makeMutationAuthorizationPanel()
                }
            ),
            bookmarkPort: bookmark,
            rootValidator: rootValidator,
            relationshipChecker: FoundationFolderRootRelationshipChecker(),
            clock: clock
        )
        let incrementalTracker = FolderIncrementalReconcileTracker()
        let folderSourceMonitor = FolderSourceMonitoringCoordinator(
            repository: sourceRepository,
            bookmarkPort: bookmark,
            rootValidator: rootValidator,
            dirtyTrigger: FolderSourceDirtyTrigger(
                database: runtime.database,
                clock: clock
            ),
            streamFactory: FoundationFolderFileSystemEventStreamFactory(),
            clock: clock,
            volumeNotificationCenter: NSWorkspace.shared.notificationCenter,
            incrementalTracker: incrementalTracker
        )
        let handler = FolderReconcileHandler(
            rootAccess: sourceAccess,
            interactiveIOGate: interactiveIOGate,
            incrementalTracker: incrementalTracker
        )
        let photosConnection = PhotosLibraryConnectionService(
            database: runtime.database,
            access: photosAccess,
            clock: clock
        )
        let photosObserver = PhotosLibraryChangeObserverCoordinator(
            observer: photosAccess,
            availabilityObserver: photosAccess,
            database: runtime.database,
            clock: clock
        )
        let photosHandler = PhotosReconcileHandler(
            database: runtime.database,
            queue: runtime.jobQueue,
            access: photosAccess,
            changeHistory: photosAccess,
            clock: clock
        )
        let derivedImages = DerivedImageCacheService(
            database: runtime.database,
            cachesDirectory: runtime.paths.cachesDirectory,
            sourceAccess: sourceAccess,
            interactiveIOGate: interactiveIOGate,
            clock: clock
        )
        let featureInputImages = PrioritizedDownloadedPreviewCache(
            primary: photosOriginalCache,
            fallback: derivedImages
        )
        let appStorageLocationController = AppStorageLocationController(
            picker: AppKitFolderDirectoryPicker(),
            store: UserDefaultsAppStorageLocationStore(
                bookmarks: FoundationAppStorageBookmarkAdapter()
            ),
            activeStatus: runtime.paths.storageLocationStatus
        )
        let featurePrintService = FeaturePrintCacheService(
            database: runtime.database,
            cachesDirectory: runtime.paths.cachesDirectory,
            sourceAccess: sourceAccess,
            photosImages: photosAccess,
            downloadedPreviews: featureInputImages,
            interactiveIOGate: interactiveIOGate,
            clock: clock
        )
        let suggestionThresholds = GRDBSuggestionThresholdRepository(database: runtime.database)
        let personalizationHandler = FullLibrarySuggestionsHandler(
            dependencies: FullLibrarySuggestionsHandlerDependencies(
                database: runtime.database,
                queue: runtime.jobQueue,
                featureLoader: featurePrintService,
                clock: clock,
                multiFrameFeatureLoader: VideoMultiFrameFeatureLoader(
                    analysis: FolderVideoAnalysisService(database: runtime.database, sourceAccess: sourceAccess, clock: clock, photosSource: photosAccess),
                    cachesDirectory: runtime.paths.cachesDirectory),
                minimumScoreForTag: { tagID in
                    try suggestionThresholds.effectiveMinScore(tagID: tagID, method: .featureKnn)
                }
            )
        )
        let assetImages = LibraryAssetImageLoader(
            database: runtime.database,
            fileImages: derivedImages,
            photosImages: photosAccess,
            cloudPreviews: photosAccess,
            downloadedPreviews: derivedImages,
            photoThumbnails: derivedImages
        )
        let catalogScopeID = try? runtime.database.catalogScopeID()
        let modelRuntimes = WorkspaceModelRuntimes(runtime: runtime, catalogScopeID: catalogScopeID,
                                                   activation: modelActivationCoordinator, clock: clock)
        let localModelSuggestions: LocalModelSuggestionRuntime?
        localModelSuggestions = makeLocalModelSuggestionRuntime()
        let standardModelSuggestions = Bundle.main.url(forResource: "TinyCLIPScenes", withExtension: nil).map {
            LocalModelSuggestionRuntime(client: AppSceneSuggestionClient(directory: $0), catalogScopeID: catalogScopeID ?? "")
        }
        var jobHandlers: [any JobHandler] = [
            handler,
            photosHandler,
            personalizationHandler,
            LibrarySlimmingPurgeExpiredHandler(
                recycle: librarySlimmingRecycle,
                clock: clock
            ),
        ]
        if let localModelSuggestions {
            jobHandlers.append(
                PersonalModelRebuildJobHandler(
                    dependencies: PersonalModelRebuildJobHandlerDependencies(
                        database: runtime.database,
                        client: localModelSuggestions.client,
                        catalogScopeID: localModelSuggestions.catalogScopeID,
                        clock: clock
                    )
                )
            )
        }
        if let standardModelSuggestions {
            jobHandlers.append(
                StandardLibrarySuggestionsHandler(
                    dependencies: StandardLibrarySuggestionsHandlerDependencies(
                        database: runtime.database,
                        queue: runtime.jobQueue,
                        images: assetImages,
                        client: standardModelSuggestions.client,
                        clock: clock,
                        requiredCapability: StandardOntologyCatalog.tinyCLIPScenes.capability
                    )
                )
            )
        }
        var appSuggestersByBundleID: [String: any AppPersonalTagLibrarySuggesting] = [:]
        if let appPersonalTagLibrarySuggester = modelRuntimes?.appPersonalTagLibrarySuggester {
            appSuggestersByBundleID[PersonalSuggestionMethod.linearHeadBundleID] =
                appPersonalTagLibrarySuggester
        }
        if let appPersonalAdamWTagLibrarySuggester = modelRuntimes?.appPersonalAdamWTagLibrarySuggester {
            appSuggestersByBundleID[PersonalSuggestionMethod.adamWHeadBundleID] =
                appPersonalAdamWTagLibrarySuggester
        }
        let personalLibrarySuggestionsEnabled = localModelSuggestions != nil
            || (!appSuggestersByBundleID.isEmpty && modelRuntimes?.selectedAssetEmbeddingCache != nil)
        if personalLibrarySuggestionsEnabled, let catalogScopeID {
            jobHandlers.append(
                PersonalLibrarySuggestionsHandler(
                    dependencies: PersonalLibrarySuggestionsHandlerDependencies(
                        database: runtime.database,
                        queue: runtime.jobQueue,
                        images: assetImages,
                        client: localModelSuggestions?.client,
                        catalogScopeID: catalogScopeID,
                        clock: clock,
                        appSuggestersByBundleID: appSuggestersByBundleID,
                        embeddingCache: modelRuntimes?.selectedAssetEmbeddingCache
                    )
                )
            )
        }
        let executionCoordinator = JobExecutionCoordinator(
            queue: runtime.jobQueue,
            registry: MultiJobHandlerRegistry(handlers: jobHandlers),
            leaseContextProvider: GRDBJobLeaseContextProvider(queue: runtime.jobQueue)
        )
        let personalizationReview = PersonalizationReviewService(
            database: runtime.database,
            queue: runtime.jobQueue,
            executionCoordinator: executionCoordinator,
            tags: GRDBTagCatalogRepository(database: runtime.database),
            clock: clock,
            personalLibrarySuggestionsEnabled: personalLibrarySuggestionsEnabled,
            standardLibrarySuggestionsEnabled: standardModelSuggestions != nil,
            personalModelRebuildEnabled: localModelSuggestions != nil
        )
        let service = ProductionLibraryWorkspaceService(
            sourceRepository: sourceRepository,
            folderSourceMonitor: folderSourceMonitor,
            photosSourceMonitor: photosObserver,
            authorization: authorization,
            photosConnection: photosConnection,
            photosMutation: photosMutation,
            queue: runtime.jobQueue,
            executionCoordinator: executionCoordinator,
            query: GRDBAssetCatalogQueryRepository(database: runtime.database),
            tags: GRDBTagCatalogRepository(database: runtime.database),
            assetImages: assetImages,
            personalizationReview: personalizationReview,
            derivedImageCache: derivedImages,
            quarantineRootURL: quarantineRootURL,
            photosOriginalCache: photosOriginalCache,
            sourceDeletion: LibrarySourceDeletionService(
                database: runtime.database,
                cachePurger: appOwnedAssetPixelCachePurger
            ),
            interactiveIOGate: interactiveIOGate,
            appStorageLocationController: appStorageLocationController,
            portableExportDestinationPicker: AppKitPortableExportDestinationPicker(),
            portableExportSourceIsolation: PortableExportSourceIsolationValidator(
                sourceRepository: sourceRepository,
                bookmarkPort: bookmark,
                relationshipChecker: FoundationFolderRootRelationshipChecker()
            ),
            portableExporter: PortableCatalogExporter(database: runtime.database),
            worldMapCatalog: GRDBWorldMapCatalogRepository(
                database: runtime.database,
                snapshotCache: WorldMapSnapshotCache(cachesDirectory: runtime.paths.cachesDirectory)
            ),
            appVersion: BundleAppVersionProvider().currentVersion(),
            clock: clock
        )
        let trainingWorkspace = GRDBTrainingWorkspaceRepository(
            database: runtime.database
        )
        let trainingCommands = RemoteTrainingCommandService(
            catalog: service,
            review: personalizationReview,
            centroidRebuilder: modelRuntimes?.appPersonalModelRebuilder,
            adamWRebuilder: modelRuntimes?.appPersonalAdamWModelRebuilder,
            embeddingCache: modelRuntimes?.selectedAssetEmbeddingCache,
            sampleSuggester: modelRuntimes?.appPersonalSampleSuggester,
            centroidTagSuggester: modelRuntimes?.appPersonalTagLibrarySuggester,
            adamWTagSuggester: modelRuntimes?.appPersonalAdamWTagLibrarySuggester,
            localModelSuggestions: localModelSuggestions,
            standardModelSuggestions: standardModelSuggestions,
            tagSuggestionMinimumScore: { tagID, method in
                let thresholdMethod: SuggestionScoreThresholdMethod = switch method {
                case .personalCentroid: .personalCentroid
                case .personalAdamW: .personalAdamW
                }
                return try suggestionThresholds.effectiveMinScore(
                    tagID: tagID,
                    method: thresholdMethod
                )
            },
            trainingActivityStore: RemoteTrainingActivityStore(
                storageURL: runtime.paths.applicationSupportDirectory
                    .appendingPathComponent("RemoteHost", isDirectory: true)
                    .appendingPathComponent("training-activities.json")
            ),
            clock: clock
        )
        let fingerprintCompletion = FingerprintCompletionService(
            database: runtime.database,
            sourceAccess: sourceAccess,
            photosOriginals: photosAccess,
            photosOriginalCache: photosOriginalCache,
            photosFeatureImages: photosAccess,
            downloadedPreviews: featureInputImages,
            interactiveIOGate: interactiveIOGate,
            clock: clock
        )
        let featurePrintInputLoader = LibraryFeaturePrintInputLoader(
            database: runtime.database,
            sourceAccess: sourceAccess,
            photosImages: photosAccess,
            downloadedPreviews: featureInputImages,
            interactiveIOGate: interactiveIOGate
        )
        let slimmingEmbeddingService = makeAppCoreMLEmbeddingService(isEnabled: true)
        let slimmingEmbeddingLoader: CatalogSlimmingEmbeddingLoader?
        if let catalogScopeID,
           let catalogScopeUUID = UUID(uuidString: catalogScopeID)
        {
            slimmingEmbeddingLoader = CatalogSlimmingEmbeddingLoader(
                catalogScopeID: catalogScopeUUID,
                cachesDirectory: runtime.paths.cachesDirectory,
                inputLoader: featurePrintInputLoader,
                serviceProvider: { slimmingEmbeddingService }
            )
        } else {
            slimmingEmbeddingLoader = nil
        }
        let slimmingThresholdStore = UserDefaultsNearDuplicateSceneThresholdStore()
        let slimmingFeatureLoader = BudgetedFeaturePrintSlimmingLoader(service: featurePrintService)
        let optionalSlimmingEmbeddingLoader = OptionalSlimmingEmbeddingLoader(
            base: slimmingEmbeddingLoader
        )
        let sourceSimilarityIndex = SourceSimilarityIndexService(
            database: runtime.database,
            queue: runtime.jobQueue,
            featureLoader: slimmingFeatureLoader,
            thresholdReader: slimmingThresholdStore,
            clock: clock
        )
        let librarySlimming = LibrarySlimmingScanService(
            database: runtime.database,
            identicalScan: IdenticalDuplicateClusterService(database: runtime.database),
            fingerprintCompletion: fingerprintCompletion,
            featureLoader: slimmingFeatureLoader,
            embeddingLoader: optionalSlimmingEmbeddingLoader,
            thresholdReader: slimmingThresholdStore,
            sourceIndex: sourceSimilarityIndex
        )
        let librarySlimmingAnalysis = LibrarySlimmingAnalysisService(
            database: runtime.database,
            queue: runtime.jobQueue,
            fingerprintCompletion: fingerprintCompletion,
            featureLoader: slimmingFeatureLoader,
            embeddingLoader: optionalSlimmingEmbeddingLoader,
            scanner: librarySlimming,
            clock: clock
        )
        let librarySlimmingCommands = RemoteLibrarySlimmingCommandService(
            catalog: service,
            workspace: service,
            analysis: librarySlimmingAnalysis,
            thresholds: slimmingThresholdStore,
            sourceSimilarityIndex: sourceSimilarityIndex,
            recycle: librarySlimmingRecycle,
            mutationAuthorization: librarySlimmingMutationAuthorization,
            photosMutation: photosMutation,
            clock: clock
        )
        let storageMaintenanceCommands = RemoteStorageMaintenanceCommandService(
            workspace: service,
            clock: clock
        )
        let storyMedia = TimeStoryProductionMedia(images: assetImages,
            videos: FolderVideoAnalysisService(database: runtime.database, sourceAccess: sourceAccess,
                clock: clock, photosSource: photosAccess))
        let workspaceModel = LibraryWorkspaceModel(
            service: service,
            discovery: DiscoveryContext(catalog: LibraryDiscovery(database: runtime.database)) {
                DiscoverySession(catalog: $0, media: storyMedia,
                    exporter: DiscoveryFolderExporter(isolation: service.portableExportSourceIsolation))
            },
            review: personalizationReview,
            contextualTagFeed: ContextualTagFeedService(database: runtime.database),
            trainingWorkspace: trainingWorkspace,
            librarySlimming: librarySlimming,
            librarySlimmingAnalysis: librarySlimmingAnalysis,
            librarySlimmingSourceIndex: sourceSimilarityIndex,
            librarySlimmingRecycle: librarySlimmingRecycle,
            librarySlimmingMutationAuthorization: librarySlimmingMutationAuthorization,
            photosLibraryMutation: photosMutation,
            librarySlimmingThresholds: slimmingThresholdStore,
            localModelSuggestions: localModelSuggestions,
            standardModelSuggestions: standardModelSuggestions,
            appPersonalModelRebuilder: modelRuntimes?.appPersonalModelRebuilder,
            appPersonalAdamWModelRebuilder: modelRuntimes?.appPersonalAdamWModelRebuilder,
            selectedAssetEmbeddingCache: modelRuntimes?.selectedAssetEmbeddingCache,
            idleFeaturePrintCache: featurePrintService,
            appPersonalSampleSuggester: modelRuntimes?.appPersonalSampleSuggester,
            appPersonalTagLibrarySuggester: modelRuntimes?.appPersonalTagLibrarySuggester,
            appPersonalAdamWTagLibrarySuggester: modelRuntimes?.appPersonalAdamWTagLibrarySuggester,
            suggestionThresholds: suggestionThresholds,
            assetAbsolutePathResolver: LibraryAssetAbsolutePathResolver(
                database: runtime.database,
                folderAuthorization: authorization
            ),
            originalAssetOpener: AppKitLibraryOriginalAssetOpener(
                database: runtime.database,
                folderAuthorization: authorization,
                photosLibrary: photosAccess
            ),
            videoPlaybackProvider: AppKitLibraryVideoPlaybackProvider(
                database: runtime.database,
                folderAuthorization: authorization,
                photosLibrary: photosAccess
            ),
            timeStoryRuntime: {
                let packageExporter = StoryRenderPackageExporter(
                    media: storyMedia,
                    validator: TimeStoryMediaValidator(database: runtime.database)
                )
                let taskRootStore = UserDefaultsOpenMontageTaskRootStore()
                return TimeStoryFeatureRuntime(
                    candidates: TimeStoryCandidateProvider(
                        database: runtime.database,
                        query: GRDBAssetCatalogQueryRepository(database: runtime.database)
                    ),
                    planner: TimeStoryPlanner(),
                    store: TimeStoryProjectStore(
                        applicationSupportDirectory: runtime.paths.applicationSupportDirectory
                    ),
                    validator: TimeStoryMediaValidator(database: runtime.database),
                    renderer: AVFoundationTimeStoryRenderer(
                        media: storyMedia,
                        temporaryDirectory: runtime.paths.cachesDirectory
                            .appendingPathComponent("TimeStoryRendering", isDirectory: true)
                    ),
                    packageExporter: packageExporter,
                    openMontageTasks: FileOpenMontageStoryTaskClient(
                        rootProvider: taskRootStore,
                        packageExporter: packageExporter,
                        installationID: taskRootStore.installationID
                    ),
                    creativeRootProvider: taskRootStore,
                    media: storyMedia,
                    clock: clock
                )
            }(),
            clock: clock
        )
        let generalSettingsCommands: (any RemoteGeneralSettingsCommandPort)? = {
            guard let modelSettings,
                  let idlePrewarmSettings,
                  let toolbarDisplayModeSettings
            else { return nil }
            return RemoteGeneralSettingsCommandService(
                modelSettings: modelSettings,
                idlePrewarmSettings: idlePrewarmSettings,
                toolbarDisplayModeSettings: toolbarDisplayModeSettings,
                workspace: workspaceModel
            )
        }()
        let sourceManagementCommands = RemoteSourceManagementCommandService(
            workspace: service,
            mutationAuthorization: librarySlimmingMutationAuthorization,
            photosMutation: photosMutation,
            workspaceNoticeRecorder: workspaceModel,
            clock: clock
        )
        PhoneArchiveImportProcessHolder.attach(database: runtime.database, resumeHostJobs: true)
        RemoteHostProcessHolder.attach(
            database: runtime.database,
            catalog: service,
            review: personalizationReview,
            trainingWorkspace: trainingWorkspace,
            trainingCommands: trainingCommands,
            librarySlimmingAnalysis: librarySlimmingAnalysis,
            librarySlimmingCommands: librarySlimmingCommands,
            sourceManagementCommands: sourceManagementCommands,
            storageMaintenanceCommands: storageMaintenanceCommands,
            generalSettingsCommands: generalSettingsCommands,
            workspaceNotices: workspaceModel,
            onTagCommit: { [weak workspaceModel] in workspaceModel?.remoteTagsDidChange() },
            mediaResources: ProductionRemoteMediaResourceProvider(
                database: runtime.database,
                folderAuthorization: authorization,
                photosLibrary: photosAccess
            ),
            originalAssetOpener: AppKitLibraryOriginalAssetOpener(
                database: runtime.database,
                folderAuthorization: authorization,
                photosLibrary: photosAccess
            ),
            hostAppVersion: BundleAppVersionProvider().currentVersion()
        )
        USBPhotoImportLink.shared.startAutomaticConnection()
        PhoneArchiveImportProcessHolder.recoverPreparedOutboundMacTagDecisions()
        workspaceModel.videoAnalysisService = FolderVideoAnalysisService(
            database: runtime.database, sourceAccess: sourceAccess, clock: clock, photosSource: photosAccess)
        return workspaceModel
    }

    static func makeAppCoreMLEmbeddingService(
        isEnabled: Bool,
        bundle: Bundle = .main
    ) -> AppCoreMLEmbeddingService {
        let artifactDirectory = bundle.resourceURL?
            .appendingPathComponent("DINOv2Small", isDirectory: true)
            ?? URL(fileURLWithPath: "/__ImageAllMissingBundleResource__")
        return AppCoreMLEmbeddingService(
            isEnabled: isEnabled,
            artifactDirectory: artifactDirectory
        )
    }

    static func makeAppCoreMLEmbeddingCache(
        isEnabled: Bool,
        cachesDirectory: URL,
        bundle: Bundle = .main
    ) -> AppCoreMLEmbeddingCache {
        AppCoreMLEmbeddingCache(
            cachesDirectory: cachesDirectory,
            service: makeAppCoreMLEmbeddingService(
                isEnabled: isEnabled,
                bundle: bundle
            )
        )
    }

    @MainActor
    static func makeAppModelSettingsModel(
        defaults: UserDefaults = .standard,
        bundle: Bundle = .main
    ) -> AppModelSettingsModel {
        AppModelSettingsModel(
            coordinator: makeAppModelActivationCoordinator(
                defaults: defaults,
                bundle: bundle
            )
        )
    }

    static func makeAppModelActivationCoordinator(
        defaults: UserDefaults = .standard,
        bundle: Bundle = .main
    ) -> AppModelActivationCoordinator {
        let preferenceStore = UserDefaultsModelEnablementPreferenceStore(
            defaults: defaults
        )
        return AppModelActivationCoordinator(
            preferenceStore: preferenceStore,
            serviceFactory: {
                makeAppCoreMLEmbeddingService(
                    isEnabled: true,
                    bundle: bundle
                )
            }
        )
    }

    @MainActor
    static func makeAppModelSettingsModel(
        coordinator: AppModelActivationCoordinator
    ) -> AppModelSettingsModel {
        AppModelSettingsModel(coordinator: coordinator)
    }

    static func makeLocalModelSuggestionRuntime() -> LocalModelSuggestionRuntime? {
        nil
    }
}

#if DEBUG
private struct RejectedDevelopmentAppPathsResolver: AppPathsResolving {
    func resolve() throws -> AppPaths {
        throw AppPathsError.resolutionFailed
    }

    func ensureRequiredDirectories(for _: AppPaths) throws {
        throw AppPathsError.resolutionFailed
    }
}
#endif
