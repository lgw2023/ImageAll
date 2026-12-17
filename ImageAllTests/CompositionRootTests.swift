import AppKit
import CoreGraphics
import XCTest
@testable import ImageAll

@MainActor
final class CompositionRootTests: XCTestCase {
    func testDevelopmentRootEnvironmentIsolatesProductionCatalogPaths() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ImageAll-DevelopmentRoot-\(UUID().uuidString)", isDirectory: true)
        let dependencies = CompositionRoot.makeProductionDependencies(
            environment: ["IMAGEALL_DEVELOPMENT_ROOT": root.path]
        )

        let paths = try dependencies.pathsResolver.resolve()

        XCTAssertEqual(
            paths.applicationSupportDirectory,
            root.appendingPathComponent("Application Support/ImageAll", isDirectory: true)
        )
        XCTAssertEqual(
            paths.catalogDatabaseURL,
            root.appendingPathComponent(
                "Application Support/ImageAll/Catalog/ImageAll.sqlite",
                isDirectory: false
            )
        )
        XCTAssertEqual(
            paths.cachesDirectory,
            root.appendingPathComponent("Caches/ImageAll", isDirectory: true)
        )
    }

    func testDevelopmentRootEnvironmentRejectsRelativePathInsteadOfFallingBack() {
        let dependencies = CompositionRoot.makeProductionDependencies(
            environment: ["IMAGEALL_DEVELOPMENT_ROOT": "relative/path"]
        )

        XCTAssertThrowsError(try dependencies.pathsResolver.resolve())
    }

    func testBundledStandardOntologyIncludesApprovedIdentityAndConcepts() {
        let package = StandardOntologyCatalog.bundledSceneFixture
        XCTAssertEqual(package.ontologyID, "imageall-public-fixture")
        XCTAssertEqual(package.ontologyRevision, "ontology-v1")
        XCTAssertEqual(package.provider, "rgb-linear")
        XCTAssertEqual(package.modelID, "imageall/fixture-scene-linear")
        XCTAssertEqual(package.modelRevision, "model-v1")
        XCTAssertEqual(package.preprocessingRevision, "rgb-channel-mean-v1")
        XCTAssertEqual(package.mappingRevision, "mapping-v1")
        XCTAssertEqual(package.policyRevision, "policy-v1")
        XCTAssertEqual(package.concepts.map(\.conceptID), [
            "scene.environment", "scene.outdoor", "scene.water",
        ])
    }

    func testBundledSceneCapabilityRequiresOptInAndAnIntactApprovedManifest() async throws {
        let contents = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        let url = contents.appendingPathComponent("Resources/TinyCLIPScenes")
        let disabled = AppSceneSuggestionClient(directory: url, isEnabled: { false })
        let unavailable = try await disabled.standardCapability()
        XCTAssertEqual(unavailable, .unavailable)
        let client = AppSceneSuggestionClient(directory: url, isEnabled: { true })
        let capability = try await client.standardCapability()
        XCTAssertEqual(capability, .available(StandardOntologyCatalog.tinyCLIPScenes.capability))

        let altered = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: altered, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: altered) }
        try Data("{}".utf8).write(to: altered.appendingPathComponent("manifest.json"))
        do {
            _ = try await AppSceneSuggestionClient(directory: altered, isEnabled: { true }).standardCapability()
            XCTFail("An altered manifest must fail capability discovery")
        } catch let error as LocalModelSuggestionClientError {
            XCTAssertEqual(error, .identityMismatch)
        }
    }

    func testProductionCompositionRootDoesNotCreateLoopbackRuntime() {
        XCTAssertNil(
            CompositionRoot.makeLocalModelSuggestionRuntime()
        )
    }

    func testProductionCoreMLFactoryLoadsBundledArtifactWhenEnabled() throws {
        let testBundleURL = Bundle(for: CompositionRootTests.self).bundleURL
        let appBundleURL = testBundleURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let appBundle = try XCTUnwrap(Bundle(url: appBundleURL))

        let service = CompositionRoot.makeAppCoreMLEmbeddingService(
            isEnabled: true,
            bundle: appBundle
        )

        guard case let .ready(identity) = service.availability else {
            return XCTFail(
                "expected the bundled Core ML artifact to be ready, got \(service.availability)"
            )
        }
        XCTAssertEqual(identity.modelID, "facebook/dinov2-small")
        XCTAssertEqual(identity.elementCount, 384)
    }

    func testProductionCoreMLCacheFactoryGeneratesAnIdentityMatchedEmbedding() throws {
        let cacheRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let cache = CompositionRoot.makeAppCoreMLEmbeddingCache(
            isEnabled: true,
            cachesDirectory: cacheRoot,
            bundle: try appBundle()
        )

        let result = try cache.embedding(
            for: generatedImage(),
            key: AppCoreMLEmbeddingCacheKey(
                catalogScopeID: UUID(),
                assetID: UUID(),
                contentRevision: 1
            )
        )

        XCTAssertEqual(result.origin, .generated)
        XCTAssertEqual(result.identity.modelID, "facebook/dinov2-small")
        XCTAssertEqual(result.values.count, 384)
    }

    func testProductionModelSettingsFactoryStartsNewInstallDisabled() async {
        let suiteName = "CompositionRootTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = CompositionRoot.makeAppModelSettingsModel(
            defaults: defaults
        )

        await model.start()

        XCTAssertFalse(model.isEnabled)
        XCTAssertEqual(model.state, .disabled)
    }

    func testProductionCompositionSharesActivatedCoreMLWithWorkspaceRebuild() async throws {
        let suiteName = "CompositionRootTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let activation = CompositionRoot.makeAppModelActivationCoordinator(
            defaults: defaults,
            bundle: try appBundle()
        )
        let settings = CompositionRoot.makeAppModelSettingsModel(
            coordinator: activation
        )
        settings.setEnabled(true)
        let activated = await waitUntil(timeoutSeconds: 5) {
            if case .ready = settings.state { return true }
            return false
        }
        XCTAssertTrue(activated)
        let tempRoot = try StartupTestSupport.makeTempRoot(testCase: self)
        let dependencies = StartupTestSupport.makeDependencies(root: tempRoot)
        guard case let .ready(token) = CatalogBootstrapCoordinator(dependencies: dependencies).bootstrap() else {
            return XCTFail("Synthetic catalog bootstrap failed")
        }
        defer { try? token.close() }
        let runtimes = try XCTUnwrap(CompositionRoot.WorkspaceModelRuntimes(
            runtime: token.runtime, catalogScopeID: try token.runtime.database.catalogScopeID(),
            activation: activation, clock: dependencies.clock
        ))
        let workspace = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(id: UUID(), displayName: "Fixture", state: .active),
                reconciledItems: []
            ),
            appPersonalModelRebuilder: runtimes.appPersonalModelRebuilder,
            selectedAssetEmbeddingCache: runtimes.selectedAssetEmbeddingCache
        )
        XCTAssertTrue(workspace.supportsPersonalModelRebuild)
        XCTAssertTrue(workspace.supportsSelectedAssetEmbeddingCache)
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: generatedImage()).representation(using: .png, properties: [:]))
        let embedding = try await runtimes.selectedAssetEmbeddingCache.cacheSelectedAsset(
            assetID: UUID(), contentRevision: 1, imageData: { png }
        )
        XCTAssertEqual(embedding.values.count, 384)
    }

    func testCompositionRootProducesFoundationReadyPresentation() async throws {
        let root = try StartupTestSupport.makeTempRoot(testCase: self)
        let dependencies = StartupTestSupport.makeDependencies(root: root)
        let model = CatalogStartupModel(dependencies: dependencies)

        XCTAssertEqual(model.presentation.productName, "ImageAll")
        XCTAssertTrue(
            model.presentation.foundationReady,
            "foundationReady must indicate the app shell and dependency assembly have started"
        )

        let ready = await waitUntil(timeoutSeconds: 5) {
            if case .catalogReady = model.presentation.catalogState {
                return true
            }
            return false
        }
        XCTAssertTrue(ready)
        try model.closeForTesting()
    }

    private func waitUntil(timeoutSeconds: TimeInterval, condition: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if condition() {
                return true
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return condition()
    }

    private func appBundle() throws -> Bundle {
        let testBundleURL = Bundle(for: CompositionRootTests.self).bundleURL
        let appBundleURL = testBundleURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try XCTUnwrap(Bundle(url: appBundleURL))
    }

    private func generatedImage() throws -> CGImage {
        guard let context = CGContext(
            data: nil,
            width: 64,
            height: 64,
            bitsPerComponent: 8,
            bytesPerRow: 64 * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw CompositionRootTestError.imageCreationFailed
        }
        context.setFillColor(red: 0.25, green: 0.5, blue: 0.75, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        guard let image = context.makeImage() else {
            throw CompositionRootTestError.imageCreationFailed
        }
        return image
    }

    private enum CompositionRootTestError: Error {
        case imageCreationFailed
    }
}
