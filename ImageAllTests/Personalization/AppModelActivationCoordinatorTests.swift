import Combine
import Foundation
import XCTest
@testable import ImageAll

final class AppModelActivationCoordinatorTests: XCTestCase {
    func testReadyServiceSharesTheActivatedInstanceAndDisablingHidesIt() async {
        let store = UserDefaultsModelEnablementPreferenceStore(
            defaults: makeIsolatedUserDefaults()
        )
        let factory = ModelServiceFactoryRecorder(
            artifactDirectory: projectArtifactDirectory()
        )
        let coordinator = AppModelActivationCoordinator(
            preferenceStore: store,
            serviceFactory: factory.makeService
        )

        guard case let .ready(identity) = await coordinator.setEnabled(true) else {
            return XCTFail("expected fixed Core ML artifact to be ready")
        }
        let readyService = await coordinator.readyService()

        XCTAssertEqual(readyService?.availability, .ready(identity))
        XCTAssertEqual(factory.callCount, 1)

        _ = await coordinator.setEnabled(false)
        let disabledService = await coordinator.readyService()
        XCTAssertNil(disabledService)
        XCTAssertEqual(factory.callCount, 1)
    }

    func testNewInstallStartsDisabledWithoutCreatingModelService() async {
        let defaults = makeIsolatedUserDefaults()
        let store = UserDefaultsModelEnablementPreferenceStore(defaults: defaults)
        let factory = ModelServiceFactoryRecorder()
        let coordinator = AppModelActivationCoordinator(
            preferenceStore: store,
            serviceFactory: factory.makeMissingService
        )

        let state = await coordinator.start()

        XCTAssertEqual(state, .disabled)
        XCTAssertFalse(store.isEnabled)
        XCTAssertEqual(factory.callCount, 0)
    }

    @MainActor
    func testEnablingValidatesOffMainAndReturnsReadyIdentity() async {
        let store = UserDefaultsModelEnablementPreferenceStore(
            defaults: makeIsolatedUserDefaults()
        )
        let factory = ModelServiceFactoryRecorder(
            artifactDirectory: projectArtifactDirectory()
        )
        let coordinator = AppModelActivationCoordinator(
            preferenceStore: store,
            serviceFactory: factory.makeService
        )

        let state = await coordinator.setEnabled(true)

        guard case let .ready(identity) = state else {
            return XCTFail("expected fixed Core ML artifact to be ready")
        }
        XCTAssertTrue(store.isEnabled)
        XCTAssertEqual(factory.callCount, 1)
        XCTAssertFalse(factory.wasCalledOnMainThread)
        XCTAssertEqual(identity.modelID, "facebook/dinov2-small")
        XCTAssertEqual(identity.elementCount, 384)
    }

    func testMissingArtifactKeepsEnabledIntentAndReportsUnavailable() async {
        let store = UserDefaultsModelEnablementPreferenceStore(
            defaults: makeIsolatedUserDefaults()
        )
        let factory = ModelServiceFactoryRecorder()
        let coordinator = AppModelActivationCoordinator(
            preferenceStore: store,
            serviceFactory: factory.makeMissingService
        )

        let state = await coordinator.setEnabled(true)

        XCTAssertEqual(state, .unavailable(.artifactMissing))
        XCTAssertTrue(store.isEnabled)
        XCTAssertEqual(factory.callCount, 1)
    }

    func testRepeatedEnableDoesNotRetryInitialization() async {
        let store = UserDefaultsModelEnablementPreferenceStore(
            defaults: makeIsolatedUserDefaults()
        )
        let factory = ModelServiceFactoryRecorder()
        let coordinator = AppModelActivationCoordinator(
            preferenceStore: store,
            serviceFactory: factory.makeMissingService
        )

        let firstState = await coordinator.setEnabled(true)
        let repeatedState = await coordinator.setEnabled(true)

        XCTAssertEqual(firstState, .unavailable(.artifactMissing))
        XCTAssertEqual(repeatedState, firstState)
        XCTAssertEqual(factory.callCount, 1)
    }

