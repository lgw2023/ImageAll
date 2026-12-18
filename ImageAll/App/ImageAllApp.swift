import SwiftUI

#if !IMAGEALL_DEMO
@main
#endif
struct ImageAllApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var settingsSection: AppModelSettingsSection = .general
    @StateObject private var startupModel: CatalogStartupModel
    @StateObject private var modelSettingsModel: AppModelSettingsModel
    @StateObject private var idlePrewarmSettingsModel: IdleThumbnailPrewarmSettingsModel
    @StateObject private var toolbarDisplayModeSettingsModel: ToolbarDisplayModeSettingsModel
    @StateObject private var photosOriginalStorageSettingsModel: PhotosOriginalStorageSettingsModel

    init() {
        let root = CompositionRoot()
        let modelActivationCoordinator = CompositionRoot.makeAppModelActivationCoordinator()
        let modelSettings = CompositionRoot.makeAppModelSettingsModel(
            coordinator: modelActivationCoordinator
        )
        let idlePrewarmSettings = IdleThumbnailPrewarmSettingsModel()
        let toolbarDisplayModeSettings = ToolbarDisplayModeSettingsModel()
        let photosOriginalStorageSettings = PhotosOriginalStorageSettingsModel()
        _modelSettingsModel = StateObject(wrappedValue: modelSettings)
        _idlePrewarmSettingsModel = StateObject(wrappedValue: idlePrewarmSettings)
        _toolbarDisplayModeSettingsModel = StateObject(wrappedValue: toolbarDisplayModeSettings)
        _photosOriginalStorageSettingsModel = StateObject(
            wrappedValue: photosOriginalStorageSettings
        )
        _startupModel = StateObject(
            wrappedValue: root.makeStartupModel(
                modelActivationCoordinator: modelActivationCoordinator,
                modelSettings: modelSettings,
                idlePrewarmSettings: idlePrewarmSettings,
                toolbarDisplayModeSettings: toolbarDisplayModeSettings
            )
        )
    }

    var body: some Scene {
        WindowGroup {
#if DEBUG
            if let trialRoot = ProcessInfo.processInfo.environment["IMAGEALL_TIME_STORY_TRIAL_ROOT"] {
                TimeStoryTrialContainer(rootPath: trialRoot)
            } else if ProcessInfo.processInfo.environment["IMAGEALL_TIME_STORY_UI_VERIFICATION"] == "1" {
                TimeStoryVerificationContainer()
            } else {
                productionRoot
            }
#else
            productionRoot
#endif
        }
        Settings {
            AppModelSettingsView(
                model: modelSettingsModel,
                idlePrewarmSettings: idlePrewarmSettingsModel,
                toolbarDisplayModeSettings: toolbarDisplayModeSettingsModel,
                photosOriginalStorageSettings: photosOriginalStorageSettingsModel,
                selectedSection: $settingsSection
            )
            .onAppear { attachSettingsPortsIfReady() }
            .onChange(of: startupModel.workspaceModel != nil) { _, _ in
                attachSettingsPortsIfReady()
            }
        }
    }

    private var productionRoot: some View {
            RootView(
                presentation: startupModel.presentation,
                workspaceModel: startupModel.workspaceModel,
                onCancelStorageMigration: {
                    startupModel.cancelStorageMigration()
                },
                onRetryBootstrap: {
                    startupModel.retryBootstrap()
                },
                selectPhoneImportSettings: { settingsSection = .devicesAndImport }
            )
            .environmentObject(toolbarDisplayModeSettingsModel)
            .task { await modelSettingsModel.start() }
            .onAppear { attachSettingsPortsIfReady() }
            .onChange(of: startupModel.workspaceModel != nil) { _, _ in
                attachSettingsPortsIfReady()
            }
            .onChange(of: idlePrewarmSettingsModel.isEnabled) { _, enabled in
                startupModel.workspaceModel?.setIdleThumbnailPrewarmEnabled(enabled)
            }
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return }
                Task {
                    await startupModel.workspaceModel?.applicationDidBecomeActive()
                }
            }
    }

    private func attachSettingsPortsIfReady() {
        modelSettingsModel.attachSuggestionThresholds(
            startupModel.workspaceModel?.suggestionThresholdPortForSettings
        )
        if let workspaceModel = startupModel.workspaceModel {
            workspaceModel.setIdleThumbnailPrewarmEnabled(idlePrewarmSettingsModel.isEnabled)
        }
    }
}