    @MainActor
    func testSettingsModelShowsValidatingWhileActivationRuns() async {
        let store = UserDefaultsModelEnablementPreferenceStore(
            defaults: makeIsolatedUserDefaults()
        )
        let factory = ModelServiceFactoryRecorder(blocksUntilReleased: true)
        let coordinator = AppModelActivationCoordinator(
            preferenceStore: store,
            serviceFactory: factory.makeMissingService
        )
        let model = AppModelSettingsModel(coordinator: coordinator)

        model.setEnabled(true)

        XCTAssertTrue(model.isEnabled)
        XCTAssertEqual(model.state, .validating)
        let didStart = await waitUntil { factory.callCount == 1 }
        XCTAssertTrue(didStart)
        factory.release()
        let didFinish = await waitUntil {
            model.state == .unavailable(.artifactMissing)
        }
        XCTAssertTrue(didFinish)
    }

    @MainActor
    func testSettingsModelStartRevalidatesPersistedEnabledPreferenceOnce() async {
        let store = UserDefaultsModelEnablementPreferenceStore(
            defaults: makeIsolatedUserDefaults()
        )
        store.isEnabled = true
        let factory = ModelServiceFactoryRecorder()
        let coordinator = AppModelActivationCoordinator(
            preferenceStore: store,
            serviceFactory: factory.makeMissingService
        )
        let model = AppModelSettingsModel(coordinator: coordinator)

        XCTAssertTrue(model.isEnabled)
        XCTAssertEqual(model.state, .validating)

        await model.start()
        await model.start()

        XCTAssertEqual(model.state, .unavailable(.artifactMissing))
        XCTAssertEqual(factory.callCount, 1)
    }

    @MainActor
    func testUnavailableSettingsPresentationIsSanitized() async {
        let store = UserDefaultsModelEnablementPreferenceStore(
            defaults: makeIsolatedUserDefaults()
        )
        let factory = ModelServiceFactoryRecorder()
        let coordinator = AppModelActivationCoordinator(
            preferenceStore: store,
            serviceFactory: factory.makeMissingService
        )
        let model = AppModelSettingsModel(coordinator: coordinator)

        model.setEnabled(true)
        _ = await waitUntil {
            model.state == .unavailable(.artifactMissing)
        }

        XCTAssertEqual(model.statusText, "模型不可用")
        XCTAssertEqual(model.modelText, "DINOv2 Small")
        XCTAssertEqual(model.runtimeText, "App 内 Core ML（本机）")
        XCTAssertEqual(
            model.detailText,
            "模型文件缺失。浏览和人工标签仍可使用。"
        )
        XCTAssertFalse(model.detailText.contains("/"))
        XCTAssertFalse(model.detailText.localizedCaseInsensitiveContains("http"))
        XCTAssertFalse(model.detailText.localizedCaseInsensitiveContains("python"))
    }

    @MainActor
    func testReadySettingsPresentationUsesValidatedModelIdentity() async {
        let store = UserDefaultsModelEnablementPreferenceStore(
            defaults: makeIsolatedUserDefaults()
        )
        let factory = ModelServiceFactoryRecorder(
            artifactDirectory: projectArtifactDirectory()
        )
        let coordinator = AppModelActivationCoordinator(
            preferenceStore: store,
            serviceFactory: factory.makeService
        )
        let model = AppModelSettingsModel(coordinator: coordinator)

        model.setEnabled(true)
        _ = await waitUntil {
            if case .ready = model.state { return true }
            return false
        }

        XCTAssertEqual(model.statusText, "模型已就绪")
        XCTAssertEqual(model.modelText, "facebook/dinov2-small")
    }

    func testDisablingReleasesLoadedServiceAndAllowsExplicitRetry() async {
        let store = UserDefaultsModelEnablementPreferenceStore(
            defaults: makeIsolatedUserDefaults()
        )
        let factory = ModelServiceFactoryRecorder(
            artifactDirectory: projectArtifactDirectory()
        )
        let coordinator = AppModelActivationCoordinator(
            preferenceStore: store,
            serviceFactory: factory.makeService
        )

        _ = await coordinator.setEnabled(true)
        XCTAssertTrue(factory.isLastServiceAlive)

        let disabledState = await coordinator.setEnabled(false)

        XCTAssertEqual(disabledState, .disabled)
        XCTAssertFalse(store.isEnabled)
        XCTAssertFalse(factory.isLastServiceAlive)

        guard case .ready = await coordinator.setEnabled(true) else {
            return XCTFail("expected explicit off-on retry to reload the model")
        }
        XCTAssertEqual(factory.callCount, 2)
    }

    func testConcurrentEnableRequestsShareOneInitialization() async {
        let store = UserDefaultsModelEnablementPreferenceStore(
            defaults: makeIsolatedUserDefaults()
        )
        let factory = ModelServiceFactoryRecorder()
        let coordinator = AppModelActivationCoordinator(
            preferenceStore: store,
            serviceFactory: factory.makeMissingService
        )

        let states = await withTaskGroup(
            of: AppModelActivationState.self,
            returning: [AppModelActivationState].self
        ) { group in
            for _ in 0..<8 {
                group.addTask {
                    await coordinator.setEnabled(true)
                }
            }
            var values: [AppModelActivationState] = []
            for await state in group {
                values.append(state)
            }
            return values
        }

        XCTAssertEqual(states.count, 8)
        XCTAssertTrue(states.allSatisfy {
            $0 == .unavailable(.artifactMissing)
        })
        XCTAssertEqual(factory.callCount, 1)
    }

    func testNewCoordinatorRevalidatesPersistedIntentAfterArtifactChanges() async {
        let store = UserDefaultsModelEnablementPreferenceStore(
            defaults: makeIsolatedUserDefaults()
        )
        let missingFactory = ModelServiceFactoryRecorder()
        let oldCoordinator = AppModelActivationCoordinator(
            preferenceStore: store,
            serviceFactory: missingFactory.makeMissingService
        )

        let oldState = await oldCoordinator.setEnabled(true)
        XCTAssertEqual(oldState, .unavailable(.artifactMissing))

        let updatedFactory = ModelServiceFactoryRecorder(
            artifactDirectory: projectArtifactDirectory()
        )
        let newCoordinator = AppModelActivationCoordinator(
            preferenceStore: store,
            serviceFactory: updatedFactory.makeService
        )
        guard case .ready = await newCoordinator.start() else {
            return XCTFail("expected a new lifecycle to validate the updated artifact")
        }
        XCTAssertEqual(missingFactory.callCount, 1)
        XCTAssertEqual(updatedFactory.callCount, 1)
    }

    @MainActor
    func testSettingsShowsReferenceWithoutApplyingUntilUserConfirms() async {
        let tagID = UUID()
        let thresholds = FakeSuggestionThresholdPort(
            rows: [
                SuggestionTagThresholdOverrideRow(
                    tagID: tagID,
                    displayName: "板栗",
                    overrides: [:]
                ),
            ],
            references: [
                tagID: [
                    .featureKnn: SuggestionThresholdReference(
                        minScore: 0.42,
                        rejectedSampleCount: 8
                    ),
                ],
            ]
        )
        let store = UserDefaultsModelEnablementPreferenceStore(
            defaults: makeIsolatedUserDefaults()
        )
        let factory = ModelServiceFactoryRecorder()
        let model = AppModelSettingsModel(
            coordinator: AppModelActivationCoordinator(
                preferenceStore: store,
                serviceFactory: factory.makeMissingService
            )
        )

        let loaded = expectation(description: "Background references loaded")
        let subscription = model.$suggestionReferences.first(where: { !$0.isEmpty }).sink { _ in loaded.fulfill() }
        model.attachSuggestionThresholds(thresholds)
        XCTAssertTrue(model.suggestionOverrides.isEmpty)
        model.refreshSuggestionThresholds()
        XCTAssertTrue(model.suggestionOverrides.isEmpty)

        model.openSuggestionOverrides()
        await fulfillment(of: [loaded], timeout: 2)
        subscription.cancel()

        XCTAssertEqual(model.suggestionOverrides.first?.tagID, tagID)
        XCTAssertEqual(
            model.suggestionReference(tagID: tagID, method: .featureKnn),
            SuggestionThresholdReference(minScore: 0.42, rejectedSampleCount: 8)
        )
        XCTAssertNil(thresholds.overrideValue(tagID: tagID, method: .featureKnn))

        model.applySuggestionReference(tagID: tagID, method: .featureKnn)

        XCTAssertEqual(thresholds.overrideValue(tagID: tagID, method: .featureKnn), 0.42)
        XCTAssertEqual(model.suggestionOverrides.first?.overrides[.featureKnn], 0.42)

        model.closeSuggestionOverrides()
        model.refreshSuggestionThresholds()
        XCTAssertTrue(model.suggestionOverrides.isEmpty)
        XCTAssertTrue(model.suggestionReferences.isEmpty)
    }

    @MainActor
    func testSettingsPrunesPendingSuggestionsUsingEffectiveThreshold() throws {
        let tagID = UUID()
        let thresholds = FakeSuggestionThresholdPort(
            rows: [
                SuggestionTagThresholdOverrideRow(
                    tagID: tagID,
                    displayName: "猫",
                    overrides: [.featureKnn: 0.42]
                ),
            ],
            references: [:],
            pruneResult: 3
        )
        let model = AppModelSettingsModel(
            coordinator: AppModelActivationCoordinator(
                preferenceStore: UserDefaultsModelEnablementPreferenceStore(
                    defaults: makeIsolatedUserDefaults()
                ),
                serviceFactory: ModelServiceFactoryRecorder().makeMissingService
            )
        )
        model.attachSuggestionThresholds(thresholds)

        let deleted = try model.prunePendingSuggestionsBelowThreshold(
            tagID: tagID,
            method: .featureKnn
        )

        XCTAssertEqual(deleted, 3)
        XCTAssertEqual(thresholds.lastPrunedTagID, tagID)
        XCTAssertEqual(thresholds.lastPrunedMethod, .featureKnn)
        XCTAssertEqual(thresholds.lastPrunedMinScore, 0.42)
    }

    private func makeIsolatedUserDefaults() -> UserDefaults {
        let suiteName = "AppModelActivationCoordinatorTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            UserDefaults(suiteName: suiteName)?
                .removePersistentDomain(forName: suiteName)
        }
        return defaults
    }

    private func projectArtifactDirectory() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("ImageAll/Resources/Models/DINOv2Small")
    }

    @MainActor
    private func waitUntil(
        timeoutSeconds: TimeInterval = 2,
        condition: () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }
}

private final class ModelServiceFactoryRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let artifactDirectory: URL
    private let blocksUntilReleased: Bool
    private let releaseSemaphore = DispatchSemaphore(value: 0)
    private var calls = 0
    private var mainThreadCalls = 0
    private weak var lastService: AppCoreMLEmbeddingService?

    init(
        artifactDirectory: URL = URL(
            fileURLWithPath: "/definitely/missing/coreml-artifact"
        ),
        blocksUntilReleased: Bool = false
    ) {
        self.artifactDirectory = artifactDirectory
        self.blocksUntilReleased = blocksUntilReleased
    }

    var callCount: Int {
        lock.withLock { calls }
    }

    var wasCalledOnMainThread: Bool {
        lock.withLock { mainThreadCalls > 0 }
    }

    var isLastServiceAlive: Bool {
        lock.withLock { lastService != nil }
    }

    func makeService() -> AppCoreMLEmbeddingService {
        lock.withLock {
            calls += 1
            if Thread.isMainThread {
                mainThreadCalls += 1
            }
        }
        if blocksUntilReleased {
            releaseSemaphore.wait()
        }
        let service = AppCoreMLEmbeddingService(
            isEnabled: true,
            artifactDirectory: artifactDirectory
        )
        lock.withLock { lastService = service }
        return service
    }

    func makeMissingService() -> AppCoreMLEmbeddingService {
        makeService()
    }

    func release() {
        releaseSemaphore.signal()
    }
}

private final class FakeSuggestionThresholdPort: SuggestionThresholdPort, @unchecked Sendable {
    private let lock = NSLock()
    private var rows: [SuggestionTagThresholdOverrideRow]
    private let references: [UUID: [SuggestionScoreThresholdMethod: SuggestionThresholdReference]]
    private let pruneResult: Int
    private var storedLastPrunedTagID: UUID?
    private var storedLastPrunedMethod: SuggestionScoreThresholdMethod?
    private var storedLastPrunedMinScore: Double?

    var lastPrunedTagID: UUID? { lock.withLock { storedLastPrunedTagID } }
    var lastPrunedMethod: SuggestionScoreThresholdMethod? {
        lock.withLock { storedLastPrunedMethod }
    }
    var lastPrunedMinScore: Double? { lock.withLock { storedLastPrunedMinScore } }

    init(
        rows: [SuggestionTagThresholdOverrideRow],
        references: [UUID: [SuggestionScoreThresholdMethod: SuggestionThresholdReference]],
        pruneResult: Int = 0
    ) {
        self.rows = rows
        self.references = references
        self.pruneResult = pruneResult
    }

    func defaults() throws -> SuggestionThresholdDefaults { .factory }

    func setDefault(
        method _: SuggestionScoreThresholdMethod,
        minScore _: Double,
        updatedAtMs _: Int64
    ) throws {}

    func overrideMinScore(
        tagID: UUID,
        method: SuggestionScoreThresholdMethod
    ) throws -> Double? {
        overrideValue(tagID: tagID, method: method)
    }

    func setOverride(
        tagID: UUID,
        method: SuggestionScoreThresholdMethod,
        minScore: Double,
        updatedAtMs _: Int64
    ) throws {
        lock.withLock {
            guard let index = rows.firstIndex(where: { $0.tagID == tagID }) else { return }
            var overrides = rows[index].overrides
            overrides[method] = minScore
            rows[index] = SuggestionTagThresholdOverrideRow(
                tagID: rows[index].tagID,
                displayName: rows[index].displayName,
                overrides: overrides
            )
        }
    }

    func clearOverride(
        tagID: UUID,
        method: SuggestionScoreThresholdMethod
    ) throws {
        lock.withLock {
            guard let index = rows.firstIndex(where: { $0.tagID == tagID }) else { return }
            var overrides = rows[index].overrides
            overrides.removeValue(forKey: method)
            rows[index] = SuggestionTagThresholdOverrideRow(
                tagID: rows[index].tagID,
                displayName: rows[index].displayName,
                overrides: overrides
            )
        }
    }

    func effectiveMinScore(
        tagID: UUID,
        method: SuggestionScoreThresholdMethod
    ) throws -> Double {
        overrideValue(tagID: tagID, method: method) ?? 0
    }

    func referenceSuggestion(
        tagID: UUID,
        method: SuggestionScoreThresholdMethod
    ) throws -> SuggestionThresholdReference? {
        references[tagID]?[method]
    }

    func listTagOverrides() throws -> [SuggestionTagThresholdOverrideRow] {
        lock.withLock { rows }
    }

    func prunePendingBelowThreshold(
        tagID: UUID,
        method: SuggestionScoreThresholdMethod,
        minScore: Double
    ) throws -> Int {
        lock.withLock {
            storedLastPrunedTagID = tagID
            storedLastPrunedMethod = method
            storedLastPrunedMinScore = minScore
        }
        return pruneResult
    }

    func overrideValue(
        tagID: UUID,
        method: SuggestionScoreThresholdMethod
    ) -> Double? {
        lock.withLock {
            rows.first(where: { $0.tagID == tagID })?.overrides[method]
        }
    }
}
