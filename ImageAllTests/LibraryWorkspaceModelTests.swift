import AppKit
import Combine
import Foundation
import GRDB
import Photos
import SwiftUI
import WebKit
import XCTest
@testable import ImageAll

@MainActor
final class LibraryWorkspaceModelTests: XCTestCase {
    func testToolbarMenuBuildsCurrentEntriesWhenRequested() throws {
        _ = NSApplication.shared
        let coordinator = LibraryDeferredToolbarMenu.Coordinator()
        var builds = 0
        var selected = false
        coordinator.entries = {
            builds += 1
            return [
                .action(selected ? "已选示例筛选" : "示例筛选", selected: selected, help: "测试筛选操作") {
                    selected.toggle()
                },
            ]
        }

        let menu = coordinator.popupMenu
        XCTAssertEqual(builds, 0)
        XCTAssertEqual(menu.items.count, 1)
        coordinator.menuNeedsUpdate(menu)

        XCTAssertEqual(builds, 1)
        let first = try XCTUnwrap(menu.items.last)
        XCTAssertEqual(first.title, "示例筛选")
        XCTAssertEqual(first.toolTip, "测试筛选操作")
        XCTAssertNotNil(first.image)
        menu.performActionForItem(at: 1)
        XCTAssertTrue(selected)
        XCTAssertEqual(builds, 1)

        coordinator.menuNeedsUpdate(menu)
        XCTAssertEqual(builds, 2)
        XCTAssertEqual(menu.items.count, 2)
        XCTAssertEqual(menu.items.last?.title, "已选示例筛选")
    }

    func testToolbarOverflowInstallsMenuForControlWithoutWindow() throws {
        let context = LibraryToolbarMenuOverflowContext()
        let coordinator = LibraryDeferredToolbarMenu.Coordinator()
        var builds = 0
        coordinator.entries = {
            builds += 1
            return [.action("无标签") {}]
        }
        let button = LibraryDeferredToolbarMenu.MenuButton(frame: .zero, pullsDown: true)
        button.overflow = context
        button.coordinator = coordinator
        let hostedView = NSView()
        hostedView.addSubview(button)
        let toolbarItem = NSToolbarItem(itemIdentifier: NSToolbarItem.Identifier("DeferredFilter"))
        toolbarItem.view = hostedView
        XCTAssertNil(button.window)

        context.installOverflowMenus(in: [toolbarItem])

        let menu = try XCTUnwrap(toolbarItem.menuFormRepresentation?.submenu)
        XCTAssertEqual(builds, 0)
        menu.delegate?.menuNeedsUpdate?(menu)
        XCTAssertEqual(builds, 1)
        XCTAssertEqual(menu.items.map(\.title), ["无标签"])
    }

    func testLicensedSceneReviewInIndependentProcessWhenRequested() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["IMAGEALL_SCENE_REVIEW_EVIDENCE"],
              env["IMAGEALL_DEVELOPMENT_ROOT"] == path else { throw XCTSkip("Opt-in public scene review") }
        let root = URL(fileURLWithPath: path)
        let reopen = env["IMAGEALL_SCENE_REVIEW_REOPEN"] == "1"
        let sourceFile = root.appendingPathComponent("source-id")
        let sourceID = reopen ? try XCTUnwrap(UUID(uuidString: String(contentsOf: sourceFile, encoding: .utf8))) : nil
        let fixture = try SourceImportUIFixture(root: root, reopening: sourceID)
        if !reopen {
            try fixture.sourceID.uuidString.write(to: sourceFile, atomically: true, encoding: .utf8)
            let input = root.appendingPathComponent("public-beach.jpg")
            XCTAssertEqual(try AppCoreMLEmbeddingService.sha256(of: input),
                           "d684c45edadb52b56f8d238ba1ddcdc90def85831035a9267c560c2c6e1cf797")
            try FileManager.default.copyItem(at: input, to: fixture.target.appendingPathComponent("public-beach.jpg"))
            try fixture.enqueue()
            try fixture.scan()
        }
        let rows = try fixture.page().items
        let asset = try XCTUnwrap(rows.first { $0.fileName == "public-beach.jpg" })
        let packageURL = Bundle(for: type(of: self)).bundleURL.deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/TinyCLIPScenes")
        let client = AppSceneSuggestionClient(directory: packageURL)
        let source = LibrarySourceSummary(id: fixture.sourceID, displayName: "公开场景审核", state: .active)
        let service = FakeLibraryWorkspaceService(connectedSource: source, reconciledItems: rows,
            initialItems: rows, startsConnected: true, hasPendingCatalogReconcileJobs: false)
        service.sourceImportFixture = fixture
        service.mapFixtureDatabase = fixture.database
        let tags = GRDBTagCatalogRepository(database: fixture.database)
        service.sceneReviewTags = tags
        let review = PersonalizationReviewService(database: fixture.database, queue: fixture.queue,
            executionCoordinator: fixture.coordinator, tags: tags, clock: FixedJobClock(nowMs: 1_830_000_000_000))
        let model = LibraryWorkspaceModel(service: service, review: review,
            standardModelSuggestions: .init(client: client, catalogScopeID: try fixture.database.catalogScopeID()),
            idlePrewarmInstallEventMonitor: false)
        await model.start()
        await model.selectAsset(asset.assetID)
        func waitUntil(_ condition: () throws -> Bool) async throws {
            let limit = Date().addingTimeInterval(120)
            while try !condition() {
                guard Date() < limit else { throw CocoaError(.userCancelled) }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        if reopen {
            let availability = try await client.standardCapability()
            XCTAssertEqual(availability, .available(StandardOntologyCatalog.tinyCLIPScenes.capability))
            await model.requestLocalModelSuggestions()
            let detail = try service.fetchInspectorDetail(assetID: asset.assetID)
            XCTAssertEqual(detail.tags.first { $0.displayName == "水域" }?.decision, .accepted)
            XCTAssertFalse(try review.pendingSuggestionsForAsset(assetID: asset.assetID).contains { $0.displayName == "水域" })
            return
        }
        let before = try await client.standardCapability()
        XCTAssertEqual(before, .unavailable)
        let window = NSWindow(contentRect: NSRect(x: 130, y: 130, width: 760, height: 400),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "ImageAll Licensed Scene Review"
        window.contentView = NSHostingView(rootView: VStack(alignment: .leading, spacing: 20) {
            StandardSceneSettingsSection()
            InspectorLocalModelSuggestionSection(model: model)
        }.padding().frame(width: 720, height: 360))
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.finishLaunching()
        window.center()
        window.collectionBehavior = [.moveToActiveSpace]
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
        defer { window.close() }
        try await waitUntil { AppSceneSuggestionClient.preferences.bool(forKey: AppSceneSuggestionClient.preferenceKey) }
        let capability = try await client.standardCapability()
        XCTAssertEqual(capability, .available(StandardOntologyCatalog.tinyCLIPScenes.capability))
        try await waitUntil {
            if case let .results(_, suggestions) = model.localModelSuggestionState {
                return suggestions.contains { $0.conceptID == "scene.water" && $0.recommendedState == .suggested }
            }
            return false
        }
        let pending = try review.pendingSuggestionsForAsset(assetID: asset.assetID)
        let water = try XCTUnwrap(pending.first { $0.displayName == "水域" && $0.suggestionOrigin == .standardModel })
        await model.enterReviewQueue(tagID: water.tagID, displayName: water.displayName)
        try await waitUntil { !model.reviewQueueItems.isEmpty }
        let row = try XCTUnwrap(model.reviewQueueItems.first { $0.assetID == asset.assetID })
        await model.selectReviewItem(row.id)
        window.contentView = NSHostingView(rootView: ReviewDecisionBar(model: model, displayName: water.displayName)
            .padding().frame(width: 720, height: 360))
        try await waitUntil {
            try service.fetchInspectorDetail(assetID: asset.assetID).tags.first { $0.tagID == water.tagID }?.decision == .accepted
        }
        XCTAssertFalse(try review.pendingSuggestionsForAsset(assetID: asset.assetID).contains { $0.tagID == water.tagID })
    }

    func testSourceImportRejectsDisabledAndManagedSources() async throws {
        let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("ImageAll-Import-Gates-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try SourceImportUIFixture(root: root)
        let before = try FileManager.default.contentsOfDirectory(atPath: fixture.target.path).sorted()
        try await fixture.database.pool.write { db in
            try db.execute(sql: "UPDATE source SET state = 'disabled' WHERE id = ?", arguments: [fixture.sourceID.uuidString.lowercased()])
        }
        XCTAssertThrowsError(try fixture.importer.importMedia(sourceID: fixture.sourceID, inputs: [root.appendingPathComponent("Input")]))
        try await fixture.database.pool.write { db in
            try db.execute(sql: "UPDATE source SET state = 'active' WHERE id = ?", arguments: [fixture.sourceID.uuidString.lowercased()])
            try db.execute(sql: "INSERT INTO phone_library_source(source_id, install_id, epoch, parent_path) VALUES (?, ?, ?, ?)",
                arguments: [fixture.sourceID.uuidString.lowercased(), UUID().uuidString.lowercased(), UUID().uuidString.lowercased(), fixture.target.path])
        }
        XCTAssertThrowsError(try fixture.importer.importMedia(sourceID: fixture.sourceID, inputs: [root.appendingPathComponent("Input")]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.target.path).sorted(), before)
    }

    func testInteractiveSourceImportWhenRequested() async throws {
        guard let path = ProcessInfo.processInfo.environment["IMAGEALL_INTERACTIVE_SOURCE_IMPORT"] else { throw XCTSkip("Opt-in synthetic source import") }
        let evidence = URL(fileURLWithPath: path)
        let mode = ProcessInfo.processInfo.environment["IMAGEALL_IMPORT_RECOVERY_PHASE"]
        let sourceRecord = evidence.appendingPathComponent("synthetic-source-id")
        let restoredID = mode == "reopen" ? try XCTUnwrap(UUID(uuidString: String(contentsOf: sourceRecord, encoding: .utf8))) : nil
        let fixture = try SourceImportUIFixture(root: evidence, reopening: restoredID)
        if mode == "copy" {
            try fixture.sourceID.uuidString.write(to: sourceRecord, atomically: true, encoding: .utf8)
            let file = evidence.appendingPathComponent("interrupt.mov")
            XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: nil))
            let input = try FileHandle(forWritingTo: file)
            try input.truncate(atOffset: 512 * 1024 * 1024)
            try input.close()
            _ = try fixture.importer.importMedia(sourceID: fixture.sourceID, inputs: [file])
            XCTFail("Driver must interrupt the synthetic copy")
            return
        }
        let initial = try fixture.page().items
        XCTAssertEqual(initial.count, 1)
        let source = LibrarySourceSummary(id: fixture.sourceID, displayName: "可丢弃导入验收", state: .active)
        let service = FakeLibraryWorkspaceService(connectedSource: source, reconciledItems: initial,
            initialItems: initial, startsConnected: true, hasPendingCatalogReconcileJobs: false)
        service.mapFixtureDatabase = fixture.database
        service.sourceImportFixture = fixture
        let model = LibraryWorkspaceModel(service: service, idlePrewarmInstallEventMonitor: false)
        let initialThumbnail = try await service.loadThumbnail(assetID: initial[0].assetID)
        XCTAssertNotNil(NSImage(data: initialThumbnail))
        await model.start()
        await model.selectSource(fixture.sourceID)
        let host = NSHostingView(rootView: LibraryWorkspaceView(model: model, initialSelection: .source(fixture.sourceID))
            .environmentObject(ToolbarDisplayModeSettingsModel()).frame(width: 1400, height: 900))
        let window = NSWindow(contentRect: NSRect(x: 50, y: 50, width: 1400, height: 900),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "ImageAll Source Import — Synthetic Only"
        window.contentView = host
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.finishLaunching()
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
        defer { window.close() }
        let deadline = Date().addingTimeInterval(600)
        while Date() < deadline, !FileManager.default.fileExists(atPath: evidence.appendingPathComponent("finish").path) {
            try await Task.sleep(for: .milliseconds(200))
        }
        let items = try fixture.page().items
        if mode == "reopen" {
            XCTAssertEqual(items.map(\.assetID), initial.map(\.assetID))
            XCTAssertEqual(try Data(contentsOf: fixture.target.appendingPathComponent("existing.png")), fixture.existingBytes)
            XCTAssertTrue(try fixture.importer.interruptedImports(sourceID: fixture.sourceID).isEmpty)
            XCTAssertTrue(FileManager.default.fileExists(atPath: evidence.appendingPathComponent("interrupt.mov").path))
            return
        }
        XCTAssertEqual(items.count, 3)
        XCTAssertEqual(model.items.count, 3)
        XCTAssertEqual(Set(items.map(\.sourceID)), [fixture.sourceID])
        XCTAssertTrue(items.contains { $0.assetID == initial[0].assetID })
        XCTAssertEqual(try Data(contentsOf: fixture.target.appendingPathComponent("existing.png")), fixture.existingBytes)
        for item in items { let bytes = try await service.loadThumbnail(assetID: item.assetID); XCTAssertNotNil(NSImage(data: bytes)) }
        try JSONSerialization.data(withJSONObject: ["catalogCount": items.count, "visibleCount": model.items.count,
            "sameSource": true, "oldAssetPreserved": true, "decodedThumbnails": items.count], options: [.prettyPrinted, .sortedKeys])
            .write(to: evidence.appendingPathComponent("result.json"))
    }

    func testThumbnailMemoryCachePreservesCapacityVersionAndOrderingSemantics() {
        let ids = (0 ..< 5).map { _ in UUID() }
        var cache = LibraryThumbnailMemoryCache(capacity: 3)

        XCTAssertTrue(cache.store(Data([1]), for: ids[0]))
        XCTAssertTrue(cache.store(Data([2]), for: ids[1]))
        XCTAssertTrue(cache.store(Data([3]), for: ids[2]))
        XCTAssertFalse(cache.store(Data([1]), for: ids[0]))
        XCTAssertEqual(cache.version(for: ids[0]), 1)

        XCTAssertTrue(cache.store(Data([4]), for: ids[3]))
        XCTAssertNil(cache.data(for: ids[0]))
        XCTAssertEqual(cache.version(for: ids[0]), 0)
        XCTAssertEqual(cache.count, 3)

        XCTAssertTrue(cache.store(Data([22]), for: ids[1]))
        XCTAssertEqual(cache.version(for: ids[1]), 2)
        XCTAssertTrue(cache.store(Data([5]), for: ids[4]))
        XCTAssertNil(cache.data(for: ids[2]))
        XCTAssertEqual(cache.data(for: ids[1]), Data([22]))
        XCTAssertEqual(cache.data(for: ids[3]), Data([4]))
        XCTAssertEqual(cache.data(for: ids[4]), Data([5]))
    }

    func testThumbnailMemoryCacheImprovesFiveRunWarmMedianOverLegacyArray() {
        let capacity = 1_000
        let ids = (0 ..< 6_000).map { _ in UUID() }
        let payload = Data(repeating: 0xA5, count: 64)

        func legacyRun() -> Int {
            var dataByAssetID: [UUID: Data] = [:]
            var order: [UUID] = []
            for assetID in ids {
                if dataByAssetID[assetID] == payload { continue }
                dataByAssetID[assetID] = payload
                order.removeAll { $0 == assetID }
                order.append(assetID)
                while order.count > capacity {
                    dataByAssetID.removeValue(forKey: order.removeFirst())
                }
            }
            return dataByAssetID.count
        }

        func optimizedRun() -> Int {
            var cache = LibraryThumbnailMemoryCache(capacity: capacity)
            for assetID in ids {
                cache.store(payload, for: assetID)
            }
            return cache.count
        }

        XCTAssertEqual(legacyRun(), capacity)
        XCTAssertEqual(optimizedRun(), capacity)
        var legacyNanoseconds: [UInt64] = []
        var optimizedNanoseconds: [UInt64] = []
        for _ in 0 ..< 5 {
            var startedAt = DispatchTime.now().uptimeNanoseconds
            _ = optimizedRun()
            optimizedNanoseconds.append(DispatchTime.now().uptimeNanoseconds - startedAt)
            startedAt = DispatchTime.now().uptimeNanoseconds
            _ = legacyRun()
            legacyNanoseconds.append(DispatchTime.now().uptimeNanoseconds - startedAt)
        }
        let optimizedMedian = optimizedNanoseconds.sorted()[2]
        let legacyMedian = legacyNanoseconds.sorted()[2]
        let attachment = XCTAttachment(
            string: "optimized_median_ns=\(optimizedMedian) legacy_median_ns=\(legacyMedian)"
        )
        attachment.name = "Thumbnail memory cache five-run warm median"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertLessThan(optimizedMedian * 100, legacyMedian * 80)
    }

    func testReviewRefreshUsesSnapshotAndDoesNotRepublishUnchangedState() async {
        let tagID = UUID(uuidString: "73000000-0000-4000-8000-000000000001")!
        let overview = SuggestionTagOverview(
            id: tagID,
            displayName: "家人",
            acceptedSampleCount: 4,
            rejectedSampleCount: 4,
            pendingSuggestionCount: 3,
            taskStatus: .ready,
            checkedCount: 0,
            totalCount: nil,
            skippedCount: 0,
            missingPositiveCount: 0,
            missingNegativeCount: 0,
            canGenerate: true,
            canUpdate: false,
            canGeneratePersonalModel: true,
            canReview: true,
            canPause: false,
            canResume: false,
            canCancel: false,
            activeJobID: nil
        )
        let review = FakePersonalizationReviewPort(overviews: [overview])
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: UUID(),
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: []
            ),
            review: review
        )

        await model.refreshReviewState(reloadActiveQueue: false)
        XCTAssertEqual(model.pendingSuggestionTotal, 0)
        XCTAssertEqual(model.suggestionOverviews, [overview])

        var publicationCount = 0
        let cancellable = model.objectWillChange.sink { publicationCount += 1 }
        await model.refreshReviewState(reloadActiveQueue: false)

        XCTAssertEqual(publicationCount, 0)
        XCTAssertEqual(review.reviewStateSnapshotCallCount, 2)
        withExtendedLifetime(cancellable) {}
    }

    func testLimitedPhotoKitAuthorizationRequiresSettingsInsteadOfRetryingPrompt() {
        XCTAssertEqual(
            PhotoKitPhotosLibraryMutationAdapter.mapAuthorizationForMutation(.limited),
            .denied
        )
    }

    func testPhotoKitMutationFailureMappingKeepsSafeSystemDiagnostics() {
        let cancellation = PhotoKitPhotosLibraryMutationAdapter.mapMutationFailure(
            NSError(
                domain: PHPhotosError.errorDomain,
                code: PHPhotosError.Code.userCancelled.rawValue
            )
        )
        XCTAssertEqual(cancellation.category, .userCancelled)
        XCTAssertEqual(cancellation.domain, PHPhotosError.errorDomain)
        XCTAssertEqual(cancellation.code, PHPhotosError.Code.userCancelled.rawValue)
        XCTAssertTrue(cancellation.persistenceCode.hasPrefix("photosMutationFailed.userCancelled."))

        let unknown = PhotoKitPhotosLibraryMutationAdapter.mapMutationFailure(
            NSError(domain: "example unsafe/domain", code: 42)
        )
        XCTAssertEqual(unknown.category, .system)
        XCTAssertEqual(
            unknown.persistenceCode,
            "photosMutationFailed.system.example-unsafe-domain.42"
        )
    }

    func testReviewKeyboardShortcutRecognizesPlainPXUAndRejectsModifiedInput() {
        XCTAssertEqual(
            ReviewKeyboardShortcutAction.resolve(
                charactersIgnoringModifiers: "p",
                modifiers: []
            ),
            .accept
        )
        XCTAssertEqual(
            ReviewKeyboardShortcutAction.resolve(
                charactersIgnoringModifiers: "X",
                modifiers: [.shift]
            ),
            .reject
        )
        XCTAssertEqual(
            ReviewKeyboardShortcutAction.resolve(
                charactersIgnoringModifiers: "u",
                modifiers: []
            ),
            .deferSelection
        )
        XCTAssertNil(
            ReviewKeyboardShortcutAction.resolve(
                charactersIgnoringModifiers: "p",
                modifiers: [.command]
            )
        )
        XCTAssertNil(
            ReviewKeyboardShortcutAction.resolve(
                charactersIgnoringModifiers: "a",
                modifiers: []
            )
        )
    }

    func testContextualTagFeedOrdinaryClickReplacesSelection() {
        let first = UUID()
        let second = UUID()
        let third = UUID()

        let result = ContextualTagFeedSelectionLogic.selectionAfterClick(
            currentSelection: [first, second],
            anchorID: first,
            orderedMemberIDs: [first, second, third],
            clickedID: third,
            additive: false,
            extendRange: false
        )

        XCTAssertEqual(result.selectedAssetIDs, [third])
        XCTAssertEqual(result.anchorAssetID, third)
    }

    func testContextualTagFeedCommandClickTogglesWithoutDroppingOtherCandidates() {
        let first = UUID()
        let second = UUID()
        let third = UUID()

        let adding = ContextualTagFeedSelectionLogic.selectionAfterClick(
            currentSelection: [first],
            anchorID: first,
            orderedMemberIDs: [first, second, third],
            clickedID: second,
            additive: true,
            extendRange: false
        )
        XCTAssertEqual(adding.selectedAssetIDs, [first, second])
        XCTAssertEqual(adding.anchorAssetID, second)

        let removing = ContextualTagFeedSelectionLogic.selectionAfterClick(
            currentSelection: adding.selectedAssetIDs,
            anchorID: adding.anchorAssetID,
            orderedMemberIDs: [first, second, third],
            clickedID: first,
            additive: true,
            extendRange: false
        )
        XCTAssertEqual(removing.selectedAssetIDs, [second])
        XCTAssertEqual(removing.anchorAssetID, first)
    }

    func testContextualTagFeedShiftClickSelectsContiguousCandidateRange() {
        let first = UUID()
        let second = UUID()
        let third = UUID()
        let fourth = UUID()

        let replacing = ContextualTagFeedSelectionLogic.selectionAfterClick(
            currentSelection: [first, fourth],
            anchorID: first,
            orderedMemberIDs: [first, second, third, fourth],
            clickedID: third,
            additive: false,
            extendRange: true
        )
        XCTAssertEqual(replacing.selectedAssetIDs, [first, second, third])
        XCTAssertEqual(replacing.anchorAssetID, first)

        let extending = ContextualTagFeedSelectionLogic.selectionAfterClick(
            currentSelection: [fourth],
            anchorID: second,
            orderedMemberIDs: [first, second, third, fourth],
            clickedID: third,
            additive: true,
            extendRange: true
        )
        XCTAssertEqual(extending.selectedAssetIDs, [second, third, fourth])
        XCTAssertEqual(extending.anchorAssetID, second)
    }

    func testContextualTagFeedKeyboardShortcutRecognizesSelectionAndDecisionActions() {
        XCTAssertEqual(
            ContextualTagFeedKeyboardShortcutAction.resolve(
                charactersIgnoringModifiers: "a",
                modifiers: [.command]
            ),
            .selectAll
        )
        XCTAssertEqual(
            ContextualTagFeedKeyboardShortcutAction.resolve(
                charactersIgnoringModifiers: "A",
                modifiers: [.command, .shift]
            ),
            .clearSelection
        )
        XCTAssertEqual(
            ContextualTagFeedKeyboardShortcutAction.resolve(
                charactersIgnoringModifiers: "p",
                modifiers: []
            ),
            .accept
        )
        XCTAssertEqual(
            ContextualTagFeedKeyboardShortcutAction.resolve(
                charactersIgnoringModifiers: "X",
                modifiers: [.shift]
            ),
            .reject
        )
        XCTAssertEqual(
            ContextualTagFeedKeyboardShortcutAction.resolve(
                charactersIgnoringModifiers: "i",
                modifiers: []
            ),
            .ignoreGroup
        )
        XCTAssertEqual(
            ContextualTagFeedKeyboardShortcutAction.resolve(
                charactersIgnoringModifiers: "u",
                modifiers: []
            ),
            .later
        )
        XCTAssertEqual(
            ContextualTagFeedKeyboardShortcutAction.resolve(
                charactersIgnoringModifiers: "z",
                modifiers: [.command]
            ),
            .undo
        )
        XCTAssertNil(
            ContextualTagFeedKeyboardShortcutAction.resolve(
                charactersIgnoringModifiers: "a",
                modifiers: []
            )
        )
        XCTAssertNil(
            ContextualTagFeedKeyboardShortcutAction.resolve(
                charactersIgnoringModifiers: "a",
                modifiers: [.command, .option]
            )
        )
        XCTAssertNil(
            ContextualTagFeedKeyboardShortcutAction.resolve(
                charactersIgnoringModifiers: "p",
                modifiers: [.command]
            )
        )
        XCTAssertNil(
            ContextualTagFeedKeyboardShortcutAction.resolve(
                charactersIgnoringModifiers: "i",
                modifiers: [.control]
            )
        )
        XCTAssertNil(
            ContextualTagFeedKeyboardShortcutAction.resolve(
                charactersIgnoringModifiers: "z",
                modifiers: [.command, .shift]
            )
        )
    }

    func testContextualTagFeedSelectionAllowsAnchorWhileDecisionSelectionExcludesIt() {
        let anchor = UUID()
        let first = UUID()
        let second = UUID()

        XCTAssertEqual(
            ContextualTagFeedSelectionLogic.normalizedMemberSelection(
                [anchor, first, second],
                orderedMemberIDs: [anchor, first, second]
            ),
            [anchor, first, second]
        )
        XCTAssertEqual(
            ContextualTagFeedSelectionLogic.candidateDecisionSelection(
                [anchor, first, second],
                orderedCandidateIDs: [first, second]
            ),
            [first, second]
        )
    }

    func testContextualTagFeedResolutionPlanAssignsTheOppositeDecisionToRemainingCandidates() throws {
        let first = UUID()
        let second = UUID()
        let third = UUID()
        let candidates = [first, second, third]

        let accepting = try XCTUnwrap(ContextualTagFeedResolutionPlan.make(
            orderedCandidateAssetIDs: candidates,
            selectedAssetIDs: [third, first],
            selectedDecision: .accepted
        ))
        XCTAssertEqual(accepting.selectedAssetIDs, [first, third])
        XCTAssertEqual(accepting.remainingAssetIDs, [second])
        XCTAssertEqual(accepting.acceptedAssetIDs, [first, third])
        XCTAssertEqual(accepting.rejectedAssetIDs, [second])
        XCTAssertEqual(accepting.affectedCount, 3)

        let rejecting = try XCTUnwrap(ContextualTagFeedResolutionPlan.make(
            orderedCandidateAssetIDs: candidates,
            selectedAssetIDs: [second],
            selectedDecision: .rejected
        ))
        XCTAssertEqual(rejecting.acceptedAssetIDs, [first, third])
        XCTAssertEqual(rejecting.rejectedAssetIDs, [second])

        XCTAssertNil(ContextualTagFeedResolutionPlan.make(
            orderedCandidateAssetIDs: candidates,
            selectedAssetIDs: [],
            selectedDecision: .accepted
        ))
        XCTAssertNil(ContextualTagFeedResolutionPlan.make(
            orderedCandidateAssetIDs: candidates,
            selectedAssetIDs: [UUID()],
            selectedDecision: .accepted
        ))
    }

    func testContextualTagFeedEditsAnchorAndCandidateTagsWithoutSubmittingAnchorAsCandidate() async throws {
        let sourceID = UUID()
        let anchorID = UUID()
        let candidateID = UUID()
        let wrongTag = TagListItem(id: UUID(), displayName: "平潭", state: .active)
        let correctTag = TagListItem(id: UUID(), displayName: "海边旅行", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [],
            tags: [wrongTag, correctTag],
            startsConnected: true
        )
        _ = try service.mutateTag(
            tagID: wrongTag.id,
            assetIDs: [anchorID],
            action: .accept
        )
        let group = ContextualTagFeedGroup(
            id: UUID(),
            tagID: wrongTag.id,
            tagDisplayName: wrongTag.displayName,
            anchorAssetID: anchorID,
            sourceID: sourceID,
            state: .pending,
            revision: 1,
            policyRevision: "test",
            members: [
                ContextualTagFeedMember(
                    assetID: anchorID,
                    role: .anchor,
                    rank: 0,
                    fileName: "IMG_0001.HEIC",
                    mediaKind: .image,
                    mediaCreatedAtMs: 1,
                    evidence: []
                ),
                ContextualTagFeedMember(
                    assetID: candidateID,
                    role: .candidate,
                    rank: 1,
                    fileName: "IMG_0002.HEIC",
                    mediaKind: .image,
                    mediaCreatedAtMs: 2,
                    evidence: []
                ),
            ]
        )
        let model = LibraryWorkspaceModel(
            service: service,
            contextualTagFeed: FixedContextualTagFeedPort(group: group),
            contextualTagFeedScopePreferences: ContextualTagFeedScopePreferences(
                keyPrefix: "tests.contextual-tag-editor.\(UUID().uuidString)"
            ),
            idlePrewarmInstallEventMonitor: false
        )

        await model.start()
        await model.refreshContextualTagFeed(generateRecentAnchors: false)

        XCTAssertEqual(model.selectedContextualTagFeedAssetIDs, [candidateID])
        model.selectContextualTagFeedCandidate(anchorID, additive: false)
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        await model.refreshContextualTagFeedInspector()
        XCTAssertEqual(model.selectedContextualTagFeedAssetIDs, [anchorID])
        XCTAssertEqual(
            model.contextualTagFeedInspectorTags.first(where: { $0.id == wrongTag.id })?.decision,
            .accepted
        )

        await model.requestContextualTagFeedTagDecision(tagID: wrongTag.id, action: .clear)
        XCTAssertFalse(service.decidedAssetIDs(tagID: wrongTag.id).contains(anchorID))
        XCTAssertFalse(model.isCurrentContextualTagFeedAnchorValid)
        XCTAssertEqual(model.currentContextualTagFeed?.id, group.id)

        model.selectContextualTagFeedCandidate(candidateID, additive: true)
        await model.requestContextualTagFeedTagDecision(tagID: correctTag.id, action: .accept)
        XCTAssertEqual(service.decidedAssetIDs(tagID: correctTag.id), [anchorID, candidateID])
        XCTAssertEqual(model.selectedContextualTagFeedCandidateAssetIDs, [candidateID])
    }

    func testContextualTagFeedGridPresentationChangesPreserveGroupAndSelection() async {
        let sourceID = UUID()
        let anchorID = UUID()
        let firstCandidateID = UUID()
        let secondCandidateID = UUID()
        let tag = TagListItem(id: UUID(), displayName: "旅游", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [],
            tags: [tag],
            startsConnected: true
        )
        let group = ContextualTagFeedGroup(
            id: UUID(),
            tagID: tag.id,
            tagDisplayName: tag.displayName,
            anchorAssetID: anchorID,
            sourceID: sourceID,
            state: .pending,
            revision: 1,
            policyRevision: "test",
            members: [
                ContextualTagFeedMember(
                    assetID: anchorID,
                    role: .anchor,
                    rank: 0,
                    fileName: "IMG_0001.HEIC",
                    mediaKind: .image,
                    mediaCreatedAtMs: 1,
                    evidence: []
                ),
                ContextualTagFeedMember(
                    assetID: firstCandidateID,
                    role: .candidate,
                    rank: 1,
                    fileName: "IMG_0002.HEIC",
                    mediaKind: .image,
                    mediaCreatedAtMs: 2,
                    evidence: []
                ),
                ContextualTagFeedMember(
                    assetID: secondCandidateID,
                    role: .candidate,
                    rank: 2,
                    fileName: "IMG_0003.HEIC",
                    mediaKind: .image,
                    mediaCreatedAtMs: 3,
                    evidence: []
                ),
            ]
        )
        let model = LibraryWorkspaceModel(
            service: service,
            contextualTagFeed: FixedContextualTagFeedPort(group: group),
            contextualTagFeedScopePreferences: ContextualTagFeedScopePreferences(
                keyPrefix: "tests.contextual-feed-grid-presentation.\(UUID().uuidString)"
            ),
            idlePrewarmInstallEventMonitor: false
        )

        await model.start()
        await model.refreshContextualTagFeed(generateRecentAnchors: false)
        model.selectContextualTagFeedCandidate(firstCandidateID, additive: false)

        model.setGridDensity(.giant)
        model.setThumbnailAspectMode(.original)

        XCTAssertEqual(model.gridDensity, .giant)
        XCTAssertEqual(model.thumbnailAspectMode, .original)
        XCTAssertEqual(model.currentContextualTagFeed?.id, group.id)
        XCTAssertEqual(model.selectedContextualTagFeedAssetIDs, [firstCandidateID])
        XCTAssertEqual(
            model.contextualTagFeedCandidateAssetIDs,
            [firstCandidateID, secondCandidateID]
        )
    }

    func testContextualTagFeedExcludedTagIsHiddenFromRecommendedScopeAndCanReturn() async {
        let sourceID = UUID()
        let anchorID = UUID()
        let candidateID = UUID()
        let excludedTag = TagListItem(id: UUID(), displayName: "食物", state: .active)
        let otherTag = TagListItem(id: UUID(), displayName: "旅游", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [],
            tags: [excludedTag, otherTag],
            startsConnected: true
        )
        let group = ContextualTagFeedGroup(
            id: UUID(),
            tagID: excludedTag.id,
            tagDisplayName: excludedTag.displayName,
            anchorAssetID: anchorID,
            sourceID: sourceID,
            state: .pending,
            revision: 1,
            policyRevision: "test",
            members: [
                ContextualTagFeedMember(
                    assetID: anchorID,
                    role: .anchor,
                    rank: 0,
                    fileName: "IMG_0001.HEIC",
                    mediaKind: .image,
                    mediaCreatedAtMs: 1,
                    evidence: []
                ),
                ContextualTagFeedMember(
                    assetID: candidateID,
                    role: .candidate,
                    rank: 1,
                    fileName: "IMG_0002.HEIC",
                    mediaKind: .image,
                    mediaCreatedAtMs: 2,
                    evidence: []
                ),
            ]
        )
        let preferences = ContextualTagFeedScopePreferences(
            keyPrefix: "tests.contextual-feed-excluded-tag.\(UUID().uuidString)"
        )
        let model = LibraryWorkspaceModel(
            service: service,
            contextualTagFeed: FixedContextualTagFeedPort(group: group),
            contextualTagFeedScopePreferences: preferences,
            idlePrewarmInstallEventMonitor: false
        )

        await model.start()
        XCTAssertEqual(model.currentContextualTagFeed?.tagID, excludedTag.id)

        await model.toggleContextualTagFeedScopeTag(excludedTag.id)
        XCTAssertEqual(model.contextualTagFeedTagScope, .selected([excludedTag.id]))

        await model.toggleExcludedContextualTagFeedTag(excludedTag.id)

        XCTAssertEqual(model.contextualTagFeedTagScope, .recommended)
        XCTAssertEqual(model.excludedContextualTagFeedTagIDs, [excludedTag.id])
        XCTAssertEqual(model.contextualTagFeedPendingCount, 0)
        XCTAssertNil(model.currentContextualTagFeed)
        XCTAssertEqual(preferences.loadExcludedTagIDs(), [excludedTag.id])

        await model.toggleExcludedContextualTagFeedTag(excludedTag.id)

        XCTAssertTrue(model.excludedContextualTagFeedTagIDs.isEmpty)
        XCTAssertEqual(model.contextualTagFeedPendingCount, 1)
        XCTAssertEqual(model.currentContextualTagFeed?.tagID, excludedTag.id)
    }

    func testContextualTagFeedExcludedTagDoesNotGenerateFromNewAcceptedDecisions() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID)
        let tag = TagListItem(id: UUID(), displayName: "食物", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            tags: [tag],
            startsConnected: true
        )
        let feed = RecordingContextualTagFeedPort()
        let model = LibraryWorkspaceModel(
            service: service,
            contextualTagFeed: feed,
            contextualTagFeedScopePreferences: ContextualTagFeedScopePreferences(
                keyPrefix: "tests.contextual-feed-excluded-generation.\(UUID().uuidString)"
            ),
            idlePrewarmInstallEventMonitor: false
        )

        await model.start()
        await model.selectAsset(asset.assetID)
        await model.toggleExcludedContextualTagFeedTag(tag.id)
        await model.applyTagDecision(tagID: tag.id, action: .accept)

        XCTAssertTrue(feed.generatedTagIDs().isEmpty)
        XCTAssertEqual(feed.refreshRecentCallCount(), 0)

        await model.toggleExcludedContextualTagFeedTag(tag.id)
        await model.applyTagDecision(tagID: tag.id, action: .accept)

        XCTAssertEqual(feed.generatedTagIDs(), [tag.id])
        XCTAssertEqual(feed.refreshRecentCallCount(), 0)
    }

    func testLibraryStartsWithFileNameSort() async {
        let sourceID = UUID()
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [],
            startsConnected: true
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()

        XCTAssertEqual(model.sort, .fileNameAscending)
        XCTAssertEqual(service.lastSort, .fileNameAscending)
    }

    func testRefreshingLocalModelServiceHealthPublishesReadyProvider() async {
        let provider = PersonalTrainingEncoderIdentity(
            provider: "dinov2",
            modelID: "facebook/dinov2-small",
            modelRevision: "model-v1",
            preprocessingRevision: "preprocessing-v1",
            elementCount: 384
        )
        let client = FakeLocalModelSuggestionClient(
            result: .success([]),
            serviceHealthResult: .success(
                .ready(serviceVersion: "0.1.0", provider: provider)
            )
        )
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: UUID(),
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: []
            ),
            localModelSuggestions: Self.makeStandardRuntime(client: client)
        )

        XCTAssertEqual(model.localModelServiceHealthState, .unchecked)
        XCTAssertEqual(client.serviceHealthCallCount, 0)

        await model.refreshLocalModelServiceHealth()

        XCTAssertEqual(
            model.localModelServiceHealthState,
            .ready(serviceVersion: "0.1.0", provider: provider)
        )
        XCTAssertEqual(client.serviceHealthCallCount, 1)
    }

    func testRefreshingUnavailableLocalModelServicePublishesSafeState() async {
        let client = FakeLocalModelSuggestionClient(result: .success([]))
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: UUID(),
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: []
            ),
            localModelSuggestions: Self.makeStandardRuntime(client: client)
        )

        await model.refreshLocalModelServiceHealth()

        XCTAssertEqual(model.localModelServiceHealthState, .unavailable)
        XCTAssertEqual(client.serviceHealthCallCount, 1)
    }

    func testPortableExportPublishesVisibleSuccessNotice() async {
        let sourceID = UUID()
        let parentURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ImageAll-Export-Parent", isDirectory: true)
        let bundleURL = parentURL.appendingPathComponent("ImageAll-Export-20260717-010203Z")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [],
            exportParentURL: parentURL,
            portableExportResult: PortableCatalogExportResult(
                bundleURL: bundleURL,
                totalRecordCount: 12
            )
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.exportPortableUserData()

        XCTAssertEqual(service.portableExportCallCount, 1)
        XCTAssertEqual(
            model.notice,
            .portableExportCompleted(
                bundleName: "ImageAll-Export-20260717-010203Z",
                recordCount: 12
            )
        )
        XCTAssertFalse(model.isExportingPortableData)
    }

    func testPortableExportCancellationIsSilent() async {
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: UUID(),
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: []
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.exportPortableUserData()

        XCTAssertEqual(service.portableExportCallCount, 0)
        XCTAssertNil(model.notice)
        XCTAssertFalse(model.isExportingPortableData)
    }

    func testPortableExportFailurePublishesSafeNotice() async {
        let parentURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ImageAll-Export-Parent", isDirectory: true)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: UUID(),
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [],
            exportParentURL: parentURL,
            portableExportFails: true
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.exportPortableUserData()

        XCTAssertEqual(model.notice, .portableExportFailed)
        XCTAssertFalse(model.isExportingPortableData)
    }

    func testPortableExportSourceOverlapPublishesActionableNotice() async {
        let parentURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ImageAll-Export-Parent", isDirectory: true)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: UUID(),
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [],
            exportParentURL: parentURL,
            portableExportError: PortableCatalogExportError.destinationOverlapsSource
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.exportPortableUserData()

        XCTAssertEqual(model.notice, .portableExportDestinationOverlapsSource)
        XCTAssertFalse(model.isExportingPortableData)
    }

    func testPortableExportIndeterminateIsolationPublishesActionableNotice() async {
        let parentURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ImageAll-Export-Parent", isDirectory: true)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: UUID(),
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [],
            exportParentURL: parentURL,
            portableExportError: PortableCatalogExportError.destinationIsolationIndeterminate
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.exportPortableUserData()

        XCTAssertEqual(model.notice, .portableExportIsolationIndeterminate)
        XCTAssertFalse(model.isExportingPortableData)
    }

    func testPortableExportSourceOverlapNoticeExplainsSafeRecovery() {
        XCTAssertEqual(
            LibraryWorkspaceView.noticeText(.portableExportDestinationOverlapsSource),
            "导出位置不能与已添加的文件夹来源重叠，请选择其他文件夹。"
        )
    }

    func testPortableExportIndeterminateIsolationNoticeFailsClosed() {
        XCTAssertEqual(
            LibraryWorkspaceView.noticeText(.portableExportIsolationIndeterminate),
            "无法确认导出位置与来源隔离，尚未开始导出。请重新授权来源或选择其他位置；仍失败时请停止导出。"
        )
    }

    func testPreviewCacheClearRefreshesUsageAndPublishesSuccess() async {
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: UUID(),
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [],
            previewCacheUsage: DerivedImageCacheUsage(
                entryCount: 2,
                registeredBytes: 300
            ),
            previewCacheClearResult: DerivedImageCacheClearResult(
                removedEntries: 2,
                registeredBytesInvalidated: 300,
                removedObjects: 2,
                removedBytes: 300,
                partialReclaim: false
            )
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.refreshPreviewCacheUsage()
        XCTAssertEqual(
            model.previewCacheUsage,
            DerivedImageCacheUsage(entryCount: 2, registeredBytes: 300)
        )

        await model.clearPreviewCache()

        XCTAssertEqual(service.previewCacheClearCallCount, 1)
        XCTAssertEqual(model.previewCacheUsage, .zero)
        XCTAssertEqual(
            model.notice,
            .previewCacheCleared(removedEntries: 2, partialReclaim: false)
        )
        XCTAssertFalse(model.isClearingPreviewCache)
    }

    func testPreviewCacheClearFailureKeepsUsageAndPublishesSafeNotice() async {
        let usage = DerivedImageCacheUsage(entryCount: 2, registeredBytes: 300)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: UUID(),
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [],
            previewCacheUsage: usage,
            previewCacheClearFails: true
        )
        let model = LibraryWorkspaceModel(service: service)
        await model.refreshPreviewCacheUsage()

        await model.clearPreviewCache()

        XCTAssertEqual(model.previewCacheUsage, usage)
        XCTAssertEqual(model.notice, .previewCacheActionFailed)
        XCTAssertFalse(model.isClearingPreviewCache)
    }

    func testManualPhotosOriginalClearRefreshesUsageAndPublishesSuccess() async {
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: UUID(),
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [],
            photosOriginalStorageUsage: PhotosOriginalStorageUsage(
                entryCount: 2,
                registeredBytes: 900
            ),
            photosOriginalStorageClearResult: PhotosOriginalStorageClearResult(
                removedEntries: 2,
                removedBytes: 900,
                partialReclaim: false
            )
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.refreshPreviewCacheUsage()
        XCTAssertEqual(
            model.photosOriginalStorageUsage,
            PhotosOriginalStorageUsage(entryCount: 2, registeredBytes: 900)
        )
        XCTAssertTrue(model.canClearPhotosOriginalStorage)

        await model.clearPhotosOriginalStorage()

        XCTAssertEqual(service.photosOriginalStorageClearCallCount, 1)
        XCTAssertEqual(model.photosOriginalStorageUsage, .zero)
        XCTAssertEqual(
            model.notice,
            .photosOriginalStorageCleared(removedEntries: 2, partialReclaim: false)
        )
        XCTAssertFalse(model.isClearingPhotosOriginalStorage)
        XCTAssertFalse(model.canClearPhotosOriginalStorage)
    }

    func testExternalAppStorageSelectionPublishesRestartRequirement() async {
        let internalSupport = URL(
            fileURLWithPath: "/Library/Application Support/ImageAll",
            isDirectory: true
        )
        let internalCaches = URL(
            fileURLWithPath: "/Library/Caches/ImageAll",
            isDirectory: true
        )
        let externalRoot = URL(
            fileURLWithPath: "/Volumes/SSD1",
            isDirectory: true
        )
        let pendingStatus = AppStorageLocationStatus(
            applicationSupportDirectoryURL: internalSupport,
            cachesDirectoryURL: internalCaches,
            preferredExternalRootURL: externalRoot,
            usesExternalStorage: false,
            requiresRestart: true
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: UUID(),
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [],
            previewCacheLocationSelectionResult: .restartRequired(pendingStatus)
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.chooseExternalAppStorageLocation()

        XCTAssertEqual(service.previewCacheLocationSelectionCallCount, 1)
        XCTAssertEqual(model.appStorageLocation, pendingStatus)
        XCTAssertEqual(model.notice, .appStorageLocationRequiresRestart)
        XCTAssertFalse(model.isChoosingAppStorageLocation)
    }

    func testJobActivityActionRefreshesRowsAfterSuccess() async {
        let jobID = UUID()
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: UUID(),
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [],
            jobActivityItems: [
                JobActivityItem(
                    id: jobID,
                    kind: .folderReconcile,
                    state: .pending,
                    controlRequest: .none,
                    progress: JobProgress(completed: 2, total: 10)
                ),
            ]
        )
        let model = LibraryWorkspaceModel(service: service)
        await model.refreshJobActivity()

        await model.applyJobActivityAction(.pause, to: jobID)

        XCTAssertEqual(service.jobActivityActionCallCount, 1)
        XCTAssertGreaterThanOrEqual(service.jobActivityFetchCallCount, 2)
        XCTAssertEqual(model.jobActivityItems.first?.state, .paused)
        XCTAssertEqual(model.jobActivityItems.first?.availableActions, [.resume, .cancel])
        XCTAssertFalse(model.isApplyingJobActivityAction(jobID))
        XCTAssertNil(model.notice)
    }

    func testResumingPhotosActivityRestartsCatalogRunner() async {
        let sourceID = UUID()
        let jobID = UUID()
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                kind: .photos,
                displayName: "Apple Photos",
                state: .active
            ),
            reconciledItems: [],
            startsConnected: true,
            jobActivityItems: [
                JobActivityItem(
                    id: jobID,
                    sourceID: sourceID,
                    kind: .photosReconcile,
                    state: .paused,
                    controlRequest: .none,
                    progress: JobProgress(completed: 10, total: 20)
                ),
            ]
        )
        let model = LibraryWorkspaceModel(service: service)
        await model.refreshJobActivity()

        await model.applyJobActivityAction(.resume, to: jobID)
        await waitForCatalogScanToFinish(model)

        XCTAssertEqual(service.jobActivityActionCallCount, 1)
        XCTAssertEqual(service.photosReconcileRunCount, 1)
    }

    func testJobActivityActionFailureRequeriesCurrentFactsAndPublishesSafeNotice() async {
        let jobID = UUID()
        let completed = JobActivityItem(
            id: jobID,
            kind: .personalizationSuggestions,
            state: .completed,
            controlRequest: .none,
            progress: JobProgress(completed: 10, total: 10)
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: UUID(),
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [],
            jobActivityItems: [
                JobActivityItem(
                    id: jobID,
                    kind: .personalizationSuggestions,
                    state: .running,
                    controlRequest: .none,
                    progress: JobProgress(completed: 9, total: 10)
                ),
            ],
            jobActivityActionFails: true,
            jobActivityItemsAfterFailedAction: [completed]
        )
        let model = LibraryWorkspaceModel(service: service)
        await model.refreshJobActivity()

        await model.applyJobActivityAction(.cancel, to: jobID)

        XCTAssertEqual(service.jobActivityActionCallCount, 1)
        XCTAssertGreaterThanOrEqual(service.jobActivityFetchCallCount, 2)
        XCTAssertEqual(model.jobActivityItems, [completed])
        XCTAssertEqual(model.notice, .jobActivityActionFailed)
        XCTAssertFalse(model.isApplyingJobActivityAction(jobID))
    }

    func testStartupShowsExistingCatalogBeforePendingReconcileFinishes() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "already-indexed.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset],
            startsConnected: true,
            blocksReconcileRuns: true
        )
        let model = LibraryWorkspaceModel(service: service)

        let startup = Task { await model.start() }
        while !service.hasStartedBlockedReconcile {
            await Task.yield()
        }

        XCTAssertEqual(model.phase, .content)
        XCTAssertEqual(model.items.map(\.assetID), [asset.assetID])

        service.releaseBlockedReconcile()
        await startup.value
        await waitForCatalogScanToFinish(model)
    }

    func testStartupDoesNotWaitForCatalogSourceMonitoringRegistration() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "already-indexed.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset],
            startsConnected: true,
            hasPendingCatalogReconcileJobs: false,
            blocksCatalogSourceMonitoring: true
        )
        let model = LibraryWorkspaceModel(service: service)

        let startup = Task { await model.start() }
        while !service.hasStartedBlockedCatalogSourceMonitoring {
            await Task.yield()
        }
        while service.assetPageFetchCallCount == 0,
              !service.blockedCatalogSourceMonitoringTimedOut
        {
            await Task.yield()
        }

        service.releaseBlockedCatalogSourceMonitoring()
        await startup.value

        XCTAssertFalse(service.blockedCatalogSourceMonitoringTimedOut)
        XCTAssertGreaterThan(service.assetPageFetchCallCount, 0)
        XCTAssertEqual(model.items.map(\.assetID), [asset.assetID])
    }

    func testCatalogRetrySchedulerSelectsEarliestEligibleReconcileDeadline() {
        let items = [
            JobActivityItem(
                id: UUID(),
                kind: .photosReconcile,
                state: .retryableFailed,
                controlRequest: .none,
                progress: JobProgress(completed: 0, total: nil),
                attempts: 2,
                maxAttempts: 5,
                notBeforeMs: 4_000
            ),
            JobActivityItem(
                id: UUID(),
                kind: .folderReconcile,
                state: .retryableFailed,
                controlRequest: .none,
                progress: JobProgress(completed: 0, total: nil),
                attempts: 1,
                maxAttempts: 5,
                notBeforeMs: 3_000
            ),
            JobActivityItem(
                id: UUID(),
                kind: .photosReconcile,
                state: .retryableFailed,
                controlRequest: .none,
                progress: JobProgress(completed: 0, total: nil),
                attempts: 5,
                maxAttempts: 5,
                notBeforeMs: 1_000
            ),
            JobActivityItem(
                id: UUID(),
                kind: .personalizationSuggestions,
                state: .retryableFailed,
                controlRequest: .none,
                progress: JobProgress(completed: 0, total: nil),
                attempts: 1,
                maxAttempts: 5,
                notBeforeMs: 2_000
            ),
        ]

        XCTAssertEqual(
            JobActivityRetrySchedule.nextCatalogReconcileRetryAtMs(in: items),
            3_000
        )
    }

    func testFolderSourceStateChangeRefreshesSidebarWithoutPendingReconcile() async {
        let sourceID = UUID()
        let source = LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .unavailable)
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "cached-before-disconnect.png")
        let service = FakeLibraryWorkspaceService(
            connectedSource: source,
            reconciledItems: [asset],
            initialItems: [asset],
            startsConnected: true,
            hasPendingCatalogReconcileJobs: false
        )
        let model = LibraryWorkspaceModel(service: service, idlePrewarmInstallEventMonitor: false)
        await model.start()
        let deadline = Date().addingTimeInterval(3)
        while !service.isMonitoringSources, Date() < deadline { await Task.yield() }
        XCTAssertTrue(service.isMonitoringSources)
        XCTAssertEqual(model.sources.first?.state, .unavailable)
        let previousThumbnailGeneration = model.thumbnailRecoveryGeneration

        service.triggerFolderMonitoringChange(
            hasPendingReconcile: false,
            sources: [LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active)]
        )

        while model.sources.first?.state != .active, Date() < deadline { await Task.yield() }
        XCTAssertEqual(model.sources.first?.state, .active)
        XCTAssertEqual(model.thumbnailRecoveryGeneration, previousThumbnailGeneration + 1)
        XCTAssertEqual(service.reconcileRunCount, 0)
        XCTAssertTrue(service.enqueueReconcileCalls.isEmpty)
    }

    func testFolderMonitoringChangeRunsAutomaticReconcile() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "auto-added.png")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            startsConnected: true
        )
        let model = LibraryWorkspaceModel(service: service)
        await model.start()
        await waitForCatalogScanToFinish(model)
        XCTAssertEqual(service.reconcileRunCount, 1)

        var sourcePublications = 0
        let sourceSubscription = model.$sources.dropFirst().sink { _ in sourcePublications += 1 }
        defer { sourceSubscription.cancel() }
        service.triggerFolderMonitoringChange()

        for _ in 0 ..< 10_000 where service.reconcileRunCount < 2 {
            await Task.yield()
        }
        await waitForCatalogScanToFinish(model)
        XCTAssertEqual(service.reconcileRunCount, 2)
        XCTAssertEqual(model.items.map(\.assetID), [asset.assetID])
        XCTAssertEqual(sourcePublications, 0)
    }

    func testLibrarySlimmingSuppressesAutomaticMonitoringUntilManualRefresh() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "fixture.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset],
            startsConnected: true,
            hasPendingCatalogReconcileJobs: false
        )
        let model = LibraryWorkspaceModel(
            service: service,
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()
        model.applyImmediateBrowsingPresentation(for: .librarySlimming)

        service.triggerFolderMonitoringChange()
        for _ in 0 ..< 100 {
            await Task.yield()
        }
        XCTAssertEqual(service.reconcileRunCount, 0)

        model.applyImmediateBrowsingPresentation(for: .all)
        for _ in 0 ..< 100 {
            await Task.yield()
        }
        XCTAssertEqual(
            service.reconcileRunCount,
            0,
            "leaving without a slimming recycle action must not start a scan"
        )

        model.applyImmediateBrowsingPresentation(for: .librarySlimming)
        await model.refreshLibrarySlimmingCatalog()
        await waitForCatalogScanToFinish(model)

        XCTAssertEqual(service.reconcileRunCount, 1)
        XCTAssertEqual(service.enqueueReconcileCalls, [[sourceID]])
    }

    func testLibrarySlimmingManualRefreshUsesOnlySelectedSources() async {
        let firstSourceID = UUID()
        let secondSourceID = UUID()
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: firstSourceID,
                displayName: "First",
                state: .active
            ),
            reconciledItems: [],
            startsConnected: true,
            additionalSources: [
                LibrarySourceSummary(
                    id: secondSourceID,
                    displayName: "Selected",
                    state: .active
                ),
            ],
            hasPendingCatalogReconcileJobs: false
        )
        let model = LibraryWorkspaceModel(
            service: service,
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()
        model.clearLibrarySlimmingCatalogSourceSelection()
        model.setLibrarySlimmingCatalogSourceIncluded(secondSourceID, true)

        await model.refreshLibrarySlimmingCatalog()
        await waitForCatalogScanToFinish(model)

        XCTAssertEqual(service.enqueueReconcileCalls, [[secondSourceID]])
        XCTAssertEqual(
            service.reconcileRunSourceIDCalls,
            [Set([secondSourceID])]
        )
    }

    func testRefreshAllSourcesQueuesFoldersAndSyncsPhotosRegardlessOfCurrentSelection() async throws {
        let folderSourceID = UUID()
        let photosSourceID = UUID()
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: folderSourceID,
                kind: .folder,
                displayName: "Folder",
                state: .active
            ),
            reconciledItems: [],
            startsConnected: true,
            additionalSources: [
                LibrarySourceSummary(
                    id: photosSourceID,
                    kind: .photos,
                    displayName: "Apple Photos",
                    state: .active
                ),
            ],
            sourceIsReconcileClean: true,
            hasPendingCatalogReconcileJobs: false
        )
        let model = LibraryWorkspaceModel(
            service: service,
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()
        await model.selectSource(folderSourceID)

        await model.refreshAllSources()

        XCTAssertEqual(service.enqueueReconcileCalls, [[folderSourceID]])
        XCTAssertEqual(service.photosSyncCallCount, 1)
        XCTAssertEqual(model.notice, .allSourcesRefreshQueued(sourceCount: 2))

        let firstRemoteNotice = await model.currentWorkspaceNotice()
        XCTAssertEqual(firstRemoteNotice?.severity, .success)
        XCTAssertEqual(
            firstRemoteNotice?.message,
            "已为全部 2 个活跃来源排队更新。扫描期间仍可浏览已有索引。"
        )
        let firstRemoteNoticeID = try XCTUnwrap(firstRemoteNotice?.id)
        model.dismissNotice()
        await waitForCatalogScanToFinish(model)
        await model.refreshAllSources()
        let secondRemoteNotice = await model.currentWorkspaceNotice()
        XCTAssertNotEqual(secondRemoteNotice?.id, firstRemoteNotice?.id)
        let secondRemoteNoticeID = try XCTUnwrap(secondRemoteNotice?.id)

        let staleDismissed = await model.dismissWorkspaceNotice(
            noticeID: firstRemoteNoticeID
        )
        XCTAssertFalse(staleDismissed)
        let noticeAfterStaleDismiss = await model.currentWorkspaceNotice()
        XCTAssertEqual(noticeAfterStaleDismiss, secondRemoteNotice)

        let currentDismissed = await model.dismissWorkspaceNotice(
            noticeID: secondRemoteNoticeID
        )
        XCTAssertTrue(currentDismissed)
        let noticeAfterCurrentDismiss = await model.currentWorkspaceNotice()
        XCTAssertNil(noticeAfterCurrentDismiss)
    }

    func testBatchAccessAuthorizationProcessesEveryEligibleFolderSource() async {
        let firstSourceID = UUID()
        let secondSourceID = UUID()
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: firstSourceID,
                kind: .folder,
                displayName: "Unavailable",
                state: .unavailable
            ),
            reconciledItems: [],
            startsConnected: true,
            additionalSources: [
                LibrarySourceSummary(
                    id: secondSourceID,
                    kind: .folder,
                    displayName: "Needs Access",
                    state: .unavailable
                ),
            ],
            hasPendingCatalogReconcileJobs: false
        )
        let model = LibraryWorkspaceModel(
            service: service,
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()

        await model.reauthorizeAllSourcesRequiringAccess()

        XCTAssertEqual(service.reauthorizeCallCount, 2)
        XCTAssertEqual(model.sources.map(\.state), [.active, .active])
        XCTAssertEqual(
            model.notice,
            .sourceAccessAuthorizationBatchCompleted(sourceCount: 2)
        )
    }

    func testBatchAccessAuthorizationSkipsDisabledPhotosUntilExplicitReactivation() async {
        let sourceID = UUID()
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                kind: .photos,
                displayName: "Apple Photos",
                state: .disabled
            ),
            reconciledItems: [],
            startsConnected: true,
            hasPendingCatalogReconcileJobs: false
        )
        let model = LibraryWorkspaceModel(
            service: service,
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()

        XCTAssertEqual(model.sourceAccessAuthorizationTargetCount, 0)
        await model.reauthorizeAllSourcesRequiringAccess()

        XCTAssertEqual(service.photosReactivateCallCount, 0)
        XCTAssertEqual(model.sources.first?.state, .disabled)

        await model.reauthorizeSource(sourceID)

        XCTAssertEqual(service.photosReactivateCallCount, 1)
        XCTAssertEqual(model.sources.first?.state, .active)
        XCTAssertEqual(model.notice, .photosSyncQueued)
    }

    func testBatchMutationAuthorizationProcessesEveryActiveFolderSource() async {
        let firstSourceID = UUID()
        let secondSourceID = UUID()
        let mutationAuthorization = FakeFolderMutationAuthorizationPort()
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: firstSourceID,
                kind: .folder,
                displayName: "First",
                state: .active
            ),
            reconciledItems: [],
            startsConnected: true,
            additionalSources: [
                LibrarySourceSummary(
                    id: secondSourceID,
                    kind: .folder,
                    displayName: "Second",
                    state: .active
                ),
            ],
            hasPendingCatalogReconcileJobs: false
        )
        let model = LibraryWorkspaceModel(
            service: service,
            librarySlimmingMutationAuthorization: mutationAuthorization,
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()

        await model.refreshAllFolderMutationAuthorizations()

        XCTAssertEqual(mutationAuthorization.authorizedSourceIDs, [firstSourceID, secondSourceID])
        XCTAssertEqual(
            model.notice,
            .sourceMutationAuthorizationBatchCompleted(sourceCount: 2)
        )
    }

    func testLibrarySlimmingRecycleCoalescesRefreshUntilWorkspaceExit() async {
        let sourceID = UUID()
        let assetA = Self.makeAsset(sourceID: sourceID, fileName: "keep.jpg")
        let assetB = Self.makeAsset(sourceID: sourceID, fileName: "recycle.jpg")
        let cluster = SlimmingCluster(
            id: UUID(),
            kind: .nearDuplicateScene,
            memberAssetIDs: [assetA.assetID, assetB.assetID],
            representativeAssetID: assetA.assetID,
            score: 0.98,
            modelIdentity: .featurePrintOnly
        )
        let scan = StubLibrarySlimmingScanPort()
        scan.seedClusters = [cluster]
        let entryID = UUID()
        let entry = RecycleEntryRecord(
            id: entryID,
            assetID: assetB.assetID,
            sourceID: sourceID,
            sourceKind: .file,
            trashedAtMs: 1,
            purgeAfterMs: 2,
            state: .recycled,
            quarantineRelativePath: "objects/recycle.jpg",
            originalRelativePath: "recycle.jpg",
            photosLocalIdentifier: nil,
            errorCode: nil,
            fileName: "recycle.jpg"
        )
        let recycle = FakeLibrarySlimmingRecyclePort(
            moveOutcomes: [
                LibrarySlimmingRecycleMoveOutcome(
                    recycledEntryIDs: [entryID],
                    skippedPhotosAssetIDs: [],
                    failedAssetIDs: [],
                    authorizationRequiredSourceIDs: [],
                    authorizationRequiredAssetIDs: [],
                    authorizationDeniedPhotosAssetIDs: []
                ),
            ],
            entriesAfterMoves: [[entry]]
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [assetA, assetB],
            initialItems: [assetA, assetB],
            startsConnected: true,
            hasPendingCatalogReconcileJobs: false
        )
        let model = LibraryWorkspaceModel(
            service: service,
            librarySlimming: scan,
            librarySlimmingRecycle: recycle,
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()
        await model.selectAssets([assetA.assetID], additive: false)
        await model.findLibrarySlimmingFromSelection()
        await model.analyzeLibrarySlimming(mode: .seeds)
        model.selectLibrarySlimmingCluster(cluster.id)
        model.selectLibrarySlimmingMember(assetB.assetID, additive: false)
        model.applyImmediateBrowsingPresentation(for: .librarySlimming)

        await model.moveSelectedLibrarySlimmingMembersToRecycle()
        XCTAssertEqual(service.reconcileRunCount, 0)
        XCTAssertTrue(service.enqueueReconcileCalls.isEmpty)

        model.applyImmediateBrowsingPresentation(for: .all)
        for _ in 0 ..< 10_000 where service.reconcileRunCount < 1 {
            await Task.yield()
        }
        await waitForCatalogScanToFinish(model)
        XCTAssertEqual(service.reconcileRunCount, 1)
        XCTAssertEqual(service.enqueueReconcileCalls, [[sourceID]])

        model.applyImmediateBrowsingPresentation(for: .untagged)
        for _ in 0 ..< 100 {
            await Task.yield()
        }
        XCTAssertEqual(
            service.reconcileRunCount,
            1,
            "the coalesced exit refresh must be consumed exactly once"
        )
    }

    func testBackgroundScanPublishesProgressAndFirstBatchBeforeCompletion() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "first-photo.jpg")
        let progress = CatalogReconcileProgress(
            sourceKind: .photos,
            sourceID: sourceID,
            sourceDisplayName: "Apple Photos",
            completed: 200,
            total: 9_480
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                kind: .photos,
                displayName: "Apple Photos",
                state: .active
            ),
            reconciledItems: [asset],
            startsConnected: true,
            blocksReconcileRuns: true,
            catalogReconcileProgress: progress,
            sourceIsReconcileClean: true
        )
        let model = LibraryWorkspaceModel(
            service: service,
            catalogProgressRefreshInterval: .milliseconds(1)
        )

        await model.start()
        while !service.hasStartedBlockedReconcile {
            await Task.yield()
        }
        service.publishReconciledItems()
        await waitForCatalogProgress(progress, model: model)
        await waitForItems([asset.assetID], model: model)

        XCTAssertTrue(model.isCatalogScanning)
        service.releaseBlockedReconcile()
        await waitForCatalogScanToFinish(model)
    }

    func testCompletedPhotosVideoScanPreservesLoadedPaginationWindow() async {
        let sourceID = UUID()
        let videos = (0 ..< 6).map {
            Self.makeAsset(
                sourceID: sourceID,
                fileName: "video-\($0).mov",
                mediaType: "com.apple.quicktime-movie",
                mediaKind: .video
            )
        }
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                kind: .photos,
                displayName: "Apple Photos",
                state: .active
            ),
            reconciledItems: videos,
            initialItems: videos,
            startsConnected: true,
            blocksReconcileRuns: true,
            assetPageSize: 2,
            photosLibrarySupportedImageCount: videos.count,
            photosCatalogAssetCount: videos.count,
            sourceIsReconcileClean: true
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        while !service.hasStartedBlockedReconcile {
            await Task.yield()
        }
        await model.setMediaKind(.video)
        XCTAssertEqual(model.items.map(\.assetID), Array(videos.prefix(2)).map(\.assetID))

        await model.loadMoreIfNeeded(currentAssetID: videos[1].assetID)
        await model.loadMoreIfNeeded(currentAssetID: videos[3].assetID)
        XCTAssertEqual(model.items.map(\.assetID), videos.map(\.assetID))

        service.releaseBlockedReconcile()
        await waitForCatalogScanToFinish(model)

        XCTAssertEqual(
            model.items.map(\.assetID),
            videos.map(\.assetID),
            "a background Photos refresh must not collapse an already paged video grid"
        )
    }

    func testBackgroundFolderScanPublishesProgressAndFirstBatchBeforeCompletion() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "first-folder.jpg")
        let progress = CatalogReconcileProgress(
            sourceKind: .folder,
            sourceID: sourceID,
            sourceDisplayName: "2026",
            completed: 200,
            total: nil
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                kind: .folder,
                displayName: "2026",
                state: .active
            ),
            reconciledItems: [asset],
            startsConnected: true,
            blocksReconcileRuns: true,
            catalogReconcileProgress: progress,
            hasPendingCatalogReconcileJobs: false
        )
        let model = LibraryWorkspaceModel(
            service: service,
            catalogProgressRefreshInterval: .milliseconds(1)
        )

        await model.start()
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(3)
        while !service.isMonitoringSources, clock.now < deadline {
            try? await clock.sleep(for: .milliseconds(1))
        }
        XCTAssertTrue(service.isMonitoringSources)
        service.triggerFolderMonitoringChange()
        while !service.hasStartedBlockedReconcile, clock.now < deadline {
            try? await clock.sleep(for: .milliseconds(1))
        }
        XCTAssertTrue(service.hasStartedBlockedReconcile)
        XCTAssertTrue(model.isCatalogScanning)
        XCTAssertTrue(model.isBusy)
        await model.selectSource(sourceID)
        service.publishReconciledItems()
        while model.catalogReconcileProgress != progress, clock.now < deadline {
            try? await clock.sleep(for: .milliseconds(1))
        }
        XCTAssertEqual(model.catalogReconcileProgress, progress)
        XCTAssertTrue(model.isCatalogScanProgressVisible)
        await waitForItems([asset.assetID], model: model)

        XCTAssertTrue(model.isCatalogScanning)
        service.releaseBlockedReconcile()
        await waitForCatalogScanToFinish(model)
        XCTAssertFalse(model.isCatalogScanProgressVisible)
    }

    func testSelectOtherFolderSourceWhileScanBlockedUpdatesGrid() async {
        let scanningID = UUID()
        let downloadsID = UUID()
        let downloadsAsset = Self.makeAsset(sourceID: downloadsID, fileName: "dl.jpg")
        let scanningAsset = Self.makeAsset(sourceID: scanningID, fileName: "scan.jpg")
        let progress = CatalogReconcileProgress(
            sourceKind: .folder,
            sourceID: scanningID,
            sourceDisplayName: "2026",
            completed: 50,
            total: nil
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: scanningID,
                kind: .folder,
                displayName: "2026",
                state: .active
            ),
            reconciledItems: [downloadsAsset, scanningAsset],
            initialItems: [downloadsAsset, scanningAsset],
            startsConnected: true,
            additionalSources: [
                LibrarySourceSummary(
                    id: downloadsID,
                    kind: .folder,
                    displayName: "Downloads",
                    state: .active
                ),
            ],
            blocksReconcileRuns: true,
            catalogReconcileProgress: progress
        )
        let model = LibraryWorkspaceModel(
            service: service,
            catalogProgressRefreshInterval: .milliseconds(1)
        )

        let startup = Task { await model.start() }
        while !service.hasStartedBlockedReconcile {
            await Task.yield()
        }
        await waitForItems(
            [downloadsAsset.assetID, scanningAsset.assetID],
            model: model
        )

        await model.selectSource(downloadsID)
        XCTAssertEqual(model.browsingTitle, "Downloads")
        await waitForItems([downloadsAsset.assetID], model: model)
        XCTAssertTrue(model.isCatalogScanning)

        service.releaseBlockedReconcile()
        await startup.value
        await waitForCatalogScanToFinish(model)
        XCTAssertEqual(model.browsingTitle, "Downloads")
        await waitForItems([downloadsAsset.assetID], model: model)
    }

    func testConnectPhotosRunsPhotosReconcileAndLoadsUnifiedGrid() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "IMG_0001.HEIC")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                kind: .photos,
                displayName: "Apple Photos",
                state: .active
            ),
            reconciledItems: [asset]
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        XCTAssertEqual(model.phase, .empty)

        await model.connectPhotos()
        await waitForCatalogScanToFinish(model)

        XCTAssertEqual(model.phase, .content)
        XCTAssertEqual(model.sources.map(\.kind), [.photos])
        XCTAssertEqual(model.items.map(\.assetID), [asset.assetID])
        XCTAssertEqual(service.photosConnectCallCount, 1)
        XCTAssertEqual(service.photosReconcileRunCount, 1)
    }

    func testExplicitPhotosRebindKeepsHistoricalSourceAndRunsNewSourceReconcile() async {
        let historicalSourceID = UUID()
        let activeSourceID = UUID()
        let activeAsset = Self.makeAsset(sourceID: activeSourceID, fileName: "Current.HEIC")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: historicalSourceID,
                kind: .photos,
                displayName: "Apple Photos",
                state: .unavailable
            ),
            reconciledItems: [activeAsset],
            startsConnected: true,
            reboundSource: LibrarySourceSummary(
                id: activeSourceID,
                kind: .photos,
                displayName: "Apple Photos",
                state: .active
            )
        )
        let model = LibraryWorkspaceModel(service: service)
        await model.start()
        await waitForCatalogScanToFinish(model)
        let reconcileRunsBeforeRebind = service.photosReconcileRunCount

        await model.rebindPhotos(from: historicalSourceID)
        await waitForCatalogScanToFinish(model)

        XCTAssertEqual(model.sources.map(\.id), [historicalSourceID, activeSourceID])
        XCTAssertEqual(model.sources.map(\.state), [.unavailable, .active])
        XCTAssertEqual(model.items.map(\.assetID), [activeAsset.assetID])
        XCTAssertEqual(service.photosRebindCallCount, 1)
        XCTAssertEqual(service.photosConnectCallCount, 0)
        XCTAssertEqual(service.photosReconcileRunCount, reconcileRunsBeforeRebind + 1)
    }

    func testSelectedPhotosSourceIsExposedForEmptyStateGuidance() async {
        let sourceID = UUID()
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                kind: .photos,
                displayName: "Apple Photos",
                state: .active
            ),
            reconciledItems: [],
            startsConnected: true
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.selectSource(sourceID)

        XCTAssertTrue(model.selectedSourceIsPhotos)
    }

    func testExplicitCloudPreviewDownloadPublishesProgressThenLoadsSquareGridThumbnail() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "cloud.jpg")
        let downloaded = Data("downloaded-preview".utf8)
        let squareThumbnail = Data("square-thumbnail".utf8)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                kind: .photos,
                displayName: "Apple Photos",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset],
            startsConnected: true,
            previewError: .cloudOnly,
            thumbnailData: squareThumbnail,
            cloudPreviewData: downloaded,
            cloudPreviewProgress: [0.4, 1.0]
        )
        let model = LibraryWorkspaceModel(service: service)
        await model.start()
        await model.selectAsset(asset.assetID)

        let localPreview = await model.previewData(assetID: asset.assetID)
        XCTAssertNil(localPreview)
        XCTAssertEqual(model.cloudPreviewState, .available(assetID: asset.assetID))
        XCTAssertEqual(service.cloudPreviewDownloadCallCount, 0)

        model.downloadCloudPreview(assetID: asset.assetID)
        await waitForCloudPreviewState(
            .downloading(assetID: asset.assetID, progress: 0.4),
            model: model
        )
        await waitForCloudPreviewState(
            .downloaded(assetID: asset.assetID, data: downloaded),
            model: model
        )

        let gridThumbnail = await model.thumbnailData(assetID: asset.assetID)

        XCTAssertEqual(gridThumbnail, squareThumbnail)
        XCTAssertEqual(service.thumbnailLoadCallCount, 1)
        XCTAssertEqual(service.cloudPreviewDownloadCallCount, 1)
    }

    func testThumbnailCancellationIsNotSettledAsUnavailable() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "cancel-thumb.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                kind: .folder,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset],
            startsConnected: true,
            thumbnailData: Data("thumb".utf8),
            thumbnailCancelOnCall: 1
        )
        let model = LibraryWorkspaceModel(
            service: service
        )
        await model.start()

        let result = await model.loadThumbnailResult(assetID: asset.assetID)

        XCTAssertEqual(result, .cancelled)
        XCTAssertEqual(service.thumbnailLoadCallCount, 1)
    }

    func testThumbnailTransientFailuresRetryUntilSuccess() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "retry-thumb.jpg")
        let payload = Data("recovered-thumb".utf8)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                kind: .folder,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset],
            startsConnected: true,
            thumbnailData: payload,
            thumbnailFailureCount: 2,
            thumbnailFailureError: PhotosLibraryError.libraryUnavailable
        )
        let model = LibraryWorkspaceModel(
            service: service
        )
        await model.start()

        let result = await model.loadThumbnailResultWithRetry(assetID: asset.assetID, maxAttempts: 4)

        XCTAssertEqual(result, .loaded(payload))
        XCTAssertEqual(service.thumbnailLoadCallCount, 3)
        XCTAssertEqual(model.cachedThumbnailData(for: asset.assetID), payload)
    }

    func testThumbnailExhaustedTransientFailuresRemainRetryable() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "fail-thumb.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                kind: .folder,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset],
            startsConnected: true,
            thumbnailFailureCount: 8,
            thumbnailFailureError: PhotosLibraryError.libraryUnavailable
        )
        let model = LibraryWorkspaceModel(
            service: service
        )
        await model.start()

        let result = await model.loadThumbnailResultWithRetry(assetID: asset.assetID, maxAttempts: 3)

        XCTAssertEqual(result, .failed)
        XCTAssertEqual(service.thumbnailLoadCallCount, 3)
    }

    func testSystemicThumbnailFailuresUseOneRecoveryLoopAndPublishReloadGeneration() async {
        let sourceID = UUID()
        let assets = (0..<6).map { index in
            Self.makeAsset(sourceID: sourceID, fileName: "recover-\(index).jpg")
        }
        let payload = Data("recovered-systemic-thumbnail".utf8)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                kind: .folder,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: assets,
            initialItems: assets,
            startsConnected: true,
            thumbnailData: payload,
            thumbnailFailureCount: 8,
            thumbnailFailureError: PhotosLibraryError.libraryUnavailable
        )
        let model = LibraryWorkspaceModel(
            service: service,
            thumbnailRecoveryInitialDelayNanoseconds: 1_000_000,
            thumbnailRecoveryMaximumDelayNanoseconds: 2_000_000
        )
        await model.start()

        await withTaskGroup(of: AssetThumbnailLoadResult.self) { group in
            for asset in assets {
                group.addTask {
                    await model.loadThumbnailResultWithRetry(
                        assetID: asset.assetID,
                        maxAttempts: 1
                    )
                }
            }
            var results: [AssetThumbnailLoadResult] = []
            for await result in group {
                results.append(result)
            }
            XCTAssertEqual(results.filter { $0 == .failed }.count, assets.count)
        }

        for _ in 0..<100 where model.thumbnailRecoveryGeneration == 0 {
            try? await Task.sleep(nanoseconds: 2_000_000)
        }

        XCTAssertEqual(model.thumbnailRecoveryGeneration, 1)
        XCTAssertFalse(model.isRecoveringThumbnails)
        XCTAssertEqual(
            service.thumbnailLoadCallCount,
            9,
            "six initial failures plus one shared probe loop should exhaust eight failures once"
        )
    }

    func testRecycleThumbnailCacheMissNeverReadsOrGeneratesSourcePreview() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "recycled.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                kind: .folder,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset],
            startsConnected: true,
            thumbnailData: Data("must-not-be-read".utf8)
        )
        let model = LibraryWorkspaceModel(service: service)
        await model.start()

        let result = await model.loadRecycleThumbnailResult(
            assetID: asset.assetID,
            aspectMode: .square
        )

        XCTAssertEqual(result, .unavailable)
        XCTAssertEqual(service.thumbnailLoadCallCount, 0)
    }

    func testIdlePrewarmBackfillsOnlyRecycledFileThumbnails() async {
        let sourceID = UUID()
        let fileAssetID = UUID()
        let photosAssetID = UUID()
        let payload = Data("recycle-backfill".utf8)
        let nowMs: Int64 = 1_000
        let entries = [
            RecycleEntryRecord(
                id: UUID(),
                assetID: fileAssetID,
                sourceID: sourceID,
                sourceKind: .file,
                trashedAtMs: nowMs,
                purgeAfterMs: nowMs + LibrarySlimmingRecyclePolicy.dayMs,
                state: .recycled,
                quarantineRelativePath: "source/asset/file.jpg",
                originalRelativePath: "file.jpg",
                photosLocalIdentifier: nil,
                errorCode: nil,
                fileName: "file.jpg"
            ),
            RecycleEntryRecord(
                id: UUID(),
                assetID: photosAssetID,
                sourceID: UUID(),
                sourceKind: .photos,
                trashedAtMs: nowMs,
                purgeAfterMs: nowMs + LibrarySlimmingRecyclePolicy.dayMs,
                state: .recycled,
                quarantineRelativePath: nil,
                originalRelativePath: nil,
                photosLocalIdentifier: "photos-fixture",
                errorCode: nil,
                fileName: "photos.jpg"
            ),
        ]
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                kind: .folder,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [],
            initialItems: [],
            startsConnected: true,
            recycledThumbnailData: payload,
            hasPendingCatalogReconcileJobs: false
        )
        let idleClock = LibraryWorkspaceManualIdleClock(now: 0)
        let model = LibraryWorkspaceModel(
            service: service,
            librarySlimmingRecycle: FakeLibrarySlimmingRecyclePort(entries: entries),
            idleThumbnailPrewarmPreferenceStore:
                LibraryWorkspaceIdlePrewarmPreference(isEnabled: true),
            idlePrewarmClock: idleClock,
            idlePrewarmThresholdSeconds: 0.05,
            idlePrewarmMonitorTickSeconds: 60,
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()
        model.selectLibrarySlimmingWorkspaceTab(.recycleBin)
        await model.refreshLibrarySlimmingRecycleEntries()

        idleClock.now = 1
        model.evaluateIdleThumbnailPrewarmForTesting()
        let deadline = Date().addingTimeInterval(3)
        while service.recycledThumbnailPrewarmAssetIDs.isEmpty, Date() < deadline {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 20_000_000)
        }

        XCTAssertEqual(service.recycledThumbnailPrewarmAssetIDs, [fileAssetID])
        XCTAssertEqual(model.cachedThumbnailData(for: fileAssetID), payload)
        XCTAssertNil(model.cachedThumbnailData(for: photosAssetID))
        XCTAssertGreaterThan(model.librarySlimmingThumbnailReloadVersion(for: fileAssetID), 0)
        XCTAssertEqual(service.thumbnailLoadCallCount, 0)
    }


    func testRestoreDefaultSourceAuthorizationsActivatesAuthorizationRequiredSources() async {
        let folderID = UUID()
        let photosID = UUID()
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: folderID,
                kind: .folder,
                displayName: "Folder",
                state: .authorizationRequired
            ),
            reconciledItems: [],
            initialItems: [],
            startsConnected: true,
            additionalSources: [
                LibrarySourceSummary(
                    id: photosID,
                    kind: .photos,
                    displayName: "Apple Photos",
                    state: .authorizationRequired
                ),
            ]
        )
        let model = LibraryWorkspaceModel(
            service: service
        )
        await model.start()

        XCTAssertEqual(
            model.sources.first(where: { $0.id == folderID })?.state,
            .active
        )
        XCTAssertEqual(
            model.sources.first(where: { $0.id == photosID })?.state,
            .active
        )
        XCTAssertGreaterThanOrEqual(service.restoreDefaultSourceAuthorizationsCallCount, 1)
    }

    func testThumbnailLoadRetainsNewRevisionWhenOlderRequestReturnsLast() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [asset],
            startsConnected: true
        )
        let (oldLoad, releaseOldLoad) = AsyncStream<Void>.makeStream()
        service.thumbnailLoadOverride = { call in
            if call == 1 {
                for await _ in oldLoad { break }
                return Data([1])
            }
            return Data([2])
        }
        let model = LibraryWorkspaceModel(service: service, idlePrewarmInstallEventMonitor: false)
        let oldRequest = Task {
            await model.loadThumbnailResult(assetID: asset.assetID, contentRevision: 1)
        }
        func waitForLoadCount(_ count: Int) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(3)
            while service.thumbnailLoadCallCount < count {
                if ContinuousClock.now >= deadline { return false }
                await Task.yield()
            }
            return true
        }

        let startedOldLoad = await waitForLoadCount(1)
        XCTAssertTrue(startedOldLoad)
        let newRequest = Task {
            await model.loadThumbnailResultWithRetry(assetID: asset.assetID, contentRevision: 2, aspectMode: .original)
        }
        let startedNewLoad = await waitForLoadCount(2)
        XCTAssertTrue(startedNewLoad, "a new revision must start independently of the suspended old revision")
        if !startedNewLoad { releaseOldLoad.finish() }
        let newResult = await newRequest.value
        XCTAssertEqual(newResult, .loaded(Data([2])))
        releaseOldLoad.finish()
        let oldResult = await oldRequest.value
        XCTAssertEqual(oldResult, .cancelled)
        XCTAssertEqual(model.cachedThumbnailData(for: asset.assetID, contentRevision: 2), Data([2]))
        XCTAssertNil(model.cachedThumbnailData(for: asset.assetID, contentRevision: 1))
    }

    func testCachedThumbnailSurvivesSoftFirstPageRefresh() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "cached-thumb.jpg")
        let payload = Data("cached-thumb".utf8)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                kind: .folder,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset],
            startsConnected: true,
            thumbnailData: payload
        )
        let model = LibraryWorkspaceModel(
            service: service
        )
        await model.start()

        let first = await model.loadThumbnailResult(assetID: asset.assetID)
        XCTAssertEqual(first, .loaded(payload))
        XCTAssertEqual(service.thumbnailLoadCallCount, 1)

        await model.applySearchText("")
        let second = await model.loadThumbnailResult(assetID: asset.assetID)

        XCTAssertEqual(second, .loaded(payload))
        let original = await model.loadThumbnailResultWithRetry(assetID: asset.assetID, aspectMode: .original)
        XCTAssertEqual(original, .loaded(payload))
        XCTAssertEqual(service.thumbnailLoadCallCount, 1)
    }

    func testThumbnailAuthorizationFailuresAreUnavailableWithoutRetry() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "denied-thumb.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                kind: .photos,
                displayName: "Apple Photos",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset],
            startsConnected: true,
            thumbnailFailureCount: 5,
            thumbnailFailureError: PhotosLibraryError.authorizationDenied
        )
        let model = LibraryWorkspaceModel(
            service: service
        )
        await model.start()

        let single = await model.loadThumbnailResult(assetID: asset.assetID)
        let retried = await model.loadThumbnailResultWithRetry(assetID: asset.assetID, maxAttempts: 4)

        XCTAssertEqual(single, .unavailable)
        XCTAssertEqual(retried, .unavailable)
        XCTAssertEqual(service.thumbnailLoadCallCount, 2)
    }

    func testGridThumbnailLoadsHaveNoProductionConcurrencyCeiling() async {
        let sourceID = UUID()
        let assets = (0 ..< 12).map {
            Self.makeAsset(sourceID: sourceID, fileName: "thumb-\($0).jpg")
        }
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                kind: .folder,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: assets,
            initialItems: assets,
            startsConnected: true,
            thumbnailData: Data("thumb".utf8),
            thumbnailLoadDelayNanoseconds: 80_000_000
        )
        let model = LibraryWorkspaceModel(service: service)
        await model.start()

        await withTaskGroup(of: Void.self) { group in
            for asset in assets {
                group.addTask {
                    _ = await model.loadThumbnailResult(assetID: asset.assetID)
                }
            }
        }

        XCTAssertEqual(service.thumbnailLoadCallCount, assets.count)
        XCTAssertEqual(service.peakConcurrentThumbnailLoads, assets.count)
    }

    func testConcurrentIdenticalThumbnailLoadsShareOneUIPermitAndServiceCall() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "duplicate-thumb.jpg")
        let payload = Data("thumbnail".utf8)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                kind: .folder,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset],
            startsConnected: true,
            thumbnailData: payload,
            thumbnailLoadDelayNanoseconds: 80_000_000
        )
        let model = LibraryWorkspaceModel(
            service: service,
            thumbnailLoadConcurrencyLimit: 4
        )
        await model.start()

        async let first = model.loadThumbnailResult(assetID: asset.assetID)
        async let second = model.loadThumbnailResult(assetID: asset.assetID)
        async let third = model.loadThumbnailResult(assetID: asset.assetID)
        let results = await [first, second, third]

        XCTAssertEqual(results, [.loaded(payload), .loaded(payload), .loaded(payload)])
        XCTAssertEqual(service.thumbnailLoadCallCount, 1)
        XCTAssertEqual(service.peakConcurrentThumbnailLoads, 1)
    }

    func testCancellingOneIdenticalThumbnailWaiterKeepsSharedLoadForSurvivor() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "shared-survivor.jpg")
        let payload = Data("thumbnail".utf8)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                kind: .folder,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset],
            startsConnected: true,
            thumbnailData: payload,
            thumbnailLoadDelayNanoseconds: 200_000_000
        )
        let model = LibraryWorkspaceModel(service: service)
        await model.start()

        let cancelled = Task { await model.loadThumbnailResult(assetID: asset.assetID) }
        while service.thumbnailLoadCallCount == 0 {
            await Task.yield()
        }
        let survivor = Task { await model.loadThumbnailResult(assetID: asset.assetID) }
        try? await Task.sleep(nanoseconds: 10_000_000)
        cancelled.cancel()

        let cancelledResult = await cancelled.value
        let survivorResult = await survivor.value
        XCTAssertEqual(cancelledResult, .cancelled)
        XCTAssertEqual(survivorResult, .loaded(payload))
        XCTAssertEqual(service.thumbnailLoadCallCount, 1)
    }

    func testCancelledThumbnailWaitersDoNotStarveLaterLoads() async {
        let sourceID = UUID()
        let assets = (0 ..< 6).map {
            Self.makeAsset(sourceID: sourceID, fileName: "wait-\($0).jpg")
        }
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                kind: .folder,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: assets,
            initialItems: assets,
            startsConnected: true,
            thumbnailData: Data("thumb".utf8),
            thumbnailLoadDelayNanoseconds: 120_000_000
        )
        let model = LibraryWorkspaceModel(
            service: service,
            thumbnailLoadConcurrencyLimit: 2
        )
        await model.start()

        let cancelled = assets.prefix(3).map { asset in
            Task {
                await model.loadThumbnailResult(assetID: asset.assetID)
            }
        }
        for task in cancelled {
            task.cancel()
        }
        for task in cancelled {
            _ = await task.value
        }

        let completedAsset = assets[5]
        let result = await model.loadThumbnailResult(assetID: completedAsset.assetID)

        XCTAssertEqual(result, .loaded(Data("thumb".utf8)))
        XCTAssertGreaterThanOrEqual(service.thumbnailLoadCallCount, 1)
    }

    func testSoftReloadDuringScanKeepsSingleSelectionInspectorDetail() async {
        let sourceID = UUID()
        let first = Self.makeAsset(sourceID: sourceID, fileName: "first.jpg")
        let second = Self.makeAsset(sourceID: sourceID, fileName: "second.jpg")
        let progress = CatalogReconcileProgress(
            sourceKind: .folder,
            sourceID: sourceID,
            sourceDisplayName: "Fixture",
            completed: 64,
            total: 256
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                kind: .folder,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [first, second],
            initialItems: [first],
            startsConnected: true,
            blocksReconcileRuns: true,
            catalogReconcileProgress: progress
        )
        let model = LibraryWorkspaceModel(
            service: service,
            catalogProgressRefreshInterval: .milliseconds(1),
            thumbnailLoadConcurrencyLimit: 4
        )

        await model.start()
        while !service.hasStartedBlockedReconcile {
            await Task.yield()
        }
        await model.selectSource(sourceID)
        await waitForItems([first.assetID], model: model)
        await model.selectAsset(first.assetID)
        XCTAssertEqual(model.inspectorDetail?.assetID, first.assetID)

        service.publishReconciledItems()
        await waitForItems([first.assetID, second.assetID], model: model)

        XCTAssertEqual(model.selectedAssetIDs, [first.assetID])
        XCTAssertEqual(model.inspectorDetail?.assetID, first.assetID)
        XCTAssertEqual(model.inspectorTags.count, model.tags.count)
    }

    func testSelectAssetRefreshesInspectorWhileThumbnailLoadsAreContended() async {
        let sourceID = UUID()
        let assets = (0 ..< 8).map {
            Self.makeAsset(sourceID: sourceID, fileName: "busy-\($0).jpg")
        }
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                kind: .folder,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: assets,
            initialItems: assets,
            startsConnected: true,
            thumbnailData: Data("thumb".utf8),
            thumbnailLoadDelayNanoseconds: 150_000_000
        )
        let model = LibraryWorkspaceModel(
            service: service,
            thumbnailLoadConcurrencyLimit: 2
        )
        await model.start()

        let contention = Task {
            await withTaskGroup(of: Void.self) { group in
                for asset in assets.dropLast() {
                    group.addTask {
                        _ = await model.loadThumbnailResultWithRetry(
                            assetID: asset.assetID,
                            maxAttempts: 1
                        )
                    }
                }
            }
        }

        for _ in 0 ..< 200 where service.peakConcurrentThumbnailLoads < 2 {
            await Task.yield()
        }

        await model.selectAsset(assets.last!.assetID)

        XCTAssertEqual(model.primarySelectedAssetID, assets.last!.assetID)
        XCTAssertEqual(model.inspectorDetail?.assetID, assets.last!.assetID)

        contention.cancel()
        _ = await contention.value
    }

    func testCloudPreviewFailureCanRetryTheCurrentAsset() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "retry-cloud.jpg")
        let downloaded = Data("retried-preview".utf8)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                kind: .photos,
                displayName: "Apple Photos",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset],
            startsConnected: true,
            previewError: .cloudOnly,
            cloudPreviewData: downloaded,
            cloudPreviewProgress: [0.25],
            cloudPreviewFailureCount: 1
        )
        let model = LibraryWorkspaceModel(service: service)
        await model.start()
        await model.selectAsset(asset.assetID)
        _ = await model.previewData(assetID: asset.assetID)

        model.downloadCloudPreview(assetID: asset.assetID)
        await waitForCloudPreviewState(.failed(assetID: asset.assetID), model: model)

        model.retryCloudPreviewDownload(assetID: asset.assetID)
        await waitForCloudPreviewState(
            .downloaded(assetID: asset.assetID, data: downloaded),
            model: model
        )
        XCTAssertEqual(service.cloudPreviewDownloadCallCount, 2)
    }

    func testCloudPreviewDownloadCanBeCancelledWithoutChangingSelection() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "cancel-cloud.jpg")
        let progressGate = AsyncStream<Void>.makeStream()
        defer { progressGate.continuation.finish() }
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                kind: .photos,
                displayName: "Apple Photos",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset],
            startsConnected: true,
            previewError: .cloudOnly,
            cloudPreviewData: Data("should-not-publish".utf8),
            cloudPreviewProgress: [0.2, 0.6, 1.0],
            cloudPreviewProgressGate: progressGate.stream
        )
        let model = LibraryWorkspaceModel(service: service)
        await model.start()
        await model.selectAsset(asset.assetID)
        _ = await model.previewData(assetID: asset.assetID)

        model.downloadCloudPreview(assetID: asset.assetID)
        await waitForCloudPreviewState(
            .downloading(assetID: asset.assetID, progress: 0.2),
            model: model
        )
        model.cancelCloudPreviewDownload(assetID: asset.assetID)
        await waitForCloudPreviewState(.available(assetID: asset.assetID), model: model)
        let deadline = ContinuousClock.now + .seconds(3)
        while service.cloudPreviewCancellationCount == 0, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }

        XCTAssertEqual(model.primarySelectedAssetID, asset.assetID)
        XCTAssertEqual(service.cloudPreviewCancellationCount, 1)
    }

    func testLocalModelSuggestionsRunOnlyAfterExplicitRequestForCurrentAsset() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "standard-preview.jpg")
        let previewData = Data("standard-preview".utf8)
        let suggestion = Self.makeStandardSuggestion(recommendedState: .autoAssigned)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset],
            startsConnected: true,
            previewData: previewData
        )
        let client = FakeLocalModelSuggestionClient(result: .success([suggestion]))
        let review = FakePersonalizationReviewPort()
        let model = LibraryWorkspaceModel(
            service: service,
            review: review,
            localModelSuggestions: Self.makeStandardRuntime(client: client)
        )

        await model.start()
        await model.selectAsset(asset.assetID)

        XCTAssertEqual(client.callCount, 0)
        XCTAssertEqual(client.standardCapabilityCallCount, 0)
        XCTAssertEqual(model.localModelSuggestionState, .ready(assetID: asset.assetID))

        await model.requestLocalModelSuggestions()

        XCTAssertEqual(client.standardCapabilityCallCount, 1)
        XCTAssertEqual(client.callCount, 1)
        XCTAssertEqual(client.lastImageData, previewData)
        XCTAssertEqual(
            model.localModelSuggestionState,
            .results(assetID: asset.assetID, suggestions: [suggestion])
        )
        XCTAssertEqual(service.mutateTagCallCount, 0)
        XCTAssertEqual(service.standardOntologyInstallCallCount, 1)
        XCTAssertEqual(
            review.standardSuggestionReplacements,
            [
                FakeStandardSuggestionReplacement(
                    assetID: asset.assetID,
                    contentRevision: asset.contentRevision,
                    suggestions: [suggestion],
                    expectedTarget: StandardModelSuggestionTarget(
                        standardPackID: "imageall-public-fixture",
                        standardPackRevision: "pack-v1"
                    )
                ),
            ]
        )
    }

    func testMismatchedStandardCapabilityStopsBeforeInstallOrPreviewRead() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "mismatch.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset],
            startsConnected: true,
            previewData: Data("must-not-read".utf8)
        )
        let fixture = StandardModelSuggestionCapability.fixture
        let client = FakeLocalModelSuggestionClient(
            result: .success([]),
            standardCapability: .available(
                StandardModelSuggestionCapability(
                    target: fixture.target,
                    manifestSHA256: fixture.manifestSHA256,
                    ontologyID: fixture.ontologyID,
                    ontologyRevision: fixture.ontologyRevision,
                    provider: fixture.provider,
                    modelID: "unapproved/model",
                    modelRevision: fixture.modelRevision,
                    preprocessingRevision: fixture.preprocessingRevision,
                    mappingRevision: fixture.mappingRevision,
                    policyRevision: fixture.policyRevision,
                    weightsSHA256: fixture.weightsSHA256
                )
            )
        )
        let review = FakePersonalizationReviewPort()
        let model = LibraryWorkspaceModel(
            service: service,
            review: review,
            localModelSuggestions: Self.makeStandardRuntime(client: client)
        )
        await model.start()
        await model.selectAsset(asset.assetID)

        await model.requestLocalModelSuggestions()

        XCTAssertEqual(client.standardCapabilityCallCount, 1)
        XCTAssertEqual(client.callCount, 0)
        XCTAssertEqual(service.standardOntologyInstallCallCount, 0)
        XCTAssertEqual(service.previewLoadCallCount, 0)
        XCTAssertTrue(review.standardSuggestionReplacements.isEmpty)
        XCTAssertEqual(model.localModelSuggestionState, .failed(assetID: asset.assetID))
    }

    func testOfflineLocalModelSuggestionServiceFailsClosedWithoutTagMutation() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "offline.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset],
            startsConnected: true,
            previewData: Data("preview".utf8)
        )
        let client = FakeLocalModelSuggestionClient(
            result: .failure(.serviceUnavailable)
        )
        let model = LibraryWorkspaceModel(
            service: service,
            localModelSuggestions: Self.makeStandardRuntime(client: client)
        )

        await model.start()
        await model.selectAsset(asset.assetID)
        await model.requestLocalModelSuggestions()

        XCTAssertEqual(
            model.localModelSuggestionState,
            .serviceUnavailable(assetID: asset.assetID)
        )
        XCTAssertEqual(service.mutateTagCallCount, 0)
        XCTAssertNil(model.notice)
    }

    func testStandardSuggestionPersistenceFailureDoesNotDisplayModelResult() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "publish-failure.jpg")
        let suggestion = Self.makeStandardSuggestion(recommendedState: .suggested)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset],
            startsConnected: true,
            previewData: Data("preview".utf8)
        )
        let review = FakePersonalizationReviewPort(
            standardSuggestionReplacementFails: true
        )
        let client = FakeLocalModelSuggestionClient(result: .success([suggestion]))
        let model = LibraryWorkspaceModel(
            service: service,
            review: review,
            localModelSuggestions: Self.makeStandardRuntime(client: client)
        )

        await model.start()
        await model.selectAsset(asset.assetID)
        await model.requestLocalModelSuggestions()

        XCTAssertEqual(model.localModelSuggestionState, .failed(assetID: asset.assetID))
        XCTAssertTrue(review.standardSuggestionReplacements.isEmpty)
        XCTAssertEqual(service.mutateTagCallCount, 0)
    }

    func testLocalModelSuggestionResultIsDiscardedAfterSelectionChanges() async {
        let sourceID = UUID()
        let first = Self.makeAsset(sourceID: sourceID, fileName: "first.jpg")
        let second = Self.makeAsset(sourceID: sourceID, fileName: "second.jpg")
        let suggestion = Self.makeStandardSuggestion(recommendedState: .suggested)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [first, second],
            initialItems: [first, second],
            startsConnected: true,
            previewData: Data("preview".utf8)
        )
        let client = FakeLocalModelSuggestionClient(
            result: .success([suggestion]),
            blocksRequests: true
        )
        let model = LibraryWorkspaceModel(
            service: service,
            localModelSuggestions: Self.makeStandardRuntime(client: client)
        )
        await model.start()
        await model.selectAsset(first.assetID)

        let request = Task { await model.requestLocalModelSuggestions() }
        for _ in 0 ..< 10_000 where !client.hasBlockedRequest {
            await Task.yield()
        }
        XCTAssertTrue(client.hasBlockedRequest)

        await model.selectAsset(second.assetID)
        client.releaseBlockedRequest()
        await request.value

        XCTAssertEqual(
            model.localModelSuggestionState,
            .ready(assetID: second.assetID)
        )
    }

    func testStandardSuggestionResultIsDiscardedAfterContentRevisionChanges() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "changed.jpg")
        let suggestion = Self.makeStandardSuggestion(recommendedState: .suggested)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [asset],
            initialItems: [asset],
            startsConnected: true,
            previewData: Data("old-preview".utf8)
        )
        let client = FakeLocalModelSuggestionClient(
            result: .success([suggestion]),
            blocksRequests: true
        )
        let review = FakePersonalizationReviewPort()
        let model = LibraryWorkspaceModel(
            service: service,
            review: review,
            localModelSuggestions: Self.makeStandardRuntime(client: client)
        )
        await model.start()
        await model.selectAsset(asset.assetID)

        let request = Task { await model.requestLocalModelSuggestions() }
        for _ in 0 ..< 10_000 where !client.hasBlockedRequest {
            await Task.yield()
        }
        XCTAssertTrue(client.hasBlockedRequest)

        service.setContentRevision(assetID: asset.assetID, contentRevision: 2)
        client.releaseBlockedRequest()
        await request.value

        XCTAssertEqual(model.localModelSuggestionState, .failed(assetID: asset.assetID))
        XCTAssertTrue(review.standardSuggestionReplacements.isEmpty)
    }

    func testLocalModelSuggestionsReuseExplicitlyDownloadedCloudPreview() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "cloud-model.jpg")
        let downloaded = Data("downloaded-standard-preview".utf8)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                kind: .photos,
                displayName: "Apple Photos",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset],
            startsConnected: true,
            previewError: .cloudOnly,
            cloudPreviewData: downloaded
        )
        let client = FakeLocalModelSuggestionClient(result: .success([]))
        let review = FakePersonalizationReviewPort()
        let model = LibraryWorkspaceModel(
            service: service,
            review: review,
            localModelSuggestions: Self.makeStandardRuntime(client: client)
        )
        await model.start()
        await model.selectAsset(asset.assetID)
        _ = await model.previewData(assetID: asset.assetID)

        model.downloadCloudPreview(assetID: asset.assetID)
        await waitForCloudPreviewState(
            .downloaded(assetID: asset.assetID, data: downloaded),
            model: model
        )
        await model.requestLocalModelSuggestions()

        XCTAssertEqual(client.lastImageData, downloaded)
        XCTAssertEqual(service.cloudPreviewDownloadCallCount, 1)
        XCTAssertEqual(
            model.localModelSuggestionState,
            .results(assetID: asset.assetID, suggestions: [])
        )
    }

    func testCurrentCatalogPersonalSuggestionStaysTransientUntilExplicitAcceptance() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "personal-preview.jpg")
        let tag = TagListItem(id: UUID(), displayName: "旅行", state: .active)
        let capability = Self.makePersonalCapability(tagIDs: [tag.id])
        let suggestion = Self.makePersonalSuggestion(tagID: tag.id)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            tags: [tag],
            initialItems: [asset],
            startsConnected: true,
            previewData: Data("personal-preview".utf8)
        )
        let client = FakeLocalModelSuggestionClient(
            result: .success([suggestion]),
            personalCapability: .available(capability)
        )
        let model = LibraryWorkspaceModel(
            service: service,
            localModelSuggestions: Self.makeStandardRuntime(client: client)
        )

        await model.start()
        await model.selectAsset(asset.assetID)
        await model.requestPersonalModelSuggestions()

        XCTAssertEqual(client.lastTarget, .personal(capability.target))
        XCTAssertEqual(
            model.localModelSuggestionState,
            .results(assetID: asset.assetID, suggestions: [suggestion])
        )
        XCTAssertEqual(service.mutateTagCallCount, 0)

        await model.applyLocalModelSuggestionDecision(suggestion, action: .accept)

        XCTAssertEqual(service.mutateTagCallCount, 1)
        XCTAssertEqual(
            model.inspectorTags.first(where: { $0.id == tag.id })?.decision,
            .accepted
        )
        XCTAssertEqual(
            model.localModelSuggestionState,
            .results(assetID: asset.assetID, suggestions: [])
        )
    }

    func testUserTriggeredPersonalLibraryScanEnqueuesVersionedPersistentJob() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "personal-library.jpg")
        let tag = TagListItem(id: UUID(), displayName: "旅行", state: .active)
        let secondTag = TagListItem(id: UUID(), displayName: "家人", state: .active)
        let capability = Self.makePersonalCapability(tagIDs: [tag.id])
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            tags: [tag, secondTag],
            initialItems: [asset],
            startsConnected: true,
            previewData: Data("personal-library-preview".utf8)
        )
        let review = FakePersonalizationReviewPort()
        let client = FakeLocalModelSuggestionClient(
            result: .success([]),
            personalCapability: .available(capability)
        )
        let model = LibraryWorkspaceModel(
            service: service,
            review: review,
            localModelSuggestions: Self.makeStandardRuntime(client: client)
        )
        await model.start()

        await model.generatePersonalLibrarySuggestions()

        XCTAssertEqual(
            model.personalLibrarySuggestionState,
            .waiting(checked: 0, suggested: 0, skipped: 0)
        )
        XCTAssertEqual(review.activatedPersonalCapability, capability)
        XCTAssertEqual(review.enqueuedPersonalCapability, capability)
        XCTAssertEqual(client.personalCapabilityCallCount, 1)
        XCTAssertEqual(client.callCount, 0)
        XCTAssertEqual(service.previewLoadCallCount, 0)
        XCTAssertEqual(service.mutateTagCallCount, 0)
    }

    func testStartRestoresPendingPersonalLibrarySuggestionJobAndStartsWorker() async {
        let sourceID = UUID()
        let jobID = UUID()
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [],
            initialItems: [],
            startsConnected: true
        )
        let review = FakePersonalizationReviewPort(
            personalLibraryJob: PersonalLibrarySuggestionJobProjection(
                id: jobID,
                state: .pending,
                checkedCount: 7,
                totalCount: 20,
                suggestedCount: 3,
                skippedCount: 1,
                lastErrorCode: nil
            )
        )
        let client = FakeLocalModelSuggestionClient(result: .success([]))
        let model = LibraryWorkspaceModel(
            service: service,
            review: review,
            localModelSuggestions: Self.makeStandardRuntime(client: client)
        )

        await model.start()
        for _ in 0 ..< 40 where review.runPendingJobsCallCount == 0 {
            try? await Task.sleep(nanoseconds: 25_000_000)
        }

        XCTAssertEqual(
            model.personalLibrarySuggestionState,
            .waiting(checked: 7, suggested: 3, skipped: 1)
        )
        XCTAssertGreaterThanOrEqual(review.runPendingJobsCallCount, 1)
    }

    func testReviewOverviewPausesPendingPersonalLibrarySuggestionJob() async {
        let jobID = UUID()
        let otherSuggestionJobID = UUID()
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: UUID(),
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [],
            jobActivityItems: [
                JobActivityItem(
                    id: otherSuggestionJobID,
                    kind: .personalizationSuggestions,
                    state: .running,
                    controlRequest: .none,
                    progress: JobProgress(completed: 8, total: 10)
                ),
                JobActivityItem(
                    id: jobID,
                    kind: .personalizationSuggestions,
                    state: .pending,
                    controlRequest: .none,
                    progress: JobProgress(completed: 4, total: 20)
                ),
            ]
        )
        let review = FakePersonalizationReviewPort(
            personalLibraryJob: PersonalLibrarySuggestionJobProjection(
                id: jobID,
                state: .pending,
                checkedCount: 4,
                totalCount: 20,
                suggestedCount: 2,
                skippedCount: 1,
                lastErrorCode: nil
            )
        )
        let model = LibraryWorkspaceModel(
            service: service,
            review: review,
            localModelSuggestions: Self.makeStandardRuntime(
                client: FakeLocalModelSuggestionClient(result: .success([]))
            )
        )

        await model.enterReviewOverview()

        XCTAssertEqual(
            model.personalLibrarySuggestionJobActivity?.availableActions,
            [.pause, .cancel]
        )

        await model.applyPersonalLibrarySuggestionAction(.pause)

        XCTAssertEqual(service.jobActivityActionCallCount, 1)
        XCTAssertEqual(model.personalLibrarySuggestionJobActivity?.id, jobID)
        XCTAssertEqual(model.jobActivityItems.first?.id, otherSuggestionJobID)
        XCTAssertEqual(model.jobActivityItems.first?.state, .running)
        XCTAssertEqual(model.personalLibrarySuggestionJobActivity?.state, .paused)
        XCTAssertEqual(
            model.personalLibrarySuggestionJobActivity?.availableActions,
            [.resume, .cancel]
        )
    }

    func testReviewOverviewPausesPendingStandardLibrarySuggestionJob() async {
        let jobID = UUID()
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: UUID(),
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [],
            jobActivityItems: [
                JobActivityItem(
                    id: jobID,
                    kind: .standardSuggestions,
                    state: .pending,
                    controlRequest: .none,
                    progress: JobProgress(completed: 4, total: 20)
                ),
            ]
        )
        let review = FakePersonalizationReviewPort(
            standardLibraryJob: StandardLibrarySuggestionJobProjection(
                id: jobID,
                state: .pending,
                checkedCount: 4,
                totalCount: 20,
                suggestedCount: 2,
                skippedCount: 1,
                lastErrorCode: nil
            )
        )
        let model = LibraryWorkspaceModel(
            service: service,
            review: review,
            localModelSuggestions: Self.makeStandardRuntime(
                client: FakeLocalModelSuggestionClient(result: .success([]))
            )
        )

        await model.enterReviewOverview()
        XCTAssertEqual(
            model.standardLibrarySuggestionJobActivity?.availableActions,
            [.pause, .cancel]
        )

        await model.applyStandardLibrarySuggestionAction(.pause)

        XCTAssertEqual(service.jobActivityActionCallCount, 1)
        XCTAssertEqual(model.standardLibrarySuggestionJobActivity?.id, jobID)
        XCTAssertEqual(model.standardLibrarySuggestionJobActivity?.state, .paused)
        XCTAssertEqual(
            model.standardLibrarySuggestionJobActivity?.availableActions,
            [.resume, .cancel]
        )
    }

    func testReviewOverviewImmediatelyRetriesRetryablePersonalLibrarySuggestionJob() async {
        let jobID = UUID()
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: UUID(),
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [],
            jobActivityItems: [
                JobActivityItem(
                    id: jobID,
                    kind: .personalizationSuggestions,
                    state: .retryableFailed,
                    controlRequest: .none,
                    progress: JobProgress(completed: 4, total: 20)
                ),
            ]
        )
        let review = FakePersonalizationReviewPort(
            personalLibraryJob: PersonalLibrarySuggestionJobProjection(
                id: jobID,
                state: .retryableFailed,
                checkedCount: 4,
                totalCount: 20,
                suggestedCount: 2,
                skippedCount: 1,
                lastErrorCode: .interrupted
            )
        )
        let model = LibraryWorkspaceModel(
            service: service,
            review: review,
            localModelSuggestions: Self.makeStandardRuntime(
                client: FakeLocalModelSuggestionClient(result: .success([]))
            )
        )

        await model.enterReviewOverview()

        XCTAssertEqual(
            model.personalLibrarySuggestionJobActivity?.availableActions,
            [.resume, .cancel]
        )

        await model.applyPersonalLibrarySuggestionAction(.resume)

        XCTAssertEqual(service.jobActivityActionCallCount, 1)
        XCTAssertEqual(model.personalLibrarySuggestionJobActivity?.id, jobID)
        XCTAssertEqual(model.personalLibrarySuggestionJobActivity?.state, .pending)
        XCTAssertEqual(
            model.personalLibrarySuggestionJobActivity?.availableActions,
            [.pause, .cancel]
        )
    }

    func testPersonalLibraryScanEnqueueDoesNotDownloadCloudOnlyAssets() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "cloud-only-personal.jpg")
        let tag = TagListItem(id: UUID(), displayName: "旅行", state: .active)
        let capability = Self.makePersonalCapability(tagIDs: [tag.id])
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                kind: .photos,
                displayName: "Apple Photos",
                state: .active
            ),
            reconciledItems: [asset],
            tags: [tag],
            initialItems: [asset],
            startsConnected: true,
            previewError: .cloudOnly
        )
        let review = FakePersonalizationReviewPort()
        let client = FakeLocalModelSuggestionClient(
            result: .success([]),
            personalCapability: .available(capability)
        )
        let model = LibraryWorkspaceModel(
            service: service,
            review: review,
            localModelSuggestions: Self.makeStandardRuntime(client: client)
        )
        await model.start()

        await model.generatePersonalLibrarySuggestions()

        XCTAssertEqual(
            model.personalLibrarySuggestionState,
            .waiting(checked: 0, suggested: 0, skipped: 0)
        )
        XCTAssertEqual(client.callCount, 0)
        XCTAssertEqual(service.previewLoadCallCount, 0)
        XCTAssertEqual(service.cloudPreviewDownloadCallCount, 0)
        XCTAssertEqual(review.enqueuedPersonalCapability, capability)
    }

    func testReviewOverviewEnqueuesStandardLibraryScanWithoutForegroundImageReads() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "standard-library.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset],
            startsConnected: true,
            previewError: .cloudOnly
        )
        let review = FakePersonalizationReviewPort()
        let client = FakeLocalModelSuggestionClient(result: .success([]))
        let model = LibraryWorkspaceModel(
            service: service,
            review: review,
            localModelSuggestions: Self.makeStandardRuntime(client: client)
        )
        await model.start()

        await model.generateStandardLibrarySuggestions()

        XCTAssertEqual(client.standardCapabilityCallCount, 1)
        XCTAssertEqual(
            model.standardLibrarySuggestionState,
            .waiting(checked: 0, suggested: 0, skipped: 0)
        )
        XCTAssertEqual(service.standardOntologyInstallCallCount, 1)
        XCTAssertEqual(
            review.enqueuedStandardTarget,
            StandardModelSuggestionTarget(
                standardPackID: "imageall-public-fixture",
                standardPackRevision: "pack-v1"
            )
        )
        XCTAssertEqual(service.previewLoadCallCount, 0)
        XCTAssertEqual(service.cloudPreviewDownloadCallCount, 0)
    }

    func testUnavailableStandardCapabilityDoesNotInstallOrEnqueueLibraryScan() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "standard-unavailable.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset],
            startsConnected: true
        )
        let review = FakePersonalizationReviewPort()
        let client = FakeLocalModelSuggestionClient(
            result: .success([]),
            standardCapability: .unavailable
        )
        let model = LibraryWorkspaceModel(
            service: service,
            review: review,
            localModelSuggestions: Self.makeStandardRuntime(client: client)
        )
        await model.start()

        await model.generateStandardLibrarySuggestions()

        XCTAssertEqual(client.standardCapabilityCallCount, 1)
        XCTAssertEqual(model.standardLibrarySuggestionState, .serviceUnavailable)
        XCTAssertEqual(service.standardOntologyInstallCallCount, 0)
        XCTAssertNil(review.enqueuedStandardTarget)
        XCTAssertEqual(service.previewLoadCallCount, 0)
        XCTAssertEqual(service.cloudPreviewDownloadCallCount, 0)
    }

    func testUnavailablePersonalBundleInvalidatesPersistedPersonalSuggestions() async {
        let sourceID = UUID()
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [],
            startsConnected: true
        )
        let review = FakePersonalizationReviewPort()
        let client = FakeLocalModelSuggestionClient(result: .success([]))
        let model = LibraryWorkspaceModel(
            service: service,
            review: review,
            localModelSuggestions: Self.makeStandardRuntime(client: client)
        )
        await model.start()

        await model.generatePersonalLibrarySuggestions()

        XCTAssertEqual(model.personalLibrarySuggestionState, .personalUnavailable)
        XCTAssertEqual(review.personalSuggestionInvalidationCallCount, 1)
        XCTAssertEqual(client.callCount, 0)
        XCTAssertEqual(service.previewLoadCallCount, 0)
    }

    func testPersonalLibraryScanFreezesCapabilityWithoutForegroundRecheck() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "bundle-change.jpg")
        let tag = TagListItem(id: UUID(), displayName: "旅行", state: .active)
        let initialCapability = Self.makePersonalCapability(tagIDs: [tag.id])
        let changedCapability = PersonalModelSuggestionCapability(
            target: PersonalModelSuggestionTarget(
                catalogScopeID: initialCapability.target.catalogScopeID,
                bundleID: initialCapability.target.bundleID,
                bundleRevision: "bundle-v2",
                provider: initialCapability.target.provider,
                modelID: initialCapability.target.modelID,
                modelRevision: initialCapability.target.modelRevision,
                preprocessingRevision: initialCapability.target.preprocessingRevision,
                elementCount: initialCapability.target.elementCount,
                labelVocabularyRevision: initialCapability.target.labelVocabularyRevision,
                weightsSHA256: String(repeating: "c", count: 64),
                policyRevision: initialCapability.target.policyRevision
            ),
            tagIDs: initialCapability.tagIDs
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            tags: [tag],
            initialItems: [asset],
            startsConnected: true,
            previewData: Data("bundle-change-preview".utf8)
        )
        let review = FakePersonalizationReviewPort()
        let client = FakeLocalModelSuggestionClient(
            result: .success([Self.makePersonalSuggestion(tagID: tag.id)]),
            personalCapabilities: [
                .available(initialCapability),
                .available(changedCapability),
            ]
        )
        let model = LibraryWorkspaceModel(
            service: service,
            review: review,
            localModelSuggestions: Self.makeStandardRuntime(client: client)
        )
        await model.start()

        await model.generatePersonalLibrarySuggestions()

        XCTAssertEqual(
            model.personalLibrarySuggestionState,
            .waiting(checked: 0, suggested: 0, skipped: 0)
        )
        XCTAssertEqual(review.enqueuedPersonalCapability, initialCapability)
        XCTAssertEqual(client.personalCapabilityCallCount, 1)
        XCTAssertEqual(client.callCount, 0)
        XCTAssertEqual(service.mutateTagCallCount, 0)
    }

    func testUserTriggeredPersonalRebuildPublishesOnlyVersionedManualSnapshot() async throws {
        let sourceID = UUID()
        let tagID = UUID(uuidString: "2C000000-0000-4000-8000-000000000001")!
        let archivedTagID = UUID(uuidString: "2C000000-0000-4000-8000-000000000002")!
        let assetIDs = (1 ... 4).map { index in
            UUID(uuidString: String(format: "2D000000-0000-4000-8000-%012d", index))!
        }
        let decisions = Self.makePersonalTrainingDecisions(
            tagID: tagID,
            assetIDs: assetIDs
        )
        let tag = TagListItem(id: tagID, displayName: "旅行", state: .active)
        let items = assetIDs.map { assetID in
            AssetGridItemProjection(
                assetID: assetID,
                sourceID: sourceID,
                sourceDisplayName: "Fixture",
                sourceState: .active,
                relativePath: "\(assetID).jpg",
                fileName: "\(assetID).jpg",
                mediaType: "public.jpeg",
                mediaCreatedAtMs: 1,
                mediaModifiedAtMs: 1,
                width: 32,
                height: 32,
                availability: .available,
                contentRevision: 1,
                acceptedTagCount: 0,
                rejectedTagCount: 0
            )
        }
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: items,
            tags: [
                tag,
                TagListItem(id: archivedTagID, displayName: "旧标签", state: .archived),
            ],
            initialItems: items,
            startsConnected: true,
            previewData: Data("personal-training-preview".utf8)
        )
        let snapshot = PersonalTrainingSnapshot(
            catalogScopeID: "catalog-fixture",
            personalTagIDs: [tagID],
            decisions: decisions
        )
        let review = FakePersonalizationReviewPort(trainingSnapshot: snapshot)
        let encoder = PersonalTrainingEncoderIdentity(
            provider: "dinov2",
            modelID: "facebook/dinov2-small",
            modelRevision: "model-v1",
            preprocessingRevision: "preprocessing-v1",
            elementCount: 2
        )
        let rebuiltCapability = PersonalModelSuggestionCapability(
            target: PersonalModelSuggestionTarget(
                catalogScopeID: "catalog-fixture",
                bundleID: PersonalSuggestionMethod.linearHeadBundleID,
                bundleRevision: "bundle-v2",
                provider: encoder.provider,
                modelID: encoder.modelID,
                modelRevision: encoder.modelRevision,
                preprocessingRevision: encoder.preprocessingRevision,
                elementCount: encoder.elementCount,
                labelVocabularyRevision: String(repeating: "c", count: 64),
                weightsSHA256: String(repeating: "d", count: 64),
                policyRevision: "personal-policy-v1"
            ),
            tagIDs: [tagID]
        )
        let existingCapability = PersonalModelSuggestionCapability(
            target: PersonalModelSuggestionTarget(
                catalogScopeID: "catalog-fixture",
                bundleID: PersonalSuggestionMethod.linearHeadBundleID,
                bundleRevision: "bundle-v1",
                provider: encoder.provider,
                modelID: encoder.modelID,
                modelRevision: encoder.modelRevision,
                preprocessingRevision: encoder.preprocessingRevision,
                elementCount: encoder.elementCount,
                labelVocabularyRevision: String(repeating: "a", count: 64),
                weightsSHA256: String(repeating: "b", count: 64),
                policyRevision: "personal-policy-v1"
            ),
            tagIDs: [tagID, archivedTagID]
        )
        let client = FakeLocalModelSuggestionClient(
            result: .success([]),
            personalCapabilities: [
                .available(existingCapability),
                .available(rebuiltCapability),
            ],
            embeddingResult: .success(
                PersonalTrainingEmbedding(encoder: encoder, values: [0.25, -0.5])
            ),
            rebuildResult: .success(rebuiltCapability)
        )
        let model = LibraryWorkspaceModel(
            service: service,
            review: review,
            localModelSuggestions: Self.makeStandardRuntime(client: client)
        )
        await model.start()

        await model.rebuildPersonalModel()

        let published = try XCTUnwrap(client.lastRebuildSnapshot)
        XCTAssertEqual(
            client.lastExpectedActiveBundle,
            PersonalModelActiveBundleIdentity(
                bundleRevision: "bundle-v1",
                weightsSHA256: String(repeating: "b", count: 64)
            )
        )
        XCTAssertEqual(client.embeddingCallCount, 4)
        let expectedEmbeddingCacheKeys: [PersonalTrainingEmbeddingCacheKey?] = assetIDs.map {
            PersonalTrainingEmbeddingCacheKey(
                catalogScopeID: "catalog-fixture",
                assetID: $0,
                contentRevision: 1
            )
        }
        XCTAssertEqual(client.embeddingCacheKeys, expectedEmbeddingCacheKeys)
        XCTAssertEqual(client.rebuildCallCount, 1)
        XCTAssertEqual(client.personalCapabilityCallCount, 2)
        XCTAssertEqual(published.catalogScopeID, "catalog-fixture")
        XCTAssertEqual(published.encoder, encoder)
        XCTAssertEqual(published.personalTagIDs, [tagID])
        XCTAssertEqual(published.decisions, decisions)
        XCTAssertEqual(Set(published.embeddings.map(\.assetID)), Set(assetIDs))
        XCTAssertEqual(published.embeddings.map(\.contentRevision), [1, 1, 1, 1])
        XCTAssertTrue(Self.isLowercaseSHA256(published.decisionSnapshotRevision))
        XCTAssertTrue(Self.isLowercaseSHA256(published.labelVocabularyRevision))
        XCTAssertFalse(model.isRebuildingPersonalModel)
        XCTAssertEqual(
            model.notice,
            .personalModelRebuildCompleted(tagCount: 1, sampleCount: 4)
        )
    }

    func testUserTriggeredPersonalRebuildUsesTheAppRuntimeWithoutLoopback() async {
        let tagID = UUID()
        let assetIDs = (0..<4).map { _ in UUID() }
        let snapshot = PersonalTrainingSnapshot(
            catalogScopeID: UUID().uuidString.lowercased(),
            personalTagIDs: [tagID],
            decisions: Self.makePersonalTrainingDecisions(
                tagID: tagID,
                assetIDs: assetIDs
            )
        )
        let rebuilder = FakeAppPersonalModelRebuilder(
            result: .success(
                AppPersonalLinearHeadIdentity(
                    catalogScopeID: snapshot.catalogScopeID,
                    decisionSnapshotRevision: String(repeating: "1", count: 64),
                    labelVocabularyRevision: String(repeating: "2", count: 64),
                    encoderIdentity: AppCoreMLModelIdentity(
                        provider: "dinov2",
                        modelID: "facebook/dinov2-small",
                        modelRevision: "model-v1",
                        preprocessingRevision: "preprocessing-v1",
                        embeddingSemantics: "dinov2-cls-token",
                        postprocessingRevision: "raw-float32-v1",
                        elementType: "float32",
                        elementCount: 384,
                        sourceModelSHA256: String(repeating: "3", count: 64),
                        artifactSHA256: String(repeating: "4", count: 64),
                        manifestSHA256: String(repeating: "5", count: 64),
                        licenseID: "Apache-2.0",
                        licenseSHA256: String(repeating: "6", count: 64)
                    ),
                    personalTagIDs: [tagID],
                    weightsSHA256: String(repeating: "7", count: 64)
                )
            )
        )
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: UUID(),
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: [],
                tags: [TagListItem(id: tagID, displayName: "旅行", state: .active)]
            ),
            review: FakePersonalizationReviewPort(trainingSnapshot: snapshot),
            appPersonalModelRebuilder: rebuilder
        )

        XCTAssertTrue(model.supportsPersonalModelRebuild)
        await model.start()
        await model.toggleIncludedTagFilter(tagID)
        await model.rebuildPersonalModel()

        let rebuildCallCount = await rebuilder.callCount()
        XCTAssertEqual(rebuildCallCount, 1)
        XCTAssertEqual(
            model.notice,
            // makePersonalTrainingDecisions seeds 2 accepted + 2 rejected; training uses accepted only.
            .personalModelRebuildCompleted(tagCount: 1, sampleCount: 2)
        )
        XCTAssertFalse(model.isRebuildingPersonalModel)
    }

    func testAppPersonalRebuildCacheMissLeavesBrowsingAndManualTagsAvailable() async {
        let sourceID = UUID()
        let assetA = Self.makeAsset(sourceID: sourceID, fileName: "cached-miss-a.jpg")
        let assetB = Self.makeAsset(sourceID: sourceID, fileName: "cached-miss-b.jpg")
        let tag = TagListItem(id: UUID(), displayName: "旅行", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [assetA, assetB],
            tags: [tag],
            initialItems: [assetA, assetB],
            startsConnected: true
        )
        let rebuilder = FakeAppPersonalModelRebuilder(
            result: .failure(AppPersonalModelRebuildError.embeddingUnavailable)
        )
        let model = LibraryWorkspaceModel(
            service: service,
            review: FakePersonalizationReviewPort(
                trainingSnapshot: PersonalTrainingSnapshot(
                    catalogScopeID: UUID().uuidString.lowercased(),
                    personalTagIDs: [tag.id],
                    decisions: [
                        PersonalTrainingDecision(
                            assetID: assetA.assetID,
                            contentRevision: 1,
                            tagID: tag.id,
                            state: .manualAccepted
                        ),
                        PersonalTrainingDecision(
                            assetID: assetB.assetID,
                            contentRevision: 1,
                            tagID: tag.id,
                            state: .manualAccepted
                        ),
                    ]
                )
            ),
            appPersonalModelRebuilder: rebuilder
        )
        await model.start()
        await model.toggleIncludedTagFilter(tag.id)

        await model.rebuildPersonalModel()

        XCTAssertEqual(Set(model.items.map(\.assetID)), [assetA.assetID, assetB.assetID])
        XCTAssertEqual(model.tags.map(\.id), [tag.id])
        XCTAssertEqual(service.mutateTagCallCount, 0)
        XCTAssertEqual(model.notice, .personalModelRebuildCacheUnavailable)
        XCTAssertFalse(model.isRebuildingPersonalModel)
    }

    func testAppPersonalRebuildRequiresIncludedTagFilter() async {
        let sourceID = UUID()
        let tagID = UUID()
        let assetIDs = [UUID(), UUID()]
        let tag = TagListItem(id: tagID, displayName: "旅行", state: .active)
        let assets = assetIDs.enumerated().map { index, assetID in
            Self.makeAsset(sourceID: sourceID, assetID: assetID, fileName: "asset-\(index).png")
        }
        let snapshot = PersonalTrainingSnapshot(
            catalogScopeID: UUID().uuidString.lowercased(),
            personalTagIDs: [tagID],
            decisions: assetIDs.map { assetID in
                PersonalTrainingDecision(
                    assetID: assetID,
                    contentRevision: 1,
                    tagID: tagID,
                    state: .manualAccepted
                )
            }
        )
        let rebuilder = FakeAppPersonalModelRebuilder(
            result: .success(
                AppPersonalLinearHeadIdentity(
                    catalogScopeID: snapshot.catalogScopeID,
                    decisionSnapshotRevision: String(repeating: "1", count: 64),
                    labelVocabularyRevision: String(repeating: "2", count: 64),
                    encoderIdentity: AppCoreMLModelIdentity(
                        provider: "dinov2",
                        modelID: "facebook/dinov2-small",
                        modelRevision: "model-v1",
                        preprocessingRevision: "preprocessing-v1",
                        embeddingSemantics: "dinov2-cls-token",
                        postprocessingRevision: "raw-float32-v1",
                        elementType: "float32",
                        elementCount: 384,
                        sourceModelSHA256: String(repeating: "3", count: 64),
                        artifactSHA256: String(repeating: "4", count: 64),
                        manifestSHA256: String(repeating: "5", count: 64),
                        licenseID: "Apache-2.0",
                        licenseSHA256: String(repeating: "6", count: 64)
                    ),
                    personalTagIDs: [tagID],
                    weightsSHA256: String(repeating: "7", count: 64)
                )
            )
        )
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: assets,
                tags: [tag],
                initialItems: assets,
                startsConnected: true
            ),
            review: FakePersonalizationReviewPort(trainingSnapshot: snapshot),
            appPersonalModelRebuilder: rebuilder
        )
        await model.start()
        XCTAssertTrue(model.selectedTagFilterIDs.isEmpty)

        await model.rebuildPersonalModel()

        let rebuildCallCount = await rebuilder.callCount()
        XCTAssertEqual(rebuildCallCount, 0)
        XCTAssertEqual(model.notice, .personalModelRebuildTagSelectionRequired)
        XCTAssertFalse(model.isRebuildingPersonalModel)
    }

    func testAppPersonalRebuildUsesAcceptedTagsOnSelectedAssetsOnly() async {
        let sourceID = UUID()
        let selectedTagID = UUID()
        let ignoredTagID = UUID()
        let selectedAssetIDs = [UUID(), UUID()]
        let historicalOnlyAssetID = UUID()
        let selectedAssets = selectedAssetIDs.enumerated().map { index, assetID in
            Self.makeAsset(
                sourceID: sourceID,
                assetID: assetID,
                fileName: "selected-\(index).png"
            )
        }
        let historicalOnlyAsset = Self.makeAsset(
            sourceID: sourceID,
            assetID: historicalOnlyAssetID,
            fileName: "historical-only.png"
        )
        let allAssets = selectedAssets + [historicalOnlyAsset]
        let selectedTag = TagListItem(id: selectedTagID, displayName: "板栗", state: .active)
        let ignoredTag = TagListItem(id: ignoredTagID, displayName: "新疆", state: .active)
        let previewData = Data("program-generated-selected-preview".utf8)
        let snapshot = PersonalTrainingSnapshot(
            catalogScopeID: UUID().uuidString.lowercased(),
            personalTagIDs: [selectedTagID, ignoredTagID],
            decisions: (selectedAssetIDs + [historicalOnlyAssetID]).flatMap { assetID in
                [
                    PersonalTrainingDecision(
                        assetID: assetID,
                        contentRevision: 1,
                        tagID: selectedTagID,
                        state: .manualAccepted
                    ),
                    PersonalTrainingDecision(
                        assetID: assetID,
                        contentRevision: 1,
                        tagID: ignoredTagID,
                        state: .manualAccepted
                    ),
                ]
            }
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: allAssets,
            tags: [selectedTag, ignoredTag],
            initialItems: allAssets,
            startsConnected: true,
            previewData: previewData
        )
        let cache = FakeSelectedAssetEmbeddingCache()
        let rebuilder = FakeAppPersonalModelRebuilder(
            result: .success(
                AppPersonalLinearHeadIdentity(
                    catalogScopeID: snapshot.catalogScopeID,
                    decisionSnapshotRevision: String(repeating: "1", count: 64),
                    labelVocabularyRevision: String(repeating: "2", count: 64),
                    encoderIdentity: AppCoreMLModelIdentity(
                        provider: "dinov2",
                        modelID: "facebook/dinov2-small",
                        modelRevision: "model-v1",
                        preprocessingRevision: "preprocessing-v1",
                        embeddingSemantics: "dinov2-cls-token",
                        postprocessingRevision: "raw-float32-v1",
                        elementType: "float32",
                        elementCount: 384,
                        sourceModelSHA256: String(repeating: "3", count: 64),
                        artifactSHA256: String(repeating: "4", count: 64),
                        manifestSHA256: String(repeating: "5", count: 64),
                        licenseID: "Apache-2.0",
                        licenseSHA256: String(repeating: "6", count: 64)
                    ),
                    personalTagIDs: [selectedTagID],
                    weightsSHA256: String(repeating: "7", count: 64)
                )
            )
        )
        let model = LibraryWorkspaceModel(
            service: service,
            review: FakePersonalizationReviewPort(trainingSnapshot: snapshot),
            appPersonalModelRebuilder: rebuilder,
            selectedAssetEmbeddingCache: cache
        )
        await model.start()
        await model.toggleIncludedTagFilter(selectedTagID)
        await model.selectAssets(Set(selectedAssetIDs))

        await model.rebuildPersonalModel()

        let requests = await cache.requests()
        XCTAssertEqual(Set(requests.map(\.assetID)), Set(selectedAssetIDs))
        XCTAssertFalse(requests.map(\.assetID).contains(historicalOnlyAssetID))
        XCTAssertEqual(service.previewLoadCallCount, 2)
        let rebuildSnapshots = await rebuilder.snapshots()
        XCTAssertEqual(rebuildSnapshots.count, 1)
        XCTAssertEqual(rebuildSnapshots[0].personalTagIDs, [selectedTagID])
        XCTAssertFalse(rebuildSnapshots[0].decisions.contains { $0.tagID == ignoredTagID })
        XCTAssertEqual(
            Set(rebuildSnapshots[0].decisions.map(\.assetID)),
            Set(selectedAssetIDs)
        )
        XCTAssertEqual(
            model.notice,
            .personalModelRebuildCompleted(tagCount: 1, sampleCount: 2)
        )
        XCTAssertFalse(model.isRebuildingPersonalModel)
    }

    func testAppPersonalRebuildWithoutSelectionUsesHistoricalAcceptedSamples() async {
        let sourceID = UUID()
        let tagID = UUID()
        let historicalAssetIDs = [UUID(), UUID()]
        let historicalAssets = historicalAssetIDs.enumerated().map { index, assetID in
            Self.makeAsset(
                sourceID: sourceID,
                assetID: assetID,
                fileName: "historical-\(index).png"
            )
        }
        let tag = TagListItem(id: tagID, displayName: "旅行", state: .active)
        let previewData = Data("program-generated-historical-preview".utf8)
        let snapshot = PersonalTrainingSnapshot(
            catalogScopeID: UUID().uuidString.lowercased(),
            personalTagIDs: [tagID],
            decisions: historicalAssetIDs.map { assetID in
                PersonalTrainingDecision(
                    assetID: assetID,
                    contentRevision: 1,
                    tagID: tagID,
                    state: .manualAccepted
                )
            }
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: historicalAssets,
            tags: [tag],
            initialItems: historicalAssets,
            startsConnected: true,
            previewData: previewData
        )
        let cache = FakeSelectedAssetEmbeddingCache()
        let rebuilder = FakeAppPersonalModelRebuilder(
            result: .success(
                AppPersonalLinearHeadIdentity(
                    catalogScopeID: snapshot.catalogScopeID,
                    decisionSnapshotRevision: String(repeating: "1", count: 64),
                    labelVocabularyRevision: String(repeating: "2", count: 64),
                    encoderIdentity: AppCoreMLModelIdentity(
                        provider: "dinov2",
                        modelID: "facebook/dinov2-small",
                        modelRevision: "model-v1",
                        preprocessingRevision: "preprocessing-v1",
                        embeddingSemantics: "dinov2-cls-token",
                        postprocessingRevision: "raw-float32-v1",
                        elementType: "float32",
                        elementCount: 384,
                        sourceModelSHA256: String(repeating: "3", count: 64),
                        artifactSHA256: String(repeating: "4", count: 64),
                        manifestSHA256: String(repeating: "5", count: 64),
                        licenseID: "Apache-2.0",
                        licenseSHA256: String(repeating: "6", count: 64)
                    ),
                    personalTagIDs: [tagID],
                    weightsSHA256: String(repeating: "7", count: 64)
                )
            )
        )
        let model = LibraryWorkspaceModel(
            service: service,
            review: FakePersonalizationReviewPort(trainingSnapshot: snapshot),
            appPersonalModelRebuilder: rebuilder,
            selectedAssetEmbeddingCache: cache
        )
        await model.start()
        await model.toggleIncludedTagFilter(tagID)
        XCTAssertTrue(model.selectedAssetIDs.isEmpty)

        await model.rebuildPersonalModel()

        let requests = await cache.requests()
        XCTAssertEqual(Set(requests.map(\.assetID)), Set(historicalAssetIDs))
        let rebuildSnapshots = await rebuilder.snapshots()
        XCTAssertEqual(rebuildSnapshots.count, 1)
        XCTAssertEqual(
            Set(rebuildSnapshots[0].decisions.map(\.assetID)),
            Set(historicalAssetIDs)
        )
        XCTAssertEqual(
            model.notice,
            .personalModelRebuildCompleted(tagCount: 1, sampleCount: 2)
        )
    }

    func testAppPersonalRebuildSelectedAssetsWithoutEnoughAcceptedTagsStayNotReady() async {
        let sourceID = UUID()
        let tagID = UUID()
        let selectedAssetID = UUID()
        let historicalAssetIDs = [UUID(), UUID()]
        let selectedAsset = Self.makeAsset(
            sourceID: sourceID,
            assetID: selectedAssetID,
            fileName: "selected-one.png"
        )
        let historicalAssets = historicalAssetIDs.enumerated().map { index, assetID in
            Self.makeAsset(
                sourceID: sourceID,
                assetID: assetID,
                fileName: "historical-\(index).png"
            )
        }
        let tag = TagListItem(id: tagID, displayName: "旅行", state: .active)
        let snapshot = PersonalTrainingSnapshot(
            catalogScopeID: UUID().uuidString.lowercased(),
            personalTagIDs: [tagID],
            decisions: (historicalAssetIDs + [selectedAssetID]).map { assetID in
                PersonalTrainingDecision(
                    assetID: assetID,
                    contentRevision: 1,
                    tagID: tagID,
                    state: .manualAccepted
                )
            }
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: historicalAssets + [selectedAsset],
            tags: [tag],
            initialItems: historicalAssets + [selectedAsset],
            startsConnected: true
        )
        let rebuilder = FakeAppPersonalModelRebuilder(
            result: .success(
                AppPersonalLinearHeadIdentity(
                    catalogScopeID: snapshot.catalogScopeID,
                    decisionSnapshotRevision: String(repeating: "1", count: 64),
                    labelVocabularyRevision: String(repeating: "2", count: 64),
                    encoderIdentity: AppCoreMLModelIdentity(
                        provider: "dinov2",
                        modelID: "facebook/dinov2-small",
                        modelRevision: "model-v1",
                        preprocessingRevision: "preprocessing-v1",
                        embeddingSemantics: "dinov2-cls-token",
                        postprocessingRevision: "raw-float32-v1",
                        elementType: "float32",
                        elementCount: 384,
                        sourceModelSHA256: String(repeating: "3", count: 64),
                        artifactSHA256: String(repeating: "4", count: 64),
                        manifestSHA256: String(repeating: "5", count: 64),
                        licenseID: "Apache-2.0",
                        licenseSHA256: String(repeating: "6", count: 64)
                    ),
                    personalTagIDs: [tagID],
                    weightsSHA256: String(repeating: "7", count: 64)
                )
            )
        )
        let model = LibraryWorkspaceModel(
            service: service,
            review: FakePersonalizationReviewPort(trainingSnapshot: snapshot),
            appPersonalModelRebuilder: rebuilder
        )
        await model.start()
        await model.toggleIncludedTagFilter(tagID)
        await model.selectAsset(selectedAssetID)

        await model.rebuildPersonalModel()

        let rebuildCallCount = await rebuilder.callCount()
        XCTAssertEqual(rebuildCallCount, 0)
        XCTAssertEqual(model.notice, .personalModelRebuildNotReady)
    }

    func testAppPersonalMultiTagRebuildTrainsReadyTagsIndependentlyAndSkipsUnready() async {
        let sourceID = UUID()
        let readyTagID = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let unreadyTagID = UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!
        let secondReadyTagID = UUID(uuidString: "cccccccc-cccc-4ccc-8ccc-cccccccccccc")!
        let readyAssets = [
            UUID(uuidString: "11111111-1111-4111-8111-111111111111")!,
            UUID(uuidString: "22222222-2222-4222-8222-222222222222")!,
        ]
        let unreadyAsset = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
        let secondReadyAssets = [
            UUID(uuidString: "44444444-4444-4444-8444-444444444444")!,
            UUID(uuidString: "55555555-5555-4555-8555-555555555555")!,
        ]
        let items = (readyAssets + [unreadyAsset] + secondReadyAssets).enumerated().map { index, assetID in
            Self.makeAsset(
                sourceID: sourceID,
                assetID: assetID,
                fileName: "multi-\(index).png"
            )
        }
        let catalogScopeID = UUID().uuidString.lowercased()
        let snapshot = PersonalTrainingSnapshot(
            catalogScopeID: catalogScopeID,
            personalTagIDs: [readyTagID, unreadyTagID, secondReadyTagID],
            decisions: [
                PersonalTrainingDecision(
                    assetID: readyAssets[0],
                    contentRevision: 1,
                    tagID: readyTagID,
                    state: .manualAccepted
                ),
                PersonalTrainingDecision(
                    assetID: readyAssets[1],
                    contentRevision: 1,
                    tagID: readyTagID,
                    state: .manualAccepted
                ),
                PersonalTrainingDecision(
                    assetID: unreadyAsset,
                    contentRevision: 1,
                    tagID: unreadyTagID,
                    state: .manualAccepted
                ),
                PersonalTrainingDecision(
                    assetID: secondReadyAssets[0],
                    contentRevision: 1,
                    tagID: secondReadyTagID,
                    state: .manualAccepted
                ),
                PersonalTrainingDecision(
                    assetID: secondReadyAssets[1],
                    contentRevision: 1,
                    tagID: secondReadyTagID,
                    state: .manualAccepted
                ),
            ]
        )
        let encoderIdentity = AppCoreMLModelIdentity(
            provider: "dinov2",
            modelID: "facebook/dinov2-small",
            modelRevision: "model-v1",
            preprocessingRevision: "preprocessing-v1",
            embeddingSemantics: "dinov2-cls-token",
            postprocessingRevision: "raw-float32-v1",
            elementType: "float32",
            elementCount: 384,
            sourceModelSHA256: String(repeating: "3", count: 64),
            artifactSHA256: String(repeating: "4", count: 64),
            manifestSHA256: String(repeating: "5", count: 64),
            licenseID: "Apache-2.0",
            licenseSHA256: String(repeating: "6", count: 64)
        )
        let rebuilder = FakeAppPersonalModelRebuilder(
            result: .success(
                AppPersonalLinearHeadIdentity(
                    catalogScopeID: catalogScopeID,
                    decisionSnapshotRevision: String(repeating: "1", count: 64),
                    labelVocabularyRevision: String(repeating: "2", count: 64),
                    encoderIdentity: encoderIdentity,
                    personalTagIDs: [readyTagID],
                    weightsSHA256: String(repeating: "7", count: 64)
                )
            )
        )
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: items,
                tags: [
                    TagListItem(id: readyTagID, displayName: "板栗", state: .active),
                    TagListItem(id: unreadyTagID, displayName: "旅行", state: .active),
                    TagListItem(id: secondReadyTagID, displayName: "猫", state: .active),
                ],
                initialItems: items,
                startsConnected: true
            ),
            review: FakePersonalizationReviewPort(trainingSnapshot: snapshot),
            appPersonalModelRebuilder: rebuilder
        )
        await model.start()

        await model.rebuildPersonalModel(
            tagIDs: Set([readyTagID, unreadyTagID, secondReadyTagID]),
            assetIDs: []
        )

        let rebuildCallCount = await rebuilder.callCount()
        let snapshots = await rebuilder.snapshots()
        XCTAssertEqual(rebuildCallCount, 2)
        XCTAssertEqual(
            snapshots.map(\.personalTagIDs),
            [[readyTagID], [secondReadyTagID]],
            "每次只提交一个标签，并按稳定顺序串行完成后再进入下一个"
        )
        XCTAssertEqual(
            model.notice,
            .personalModelRebuildCompleted(tagCount: 2, sampleCount: 4)
        )
    }

    func testAppPersonalSampleSuggestionsPersistsEachTagCapabilityIndependently() async {
        let sourceID = UUID()
        let tagA = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let tagB = UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "sample-multi.png")
        let candidate = PersonalSuggestionCandidate(
            assetID: asset.assetID,
            contentRevision: asset.contentRevision
        )
        let capabilityA = PersonalModelSuggestionCapability(
            target: PersonalModelSuggestionTarget(
                catalogScopeID: "catalog-fixture",
                bundleID: AppPersonalSuggestionCapabilityMapper.bundleID,
                bundleRevision: String(repeating: "a", count: 64),
                provider: "dinov2",
                modelID: "facebook/dinov2-small",
                modelRevision: "fixture",
                preprocessingRevision: "fixture",
                elementCount: 1,
                labelVocabularyRevision: String(repeating: "b", count: 64),
                weightsSHA256: String(repeating: "c", count: 64),
                policyRevision: AppPersonalSuggestionCapabilityMapper.policyRevision
            ),
            tagIDs: [tagA]
        )
        let capabilityB = PersonalModelSuggestionCapability(
            target: PersonalModelSuggestionTarget(
                catalogScopeID: "catalog-fixture",
                bundleID: AppPersonalSuggestionCapabilityMapper.bundleID,
                bundleRevision: String(repeating: "d", count: 64),
                provider: "dinov2",
                modelID: "facebook/dinov2-small",
                modelRevision: "fixture",
                preprocessingRevision: "fixture",
                elementCount: 1,
                labelVocabularyRevision: String(repeating: "e", count: 64),
                weightsSHA256: String(repeating: "f", count: 64),
                policyRevision: AppPersonalSuggestionCapabilityMapper.policyRevision
            ),
            tagIDs: [tagB]
        )
        let review = FakePersonalizationReviewPort(personalCandidates: [candidate])
        let suggester = FakeAppPersonalSampleSuggester(
            batch: AppPersonalSampleSuggestionBatch(
                capabilities: [capabilityA, capabilityB],
                results: [
                    AppPersonalSampleSuggestionAssetResult(
                        candidate: candidate,
                        predictions: [
                            PersonalSuggestionPrediction(tagID: tagA, score: 1.25),
                            PersonalSuggestionPrediction(tagID: tagB, score: 0.75),
                        ]
                    ),
                ],
                skippedCount: 0
            )
        )
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: [asset],
                tags: [
                    TagListItem(id: tagA, displayName: "板栗", state: .active),
                    TagListItem(id: tagB, displayName: "旅行", state: .active),
                ],
                initialItems: [asset],
                startsConnected: true,
                previewData: Data("sample-preview".utf8)
            ),
            review: review,
            selectedAssetEmbeddingCache: FakeSelectedAssetEmbeddingCache(),
            appPersonalSampleSuggester: suggester
        )
        await model.start()

        await model.generateAppPersonalSampleSuggestions()

        XCTAssertEqual(review.activatedPersonalCapabilities, [capabilityA, capabilityB])
        XCTAssertEqual(review.personalSuggestionReplacements.count, 2)
        XCTAssertEqual(
            review.personalSuggestionReplacements.map(\.expectedCapability),
            [capabilityA, capabilityB]
        )
        XCTAssertEqual(
            review.personalSuggestionReplacements.map { $0.predictions.map(\.tagID) },
            [[tagA], [tagB]]
        )
    }

    func testAppPersonalSampleSuggestionsUsesLibraryCandidatesWhenNothingSelected() async {
        let sourceID = UUID()
        let tagID = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let assets = (0..<3).map { index in
            Self.makeAsset(sourceID: sourceID, fileName: "sample-\(index).png")
        }
        let candidates = assets.map {
            PersonalSuggestionCandidate(assetID: $0.assetID, contentRevision: $0.contentRevision)
        }
        let capability = PersonalModelSuggestionCapability(
            target: PersonalModelSuggestionTarget(
                catalogScopeID: "catalog-fixture",
                bundleID: AppPersonalSuggestionCapabilityMapper.bundleID,
                bundleRevision: String(repeating: "a", count: 64),
                provider: "dinov2",
                modelID: "facebook/dinov2-small",
                modelRevision: "fixture",
                preprocessingRevision: "fixture",
                elementCount: 1,
                labelVocabularyRevision: String(repeating: "b", count: 64),
                weightsSHA256: String(repeating: "c", count: 64),
                policyRevision: AppPersonalSuggestionCapabilityMapper.policyRevision
            ),
            tagIDs: [tagID]
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: assets,
            tags: [TagListItem(id: tagID, displayName: "旅行", state: .active)],
            initialItems: assets,
            startsConnected: true,
            previewData: Data("sample-preview".utf8)
        )
        let review = FakePersonalizationReviewPort(personalCandidates: candidates)
        let suggester = FakeAppPersonalSampleSuggester(
            batch: AppPersonalSampleSuggestionBatch(
                capability: capability,
                results: [
                    AppPersonalSampleSuggestionAssetResult(
                        candidate: candidates[0],
                        predictions: [PersonalSuggestionPrediction(tagID: tagID, score: 1.25)]
                    ),
                    AppPersonalSampleSuggestionAssetResult(
                        candidate: candidates[1],
                        predictions: [PersonalSuggestionPrediction(tagID: tagID, score: 0.75)]
                    ),
                ],
                skippedCount: 1
            )
        )
        let cache = FakeSelectedAssetEmbeddingCache()
        let model = LibraryWorkspaceModel(
            service: service,
            review: review,
            selectedAssetEmbeddingCache: cache,
            appPersonalSampleSuggester: suggester
        )
        await model.start()

        await model.generateAppPersonalSampleSuggestions()

        let requested = await suggester.requestedCandidates()
        XCTAssertEqual(requested, candidates)
        XCTAssertEqual(review.activatedPersonalCapability, capability)
        XCTAssertEqual(review.personalSuggestionReplacements.count, 2)
        XCTAssertEqual(
            model.notice,
            .personalSampleSuggestionsCompleted(checked: 3, suggested: 2, skipped: 1)
        )
        XCTAssertEqual(
            model.personalLibrarySuggestionState,
            .completed(checked: 3, suggested: 2, skipped: 1)
        )
        await model.refreshReviewState()
        XCTAssertEqual(
            model.personalLibrarySuggestionState,
            .completed(checked: 3, suggested: 2, skipped: 1)
        )
        XCTAssertTrue(model.supportsAppPersonalSampleSuggestions)
        XCTAssertTrue(model.usesAppPersonalSampleSuggestionsPath)
    }

    func testAppPersonalTagLibrarySuggestionsEnqueuesPersistentTopNJob() async {
        let sourceID = UUID()
        let tagID = UUID(uuidString: "dddddddd-dddd-4ddd-8ddd-dddddddddddd")!
        let candidates = (0..<5).map { index in
            PersonalSuggestionCandidate(
                assetID: UUID(),
                contentRevision: index + 1
            )
        }
        let assets = candidates.map {
            Self.makeAsset(sourceID: sourceID, assetID: $0.assetID, fileName: "\($0.assetID.uuidString).png")
        }
        let capability = PersonalModelSuggestionCapability(
            target: PersonalModelSuggestionTarget(
                catalogScopeID: "catalog-fixture",
                bundleID: AppPersonalSuggestionCapabilityMapper.bundleID,
                bundleRevision: String(repeating: "a", count: 64),
                provider: "dinov2",
                modelID: "facebook/dinov2-small",
                modelRevision: "fixture",
                preprocessingRevision: "fixture",
                elementCount: 1,
                labelVocabularyRevision: String(repeating: "b", count: 64),
                weightsSHA256: String(repeating: "c", count: 64),
                policyRevision: AppPersonalSuggestionCapabilityMapper.policyRevision
            ),
            tagIDs: [tagID]
        )
        let hits = [
            AppPersonalTagLibrarySuggestionHit(candidate: candidates[0], score: 3.0),
            AppPersonalTagLibrarySuggestionHit(candidate: candidates[1], score: 2.0),
        ]
        let overview = SuggestionTagOverview(
            id: tagID,
            displayName: "板栗",
            acceptedSampleCount: 4,
            rejectedSampleCount: 0,
            pendingSuggestionCount: 0,
            taskStatus: .ready,
            checkedCount: 0,
            totalCount: nil,
            skippedCount: 0,
            missingPositiveCount: 0,
            missingNegativeCount: 2,
            canGenerate: false,
            canUpdate: false,
            canGeneratePersonalModel: true,
            canReview: false,
            canPause: false,
            canResume: false,
            canCancel: false,
            activeJobID: nil
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: assets,
            tags: [TagListItem(id: tagID, displayName: "板栗", state: .active)],
            initialItems: assets,
            startsConnected: true,
            previewData: Data("tag-library-preview".utf8)
        )
        let review = FakePersonalizationReviewPort(
            overviews: [overview],
            personalCandidates: candidates
        )
        let suggester = FakeAppPersonalTagLibrarySuggester(
            batch: AppPersonalTagLibrarySuggestionBatch(
                tagID: tagID,
                capability: capability,
                hits: hits,
                checkedCount: candidates.count,
                aboveThresholdCount: 3,
                skippedCount: 1
            )
        )
        let model = LibraryWorkspaceModel(
            service: service,
            review: review,
            selectedAssetEmbeddingCache: FakeSelectedAssetEmbeddingCache(),
            appPersonalSampleSuggester: FakeAppPersonalSampleSuggester(
                batch: AppPersonalSampleSuggestionBatch(
                    capability: capability,
                    results: [],
                    skippedCount: 0
                )
            ),
            appPersonalTagLibrarySuggester: suggester
        )
        await model.start()
        await model.refreshReviewState()

        XCTAssertTrue(model.canGenerateAppPersonalTagLibrarySuggestions(for: overview))
        model.requestEnqueueSuggestions(
            tagID: tagID,
            displayName: "板栗",
            mode: .generate,
            method: .personalModel
        )
        let confirmed = await model.confirmPendingSuggestionEnqueue()

        XCTAssertTrue(confirmed)
        let requested = await suggester.requestedTagIDs()
        XCTAssertEqual(requested, [tagID])
        XCTAssertEqual(review.enqueuedPersonalCapability, capability)
        XCTAssertTrue(review.personalTagLibraryReplacements.isEmpty)
        XCTAssertNil(model.notice)
        XCTAssertEqual(
            model.personalLibrarySuggestionState,
            .waiting(checked: 0, suggested: 0, skipped: 0)
        )

        let adamWReview = FakePersonalizationReviewPort(
            overviews: [overview],
            personalCandidates: candidates
        )
        let adamWModel = LibraryWorkspaceModel(
            service: service,
            review: adamWReview,
            selectedAssetEmbeddingCache: FakeSelectedAssetEmbeddingCache(),
            appPersonalSampleSuggester: FakeAppPersonalSampleSuggester(
                batch: AppPersonalSampleSuggestionBatch(
                    capability: capability,
                    results: [],
                    skippedCount: 0
                )
            ),
            appPersonalAdamWTagLibrarySuggester: suggester
        )
        await adamWModel.start()
        await adamWModel.refreshReviewState()

        adamWModel.requestEnqueueSuggestions(
            tagID: tagID,
            displayName: "板栗",
            mode: .generate,
            method: .personalAdamW
        )
        let adamWConfirmed = await adamWModel.confirmPendingSuggestionEnqueue()

        XCTAssertTrue(adamWConfirmed)
        XCTAssertEqual(adamWReview.enqueuedPersonalCapability, capability)
        XCTAssertTrue(adamWReview.personalTagLibraryReplacements.isEmpty)
        XCTAssertNil(adamWModel.notice)
    }

    func testAppPersonalSampleSuggestionsPrefersCurrentSelectionUpToOneHundred() async {
        let sourceID = UUID()
        let tagID = UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!
        let assets = (0..<5).map { index in
            Self.makeAsset(sourceID: sourceID, fileName: "selected-\(index).png")
        }
        let libraryCandidates = [
            PersonalSuggestionCandidate(
                assetID: UUID(uuidString: "cccccccc-cccc-4ccc-8ccc-cccccccccccc")!,
                contentRevision: 9
            ),
        ]
        let capability = PersonalModelSuggestionCapability(
            target: PersonalModelSuggestionTarget(
                catalogScopeID: "catalog-fixture",
                bundleID: AppPersonalSuggestionCapabilityMapper.bundleID,
                bundleRevision: String(repeating: "d", count: 64),
                provider: "dinov2",
                modelID: "facebook/dinov2-small",
                modelRevision: "fixture",
                preprocessingRevision: "fixture",
                elementCount: 1,
                labelVocabularyRevision: String(repeating: "e", count: 64),
                weightsSHA256: String(repeating: "f", count: 64),
                policyRevision: AppPersonalSuggestionCapabilityMapper.policyRevision
            ),
            tagIDs: [tagID]
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: assets,
            tags: [TagListItem(id: tagID, displayName: "人像", state: .active)],
            initialItems: assets,
            startsConnected: true,
            previewData: Data("selected-preview".utf8)
        )
        let review = FakePersonalizationReviewPort(personalCandidates: libraryCandidates)
        let suggester = FakeAppPersonalSampleSuggester(
            batch: AppPersonalSampleSuggestionBatch(
                capability: capability,
                results: assets.prefix(2).map {
                    AppPersonalSampleSuggestionAssetResult(
                        candidate: PersonalSuggestionCandidate(
                            assetID: $0.assetID,
                            contentRevision: $0.contentRevision
                        ),
                        predictions: [PersonalSuggestionPrediction(tagID: tagID, score: 0.5)]
                    )
                },
                skippedCount: 0
            )
        )
        let cache = FakeSelectedAssetEmbeddingCache()
        let model = LibraryWorkspaceModel(
            service: service,
            review: review,
            selectedAssetEmbeddingCache: cache,
            appPersonalSampleSuggester: suggester
        )
        await model.start()
        await model.selectAssets(Set(assets.prefix(2).map(\.assetID)))

        await model.generateAppPersonalSampleSuggestions()

        let requested = await suggester.requestedCandidates()
        XCTAssertEqual(
            requested.map(\.assetID),
            assets.prefix(2).map(\.assetID)
        )
        XCTAssertEqual(review.personalSuggestionReplacements.count, 2)
        XCTAssertNotEqual(
            requested.map(\.assetID),
            libraryCandidates.map(\.assetID)
        )
    }

    func testExplicitSelectedAssetEmbeddingCacheReadsOnlyTheCurrentPreview() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(
            sourceID: sourceID,
            fileName: "selected-cache.png"
        )
        let tag = TagListItem(id: UUID(), displayName: "旅行", state: .active)
        let previewData = Data("program-generated-preview".utf8)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            tags: [tag],
            initialItems: [asset],
            startsConnected: true,
            previewData: previewData
        )
        let cache = FakeSelectedAssetEmbeddingCache()
        let model = LibraryWorkspaceModel(
            service: service,
            selectedAssetEmbeddingCache: cache
        )
        await model.start()
        await model.selectAsset(asset.assetID)

        await model.cacheSelectedAssetEmbedding()

        let requests = await cache.requests()
        XCTAssertEqual(
            requests,
            [
                SelectedAssetEmbeddingCacheRequest(
                    assetID: asset.assetID,
                    contentRevision: asset.contentRevision,
                    imageData: previewData
                ),
            ]
        )
        XCTAssertEqual(service.previewLoadCallCount, 1)
        XCTAssertEqual(model.notice, .selectedAssetEmbeddingCached)
        XCTAssertFalse(model.isCachingSelectedAssetEmbedding)
        XCTAssertEqual(model.items.map(\.assetID), [asset.assetID])
        XCTAssertEqual(model.tags.map(\.id), [tag.id])
        XCTAssertEqual(service.mutateTagCallCount, 0)
    }

    func testUnavailableSelectedAssetModelFailsBeforePreviewRead() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "disabled-model.png")
        let tag = TagListItem(id: UUID(), displayName: "旅行", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            tags: [tag],
            initialItems: [asset],
            startsConnected: true
        )
        let cache = FakeSelectedAssetEmbeddingCache(
            failure: AppSelectedAssetEmbeddingCacheError.modelUnavailable
        )
        let model = LibraryWorkspaceModel(
            service: service,
            selectedAssetEmbeddingCache: cache
        )
        await model.start()
        await model.selectAsset(asset.assetID)

        await model.cacheSelectedAssetEmbedding()

        XCTAssertEqual(service.previewLoadCallCount, 0)
        let requests = await cache.requests()
        XCTAssertTrue(requests.isEmpty)
        XCTAssertEqual(model.notice, .selectedAssetEmbeddingModelUnavailable)
        XCTAssertFalse(model.isCachingSelectedAssetEmbedding)
        XCTAssertEqual(model.items.map(\.assetID), [asset.assetID])
        XCTAssertEqual(model.tags.map(\.id), [tag.id])
        XCTAssertEqual(service.mutateTagCallCount, 0)
    }

    func testSelectedAssetCloudOnlyPreviewFailsWithoutChangingBrowsingOrTags() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "cloud-only.png")
        let tag = TagListItem(id: UUID(), displayName: "旅行", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                kind: .photos,
                displayName: "Apple Photos",
                state: .active
            ),
            reconciledItems: [asset],
            tags: [tag],
            initialItems: [asset],
            startsConnected: true,
            previewError: .cloudOnly
        )
        let cache = FakeSelectedAssetEmbeddingCache()
        let model = LibraryWorkspaceModel(
            service: service,
            selectedAssetEmbeddingCache: cache
        )
        await model.start()
        await model.selectAsset(asset.assetID)

        await model.cacheSelectedAssetEmbedding()

        XCTAssertEqual(service.previewLoadCallCount, 1)
        let requests = await cache.requests()
        XCTAssertTrue(requests.isEmpty)
        XCTAssertEqual(model.notice, .selectedAssetEmbeddingPreviewUnavailable)
        XCTAssertFalse(model.isCachingSelectedAssetEmbedding)
        XCTAssertEqual(model.items.map(\.assetID), [asset.assetID])
        XCTAssertEqual(model.tags.map(\.id), [tag.id])
        XCTAssertEqual(service.mutateTagCallCount, 0)
    }

    func testSelectedAssetEmbeddingCacheActionAllowsMultiSelectionBatch() async {
        let sourceID = UUID()
        let first = Self.makeAsset(sourceID: sourceID, fileName: "first.png")
        let second = Self.makeAsset(sourceID: sourceID, fileName: "second.png")
        let previewData = Data("program-generated-preview".utf8)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [first, second],
            initialItems: [first, second],
            startsConnected: true,
            previewData: previewData
        )
        let cache = FakeSelectedAssetEmbeddingCache()
        let model = LibraryWorkspaceModel(
            service: service,
            selectedAssetEmbeddingCache: cache
        )
        await model.start()

        XCTAssertFalse(model.canCacheSelectedAssetEmbedding)
        await model.selectAsset(first.assetID)
        XCTAssertTrue(model.canCacheSelectedAssetEmbedding)
        await model.selectAsset(second.assetID, additive: true)
        XCTAssertTrue(model.canCacheSelectedAssetEmbedding)

        await model.cacheSelectedAssetEmbedding()

        let requests = await cache.requests()
        XCTAssertEqual(
            requests.map(\.assetID),
            [first.assetID, second.assetID]
        )
        XCTAssertEqual(service.previewLoadCallCount, 2)
        XCTAssertEqual(
            model.notice,
            .selectedAssetEmbeddingBatchCompleted(
                prepared: 2,
                skipped: 0,
                cloudOnly: 0,
                failed: 0
            )
        )
        XCTAssertFalse(model.isCachingSelectedAssetEmbedding)
        XCTAssertEqual(service.mutateTagCallCount, 0)
    }

    func testSelectedAssetEmbeddingBatchSkipsIdentityMatchedCacheHitsWithoutRereadingPreview() async {
        let sourceID = UUID()
        let first = Self.makeAsset(sourceID: sourceID, fileName: "first.png")
        let second = Self.makeAsset(sourceID: sourceID, fileName: "second.png")
        let previewData = Data("program-generated-preview".utf8)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [first, second],
            initialItems: [first, second],
            startsConnected: true,
            previewData: previewData
        )
        let cache = FakeSelectedAssetEmbeddingCache()
        let model = LibraryWorkspaceModel(
            service: service,
            selectedAssetEmbeddingCache: cache
        )
        await model.start()
        await model.selectAsset(first.assetID)
        await model.cacheSelectedAssetEmbedding()
        XCTAssertEqual(service.previewLoadCallCount, 1)

        await model.selectAsset(second.assetID, additive: true)
        await model.cacheSelectedAssetEmbedding()

        let requests = await cache.requests()
        XCTAssertEqual(requests.map(\.assetID), [first.assetID, second.assetID])
        XCTAssertEqual(service.previewLoadCallCount, 2)
        XCTAssertEqual(
            model.notice,
            .selectedAssetEmbeddingBatchCompleted(
                prepared: 1,
                skipped: 1,
                cloudOnly: 0,
                failed: 0
            )
        )
    }

    func testPersonalRebuildWithCloudOnlySampleFailsClosedBeforePublish() async {
        let sourceID = UUID()
        let tagID = UUID(uuidString: "2C000000-0000-4000-8000-000000000001")!
        let assetIDs = (1 ... 4).map { index in
            UUID(uuidString: String(format: "2D000000-0000-4000-8000-%012d", index))!
        }
        let tag = TagListItem(id: tagID, displayName: "旅行", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                kind: .photos,
                displayName: "Apple Photos",
                state: .active
            ),
            reconciledItems: [],
            tags: [tag],
            startsConnected: true,
            previewError: .cloudOnly
        )
        let review = FakePersonalizationReviewPort(
            trainingSnapshot: PersonalTrainingSnapshot(
                catalogScopeID: "catalog-fixture",
                personalTagIDs: [tagID],
                decisions: Self.makePersonalTrainingDecisions(
                    tagID: tagID,
                    assetIDs: assetIDs
                )
            )
        )
        let client = FakeLocalModelSuggestionClient(result: .success([]))
        let model = LibraryWorkspaceModel(
            service: service,
            review: review,
            localModelSuggestions: Self.makeStandardRuntime(client: client)
        )
        await model.start()

        await model.rebuildPersonalModel()

        XCTAssertEqual(client.personalCapabilityCallCount, 1)
        XCTAssertEqual(client.embeddingCallCount, 0)
        XCTAssertEqual(client.rebuildCallCount, 0)
        XCTAssertEqual(model.notice, .personalModelRebuildPreviewUnavailable)
        XCTAssertFalse(model.isRebuildingPersonalModel)
    }

    func testUnavailablePersonalRebuildServiceLeavesExistingAppFlowUntouched() async {
        let sourceID = UUID()
        let tagID = UUID(uuidString: "2C000000-0000-4000-8000-000000000001")!
        let assetIDs = (1 ... 4).map { index in
            UUID(uuidString: String(format: "2D000000-0000-4000-8000-%012d", index))!
        }
        let tag = TagListItem(id: tagID, displayName: "旅行", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [],
            tags: [tag],
            startsConnected: true,
            previewData: Data("training-preview".utf8)
        )
        let review = FakePersonalizationReviewPort(
            trainingSnapshot: PersonalTrainingSnapshot(
                catalogScopeID: "catalog-fixture",
                personalTagIDs: [tagID],
                decisions: Self.makePersonalTrainingDecisions(
                    tagID: tagID,
                    assetIDs: assetIDs
                )
            )
        )
        let encoder = PersonalTrainingEncoderIdentity(
            provider: "dinov2",
            modelID: "facebook/dinov2-small",
            modelRevision: "model-v1",
            preprocessingRevision: "preprocessing-v1",
            elementCount: 2
        )
        let client = FakeLocalModelSuggestionClient(
            result: .success([]),
            embeddingResult: .success(
                PersonalTrainingEmbedding(encoder: encoder, values: [0.25, -0.5])
            ),
            rebuildResult: .failure(
                .rejected(
                    statusCode: 503,
                    code: "personal_rebuild_unavailable"
                )
            )
        )
        let model = LibraryWorkspaceModel(
            service: service,
            review: review,
            localModelSuggestions: Self.makeStandardRuntime(client: client)
        )
        await model.start()

        await model.rebuildPersonalModel()

        XCTAssertEqual(client.rebuildCallCount, 1)
        XCTAssertEqual(client.callCount, 0)
        XCTAssertEqual(model.notice, .personalModelRebuildServiceUnavailable)
        XCTAssertFalse(model.isRebuildingPersonalModel)
    }

    func testPersonalSuggestionResponseWithStaleBundleFailsClosed() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "stale-personal-bundle.jpg")
        let tag = TagListItem(id: UUID(), displayName: "旅行", state: .active)
        let capability = Self.makePersonalCapability(tagIDs: [tag.id])
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            tags: [tag],
            initialItems: [asset],
            startsConnected: true,
            previewData: Data("personal-preview".utf8)
        )
        let client = FakeLocalModelSuggestionClient(
            result: .success([
                Self.makePersonalSuggestion(
                    tagID: tag.id,
                    bundleRevision: "stale-bundle"
                ),
            ]),
            personalCapability: .available(capability)
        )
        let model = LibraryWorkspaceModel(
            service: service,
            localModelSuggestions: Self.makeStandardRuntime(client: client)
        )

        await model.start()
        await model.selectAsset(asset.assetID)
        await model.requestPersonalModelSuggestions()

        XCTAssertEqual(model.localModelSuggestionState, .failed(assetID: asset.assetID))
        XCTAssertEqual(client.callCount, 1)
        XCTAssertEqual(service.mutateTagCallCount, 0)
    }

    func testPersonalCapabilityWithUnknownTagFailsClosedBeforeInference() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "unknown-tag.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset],
            startsConnected: true,
            previewData: Data("must-not-load".utf8)
        )
        let client = FakeLocalModelSuggestionClient(
            result: .success([]),
            personalCapability: .available(
                Self.makePersonalCapability(tagIDs: [UUID()])
            )
        )
        let model = LibraryWorkspaceModel(
            service: service,
            localModelSuggestions: Self.makeStandardRuntime(client: client)
        )

        await model.start()
        await model.selectAsset(asset.assetID)
        await model.requestPersonalModelSuggestions()

        XCTAssertEqual(model.localModelSuggestionState, .failed(assetID: asset.assetID))
        XCTAssertEqual(client.callCount, 0)
        XCTAssertEqual(service.previewLoadCallCount, 0)
        XCTAssertEqual(service.mutateTagCallCount, 0)
    }

    func testUnavailablePersonalBundleDoesNotFallBackToStandardSuggestions() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "no-personal-bundle.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset],
            startsConnected: true,
            previewData: Data("must-not-load".utf8)
        )
        let client = FakeLocalModelSuggestionClient(result: .success([]))
        let model = LibraryWorkspaceModel(
            service: service,
            localModelSuggestions: Self.makeStandardRuntime(client: client)
        )

        await model.start()
        await model.selectAsset(asset.assetID)
        await model.requestPersonalModelSuggestions()

        XCTAssertEqual(
            model.localModelSuggestionState,
            .personalUnavailable(assetID: asset.assetID)
        )
        XCTAssertEqual(model.localModelSuggestionTrack, .personal)
        XCTAssertEqual(client.callCount, 0)
        XCTAssertEqual(service.previewLoadCallCount, 0)
    }

    func testPersonalBundleFromAnotherCatalogFailsClosedBeforeInference() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "other-catalog.jpg")
        let tag = TagListItem(id: UUID(), displayName: "旅行", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            tags: [tag],
            initialItems: [asset],
            startsConnected: true,
            previewData: Data("must-not-load".utf8)
        )
        let client = FakeLocalModelSuggestionClient(
            result: .success([]),
            personalCapability: .available(
                Self.makePersonalCapability(
                    tagIDs: [tag.id],
                    catalogScopeID: "another-catalog"
                )
            )
        )
        let model = LibraryWorkspaceModel(
            service: service,
            localModelSuggestions: Self.makeStandardRuntime(client: client)
        )

        await model.start()
        await model.selectAsset(asset.assetID)
        await model.requestPersonalModelSuggestions()

        XCTAssertEqual(model.localModelSuggestionState, .failed(assetID: asset.assetID))
        XCTAssertEqual(client.callCount, 0)
        XCTAssertEqual(service.previewLoadCallCount, 0)
        XCTAssertEqual(service.mutateTagCallCount, 0)
    }

    func testConnectFolderRunsReconcileAndLoadsFirstPage() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [asset]
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        XCTAssertEqual(model.phase, .empty)

        await model.connectFolder()
        await waitForCatalogScanToFinish(model)

        XCTAssertEqual(model.phase, .content)
        XCTAssertEqual(model.sources.map(\.id), [sourceID])
        XCTAssertEqual(model.items.map(\.assetID), [asset.assetID])
        XCTAssertEqual(service.reconcileRunCount, 1)
    }

    func testPresetTagsDoNotHideFirstMediaSourceOnboarding() async {
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: UUID(),
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: []
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()

        XCTAssertTrue(model.showsSourceOnboardingInGrid)
        XCTAssertTrue(model.showsSourceOnboardingPresetTags)

        await model.installPresetTags()

        XCTAssertTrue(model.showsSourceOnboardingInGrid)
        XCTAssertFalse(model.showsSourceOnboardingPresetTags)
    }

    func testFirstMediaSourceOnboardingDoesNotAppearInFilteredGrid() async {
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: UUID(), displayName: "Fixture", state: .active),
            reconciledItems: []
        )
        let model = LibraryWorkspaceModel(service: service)
        XCTAssertFalse(model.canSetUpFirstMediaSource)

        await model.start()
        XCTAssertTrue(model.canSetUpFirstMediaSource)
        XCTAssertTrue(model.showsSourceOnboardingInGrid)

        await model.applySearchText("无匹配")
        XCTAssertTrue(model.canSetUpFirstMediaSource) // The overview is unfiltered.
        XCTAssertFalse(model.showsSourceOnboardingInGrid)

        await model.applySearchText("")
        XCTAssertTrue(model.showsSourceOnboardingInGrid)

        await model.toggleAvailabilityFilter(.available)
        XCTAssertFalse(model.showsSourceOnboardingInGrid)
        await model.toggleAvailabilityFilter(.available)

        let navigation = model.beginBrowsingNavigation()
        await model.navigate(to: .favorites, requestID: navigation)
        XCTAssertFalse(model.showsSourceOnboardingInGrid)
    }

    func testFirstMediaSourceOnboardingDoesNotAppearForConnectedEmptySource() async {
        let source = LibrarySourceSummary(id: UUID(), displayName: "Empty folder", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: source,
            reconciledItems: [],
            startsConnected: true,
            hasPendingCatalogReconcileJobs: false
        )
        let model = LibraryWorkspaceModel(service: service)
        await model.start()

        XCTAssertEqual(model.sources.map(\.id), [source.id])
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertFalse(model.canSetUpFirstMediaSource)
        XCTAssertFalse(model.showsSourceOnboardingInGrid)

        await model.selectSource(source.id)
        XCTAssertFalse(model.showsSourceOnboardingInGrid)
    }

    func testRescanSelectedPhotosSourceQueuesIncrementalSync() async {
        let sourceID = UUID()
        let source = LibrarySourceSummary(
            id: sourceID,
            kind: .photos,
            displayName: "Apple Photos",
            state: .active
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: source,
            reconciledItems: [],
            startsConnected: true
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await waitForCatalogScanToFinish(model)
        await model.selectSource(sourceID)
        await waitForCatalogScanToFinish(model)
        let syncCountAfterSelect = service.photosSyncCallCount
        await model.rescan()
        await waitForCatalogScanToFinish(model)

        // start() enqueues one quiet sync; selectSource must not enqueue another.
        XCTAssertEqual(syncCountAfterSelect, 1)
        XCTAssertEqual(service.photosSyncCallCount, 2)
        XCTAssertEqual(service.lastPhotosSyncSourceID, sourceID)
        XCTAssertEqual(service.photosConnectCallCount, 0)
    }

    func testLatestSidebarNavigationWinsWhenEarlierSourceTaskStartsLate() async {
        let folderSourceID = UUID()
        let photosSourceID = UUID()
        let folderAsset = Self.makeAsset(
            sourceID: folderSourceID,
            fileName: "folder.jpg"
        )
        let photosAsset = Self.makeAsset(
            sourceID: photosSourceID,
            fileName: "photos.heic"
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: photosSourceID,
                kind: .photos,
                displayName: "Apple Photos",
                state: .active
            ),
            reconciledItems: [folderAsset, photosAsset],
            initialItems: [folderAsset, photosAsset],
            startsConnected: true,
            photosLibrarySupportedImageCount: 1,
            photosCatalogAssetCount: 1,
            sourceIsReconcileClean: true,
            hasPendingCatalogReconcileJobs: false
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        let staleRequest = model.beginBrowsingNavigation()
        let latestRequest = model.beginBrowsingNavigation()

        await model.navigate(
            to: .source(photosSourceID),
            requestID: latestRequest
        )
        let fetchCountAfterLatestNavigation = service.assetPageFetchCallCount
        await model.navigate(
            to: .source(folderSourceID),
            requestID: staleRequest
        )

        XCTAssertEqual(model.items.map(\.assetID), [photosAsset.assetID])
        XCTAssertEqual(
            service.assetPageFetchCallCount,
            fetchCountAfterLatestNavigation,
            "a stale sidebar task must not issue another source query"
        )
    }

    func testPhotosNavigationPublishesSourceTitleAndExplicitSelectionCount() async {
        let photosSourceID = UUID()
        let photosAsset = Self.makeAsset(
            sourceID: photosSourceID,
            fileName: "photos.heic"
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: photosSourceID,
                kind: .photos,
                displayName: "Apple Photos",
                state: .active
            ),
            reconciledItems: [photosAsset],
            initialItems: [photosAsset],
            startsConnected: true,
            photosLibrarySupportedImageCount: 1,
            photosCatalogAssetCount: 1,
            sourceIsReconcileClean: true,
            hasPendingCatalogReconcileJobs: false
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        let requestID = model.beginBrowsingNavigation()
        await model.navigate(to: .source(photosSourceID), requestID: requestID)
        await model.selectAsset(photosAsset.assetID)

        XCTAssertEqual(model.browsingTitle, "Apple Photos")
        XCTAssertEqual(model.selectionSummaryTitle, "已选择 1 张照片")
    }

    func testFolderChildrenStayUnloadedUntilExpansionAndThenPageAtBoundedSize() {
        let completed = expectation(description: "folder pages loaded")
        Task { @MainActor in
            defer { completed.fulfill() }
            let sourceID = UUID()
            let asset = Self.makeAsset(
                sourceID: sourceID,
                fileName: "封面.jpg",
                relativePath: "folder-000/封面.jpg",
                sourceDisplayName: "超宽目录"
            )
            let folders = (0 ..< 250).map { index in
                let name = String(format: "folder-%03d", index)
                return LibrarySourceFolder(
                    sourceID: sourceID,
                    relativePath: name,
                    parentRelativePath: nil,
                    name: name
                )
            }
            let service = FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "超宽目录",
                    state: .active
                ),
                reconciledItems: [asset],
                initialItems: [asset],
                startsConnected: true,
                hasPendingCatalogReconcileJobs: false,
                sourceFolders: folders
            )
            let model = LibraryWorkspaceModel(service: service)

            await model.start()
            XCTAssertEqual(
                model.sourceFolderChildren(sourceID: sourceID, parentRelativePath: nil),
                .notLoaded
            )

            await model.loadSourceFolderChildren(sourceID: sourceID, parentRelativePath: nil)
            guard case let .loaded(firstPage, isLoadingMore) = model.sourceFolderChildren(
                sourceID: sourceID,
                parentRelativePath: nil
            ) else {
                return XCTFail("Expected the first folder page")
            }
            XCTAssertFalse(isLoadingMore)
            XCTAssertEqual(firstPage.folders.count, 100)
            XCTAssertEqual(firstPage.totalCount, 250)
            XCTAssertEqual(firstPage.nextOffset, 100)

            await model.loadMoreSourceFolderChildren(sourceID: sourceID, parentRelativePath: nil)
            guard case let .loaded(secondPage, _) = model.sourceFolderChildren(
                sourceID: sourceID,
                parentRelativePath: nil
            ) else {
                return XCTFail("Expected two loaded folder pages")
            }
            XCTAssertEqual(secondPage.folders.count, 200)
            XCTAssertEqual(secondPage.nextOffset, 200)
        }
        wait(for: [completed], timeout: 5)
    }

    func testFolderNavigationFiltersDescendantsAndPublishesBreadcrumb() async {
        let sourceID = UUID()
        let selected = Self.makeAsset(
            sourceID: sourceID,
            fileName: "毕业照.jpg",
            relativePath: "本科/2018级/毕业照.jpg",
            sourceDisplayName: "南大"
        )
        let sibling = Self.makeAsset(
            sourceID: sourceID,
            fileName: "活动.jpg",
            relativePath: "本科/2019级/活动.jpg",
            sourceDisplayName: "南大"
        )
        let folders = [
            LibrarySourceFolder(
                sourceID: sourceID,
                relativePath: "本科",
                parentRelativePath: nil,
                name: "本科"
            ),
            LibrarySourceFolder(
                sourceID: sourceID,
                relativePath: "本科/2018级",
                parentRelativePath: "本科",
                name: "2018级"
            ),
            LibrarySourceFolder(
                sourceID: sourceID,
                relativePath: "本科/2019级",
                parentRelativePath: "本科",
                name: "2019级"
            ),
        ]
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "南大",
                state: .active
            ),
            reconciledItems: [selected, sibling],
            initialItems: [selected, sibling],
            startsConnected: true,
            hasPendingCatalogReconcileJobs: false,
            sourceFolders: folders
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.loadSourceFolderChildren(sourceID: sourceID, parentRelativePath: nil)
        guard case let .loaded(rootPage, _) = model.sourceFolderChildren(
            sourceID: sourceID,
            parentRelativePath: nil
        ) else {
            return XCTFail("Expected root folders")
        }
        XCTAssertEqual(rootPage.folders.map(\.name), ["本科"])
        await model.loadSourceFolderChildren(
            sourceID: sourceID,
            parentRelativePath: "本科"
        )
        guard case let .loaded(childPage, _) = model.sourceFolderChildren(
            sourceID: sourceID,
            parentRelativePath: "本科"
        ) else {
            return XCTFail("Expected nested folders")
        }
        XCTAssertEqual(childPage.folders.map(\.name), ["2018级", "2019级"])
        let scope = AssetFolderScope(sourceID: sourceID, relativePath: "本科/2018级")
        let destination = LibraryBrowsingDestination.folder(scope)
        model.applyImmediateBrowsingPresentation(for: destination)
        let requestID = model.beginBrowsingNavigation()
        await model.navigate(to: destination, requestID: requestID)

        XCTAssertEqual(model.items.map(\.assetID), [selected.assetID])
        XCTAssertEqual(service.lastFilter.folderScope, scope)
        XCTAssertEqual(model.browsingTitle, "南大 › 本科 › 2018级")
        XCTAssertEqual(model.folderBreadcrumb.map(\.title), ["南大", "本科", "2018级"])
    }

    func testMissingSelectedFolderFallsBackToNearestAncestorThenSourceRoot() {
        let completed = expectation(description: "folder fallback reconciled")
        Task { @MainActor in
            await verifyMissingSelectedFolderFallback()
            completed.fulfill()
        }
        wait(for: [completed], timeout: 5)
    }

    private func verifyMissingSelectedFolderFallback() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(
            sourceID: sourceID,
            fileName: "毕业照.jpg",
            relativePath: "本科/2018级/毕业照.jpg",
            sourceDisplayName: "南大"
        )
        let undergraduate = LibrarySourceFolder(
            sourceID: sourceID,
            relativePath: "本科",
            parentRelativePath: nil,
            name: "本科"
        )
        let graduatingClass = LibrarySourceFolder(
            sourceID: sourceID,
            relativePath: "本科/2018级",
            parentRelativePath: "本科",
            name: "2018级"
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "南大",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset],
            startsConnected: true,
            hasPendingCatalogReconcileJobs: false,
            sourceFolders: [undergraduate, graduatingClass]
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        let leafScope = graduatingClass.id
        let destination = LibraryBrowsingDestination.folder(leafScope)
        model.applyImmediateBrowsingPresentation(for: destination)
        let requestID = model.beginBrowsingNavigation()
        await model.navigate(to: destination, requestID: requestID)

        service.replaceSourceFolders([undergraduate])
        await model.refreshFolderNavigation()
        XCTAssertEqual(model.selectedFolderScope, undergraduate.id)
        XCTAssertEqual(model.folderNavigationRevision, 1)
        XCTAssertEqual(
            model.sourceFolderChildren(sourceID: sourceID, parentRelativePath: nil),
            .notLoaded
        )

        service.replaceSourceFolders([])
        await model.refreshFolderNavigation()
        XCTAssertNil(model.selectedFolderScope)
        XCTAssertEqual(model.folderNavigationRevision, 2)
    }

    func testFavoritesNavigationUsesSharedFavoriteFilter() async {
        let sourceID = UUID()
        let favorite = Self.makeAsset(
            sourceID: sourceID,
            fileName: "favorite.jpg"
        )
        let ordinary = Self.makeAsset(
            sourceID: sourceID,
            fileName: "ordinary.jpg"
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [favorite, ordinary],
            initialItems: [favorite, ordinary],
            startsConnected: true,
            favoriteStates: [
                favorite.assetID: MediaFavoriteState(
                    assetID: favorite.assetID,
                    isFavorite: true,
                    photosObservedValue: nil,
                    syncStatus: .localOnly,
                    intentRevision: 1,
                    requestedAtMs: 1,
                    photosObservedModifiedAtMs: nil,
                    lastErrorCode: nil
                ),
            ]
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        let requestID = model.beginBrowsingNavigation()
        await model.navigate(to: .favorites, requestID: requestID)

        XCTAssertEqual(service.lastFilter.favorite, .favorited)
        XCTAssertEqual(model.items.map(\.assetID), [favorite.assetID])
        XCTAssertTrue(model.favoriteState(for: favorite.assetID).isFavorite)
    }

    func testFavoriteCommittedBeforeSyncErrorUsesPersistedState() async throws {
        let asset = Self.makeAsset(sourceID: UUID(), fileName: "fixture.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: asset.sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [asset],
            failAfterFavoriteCommit: true
        )
        let model = LibraryWorkspaceModel(service: service)
        await model.toggleFavorite(assetID: asset.assetID)
        XCTAssertTrue(model.favoriteState(for: asset.assetID).isFavorite)
        XCTAssertEqual(model.favoriteState(for: asset.assetID), try service.fetchFavoriteStates(assetIDs: [asset.assetID])[asset.assetID])
        XCTAssertEqual(model.favoriteStatusMessage, "红心操作未全部完成，已重新读取当前状态。")
    }

    func testRapidFavoriteReversalKeepsLatestIntentWhileFirstWriteIsBlocked() async throws {
        let entered = expectation(description: "First write reached the service")
        let release = DispatchSemaphore(value: 0)
        let asset = Self.makeAsset(sourceID: UUID(), fileName: "fixture.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: asset.sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [asset],
            beforeFavoriteWrite: { favorite in
                if favorite {
                    entered.fulfill()
                    _ = release.wait(timeout: .now() + 5)
                }
            }
        )
        let model = LibraryWorkspaceModel(service: service)
        await model.ensureFavoriteStatesLoaded(assetIDs: [asset.assetID])
        let first = Task { await model.toggleFavorite(assetID: asset.assetID) }
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertTrue(model.favoriteState(for: asset.assetID).isFavorite)
        let second = Task { await model.toggleFavorite(assetID: asset.assetID) }
        let deadline = ContinuousClock.now + .seconds(2)
        while model.favoriteState(for: asset.assetID).isFavorite && ContinuousClock.now < deadline {
            await Task.yield()
        }
        XCTAssertFalse(model.favoriteState(for: asset.assetID).isFavorite)
        release.signal()
        await first.value
        await second.value
        let saved = try XCTUnwrap(service.fetchFavoriteStates(assetIDs: [asset.assetID])[asset.assetID])
        XCTAssertEqual(saved.intentRevision, 2)
        XCTAssertFalse(saved.isFavorite)
        XCTAssertEqual(model.favoriteState(for: asset.assetID), saved)
    }

    func testConcurrentFavoriteStateRequestsUseBoundedBatchedLoads() async {
        let sourceID = UUID()
        let assets = (0 ..< 12).map {
            Self.makeAsset(sourceID: sourceID, fileName: "favorite-state-\($0).jpg")
        }
        let favoriteStates = Dictionary(uniqueKeysWithValues: assets.map { asset in
            (
                asset.assetID,
                MediaFavoriteState(
                    assetID: asset.assetID,
                    isFavorite: true,
                    photosObservedValue: nil,
                    syncStatus: .localOnly,
                    intentRevision: 1,
                    requestedAtMs: 1,
                    photosObservedModifiedAtMs: nil,
                    lastErrorCode: nil
                )
            )
        })
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: assets,
            initialItems: assets,
            startsConnected: true,
            favoriteStates: favoriteStates,
            favoriteStateFetchDelayNanoseconds: 80_000_000
        )
        let model = LibraryWorkspaceModel(
            service: service,
            idlePrewarmInstallEventMonitor: false
        )

        await withTaskGroup(of: Void.self) { group in
            for asset in assets {
                group.addTask {
                    await model.ensureFavoriteStatesLoaded(assetIDs: [asset.assetID])
                }
            }
        }

        XCTAssertTrue(assets.allSatisfy { model.favoriteState(for: $0.assetID).isFavorite })
        XCTAssertEqual(service.peakConcurrentFavoriteStateFetches, 1)
        XCTAssertLessThan(service.favoriteStateFetchCallCount, assets.count)
    }

    func testCancellingFavoriteInFavoritesKeepsLoadedWindowAndSelectsFollowingItem() async {
        let sourceID = UUID()
        let assets = (0 ..< 3).map {
            Self.makeAsset(sourceID: sourceID, fileName: "favorite-\($0).jpg")
        }
        let favoriteStates = Dictionary(uniqueKeysWithValues: assets.map { asset in
            (
                asset.assetID,
                MediaFavoriteState(
                    assetID: asset.assetID,
                    isFavorite: true,
                    photosObservedValue: nil,
                    syncStatus: .localOnly,
                    intentRevision: 1,
                    requestedAtMs: 1,
                    photosObservedModifiedAtMs: nil,
                    lastErrorCode: nil
                )
            )
        })
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: assets,
            initialItems: assets,
            startsConnected: true,
            assetPageSize: 2,
            hasPendingCatalogReconcileJobs: false,
            favoriteStates: favoriteStates
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        let requestID = model.beginBrowsingNavigation()
        await model.navigate(to: .favorites, requestID: requestID)
        await model.loadMoreIfNeeded(currentAssetID: assets[1].assetID)
        await model.selectAsset(assets[1].assetID)
        let fetchCountBeforeMutation = service.assetPageFetchCallCount
        XCTAssertEqual(model.browsingTitle, "红心照片")

        await model.setFavorite(assetIDs: [assets[1].assetID], isFavorite: false)

        XCTAssertEqual(model.favoriteStatusMessage, "已取消红心 1 项。")
        XCTAssertEqual(model.items.map(\.assetID), [assets[0].assetID, assets[2].assetID])
        XCTAssertEqual(model.primarySelectedAssetID, assets[2].assetID)
        XCTAssertEqual(service.assetPageFetchCallCount, fetchCountBeforeMutation)
        XCTAssertFalse(model.favoriteState(for: assets[1].assetID).isFavorite)
    }

    func testImmediateBrowsingPresentationEntersReviewBeforeAsyncNavigate() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "gallery.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset]
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        XCTAssertNil(model.reviewMode)

        model.applyImmediateBrowsingPresentation(for: LibraryBrowsingDestination.reviewSuggestions)

        XCTAssertEqual(model.reviewMode, ReviewWorkspaceMode.overview)
        XCTAssertTrue(model.selectedAssetIDs.isEmpty)
        XCTAssertFalse(model.isSinglePhotoPresented)
    }

    func testImmediateBrowsingPresentationAppliesGalleryFilterBeforeAsyncNavigate() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "gallery.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset]
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        let sourceRequest = model.beginBrowsingNavigation()
        await model.navigate(to: .source(sourceID), requestID: sourceRequest)
        await model.selectAsset(asset.assetID)
        await model.enterReviewOverview()
        XCTAssertEqual(model.reviewMode, ReviewWorkspaceMode.overview)
        XCTAssertFalse(model.items.isEmpty)

        model.applyImmediateBrowsingPresentation(for: LibraryBrowsingDestination.untagged)

        XCTAssertNil(model.reviewMode)
        XCTAssertEqual(model.browsingTitle, "无标签照片")
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertEqual(model.phase, .loading)
        XCTAssertTrue(model.selectedAssetIDs.isEmpty)
        XCTAssertFalse(model.isSinglePhotoPresented)
    }

    func testUntaggedBrowsingCanNarrowToOneSourceWithoutLeavingUntaggedScope() async {
        let firstSourceID = UUID()
        let secondSourceID = UUID()
        let firstAsset = Self.makeAsset(
            sourceID: firstSourceID,
            fileName: "first.jpg",
            sourceDisplayName: "第一来源"
        )
        let secondAsset = Self.makeAsset(
            sourceID: secondSourceID,
            fileName: "second.jpg",
            sourceDisplayName: "第二来源"
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: firstSourceID,
                displayName: "第一来源",
                state: .active
            ),
            reconciledItems: [firstAsset, secondAsset],
            initialItems: [firstAsset, secondAsset],
            startsConnected: true,
            additionalSources: [
                LibrarySourceSummary(
                    id: secondSourceID,
                    displayName: "第二来源",
                    state: .active
                ),
            ],
            hasPendingCatalogReconcileJobs: false
        )
        let model = LibraryWorkspaceModel(
            service: service,
            idlePrewarmInstallEventMonitor: false
        )

        await model.start()
        let requestID = model.beginBrowsingNavigation()
        await model.navigate(to: .untagged, requestID: requestID)
        await model.selectSource(secondSourceID)

        XCTAssertEqual(model.selectedBrowsingSourceID, secondSourceID)
        XCTAssertEqual(model.selectedBrowsingSourceTitle, "第二来源")
        XCTAssertEqual(model.browsingTitle, "无标签照片 · 第二来源")
        XCTAssertEqual(model.items.map(\.assetID), [secondAsset.assetID])
        XCTAssertEqual(service.lastFilter.sourceIDs, [secondSourceID])
        XCTAssertEqual(service.lastFilter.tagPresence, .untagged)

        await model.selectSource(nil)

        XCTAssertNil(model.selectedBrowsingSourceID)
        XCTAssertEqual(model.selectedBrowsingSourceTitle, "全部来源")
        XCTAssertEqual(model.browsingTitle, "无标签照片")
        XCTAssertEqual(
            Set(model.items.map(\.assetID)),
            Set([firstAsset.assetID, secondAsset.assetID])
        )
        XCTAssertTrue(service.lastFilter.sourceIDs.isEmpty)
        XCTAssertEqual(service.lastFilter.tagPresence, .untagged)
    }

    func testAcceptingTagInDeepUntaggedWindowRemovesSelectionWithoutRemountingGrid() async {
        let sourceID = UUID()
        let tag = TagListItem(id: UUID(), displayName: "汕头", state: .active)
        let assets = (0 ..< 260).map { index in
            Self.makeAsset(
                sourceID: sourceID,
                fileName: String(format: "photo-%03d.jpg", index)
            )
        }
        let selectedRange = 120 ..< 142
        let selectedIDs = Set(selectedRange.map { assets[$0].assetID })
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "合成来源",
                state: .active
            ),
            reconciledItems: assets,
            tags: [tag],
            initialItems: assets,
            startsConnected: true,
            assetPageSize: 100,
            appliesTagPresenceFilter: true,
            hasPendingCatalogReconcileJobs: false
        )
        let model = LibraryWorkspaceModel(
            service: service,
            idlePrewarmInstallEventMonitor: false
        )

        await model.start()
        let requestID = model.beginBrowsingNavigation()
        await model.navigate(to: .untagged, requestID: requestID)
        while model.items.count < assets.count, let lastID = model.items.last?.assetID {
            await model.loadMoreIfNeeded(currentAssetID: lastID)
        }
        await model.selectAssets(selectedIDs)
        let revisionBeforeMutation = model.assetGridRevision

        await model.requestTagDecision(tagID: tag.id, action: .accept)

        let expected = assets.filter { !selectedIDs.contains($0.assetID) }.map(\.assetID)
        XCTAssertEqual(model.items.map(\.assetID), expected)
        XCTAssertEqual(
            model.items.prefix(selectedRange.lowerBound).map(\.assetID),
            assets.prefix(selectedRange.lowerBound).map(\.assetID)
        )
        XCTAssertEqual(
            model.items[selectedRange.lowerBound].assetID,
            assets[selectedRange.upperBound].assetID
        )
        XCTAssertEqual(model.assetGridRevision, revisionBeforeMutation)
        XCTAssertTrue(model.selectedAssetIDs.isEmpty)
        XCTAssertEqual(service.lastFilter.tagPresence, .untagged)
    }

    func testImmediateWorldMapPresentationClearsGalleryRowsBeforeAsyncNavigate() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "mapped.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset],
            startsConnected: true
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.selectAsset(asset.assetID)
        XCTAssertFalse(model.items.isEmpty)
        XCTAssertFalse(model.selectedAssetIDs.isEmpty)

        model.applyImmediateBrowsingPresentation(for: .worldMap)

        XCTAssertNil(model.reviewMode)
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertTrue(model.selectedAssetIDs.isEmpty)
        XCTAssertFalse(model.isSinglePhotoPresented)
    }

    func testWorldMapLocationBackfillStartsOnlyAfterExplicitSourceRequest() async throws {
        let sourceID = UUID()
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [],
            startsConnected: true,
            hasPendingCatalogReconcileJobs: false
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        _ = try await model.fetchWorldMapLocationBackfillSnapshots()
        XCTAssertTrue(service.worldMapLocationBackfillStartCalls.isEmpty)

        try await model.startWorldMapLocationBackfill(sourceID: sourceID)
        await waitForCatalogScanToFinish(model)

        XCTAssertEqual(service.worldMapLocationBackfillStartCalls, [sourceID])
        XCTAssertTrue(service.reconcileRunSourceIDCalls.contains(Set([sourceID])))
    }

    func testWorldMapGalleryNavigationUsesTheExactTowerScopeAndClearsOldFilters() async {
        let sourceID = UUID()
        let image = Self.makeAsset(sourceID: sourceID, fileName: "beijing.jpg")
        let video = Self.makeAsset(
            sourceID: sourceID,
            fileName: "beijing.mov",
            mediaType: "com.apple.quicktime-movie",
            mediaKind: .video
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [image, video],
            initialItems: [image, video],
            startsConnected: true,
            hasPendingCatalogReconcileJobs: false
        )
        let model = LibraryWorkspaceModel(service: service)
        let selectionQuery = WorldMapCatalogSelectionQuery(
            cellDegrees: 0.25,
            longitudeBucket: 1_185,
            latitudeBucket: 519,
            bounds: WorldMapCatalogBounds(
                west: 116.2,
                south: 39.7,
                east: 116.7,
                north: 40.1
            )
        )
        let scope = WorldMapGalleryScope(
            clusterID: "cell-250000-1185-519",
            displayName: "北京",
            photoCount: 23,
            selectionQuery: selectionQuery
        )

        await model.start()
        await model.setMediaKind(.video)
        await model.submitSearchText("beijing.mov")

        let destination = LibraryBrowsingDestination.worldMapGallery(scope)
        model.applyImmediateBrowsingPresentation(for: destination)
        XCTAssertEqual(model.browsingTitle, "北京 · 照片世界")
        XCTAssertTrue(model.items.isEmpty)

        let requestID = model.beginBrowsingNavigation()
        await model.navigate(to: destination, requestID: requestID)

        XCTAssertEqual(model.items.map(\.assetID), [image.assetID])
        XCTAssertEqual(model.worldMapGalleryScope, scope)
        XCTAssertEqual(service.lastFilter.worldMapSelection, selectionQuery)
        XCTAssertEqual(service.lastFilter.mediaKinds, [.image])
        XCTAssertEqual(service.lastFilter.searchText, "")

        for (mediaScope, expectedIDs, expectedKinds) in [
            (WorldMapMediaScope.videos, Set([video.assetID]), [MediaKind.video]),
            (.all, Set([image.assetID, video.assetID]), []),
        ] {
            let mixedScope = WorldMapGalleryScope(clusterID: scope.clusterID, displayName: scope.displayName,
                photoCount: 2, selectionQuery: WorldMapCatalogSelectionQuery(
                    cellDegrees: selectionQuery.cellDegrees, longitudeBucket: selectionQuery.longitudeBucket,
                    latitudeBucket: selectionQuery.latitudeBucket, bounds: selectionQuery.bounds, mediaScope: mediaScope))
            let destination = LibraryBrowsingDestination.worldMapGallery(mixedScope)
            model.applyImmediateBrowsingPresentation(for: destination)
            await model.navigate(to: destination, requestID: model.beginBrowsingNavigation())
            XCTAssertEqual(Set(model.items.map(\.assetID)), expectedIDs)
            XCTAssertEqual(service.lastFilter.mediaKinds, expectedKinds)
            XCTAssertEqual(service.lastFilter.worldMapSelection?.effectiveMediaScope, mediaScope)
        }
        await model.setMediaKind(.image)
        XCTAssertEqual(service.lastFilter.mediaKinds, [.image])
        XCTAssertEqual(service.lastFilter.worldMapSelection?.effectiveMediaScope, .photos)
        XCTAssertEqual(service.lastFilter.worldMapSelection?.bounds, selectionQuery.bounds)
    }

    func testImmediateBrowsingPresentationAppliesSourceFilterBeforeAsyncNavigate() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "gallery.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset],
            startsConnected: true
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.enterReviewOverview()
        XCTAssertEqual(model.reviewMode, ReviewWorkspaceMode.overview)
        XCTAssertFalse(model.items.isEmpty)

        model.applyImmediateBrowsingPresentation(for: LibraryBrowsingDestination.source(sourceID))

        XCTAssertNil(model.reviewMode)
        XCTAssertEqual(model.browsingTitle, "Fixture")
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertEqual(model.phase, .loading)
    }

    func testImmediateBrowsingPresentationForLibrarySlimmingClearsReviewWithoutGalleryFilter() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "gallery.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset]
        )
        let model = LibraryWorkspaceModel(
            service: service,
            librarySlimming: StubLibrarySlimmingScanPort()
        )

        await model.start()
        await model.enterReviewOverview()
        XCTAssertEqual(model.reviewMode, ReviewWorkspaceMode.overview)

        model.applyImmediateBrowsingPresentation(for: .librarySlimming)

        XCTAssertNil(model.reviewMode)
        XCTAssertFalse(model.isSinglePhotoPresented)
        XCTAssertTrue(model.supportsLibrarySlimming)
    }

    func testFindLibrarySlimmingFromSelectionCapturesSeedsAndRequestsNavigation() async {
        let sourceID = UUID()
        let assetA = Self.makeAsset(sourceID: sourceID, fileName: "a.jpg")
        let assetB = Self.makeAsset(sourceID: sourceID, fileName: "b.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [assetA, assetB],
            initialItems: [assetA, assetB]
        )
        let stub = StubLibrarySlimmingScanPort()
        let model = LibraryWorkspaceModel(service: service, librarySlimming: stub)
        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAssets(Set([assetA.assetID, assetB.assetID]), additive: false)
        XCTAssertEqual(model.selectedAssetIDs, Set([assetA.assetID, assetB.assetID]))

        let before = model.librarySlimmingNavigationNonce
        await model.findLibrarySlimmingFromSelection()

        XCTAssertNotEqual(model.librarySlimmingNavigationNonce, before)
        XCTAssertEqual(Set(model.librarySlimmingSeedAssetIDs), Set([assetA.assetID, assetB.assetID]))
        XCTAssertEqual(model.librarySlimmingAnalyzeMode, .seeds)
    }

    func testSeedLookupKeepsSingletonSeedSelectableWhenNoSimilarClusterExists() async {
        let sourceID = UUID()
        let seed = Self.makeAsset(sourceID: sourceID, fileName: "singleton.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [seed],
            initialItems: [seed]
        )
        let model = LibraryWorkspaceModel(
            service: service,
            librarySlimming: StubLibrarySlimmingScanPort(),
            librarySlimmingRecycle: FakeLibrarySlimmingRecyclePort()
        )
        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAssets([seed.assetID])
        await model.findLibrarySlimmingFromSelection()

        await model.analyzeLibrarySlimming(mode: .seeds)

        let cluster = try? XCTUnwrap(model.selectedLibrarySlimmingCluster)
        XCTAssertEqual(cluster?.memberAssetIDs, [seed.assetID])
        XCTAssertEqual(cluster?.kindTitle, "种子照片")
        model.selectLibrarySlimmingMember(seed.assetID, additive: false)
        XCTAssertEqual(model.selectedLibrarySlimmingMemberIDs, [seed.assetID])
        XCTAssertTrue(model.canMoveSelectedLibrarySlimmingMembersToRecycle)
    }

    func testLibrarySlimmingMemberMultiSelectTracksSelection() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "gallery.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset]
        )
        let a = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let b = UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!
        let c = UUID(uuidString: "cccccccc-cccc-4ccc-8ccc-cccccccccccc")!
        let cluster = SlimmingCluster(
            id: UUID(),
            kind: .nearDuplicateScene,
            memberAssetIDs: [a, b, c],
            representativeAssetID: a,
            score: 0.95,
            modelIdentity: .featurePrintOnly
        )
        let stub = StubLibrarySlimmingScanPort()
        stub.seedClusters = [cluster]
        let model = LibraryWorkspaceModel(service: service, librarySlimming: stub)
        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAssets(Set([asset.assetID]), additive: false)
        await model.findLibrarySlimmingFromSelection()
        await model.analyzeLibrarySlimming(mode: .seeds)

        XCTAssertEqual(model.librarySlimmingClusters.count, 1)
        model.selectLibrarySlimmingCluster(nil)
        XCTAssertNil(model.selectedLibrarySlimmingCluster)
        model.ensureLibrarySlimmingClusterSelection()
        XCTAssertEqual(model.selectedLibrarySlimmingClusterID, cluster.id)

        model.selectLibrarySlimmingCluster(model.librarySlimmingClusters[0].id)
        model.selectLibrarySlimmingMember(a, additive: false)
        model.selectLibrarySlimmingMember(b, additive: true)
        XCTAssertEqual(model.selectedLibrarySlimmingMemberIDs, Set([a, b]))
    }

    func testLibrarySlimmingPreviewWheelZoomStaysWithinSupportedRange() {
        var viewport = LibrarySlimmingPreviewViewportState()
        let fittedImageSize = CGSize(width: 800, height: 450)
        let viewportSize = CGSize(width: 800, height: 600)

        viewport.zoom(
            wheelDelta: 200,
            isPrecise: true,
            fittedImageSize: fittedImageSize,
            viewportSize: viewportSize
        )

        XCTAssertEqual(viewport.scale, 8, accuracy: 0.0001)

        viewport.zoom(
            wheelDelta: -200,
            isPrecise: true,
            fittedImageSize: fittedImageSize,
            viewportSize: viewportSize
        )

        XCTAssertEqual(viewport.scale, 1, accuracy: 0.0001)
        XCTAssertEqual(viewport.offset, .zero)
    }

    func testLibrarySlimmingPreviewDragOnlyMovesOverflowAndStaysInsideViewport() {
        var viewport = LibrarySlimmingPreviewViewportState()
        let fittedImageSize = CGSize(width: 800, height: 450)
        let viewportSize = CGSize(width: 800, height: 600)

        viewport.drag(
            by: CGSize(width: 100, height: 100),
            fittedImageSize: fittedImageSize,
            viewportSize: viewportSize
        )

        XCTAssertFalse(
            viewport.canPan(
                fittedImageSize: fittedImageSize,
                viewportSize: viewportSize
            )
        )
        XCTAssertEqual(viewport.offset, .zero)

        viewport.zoom(
            wheelDelta: 200,
            isPrecise: true,
            fittedImageSize: fittedImageSize,
            viewportSize: viewportSize
        )
        viewport.drag(
            by: CGSize(width: 5_000, height: -5_000),
            fittedImageSize: fittedImageSize,
            viewportSize: viewportSize
        )

        XCTAssertTrue(
            viewport.canPan(
                fittedImageSize: fittedImageSize,
                viewportSize: viewportSize
            )
        )
        XCTAssertEqual(viewport.offset.width, 2_800, accuracy: 0.0001)
        XCTAssertEqual(viewport.offset.height, -1_500, accuracy: 0.0001)
    }

    func testLibrarySlimmingPreviewOpensTheLastFocusedSelectedMember() async {
        let sourceID = UUID()
        let first = Self.makeAsset(sourceID: sourceID, fileName: "first.jpg")
        let second = Self.makeAsset(sourceID: sourceID, fileName: "second.jpg")
        let cluster = SlimmingCluster(
            id: UUID(),
            kind: .nearDuplicateScene,
            memberAssetIDs: [first.assetID, second.assetID],
            representativeAssetID: first.assetID,
            score: 0.95,
            modelIdentity: .featurePrintOnly
        )
        let scan = StubLibrarySlimmingScanPort()
        scan.seedClusters = [cluster]
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: [first, second],
                initialItems: [first, second],
                startsConnected: true,
                hasPendingCatalogReconcileJobs: false
            ),
            librarySlimming: scan,
            idlePrewarmInstallEventMonitor: false
        )

        await model.start()
        await model.selectAssets([first.assetID, second.assetID])
        await model.findLibrarySlimmingFromSelection()
        await model.analyzeLibrarySlimming(mode: .seeds)
        model.selectLibrarySlimmingCluster(cluster.id)
        model.selectLibrarySlimmingMember(first.assetID, additive: false)
        model.selectLibrarySlimmingMember(second.assetID, additive: true)

        model.toggleLibrarySlimmingPreview()

        XCTAssertEqual(model.librarySlimmingPreviewAssetID, second.assetID)
        XCTAssertEqual(model.selectedLibrarySlimmingMemberIDs, [second.assetID])
    }

    func testLibrarySlimmingPreviewMovesWithinTheCurrentClusterAndStopsAtBoundaries() async {
        let sourceID = UUID()
        let members = (0 ..< 3).map {
            Self.makeAsset(sourceID: sourceID, fileName: "photo-\($0).jpg")
        }
        let cluster = SlimmingCluster(
            id: UUID(),
            kind: .nearDuplicateScene,
            memberAssetIDs: members.map(\.assetID),
            representativeAssetID: members[0].assetID,
            score: 0.95,
            modelIdentity: .featurePrintOnly
        )
        let scan = StubLibrarySlimmingScanPort()
        scan.seedClusters = [cluster]
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: members,
                initialItems: members,
                startsConnected: true,
                hasPendingCatalogReconcileJobs: false
            ),
            librarySlimming: scan,
            idlePrewarmInstallEventMonitor: false
        )

        await model.start()
        await model.selectAssets(Set(members.map(\.assetID)))
        await model.findLibrarySlimmingFromSelection()
        await model.analyzeLibrarySlimming(mode: .seeds)
        model.selectLibrarySlimmingCluster(cluster.id)
        model.selectLibrarySlimmingMember(members[1].assetID, additive: false)
        model.toggleLibrarySlimmingPreview()

        model.moveLibrarySlimmingPreview(by: 1)
        XCTAssertEqual(model.librarySlimmingPreviewAssetID, members[2].assetID)
        XCTAssertEqual(model.selectedLibrarySlimmingMemberIDs, [members[2].assetID])
        XCTAssertEqual(model.librarySlimmingPreviewNavigation?.position, 3)
        XCTAssertEqual(model.librarySlimmingPreviewNavigation?.totalCount, 3)
        XCTAssertEqual(model.librarySlimmingPreviewNavigation?.canMovePrevious, true)
        XCTAssertEqual(model.librarySlimmingPreviewNavigation?.canMoveNext, false)

        model.moveLibrarySlimmingPreview(by: 1)
        XCTAssertEqual(model.librarySlimmingPreviewAssetID, members[2].assetID)

        model.moveLibrarySlimmingPreview(by: -1)
        XCTAssertEqual(model.librarySlimmingPreviewAssetID, members[1].assetID)
    }

    func testClosingLibrarySlimmingPreviewKeepsTheCurrentMemberSelected() async {
        let harness = await makeLibrarySlimmingPreviewHarness()
        let model = harness.model
        model.selectLibrarySlimmingMember(harness.members[1].assetID, additive: false)
        model.toggleLibrarySlimmingPreview()
        model.moveLibrarySlimmingPreview(by: 1)

        model.closeLibrarySlimmingPreview()

        XCTAssertNil(model.librarySlimmingPreviewAssetID)
        XCTAssertEqual(model.selectedLibrarySlimmingMemberIDs, [harness.members[2].assetID])
    }

    func testLeavingLibrarySlimmingClosesThePreview() async {
        let harness = await makeLibrarySlimmingPreviewHarness()
        let model = harness.model
        model.setLibrarySlimmingWorkspaceActive(true)
        model.selectLibrarySlimmingMember(harness.members[0].assetID, additive: false)
        model.toggleLibrarySlimmingPreview()
        XCTAssertNotNil(model.librarySlimmingPreviewAssetID)

        model.setLibrarySlimmingWorkspaceActive(false)

        XCTAssertNil(model.librarySlimmingPreviewAssetID)
        XCTAssertEqual(model.selectedLibrarySlimmingMemberIDs, [harness.members[0].assetID])
    }

    func testPreparingLibrarySlimmingPreviewDeleteKeepsPreviewAndTargetsOnlyVisibleMember() async {
        let recycle = FakeLibrarySlimmingRecyclePort()
        let harness = await makeLibrarySlimmingPreviewHarness(recycle: recycle)
        let model = harness.model
        model.selectLibrarySlimmingMember(harness.members[0].assetID, additive: false)
        model.selectLibrarySlimmingMember(harness.members[1].assetID, additive: true)
        model.toggleLibrarySlimmingPreview()
        model.moveLibrarySlimmingPreview(by: 1)

        let shouldConfirmDelete = model.prepareLibrarySlimmingPreviewDeletion()

        XCTAssertTrue(shouldConfirmDelete)
        XCTAssertEqual(model.librarySlimmingPreviewAssetID, harness.members[2].assetID)
        XCTAssertEqual(model.selectedLibrarySlimmingMemberIDs, [harness.members[2].assetID])
        XCTAssertTrue(recycle.fastDeleteAssetIDCalls.isEmpty)
        XCTAssertTrue(recycle.moveAssetIDCalls.isEmpty)
    }

    func testDeletingMiddleLibrarySlimmingPreviewAdvancesToNextMember() async {
        let recycle = FakeLibrarySlimmingRecyclePort()
        let harness = await makeLibrarySlimmingPreviewHarness(recycle: recycle)
        let model = harness.model
        model.selectLibrarySlimmingMember(harness.members[1].assetID, additive: false)
        model.toggleLibrarySlimmingPreview()
        XCTAssertTrue(model.prepareLibrarySlimmingPreviewDeletion())

        await model.deleteSelectedLibrarySlimmingMembersImmediately()

        XCTAssertEqual(recycle.fastDeleteAssetIDCalls, [[harness.members[1].assetID]])
        XCTAssertEqual(model.librarySlimmingPreviewAssetID, harness.members[2].assetID)
        XCTAssertEqual(model.selectedLibrarySlimmingMemberIDs, [harness.members[2].assetID])
        XCTAssertEqual(model.librarySlimmingPreviewNavigation?.position, 2)
        XCTAssertEqual(model.librarySlimmingPreviewNavigation?.totalCount, 2)
    }

    func testDeletingLastLibrarySlimmingPreviewFallsBackToPreviousMember() async {
        let recycle = FakeLibrarySlimmingRecyclePort()
        let harness = await makeLibrarySlimmingPreviewHarness(recycle: recycle)
        let model = harness.model
        model.selectLibrarySlimmingMember(harness.members[2].assetID, additive: false)
        model.toggleLibrarySlimmingPreview()
        XCTAssertTrue(model.prepareLibrarySlimmingPreviewDeletion())

        await model.deleteSelectedLibrarySlimmingMembersImmediately()

        XCTAssertEqual(model.librarySlimmingPreviewAssetID, harness.members[1].assetID)
        XCTAssertEqual(model.selectedLibrarySlimmingMemberIDs, [harness.members[1].assetID])
        XCTAssertEqual(model.librarySlimmingPreviewNavigation?.position, 2)
        XCTAssertEqual(model.librarySlimmingPreviewNavigation?.totalCount, 2)
    }

    func testDeletingPreviewClosesItWhenClusterFallsBelowTwoMembers() async {
        let recycle = FakeLibrarySlimmingRecyclePort()
        let harness = await makeLibrarySlimmingPreviewHarness(
            memberCount: 2,
            recycle: recycle
        )
        let model = harness.model
        model.selectLibrarySlimmingMember(harness.members[0].assetID, additive: false)
        model.toggleLibrarySlimmingPreview()
        XCTAssertTrue(model.prepareLibrarySlimmingPreviewDeletion())

        await model.deleteSelectedLibrarySlimmingMembersImmediately()

        XCTAssertNil(model.librarySlimmingPreviewAssetID)
        XCTAssertNil(model.selectedLibrarySlimmingClusterID)
        XCTAssertTrue(model.librarySlimmingClusters.isEmpty)
    }

    func testLibrarySlimmingShiftClickSelectsContiguousMemberRange() async {
        let sourceID = UUID()
        let seed = Self.makeAsset(sourceID: sourceID, fileName: "gallery.jpg")
        let members = [
            UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!,
            UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!,
            UUID(uuidString: "cccccccc-cccc-4ccc-8ccc-cccccccccccc")!,
            UUID(uuidString: "dddddddd-dddd-4ddd-8ddd-dddddddddddd")!,
        ]
        let cluster = SlimmingCluster(
            id: UUID(),
            kind: .nearDuplicateScene,
            memberAssetIDs: members,
            representativeAssetID: members[0],
            score: 0.95,
            modelIdentity: .featurePrintOnly
        )
        let scan = StubLibrarySlimmingScanPort()
        scan.seedClusters = [cluster]
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: [seed],
                initialItems: [seed]
            ),
            librarySlimming: scan
        )
        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAssets([seed.assetID])
        await model.findLibrarySlimmingFromSelection()
        await model.analyzeLibrarySlimming(mode: .seeds)

        model.selectLibrarySlimmingMember(members[1], additive: false)
        model.selectLibrarySlimmingMember(
            members[3],
            additive: false,
            extendRange: true
        )

        XCTAssertEqual(
            model.selectedLibrarySlimmingMemberIDs,
            Set(members[1 ... 3])
        )
    }

    func testLibrarySlimmingMarqueeSelectionKeepsOnlyCurrentClusterMembers() async {
        let sourceID = UUID()
        let seed = Self.makeAsset(sourceID: sourceID, fileName: "gallery.jpg")
        let members = [
            UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!,
            UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!,
            UUID(uuidString: "cccccccc-cccc-4ccc-8ccc-cccccccccccc")!,
        ]
        let cluster = SlimmingCluster(
            id: UUID(),
            kind: .nearDuplicateScene,
            memberAssetIDs: members,
            representativeAssetID: members[0],
            score: 0.95,
            modelIdentity: .featurePrintOnly
        )
        let scan = StubLibrarySlimmingScanPort()
        scan.seedClusters = [cluster]
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: [seed],
                initialItems: [seed]
            ),
            librarySlimming: scan
        )
        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAssets([seed.assetID])
        await model.findLibrarySlimmingFromSelection()
        await model.analyzeLibrarySlimming(mode: .seeds)

        model.selectLibrarySlimmingMembers(
            Set([members[1], members[2], UUID()])
        )

        XCTAssertEqual(
            model.selectedLibrarySlimmingMemberIDs,
            Set([members[1], members[2]])
        )
    }

    func testLibrarySlimmingSelectedClusterPublishesEveryMemberSource() async {
        let sourceAID = UUID()
        let sourceBID = UUID()
        let assetA = Self.makeAsset(
            sourceID: sourceAID,
            fileName: "a.jpg",
            sourceDisplayName: "Apple Photos"
        )
        let assetB = Self.makeAsset(
            sourceID: sourceBID,
            fileName: "b.jpg",
            sourceDisplayName: "2024 下半年 iCloud 备份"
        )
        let cluster = SlimmingCluster(
            id: UUID(),
            kind: .byteIdentical,
            memberAssetIDs: [assetA.assetID, assetB.assetID],
            representativeAssetID: assetA.assetID,
            score: 1,
            modelIdentity: .featurePrintOnly
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceAID,
                displayName: "Apple Photos",
                state: .active
            ),
            reconciledItems: [assetA, assetB],
            initialItems: [assetA, assetB],
            startsConnected: true,
            additionalSources: [
                LibrarySourceSummary(
                    id: sourceBID,
                    displayName: "2024 下半年 iCloud 备份",
                    state: .active
                )
            ],
            assetPageSize: 1,
            hasPendingCatalogReconcileJobs: false
        )
        let slimming = StubLibrarySlimmingScanPort()
        slimming.seedClusters = [cluster]
        let model = LibraryWorkspaceModel(service: service, librarySlimming: slimming)

        await model.start()
        XCTAssertEqual(model.items.map(\.assetID), [assetA.assetID])
        await model.selectAssets([assetA.assetID], additive: false)
        await model.findLibrarySlimmingFromSelection()
        await model.analyzeLibrarySlimming(mode: .seeds)

        for _ in 0 ..< 10_000 {
            if model.librarySlimmingSourceName(for: assetB.assetID) != nil {
                break
            }
            await Task.yield()
        }

        XCTAssertEqual(
            model.librarySlimmingSourceName(for: assetA.assetID),
            "Apple Photos"
        )
        XCTAssertEqual(
            model.librarySlimmingSourceName(for: assetB.assetID),
            "2024 下半年 iCloud 备份"
        )
        XCTAssertEqual(
            model.librarySlimmingSelectedClusterSourceSummary,
            "Apple Photos · 2024 下半年 iCloud 备份"
        )
    }

    func testLibrarySlimmingSelectionSurvivesBackgroundSnapshotRefresh() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "gallery.jpg")
        let a = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let b = UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!
        let c = UUID(uuidString: "cccccccc-cccc-4ccc-8ccc-cccccccccccc")!
        let cluster = SlimmingCluster(
            id: UUID(),
            kind: .nearDuplicateScene,
            memberAssetIDs: [a, b, c],
            representativeAssetID: a,
            score: 0.95,
            modelIdentity: .featurePrintOnly
        )
        let result = LibrarySlimmingScanResult(
            clusters: [cluster],
            pendingAnalysisAssetIDs: [],
            analyzedAssetCount: 3,
            policyVersion: NearDuplicateScenePolicy.policyVersion
        )
        let jobID = UUID()
        let analysis = FakeLibrarySlimmingAnalysisJobPort(
            snapshot: LibrarySlimmingAnalysisJobSnapshot(
                jobID: jobID,
                state: .completed,
                controlRequest: .none,
                progress: JobProgress(completed: 3, total: 3),
                result: result
            ),
            summary: LibrarySlimmingAnalysisJobSummary(
                jobID: jobID,
                mode: .catalog,
                state: .completed,
                controlRequest: .none,
                progress: JobProgress(completed: 3, total: 3),
                attempts: 1,
                maxAttempts: 10,
                memberCount: 3,
                seedCount: 0,
                clusterCount: 1,
                hasResult: true,
                createdAtMs: 1,
                updatedAtMs: 1
            )
        )
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: [asset],
                initialItems: [asset],
                startsConnected: true,
                hasPendingCatalogReconcileJobs: false
            ),
            librarySlimmingAnalysis: analysis,
            librarySlimmingRecycle: FakeLibrarySlimmingRecyclePort(),
            idlePrewarmInstallEventMonitor: false
        )

        await model.start()
        model.selectLibrarySlimmingCluster(cluster.id)
        model.selectLibrarySlimmingMember(b, additive: false)
        XCTAssertEqual(model.selectedLibrarySlimmingMemberIDs, [b])

        await model.applicationDidBecomeActive()

        XCTAssertEqual(model.selectedLibrarySlimmingClusterID, cluster.id)
        XCTAssertEqual(model.selectedLibrarySlimmingMemberIDs, [b])
    }

    func testLibrarySlimmingRestoredHistoricalMemberUsesCurrentSuccessor() async {
        let sourceID = UUID()
        let historical = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let successor = UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!
        let companion = UUID(uuidString: "cccccccc-cccc-4ccc-8ccc-cccccccccccc")!
        let cluster = SlimmingCluster(
            id: UUID(),
            kind: .nearDuplicateScene,
            memberAssetIDs: [historical, companion],
            representativeAssetID: historical,
            score: 0.95,
            modelIdentity: .featurePrintOnly
        )
        let result = LibrarySlimmingScanResult(
            clusters: [cluster],
            pendingAnalysisAssetIDs: [],
            analyzedAssetCount: 2,
            policyVersion: NearDuplicateScenePolicy.policyVersion
        )
        let jobID = UUID()
        let analysis = FakeLibrarySlimmingAnalysisJobPort(
            snapshot: LibrarySlimmingAnalysisJobSnapshot(
                jobID: jobID,
                state: .completed,
                controlRequest: .none,
                progress: JobProgress(completed: 2, total: 2),
                result: result
            ),
            summary: LibrarySlimmingAnalysisJobSummary(
                jobID: jobID,
                mode: .seeds,
                state: .completed,
                controlRequest: .none,
                progress: JobProgress(completed: 2, total: 2),
                attempts: 1,
                maxAttempts: 5,
                memberCount: 2,
                seedCount: 1,
                clusterCount: 1,
                hasResult: true,
                createdAtMs: 1,
                updatedAtMs: 1
            )
        )
        let recycle = FakeLibrarySlimmingRecyclePort(
            restoredAssetReplacements: [historical: successor]
        )
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: [
                    Self.makeAsset(sourceID: sourceID, assetID: successor),
                    Self.makeAsset(sourceID: sourceID, assetID: companion),
                ],
                startsConnected: true
            ),
            librarySlimmingAnalysis: analysis,
            librarySlimmingRecycle: recycle,
            idlePrewarmInstallEventMonitor: false
        )

        await model.start()

        XCTAssertEqual(
            model.selectedLibrarySlimmingCluster?.memberAssetIDs,
            [successor, companion]
        )
        XCTAssertEqual(
            model.selectedLibrarySlimmingCluster?.representativeAssetID,
            successor
        )
    }

    func testResumeLibrarySlimmingAnalysisRunsImmediatelyAndRefreshesSelectedJob() async {
        let jobID = UUID()
        let analysis = ResumeLibrarySlimmingAnalysisJobPort(jobID: jobID)
        let model = makeResumeLibrarySlimmingModel(analysis: analysis)

        await model.start()
        XCTAssertEqual(model.librarySlimmingAnalysisJobID, jobID)
        XCTAssertTrue(model.canResumeLibrarySlimmingAnalysis)

        await model.resumeLibrarySlimmingAnalysis()

        XCTAssertEqual(analysis.resumeCallCount, 1)
        XCTAssertEqual(analysis.runPendingCallCount, 1)
        XCTAssertEqual(model.selectedLibrarySlimmingAnalysisJob?.state, .completed)
        XCTAssertFalse(model.isAnalyzingLibrarySlimming)
    }

    func testResumeLibrarySlimmingAnalysisShowsRunningWhileWorkerIsActive() async {
        let jobID = UUID()
        let analysis = ResumeLibrarySlimmingAnalysisJobPort(
            jobID: jobID,
            blocksRunPending: true
        )
        let model = makeResumeLibrarySlimmingModel(analysis: analysis)

        await model.start()
        let resumeTask = Task { await model.resumeLibrarySlimmingAnalysis() }
        defer { analysis.releaseBlockedRunPending() }

        for _ in 0 ..< 10_000 {
            if analysis.hasStartedBlockedRunPending {
                break
            }
            await Task.yield()
        }
        for _ in 0 ..< 10_000 {
            if model.selectedLibrarySlimmingAnalysisJob?.state == .running {
                break
            }
            await Task.yield()
        }

        XCTAssertEqual(model.selectedLibrarySlimmingAnalysisJob?.state, .running)
        XCTAssertTrue(model.canPauseLibrarySlimmingAnalysis)
        XCTAssertFalse(model.canResumeLibrarySlimmingAnalysis)

        analysis.releaseBlockedRunPending()
        await resumeTask.value
    }

    func testResumeLibrarySlimmingAnalysisRunsImmediatelyAndSurfacesWorkerFailure() async {
        let jobID = UUID()
        let analysis = ResumeLibrarySlimmingAnalysisJobPort(
            jobID: jobID,
            failsRunPending: true
        )
        let model = makeResumeLibrarySlimmingModel(analysis: analysis)

        await model.start()
        XCTAssertEqual(model.librarySlimmingAnalysisJobID, jobID)
        XCTAssertTrue(model.canResumeLibrarySlimmingAnalysis)

        await model.resumeLibrarySlimmingAnalysis()

        XCTAssertEqual(analysis.resumeCallCount, 1)
        XCTAssertEqual(analysis.runPendingCallCount, 1)
        XCTAssertEqual(
            model.librarySlimmingStatusMessage,
            "继续分析失败：测试工作器启动失败"
        )
        XCTAssertFalse(model.isAnalyzingLibrarySlimming)
    }

    func testResumePendingLibrarySlimmingAnalysisRearmsJobBeforeRunning() async {
        let jobID = UUID()
        let analysis = ResumeLibrarySlimmingAnalysisJobPort(jobID: jobID)
        let model = makeResumeLibrarySlimmingModel(analysis: analysis)

        await model.start()
        analysis.setState(.pending)
        await model.refreshLibrarySlimmingAnalysisJobs()
        XCTAssertTrue(model.canResumeLibrarySlimmingAnalysis)

        await model.resumeLibrarySlimmingAnalysis()

        XCTAssertEqual(analysis.resumeCallCount, 1)
        XCTAssertEqual(analysis.runPendingCallCount, 1)
        XCTAssertEqual(model.selectedLibrarySlimmingAnalysisJob?.state, .completed)
    }

    func testSwitchingToVideoStartsMonitoringPendingAnalysisJob() async {
        let jobID = UUID()
        let analysis = ResumeLibrarySlimmingAnalysisJobPort(
            jobID: jobID,
            mediaKind: .video,
            initialState: .pending
        )
        let model = makeResumeLibrarySlimmingModel(analysis: analysis)

        await model.start()
        await model.setLibrarySlimmingWorkspaceMediaKind(.video)

        for _ in 0 ..< 10_000 {
            if model.librarySlimmingAnalysisJobs.first?.state == .completed {
                break
            }
            await Task.yield()
        }

        XCTAssertEqual(analysis.runPendingCallCount, 1)
        XCTAssertEqual(model.librarySlimmingAnalysisJobs.first?.state, .completed)
        XCTAssertFalse(model.canResumeLibrarySlimmingAnalysis)
    }

    private func makeResumeLibrarySlimmingModel(
        analysis: any LibrarySlimmingAnalysisJobPort
    ) -> LibraryWorkspaceModel {
        LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: UUID(),
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: [],
                initialItems: [],
                startsConnected: true,
                hasPendingCatalogReconcileJobs: false
            ),
            librarySlimmingAnalysis: analysis,
            librarySlimmingRecycle: FakeLibrarySlimmingRecyclePort(),
            catalogProgressRefreshInterval: .milliseconds(1),
            idlePrewarmInstallEventMonitor: false
        )
    }

    func testLibrarySlimmingMoveToRecycleDisabledReasonRequiresSelection() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "gallery.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset]
        )
        let a = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let b = UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!
        let cluster = SlimmingCluster(
            id: UUID(),
            kind: .nearDuplicateScene,
            memberAssetIDs: [a, b],
            representativeAssetID: a,
            score: 0.95,
            modelIdentity: .featurePrintOnly
        )
        let stub = StubLibrarySlimmingScanPort()
        stub.seedClusters = [cluster]
        let recycle = FakeLibrarySlimmingRecyclePort()
        let model = LibraryWorkspaceModel(
            service: service,
            librarySlimming: stub,
            librarySlimmingRecycle: recycle
        )
        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAssets(Set([asset.assetID]), additive: false)
        await model.findLibrarySlimmingFromSelection()
        await model.analyzeLibrarySlimming(mode: .seeds)
        model.selectLibrarySlimmingCluster(cluster.id)

        XCTAssertEqual(
            model.librarySlimmingMoveToRecycleDisabledReason,
            "请先选择要删除或回收的照片"
        )
        model.selectLibrarySlimmingMember(a, additive: false)
        XCTAssertNil(model.librarySlimmingMoveToRecycleDisabledReason)
        XCTAssertTrue(model.canMoveSelectedLibrarySlimmingMembersToRecycle)
    }

    func testLibrarySlimmingMoveToRecycleConfirmationPreferenceSkipsDialog() async {
        let defaults = UserDefaults(suiteName: "LibrarySlimmingMoveToRecycleConfirmationPreferenceSkipsDialog")!
        defaults.removePersistentDomain(forName: "LibrarySlimmingMoveToRecycleConfirmationPreferenceSkipsDialog")
        let preferences = UserDefaultsLibrarySlimmingRecycleConfirmationPreferenceStore(defaults: defaults)
        XCTAssertFalse(preferences.skipsMoveConfirmation)

        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "gallery.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset]
        )
        let a = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let b = UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!
        let cluster = SlimmingCluster(
            id: UUID(),
            kind: .nearDuplicateScene,
            memberAssetIDs: [a, b],
            representativeAssetID: a,
            score: 0.95,
            modelIdentity: .featurePrintOnly
        )
        let stub = StubLibrarySlimmingScanPort()
        stub.seedClusters = [cluster]
        let recycle = FakeLibrarySlimmingRecyclePort()
        let model = LibraryWorkspaceModel(
            service: service,
            librarySlimming: stub,
            librarySlimmingRecycle: recycle,
            librarySlimmingRecycleConfirmationPreferences: preferences
        )
        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAssets(Set([asset.assetID]), additive: false)
        await model.findLibrarySlimmingFromSelection()
        await model.analyzeLibrarySlimming(mode: .seeds)
        model.selectLibrarySlimmingCluster(cluster.id)
        model.selectLibrarySlimmingMember(a, additive: false)

        preferences.skipsMoveConfirmation = true
        XCTAssertTrue(model.skipsLibrarySlimmingMoveToRecycleConfirmation)
        await model.moveSelectedLibrarySlimmingMembersToRecycle()
        XCTAssertEqual(recycle.moveAssetIDCalls, [[a]])
    }

    func testLibrarySlimmingSpaceFirstDeleteUsesPermanentDeletePath() async throws {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "fast-delete.jpg")
        let cluster = SlimmingCluster(
            id: UUID(),
            kind: .nearDuplicateScene,
            memberAssetIDs: [asset.assetID],
            representativeAssetID: asset.assetID,
            score: 0.98,
            modelIdentity: .featurePrintOnly
        )
        let scan = StubLibrarySlimmingScanPort()
        scan.seedClusters = [cluster]
        let recycle = FakeLibrarySlimmingRecyclePort(blocksMove: true, blocksList: true)
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: [asset],
                initialItems: [asset],
                startsConnected: true,
                hasPendingCatalogReconcileJobs: false
            ),
            librarySlimming: scan,
            librarySlimmingRecycle: recycle,
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()
        await model.selectAssets([asset.assetID])
        await model.findLibrarySlimmingFromSelection()
        await model.analyzeLibrarySlimming(mode: .seeds)
        let presentedClusterID = try XCTUnwrap(model.librarySlimmingClusters.first?.id)
        model.selectLibrarySlimmingCluster(presentedClusterID)
        model.selectLibrarySlimmingMember(asset.assetID, additive: false)

        let deletion = Task { @MainActor in
            await model.deleteSelectedLibrarySlimmingMembersImmediately()
        }
        for _ in 0 ..< 100 where !model.librarySlimmingRecyclePendingAssetIDs.contains(asset.assetID) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(model.isMutatingLibrarySlimmingRecycle)
        XCTAssertEqual(model.selectedLibrarySlimmingMemberIDs, [asset.assetID])
        XCTAssertTrue(model.librarySlimmingClusters.contains { $0.memberAssetIDs.contains(asset.assetID) })
        recycle.releaseBlockedMove()
        let refreshing = await Task.detached { recycle.waitUntilListRefreshStarts() }.value
        XCTAssertTrue(refreshing)
        XCTAssertTrue(model.librarySlimmingRecyclePendingAssetIDs.isEmpty)
        let deletionMessage = model.librarySlimmingStatusMessage
        await model.analyzeLibrarySlimming(mode: .seeds)
        XCTAssertTrue(model.librarySlimmingClusters.isEmpty)
        recycle.releaseBlockedListRefresh()
        await deletion.value

        XCTAssertEqual(recycle.fastDeleteAssetIDCalls, [[asset.assetID]])
        XCTAssertTrue(recycle.moveAssetIDCalls.isEmpty)
        XCTAssertTrue(model.librarySlimmingClusters.isEmpty)
        XCTAssertEqual(
            deletionMessage,
            "已永久删除 1 张，来源空间已可回收"
        )
    }

    func testLibrarySlimmingFastDeleteFailureKeepsCardAndSelectionInPlace() async throws {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "fast-delete.jpg")
        let cluster = SlimmingCluster(
            id: UUID(),
            kind: .nearDuplicateScene,
            memberAssetIDs: [asset.assetID],
            representativeAssetID: asset.assetID,
            score: 0.98,
            modelIdentity: .featurePrintOnly
        )
        let scan = StubLibrarySlimmingScanPort()
        scan.seedClusters = [cluster]
        let recycle = FakeLibrarySlimmingRecyclePort(
            moveOutcomes: [.init(
                recycledEntryIDs: [], skippedPhotosAssetIDs: [], failedAssetIDs: [asset.assetID],
                authorizationRequiredSourceIDs: [], authorizationRequiredAssetIDs: [],
                authorizationDeniedPhotosAssetIDs: [], sourceChangedAssetIDs: [asset.assetID]
            )],
            blocksMove: true,
            blocksList: true
        )
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: [asset],
                initialItems: [asset],
                startsConnected: true,
                hasPendingCatalogReconcileJobs: false
            ),
            librarySlimming: scan,
            librarySlimmingRecycle: recycle,
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()
        await model.selectAssets([asset.assetID])
        await model.findLibrarySlimmingFromSelection()
        await model.analyzeLibrarySlimming(mode: .seeds)
        let presentedClusterID = try XCTUnwrap(model.librarySlimmingClusters.first?.id)
        model.selectLibrarySlimmingCluster(presentedClusterID)
        model.selectLibrarySlimmingMember(asset.assetID, additive: false)

        let deletion = Task { @MainActor in
            await model.deleteSelectedLibrarySlimmingMembersImmediately()
        }
        for _ in 0 ..< 100 where !model.librarySlimmingRecyclePendingAssetIDs.contains(asset.assetID) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(model.isMutatingLibrarySlimmingRecycle)
        XCTAssertEqual(model.selectedLibrarySlimmingMemberIDs, [asset.assetID])
        XCTAssertTrue(model.librarySlimmingClusters.contains { $0.memberAssetIDs.contains(asset.assetID) })
        recycle.releaseBlockedMove()
        let refreshing = await Task.detached { recycle.waitUntilListRefreshStarts() }.value
        XCTAssertTrue(refreshing)
        XCTAssertTrue(model.librarySlimmingRecyclePendingAssetIDs.isEmpty)
        let deletionMessage = model.librarySlimmingStatusMessage
        XCTAssertEqual(model.selectedLibrarySlimmingMemberIDs, [asset.assetID])
        // A refreshed copy of the old analysis must keep the failed card visible.
        await model.analyzeLibrarySlimming(mode: .seeds)
        XCTAssertTrue(model.librarySlimmingClusters.contains { $0.memberAssetIDs.contains(asset.assetID) })
        recycle.releaseBlockedListRefresh()
        await deletion.value

        XCTAssertEqual(recycle.fastDeleteAssetIDCalls, [[asset.assetID]])
        XCTAssertTrue(recycle.moveAssetIDCalls.isEmpty)
        XCTAssertTrue(model.librarySlimmingClusters.contains { $0.memberAssetIDs.contains(asset.assetID) })
        // Explicitly starting another analysis resets selection by design;
        // deletion settlement's selection was checked before that refresh.
        XCTAssertFalse(model.isMutatingLibrarySlimmingRecycle)
        XCTAssertTrue(model.librarySlimmingRecyclePendingAssetIDs.isEmpty)
        XCTAssertEqual(
            deletionMessage,
            "未删除 1 张，照片已保留（文件校验未通过；请刷新该来源后重试）"
        )
    }

    func testLibrarySlimmingFastDeleteRetainsFavoriteMemberFromMultiSelection() async throws {
        let sourceID = UUID()
        let assets = (0 ..< 5).map {
            Self.makeAsset(sourceID: sourceID, fileName: "favorite-protection-\($0).jpg")
        }
        let favoriteAssetID = assets[1].assetID
        let cluster = SlimmingCluster(
            id: UUID(),
            kind: .nearDuplicateScene,
            memberAssetIDs: assets.map(\.assetID),
            representativeAssetID: assets[0].assetID,
            score: 0.94,
            modelIdentity: .featurePrintOnly
        )
        let scan = StubLibrarySlimmingScanPort()
        scan.seedClusters = [cluster]
        let recycle = FakeLibrarySlimmingRecyclePort()
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: assets,
                initialItems: assets,
                startsConnected: true,
                hasPendingCatalogReconcileJobs: false,
                favoriteStates: [
                    favoriteAssetID: MediaFavoriteState(
                        assetID: favoriteAssetID,
                        isFavorite: true,
                        photosObservedValue: nil,
                        syncStatus: .localOnly,
                        intentRevision: 1,
                        requestedAtMs: 1,
                        photosObservedModifiedAtMs: nil,
                        lastErrorCode: nil
                    ),
                ]
            ),
            librarySlimming: scan,
            librarySlimmingRecycle: recycle,
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()
        await model.selectAssets(Set(assets.map(\.assetID)))
        await model.findLibrarySlimmingFromSelection()
        await model.analyzeLibrarySlimming(mode: .seeds)
        let presentedClusterID = try XCTUnwrap(model.librarySlimmingClusters.first?.id)
        model.selectLibrarySlimmingCluster(presentedClusterID)
        model.selectLibrarySlimmingMembers(
            [assets[0].assetID, favoriteAssetID, assets[2].assetID]
        )

        XCTAssertEqual(model.selectedLibrarySlimmingRemovalCandidateCount, 2)
        await model.deleteSelectedLibrarySlimmingMembersImmediately()

        XCTAssertEqual(
            Set(try XCTUnwrap(recycle.fastDeleteAssetIDCalls.first)),
            [assets[0].assetID, assets[2].assetID]
        )
        XCTAssertEqual(model.selectedLibrarySlimmingMemberIDs, [favoriteAssetID])
        XCTAssertTrue(
            model.librarySlimmingClusters.contains {
                $0.memberAssetIDs.contains(favoriteAssetID)
            }
        )
        XCTAssertEqual(
            model.librarySlimmingStatusMessage,
            "已永久删除 2 张，来源空间已可回收 · 已保留 1 张红心照片"
        )
    }

    func testInspectorDeleteUsesLibrarySlimmingFastDeleteAndRemovesAssetFromGallery() async {
        let sourceID = UUID()
        let assets = (0 ..< 3).map {
            Self.makeAsset(sourceID: sourceID, fileName: "gallery-\($0).jpg")
        }
        let recycle = FakeLibrarySlimmingRecyclePort()
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: assets,
                initialItems: assets,
                startsConnected: true,
                hasPendingCatalogReconcileJobs: false
            ),
            librarySlimmingRecycle: recycle,
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()
        await model.selectAssets([assets[1].assetID])

        XCTAssertTrue(model.canDeleteSelectedAssetsImmediately)

        await model.deleteSelectedAssetsImmediately()

        XCTAssertEqual(recycle.fastDeleteAssetIDCalls, [[assets[1].assetID]])
        XCTAssertTrue(recycle.moveAssetIDCalls.isEmpty)
        XCTAssertEqual(model.items.map(\.assetID), [assets[0].assetID, assets[2].assetID])
        XCTAssertFalse(model.selectedAssetIDs.contains(assets[1].assetID))
        XCTAssertEqual(
            model.librarySlimmingRecycleActionMessage,
            "已永久删除 1 张，来源空间已可回收"
        )
    }

    func testSinglePhotoDeleteContinuesWithTheNextVisiblePhoto() async {
        let sourceID = UUID()
        let assets = (0 ..< 3).map {
            Self.makeAsset(sourceID: sourceID, fileName: "single-photo-\($0).jpg")
        }
        let recycle = FakeLibrarySlimmingRecyclePort()
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: assets,
                initialItems: assets,
                startsConnected: true,
                hasPendingCatalogReconcileJobs: false
            ),
            librarySlimmingRecycle: recycle,
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()
        await model.openSinglePhotoView(assetID: assets[1].assetID)

        await model.deleteSelectedAssetsImmediately()

        XCTAssertEqual(recycle.fastDeleteAssetIDCalls, [[assets[1].assetID]])
        XCTAssertEqual(model.items.map(\.assetID), [assets[0].assetID, assets[2].assetID])
        XCTAssertTrue(model.isSinglePhotoPresented)
        XCTAssertEqual(model.primarySelectedAssetID, assets[2].assetID)
        XCTAssertEqual(model.singlePhotoNavigation?.fileName, "single-photo-2.jpg")
        XCTAssertEqual(model.singlePhotoNavigation?.position, 2)
        XCTAssertEqual(model.singlePhotoNavigation?.loadedCount, 2)
    }

    func testInspectorDeleteAvailabilityAndFavoriteWarningFollowCurrentSelection() async {
        let sourceID = UUID()
        let assets = (0 ..< 2).map {
            Self.makeAsset(sourceID: sourceID, fileName: "protected-\($0).jpg")
        }
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: assets,
                initialItems: assets,
                startsConnected: true,
                hasPendingCatalogReconcileJobs: false,
                favoriteStates: [
                    assets[0].assetID: MediaFavoriteState(
                        assetID: assets[0].assetID,
                        isFavorite: true,
                        photosObservedValue: nil,
                        syncStatus: .localOnly,
                        intentRevision: 1,
                        requestedAtMs: 1,
                        photosObservedModifiedAtMs: nil,
                        lastErrorCode: nil
                    ),
                ]
            ),
            librarySlimmingRecycle: FakeLibrarySlimmingRecyclePort(),
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()

        XCTAssertFalse(model.canDeleteSelectedAssetsImmediately)
        XCTAssertEqual(
            model.selectedAssetDeleteDisabledReason,
            "请先选择要删除的照片或视频"
        )

        await model.selectAssets(Set(assets.map(\.assetID)))

        XCTAssertTrue(model.canDeleteSelectedAssetsImmediately)
        XCTAssertNil(model.selectedAssetDeleteDisabledReason)
        XCTAssertEqual(model.selectedAssetDeletionFavoriteProtectionCount, 1)
    }

    func testLibrarySlimmingRecyclePublishesPendingStateBeforePhysicalMoveFinishes() async throws {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "slow-disk.jpg")
        let cluster = SlimmingCluster(
            id: UUID(),
            kind: .nearDuplicateScene,
            memberAssetIDs: [asset.assetID],
            representativeAssetID: asset.assetID,
            score: 0.98,
            modelIdentity: .featurePrintOnly
        )
        let scan = StubLibrarySlimmingScanPort()
        scan.seedClusters = [cluster]
        let recycle = FakeLibrarySlimmingRecyclePort(blocksMove: true)
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: [asset],
                initialItems: [asset],
                startsConnected: true,
                hasPendingCatalogReconcileJobs: false
            ),
            librarySlimming: scan,
            librarySlimmingRecycle: recycle,
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()
        await model.selectAssets([asset.assetID])
        await model.findLibrarySlimmingFromSelection()
        await model.analyzeLibrarySlimming(mode: .seeds)
        let presentedClusterID = try XCTUnwrap(model.librarySlimmingClusters.first?.id)
        model.selectLibrarySlimmingCluster(presentedClusterID)
        model.selectLibrarySlimmingMember(asset.assetID, additive: false)

        let moveTask = Task { @MainActor in
            await model.moveSelectedLibrarySlimmingMembersToRecycle()
        }
        for _ in 0 ..< 100
        where !model.librarySlimmingRecyclePendingAssetIDs.contains(asset.assetID) {
            try? await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertTrue(model.isMutatingLibrarySlimmingRecycle)
        XCTAssertEqual(model.librarySlimmingRecyclePendingAssetIDs, [asset.assetID])
        XCTAssertTrue(model.librarySlimmingClusters.isEmpty)
        XCTAssertEqual(
            model.librarySlimmingStatusMessage,
            "后台安全转移中：已完成 1/1"
        )
        XCTAssertEqual(
            model.librarySlimmingMoveToRecycleDisabledReason,
            "正在处理删除或回收…"
        )

        recycle.releaseBlockedMove()
        await moveTask.value
        XCTAssertTrue(model.librarySlimmingRecyclePendingAssetIDs.isEmpty)
        XCTAssertFalse(model.isMutatingLibrarySlimmingRecycle)
        XCTAssertEqual(model.librarySlimmingClusters.map(\.id), [presentedClusterID])
        XCTAssertEqual(model.selectedLibrarySlimmingMemberIDs, [asset.assetID])
    }

    func testLibrarySlimmingMoveConfirmationSubmitsExactlyOnce() {
        var persistedSkipValues: [Bool] = []
        var submissionCount = 0

        LibrarySlimmingMoveConfirmationAction.confirm(
            canPersistSkip: true,
            suppressFutureConfirmation: true,
            setSkipsConfirmation: { persistedSkipValues.append($0) },
            submit: { submissionCount += 1 }
        )

        XCTAssertEqual(persistedSkipValues, [true])
        XCTAssertEqual(submissionCount, 1)
    }

    func testLibrarySlimmingClusterPaginationBoundsInitialAndNextPage() {
        XCTAssertEqual(
            LibrarySlimmingClusterPagination.visibleCount(totalCount: 3_732, limit: 100),
            100
        )
        XCTAssertEqual(
            LibrarySlimmingClusterPagination.nextLimit(currentLimit: 100, totalCount: 3_732),
            200
        )
        XCTAssertEqual(
            LibrarySlimmingClusterPagination.nextLimit(currentLimit: 3_700, totalCount: 3_732),
            3_732
        )
    }

    func testLibrarySlimmingReviewActionsMoveGroupsBetweenPersistentQueues() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "queue.jpg")
        let firstMembers = [UUID(), UUID()]
        let secondMembers = [UUID(), UUID()]
        let first = SlimmingCluster(
            id: UUID(),
            kind: .perceptualDuplicate,
            memberAssetIDs: firstMembers,
            representativeAssetID: firstMembers[0],
            score: 0.94,
            modelIdentity: .featurePrintOnly
        )
        let second = SlimmingCluster(
            id: UUID(),
            kind: .perceptualDuplicate,
            memberAssetIDs: secondMembers,
            representativeAssetID: secondMembers[0],
            score: 0.91,
            modelIdentity: .featurePrintOnly
        )
        let result = LibrarySlimmingScanResult(
            clusters: [first, second],
            pendingAnalysisAssetIDs: [],
            analyzedAssetCount: 4,
            policyVersion: NearDuplicateScenePolicy.policyVersion
        )
        let jobID = UUID()
        let analysis = FakeLibrarySlimmingAnalysisJobPort(
            snapshot: LibrarySlimmingAnalysisJobSnapshot(
                jobID: jobID,
                state: .completed,
                controlRequest: .none,
                progress: JobProgress(completed: 4, total: 4),
                result: result
            ),
            summary: LibrarySlimmingAnalysisJobSummary(
                jobID: jobID,
                mode: .catalog,
                state: .completed,
                controlRequest: .none,
                progress: JobProgress(completed: 4, total: 4),
                attempts: 1,
                maxAttempts: 10,
                memberCount: 4,
                seedCount: 0,
                clusterCount: 2,
                hasResult: true,
                createdAtMs: 1,
                updatedAtMs: 1
            )
        )
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: [asset],
                initialItems: [asset],
                startsConnected: true,
                hasPendingCatalogReconcileJobs: false
            ),
            librarySlimmingAnalysis: analysis,
            librarySlimmingRecycle: FakeLibrarySlimmingRecyclePort(),
            idlePrewarmInstallEventMonitor: false
        )

        await model.start()
        await model.applicationDidBecomeActive()
        XCTAssertEqual(model.visibleLibrarySlimmingClusters.map(\.id), [first.id, second.id])

        await model.setLibrarySlimmingClusterReviewDisposition(
            clusterID: first.id,
            disposition: .confirmed
        )

        XCTAssertEqual(model.visibleLibrarySlimmingClusters.map(\.id), [second.id])
        XCTAssertEqual(model.selectedLibrarySlimmingClusterID, second.id)
        XCTAssertEqual(model.librarySlimmingClusterCount(in: .confirmed), 1)
        XCTAssertEqual(analysis.reviewDisposition(for: first.id), .confirmed)

        model.selectLibrarySlimmingClusterQueueScope(.confirmed)
        XCTAssertEqual(model.visibleLibrarySlimmingClusters.map(\.id), [first.id])
        XCTAssertEqual(model.selectedLibrarySlimmingClusterID, first.id)

        await model.setLibrarySlimmingClusterReviewDisposition(
            clusterID: first.id,
            disposition: nil
        )
        XCTAssertTrue(model.visibleLibrarySlimmingClusters.isEmpty)
        XCTAssertNil(model.selectedLibrarySlimmingClusterID)
        XCTAssertNil(analysis.reviewDisposition(for: first.id))

        model.selectLibrarySlimmingClusterQueueScope(.pending)
        XCTAssertEqual(model.visibleLibrarySlimmingClusters.map(\.id), [first.id, second.id])
        XCTAssertEqual(model.selectedLibrarySlimmingClusterID, first.id)

        await model.setLibrarySlimmingClusterReviewDisposition(
            clusterID: first.id,
            disposition: .ignored
        )
        XCTAssertEqual(model.visibleLibrarySlimmingClusters.map(\.id), [second.id])
        XCTAssertEqual(model.librarySlimmingClusterCount(in: .ignored), 1)
        XCTAssertEqual(analysis.reviewDisposition(for: first.id), .ignored)

        model.selectLibrarySlimmingClusterQueueScope(.ignored)
        await model.applicationDidBecomeActive()
        XCTAssertEqual(model.visibleLibrarySlimmingClusters.map(\.id), [first.id])
        XCTAssertEqual(model.selectedLibrarySlimmingClusterID, first.id)
    }

    func testLibrarySlimmingConfirmedQueueRetainsHistoricalClusterReducedToOneMember() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "history.jpg")
        let members = [UUID(), UUID()]
        let cluster = SlimmingCluster(
            id: UUID(),
            kind: .perceptualDuplicate,
            memberAssetIDs: members,
            representativeAssetID: members[0],
            score: 0.92,
            modelIdentity: .featurePrintOnly
        )
        let result = LibrarySlimmingScanResult(
            clusters: [cluster],
            pendingAnalysisAssetIDs: [],
            analyzedAssetCount: members.count,
            policyVersion: NearDuplicateScenePolicy.policyVersion
        )
        let jobID = UUID()
        let analysis = FakeLibrarySlimmingAnalysisJobPort(
            snapshot: LibrarySlimmingAnalysisJobSnapshot(
                jobID: jobID,
                state: .completed,
                controlRequest: .none,
                progress: JobProgress(completed: 2, total: 2),
                result: result
            ),
            summary: LibrarySlimmingAnalysisJobSummary(
                jobID: jobID,
                mode: .catalog,
                state: .completed,
                controlRequest: .none,
                progress: JobProgress(completed: 2, total: 2),
                attempts: 1,
                maxAttempts: 10,
                memberCount: 2,
                seedCount: 0,
                clusterCount: 1,
                hasResult: true,
                createdAtMs: 1,
                updatedAtMs: 2
            ),
            reviewDispositions: [cluster.id: .confirmed]
        )
        let recycle = FakeLibrarySlimmingRecyclePort(
            entries: [
                RecycleEntryRecord(
                    id: UUID(),
                    assetID: members[0],
                    sourceID: sourceID,
                    sourceKind: .file,
                    trashedAtMs: 3,
                    purgeAfterMs: 4,
                    state: .recycled,
                    quarantineRelativePath: "objects/history.jpg",
                    originalRelativePath: "history.jpg",
                    photosLocalIdentifier: nil,
                    errorCode: nil,
                    fileName: "history.jpg"
                ),
            ]
        )
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: [asset],
                initialItems: [asset],
                startsConnected: true,
                hasPendingCatalogReconcileJobs: false
            ),
            librarySlimmingAnalysis: analysis,
            librarySlimmingRecycle: recycle,
            idlePrewarmInstallEventMonitor: false
        )

        await model.start()
        await model.applicationDidBecomeActive()

        XCTAssertTrue(model.visibleLibrarySlimmingClusters.isEmpty)
        XCTAssertEqual(model.librarySlimmingClusterCount(in: .confirmed), 1)
        model.selectLibrarySlimmingClusterQueueScope(.confirmed)
        let historical = try? XCTUnwrap(model.visibleLibrarySlimmingClusters.first)
        XCTAssertEqual(historical?.id, cluster.id)
        XCTAssertEqual(historical?.memberAssetIDs, [members[1]])
        XCTAssertEqual(historical?.originalMemberCount, 2)
        XCTAssertEqual(historical?.isHistoricalProcessedRecord, true)

        await model.setLibrarySlimmingClusterReviewDisposition(
            clusterID: cluster.id,
            disposition: nil
        )
        XCTAssertTrue(model.visibleLibrarySlimmingClusters.isEmpty)
        XCTAssertEqual(model.librarySlimmingClusterCount(in: .confirmed), 0)
        XCTAssertNil(analysis.reviewDisposition(for: cluster.id))

        model.selectLibrarySlimmingClusterQueueScope(.pending)
        XCTAssertTrue(model.visibleLibrarySlimmingClusters.isEmpty)
    }

    func testLibrarySlimmingRecyclePaginationBoundsLargeRecycleBin() {
        XCTAssertEqual(
            LibrarySlimmingRecyclePagination.visibleCount(totalCount: 6_121, limit: 100),
            100
        )
        XCTAssertEqual(
            LibrarySlimmingRecyclePagination.nextLimit(currentLimit: 100, totalCount: 6_121),
            200
        )
        XCTAssertEqual(
            LibrarySlimmingRecyclePagination.nextLimit(currentLimit: 6_100, totalCount: 6_121),
            6_121
        )
    }

    func testLibrarySlimmingRecycleScopesCountAndFilterVisibleCategories() {
        let sourceID = UUID()
        let photosEntry = RecycleEntryRecord(
            id: UUID(),
            assetID: UUID(),
            sourceID: sourceID,
            sourceKind: .photos,
            trashedAtMs: 1,
            purgeAfterMs: 2,
            state: .recycled,
            quarantineRelativePath: nil,
            originalRelativePath: nil,
            photosLocalIdentifier: "photos-1",
            errorCode: nil,
            fileName: "photo.heic"
        )
        let fileEntry = RecycleEntryRecord(
            id: UUID(),
            assetID: UUID(),
            sourceID: sourceID,
            sourceKind: .file,
            trashedAtMs: 1,
            purgeAfterMs: 2,
            state: .recycled,
            quarantineRelativePath: "objects/file.jpg",
            originalRelativePath: "file.jpg",
            photosLocalIdentifier: nil,
            errorCode: nil,
            fileName: "file.jpg"
        )
        let attentionEntry = RecycleEntryRecord(
            id: UUID(),
            assetID: UUID(),
            sourceID: sourceID,
            sourceKind: .file,
            trashedAtMs: 1,
            purgeAfterMs: 2,
            state: .pending,
            quarantineRelativePath: "objects/pending.jpg",
            originalRelativePath: "pending.jpg",
            photosLocalIdentifier: nil,
            errorCode: nil,
            fileName: "pending.jpg"
        )
        let entries = [photosEntry, fileEntry, attentionEntry]

        XCTAssertEqual(LibrarySlimmingRecycleScope.all.count(in: entries), 3)
        XCTAssertEqual(LibrarySlimmingRecycleScope.photos.filtered(entries), [photosEntry])
        XCTAssertEqual(
            LibrarySlimmingRecycleScope.files.filtered(entries),
            [fileEntry, attentionEntry]
        )
        XCTAssertEqual(
            LibrarySlimmingRecycleScope.attention.filtered(entries),
            [attentionEntry]
        )
    }

    func testRecycleEntryResolutionExposesOnlyExecutableRecoveryActions() {
        let sourceID = UUID()
        func failedEntry(
            sourceKind: RecycleSourceKind,
            errorCode: String,
            quarantinePath: String? = nil,
            originalPath: String? = "original.jpg"
        ) -> RecycleEntryRecord {
            RecycleEntryRecord(
                id: UUID(),
                assetID: UUID(),
                sourceID: sourceID,
                sourceKind: sourceKind,
                trashedAtMs: 1,
                purgeAfterMs: 2,
                state: .failed,
                quarantineRelativePath: quarantinePath,
                originalRelativePath: originalPath,
                photosLocalIdentifier: sourceKind == .photos ? "photos-id" : nil,
                errorCode: errorCode,
                fileName: "original.jpg"
            )
        }

        let changed = failedEntry(
            sourceKind: .file,
            errorCode: RecycleFailureCode.sourceChanged,
            quarantinePath: "objects/original.jpg"
        )
        XCTAssertEqual(changed.problem, .sourceChanged)
        XCTAssertEqual(changed.resolution, .refreshSourceBeforeRetry)

        let invalidAuthorization = failedEntry(
            sourceKind: .file,
            errorCode: RecycleFailureCode.mutationAuthorizationInvalid
        )
        XCTAssertEqual(invalidAuthorization.resolution, .updateFolderAuthorization)

        let photosAuthorization = failedEntry(
            sourceKind: .photos,
            errorCode: RecycleFailureCode.photosAuthorizationRequired
        )
        XCTAssertEqual(photosAuthorization.resolution, .requestPhotosAuthorization)

        let photosCancelled = failedEntry(
            sourceKind: .photos,
            errorCode: "photosMutationFailed.userCancelled.PHPhotosErrorDomain.3072"
        )
        XCTAssertEqual(photosCancelled.problem, .photosUserCancelled)
        XCTAssertEqual(photosCancelled.resolution, .retryFromAnalysis)

        let ambiguousFile = failedEntry(
            sourceKind: .file,
            errorCode: RecycleFailureCode.ioFailure,
            quarantinePath: "objects/original.jpg"
        )
        XCTAssertEqual(ambiguousFile.resolution, .reinspectFileLocations)
    }

    func testLibrarySlimmingRecycleWorkspaceRendersFixtureCards() async throws {
        let sourceID = UUID()
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        func makeEntry(
            sourceKind: RecycleSourceKind,
            state: RecycleEntryState,
            fileName: String,
            offset: Int64,
            errorCode: String? = nil
        ) -> RecycleEntryRecord {
            RecycleEntryRecord(
                id: UUID(),
                assetID: UUID(),
                sourceID: sourceID,
                sourceKind: sourceKind,
                trashedAtMs: nowMs - offset * LibrarySlimmingRecyclePolicy.dayMs,
                purgeAfterMs: nowMs + (30 - offset) * LibrarySlimmingRecyclePolicy.dayMs,
                state: state,
                quarantineRelativePath: sourceKind == .file ? "objects/\(fileName)" : nil,
                originalRelativePath: sourceKind == .file ? "fixture/\(fileName)" : nil,
                photosLocalIdentifier: sourceKind == .photos ? "photos-\(fileName)" : nil,
                errorCode: errorCode,
                fileName: fileName
            )
        }

        let entries = [
            makeEntry(
                sourceKind: .photos,
                state: .recycled,
                fileName: "IMG_2026.HEIC",
                offset: 1
            ),
            makeEntry(
                sourceKind: .file,
                state: .recycled,
                fileName: "Family-Trip.JPG",
                offset: 3
            ),
            makeEntry(
                sourceKind: .file,
                state: .pending,
                fileName: "Interrupted-Move.PNG",
                offset: 4
            ),
            makeEntry(
                sourceKind: .file,
                state: .failed,
                fileName: "Needs-Authorization.JPG",
                offset: 5,
                errorCode: RecycleFailureCode.mutationAuthorizationRequired
            ),
        ]
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "合成测试来源",
                    state: .active
                ),
                reconciledItems: []
            ),
            librarySlimmingRecycle: FakeLibrarySlimmingRecyclePort(entries: entries),
            idlePrewarmInstallEventMonitor: false
        )
        await model.refreshLibrarySlimmingRecycleEntries()
        model.selectLibrarySlimmingWorkspaceTab(.recycleBin)

        let size = NSSize(width: 1_280, height: 800)
        let host = NSHostingView(
            rootView: LibrarySlimmingWorkspaceView(
                model: model,
                onReturnToLibrary: {}
            )
            .frame(width: size.width, height: size.height)
        )
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        host.layoutSubtreeIfNeeded()

        XCTAssertGreaterThan(host.fittingSize.width, 0)
        XCTAssertGreaterThan(host.fittingSize.height, 0)
        let representation = try XCTUnwrap(
            host.bitmapImageRepForCachingDisplay(in: host.bounds)
        )
        host.cacheDisplay(in: host.bounds, to: representation)
        let pngData = try XCTUnwrap(
            representation.representation(using: .png, properties: [:])
        )
        let attachment = XCTAttachment(
            data: pngData,
            uniformTypeIdentifier: "public.png"
        )
        attachment.name = "Library slimming recycle workspace fixture"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testAnalyzeLibrarySlimmingCurrentFilterUsesResolvedAssetIDs() async {
        let sourceID = UUID()
        let assetA = Self.makeAsset(sourceID: sourceID, fileName: "beach-a.jpg")
        let assetB = Self.makeAsset(sourceID: sourceID, fileName: "mountain-b.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [assetA, assetB],
            initialItems: [assetA, assetB]
        )
        let stub = StubLibrarySlimmingScanPort()
        let model = LibraryWorkspaceModel(service: service, librarySlimming: stub)
        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.applySearchText("beach")

        await model.analyzeLibrarySlimming(mode: .currentFilter)

        XCTAssertEqual(stub.lastScanAssetIDs, [assetA.assetID])
        XCTAssertTrue(model.hasCompletedLibrarySlimmingScan)
    }

    func testLibrarySlimmingCatalogSourceSelectionSupportsSingleMultipleAndAll() async {
        let firstSourceID = UUID()
        let secondSourceID = UUID()
        let disabledSourceID = UUID()
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: firstSourceID,
                displayName: "Apple Photos",
                state: .active
            ),
            reconciledItems: [],
            startsConnected: true,
            additionalSources: [
                LibrarySourceSummary(
                    id: secondSourceID,
                    displayName: "2026",
                    state: .active
                ),
                LibrarySourceSummary(
                    id: disabledSourceID,
                    displayName: "已停用来源",
                    state: .disabled
                ),
            ],
            hasPendingCatalogReconcileJobs: false
        )
        let model = LibraryWorkspaceModel(
            service: service,
            librarySlimming: StubLibrarySlimmingScanPort()
        )

        await model.start()

        XCTAssertEqual(
            Set(model.activeLibrarySlimmingSources.map(\.id)),
            Set([firstSourceID, secondSourceID])
        )
        XCTAssertEqual(model.librarySlimmingCatalogSourceSelectionTitle, "全部来源（2）")
        XCTAssertTrue(model.canAnalyzeLibrarySlimmingCatalog)

        model.setLibrarySlimmingCatalogSourceIncluded(firstSourceID, false)
        XCTAssertFalse(model.isLibrarySlimmingCatalogSourceIncluded(firstSourceID))
        XCTAssertTrue(model.isLibrarySlimmingCatalogSourceIncluded(secondSourceID))
        XCTAssertEqual(model.librarySlimmingCatalogSourceSelectionTitle, "2026")

        model.setLibrarySlimmingCatalogSourceIncluded(secondSourceID, false)
        XCTAssertEqual(model.librarySlimmingCatalogSourceSelectionTitle, "未选择来源")
        XCTAssertFalse(model.canAnalyzeLibrarySlimmingCatalog)
        await model.analyzeLibrarySlimming(mode: .catalog)
        XCTAssertEqual(
            model.librarySlimmingStatusMessage,
            "请至少选择一个要分析的来源。"
        )

        model.setLibrarySlimmingCatalogSourceIncluded(firstSourceID, true)
        XCTAssertEqual(model.librarySlimmingCatalogSourceSelectionTitle, "Apple Photos")
        XCTAssertTrue(model.canAnalyzeLibrarySlimmingCatalog)

        model.selectAllLibrarySlimmingCatalogSources()
        XCTAssertEqual(model.librarySlimmingCatalogSourceSelectionTitle, "全部来源（2）")
        XCTAssertTrue(model.isLibrarySlimmingCatalogSourceIncluded(firstSourceID))
        XCTAssertTrue(model.isLibrarySlimmingCatalogSourceIncluded(secondSourceID))
    }

    func testAnalyzeLibrarySlimmingCatalogUsesSelectedSourceIDs() async {
        let firstSourceID = UUID()
        let secondSourceID = UUID()
        let firstAsset = Self.makeAsset(sourceID: firstSourceID, fileName: "first.jpg")
        let secondAsset = Self.makeAsset(sourceID: secondSourceID, fileName: "second.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: firstSourceID,
                displayName: "Apple Photos",
                state: .active
            ),
            reconciledItems: [firstAsset, secondAsset],
            initialItems: [firstAsset, secondAsset],
            startsConnected: true,
            additionalSources: [
                LibrarySourceSummary(
                    id: secondSourceID,
                    displayName: "2026",
                    state: .active
                ),
            ],
            hasPendingCatalogReconcileJobs: false
        )
        let stub = StubLibrarySlimmingScanPort()
        let model = LibraryWorkspaceModel(service: service, librarySlimming: stub)
        await model.start()
        model.clearLibrarySlimmingCatalogSourceSelection()
        model.setLibrarySlimmingCatalogSourceIncluded(secondSourceID, true)

        await model.analyzeLibrarySlimming(mode: .catalog)

        XCTAssertEqual(Set(stub.lastScanAssetIDs), Set([secondAsset.assetID]))
        XCTAssertTrue(model.hasCompletedLibrarySlimmingScan)
    }

    func testAnalyzeLibrarySlimmingPromptsForPhotosOriginalStorageBeforeCreatingJob() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "photo.jpg")
        let jobID = UUID()
        let analysis = FakeLibrarySlimmingAnalysisJobPort(
            snapshot: LibrarySlimmingAnalysisJobSnapshot(
                jobID: jobID,
                state: .pending,
                controlRequest: .none,
                progress: JobProgress(completed: 0, total: 1),
                result: nil
            ),
            summary: LibrarySlimmingAnalysisJobSummary(
                jobID: jobID,
                mode: .currentFilter,
                state: .pending,
                controlRequest: .none,
                progress: JobProgress(completed: 0, total: 1),
                attempts: 0,
                maxAttempts: 10,
                memberCount: 1,
                seedCount: 0,
                clusterCount: 0,
                hasResult: false,
                createdAtMs: 1,
                updatedAtMs: 1
            ),
            enqueueError: .photosOriginalStorageNotConfigured
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Apple Photos",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset],
            startsConnected: true,
            hasPendingCatalogReconcileJobs: false
        )
        let model = LibraryWorkspaceModel(
            service: service,
            librarySlimming: StubLibrarySlimmingScanPort(),
            librarySlimmingAnalysis: analysis
        )
        await model.start()

        await model.analyzeLibrarySlimming(mode: .currentFilter)

        XCTAssertTrue(model.showsPhotosOriginalStorageConfigurationPrompt)
        XCTAssertEqual(
            model.librarySlimmingStatusMessage,
            "需要先在设置中选择 Photos 原图副本的保存位置。"
        )
        XCTAssertNil(model.librarySlimmingAnalysisJobID)

        model.dismissPhotosOriginalStorageConfigurationPrompt()
        XCTAssertFalse(model.showsPhotosOriginalStorageConfigurationPrompt)
    }

    func testResumableLibrarySlimmingCatalogJobUsesSelectedSourceIDs() async {
        let firstSourceID = UUID()
        let secondSourceID = UUID()
        let firstAsset = Self.makeAsset(sourceID: firstSourceID, fileName: "first.jpg")
        let secondAsset = Self.makeAsset(sourceID: secondSourceID, fileName: "second.jpg")
        let jobID = UUID()
        let analysis = FakeLibrarySlimmingAnalysisJobPort(
            snapshot: LibrarySlimmingAnalysisJobSnapshot(
                jobID: jobID,
                state: .pending,
                controlRequest: .none,
                progress: JobProgress(completed: 0, total: 1),
                result: nil
            ),
            summary: LibrarySlimmingAnalysisJobSummary(
                jobID: jobID,
                mode: .catalog,
                state: .pending,
                controlRequest: .none,
                progress: JobProgress(completed: 0, total: 1),
                attempts: 0,
                maxAttempts: 10,
                memberCount: 1,
                seedCount: 0,
                clusterCount: 0,
                hasResult: false,
                createdAtMs: 1,
                updatedAtMs: 1
            )
        )
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: firstSourceID,
                    displayName: "Apple Photos",
                    state: .active
                ),
                reconciledItems: [firstAsset, secondAsset],
                initialItems: [firstAsset, secondAsset],
                startsConnected: true,
                additionalSources: [
                    LibrarySourceSummary(
                        id: secondSourceID,
                        displayName: "2026",
                        state: .active
                    ),
                ],
                hasPendingCatalogReconcileJobs: false
            ),
            librarySlimming: StubLibrarySlimmingScanPort(),
            librarySlimmingAnalysis: analysis
        )
        await model.start()
        model.clearLibrarySlimmingCatalogSourceSelection()
        model.setLibrarySlimmingCatalogSourceIncluded(firstSourceID, true)

        await model.analyzeLibrarySlimming(mode: .catalog)

        XCTAssertEqual(Set(analysis.enqueuedAssetIDs), Set([firstAsset.assetID]))
    }

    func testLibrarySlimmingFilterScopeSummaryIncludesSidebarAndSearch() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "gallery.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset]
        )
        let model = LibraryWorkspaceModel(service: service, librarySlimming: StubLibrarySlimmingScanPort())
        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.setTagPresence(.untagged)
        await model.applySearchText("sunset")

        let summary = model.librarySlimmingFilterScopeSummary
        XCTAssertTrue(summary.contains("无标签"))
        XCTAssertTrue(summary.contains("sunset"))
    }

    func testLibrarySlimmingFilterActionNamesSelectedSourceAndVisibleScope() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "gallery.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "2026",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset],
            startsConnected: true
        )
        let model = LibraryWorkspaceModel(
            service: service,
            librarySlimming: StubLibrarySlimmingScanPort()
        )

        await model.start()
        await model.selectSource(sourceID)

        XCTAssertEqual(model.librarySlimmingCurrentFilterActionTitle, "分析来源：2026")
        XCTAssertEqual(model.librarySlimmingCurrentFilterRunningTitle, "正在分析：2026…")
        XCTAssertEqual(model.librarySlimmingFilterScopeCaption, "筛选范围：2026")
    }

    func testLibrarySlimmingEmptyScanShowsCompletedState() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "solo.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset]
        )
        let stub = StubLibrarySlimmingScanPort()
        stub.seedClusters = []
        let model = LibraryWorkspaceModel(service: service, librarySlimming: stub)
        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)

        await model.analyzeLibrarySlimming(mode: .catalog)

        XCTAssertTrue(model.hasCompletedLibrarySlimmingScan)
        XCTAssertTrue(model.librarySlimmingClusters.isEmpty)
        XCTAssertEqual(
            model.librarySlimmingStatusMessage,
            "已分析 1 张，未发现相同或相似簇。"
        )
    }

    func testLibrarySlimmingOneClickCleanupIncludesExactAndPerfectVisualGroups() async {
        let sourceID = UUID()
        let assets = ["a.jpg", "b.jpg", "c.jpg", "d.jpg", "e.jpg"].map {
            Self.makeAsset(sourceID: sourceID, fileName: $0)
        }
        let firstCluster = SlimmingCluster(
            id: UUID(),
            kind: .byteIdentical,
            memberAssetIDs: [assets[0].assetID, assets[1].assetID],
            representativeAssetID: assets[0].assetID,
            score: 1,
            modelIdentity: .featurePrintOnly
        )
        let secondCluster = SlimmingCluster(
            id: UUID(),
            kind: .perceptualDuplicate,
            memberAssetIDs: [assets[2].assetID, assets[3].assetID, assets[4].assetID],
            representativeAssetID: assets[2].assetID,
            score: 1,
            modelIdentity: .featurePrintOnly
        )
        let plan = LibrarySlimmingIdenticalCleanupPlan(
            decisions: [
                LibrarySlimmingIdenticalCleanupDecision(
                    clusterID: firstCluster.id,
                    survivorAssetID: assets[0].assetID,
                    assetIDsToRecycle: [assets[1].assetID]
                ),
                LibrarySlimmingIdenticalCleanupDecision(
                    clusterID: secondCluster.id,
                    survivorAssetID: assets[2].assetID,
                    assetIDsToRecycle: [assets[3].assetID, assets[4].assetID],
                    matchKind: .perceptualDuplicate
                ),
            ],
            skippedGroupCount: 0,
            photosAssetCount: 0,
            fileAssetCount: 3
        )
        let entries = plan.assetIDsToRecycle.map {
            RecycleEntryRecord(
                id: UUID(),
                assetID: $0,
                sourceID: sourceID,
                sourceKind: .file,
                trashedAtMs: 1,
                purgeAfterMs: 2,
                state: .recycled,
                quarantineRelativePath: "objects/\($0.uuidString).jpg",
                originalRelativePath: "\($0.uuidString).jpg",
                photosLocalIdentifier: nil,
                errorCode: nil,
                fileName: "\($0.uuidString).jpg"
            )
        }
        let verification = LibrarySlimmingIdenticalCleanupVerification(
            observedAssetIDs: assets.map(\.assetID),
            currentAvailableAssetIDs: plan.survivorAssetIDs,
            retainedNonredundantAssetIDs: plan.survivorAssetIDs,
            recycledRedundantAssetIDs: plan.assetIDsToRecycle,
            remainingRedundantAssetIDs: [],
            unresolvedAssetIDs: [],
            verifiedGroupIDs: [firstCluster.id, secondCluster.id],
            unresolvedGroupIDs: []
        )
        let recycle = FakeLibrarySlimmingRecyclePort(
            identicalCleanupPlan: plan,
            identicalCleanupVerification: verification,
            moveOutcomes: [
                LibrarySlimmingRecycleMoveOutcome(
                    recycledEntryIDs: entries.map(\.id),
                    skippedPhotosAssetIDs: [],
                    failedAssetIDs: [],
                    authorizationRequiredSourceIDs: [],
                    authorizationRequiredAssetIDs: [],
                    authorizationDeniedPhotosAssetIDs: []
                ),
            ],
            entriesAfterMoves: [entries],
            blocksMove: true
        )
        let scan = StubLibrarySlimmingScanPort()
        scan.seedClusters = [firstCluster, secondCluster]
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: assets,
                initialItems: assets,
                hasPendingCatalogReconcileJobs: false
            ),
            librarySlimming: scan,
            librarySlimmingRecycle: recycle,
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAssets([assets[0].assetID], additive: false)
        await model.findLibrarySlimmingFromSelection()
        await model.analyzeLibrarySlimming(mode: .seeds)

        XCTAssertEqual(model.librarySlimmingIdenticalGroupCount, 2)
        let prepared = await model.prepareLibrarySlimmingIdenticalCleanup()
        XCTAssertEqual(prepared, plan)
        XCTAssertEqual(prepared?.retainedAssetCount, 2)
        XCTAssertEqual(prepared?.verifiedAssetCount, 5)
        XCTAssertEqual(prepared?.groupSizeHistogram, [2: 1, 3: 1])

        let cleanupTask = Task {
            await model.moveLibrarySlimmingIdenticalRedundancyToRecycle(plan: plan)
        }
        for _ in 0 ..< 200 {
            if model.librarySlimmingIdenticalCleanupExecutionProgress
                == LibrarySlimmingIdenticalCleanupExecutionProgress(
                    phase: .recyclingAssets,
                    completedAssetCount: 1,
                    totalAssetCount: 3
                )
            {
                break
            }
            await Task.yield()
        }

        XCTAssertTrue(model.isRunningLibrarySlimmingIdenticalCleanup)
        XCTAssertEqual(
            model.librarySlimmingIdenticalCleanupExecutionProgress,
            LibrarySlimmingIdenticalCleanupExecutionProgress(
                phase: .recyclingAssets,
                completedAssetCount: 1,
                totalAssetCount: 3
            )
        )

        recycle.releaseBlockedMove()
        await cleanupTask.value

        XCTAssertEqual(Set(recycle.moveAssetIDCalls[0]), Set(plan.assetIDsToRecycle))
        XCTAssertEqual(recycle.identicalCleanupMoveCallCount, 1)
        XCTAssertTrue(model.librarySlimmingClusters.isEmpty)
        XCTAssertEqual(
            model.librarySlimmingRecycleActionMessage,
            "已完成去重 2/2 组 · 已移入回收站 3 张"
        )
        XCTAssertEqual(recycle.identicalCleanupVerificationCallCount, 1)
        XCTAssertEqual(
            model.librarySlimmingIdenticalCleanupPostDeleteReport,
            .verified(verification)
        )
        XCTAssertFalse(model.isRunningLibrarySlimmingIdenticalCleanup)
        XCTAssertNil(model.librarySlimmingIdenticalCleanupExecutionProgress)
    }

    func testLibrarySlimmingIdenticalCleanupStopsWhenPlanChangesAfterPreview() async {
        let sourceID = UUID()
        let assets = ["a.jpg", "b.jpg"].map {
            Self.makeAsset(sourceID: sourceID, fileName: $0)
        }
        let cluster = SlimmingCluster(
            id: UUID(),
            kind: .byteIdentical,
            memberAssetIDs: assets.map(\.assetID),
            representativeAssetID: assets[0].assetID,
            score: 1,
            modelIdentity: .featurePrintOnly
        )
        let previewed = LibrarySlimmingIdenticalCleanupPlan(
            decisions: [
                LibrarySlimmingIdenticalCleanupDecision(
                    clusterID: cluster.id,
                    survivorAssetID: assets[0].assetID,
                    assetIDsToRecycle: [assets[1].assetID]
                ),
            ],
            skippedGroupCount: 0,
            photosAssetCount: 0,
            fileAssetCount: 1
        )
        let changed = LibrarySlimmingIdenticalCleanupPlan(
            decisions: [
                LibrarySlimmingIdenticalCleanupDecision(
                    clusterID: cluster.id,
                    survivorAssetID: assets[1].assetID,
                    assetIDsToRecycle: [assets[0].assetID]
                ),
            ],
            skippedGroupCount: 0,
            photosAssetCount: 0,
            fileAssetCount: 1
        )
        let recycle = FakeLibrarySlimmingRecyclePort(identicalCleanupPlan: previewed)
        let scan = StubLibrarySlimmingScanPort()
        scan.seedClusters = [cluster]
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: assets,
                initialItems: assets,
                hasPendingCatalogReconcileJobs: false
            ),
            librarySlimming: scan,
            librarySlimmingRecycle: recycle,
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAssets([assets[0].assetID], additive: false)
        await model.findLibrarySlimmingFromSelection()
        await model.analyzeLibrarySlimming(mode: .seeds)
        let prepared = await model.prepareLibrarySlimmingIdenticalCleanup()
        XCTAssertEqual(prepared, previewed)
        recycle.setIdenticalCleanupPlan(changed)

        await model.moveLibrarySlimmingIdenticalRedundancyToRecycle(plan: previewed)

        XCTAssertTrue(recycle.moveAssetIDCalls.isEmpty)
        XCTAssertEqual(
            model.librarySlimmingRecycleActionMessage,
            "分析结果或来源状态已变化，请重新预览一键清理方案。"
        )
    }

    func testLibrarySlimmingMoveRequestsWriteAuthorizationAndRetriesFailedAssets() async {
        let sourceID = UUID()
        let assetA = Self.makeAsset(sourceID: sourceID, fileName: "a.jpg")
        let assetB = Self.makeAsset(sourceID: sourceID, fileName: "b.jpg")
        let assetC = Self.makeAsset(sourceID: sourceID, fileName: "c.jpg")
        let cluster = SlimmingCluster(
            id: UUID(),
            kind: .nearDuplicateScene,
            memberAssetIDs: [assetA.assetID, assetB.assetID, assetC.assetID],
            representativeAssetID: assetA.assetID,
            score: 0.99,
            modelIdentity: .featurePrintOnly
        )
        let scan = StubLibrarySlimmingScanPort()
        scan.seedClusters = [cluster]
        let recycleEntryID = UUID()
        let recycledEntry = RecycleEntryRecord(
            id: recycleEntryID,
            assetID: assetB.assetID,
            sourceID: sourceID,
            sourceKind: .file,
            trashedAtMs: 1,
            purgeAfterMs: 2,
            state: .recycled,
            quarantineRelativePath: "objects/b.jpg",
            originalRelativePath: "b.jpg",
            photosLocalIdentifier: nil,
            errorCode: nil,
            fileName: "b.jpg"
        )
        let recycle = FakeLibrarySlimmingRecyclePort(
            moveOutcomes: [
                LibrarySlimmingRecycleMoveOutcome(
                    recycledEntryIDs: [],
                    skippedPhotosAssetIDs: [],
                    failedAssetIDs: [assetB.assetID, assetC.assetID],
                    authorizationRequiredSourceIDs: [sourceID],
                    authorizationRequiredAssetIDs: [assetB.assetID],
                    authorizationDeniedPhotosAssetIDs: []
                ),
                LibrarySlimmingRecycleMoveOutcome(
                    recycledEntryIDs: [recycleEntryID],
                    skippedPhotosAssetIDs: [],
                    failedAssetIDs: [],
                    authorizationRequiredSourceIDs: [],
                    authorizationRequiredAssetIDs: [],
                    authorizationDeniedPhotosAssetIDs: []
                ),
            ],
            entriesAfterMoves: [[], [recycledEntry]]
        )
        let mutationAuthorization = FakeFolderMutationAuthorizationPort()
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [assetA, assetB, assetC],
            initialItems: [assetA, assetB, assetC],
            startsConnected: true,
            hasPendingCatalogReconcileJobs: false
        )
        let model = LibraryWorkspaceModel(
            service: service,
            librarySlimming: scan,
            librarySlimmingRecycle: recycle,
            librarySlimmingMutationAuthorization: mutationAuthorization,
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()
        await model.selectAssets([assetA.assetID], additive: false)
        await model.findLibrarySlimmingFromSelection()
        await model.analyzeLibrarySlimming(mode: .seeds)
        model.selectLibrarySlimmingCluster(cluster.id)
        model.selectLibrarySlimmingMember(assetB.assetID, additive: false)
        model.selectLibrarySlimmingMember(assetC.assetID, additive: true)

        await model.moveSelectedLibrarySlimmingMembersToRecycle()

        XCTAssertEqual(Set(recycle.moveAssetIDCalls[0]), Set([assetB.assetID, assetC.assetID]))
        XCTAssertEqual(recycle.moveAssetIDCalls[1], [assetB.assetID])
        XCTAssertEqual(mutationAuthorization.authorizedSourceIDs, [sourceID])
        XCTAssertEqual(model.librarySlimmingStatusMessage, "已移入可恢复回收站 1 张 · 失败 1 张")
        XCTAssertEqual(
            model.librarySlimmingRecycleActionMessage,
            "已移入可恢复回收站 1 张 · 失败 1 张"
        )
        XCTAssertEqual(model.selectedLibrarySlimmingMemberIDs, [assetC.assetID])
    }

    func testSuccessfulRecycleMoveUpdatesClusterAndInAppRecycleBin() async {
        let sourceID = UUID()
        let assetA = Self.makeAsset(sourceID: sourceID, fileName: "a.jpg")
        let assetB = Self.makeAsset(sourceID: sourceID, fileName: "b.jpg")
        let assetC = Self.makeAsset(sourceID: sourceID, fileName: "c.jpg")
        let tag = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let reviewItem = ReviewQueueItemProjection(
            assetID: assetB.assetID,
            fileName: assetB.fileName,
            availability: assetB.availability,
            acceptedTagCount: 0,
            rejectedTagCount: 0
        )
        let cluster = SlimmingCluster(
            id: UUID(),
            kind: .nearDuplicateScene,
            memberAssetIDs: [assetA.assetID, assetB.assetID, assetC.assetID],
            representativeAssetID: assetA.assetID,
            score: 0.99,
            modelIdentity: .featurePrintOnly
        )
        let entryID = UUID()
        let entry = RecycleEntryRecord(
            id: entryID,
            assetID: assetB.assetID,
            sourceID: sourceID,
            sourceKind: .file,
            trashedAtMs: 1,
            purgeAfterMs: 2,
            state: .recycled,
            quarantineRelativePath: "objects/b.jpg",
            originalRelativePath: "b.jpg",
            photosLocalIdentifier: nil,
            errorCode: nil,
            fileName: "b.jpg"
        )
        let scan = StubLibrarySlimmingScanPort()
        scan.seedClusters = [cluster]
        let recycle = FakeLibrarySlimmingRecyclePort(
            moveOutcomes: [
                LibrarySlimmingRecycleMoveOutcome(
                    recycledEntryIDs: [entryID],
                    skippedPhotosAssetIDs: [],
                    failedAssetIDs: [],
                    authorizationRequiredSourceIDs: [],
                    authorizationRequiredAssetIDs: [],
                    authorizationDeniedPhotosAssetIDs: []
                ),
            ],
            entriesAfterMoves: [[entry]]
        )
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: [assetA, assetB, assetC],
                tags: [tag],
                initialItems: [assetA, assetB, assetC],
                startsConnected: true,
                hasPendingCatalogReconcileJobs: false
            ),
            review: FakePersonalizationReviewPort(queueItems: [reviewItem]),
            librarySlimming: scan,
            librarySlimmingRecycle: recycle,
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()
        await model.selectAssets([assetA.assetID, assetB.assetID], additive: false)
        await model.findLibrarySlimmingFromSelection()
        await model.analyzeLibrarySlimming(mode: .seeds)
        await model.enterReviewQueue(tagID: tag.id, displayName: tag.displayName)
        await model.selectReviewItem(reviewItem.id)
        model.selectLibrarySlimmingCluster(cluster.id)
        model.selectLibrarySlimmingMember(assetB.assetID, additive: false)

        await model.moveSelectedLibrarySlimmingMembersToRecycle()
        model.selectLibrarySlimmingWorkspaceTab(.recycleBin)

        XCTAssertEqual(model.librarySlimmingWorkspaceTab, .recycleBin)
        XCTAssertEqual(model.librarySlimmingRecycleEntries, [entry])
        XCTAssertEqual(model.librarySlimmingClusters.first?.memberAssetIDs, [
            assetA.assetID,
            assetC.assetID,
        ])
        XCTAssertFalse(model.librarySlimmingClusters.flatMap(\.memberAssetIDs).contains(assetB.assetID))
        XCTAssertFalse(model.items.contains(where: { $0.assetID == assetB.assetID }))
        XCTAssertFalse(model.reviewQueueItems.contains(where: { $0.assetID == assetB.assetID }))
        XCTAssertFalse(model.selectedAssetIDs.contains(assetB.assetID))
        XCTAssertFalse(model.librarySlimmingSeedAssetIDs.contains(assetB.assetID))
        XCTAssertNil(model.inspectorDetail)
        XCTAssertEqual(model.localModelSuggestionState, .hidden)
    }

    func testRemovingSelectedMiddleClusterAdvancesToNextClusterWithoutReordering() async {
        let sourceID = UUID()
        let assets = (0 ..< 6).map {
            Self.makeAsset(sourceID: sourceID, fileName: "photo-\($0).jpg")
        }
        let clusters = stride(from: 0, to: assets.count, by: 2).map { index in
            SlimmingCluster(
                id: UUID(),
                kind: .nearDuplicateScene,
                memberAssetIDs: [assets[index].assetID, assets[index + 1].assetID],
                representativeAssetID: assets[index].assetID,
                score: 0.99,
                modelIdentity: .featurePrintOnly
            )
        }
        let recycledAsset = assets[3]
        let entry = RecycleEntryRecord(
            id: UUID(),
            assetID: recycledAsset.assetID,
            sourceID: sourceID,
            sourceKind: .file,
            trashedAtMs: 1,
            purgeAfterMs: 2,
            state: .recycled,
            quarantineRelativePath: "objects/\(recycledAsset.fileName)",
            originalRelativePath: recycledAsset.fileName,
            photosLocalIdentifier: nil,
            errorCode: nil,
            fileName: recycledAsset.fileName
        )
        let scan = StubLibrarySlimmingScanPort()
        scan.seedClusters = clusters
        let recycle = FakeLibrarySlimmingRecyclePort(
            moveOutcomes: [
                LibrarySlimmingRecycleMoveOutcome(
                    recycledEntryIDs: [entry.id],
                    skippedPhotosAssetIDs: [],
                    failedAssetIDs: [],
                    authorizationRequiredSourceIDs: [],
                    authorizationRequiredAssetIDs: [],
                    authorizationDeniedPhotosAssetIDs: []
                ),
            ],
            entriesAfterMoves: [[entry]]
        )
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: assets,
                initialItems: assets,
                startsConnected: true,
                hasPendingCatalogReconcileJobs: false
            ),
            librarySlimming: scan,
            librarySlimmingRecycle: recycle,
            idlePrewarmInstallEventMonitor: false
        )

        await model.start()
        await model.selectAssets([assets[0].assetID])
        await model.findLibrarySlimmingFromSelection()
        await model.analyzeLibrarySlimming(mode: .seeds)
        model.selectLibrarySlimmingCluster(clusters[1].id)
        model.selectLibrarySlimmingMember(recycledAsset.assetID, additive: false)

        await model.moveSelectedLibrarySlimmingMembersToRecycle()

        XCTAssertEqual(model.librarySlimmingClusters.map(\.id), [clusters[0].id, clusters[2].id])
        XCTAssertEqual(model.selectedLibrarySlimmingClusterID, clusters[2].id)
    }

    func testLibrarySlimmingRecycleSearchFiltersByFilenameWithoutMutatingEntries() async {
        let sourceID = UUID()
        let summerEntry = RecycleEntryRecord(
            id: UUID(),
            assetID: UUID(),
            sourceID: sourceID,
            sourceKind: .file,
            trashedAtMs: 3,
            purgeAfterMs: 4,
            state: .recycled,
            quarantineRelativePath: "objects/summer.jpg",
            originalRelativePath: "albums/2026/summer.jpg",
            photosLocalIdentifier: nil,
            errorCode: nil,
            fileName: "Été-SUMMER.JPG"
        )
        let winterEntry = RecycleEntryRecord(
            id: UUID(),
            assetID: UUID(),
            sourceID: sourceID,
            sourceKind: .photos,
            trashedAtMs: 1,
            purgeAfterMs: 2,
            state: .recycled,
            quarantineRelativePath: nil,
            originalRelativePath: nil,
            photosLocalIdentifier: "photos-winter",
            errorCode: nil,
            fileName: "winter.heic"
        )
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: []
            ),
            librarySlimmingRecycle: FakeLibrarySlimmingRecyclePort(
                entries: [summerEntry, winterEntry]
            ),
            idlePrewarmInstallEventMonitor: false
        )

        await model.refreshLibrarySlimmingRecycleEntries()
        XCTAssertEqual(model.filteredLibrarySlimmingRecycleEntries, [summerEntry, winterEntry])

        model.updateLibrarySlimmingRecycleSearchText("  ete-summer  ")
        XCTAssertEqual(model.filteredLibrarySlimmingRecycleEntries, [summerEntry])

        model.updateLibrarySlimmingRecycleSearchText("missing")
        XCTAssertTrue(model.filteredLibrarySlimmingRecycleEntries.isEmpty)
        XCTAssertEqual(model.librarySlimmingRecycleEntries, [summerEntry, winterEntry])

        model.updateLibrarySlimmingRecycleSearchText("")
        XCTAssertEqual(model.filteredLibrarySlimmingRecycleEntries, [summerEntry, winterEntry])
    }

    func testRecycleBinShowsAndScopesEverySourceDeletionBlockerWithActions() async {
        let sourceID = UUID()
        let otherSourceID = UUID()
        let safeFailure = RecycleEntryRecord(
            id: UUID(),
            assetID: UUID(),
            sourceID: sourceID,
            sourceKind: .file,
            trashedAtMs: 4,
            purgeAfterMs: 5,
            state: .failed,
            quarantineRelativePath: "objects/safe.jpg",
            originalRelativePath: "safe.jpg",
            photosLocalIdentifier: nil,
            errorCode: RecycleFailureCode.mutationAuthorizationRequired,
            fileName: "safe.jpg"
        )
        let recycled = RecycleEntryRecord(
            id: UUID(),
            assetID: UUID(),
            sourceID: sourceID,
            sourceKind: .file,
            trashedAtMs: 3,
            purgeAfterMs: 5,
            state: .recycled,
            quarantineRelativePath: "objects/recycled.jpg",
            originalRelativePath: "recycled.jpg",
            photosLocalIdentifier: nil,
            errorCode: nil,
            fileName: "recycled.jpg"
        )
        let pending = RecycleEntryRecord(
            id: UUID(),
            assetID: UUID(),
            sourceID: sourceID,
            sourceKind: .file,
            trashedAtMs: 2,
            purgeAfterMs: 5,
            state: .pending,
            quarantineRelativePath: "objects/pending.jpg",
            originalRelativePath: "pending.jpg",
            photosLocalIdentifier: nil,
            errorCode: nil,
            fileName: "pending.jpg"
        )
        let unrelated = RecycleEntryRecord(
            id: UUID(),
            assetID: UUID(),
            sourceID: otherSourceID,
            sourceKind: .file,
            trashedAtMs: 1,
            purgeAfterMs: 5,
            state: .failed,
            quarantineRelativePath: "objects/other.jpg",
            originalRelativePath: "other.jpg",
            photosLocalIdentifier: nil,
            errorCode: "ioFailure",
            fileName: "other.jpg"
        )
        let recycle = FakeLibrarySlimmingRecyclePort(
            entries: [safeFailure, recycled, pending, unrelated]
        )
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Downloads",
                    state: .disabled
                ),
                reconciledItems: [],
                startsConnected: true,
                hasPendingCatalogReconcileJobs: false
            ),
            librarySlimmingRecycle: recycle,
            idlePrewarmInstallEventMonitor: false
        )

        await model.start()
        await model.refreshLibrarySlimmingRecycleEntries()
        model.openLibrarySlimmingRecycleBin(for: sourceID)

        XCTAssertEqual(model.librarySlimmingWorkspaceTab, .recycleBin)
        XCTAssertEqual(model.librarySlimmingRecycleSourceFilterTitle, "Downloads")
        XCTAssertEqual(
            Set(model.filteredLibrarySlimmingRecycleEntries.map(\.id)),
            Set([safeFailure.id, recycled.id, pending.id])
        )
        XCTAssertEqual(safeFailure.resolution, .discardPreflightFailure)
        XCTAssertEqual(recycled.resolution, .restoreOrPurge)
        XCTAssertEqual(pending.resolution, .retryInterruptedOperation)

        await model.discardLibrarySlimmingPreflightFailure(safeFailure.id)
        await model.retryInterruptedLibrarySlimmingRecycleEntry(pending.id)

        XCTAssertEqual(recycle.discardPreflightEntryIDCalls, [safeFailure.id])
        XCTAssertEqual(recycle.retryInterruptedEntryIDCalls, [pending.id])
        XCTAssertEqual(
            Set(model.filteredLibrarySlimmingRecycleEntries.map(\.id)),
            Set([recycled.id, pending.id])
        )
    }

    func testLibrarySlimmingRecycleRefreshListsEntriesWithoutPhotosReconciliation() async {
        let sourceID = UUID()
        let entry = RecycleEntryRecord(
            id: UUID(),
            assetID: UUID(),
            sourceID: sourceID,
            sourceKind: .photos,
            trashedAtMs: 1,
            purgeAfterMs: 2,
            state: .recycled,
            quarantineRelativePath: nil,
            originalRelativePath: nil,
            photosLocalIdentifier: "photos-entry",
            errorCode: nil,
            fileName: "entry.heic"
        )
        let recycle = FakeLibrarySlimmingRecyclePort(entries: [entry])
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    kind: .photos,
                    displayName: "Apple Photos",
                    state: .active
                ),
                reconciledItems: []
            ),
            librarySlimmingRecycle: recycle,
            idlePrewarmInstallEventMonitor: false
        )

        await model.refreshLibrarySlimmingRecycleEntries()

        XCTAssertEqual(model.librarySlimmingRecycleEntries, [entry])
        XCTAssertEqual(recycle.reconcileCallCount, 0)
    }

    func testCompletedGalleryRequestStartedBeforeRecycleCannotReinsertAsset() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "old.jpg")
        let cluster = SlimmingCluster(
            id: UUID(),
            kind: .nearDuplicateScene,
            memberAssetIDs: [asset.assetID],
            representativeAssetID: asset.assetID,
            score: 1,
            modelIdentity: .featurePrintOnly
        )
        let entryID = UUID()
        let entry = RecycleEntryRecord(
            id: entryID,
            assetID: asset.assetID,
            sourceID: sourceID,
            sourceKind: .file,
            trashedAtMs: 1,
            purgeAfterMs: 2,
            state: .recycled,
            quarantineRelativePath: "objects/old.jpg",
            originalRelativePath: "old.jpg",
            photosLocalIdentifier: nil,
            errorCode: nil,
            fileName: "old.jpg"
        )
        let scan = StubLibrarySlimmingScanPort()
        scan.seedClusters = [cluster]
        let recycle = FakeLibrarySlimmingRecyclePort(
            moveOutcomes: [
                LibrarySlimmingRecycleMoveOutcome(
                    recycledEntryIDs: [entryID],
                    skippedPhotosAssetIDs: [],
                    failedAssetIDs: [],
                    authorizationRequiredSourceIDs: [],
                    authorizationRequiredAssetIDs: [],
                    authorizationDeniedPhotosAssetIDs: []
                ),
            ],
            entriesAfterMoves: [[entry]]
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset],
            startsConnected: true,
            blockedSearchText: "old",
            hasPendingCatalogReconcileJobs: false
        )
        let model = LibraryWorkspaceModel(
            service: service,
            librarySlimming: scan,
            librarySlimmingRecycle: recycle,
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()
        await model.selectAssets([asset.assetID], additive: false)
        await model.findLibrarySlimmingFromSelection()
        await model.analyzeLibrarySlimming(mode: .seeds)
        model.selectLibrarySlimmingCluster(model.librarySlimmingClusters.first?.id)
        model.selectLibrarySlimmingMember(asset.assetID, additive: false)

        let staleRequest = Task { await model.submitSearchText("old") }
        await waitForAssetPageFetchToBlock(service)

        await model.moveSelectedLibrarySlimmingMembersToRecycle()
        XCTAssertFalse(model.items.contains(where: { $0.assetID == asset.assetID }))

        service.releaseBlockedAssetPageFetch()
        await staleRequest.value

        XCTAssertFalse(model.items.contains(where: { $0.assetID == asset.assetID }))
    }

    func testSuccessfulRestoreRefreshesCurrentGalleryAndReviewQueue() async {
        let sourceID = UUID()
        let tag = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "restored.jpg")
        let reviewItem = ReviewQueueItemProjection(
            assetID: asset.assetID,
            fileName: asset.fileName,
            availability: .available,
            acceptedTagCount: 0,
            rejectedTagCount: 0
        )
        let entryID = UUID()
        let entry = RecycleEntryRecord(
            id: entryID,
            assetID: asset.assetID,
            sourceID: sourceID,
            sourceKind: .file,
            trashedAtMs: 1,
            purgeAfterMs: 2,
            state: .recycled,
            quarantineRelativePath: "objects/restored.jpg",
            originalRelativePath: "restored.jpg",
            photosLocalIdentifier: nil,
            errorCode: nil,
            fileName: "restored.jpg"
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [],
            tags: [tag],
            startsConnected: true,
            hasPendingCatalogReconcileJobs: false
        )
        let review = FakePersonalizationReviewPort()
        let recycle = FakeLibrarySlimmingRecyclePort(
            entries: [entry],
            entriesAfterRestores: [[]]
        )
        let model = LibraryWorkspaceModel(
            service: service,
            review: review,
            librarySlimmingRecycle: recycle,
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()
        await model.enterReviewQueue(tagID: tag.id, displayName: tag.displayName)
        await model.refreshLibrarySlimmingRecycleEntries()
        service.replaceItems([asset])
        review.replaceQueueItems([reviewItem])

        await model.restoreLibrarySlimmingRecycleEntry(entryID)

        XCTAssertEqual(model.items.map(\.assetID), [asset.assetID])
        XCTAssertEqual(model.reviewQueueItems.map(\.assetID), [asset.assetID])
        XCTAssertTrue(model.librarySlimmingRecycleEntries.isEmpty)
    }

    func testCancelledRecycleWriteAuthorizationKeepsFailedPhotoSelected() async {
        let sourceID = UUID()
        let assetA = Self.makeAsset(sourceID: sourceID, fileName: "a.jpg")
        let assetB = Self.makeAsset(sourceID: sourceID, fileName: "b.jpg")
        let cluster = SlimmingCluster(
            id: UUID(),
            kind: .nearDuplicateScene,
            memberAssetIDs: [assetA.assetID, assetB.assetID],
            representativeAssetID: assetA.assetID,
            score: 0.99,
            modelIdentity: .featurePrintOnly
        )
        let scan = StubLibrarySlimmingScanPort()
        scan.seedClusters = [cluster]
        let recycle = FakeLibrarySlimmingRecyclePort(
            moveOutcomes: [
                LibrarySlimmingRecycleMoveOutcome(
                    recycledEntryIDs: [],
                    skippedPhotosAssetIDs: [],
                    failedAssetIDs: [assetB.assetID],
                    authorizationRequiredSourceIDs: [sourceID],
                    authorizationRequiredAssetIDs: [assetB.assetID],
                    authorizationDeniedPhotosAssetIDs: []
                ),
            ]
        )
        let mutationAuthorization = FakeFolderMutationAuthorizationPort(outcome: .cancelled)
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: [assetA, assetB],
                initialItems: [assetA, assetB],
                startsConnected: true,
                hasPendingCatalogReconcileJobs: false
            ),
            librarySlimming: scan,
            librarySlimmingRecycle: recycle,
            librarySlimmingMutationAuthorization: mutationAuthorization,
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()
        await model.selectAssets([assetA.assetID], additive: false)
        await model.findLibrarySlimmingFromSelection()
        await model.analyzeLibrarySlimming(mode: .seeds)
        model.selectLibrarySlimmingCluster(cluster.id)
        model.selectLibrarySlimmingMember(assetB.assetID, additive: false)

        await model.moveSelectedLibrarySlimmingMembersToRecycle()

        XCTAssertEqual(mutationAuthorization.authorizedSourceIDs, [sourceID])
        XCTAssertFalse(model.isMutatingLibrarySlimmingRecycle)
        XCTAssertEqual(model.selectedLibrarySlimmingMemberIDs, [assetB.assetID])
        XCTAssertTrue(model.librarySlimmingStatusMessage?.contains("需要写入授权") == true)
        XCTAssertTrue(model.librarySlimmingRecycleEntries.isEmpty)
    }

    func testPersistedRecycleAuthorizationFailureDoesNotRequestFinderAgain() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "a.jpg")
        let cluster = SlimmingCluster(
            id: UUID(),
            kind: .nearDuplicateScene,
            memberAssetIDs: [asset.assetID],
            representativeAssetID: asset.assetID,
            score: 0.99,
            modelIdentity: .featurePrintOnly
        )
        let scan = StubLibrarySlimmingScanPort()
        scan.seedClusters = [cluster]
        let recycle = FakeLibrarySlimmingRecyclePort(
            moveOutcomes: [
                LibrarySlimmingRecycleMoveOutcome(
                    recycledEntryIDs: [],
                    skippedPhotosAssetIDs: [],
                    failedAssetIDs: [asset.assetID],
                    authorizationRequiredSourceIDs: [],
                    authorizationRequiredAssetIDs: [],
                    authorizationDeniedPhotosAssetIDs: [],
                    mutationAuthorizationInvalidAssetIDs: [asset.assetID]
                ),
            ]
        )
        let mutationAuthorization = FakeFolderMutationAuthorizationPort()
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: [asset],
                initialItems: [asset],
                startsConnected: true,
                hasPendingCatalogReconcileJobs: false
            ),
            librarySlimming: scan,
            librarySlimmingRecycle: recycle,
            librarySlimmingMutationAuthorization: mutationAuthorization,
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()
        await model.selectAssets([asset.assetID])
        await model.findLibrarySlimmingFromSelection()
        await model.analyzeLibrarySlimming(mode: .seeds)
        model.selectLibrarySlimmingCluster(model.librarySlimmingClusters.first?.id)
        model.selectLibrarySlimmingMember(asset.assetID, additive: false)

        await model.moveSelectedLibrarySlimmingMembersToRecycle()

        XCTAssertTrue(mutationAuthorization.authorizedSourceIDs.isEmpty)
        XCTAssertEqual(model.selectedLibrarySlimmingMemberIDs, [asset.assetID])
        XCTAssertEqual(
            model.librarySlimmingStatusMessage,
            "失败 1 张（已有来源权限不可用；请从左侧来源菜单更新回收权限后重试）"
        )
    }

    func testSourceChangedRecycleFailureExplainsRequiredRecoveryFlow() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "changed.jpg")
        let cluster = SlimmingCluster(
            id: UUID(),
            kind: .nearDuplicateScene,
            memberAssetIDs: [asset.assetID],
            representativeAssetID: asset.assetID,
            score: 0.99,
            modelIdentity: .featurePrintOnly
        )
        let scan = StubLibrarySlimmingScanPort()
        scan.seedClusters = [cluster]
        let recycle = FakeLibrarySlimmingRecyclePort(
            moveOutcomes: [
                LibrarySlimmingRecycleMoveOutcome(
                    recycledEntryIDs: [],
                    skippedPhotosAssetIDs: [],
                    failedAssetIDs: [asset.assetID],
                    authorizationRequiredSourceIDs: [],
                    authorizationRequiredAssetIDs: [],
                    authorizationDeniedPhotosAssetIDs: [],
                    sourceChangedAssetIDs: [asset.assetID]
                ),
            ]
        )
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: [asset],
                initialItems: [asset],
                startsConnected: true,
                hasPendingCatalogReconcileJobs: false
            ),
            librarySlimming: scan,
            librarySlimmingRecycle: recycle,
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()
        await model.selectAssets([asset.assetID])
        await model.findLibrarySlimmingFromSelection()
        await model.analyzeLibrarySlimming(mode: .seeds)
        model.selectLibrarySlimmingCluster(model.librarySlimmingClusters.first?.id)
        model.selectLibrarySlimmingMember(asset.assetID, additive: false)

        await model.moveSelectedLibrarySlimmingMembersToRecycle()

        XCTAssertEqual(model.selectedLibrarySlimmingMemberIDs, [asset.assetID])
        XCTAssertEqual(
            model.librarySlimmingStatusMessage,
            "失败 1 张（来源已变化；请立即刷新照片来源，等待完成后重新分析，再重试）"
        )
    }

    func testRecycleMoveEndsMutatingStateBeforeRefreshingRecycleList() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "changed.jpg")
        let cluster = SlimmingCluster(
            id: UUID(),
            kind: .nearDuplicateScene,
            memberAssetIDs: [asset.assetID],
            representativeAssetID: asset.assetID,
            score: 0.99,
            modelIdentity: .featurePrintOnly
        )
        let scan = StubLibrarySlimmingScanPort()
        scan.seedClusters = [cluster]
        let recycle = FakeLibrarySlimmingRecyclePort(
            moveOutcomes: [
                LibrarySlimmingRecycleMoveOutcome(
                    recycledEntryIDs: [],
                    skippedPhotosAssetIDs: [],
                    failedAssetIDs: [asset.assetID],
                    authorizationRequiredSourceIDs: [],
                    authorizationRequiredAssetIDs: [],
                    authorizationDeniedPhotosAssetIDs: [],
                    sourceChangedAssetIDs: [asset.assetID]
                ),
            ],
            blocksList: true
        )
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: [asset],
                initialItems: [asset],
                startsConnected: true,
                hasPendingCatalogReconcileJobs: false
            ),
            librarySlimming: scan,
            librarySlimmingRecycle: recycle,
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()
        await model.selectAssets([asset.assetID])
        await model.findLibrarySlimmingFromSelection()
        await model.analyzeLibrarySlimming(mode: .seeds)
        model.selectLibrarySlimmingCluster(model.librarySlimmingClusters.first?.id)
        model.selectLibrarySlimmingMember(asset.assetID, additive: false)

        let moveTask = Task { @MainActor in
            await model.moveSelectedLibrarySlimmingMembersToRecycle()
        }
        let didStartListRefresh = await Task.detached {
            recycle.waitUntilListRefreshStarts()
        }.value

        XCTAssertTrue(didStartListRefresh)
        XCTAssertFalse(model.isMutatingLibrarySlimmingRecycle)
        XCTAssertTrue(model.librarySlimmingStatusMessage?.contains("来源已变化") == true)

        recycle.releaseBlockedListRefresh()
        await moveTask.value
    }

    func testPhotosMutationFailureDoesNotSuggestFolderRecycleAuthorization() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "photos.jpg")
        let cluster = SlimmingCluster(
            id: UUID(),
            kind: .nearDuplicateScene,
            memberAssetIDs: [asset.assetID],
            representativeAssetID: asset.assetID,
            score: 0.99,
            modelIdentity: .featurePrintOnly
        )
        let scan = StubLibrarySlimmingScanPort()
        scan.seedClusters = [cluster]
        let recycle = FakeLibrarySlimmingRecyclePort(
            moveOutcomes: [
                LibrarySlimmingRecycleMoveOutcome(
                    recycledEntryIDs: [],
                    skippedPhotosAssetIDs: [],
                    failedAssetIDs: [asset.assetID],
                    authorizationRequiredSourceIDs: [],
                    authorizationRequiredAssetIDs: [],
                    authorizationDeniedPhotosAssetIDs: [],
                    photosMutationFailedAssetIDs: [asset.assetID],
                    photosMutationFailureCategories: [.system],
                    photosMutationFailureCodes: ["PHPhotosErrorDomain#-1"]
                ),
            ]
        )
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    kind: .photos,
                    displayName: "Apple Photos",
                    state: .active
                ),
                reconciledItems: [asset],
                initialItems: [asset],
                startsConnected: true,
                hasPendingCatalogReconcileJobs: false
            ),
            librarySlimming: scan,
            librarySlimmingRecycle: recycle,
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()
        await model.selectAssets([asset.assetID])
        await model.findLibrarySlimmingFromSelection()
        await model.analyzeLibrarySlimming(mode: .seeds)
        model.selectLibrarySlimmingCluster(model.librarySlimmingClusters.first?.id)
        model.selectLibrarySlimmingMember(asset.assetID, additive: false)

        await model.moveSelectedLibrarySlimmingMembersToRecycle()

        XCTAssertEqual(
            model.librarySlimmingRecycleActionMessage,
            "失败 1 张（系统照片服务未完成操作，照片仍保留；请重试，若持续失败请打开「照片」App确认系统图库可用；诊断码 PHPhotosErrorDomain#-1）"
        )
        XCTAssertFalse(
            model.librarySlimmingRecycleActionMessage?.contains("更新回收权限") == true
        )
    }

    func testRequestPhotosLibraryWriteAuthorizationUpdatesStatusMessage() async {
        let sourceID = UUID()
        let mutation = RecordingPhotosLibraryMutationPort(authorization: .authorized)
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    kind: .photos,
                    displayName: "Apple Photos",
                    state: .active
                ),
                reconciledItems: [],
                startsConnected: true,
                sourceIsReconcileClean: true,
                hasPendingCatalogReconcileJobs: false
            ),
            photosLibraryMutation: mutation,
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()
        await waitForCatalogScanToFinish(model)

        await model.requestPhotosLibraryWriteAuthorization(for: sourceID)

        XCTAssertEqual(mutation.requestAuthorizationCallCount, 1)
        XCTAssertEqual(
            model.librarySlimmingStatusMessage,
            "已获得照片库写入权限，可以重新执行移入回收站。"
        )
    }

    func testRequestPhotosLibraryWriteAuthorizationReportsDenied() async {
        let sourceID = UUID()
        let mutation = RecordingPhotosLibraryMutationPort(authorization: .denied)
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    kind: .photos,
                    displayName: "Apple Photos",
                    state: .active
                ),
                reconciledItems: [],
                startsConnected: true,
                sourceIsReconcileClean: true,
                hasPendingCatalogReconcileJobs: false
            ),
            photosLibraryMutation: mutation,
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()
        await waitForCatalogScanToFinish(model)

        await model.requestPhotosLibraryWriteAuthorization(for: sourceID)

        XCTAssertEqual(mutation.requestAuthorizationCallCount, 1)
        XCTAssertEqual(
            model.librarySlimmingStatusMessage,
            "未获得照片库写入权限，请在系统设置中允许 ImageAll 访问照片库后重试。"
        )
    }

    func testLibrarySlimmingRestoreRequestsWriteAuthorizationAndRetries() async {
        let sourceID = UUID()
        let entryID = UUID()
        let assetID = UUID()
        let recycle = FakeLibrarySlimmingRecyclePort(
            entries: [
                RecycleEntryRecord(
                    id: entryID,
                    assetID: assetID,
                    sourceID: sourceID,
                    sourceKind: .file,
                    trashedAtMs: 1,
                    purgeAfterMs: 2,
                    state: .recycled,
                    quarantineRelativePath: "objects/entry.jpg",
                    originalRelativePath: "entry.jpg",
                    photosLocalIdentifier: nil,
                    errorCode: nil,
                    fileName: "entry.jpg"
                ),
            ],
            restoreAuthorizationFailures: 1
        )
        let mutationAuthorization = FakeFolderMutationAuthorizationPort()
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: []
            ),
            librarySlimmingRecycle: recycle,
            librarySlimmingMutationAuthorization: mutationAuthorization,
            idlePrewarmInstallEventMonitor: false
        )
        await model.refreshLibrarySlimmingRecycleEntries()
        let thumbnailReloadVersionBeforeRestore =
            model.librarySlimmingThumbnailReloadVersion(for: assetID)

        await model.restoreLibrarySlimmingRecycleEntry(entryID)

        XCTAssertEqual(recycle.restoreEntryIDCalls, [entryID, entryID])
        XCTAssertEqual(mutationAuthorization.authorizedSourceIDs, [sourceID])
        XCTAssertEqual(model.librarySlimmingStatusMessage, "已从回收站恢复")
        XCTAssertGreaterThan(
            model.librarySlimmingThumbnailReloadVersion(for: assetID),
            thumbnailReloadVersionBeforeRestore
        )
    }

    func testApplicationDidBecomeActiveRecoversAndRunsRecycleMaintenance() async {
        let recycle = FakeLibrarySlimmingRecyclePort()
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: UUID(),
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: []
        )
        let model = LibraryWorkspaceModel(
            service: service,
            librarySlimmingRecycle: recycle,
            idlePrewarmInstallEventMonitor: false
        )

        await model.applicationDidBecomeActive()

        XCTAssertEqual(recycle.recoverCallCount, 1)
        XCTAssertEqual(recycle.enqueuePurgeCallCount, 2)
        XCTAssertEqual(service.librarySlimmingJobRunCount, 1)
    }

    func testPendingSeedAnalyzeCancelledWhenNavigationSuperseded() async {
        let sourceID = UUID()
        let assetA = Self.makeAsset(sourceID: sourceID, fileName: "a.jpg")
        let assetB = Self.makeAsset(sourceID: sourceID, fileName: "b.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [assetA, assetB],
            initialItems: [assetA, assetB]
        )
        let stub = StubLibrarySlimmingScanPort()
        let model = LibraryWorkspaceModel(service: service, librarySlimming: stub)
        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAssets(Set([assetA.assetID]), additive: false)

        await model.findLibrarySlimmingFromSelection()
        let slimmingRequest = model.beginBrowsingNavigation()
        model.bindPendingLibrarySlimmingSeedAnalyzeIfNeeded(to: slimmingRequest)

        let galleryRequest = model.beginBrowsingNavigation()
        model.cancelPendingLibrarySlimmingSeedAnalyze()
        await model.navigate(to: .all, requestID: galleryRequest)
        await model.navigate(to: .librarySlimming, requestID: slimmingRequest)

        XCTAssertTrue(stub.lastSeedAssetIDs.isEmpty)
        XCTAssertFalse(model.isAnalyzingLibrarySlimming)
    }

    func testStaleReviewNavigationDoesNotResurrectAfterNewerGalleryNavigate() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "gallery.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset]
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        let staleReviewRequest = model.beginBrowsingNavigation()
        model.applyImmediateBrowsingPresentation(for: .reviewSuggestions)

        let latestGalleryRequest = model.beginBrowsingNavigation()
        model.applyImmediateBrowsingPresentation(for: .all)
        await model.navigate(to: .all, requestID: latestGalleryRequest)
        await model.navigate(to: .reviewSuggestions, requestID: staleReviewRequest)

        XCTAssertNil(model.reviewMode)
        XCTAssertEqual(model.browsingTitle, "全部照片")
    }

    func testStartupRequestsFullRepairWhenCatalogIsIncomplete() async {
        let sourceID = UUID()
        let source = LibrarySourceSummary(
            id: sourceID,
            kind: .photos,
            displayName: "Apple Photos",
            state: .active
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: source,
            reconciledItems: [],
            startsConnected: true,
            photosLibrarySupportedImageCount: 120,
            photosCatalogAssetCount: 40
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await waitForCatalogScanToFinish(model)
        let repairCountAfterStart = service.photosFullRepairCallCount
        await model.selectSource(sourceID)

        XCTAssertEqual(repairCountAfterStart, 1)
        XCTAssertEqual(service.photosFullRepairCallCount, 1)
        XCTAssertEqual(service.photosSyncCallCount, 0)
    }

    func testStartupDoesNotDuplicatePhotoKitEnumerationForActiveReconcile() async {
        let sourceID = UUID()
        let source = LibrarySourceSummary(
            id: sourceID,
            kind: .photos,
            displayName: "Apple Photos",
            state: .active
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: source,
            reconciledItems: [],
            startsConnected: true,
            jobActivityItems: [
                JobActivityItem(
                    id: UUID(),
                    sourceID: sourceID,
                    kind: .photosReconcile,
                    state: .running,
                    controlRequest: .none,
                    progress: JobProgress(completed: 10, total: 120)
                ),
            ],
            photosLibrarySupportedImageCount: 120,
            photosCatalogAssetCount: 40
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await waitForCatalogScanToFinish(model)

        XCTAssertEqual(service.photosFullRepairCallCount, 0)
        XCTAssertEqual(service.photosSyncCallCount, 0)
    }

    func testStartupSkipsPhotosSyncWhenSourceIsReconcileClean() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "cached.heic")
        let source = LibrarySourceSummary(
            id: sourceID,
            kind: .photos,
            displayName: "Apple Photos",
            state: .active
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: source,
            reconciledItems: [asset],
            initialItems: [asset],
            startsConnected: true,
            photosLibrarySupportedImageCount: 100,
            photosCatalogAssetCount: 100,
            sourceIsReconcileClean: true,
            hasPendingCatalogReconcileJobs: false
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()

        XCTAssertEqual(model.phase, .content)
        XCTAssertEqual(model.items.map(\.assetID), [asset.assetID])
        XCTAssertFalse(model.isCatalogScanning)
        XCTAssertEqual(service.photosSyncCallCount, 0)
        XCTAssertEqual(service.photosFullRepairCallCount, 0)
        XCTAssertEqual(service.reconcileRunCount, 0)
    }

    func testPhotosScanCompletionReloadsSelectedSourceGrid() async {
        let sourceID = UUID()
        let partial = Self.makeAsset(sourceID: sourceID, fileName: "icloud.heic")
        let complete = [
            partial,
            Self.makeAsset(sourceID: sourceID, fileName: "local-hdd2.heic"),
        ]
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                kind: .photos,
                displayName: "Apple Photos",
                state: .active
            ),
            reconciledItems: complete,
            initialItems: [partial],
            startsConnected: true,
            blocksReconcileRuns: true,
            photosLibrarySupportedImageCount: 2,
            photosCatalogAssetCount: 2
        )
        let model = LibraryWorkspaceModel(
            service: service,
            catalogProgressRefreshInterval: .milliseconds(1)
        )

        await model.start()
        while !service.hasStartedBlockedReconcile {
            await Task.yield()
        }
        await model.selectSource(sourceID)
        XCTAssertEqual(
            model.items.map(\.fileName),
            ["icloud.heic"],
            "after selectSource"
        )

        service.releaseBlockedReconcile()
        for _ in 0 ..< 10_000 {
            if model.items.count == 2 { break }
            await Task.yield()
        }
        XCTAssertEqual(
            model.items.count,
            2,
            "after scan completion, got \(model.items.map(\.fileName))"
        )
        XCTAssertEqual(
            Set(model.items.map(\.fileName)),
            Set(["icloud.heic", "local-hdd2.heic"])
        )
    }

    func testSelectPhotosSourceDoesNotRequeueSync() async {
        let sourceID = UUID()
        let source = LibrarySourceSummary(
            id: sourceID,
            kind: .photos,
            displayName: "Apple Photos",
            state: .active
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: source,
            reconciledItems: [],
            startsConnected: true
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await waitForCatalogScanToFinish(model)
        let syncCountAfterStart = service.photosSyncCallCount
        await model.selectSource(sourceID)
        await model.selectSource(nil)
        await model.selectSource(sourceID)

        XCTAssertTrue(model.selectedSourceIsPhotos)
        XCTAssertEqual(syncCountAfterStart, 1)
        XCTAssertEqual(service.photosSyncCallCount, 1)
        XCTAssertEqual(service.lastPhotosSyncSourceID, sourceID)
        XCTAssertEqual(service.photosConnectCallCount, 0)
    }

    func testPhotosAuthorizationFailureRefreshesSourceAndShowsAuthorizationNotice() async {
        let sourceID = UUID()
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                kind: .photos,
                displayName: "Apple Photos",
                state: .active
            ),
            reconciledItems: [],
            startsConnected: true,
            photosAuthorizationFails: true
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await waitForCatalogScanToFinish(model)

        XCTAssertEqual(model.phase, .content)
        XCTAssertEqual(model.sources.first?.state, .authorizationRequired)
        XCTAssertEqual(model.notice, .photosAuthorizationRequired)
    }

    func testReauthorizingSourceRestoresActiveStateAndRunsReconcile() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .authorizationRequired
            ),
            reconciledItems: [asset]
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        XCTAssertEqual(model.sources.first?.state, .authorizationRequired)

        await model.reauthorizeSource(sourceID)
        await waitForCatalogScanToFinish(model)

        XCTAssertEqual(model.sources.first?.state, .active)
        XCTAssertEqual(model.items.map(\.assetID), [asset.assetID])
        XCTAssertEqual(service.reauthorizeCallCount, 1)
        XCTAssertEqual(service.reconcileRunCount, 2)
    }

    func testDisablingSourceKeepsCatalogItemsAndMarksSourceDisabled() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [asset]
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.disableSource(sourceID)

        XCTAssertEqual(model.sources.first?.state, .disabled)
        XCTAssertEqual(model.items.map(\.assetID), [asset.assetID])
        XCTAssertEqual(service.disableCallCount, 1)
        XCTAssertEqual(service.reconcileRunCount, 1)
        XCTAssertEqual(model.notice, .sourceDisabled(displayName: "Fixture"))
    }

    func testDeletingSourceRemovesSourceAndItsCatalogItemsFromWorkspace() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Downloads",
                state: .disabled
            ),
            reconciledItems: [],
            initialItems: [asset],
            startsConnected: true,
            hasPendingCatalogReconcileJobs: false
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        let deleted = await model.deleteSource(sourceID)

        XCTAssertTrue(deleted)
        XCTAssertTrue(model.sources.isEmpty)
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertEqual(model.phase, .empty)
        XCTAssertEqual(service.deleteSourceCallCount, 1)
        XCTAssertEqual(
            model.notice,
            .sourceDeleted(displayName: "Downloads", assetCount: 1)
        )
    }

    func testDeletingSourceWithUnresolvedRecycleEntriesKeepsSourceVisible() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [],
            sourceDeletionError: .unresolvedRecycleEntries(
                blockers: LibrarySourceDeletionBlockers(
                    recycledItemCount: 1,
                    discardableAuthorizationFailureCount: 1,
                    inspectionRequiredCount: 0
                )
            ),
            initialItems: [asset],
            startsConnected: true,
            hasPendingCatalogReconcileJobs: false
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        let deleted = await model.deleteSource(sourceID)

        XCTAssertFalse(deleted)
        XCTAssertEqual(model.sources.map(\.id), [sourceID])
        XCTAssertEqual(model.items.map(\.assetID), [asset.assetID])
        XCTAssertEqual(
            model.notice,
            .sourceDeletionBlockedByRecycle(
                sourceID: sourceID,
                displayName: "Fixture",
                blockers: LibrarySourceDeletionBlockers(
                    recycledItemCount: 1,
                    discardableAuthorizationFailureCount: 1,
                    inspectionRequiredCount: 0
                )
            )
        )
        let remoteNotice = await model.currentWorkspaceNotice()
        XCTAssertEqual(remoteNotice?.actions, [WorkspaceNoticeActionProjection(
            id: "openRecycleBin",
            kind: .openRecycleBin,
            title: "前往回收站",
            sourceID: sourceID
        )])
        let staleActionPerformed = await model.performWorkspaceNoticeAction(
            noticeID: "stale",
            actionID: "openRecycleBin"
        )
        XCTAssertFalse(staleActionPerformed)
        let currentActionPerformed = await model.performWorkspaceNoticeAction(
            noticeID: remoteNotice?.id ?? "",
            actionID: "openRecycleBin"
        )
        XCTAssertTrue(currentActionPerformed)
    }

    func testSourceDeletionBlockedNoticeNamesEveryActionableClassAndStops() {
        let notice = LibraryWorkspaceNotice.sourceDeletionBlockedByRecycle(
            sourceID: UUID(),
            displayName: "Downloads",
            blockers: LibrarySourceDeletionBlockers(
                recycledItemCount: 11,
                discardableAuthorizationFailureCount: 4,
                inspectionRequiredCount: 2
            )
        )

        let message = LibraryWorkspaceView.noticeText(notice)

        XCTAssertTrue(message.contains("Downloads"))
        XCTAssertTrue(message.contains("尚未删除"))
        XCTAssertTrue(message.contains("没有在后台继续"))
        XCTAssertTrue(message.contains("11 个待恢复或永久清理"))
        XCTAssertTrue(message.contains("4 个未执行的授权失败待撤销"))
        XCTAssertTrue(message.contains("2 个位置待检查"))
    }

    func testSourceActionFailureKeepsVisibleCatalogAndShowsNotice() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [asset],
            sourceMutationFails: true
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.disableSource(sourceID)

        XCTAssertEqual(model.phase, .content)
        XCTAssertEqual(model.sources.first?.state, .active)
        XCTAssertEqual(model.items.map(\.assetID), [asset.assetID])
        XCTAssertEqual(model.notice, .sourceActionFailed)
    }

    func testScanFailureIsVisibleInsteadOfLookingLikeAnEmptyLibrary() async {
        let sourceID = UUID()
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [],
            scanFails: true
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)

        XCTAssertEqual(model.phase, .failed(.scanFailed))
        XCTAssertEqual(model.sources.map(\.id), [sourceID])
    }

    func testSelectedAssetCanBeAcceptedAndUndoneFromInspector() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID)
        let tag = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [asset],
            tags: [tag]
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAsset(asset.assetID)

        XCTAssertEqual(model.inspectorTags.first?.decision, .unknown)

        await model.requestTagDecision(tagID: tag.id, action: .accept)

        XCTAssertEqual(model.inspectorTags.first?.decision, .accepted)
        XCTAssertEqual(model.items.first?.acceptedTagCount, 1)
        XCTAssertTrue(model.canUndoTagMutation)

        await model.undoLastTagMutation()

        XCTAssertEqual(model.inspectorTags.first?.decision, .unknown)
        XCTAssertEqual(model.items.first?.acceptedTagCount, 0)
        XCTAssertFalse(model.canUndoTagMutation)
    }

    func testSearchAndTagFiltersUseExplicitAnyAndClearHiddenSelection() async {
        let sourceID = UUID()
        let first = Self.makeAsset(sourceID: sourceID, fileName: "first.jpg")
        let second = Self.makeAsset(sourceID: sourceID, fileName: "beach.jpg")
        let family = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let print = TagListItem(id: UUID(), displayName: "Print", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [first, second],
            tags: [family, print]
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAsset(first.assetID)

        await model.applySearchText("beach")
        await model.toggleAcceptedTagFilter(family.id)
        await model.toggleAcceptedTagFilter(print.id)
        await model.setTagMatchMode(.any)

        XCTAssertTrue(model.selectedAssetIDs.isEmpty)
        XCTAssertEqual(model.items.map(\.assetID), [second.assetID])
        XCTAssertEqual(service.lastFilter.searchText, "beach")
        XCTAssertEqual(service.lastFilter.tagMatchMode, .any)
        XCTAssertEqual(
            Set(service.lastFilter.tagDecisionFilters.map(\.tagID)),
            Set([family.id, print.id])
        )
        XCTAssertTrue(service.lastFilter.tagDecisionFilters.allSatisfy { $0.decision == .accepted })
    }

    func testIncludedAndExcludedTagFiltersUpdateFilterState() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "photo.jpg")
        let family = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let work = TagListItem(id: UUID(), displayName: "Work", state: .active)
        let vacation = TagListItem(id: UUID(), displayName: "Vacation", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [asset],
            tags: [family, work, vacation]
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)

        await model.toggleIncludedTagFilter(family.id, matchMode: .any)
        await model.toggleIncludedTagFilter(work.id, matchMode: .all)
        await model.toggleExcludedTagFilter(vacation.id)

        XCTAssertTrue(model.isTagFilterIncluded(family.id))
        XCTAssertTrue(model.isTagFilterIncluded(work.id))
        XCTAssertFalse(model.isTagFilterIncluded(vacation.id))
        XCTAssertTrue(model.isTagFilterExcluded(vacation.id))
        XCTAssertEqual(model.tagMatchMode, .all)
        XCTAssertEqual(
            Set(service.lastFilter.tagDecisionFilters.map(\.tagID)),
            Set([family.id, work.id])
        )
        XCTAssertEqual(service.lastFilter.excludedTagIDs, [vacation.id])
        XCTAssertEqual(
            model.tagFilterSummaryText(),
            "Family 且 Work · 排除 Vacation"
        )
    }

    func testSetTagDecisionFilterClearsExcludedStateForSameTag() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "photo.jpg")
        let family = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [asset],
            tags: [family]
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)

        await model.toggleExcludedTagFilter(family.id)
        XCTAssertTrue(model.isTagFilterExcluded(family.id))

        await model.setTagDecisionFilter(tagID: family.id, decision: .accepted)

        XCTAssertTrue(model.isTagFilterIncluded(family.id))
        XCTAssertFalse(model.isTagFilterExcluded(family.id))
        XCTAssertEqual(service.lastFilter.tagDecisionFilters.map(\.tagID), [family.id])
        XCTAssertTrue(service.lastFilter.excludedTagIDs.isEmpty)
    }

    func testUnionAndIntersectionTagFiltersSetMatchMode() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "photo.jpg")
        let family = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let work = TagListItem(id: UUID(), displayName: "Work", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [asset],
            tags: [family, work]
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)

        await model.toggleIncludedTagFilter(family.id, matchMode: .any)
        await model.toggleIncludedTagFilter(work.id, matchMode: .any)
        XCTAssertEqual(model.tagMatchMode, .any)
        XCTAssertEqual(model.selectedTagFilterIDs, Set([family.id, work.id]))

        await model.toggleIncludedTagFilter(family.id, matchMode: .all)
        await model.toggleIncludedTagFilter(work.id, matchMode: .all)
        XCTAssertTrue(model.selectedTagFilterIDs.isEmpty)

        await model.toggleIncludedTagFilter(family.id, matchMode: .all)
        await model.toggleIncludedTagFilter(work.id, matchMode: .all)
        XCTAssertEqual(model.tagMatchMode, .all)
        XCTAssertEqual(model.selectedTagFilterIDs, Set([family.id, work.id]))
    }

    func testFilterToSingleIncludedTagClearsOtherTagFilters() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "photo.jpg")
        let family = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let work = TagListItem(id: UUID(), displayName: "Work", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [asset],
            tags: [family, work]
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)

        await model.toggleIncludedTagFilter(family.id)
        await model.toggleExcludedTagFilter(work.id)
        await model.setTagMatchMode(.all)
        await model.filterToSingleIncludedTag(work.id)

        XCTAssertEqual(model.selectedTagFilterIDs, Set([work.id]))
        XCTAssertTrue(model.excludedTagFilterIDs.isEmpty)
        XCTAssertEqual(model.tagMatchMode, .all)
    }

    func testTagFilterSummaryTextFormatsIncludedExcludedAndMatchMode() {
        let family = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let work = TagListItem(id: UUID(), displayName: "Work", state: .active)
        let vacation = TagListItem(id: UUID(), displayName: "Vacation", state: .active)

        XCTAssertEqual(
            LibraryWorkspaceModel.makeTagFilterSummaryText(
                tags: [family, work, vacation],
                includedTagIDs: Set([family.id, work.id]),
                excludedTagIDs: Set([vacation.id]),
                matchMode: .any
            ),
            "Family 或 Work · 排除 Vacation"
        )
        XCTAssertEqual(
            LibraryWorkspaceModel.makeTagFilterSummaryText(
                tags: [family, work],
                includedTagIDs: Set([family.id, work.id]),
                excludedTagIDs: [],
                matchMode: .all
            ),
            "Family 且 Work"
        )
    }

    func testBulkTagDecisionShowsAppliedNotice() async throws {
        let sourceID = UUID()
        let first = Self.makeAsset(sourceID: sourceID, fileName: "first.jpg")
        let second = Self.makeAsset(sourceID: sourceID, fileName: "second.jpg")
        let family = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [first, second],
            tags: [family]
        )
        let model = LibraryWorkspaceModel(service: service)
        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAsset(first.assetID)
        await model.selectAsset(second.assetID, additive: true)

        await model.requestTagDecision(tagID: family.id, action: .accept)

        let notice = try XCTUnwrap(model.notice)
        XCTAssertEqual(
            notice,
            .tagBatchMutationApplied(count: 2, tagDisplayName: "Family", action: .accepted)
        )
        XCTAssertTrue(model.canUndoTagMutation)
        let projectedNotice = await model.currentWorkspaceNotice()
        let remoteNotice = try XCTUnwrap(projectedNotice)
        XCTAssertEqual(remoteNotice.actions.map(\.kind), [.undoTagMutation])
        let actionPerformed = await model.performWorkspaceNoticeAction(
            noticeID: remoteNotice.id,
            actionID: "undoTagMutation"
        )
        XCTAssertTrue(actionPerformed)
        XCTAssertFalse(model.canUndoTagMutation)
        let noticeAfterUndo = await model.currentWorkspaceNotice()
        XCTAssertNil(noticeAfterUndo)
    }

    func testTypingSearchDebouncesToLatestText() async {
        let sourceID = UUID()
        let first = Self.makeAsset(sourceID: sourceID, fileName: "first.jpg")
        let second = Self.makeAsset(sourceID: sourceID, fileName: "beach.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [first, second],
            initialItems: [first, second],
            startsConnected: true
        )
        let model = LibraryWorkspaceModel(
            service: service,
            searchDebounceInterval: .milliseconds(20)
        )

        await model.start()
        await waitForCatalogScanToFinish(model)
        let initialFetchCount = service.assetPageFetchCallCount

        model.scheduleSearchText("first")
        model.scheduleSearchText("beach")
        try? await Task.sleep(for: .milliseconds(60))

        XCTAssertEqual(model.searchText, "beach")
        XCTAssertEqual(model.items.map(\.assetID), [second.assetID])
        XCTAssertEqual(service.assetPageFetchCallCount, initialFetchCount + 1)
    }

    func testSubmittingSearchRunsImmediatelyAndCancelsDebouncedSearch() async {
        let sourceID = UUID()
        let first = Self.makeAsset(sourceID: sourceID, fileName: "first.jpg")
        let second = Self.makeAsset(sourceID: sourceID, fileName: "beach.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [first, second],
            initialItems: [first, second],
            startsConnected: true
        )
        let model = LibraryWorkspaceModel(
            service: service,
            searchDebounceInterval: .milliseconds(20)
        )

        await model.start()
        await waitForCatalogScanToFinish(model)
        let initialFetchCount = service.assetPageFetchCallCount

        model.scheduleSearchText("first")
        await model.submitSearchText("beach")

        XCTAssertEqual(model.searchText, "beach")
        XCTAssertEqual(model.items.map(\.assetID), [second.assetID])
        XCTAssertEqual(service.assetPageFetchCallCount, initialFetchCount + 1)

        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(service.assetPageFetchCallCount, initialFetchCount + 1)
    }

    func testOlderSearchResultCannotReplaceNewerSearch() async {
        let sourceID = UUID()
        let old = Self.makeAsset(sourceID: sourceID, fileName: "old.jpg")
        let new = Self.makeAsset(sourceID: sourceID, fileName: "new.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [old, new],
            initialItems: [old, new],
            startsConnected: true,
            blockedSearchText: "old"
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await waitForCatalogScanToFinish(model)

        let olderSearch = Task { await model.submitSearchText("old") }
        await waitForAssetPageFetchToBlock(service)

        await model.submitSearchText("new")
        XCTAssertEqual(model.items.map(\.assetID), [new.assetID])

        service.releaseBlockedAssetPageFetch()
        await olderSearch.value

        XCTAssertEqual(model.searchText, "new")
        XCTAssertEqual(model.items.map(\.assetID), [new.assetID])
    }

    func testClearingSearchSkipsDebounceDelay() async {
        let sourceID = UUID()
        let first = Self.makeAsset(sourceID: sourceID, fileName: "first.jpg")
        let second = Self.makeAsset(sourceID: sourceID, fileName: "beach.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [first, second],
            initialItems: [first, second],
            startsConnected: true
        )
        let model = LibraryWorkspaceModel(
            service: service,
            searchDebounceInterval: .seconds(5)
        )

        await model.start()
        await waitForCatalogScanToFinish(model)
        await model.applySearchText("beach")
        let filteredFetchCount = service.assetPageFetchCallCount

        model.scheduleSearchText("")
        await waitForItems([first.assetID, second.assetID], model: model)

        XCTAssertEqual(model.searchText, "")
        XCTAssertEqual(service.assetPageFetchCallCount, filteredFetchCount + 1)
    }

    func testSelectAssetsReplacesExistingSelection() async {
        let sourceID = UUID()
        let first = Self.makeAsset(sourceID: sourceID, fileName: "first.jpg")
        let second = Self.makeAsset(sourceID: sourceID, fileName: "second.jpg")
        let third = Self.makeAsset(sourceID: sourceID, fileName: "third.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [first, second, third]
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAsset(first.assetID)

        await model.selectAssets([second.assetID, third.assetID])

        XCTAssertEqual(model.selectedAssetIDs, Set([second.assetID, third.assetID]))
        XCTAssertEqual(model.selectionAnchorIDForTesting, second.assetID)
    }

    func testSelectAssetsAdditiveUnionsSelection() async {
        let sourceID = UUID()
        let first = Self.makeAsset(sourceID: sourceID, fileName: "first.jpg")
        let second = Self.makeAsset(sourceID: sourceID, fileName: "second.jpg")
        let third = Self.makeAsset(sourceID: sourceID, fileName: "third.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [first, second, third]
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAsset(first.assetID)

        await model.selectAssets([second.assetID, third.assetID], additive: true)

        XCTAssertEqual(model.selectedAssetIDs, Set([first.assetID, second.assetID, third.assetID]))
    }

    func testSelectAssetsEmptySelectionClearsSelection() async {
        let sourceID = UUID()
        let first = Self.makeAsset(sourceID: sourceID, fileName: "first.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [first]
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAsset(first.assetID)

        await model.selectAssets([])

        XCTAssertTrue(model.selectedAssetIDs.isEmpty)
        XCTAssertNil(model.selectionAnchorIDForTesting)
    }

    func testSelectAllVisibleAssetsSelectsLoadedItemsOnly() async {
        let sourceID = UUID()
        let first = Self.makeAsset(sourceID: sourceID, fileName: "first.jpg")
        let second = Self.makeAsset(sourceID: sourceID, fileName: "second.jpg")
        let third = Self.makeAsset(sourceID: sourceID, fileName: "third.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [first, second, third]
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAsset(first.assetID)

        await model.selectAllVisibleAssets()

        XCTAssertEqual(
            model.selectedAssetIDs,
            Set([first.assetID, second.assetID, third.assetID])
        )
        XCTAssertEqual(model.selectionAnchorIDForTesting, first.assetID)
    }

    func testCopyGalleryAbsolutePathsUsesSelectedGridOrder() async {
        let sourceID = UUID()
        let first = Self.makeAsset(sourceID: sourceID, fileName: "first.jpg")
        let second = Self.makeAsset(sourceID: sourceID, fileName: "second.jpg")
        let third = Self.makeAsset(sourceID: sourceID, fileName: "third.jpg")
        let resolver = RecordingLibraryAssetAbsolutePathResolver(
            result: LibraryAssetAbsolutePathResolution(
                absolutePaths: ["/fixture/first.jpg", "/fixture/third.jpg"],
                unavailableAssetCount: 0
            )
        )
        let clipboard = RecordingLibraryAssetPathClipboard()
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: [first, second, third],
                initialItems: [first, second, third],
                startsConnected: true,
                hasPendingCatalogReconcileJobs: false
            ),
            assetAbsolutePathResolver: resolver,
            assetPathClipboard: clipboard,
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()
        await model.selectAssets([third.assetID, first.assetID])

        XCTAssertEqual(
            model.absolutePathCopyMenuTitle(
                contextAssetID: third.assetID,
                surface: .gallery,
                mediaKind: .image
            ),
            "复制所选图片绝对路径（2）"
        )
        XCTAssertEqual(
            model.absolutePathCopyMenuTitle(
                contextAssetID: second.assetID,
                surface: .gallery,
                mediaKind: .image
            ),
            "复制该图片绝对路径"
        )

        await model.copyAbsolutePaths(
            contextAssetID: third.assetID,
            surface: .gallery
        )

        XCTAssertEqual(resolver.requests, [[first.assetID, third.assetID]])
        XCTAssertEqual(
            clipboard.writes,
            [["/fixture/first.jpg", "/fixture/third.jpg"]]
        )
        XCTAssertEqual(
            model.notice,
            .assetAbsolutePathsCopied(copiedCount: 2, unavailableCount: 0)
        )
    }

    func testCopyLibrarySlimmingAbsolutePathsUsesSelectedClusterOrderAndReportsPartialResult() async {
        let sourceID = UUID()
        let seed = Self.makeAsset(sourceID: sourceID, fileName: "seed.jpg")
        let members = [UUID(), UUID(), UUID()]
        let cluster = SlimmingCluster(
            id: UUID(),
            kind: .nearDuplicateScene,
            memberAssetIDs: members,
            representativeAssetID: members[0],
            score: 0.95,
            modelIdentity: .featurePrintOnly
        )
        let slimming = StubLibrarySlimmingScanPort()
        slimming.seedClusters = [cluster]
        let resolver = RecordingLibraryAssetAbsolutePathResolver(
            result: LibraryAssetAbsolutePathResolution(
                absolutePaths: ["/fixture/member-0.jpg"],
                unavailableAssetCount: 1
            )
        )
        let clipboard = RecordingLibraryAssetPathClipboard()
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: [seed],
                initialItems: [seed],
                startsConnected: true,
                hasPendingCatalogReconcileJobs: false
            ),
            librarySlimming: slimming,
            assetAbsolutePathResolver: resolver,
            assetPathClipboard: clipboard,
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()
        await model.selectAssets([seed.assetID])
        await model.findLibrarySlimmingFromSelection()
        await model.analyzeLibrarySlimming(mode: .seeds)
        model.selectLibrarySlimmingMember(members[2], additive: false)
        model.selectLibrarySlimmingMember(members[0], additive: true)

        await model.copyAbsolutePaths(
            contextAssetID: members[2],
            surface: .librarySlimming
        )

        XCTAssertEqual(resolver.requests, [[members[0], members[2]]])
        XCTAssertEqual(clipboard.writes, [["/fixture/member-0.jpg"]])
        XCTAssertEqual(
            model.notice,
            .assetAbsolutePathsCopied(copiedCount: 1, unavailableCount: 1)
        )
    }

    func testProductionAbsolutePathResolverUsesFolderBookmarkAndExcludesPhotosLocator() async throws {
        let roots = FolderAuthorizationTestSupport.TempRootRegistry()
        defer { roots.cleanup() }
        let rootURL = try roots.makeRoot(label: "absolute-path-copy")
        let database = try FolderAuthorizationTestSupport.makeDatabase()
        let bookmarks = FolderAuthorizationTestSupport.MappingBookmarkPort()
        let readBookmark = bookmarks.register(url: rootURL)
        let folderSourceID = UUID()
        let photosSourceID = UUID()
        let folderAssetID = UUID()
        let photosAssetID = UUID()
        let (authorization, repository, _, _) = FolderAuthorizationTestSupport.makeCoordinator(
            database: database,
            picker: FolderAuthorizationTestSupport.FakeDirectoryPicker(),
            bookmarkPort: bookmarks
        )
        try repository.connectFolder(
            sourceID: folderSourceID,
            displayName: "Fixture",
            bookmark: readBookmark,
            mutationBookmark: try bookmarks.createWritableBookmark(for: rootURL),
            jobID: UUID(),
            nowMs: FolderAuthorizationTestSupport.baseTimeMs
        )
        try FolderAuthorizationTestSupport.insertFolderAssetGraph(
            database: database,
            sourceID: folderSourceID,
            assetID: folderAssetID,
            tagID: UUID()
        )
        try FolderAuthorizationTestSupport.insertPhotosSource(
            database: database,
            sourceID: photosSourceID
        )
        try await database.pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO asset (
                    id, source_id, locator_kind, relative_path, photos_local_identifier,
                    locator_state, media_type, content_revision, availability,
                    record_created_at_ms, record_updated_at_ms
                ) VALUES (?, ?, 'photos', NULL, 'photos-fixture', 'current',
                          'public.jpeg', 1, 'available', 1, 1)
                """,
                arguments: [
                    photosAssetID.uuidString.lowercased(),
                    photosSourceID.uuidString.lowercased(),
                ]
            )
        }
        let resolver = LibraryAssetAbsolutePathResolver(
            database: database,
            folderAuthorization: authorization
        )

        let result = try resolver.resolveAbsolutePaths(
            assetIDs: [photosAssetID, folderAssetID]
        )

        XCTAssertEqual(
            result.absolutePaths,
            [rootURL.appendingPathComponent("photo.jpg").path]
        )
        XCTAssertEqual(result.unavailableAssetCount, 1)
        XCTAssertEqual(bookmarks.startCount, 1)
        XCTAssertEqual(bookmarks.stopCount, 1)
    }

    func testReviewQueueShiftSelectionUsesReviewQueueOrder() async {
        let sourceID = UUID()
        let tag = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let assets = (0 ..< 4).map {
            Self.makeAsset(sourceID: sourceID, fileName: "item-\($0).jpg")
        }
        let queueItems = assets.map {
            ReviewQueueItemProjection(
                assetID: $0.assetID,
                fileName: $0.fileName,
                availability: $0.availability,
                acceptedTagCount: 0,
                rejectedTagCount: 0
            )
        }
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: assets,
            tags: [tag]
        )
        let model = LibraryWorkspaceModel(
            service: service,
            review: FakePersonalizationReviewPort(queueItems: queueItems)
        )

        await model.enterReviewQueue(tagID: tag.id, displayName: tag.displayName)
        await model.selectReviewItem(queueItems[1].id)
        await model.selectAsset(assets[3].assetID, extendRange: true)

        XCTAssertEqual(
            model.selectedAssetIDs,
            Set(assets[1 ... 3].map(\.assetID))
        )
        XCTAssertEqual(model.selectionAnchorIDForTesting, assets[1].assetID)
        XCTAssertNil(model.selectedReviewItemID)
    }

    func testSelectAssetsWithoutInspectorRefreshKeepsPriorInspectorAndSkipsFetches() async {
        let sourceID = UUID()
        let first = Self.makeAsset(sourceID: sourceID, fileName: "first.jpg")
        let second = Self.makeAsset(sourceID: sourceID, fileName: "second.jpg")
        let third = Self.makeAsset(sourceID: sourceID, fileName: "third.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [first, second, third]
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAsset(first.assetID)
        let fetchesAfterSelect = service.inspectorDetailFetchCallCount
        let aggregatesAfterSelect = service.selectionAggregateCallCount

        await model.selectAssets(
            [second.assetID, third.assetID],
            shouldRefreshInspector: false
        )

        XCTAssertEqual(model.selectedAssetIDs, Set([second.assetID, third.assetID]))
        XCTAssertEqual(model.inspectorDetail?.assetID, first.assetID)
        XCTAssertEqual(service.inspectorDetailFetchCallCount, fetchesAfterSelect)
        XCTAssertEqual(service.selectionAggregateCallCount, aggregatesAfterSelect)
    }

    func testStaleInspectorRefreshDoesNotOverwriteNewerSelection() async {
        let sourceID = UUID()
        let first = Self.makeAsset(sourceID: sourceID, fileName: "first.jpg")
        let second = Self.makeAsset(sourceID: sourceID, fileName: "second.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [first, second],
            blocksInspectorDetailFetches: 1
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)

        let staleSelect = Task {
            await model.selectAsset(first.assetID)
        }
        for _ in 0 ..< 10_000 where !service.hasStartedBlockedInspectorDetailFetch {
            await Task.yield()
        }
        XCTAssertTrue(service.hasStartedBlockedInspectorDetailFetch)

        await model.selectAsset(second.assetID)
        XCTAssertEqual(model.inspectorDetail?.assetID, second.assetID)

        service.releaseBlockedInspectorDetailFetch()
        await staleSelect.value

        XCTAssertEqual(model.selectedAssetIDs, [second.assetID])
        XCTAssertEqual(
            model.inspectorDetail?.assetID,
            second.assetID,
            "stale refresh for first must not overwrite newer selection"
        )
    }

    func testMarqueeSelectionLogicResolvesAdditiveSelection() {
        let first = UUID()
        let second = UUID()
        let third = UUID()

        XCTAssertEqual(
            LibraryGridMarqueeSelectionLogic.resolvedSelection(
                baseSelection: [first],
                hitIDs: [second, third],
                additive: true
            ),
            Set([first, second, third])
        )
        XCTAssertEqual(
            LibraryGridMarqueeSelectionLogic.resolvedSelection(
                baseSelection: [first],
                hitIDs: [second],
                additive: false
            ),
            Set([second])
        )
    }

    func testMarqueeSelectionLogicIntersectingRects() {
        let first = UUID()
        let second = UUID()
        let frames = [
            first: CGRect(x: 0, y: 0, width: 100, height: 100),
            second: CGRect(x: 108, y: 0, width: 100, height: 100),
        ]

        XCTAssertEqual(
            LibraryGridMarqueeSelectionLogic.assetIDsIntersecting(
                CGRect(x: 20, y: 20, width: 10, height: 10),
                cellFrames: frames
            ),
            Set([first])
        )
        XCTAssertEqual(
            LibraryGridMarqueeSelectionLogic.assetIDsIntersecting(
                CGRect(x: 90, y: 0, width: 30, height: 100),
                cellFrames: frames
            ),
            Set([first, second])
        )
        XCTAssertTrue(
            LibraryGridMarqueeSelectionLogic.assetIDsIntersecting(
                CGRect(x: 104, y: 20, width: 2, height: 2),
                cellFrames: frames
            ).isEmpty
        )
    }

    @MainActor
    func testMarqueeCellFrameStoreSkipsIdenticalPreferenceUpdates() {
        let store = LibraryGridCellFrameStore()
        let assetID = UUID()
        let frames = [assetID: CGRect(x: 0, y: 0, width: 80, height: 80)]
        store.replaceFrames(frames)
        XCTAssertEqual(store.frames, frames)
        store.replaceFrames(frames)
        XCTAssertEqual(store.frames, frames)
        let updated = [assetID: CGRect(x: 1, y: 0, width: 80, height: 80)]
        store.replaceFrames(updated)
        XCTAssertEqual(store.frames, updated)
    }

    func testEnterReviewQueueClearsStaleItemsBeforeLoading() async {
        let sourceID = UUID()
        let tag = TagListItem(id: UUID(), displayName: "雪豹", state: .active)
        let stale = ReviewQueueItemProjection(
            assetID: UUID(),
            fileName: "stale.jpg",
            availability: .available,
            acceptedTagCount: 0,
            rejectedTagCount: 0,
            suggestionOrigin: .featurePrint,
            score: 0.1
        )
        let fresh = ReviewQueueItemProjection(
            assetID: UUID(),
            fileName: "fresh.jpg",
            availability: .available,
            acceptedTagCount: 1,
            rejectedTagCount: 0,
            suggestionOrigin: .personalModel,
            score: 0.9
        )
        let review = FakePersonalizationReviewPort(queueItems: [stale])
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: [],
                tags: [tag]
            ),
            review: review
        )

        await model.enterReviewQueue(tagID: tag.id, displayName: tag.displayName)
        XCTAssertEqual(model.reviewQueueItems.map(\.assetID), [stale.assetID])

        review.replaceQueueItems([fresh])
        await model.enterReviewQueue(tagID: tag.id, displayName: tag.displayName)

        XCTAssertEqual(model.reviewMode, .tagQueue(tagID: tag.id, displayName: "雪豹"))
        XCTAssertEqual(model.reviewQueueItems.map(\.assetID), [fresh.assetID])
        XCTAssertFalse(model.reviewQueueItems.contains(where: { $0.assetID == stale.assetID }))
    }

    func testMultiSelectionShowsMixedStateAndCreatesAcceptedTag() async {
        let sourceID = UUID()
        let first = Self.makeAsset(sourceID: sourceID, fileName: "first.jpg")
        let second = Self.makeAsset(sourceID: sourceID, fileName: "second.jpg")
        let family = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [first, second],
            tags: [family]
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAsset(first.assetID)
        await model.applyTagDecision(tagID: family.id, action: .accept)
        await model.selectAsset(second.assetID, additive: true)

        XCTAssertEqual(model.inspectorTags.first?.decision, .mixed)

        await model.createAndAcceptTag(named: "Print")

        XCTAssertEqual(model.selectedAssetIDs, Set([first.assetID, second.assetID]))
        XCTAssertEqual(model.tags.map(\.displayName), ["Family", "Print"])
        XCTAssertEqual(
            model.inspectorTags.first(where: { $0.displayName == "Print" })?.decision,
            .accepted
        )
        XCTAssertTrue(model.canUndoTagMutation)
    }

    func testBulkNewTagRequestAppliesImmediatelyToAllSelectedAssets() async throws {
        let sourceID = UUID()
        let first = Self.makeAsset(sourceID: sourceID, fileName: "first.jpg")
        let second = Self.makeAsset(sourceID: sourceID, fileName: "second.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [first, second]
        )
        let model = LibraryWorkspaceModel(service: service)
        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAsset(first.assetID)
        await model.selectAsset(second.assetID, additive: true)

        await model.requestCreateAndAcceptTag(named: "  Print  ")

        XCTAssertEqual(service.createTagAndAcceptCallCount, 1)
        XCTAssertEqual(service.lastCreateTagAssetIDs, Set([first.assetID, second.assetID]))
        XCTAssertEqual(model.tags.map(\.displayName), ["Print"])
    }

    func testSingleSelectionNewTagRequestAppliesImmediately() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [asset]
        )
        let model = LibraryWorkspaceModel(service: service)
        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAsset(asset.assetID)

        await model.requestCreateAndAcceptTag(named: "  Print  ")

        XCTAssertEqual(service.createTagAndAcceptCallCount, 1)
        XCTAssertEqual(model.tags.map(\.displayName), ["Print"])
    }

    func testCreatingTagKeepsCommittedSelectionVisibleWhenInspectorRefreshFails() async throws {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [asset],
            inspectorDetailFails: true
        )
        let model = LibraryWorkspaceModel(service: service)
        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAsset(asset.assetID)

        await model.requestCreateAndAcceptTag(named: "Print")

        let createdTag = try XCTUnwrap(model.tags.first)
        XCTAssertEqual(service.decidedAssetIDs(tagID: createdTag.id), [asset.assetID])
        XCTAssertEqual(model.selectedAssetIDs, [asset.assetID])
        XCTAssertEqual(
            model.inspectorTags,
            [
                LibraryInspectorTagPresentation(
                    id: createdTag.id,
                    displayName: "Print",
                    decision: .accepted
                ),
            ]
        )
    }

    func testCreatingTagClassifiesPostCommitInspectorRefreshFailure() async throws {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [asset],
            inspectorDetailFails: true
        )
        let model = LibraryWorkspaceModel(service: service)
        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAsset(asset.assetID)

        await model.requestCreateAndAcceptTag(named: "Print")

        let notice = try XCTUnwrap(model.notice)
        XCTAssertEqual(
            LibraryWorkspaceView.noticeText(notice),
            "标签已保存，但当前选择刷新失败；请重新选择照片后继续。"
        )
        XCTAssertNotEqual(notice, .tagMutationFailed)
    }

    func testReselectingAssetRecoversCommittedTagAfterRefreshFailure() async throws {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [asset],
            inspectorDetailFailuresAfterTagCreation: 1
        )
        let model = LibraryWorkspaceModel(service: service)
        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAsset(asset.assetID)

        await model.requestCreateAndAcceptTag(named: "Print")
        XCTAssertEqual(model.notice, .tagSelectionRefreshFailed)

        await model.selectAsset(asset.assetID)

        XCTAssertNil(model.notice)
        let createdTag = try XCTUnwrap(model.tags.first)
        XCTAssertEqual(model.selectedAssetIDs, [asset.assetID])
        XCTAssertEqual(
            model.inspectorTags,
            [
                LibraryInspectorTagPresentation(
                    id: createdTag.id,
                    displayName: "Print",
                    decision: .accepted
                ),
            ]
        )
    }

    func testCreatingTagPersistenceFailurePublishesNoTagOrDecision() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [asset],
            tagMutationFails: true
        )
        let model = LibraryWorkspaceModel(service: service)
        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAsset(asset.assetID)

        await model.requestCreateAndAcceptTag(named: "Print")

        XCTAssertEqual(model.notice, .tagMutationFailed)
        XCTAssertTrue(model.tags.isEmpty)
        XCTAssertTrue(model.inspectorTags.isEmpty)
        XCTAssertFalse(model.canUndoTagMutation)
        XCTAssertEqual(model.selectedAssetIDs, [asset.assetID])
    }

    func testBulkTagDecisionRequestAppliesImmediatelyToAllSelectedAssets() async throws {
        let sourceID = UUID()
        let first = Self.makeAsset(sourceID: sourceID, fileName: "first.jpg")
        let second = Self.makeAsset(sourceID: sourceID, fileName: "second.jpg")
        let family = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [first, second],
            tags: [family]
        )
        let model = LibraryWorkspaceModel(service: service)
        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAsset(first.assetID)
        await model.selectAsset(second.assetID, additive: true)

        await model.requestTagDecision(tagID: family.id, action: .accept)

        XCTAssertEqual(service.mutateTagCallCount, 1)
        XCTAssertEqual(model.inspectorTags.first(where: { $0.id == family.id })?.decision, .accepted)
    }

    func testSuccessfulTagDecisionEnqueuesAutomaticPersonalRebuild() async throws {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "feedback.jpg")
        let family = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            tags: [family]
        )
        let review = FakePersonalizationReviewPort()
        let client = FakeLocalModelSuggestionClient(result: .success([]))
        let model = LibraryWorkspaceModel(
            service: service,
            review: review,
            localModelSuggestions: LocalModelSuggestionRuntime(
                client: client,
                catalogScopeID: "11111111-1111-4111-8111-111111111111"
            )
        )
        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAsset(asset.assetID)

        await model.applyTagDecision(tagID: family.id, action: .accept)

        XCTAssertEqual(review.personalModelRebuildEnqueueCallCount, 1)
        XCTAssertEqual(service.mutateTagCallCount, 1)
    }

    func testInstallPresetTagsAddsMissingCatalogEntriesAndReportsIdempotence() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID)
        let existing = TagListItem(id: UUID(), displayName: "人像", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [asset],
            tags: [existing]
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.installPresetTags()

        XCTAssertEqual(
            Set(model.tags.map(\.displayName)),
            Set(["人像", "风景", "美食", "动物", "植物", "建筑", "旅行", "截图", "文档"])
        )
        XCTAssertEqual(model.notice, .presetTagsInstalled(createdCount: 8))
        XCTAssertEqual(
            LibraryWorkspaceView.noticeText(.presetTagsInstalled(createdCount: 8)),
            "已添加 8 个常用标签；未给照片应用标签。"
        )

        await model.installPresetTags()

        XCTAssertEqual(model.tags.count, 9)
        XCTAssertEqual(model.notice, .presetTagsAlreadyAvailable)
    }

    func testRenameTagRefreshesSidebarAndInspectorPresentation() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID)
        let tag = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [asset],
            tags: [tag]
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAsset(asset.assetID)

        let succeeded = await model.renameTag(tag.id, to: "Loved")

        XCTAssertTrue(succeeded)
        XCTAssertEqual(model.tags.map(\.displayName), ["Loved"])
        XCTAssertEqual(model.inspectorTags.map(\.displayName), ["Loved"])
    }

    func testArchiveTagClearsItsFilterAndKeepsCatalogVisible() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID)
        let tag = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [asset],
            tags: [tag]
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAsset(asset.assetID)
        await model.showAcceptedTag(tag.id)
        await model.toggleExcludedContextualTagFeedTag(tag.id)
        XCTAssertEqual(model.excludedContextualTagFeedTagIDs, [tag.id])

        let succeeded = await model.archiveTag(tag.id)

        XCTAssertTrue(succeeded)
        XCTAssertTrue(model.tags.isEmpty)
        XCTAssertTrue(model.selectedTagFilterIDs.isEmpty)
        XCTAssertTrue(model.excludedContextualTagFeedTagIDs.isEmpty)
        XCTAssertTrue(service.lastFilter.tagDecisionFilters.isEmpty)
        XCTAssertEqual(model.items.map(\.assetID), [asset.assetID])
        XCTAssertTrue(model.inspectorTags.isEmpty)
    }

    func testRenameTagFailureKeepsExistingPresentationAndShowsNotice() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID)
        let tag = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [asset],
            tags: [tag],
            tagMutationFails: true
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAsset(asset.assetID)

        let succeeded = await model.renameTag(tag.id, to: "Loved")

        XCTAssertFalse(succeeded)
        XCTAssertEqual(model.tags.map(\.displayName), ["Family"])
        XCTAssertEqual(model.inspectorTags.map(\.displayName), ["Family"])
        XCTAssertEqual(model.notice, .tagMutationFailed)
    }

    func testTagMutationFailureIsVisibleAndDoesNotCreateUndoHistory() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID)
        let tag = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [asset],
            tags: [tag],
            tagMutationFails: true
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAsset(asset.assetID)
        await model.applyTagDecision(tagID: tag.id, action: .accept)

        XCTAssertEqual(model.notice, .tagMutationFailed)
        XCTAssertFalse(model.canUndoTagMutation)
        XCTAssertEqual(model.inspectorTags.first?.decision, .unknown)
    }

    func testSinglePhotoModeMovesPrimarySelectionAndReturnsToGrid() async {
        let sourceID = UUID()
        let first = Self.makeAsset(sourceID: sourceID, fileName: "first.jpg")
        let second = Self.makeAsset(sourceID: sourceID, fileName: "second.jpg")
        let third = Self.makeAsset(sourceID: sourceID, fileName: "third.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [first, second, third]
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAsset(second.assetID)

        model.toggleSinglePhotoView()
        XCTAssertTrue(model.isSinglePhotoPresented)
        XCTAssertEqual(model.primarySelectedAssetID, second.assetID)

        await model.movePrimarySelection(by: 1)
        XCTAssertTrue(model.isSinglePhotoPresented)
        XCTAssertEqual(model.selectedAssetIDs, [third.assetID])
        XCTAssertEqual(model.inspectorDetail?.assetID, third.assetID)

        await model.movePrimarySelection(by: -1)
        XCTAssertEqual(model.selectedAssetIDs, [second.assetID])
        XCTAssertEqual(model.inspectorDetail?.assetID, second.assetID)

        model.closeSinglePhotoView()
        XCTAssertFalse(model.isSinglePhotoPresented)
        XCTAssertEqual(model.selectedAssetIDs, [second.assetID])
    }

    func testOpeningSinglePhotoSelectsTheRequestedAssetAndRefreshesInspector() async {
        let sourceID = UUID()
        let first = Self.makeAsset(sourceID: sourceID, fileName: "first.jpg")
        let second = Self.makeAsset(sourceID: sourceID, fileName: "second.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [first, second]
        )
        let model = LibraryWorkspaceModel(service: service)
        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAsset(first.assetID)

        await model.openSinglePhotoView(assetID: second.assetID)

        XCTAssertTrue(model.isSinglePhotoPresented)
        XCTAssertEqual(model.selectedAssetIDs, [second.assetID])
        XCTAssertEqual(model.inspectorDetail?.assetID, second.assetID)
    }

    func testClosingViewerWhileInspectorIsLoadingKeepsItClosed() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "first.jpg")
        let next = Self.makeAsset(sourceID: sourceID, fileName: "next.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [asset, next]
        )
        let model = LibraryWorkspaceModel(service: service)
        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)

        await model.selectAsset(asset.assetID)
        XCTAssertEqual(model.inspectorDetail?.assetID, asset.assetID)
        service.blockNextInspectorReadUntilFailure()
        let opening = Task { await model.openSinglePhotoView(assetID: next.assetID) }
        for _ in 0 ..< 10_000 where !service.hasStartedBlockedInspectorDetailFetch {
            await Task.yield()
        }
        XCTAssertTrue(service.hasStartedBlockedInspectorDetailFetch)
        XCTAssertEqual(model.primarySelectedAssetID, next.assetID)
        XCTAssertNil(model.inspectorDetail)
        XCTAssertTrue(model.isSinglePhotoPresented)
        model.closeSinglePhotoView()

        await model.selectAsset(next.assetID)
        XCTAssertEqual(model.inspectorDetail?.assetID, next.assetID)
        service.releaseBlockedInspectorDetailFetch()
        await opening.value
        XCTAssertFalse(model.isSinglePhotoPresented)
        XCTAssertEqual(model.inspectorDetail?.assetID, next.assetID)
    }

    func testSinglePhotoNavigationDescribesCatalogPositionAndBoundaries() async {
        let sourceID = UUID()
        let first = Self.makeAsset(sourceID: sourceID, fileName: "first.jpg")
        let second = Self.makeAsset(sourceID: sourceID, fileName: "second.jpg")
        let third = Self.makeAsset(sourceID: sourceID, fileName: "third.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [first, second, third]
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.openSinglePhotoView(assetID: first.assetID)

        XCTAssertEqual(
            model.singlePhotoNavigation,
            LibrarySinglePhotoNavigationPresentation(
                fileName: "first.jpg",
                position: 1,
                loadedCount: 3,
                canMovePrevious: false,
                canMoveNext: true
            )
        )

        await model.moveSinglePhotoSelection(by: 1)

        XCTAssertEqual(
            model.singlePhotoNavigation,
            LibrarySinglePhotoNavigationPresentation(
                fileName: "second.jpg",
                position: 2,
                loadedCount: 3,
                canMovePrevious: true,
                canMoveNext: true
            )
        )
        XCTAssertEqual(model.inspectorDetail?.assetID, second.assetID)
    }

    func testSinglePhotoNavigationUsesReviewQueueAndLoadsItsNextPage() async {
        let sourceID = UUID()
        let tag = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let assets = (0 ..< 3).map {
            Self.makeAsset(sourceID: sourceID, fileName: "review-\($0).jpg")
        }
        let queueItems = assets.map {
            ReviewQueueItemProjection(
                assetID: $0.assetID,
                fileName: $0.fileName,
                availability: $0.availability,
                acceptedTagCount: 0,
                rejectedTagCount: 0
            )
        }
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: assets,
                tags: [tag]
            ),
            review: FakePersonalizationReviewPort(
                queueItems: queueItems,
                queuePageSize: 2
            )
        )

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.enterReviewQueue(tagID: tag.id, displayName: tag.displayName)
        await model.openSinglePhotoView(assetID: assets[1].assetID)

        XCTAssertEqual(
            model.singlePhotoNavigation,
            LibrarySinglePhotoNavigationPresentation(
                fileName: "review-1.jpg",
                position: 2,
                loadedCount: 2,
                canMovePrevious: true,
                canMoveNext: true
            )
        )

        await model.moveSinglePhotoSelection(by: 1)

        XCTAssertEqual(model.primarySelectedAssetID, assets[2].assetID)
        XCTAssertEqual(model.inspectorDetail?.assetID, assets[2].assetID)
        XCTAssertEqual(
            model.singlePhotoNavigation,
            LibrarySinglePhotoNavigationPresentation(
                fileName: "review-2.jpg",
                position: 3,
                loadedCount: 3,
                canMovePrevious: true,
                canMoveNext: false
            )
        )
    }

    func testGridNavigationMovesPrimarySelectionByRowsAndColumns() async {
        let sourceID = UUID()
        let assets = (0 ..< 8).map {
            Self.makeAsset(sourceID: sourceID, fileName: "photo-\($0).jpg")
        }
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: assets
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAsset(assets[4].assetID)

        await model.movePrimarySelection(in: .up, columnCount: 3)
        XCTAssertEqual(model.primarySelectedAssetID, assets[1].assetID)

        await model.movePrimarySelection(in: .down, columnCount: 3)
        XCTAssertEqual(model.primarySelectedAssetID, assets[4].assetID)

        await model.movePrimarySelection(in: .left, columnCount: 3)
        XCTAssertEqual(model.primarySelectedAssetID, assets[3].assetID)

        await model.movePrimarySelection(in: .right, columnCount: 3)
        XCTAssertEqual(model.primarySelectedAssetID, assets[4].assetID)
        XCTAssertEqual(model.selectedAssetIDs.count, 1)
    }

    func testGridArrowNavigationStartsAtFirstItemWhenNothingIsSelected() async {
        let sourceID = UUID()
        let first = Self.makeAsset(sourceID: sourceID, fileName: "first.jpg")
        let second = Self.makeAsset(sourceID: sourceID, fileName: "second.jpg")
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: [first, second]
            )
        )
        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        XCTAssertNil(model.primarySelectedAssetID)

        await model.movePrimarySelection(in: .down, columnCount: 3)

        XCTAssertEqual(model.primarySelectedAssetID, first.assetID)
        XCTAssertEqual(model.inspectorDetail?.assetID, first.assetID)
    }

    func testGridNavigationLoadsNextPageBeforeMovingDownPastLoadedItems() async {
        let sourceID = UUID()
        let assets = (0 ..< 6).map {
            Self.makeAsset(sourceID: sourceID, fileName: "photo-\($0).jpg")
        }
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: assets,
            assetPageSize: 4
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        XCTAssertEqual(model.items.map(\.assetID), Array(assets.prefix(4)).map(\.assetID))
        await model.selectAsset(assets[2].assetID)

        await model.movePrimarySelection(in: .down, columnCount: 3)

        XCTAssertEqual(model.primarySelectedAssetID, assets[5].assetID)
        XCTAssertEqual(model.items.map(\.assetID), assets.map(\.assetID))
    }

    func testPageNavigationMovesByVisiblePageAndClampsAtGridEdges() async {
        let sourceID = UUID()
        let assets = (0 ..< 10).map {
            Self.makeAsset(sourceID: sourceID, fileName: "photo-\($0).jpg")
        }
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: assets
            )
        )

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAsset(assets[1].assetID)

        await model.movePrimarySelection(byPage: .down, pageItemCount: 6)
        XCTAssertEqual(model.primarySelectedAssetID, assets[7].assetID)

        await model.movePrimarySelection(byPage: .down, pageItemCount: 6)
        XCTAssertEqual(model.primarySelectedAssetID, assets[9].assetID)

        await model.movePrimarySelection(byPage: .up, pageItemCount: 6)
        XCTAssertEqual(model.primarySelectedAssetID, assets[3].assetID)
    }

    func testPageItemCountUsesAdaptiveColumnWidthAndVisibleHeight() {
        XCTAssertEqual(
            LibraryGridLayout.pageItemCount(
                containerWidth: 430,
                containerHeight: 500,
                density: .standard
            ),
            4
        )
        XCTAssertEqual(
            LibraryGridLayout.pageItemCount(
                containerWidth: 100,
                containerHeight: 100,
                density: .large
            ),
            1
        )
    }

    func testHoverDetailSummarizesIdentitySourceDimensionsSizeAndDates() {
        let item = AssetGridItemProjection(
            assetID: UUID(),
            sourceID: UUID(),
            sourceDisplayName: "家庭相册",
            sourceState: .active,
            relativePath: "2026/海边.jpg",
            fileName: "海边.jpg",
            mediaType: "public.jpeg",
            mediaCreatedAtMs: 1_752_854_400_000,
            mediaModifiedAtMs: 1_752_940_800_000,
            fileModifiedAtMs: 1_753_027_200_000,
            width: 4_032,
            height: 3_024,
            availability: .available,
            contentRevision: 1,
            acceptedTagCount: 2,
            rejectedTagCount: 1
        )

        let text = LibraryAssetDetailText.hoverText(item)

        XCTAssertTrue(text.contains("海边.jpg"))
        XCTAssertTrue(text.contains("家庭相册"))
        XCTAssertTrue(text.contains("4,032 × 3,024"))
        XCTAssertTrue(text.contains("已确认 2 · 已拒绝 1"), text)
        XCTAssertTrue(text.contains("媒体内嵌时间"), text)
        XCTAssertTrue(text.contains("文件修改时间"), text)
        XCTAssertTrue(text.contains("状态：可用"))
    }

    func testReviewHoverDetailKeepsRawSuggestionScoreOutOfUI() {
        let item = ReviewQueueItemProjection(
            assetID: UUID(),
            fileName: "待审核.jpg",
            availability: .available,
            acceptedTagCount: 1,
            rejectedTagCount: 2,
            suggestionOrigin: .standardModel,
            score: 0.987_654
        )

        let text = LibraryAssetDetailText.reviewHoverText(item)

        XCTAssertTrue(text.contains("待审核.jpg"))
        XCTAssertTrue(text.contains("建议来源：标准模型"))
        XCTAssertTrue(text.contains("已确认 1 · 已拒绝 2"))
        XCTAssertFalse(text.contains("0.98"))
        XCTAssertFalse(text.contains("分数"))
    }

    func testSemanticTagGroupingUsesStableMeaningOrderAndSortsWithinGroup() {
        let tags = [
            TagListItem(id: UUID(), displayName: "文档", state: .active),
            TagListItem(id: UUID(), displayName: "宠物", state: .active),
            TagListItem(id: UUID(), displayName: "人像", state: .active),
            TagListItem(id: UUID(), displayName: "生日", state: .active),
            TagListItem(id: UUID(), displayName: "建筑", state: .active),
            TagListItem(id: UUID(), displayName: "美食", state: .active),
            TagListItem(id: UUID(), displayName: "自定义", state: .active),
            TagListItem(id: UUID(), displayName: "风景", state: .active),
        ]

        let groups = LibraryTagSemanticGroup.group(tags)

        XCTAssertEqual(
            groups.map(\.group),
            [.people, .placesAndScenes, .activities, .food, .nature, .documents, .other]
        )
        XCTAssertEqual(groups[1].tags.map(\.displayName), ["风景", "建筑"])
        XCTAssertEqual(groups[6].tags.map(\.displayName), ["自定义"])
    }

    func testPersistedTagGroupSectionsKeepMembershipAndIncludeEmptyGroups() {
        let foodTag = TagListItem(
            id: UUID(),
            displayName: "板栗",
            state: .active,
            groupID: TagGroupSeed.food.id
        )
        let sections = LibraryTagGroupSection.build(
            groups: TagGroupSeed.allCases.map {
                TagGroupListItem(
                    id: $0.id,
                    displayName: $0.displayName,
                    sortOrder: $0.sortOrder,
                    isSystem: true
                )
            },
            tags: [foodTag]
        )
        XCTAssertEqual(sections.count, TagGroupSeed.allCases.count)
        XCTAssertEqual(
            sections.first(where: { $0.group.id == TagGroupSeed.food.id })?.tags.map(\.id),
            [foodTag.id]
        )
        XCTAssertTrue(
            sections.first(where: { $0.group.id == TagGroupSeed.people.id })?.tags.isEmpty == true
        )
    }

    func testReviewSuggestionGroupsReuseSidebarGroupAndTagOrder() {
        let peopleGroup = TagGroupListItem(
            id: TagGroupSeed.people.id,
            displayName: TagGroupSeed.people.displayName,
            sortOrder: TagGroupSeed.people.sortOrder,
            isSystem: true
        )
        let placesGroup = TagGroupListItem(
            id: TagGroupSeed.placesAndScenes.id,
            displayName: TagGroupSeed.placesAndScenes.displayName,
            sortOrder: TagGroupSeed.placesAndScenes.sortOrder,
            isSystem: true
        )
        let family = TagListItem(
            id: UUID(),
            displayName: "家人",
            state: .active,
            groupID: peopleGroup.id
        )
        let friend = TagListItem(
            id: UUID(),
            displayName: "朋友",
            state: .active,
            groupID: peopleGroup.id
        )
        let park = TagListItem(
            id: UUID(),
            displayName: "公园",
            state: .active,
            groupID: placesGroup.id
        )
        let sidebarSections = [
            LibraryTagGroupSection(group: peopleGroup, tags: [friend, family]),
            LibraryTagGroupSection(group: placesGroup, tags: [park]),
        ]

        func overview(_ tag: TagListItem, pending: Int) -> SuggestionTagOverview {
            SuggestionTagOverview(
                id: tag.id,
                displayName: tag.displayName,
                acceptedSampleCount: 4,
                rejectedSampleCount: 4,
                pendingSuggestionCount: pending,
                taskStatus: .completed,
                checkedCount: 10,
                totalCount: 10,
                skippedCount: 0,
                missingPositiveCount: 0,
                missingNegativeCount: 0,
                canGenerate: true,
                canUpdate: true,
                canGeneratePersonalModel: true,
                canReview: pending > 0,
                canPause: false,
                canResume: false,
                canCancel: false,
                activeJobID: nil
            )
        }

        let grouped = ReviewSuggestionGroupSection.build(
            tagSections: sidebarSections,
            overviews: [
                overview(park, pending: 80),
                overview(family, pending: 50),
                overview(friend, pending: 1),
            ]
        )

        XCTAssertEqual(grouped.map(\.id), [peopleGroup.id, placesGroup.id])
        XCTAssertEqual(grouped[0].overviews.map(\.id), [friend.id, family.id])
        XCTAssertEqual(grouped[1].overviews.map(\.id), [park.id])
    }

    @MainActor
    func testTagGroupCollapsePreferencesPersistToggleState() {
        let suiteName = "ImageAllTests.TagGroupCollapse.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let preferences = LibraryTagGroupCollapsePreferences(defaults: defaults)
        let groupID = TagGroupSeed.food.id
        XCTAssertFalse(preferences.isCollapsed(groupID))
        preferences.toggle(groupID)
        XCTAssertTrue(preferences.isCollapsed(groupID))
        let reopened = LibraryTagGroupCollapsePreferences(defaults: defaults)
        XCTAssertTrue(reopened.isCollapsed(groupID))
    }

    @MainActor
    func testContextualTagFeedScopeGroupExpansionIsIndependentFromPhotoTagGroups() {
        let suiteName = "ImageAllTests.ContextualTagFeedScopeGroupExpansion.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let groupID = TagGroupSeed.people.id
        let photoTagPreferences = LibraryTagGroupCollapsePreferences(
            defaults: defaults,
            key: "photo-tags"
        )
        let scopePreferences = ContextualTagFeedScopeGroupExpansionPreferences(
            defaults: defaults,
            key: "feed-scope"
        )

        photoTagPreferences.setCollapsed(groupID, collapsed: true)
        XCTAssertFalse(scopePreferences.isExpanded(groupID))

        scopePreferences.toggle(groupID)

        XCTAssertTrue(scopePreferences.isExpanded(groupID))
        XCTAssertTrue(photoTagPreferences.isCollapsed(groupID))
        let reopenedScopePreferences = ContextualTagFeedScopeGroupExpansionPreferences(
            defaults: defaults,
            key: "feed-scope"
        )
        XCTAssertTrue(reopenedScopePreferences.isExpanded(groupID))
    }

    @MainActor
    func testMoveTagUpdatesPersistedGroupMembership() async {
        let source = LibrarySourceSummary(id: UUID(), displayName: "图库", state: .active)
        let tag = TagListItem(
            id: UUID(),
            displayName: "食物",
            state: .active,
            groupID: TagGroupSeed.food.id
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: source,
            reconciledItems: [],
            tags: [tag],
            startsConnected: true
        )
        let model = LibraryWorkspaceModel(service: service)
        await model.start()
        XCTAssertEqual(model.tags.first?.groupID, TagGroupSeed.food.id)

        let moved = await model.moveTag(tag.id, toGroupID: TagGroupSeed.other.id)
        XCTAssertTrue(moved)
        XCTAssertEqual(model.tags.first?.groupID, TagGroupSeed.other.id)
    }

    @MainActor
    func testAcceptAndEnqueueMoveTagAppliesOptimisticMembership() async {
        let source = LibrarySourceSummary(id: UUID(), displayName: "图库", state: .active)
        let tag = TagListItem(
            id: UUID(),
            displayName: "食物",
            state: .active,
            groupID: TagGroupSeed.food.id
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: source,
            reconciledItems: [],
            tags: [tag],
            startsConnected: true
        )
        let model = LibraryWorkspaceModel(service: service)
        await model.start()

        XCTAssertTrue(model.acceptAndEnqueueMoveTag(tag.id, toGroupID: TagGroupSeed.other.id))
        XCTAssertEqual(model.tags.first?.groupID, TagGroupSeed.other.id)

        // Allow the enqueued persistence task to settle.
        await Task.yield()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(model.tags.first?.groupID, TagGroupSeed.other.id)
        XCTAssertNil(model.notice)
    }

    @MainActor
    func testCreateRenameDeleteCustomTagGroupRoundTrip() async {
        let source = LibrarySourceSummary(id: UUID(), displayName: "图库", state: .active)
        let tag = TagListItem(
            id: UUID(),
            displayName: "自定义",
            state: .active,
            groupID: TagGroupSeed.other.id
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: source,
            reconciledItems: [],
            tags: [tag],
            startsConnected: true
        )
        let model = LibraryWorkspaceModel(service: service)
        await model.start()

        let created = await model.createTagGroup(named: "旅行专题")
        XCTAssertTrue(created)
        guard let customID = model.tagGroups.first(where: { $0.displayName == "旅行专题" })?.id else {
            return XCTFail("expected custom tag group")
        }
        let renamed = await model.renameTagGroup(customID, to: "行程专题")
        XCTAssertTrue(renamed)
        XCTAssertEqual(
            model.tagGroups.first(where: { $0.id == customID })?.displayName,
            "行程专题"
        )
        let moved = await model.moveTag(tag.id, toGroupID: customID)
        XCTAssertTrue(moved)
        let deleted = await model.deleteTagGroup(customID)
        XCTAssertTrue(deleted)
        XCTAssertNil(model.tagGroups.first(where: { $0.id == customID }))
        XCTAssertEqual(model.tags.first?.groupID, TagGroupSeed.other.id)

        let renameSystem = await model.renameTagGroup(TagGroupSeed.food.id, to: "餐饮记忆")
        XCTAssertTrue(renameSystem)
        XCTAssertEqual(
            model.tagGroups.first(where: { $0.id == TagGroupSeed.food.id })?.displayName,
            "餐饮记忆"
        )
        XCTAssertNil(model.notice)
    }

    @MainActor
    func testMoveTagGroupPersistsSharedGroupOrder() async {
        let source = LibrarySourceSummary(id: UUID(), displayName: "图库", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: source,
            reconciledItems: [],
            startsConnected: true
        )
        let model = LibraryWorkspaceModel(service: service)
        await model.start()

        let originalIDs = model.tagGroups.map(\.id)
        XCTAssertGreaterThanOrEqual(originalIDs.count, 3)
        let movedID = originalIDs[2]

        let moved = await model.moveTagGroup(movedID, by: -1)
        XCTAssertTrue(moved)

        var expectedIDs = originalIDs
        expectedIDs.swapAt(1, 2)
        XCTAssertEqual(model.tagGroups.map(\.id), expectedIDs)
        XCTAssertEqual(model.tagGroups.map(\.sortOrder), Array(expectedIDs.indices))
        XCTAssertEqual(try? service.listTagGroups().map(\.id), expectedIDs)
    }

    @MainActor
    func testMoveTagGroupRestoresPreviousOrderWhenPersistenceFails() async {
        let source = LibrarySourceSummary(id: UUID(), displayName: "图库", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: source,
            reconciledItems: [],
            tagMutationFails: true,
            startsConnected: true
        )
        let model = LibraryWorkspaceModel(service: service)
        await model.start()

        let original = model.tagGroups
        let moved = await model.moveTagGroup(original[1].id, by: -1)

        XCTAssertFalse(moved)
        XCTAssertEqual(model.tagGroups, original)
        XCTAssertEqual(model.notice, .tagMutationFailed)
    }

    func testSourceOrderPreferencesPersistManualDragOrderAndAppendNewSources() {
        let suiteName = "ImageAllTests.SourceOrder.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let first = LibrarySourceSummary(id: UUID(), displayName: "一", state: .active)
        let second = LibrarySourceSummary(id: UUID(), displayName: "二", state: .active)
        let third = LibrarySourceSummary(id: UUID(), displayName: "三", state: .active)
        let later = LibrarySourceSummary(id: UUID(), displayName: "四", state: .active)

        let preferences = LibrarySourceOrderPreferences(defaults: defaults)
        preferences.move(sourceID: third.id, before: first.id, in: [first, second, third])

        let reopened = LibrarySourceOrderPreferences(defaults: defaults)
        XCTAssertEqual(
            reopened.ordered([first, second, third, later]).map(\.id),
            [third.id, first.id, second.id, later.id]
        )
    }

    func testSourceOrderPreferencesMoveListOffsetsToTail() {
        let suiteName = "ImageAllTests.SourceDropTail.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let first = LibrarySourceSummary(id: UUID(), displayName: "一", state: .active)
        let second = LibrarySourceSummary(id: UUID(), displayName: "二", state: .active)
        let third = LibrarySourceSummary(id: UUID(), displayName: "三", state: .active)
        let preferences = LibrarySourceOrderPreferences(defaults: defaults)

        preferences.move(
            fromOffsets: IndexSet(integer: 0),
            toOffset: 3,
            in: [first, second, third]
        )

        XCTAssertEqual(preferences.ordered([first, second, third]).map(\.id), [second.id, third.id, first.id])
    }

    func testSourceOrderPreferencesMoveListOffsetsToHead() {
        let suiteName = "ImageAllTests.SourceMoveOffsets.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let first = LibrarySourceSummary(id: UUID(), displayName: "一", state: .active)
        let second = LibrarySourceSummary(id: UUID(), displayName: "二", state: .active)
        let third = LibrarySourceSummary(id: UUID(), displayName: "三", state: .active)
        let preferences = LibrarySourceOrderPreferences(defaults: defaults)

        preferences.move(
            fromOffsets: IndexSet(integer: 2),
            toOffset: 0,
            in: [first, second, third]
        )

        XCTAssertEqual(preferences.ordered([first, second, third]).map(\.id), [third.id, first.id, second.id])
    }

    func testTagOrderPreferencesPersistManualDragOrderAndAppendNewTags() {
        let suiteName = "ImageAllTests.TagOrder.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let groupID = TagGroupSeed.food.id
        let first = TagListItem(id: UUID(), displayName: "A", state: .active, groupID: groupID)
        let second = TagListItem(id: UUID(), displayName: "B", state: .active, groupID: groupID)
        let third = TagListItem(id: UUID(), displayName: "C", state: .active, groupID: groupID)
        let later = TagListItem(id: UUID(), displayName: "D", state: .active, groupID: groupID)

        let preferences = LibraryTagOrderPreferences(defaults: defaults)
        preferences.move(
            fromOffsets: IndexSet(integer: 2),
            toOffset: 0,
            tags: [first, second, third],
            in: groupID
        )

        let reopened = LibraryTagOrderPreferences(defaults: defaults)
        XCTAssertEqual(
            reopened.ordered([first, second, third, later], in: groupID).map(\.id),
            [third.id, first.id, second.id, later.id]
        )
    }

    func testTagOrderPreferencesMoveListOffsetsToTail() {
        let suiteName = "ImageAllTests.TagOrderTail.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let groupID = TagGroupSeed.placesAndScenes.id
        let first = TagListItem(id: UUID(), displayName: "A", state: .active, groupID: groupID)
        let second = TagListItem(id: UUID(), displayName: "B", state: .active, groupID: groupID)
        let third = TagListItem(id: UUID(), displayName: "C", state: .active, groupID: groupID)
        let preferences = LibraryTagOrderPreferences(defaults: defaults)

        preferences.move(
            fromOffsets: IndexSet(integer: 0),
            toOffset: 3,
            tags: [first, second, third],
            in: groupID
        )

        XCTAssertEqual(
            preferences.ordered([first, second, third], in: groupID).map(\.id),
            [second.id, third.id, first.id]
        )
    }

    func testTagReorderLayoutResolvesWrappedFlowInsertion() {
        let firstID = UUID()
        let secondID = UUID()
        let thirdID = UUID()
        let fourthID = UUID()
        let tagIDs = [firstID, secondID, thirdID, fourthID]
        let frames: [UUID: CGRect] = [
            firstID: CGRect(x: 0, y: 0, width: 80, height: 28),
            secondID: CGRect(x: 86, y: 0, width: 80, height: 28),
            thirdID: CGRect(x: 0, y: 34, width: 80, height: 28),
            fourthID: CGRect(x: 86, y: 34, width: 80, height: 28),
        ]

        XCTAssertEqual(
            LibraryTagReorderLayout.destinationOffset(
                pointer: CGPoint(x: -10, y: 14),
                tagIDs: tagIDs,
                frames: frames
            ),
            0
        )
        XCTAssertEqual(
            LibraryTagReorderLayout.destinationOffset(
                pointer: CGPoint(x: 83, y: 14),
                tagIDs: tagIDs,
                frames: frames
            ),
            1
        )
        XCTAssertEqual(
            LibraryTagReorderLayout.destinationOffset(
                pointer: CGPoint(x: 10, y: 40),
                tagIDs: tagIDs,
                frames: frames
            ),
            2
        )
        XCTAssertEqual(
            LibraryTagReorderLayout.destinationOffset(
                pointer: CGPoint(x: 170, y: 48),
                tagIDs: tagIDs,
                frames: frames
            ),
            4
        )
    }

    func testTagReorderLayoutResolvesMoveFromGestureEndLocation() {
        let firstID = UUID()
        let secondID = UUID()
        let thirdID = UUID()
        let fourthID = UUID()
        let tagIDs = [firstID, secondID, thirdID, fourthID]
        let frames: [UUID: CGRect] = [
            firstID: CGRect(x: 0, y: 0, width: 80, height: 28),
            secondID: CGRect(x: 86, y: 0, width: 80, height: 28),
            thirdID: CGRect(x: 0, y: 34, width: 80, height: 28),
            fourthID: CGRect(x: 86, y: 34, width: 80, height: 28),
        ]

        XCTAssertEqual(
            LibraryTagReorderLayout.moveRequest(
                tagID: fourthID,
                pointer: CGPoint(x: 83, y: 14),
                tagIDs: tagIDs,
                frames: frames
            )?.destinationOffset,
            1
        )
        XCTAssertEqual(
            LibraryTagReorderLayout.moveRequest(
                tagID: firstID,
                pointer: CGPoint(x: 10, y: 40),
                tagIDs: tagIDs,
                frames: frames
            )?.destinationOffset,
            2
        )
        XCTAssertNil(
            LibraryTagReorderLayout.moveRequest(
                tagID: secondID,
                pointer: CGPoint(x: 120, y: 14),
                tagIDs: tagIDs,
                frames: frames
            )
        )
    }

    func testSourceReorderLayoutResolvesHeadGapsAndTailFromRowMidpoints() {
        let rowFrames = [
            CGRect(x: 0, y: 0, width: 180, height: 40),
            CGRect(x: 0, y: 48, width: 180, height: 40),
            CGRect(x: 0, y: 96, width: 180, height: 40),
        ]

        XCTAssertEqual(LibrarySourceReorderLayout.destinationOffset(pointerY: 8, rowFrames: rowFrames), 0)
        XCTAssertEqual(LibrarySourceReorderLayout.destinationOffset(pointerY: 44, rowFrames: rowFrames), 1)
        XCTAssertEqual(LibrarySourceReorderLayout.destinationOffset(pointerY: 92, rowFrames: rowFrames), 2)
        XCTAssertEqual(LibrarySourceReorderLayout.destinationOffset(pointerY: 148, rowFrames: rowFrames), 3)
        XCTAssertEqual(
            LibrarySourceReorderLayout.destinationOffset(
                pointerY: 92,
                rowFrames: [rowFrames[2], rowFrames[0], rowFrames[1]]
            ),
            2
        )
    }

    func testSourceReorderLayoutResolvesMoveFromGestureEndLocation() {
        let firstID = UUID()
        let secondID = UUID()
        let thirdID = UUID()
        let rowFrames = [
            CGRect(x: 0, y: 227, width: 180, height: 40),
            CGRect(x: 0, y: 275, width: 180, height: 40),
            CGRect(x: 0, y: 323, width: 180, height: 40),
        ]

        XCTAssertEqual(
            LibrarySourceReorderLayout.moveRequest(
                sourceID: firstID,
                localPointerY: 93,
                sourceIDs: [firstID, secondID, thirdID],
                rowFrames: rowFrames
            ),
            LibrarySourceReorderMove(sourceOffset: 0, destinationOffset: 2)
        )
    }

    func testOpeningSelectedOriginalUsesInjectedPreviewOpener() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "original.jpg")
        let opener = FakeLibraryOriginalAssetOpener()
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: [asset]
            ),
            originalAssetOpener: opener
        )
        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAsset(asset.assetID)

        await model.openSelectedOriginal()

        XCTAssertEqual(opener.openedAssetIDs, [asset.assetID])
        XCTAssertFalse(model.isOpeningOriginal)
        XCTAssertNil(model.notice)
    }

    func testAdaptiveGridColumnCountTracksAvailableWidthAndDensity() {
        XCTAssertEqual(
            LibraryGridLayout.columnCount(containerWidth: 900, density: .standard),
            6
        )
        XCTAssertEqual(
            LibraryGridLayout.columnCount(containerWidth: 430, density: .standard),
            2
        )
        XCTAssertEqual(
            LibraryGridLayout.columnCount(containerWidth: 100, density: .large),
            1
        )
        XCTAssertGreaterThan(
            LibraryGridLayout.columnCount(containerWidth: 900, density: .micro),
            LibraryGridLayout.columnCount(containerWidth: 900, density: .giant)
        )
    }

    func testLibraryGridDensityProvidesNineMonotonicTiersAnchoredToExistingSizes() {
        XCTAssertEqual(LibraryGridDensity.allCases.count, 9)
        XCTAssertEqual(LibraryGridDensity.default, .standard)

        let lowers = LibraryGridDensity.allCases.map(\.cellWidthRange.lowerBound)
        let uppers = LibraryGridDensity.allCases.map(\.cellWidthRange.upperBound)
        zip(lowers, lowers.dropFirst()).forEach { previous, next in
            XCTAssertLessThan(previous, next)
        }
        zip(uppers, uppers.dropFirst()).forEach { previous, next in
            XCTAssertLessThan(previous, next)
        }

        XCTAssertEqual(LibraryGridDensity.compact.cellWidthRange, 96 ... 160)
        XCTAssertEqual(LibraryGridDensity.standard.cellWidthRange, 132 ... 220)
        XCTAssertEqual(LibraryGridDensity.large.cellWidthRange, 180 ... 300)
        XCTAssertEqual(LibraryGridDensity.micro.cellWidthRange, 51 ... 84)
        XCTAssertEqual(LibraryGridDensity.fine.cellWidthRange, 70 ... 116)
        XCTAssertEqual(LibraryGridDensity.extraLarge.cellWidthRange, 245 ... 409)
        XCTAssertEqual(LibraryGridDensity.giant.cellWidthRange, 620 ... 1038)
    }

    func testThumbnailAspectModeDefaultsToSquareAndUsesOriginalDimensionsWhenSelected() {
        XCTAssertEqual(LibraryThumbnailAspectMode.default, .square)
        XCTAssertEqual(
            LibraryThumbnailAspectMode.square.frameAspectRatio(
                pixelWidth: 4_032,
                pixelHeight: 3_024
            ),
            1
        )
        XCTAssertEqual(
            LibraryThumbnailAspectMode.original.frameAspectRatio(
                pixelWidth: 4_032,
                pixelHeight: 3_024
            ),
            4.0 / 3.0,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            LibraryThumbnailAspectMode.original.frameAspectRatio(
                imageSize: CGSize(width: 1_920, height: 1_080),
                pixelWidth: 4_032,
                pixelHeight: 3_024
            ),
            16.0 / 9.0,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            LibraryThumbnailAspectMode.original.frameAspectRatio(
                pixelWidth: 0,
                pixelHeight: nil
            ),
            1
        )
        XCTAssertEqual(LibraryThumbnailAspectMode.square.toggled, .original)
        XCTAssertEqual(LibraryThumbnailAspectMode.original.toggled, .square)
    }

    func testOriginalThumbnailAspectModeFallsBackToSquareWithoutManualPrewarm() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "landscape.jpg")
        let squareGridData = Data("square-grid".utf8)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                kind: .folder,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            initialItems: [asset],
            startsConnected: true,
            previewData: Data("must-not-load-preview".utf8),
            thumbnailData: squareGridData
        )
        let model = LibraryWorkspaceModel(service: service)
        await model.start()

        let squareResult = await model.loadThumbnailResultWithRetry(
            assetID: asset.assetID,
            aspectMode: .square
        )
        let originalResult = await model.loadThumbnailResultWithRetry(
            assetID: asset.assetID,
            aspectMode: .original
        )

        XCTAssertEqual(squareResult, .loaded(squareGridData))
        XCTAssertEqual(originalResult, .loaded(squareGridData))
        XCTAssertEqual(service.thumbnailLoadCallCount, 1)
        XCTAssertEqual(service.previewLoadCallCount, 0)
    }

    func testGridLayoutReservesScrollerGutterAndKeepsFixedColumnsStable() {
        let containerWidth: CGFloat = 856
        let density = LibraryGridDensity.standard
        let layoutWidth = LibraryGridLayout.layoutWidth(containerWidth: containerWidth)
        XCTAssertEqual(
            layoutWidth,
            containerWidth - LibraryGridLayout.verticalScrollerReservedWidth
        )

        let columns = LibraryGridLayout.columnCount(
            containerWidth: containerWidth,
            density: density
        )
        let cellWidth = LibraryGridLayout.cellWidth(
            containerWidth: containerWidth,
            density: density
        )
        let items = LibraryGridLayout.gridItems(
            containerWidth: containerWidth,
            density: density
        )
        XCTAssertEqual(items.count, columns)
        XCTAssertGreaterThan(columns, 1)
        XCTAssertEqual(
            cellWidth * CGFloat(columns) + LibraryGridLayout.spacing * CGFloat(columns - 1)
                + LibraryGridLayout.horizontalPadding * 2,
            layoutWidth,
            accuracy: 0.001
        )

        // A typical legacy scroller width used to be fed back into adaptive column
        // math and flip the grid between N and N-1 columns. Layout derived from the
        // outer container must stay put across that delta.
        let scrollerDelta = LibraryGridLayout.verticalScrollerReservedWidth
        let naiveShrunkAvailable =
            containerWidth - scrollerDelta - LibraryGridLayout.horizontalPadding * 2
        let naiveFullAvailable =
            containerWidth - LibraryGridLayout.horizontalPadding * 2
        let minimumWidth = density.cellWidthRange.lowerBound
        let naiveFullColumns = max(
            Int(
                (naiveFullAvailable + LibraryGridLayout.spacing)
                    / (minimumWidth + LibraryGridLayout.spacing)
            ),
            1
        )
        let naiveShrunkColumns = max(
            Int(
                (naiveShrunkAvailable + LibraryGridLayout.spacing)
                    / (minimumWidth + LibraryGridLayout.spacing)
            ),
            1
        )
        XCTAssertNotEqual(
            naiveFullColumns,
            naiveShrunkColumns,
            "Fixture width must sit on a scroller-sensitive column boundary"
        )
        XCTAssertEqual(
            LibraryGridLayout.columnCount(containerWidth: containerWidth, density: density),
            columns
        )
        XCTAssertEqual(
            LibraryGridLayout.cellWidth(containerWidth: containerWidth, density: density),
            cellWidth,
            accuracy: 0.001
        )
    }

    func testNarrowingWorkspaceCollapsesInspectorBeforeSidebar() {
        var layout = LibraryWorkspaceLayoutState()

        layout.updateWindowWidth(1_100)
        layout.updateWindowWidth(760)

        XCTAssertTrue(layout.isSidebarPresented)
        XCTAssertFalse(layout.isInspectorPresented)
    }

    func testEnteringLibrarySlimmingStartsWithInspectorHiddenButKeepsManualToggle() {
        var layout = LibraryWorkspaceLayoutState()

        layout.prepareForLibrarySlimming()

        XCTAssertTrue(layout.isSidebarPresented)
        XCTAssertFalse(layout.isInspectorPresented)

        layout.toggleInspector()
        XCTAssertTrue(layout.isInspectorPresented)
    }

    func testEnteringContextualTagFeedShowsScopeInspectorAndKeepsManualToggle() {
        var layout = LibraryWorkspaceLayoutState()
        layout.setInspectorPresented(false)

        layout.prepareForContextualTagFeed()

        XCTAssertTrue(layout.isInspectorPresented)
        layout.toggleInspector()
        XCTAssertFalse(layout.isInspectorPresented)
    }

    func testReviewOverviewHidesIdleInspectorAndQueueRestoresItTemporarily() {
        var layout = LibraryWorkspaceLayoutState()

        layout.prepareForReviewOverview()
        XCTAssertFalse(layout.isInspectorPresented)

        layout.prepareForReviewQueue()
        XCTAssertTrue(layout.isInspectorPresented)

        layout.prepareForReviewOverview()
        XCTAssertFalse(layout.isInspectorPresented)

        layout.finishReviewWorkspace()
        XCTAssertTrue(layout.isInspectorPresented)

        layout.setInspectorPresented(false)
        layout.prepareForReviewOverview()
        layout.prepareForReviewQueue()
        layout.finishReviewWorkspace()
        XCTAssertFalse(layout.isInspectorPresented)
    }

    func testLibrarySlimmingNavigatorUsesACompactBoundedWidth() {
        XCTAssertEqual(
            LibrarySlimmingWorkspaceLayout.navigatorWidth(availableWidth: 0),
            0
        )
        XCTAssertEqual(
            LibrarySlimmingWorkspaceLayout.navigatorWidth(availableWidth: 400),
            168,
            accuracy: 0.001
        )
        XCTAssertEqual(
            LibrarySlimmingWorkspaceLayout.navigatorWidth(availableWidth: 1_000),
            220,
            accuracy: 0.001
        )
        XCTAssertEqual(
            LibrarySlimmingWorkspaceLayout.navigatorWidth(availableWidth: 1_600),
            244,
            accuracy: 0.001
        )
    }

    func testWorkspacePanelsToggleIndependentlyAndManualInspectorRestorePersistsWhileNarrow() {
        var layout = LibraryWorkspaceLayoutState()
        layout.updateWindowWidth(760)

        layout.toggleInspector()
        layout.toggleSidebar()
        layout.updateWindowWidth(740)

        XCTAssertFalse(layout.isSidebarPresented)
        XCTAssertTrue(layout.isInspectorPresented)
    }

    func testCommandPalettePanelActionsDescribeCurrentVisibility() {
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: UUID(),
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: []
            )
        )
        var layout = LibraryWorkspaceLayoutState()

        var commands = model.workspaceCommands(matching: "", layout: layout)
        XCTAssertEqual(commands.first(where: { $0.command == .toggleSidebar })?.title, "隐藏侧栏")
        XCTAssertEqual(commands.first(where: { $0.command == .toggleInspector })?.title, "隐藏检查器")

        layout.toggleSidebar()
        layout.toggleInspector()
        commands = model.workspaceCommands(matching: "", layout: layout)
        XCTAssertEqual(commands.first(where: { $0.command == .toggleSidebar })?.title, "显示侧栏")
        XCTAssertEqual(commands.first(where: { $0.command == .toggleInspector })?.title, "显示检查器")
    }

    func testCommandPaletteListsOnlyImplementedCoreAndLibraryActions() async {
        let sourceID = UUID()
        let tag = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [],
            tags: [tag],
            startsConnected: true
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await waitForCatalogScanToFinish(model)

        let commands = model.workspaceCommands(matching: "")

        XCTAssertEqual(
            Set(commands.map(\.command)),
            [
                .showAllPhotos,
                .showReviewSuggestions,
                .showActivity,
                .toggleSidebar,
                .toggleInspector,
                .showSource(sourceID),
                .showTag(tag.id),
                .acceptTag(tag.id),
                .rejectTag(tag.id),
                .clearTagDecision(tag.id),
                .createTag,
                .connectFolder,
                .rescanCurrentSource,
                .toggleSinglePhoto,
                .showKeyboardShortcuts,
            ]
        )
        XCTAssertEqual(commands.first(where: { $0.command == .showSource(sourceID) })?.title, "前往来源：Fixture")
        XCTAssertEqual(commands.first(where: { $0.command == .showTag(tag.id) })?.title, "筛选标签：Family")
    }

    func testCommandPaletteSearchMatchesDynamicCommandTitles() async {
        let sourceID = UUID()
        let family = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let travel = TagListItem(id: UUID(), displayName: "Travel", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [],
            tags: [family, travel],
            startsConnected: true
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await waitForCatalogScanToFinish(model)

        XCTAssertEqual(
            Set(model.workspaceCommands(matching: "family").map(\.command)),
            [
                .showTag(family.id),
                .acceptTag(family.id),
                .rejectTag(family.id),
                .clearTagDecision(family.id),
            ]
        )
    }

    func testCommandPaletteDisablesSelectionActionsUntilOnePhotoIsSelected() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID)
        let tag = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            tags: [tag],
            startsConnected: true
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await waitForCatalogScanToFinish(model)

        let initialCommands = model.workspaceCommands(matching: "")
        XCTAssertFalse(initialCommands.first(where: { $0.command == .acceptTag(tag.id) })?.isEnabled ?? true)
        XCTAssertFalse(initialCommands.first(where: { $0.command == .createTag })?.isEnabled ?? true)
        XCTAssertFalse(initialCommands.first(where: { $0.command == .toggleSinglePhoto })?.isEnabled ?? true)
        XCTAssertTrue(initialCommands.first(where: { $0.command == .rescanCurrentSource })?.isEnabled ?? false)

        await model.selectAsset(asset.assetID)

        let selectedCommands = model.workspaceCommands(matching: "")
        XCTAssertTrue(selectedCommands.first(where: { $0.command == .acceptTag(tag.id) })?.isEnabled ?? false)
        XCTAssertTrue(selectedCommands.first(where: { $0.command == .createTag })?.isEnabled ?? false)
        XCTAssertTrue(selectedCommands.first(where: { $0.command == .toggleSinglePhoto })?.isEnabled ?? false)
    }

    func testChangingGridDensityPreservesLoadedCatalogSelectionAndSinglePhotoState() async {
        let sourceID = UUID()
        let first = Self.makeAsset(sourceID: sourceID, fileName: "first.jpg")
        let second = Self.makeAsset(sourceID: sourceID, fileName: "second.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [first, second]
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAsset(second.assetID)
        model.toggleSinglePhotoView()

        XCTAssertEqual(model.gridDensity, .standard)

        model.setGridDensity(.micro)
        XCTAssertEqual(model.gridDensity, .micro)

        model.setGridDensity(.giant)
        XCTAssertEqual(model.gridDensity, .giant)
        XCTAssertEqual(model.items.map(\.assetID), [first.assetID, second.assetID])
        XCTAssertEqual(model.selectedAssetIDs, [second.assetID])
        XCTAssertTrue(model.isSinglePhotoPresented)
    }

    func testChangingThumbnailAspectModeIsSharedAndPreservesLoadedCatalogState() async {
        let sourceID = UUID()
        let first = Self.makeAsset(sourceID: sourceID, fileName: "first.jpg")
        let second = Self.makeAsset(sourceID: sourceID, fileName: "second.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [first, second]
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAsset(second.assetID)

        XCTAssertEqual(model.thumbnailAspectMode, .square)

        model.setThumbnailAspectMode(.original)

        XCTAssertEqual(model.thumbnailAspectMode, .original)
        XCTAssertEqual(model.items.map(\.assetID), [first.assetID, second.assetID])
        XCTAssertEqual(model.selectedAssetIDs, [second.assetID])

        model.setThumbnailAspectMode(.square)
        XCTAssertEqual(model.thumbnailAspectMode, .square)
    }

    func testAvailabilityFormatAndSortControlsReloadCatalogAndClearHiddenSelection() async {
        let sourceID = UUID()
        let availableJPEG = Self.makeAsset(
            sourceID: sourceID,
            fileName: "available.jpg",
            mediaType: "public.jpeg",
            availability: .available
        )
        let missingPNG = Self.makeAsset(
            sourceID: sourceID,
            fileName: "missing.png",
            mediaType: "public.png",
            availability: .missing
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [availableJPEG, missingPNG]
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAsset(availableJPEG.assetID)

        await model.toggleAvailabilityFilter(.missing)
        await model.toggleMediaTypeFilterGroup(["public.png"])
        await model.setSort(.oldest)

        XCTAssertEqual(model.selectedAvailabilities, [.missing])
        XCTAssertEqual(model.selectedMediaTypes, ["public.png"])
        XCTAssertEqual(model.sort, .oldest)
        XCTAssertEqual(service.lastFilter.availabilities, [.missing])
        XCTAssertEqual(service.lastFilter.mediaTypes, ["public.png"])
        XCTAssertEqual(service.lastSort, .oldest)
        XCTAssertEqual(model.items.map(\.assetID), [missingPNG.assetID])
        XCTAssertTrue(model.selectedAssetIDs.isEmpty)
        XCTAssertEqual(model.notice, .selectionHiddenByFilter)
    }

    func testMediaKindSwitchDefaultsToPhotosAndClearsCrossPageSelection() async {
        let sourceID = UUID()
        let photo = Self.makeAsset(
            sourceID: sourceID,
            fileName: "photo.jpg",
            mediaKind: .image
        )
        let video = Self.makeAsset(
            sourceID: sourceID,
            fileName: "clip.mov",
            mediaType: "com.apple.quicktime-movie",
            mediaKind: .video,
            durationMs: 12_345
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [photo, video],
            startsConnected: true
        )
        let model = LibraryWorkspaceModel(
            service: service,
            idlePrewarmInstallEventMonitor: false
        )

        await model.start()
        await waitForCatalogScanToFinish(model)
        XCTAssertEqual(model.selectedMediaKind, .image)
        XCTAssertEqual(model.items.map(\.assetID), [photo.assetID])
        await model.selectAsset(photo.assetID)

        await model.setMediaKind(.video)

        XCTAssertEqual(model.selectedMediaKind, .video)
        XCTAssertEqual(service.lastFilter.mediaKinds, [.video])
        XCTAssertEqual(model.items.map(\.assetID), [video.assetID])
        XCTAssertTrue(model.selectedAssetIDs.isEmpty)
        XCTAssertFalse(model.isSinglePhotoPresented)
        await model.setVideoDurationFilter(.underMinute)
        await model.setVideoOrientationFilter(.portrait)
        XCTAssertEqual(service.lastFilter.videoDuration, .underMinute)
        XCTAssertEqual(service.lastFilter.videoOrientation, .portrait)
        await model.setSort(.durationLongest)
        XCTAssertEqual(service.lastSort, .durationLongest)
        await model.setMediaKind(.image)
        XCTAssertEqual(service.lastFilter.videoDuration, .any)
        XCTAssertEqual(service.lastFilter.videoOrientation, .any)
        XCTAssertEqual(model.sort, .fileNameAscending)
        XCTAssertEqual(model.items.map(\.assetID), [photo.assetID])

    }

    func testInteractiveVideoMetadataAndFeedWhenRequested() async throws {
        guard let path = ProcessInfo.processInfo.environment["IMAGEALL_INTERACTIVE_METADATA_FEED_EVIDENCE"] else {
            throw XCTSkip("Explicit synthetic metadata/feed verification only")
        }
        let isModels = ProcessInfo.processInfo.environment["IMAGEALL_INTERACTIVE_MODELS"] == "1"
        let isFeed = ProcessInfo.processInfo.environment["IMAGEALL_INTERACTIVE_FEED"] == "1"
        let evidence = URL(fileURLWithPath: path, isDirectory: true)
        let fixture = try SimilarityTestSupport.Environment(label: "interactive-video-metadata-feed")
        defer { fixture.cleanup() }
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/evidence/time-story-phase-1-20260918/synthetic-silent.mp4")
        let bytes = try Data(contentsOf: source)
        let photo = try fixture.seedAsset(relativePath: "IMG_0001.png", contents: Data([1]),
            mediaType: "public.png", mediaCreatedAtMs: 1718440200000)
        let video = try fixture.seedAsset(relativePath: "IMG_0002.mp4", contents: bytes,
            mediaType: "public.mpeg-4", mediaCreatedAtMs: 1718440201000, mediaKind: .video, durationMs: 2567)
        let missing = try fixture.seedAsset(relativePath: "IMG_0003.mp4", contents: bytes,
            mediaType: "public.mpeg-4", mediaKind: .video, durationMs: 2000)
        try await fixture.database.pool.write { db in
            try db.execute(sql: "INSERT INTO asset_location (asset_id, latitude, longitude, source_kind, updated_at_ms) VALUES (?, 35, 139, 'embeddedGPS', 1)", arguments: [video.assetID.uuidString.lowercased()])
            try db.execute(sql: "UPDATE asset SET width = 160, height = 90 WHERE id = ?", arguments: [video.assetID.uuidString.lowercased()])
            try db.execute(sql: "UPDATE asset SET width = 90, height = 160 WHERE id = ?", arguments: [missing.assetID.uuidString.lowercased()])
        }
        let catalog = GRDBAssetCatalogQueryRepository(database: fixture.database)
        let tags = GRDBTagCatalogRepository(database: fixture.database)
        let tag = try tags.createTag(rawName: "旅行", timestampMs: 1)
        _ = try tags.batchAccept(tagID: tag.id, assetIDs: [photo.assetID], timestampMs: 2)
        let feed = ContextualTagFeedService(database: fixture.database)
        if isFeed {
            let group = try XCTUnwrap(feed.generate(tagID: tag.id, anchorAssetID: photo.assetID, timestampMs: 3))
            XCTAssertEqual(Set(group.members.filter { $0.role == .candidate }.map(\.assetID)), Set([video.assetID, missing.assetID]))
        }
        let items = try catalog.fetchAssetPage(.init(filter: .init(), sort: .fileNameAscending, cursor: nil, limit: 50)).items
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: fixture.sourceID, displayName: "Synthetic media only", state: .active),
            reconciledItems: items, tags: [TagListItem(id: tag.id, displayName: "旅行", state: .active)],
            initialItems: items,
            startsConnected: true, hasPendingCatalogReconcileJobs: false)
        service.mapFixtureDatabase = fixture.database
        let unavailableClient = FakeLocalModelSuggestionClient(result: .success([]), standardCapability: .unavailable)
        let model = LibraryWorkspaceModel(service: service, contextualTagFeed: feed,
            localModelSuggestions: isModels ? Self.makeStandardRuntime(client: unavailableClient) : nil,
            videoPlaybackProvider: GallerySyntheticVideoProvider(url: source),
            contextualTagFeedScopePreferences: ContextualTagFeedScopePreferences(keyPrefix: "tests.video-feed.\(UUID())"),
            idlePrewarmInstallEventMonitor: false)
        await model.start()
        await model.setMediaKind(.video)
        if isFeed { await model.refreshContextualTagFeed(generateRecentAnchors: false) }
        let host = NSHostingView(rootView: LibraryWorkspaceView(model: model,
            initialSelection: isFeed ? .contextualTagFeed : .all)
            .environmentObject(ToolbarDisplayModeSettingsModel()).frame(width: 1400, height: 900))
        let window = NSWindow(contentRect: NSRect(x: 50, y: 50, width: 1400, height: 900),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = isFeed ? "ImageAll Synthetic Video Feed" : "ImageAll Synthetic Video Metadata"
        window.contentView = host
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.finishLaunching()
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
        defer { model.videoViewingSession.stop(); window.close() }
        var samples: [[String: Any]] = []
        let finish = evidence.appendingPathComponent("finish"), deadline = Date().addingTimeInterval(600)
        while Date() < deadline, !FileManager.default.fileExists(atPath: finish.path) {
            let aggregate = try XCTUnwrap(tags.selectionAggregate(tagIDs: [tag.id], assetIDs: [video.assetID, missing.assetID]).first)
            samples.append(["modelState": String(describing: model.localModelSuggestionState), "inspector": model.inspectorDetail?.assetID.uuidString ?? "",
                "items": model.items.map { $0.assetID.uuidString },
                "sort": String(describing: model.sort), "orientation": model.videoOrientationFilter.rawValue,
                "duration": model.videoDurationFilter.rawValue,
                "feedSelection": model.selectedContextualTagFeedAssetIDs.map(\.uuidString).sorted(),
                "accepted": aggregate.acceptedCount, "rejected": aggregate.rejectedCount,
                "unknown": aggregate.unknownCount, "pending": try feed.pendingCount(),
                "playerAsset": model.videoViewingSession.identity?.assetID.uuidString ?? "",
                "rate": model.videoViewingSession.player.rate])
            try JSONSerialization.data(withJSONObject: samples)
                .write(to: evidence.appendingPathComponent("observations.json"), options: .atomic)
            try await Task.sleep(for: .milliseconds(200))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: finish.path))
        if isModels {
            XCTAssertTrue(samples.contains { ($0["modelState"] as? String)?.contains("personalUnavailable") == true })
            XCTAssertTrue(samples.contains { ($0["modelState"] as? String)?.contains("serviceUnavailable") == true })
            XCTAssertEqual(unavailableClient.callCount, 0)
            XCTAssertEqual(service.mutateTagCallCount, 0)
            XCTAssertEqual(try feed.pendingCount(), 0)
        } else if isFeed {
            let playing = samples.filter { ($0["rate"] as? Float ?? 0) > 0 }
            XCTAssertTrue(playing.contains { $0["playerAsset"] as? String == video.assetID.uuidString })
            XCTAssertTrue(playing.allSatisfy { Set($0["feedSelection"] as? [String] ?? []) == Set([video.assetID.uuidString, missing.assetID.uuidString]) }, "Playback must not change candidate selection")
            XCTAssertTrue(samples.contains { $0["accepted"] as? Int == 2 })
            XCTAssertTrue(samples.contains { $0["accepted"] as? Int == 0 && $0["unknown"] as? Int == 2 && $0["pending"] as? Int == 1 })
            XCTAssertEqual(try feed.pendingCount(), 0, "Ignore the reopened group after undo")
            let reopened = try CatalogDatabase.open(at: fixture.root.appendingPathComponent("catalog.sqlite"))
            let final = try XCTUnwrap(GRDBTagCatalogRepository(database: reopened).selectionAggregate(tagIDs: [tag.id], assetIDs: [video.assetID, missing.assetID]).first)
            XCTAssertEqual(final.unknownCount, 2, "Undo and ignore must leave no positive or negative facts")
            XCTAssertEqual(final.rejectedCount, 0)
            XCTAssertNil(model.videoViewingSession.player.currentItem)
        } else {
            for id in [video.assetID, missing.assetID] {
                XCTAssertTrue(samples.contains { $0["inspector"] as? String == id.uuidString })
            }
            XCTAssertTrue(samples.contains { $0["orientation"] as? String == "portrait" && $0["items"] as? [String] == [missing.assetID.uuidString] })
            XCTAssertTrue(samples.contains { $0["duration"] as? String == "underMinute" })
            XCTAssertTrue(samples.contains { $0["sort"] as? String == "durationLongest" && $0["items"] as? [String] == [video.assetID.uuidString, missing.assetID.uuidString] })
            XCTAssertEqual(try catalog.fetchInspectorDetail(assetID: video.assetID).gpsCoordinate, .init(latitude: 35, longitude: 139))
            XCTAssertNil(try catalog.fetchInspectorDetail(assetID: missing.assetID).gpsCoordinate)
            XCTAssertNil(try catalog.fetchInspectorDetail(assetID: missing.assetID).mediaCreatedAtMs)
        }
    }

    func testInteractiveVideoMapWhenRequested() async throws {
        guard let path = ProcessInfo.processInfo.environment["IMAGEALL_INTERACTIVE_MAP_EVIDENCE"] else {
            throw XCTSkip("Explicit synthetic map verification only")
        }
        let evidence = URL(fileURLWithPath: path, isDirectory: true)
        let fixture = try SimilarityTestSupport.Environment(label: "interactive-video-map")
        defer { fixture.cleanup() }
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/evidence/time-story-phase-1-20260918/synthetic-silent.mp4")
        let video = try fixture.seedAsset(relativePath: "01-map-video.mp4", contents: Data(contentsOf: source),
            mediaType: "public.mpeg-4", mediaCreatedAtMs: 1718440200000, mediaKind: .video, durationMs: 2567)
        let photo = try fixture.seedAsset(relativePath: "02-map-photo.png",
            contents: Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aF1sAAAAASUVORK5CYII=")!, mediaType: "public.png")
        let missing = try fixture.seedAsset(relativePath: "03-no-gps.mp4", contents: Data(contentsOf: source),
            mediaType: "public.mpeg-4", mediaKind: .video, durationMs: 2567)
        try await fixture.database.pool.write { db in
            for id in [video.assetID, photo.assetID] {
                try db.execute(sql: "INSERT INTO asset_location (asset_id, latitude, longitude, source_kind, updated_at_ms) VALUES (?, 35, 139, 'embeddedGPS', 1)",
                    arguments: [id.uuidString.lowercased()])
            }
            try db.execute(sql: "UPDATE asset SET width = 160, height = 90 WHERE media_kind = 'video'")
        }
        let catalog = GRDBAssetCatalogQueryRepository(database: fixture.database)
        let items = try catalog.fetchAssetPage(.init(filter: .init(), sort: .fileNameAscending, cursor: nil, limit: 50)).items
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: fixture.sourceID, displayName: "Synthetic map only", state: .active),
            reconciledItems: items, initialItems: items, startsConnected: true, hasPendingCatalogReconcileJobs: false)
        service.mapFixtureDatabase = fixture.database
        let model = LibraryWorkspaceModel(service: service, videoPlaybackProvider: GallerySyntheticVideoProvider(url: source),
            idlePrewarmInstallEventMonitor: false)
        await model.start()
        let host = NSHostingView(rootView: LibraryWorkspaceView(model: model, initialSelection: .worldMap)
            .environmentObject(ToolbarDisplayModeSettingsModel()).frame(width: 1400, height: 900))
        let window = NSWindow(contentRect: NSRect(x: 50, y: 50, width: 1400, height: 900),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "ImageAll Synthetic Video Map"
        window.contentView = host
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.finishLaunching()
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
        defer { model.videoViewingSession.stop(); window.close() }
        var samples: [[String: Any]] = []
        let finish = evidence.appendingPathComponent("finish"), deadline = Date().addingTimeInterval(600)
        while Date() < deadline, !FileManager.default.fileExists(atPath: finish.path) {
            samples.append(["galleryScope": model.worldMapGalleryScope?.selectionQuery.effectiveMediaScope.rawValue ?? "",
                "items": model.items.map { $0.assetID.uuidString },
                "playerAsset": model.videoViewingSession.identity?.assetID.uuidString ?? "",
                "backfillStarts": service.worldMapLocationBackfillStartCalls.count,
                "rate": model.videoViewingSession.player.rate, "state": String(describing: model.videoViewingSession.state)])
            try JSONSerialization.data(withJSONObject: ["samples": samples, "mapQueries": service.mapFixtureObservations])
                .write(to: evidence.appendingPathComponent("map-observations.json"), options: .atomic)
            try await Task.sleep(for: .milliseconds(200))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: finish.path))
        for scope in [WorldMapMediaScope.photos, .videos, .all] {
            XCTAssertTrue(service.mapFixtureObservations.contains { $0["scope"] == scope.rawValue && $0["kind"] == "snapshot" })
        }
        XCTAssertTrue(samples.contains { ($0["rate"] as? Float ?? 0) > 0 && $0["playerAsset"] as? String == video.assetID.uuidString
            && $0["galleryScope"] as? String == "" }, "Playback must occur in the map preview")
        XCTAssertEqual(service.worldMapLocationBackfillStartCalls, [fixture.sourceID])
        XCTAssertEqual(samples.first?["backfillStarts"] as? Int, 0)
        XCTAssertTrue(samples.contains { $0["galleryScope"] as? String == "videos" && $0["items"] as? [String] == [video.assetID.uuidString] })
        XCTAssertTrue(samples.contains { $0["galleryScope"] as? String == "all" && Set($0["items"] as? [String] ?? []) == Set([photo.assetID.uuidString, video.assetID.uuidString]) })
        XCTAssertNil(model.videoViewingSession.player.currentItem, "Closing the map preview must release playback")
        let map = GRDBWorldMapCatalogRepository(database: fixture.database)
        let all = try map.fetchSnapshot(query: .init(bounds: nil, mediaScope: .all))
        XCTAssertEqual(all.locatedPhotoCount, 2)
        XCTAssertEqual(all.unlocatedPhotoCount, 1)
        XCTAssertNil(try catalog.fetchInspectorDetail(assetID: missing.assetID).mediaCreatedAtMs)
        try JSONSerialization.data(withJSONObject: ["videoID": video.assetID.uuidString, "photoID": photo.assetID.uuidString,
            "unlocatedID": missing.assetID.uuidString, "located": all.locatedPhotoCount, "unlocated": all.unlocatedPhotoCount])
            .write(to: evidence.appendingPathComponent("map-result.json"))
    }

    func testInteractiveVideoGalleryWhenRequested() async throws {
        guard let path = ProcessInfo.processInfo.environment["IMAGEALL_INTERACTIVE_GALLERY_EVIDENCE"] else {
            throw XCTSkip("Explicit synthetic gallery verification only")
        }
        let isBatch = ProcessInfo.processInfo.environment["IMAGEALL_INTERACTIVE_BATCH_REVIEW"] == "1"
        let isReview = ProcessInfo.processInfo.environment["IMAGEALL_INTERACTIVE_REVIEW"] == "1"
        let isAnalysis = ProcessInfo.processInfo.environment["IMAGEALL_INTERACTIVE_ANALYSIS"] == "1"
        let isCandidates = ProcessInfo.processInfo.environment["IMAGEALL_INTERACTIVE_CANDIDATES"] == "1"
        let evidence = URL(fileURLWithPath: path, isDirectory: true)
        let analysisEnvironment: SimilarityTestSupport.Environment? = isAnalysis
            ? try SimilarityTestSupport.Environment(label: "interactive-video-analysis") : nil
        defer { analysisEnvironment?.cleanup() }
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/evidence/time-story-phase-1-20260918/synthetic-silent.mp4")
        let seeded = try analysisEnvironment?.seedAsset(relativePath: "01-synthetic.mp4",
            contents: Data(contentsOf: source), mediaType: "public.mpeg-4", mediaKind: .video, durationMs: 3000)
        let seededSecond = isCandidates ? try analysisEnvironment?.seedAsset(relativePath: "02-synthetic.mp4",
            contents: Data(contentsOf: source), mediaType: "public.mpeg-4", mediaKind: .video, durationMs: 3000) : nil
        let sourceID = analysisEnvironment?.sourceID ?? UUID()
        let first = Self.makeAsset(sourceID: sourceID, assetID: seeded?.assetID ?? UUID(), fileName: "01-synthetic.mp4",
            mediaType: "public.mpeg-4", mediaKind: .video, durationMs: 3000)
        let second = Self.makeAsset(sourceID: sourceID, assetID: seededSecond?.assetID ?? UUID(), fileName: "02-synthetic.mp4",
            mediaType: "public.mpeg-4", mediaKind: .video, durationMs: 3000)
        let tag = TagListItem(id: UUID(), displayName: "视频验收标签", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Synthetic video only", state: .active),
            reconciledItems: [first, second], tags: [tag], startsConnected: true)
        let review = FakePersonalizationReviewPort(queueMediaKind: .video, queueItems: [first, second].map {
            ReviewQueueItemProjection(assetID: $0.assetID, fileName: $0.fileName,
                availability: $0.availability, contentRevision: $0.contentRevision,
                acceptedTagCount: 0, rejectedTagCount: 0)
        })
        let model = LibraryWorkspaceModel(service: service, review: review,
            videoPlaybackProvider: GallerySyntheticVideoProvider(url: source), idlePrewarmInstallEventMonitor: false)
        if let analysisEnvironment {
            let base = analysisEnvironment.makeCompletionService()
            model.videoAnalysisService = FolderVideoAnalysisService(database: analysisEnvironment.database,
                sourceAccess: base.sourceAccess, clock: base.clock)
        }
        await model.start()
        await waitForCatalogScanToFinish(model)
        await model.setMediaKind(.video)
        if isReview { await model.enterReviewQueue(tagID: tag.id, displayName: tag.displayName) }
        let host = NSHostingView(rootView: LibraryWorkspaceView(model: model, initialSelection: .all)
            .environmentObject(ToolbarDisplayModeSettingsModel()))
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 50, y: 50, width: 1400, height: 900),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "ImageAll Synthetic Video Gallery"
        window.contentView = host
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.finishLaunching()
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
        defer { model.videoViewingSession.stop(); window.close() }
        var samples: [[String: Any]] = []
        let observationLog = GalleryObservationLog(url: evidence.appendingPathComponent("gallery-observations.json"))
        var collectionCostsMs: [Double] = []
        var writeCostsMs: [Double] = []
        let finish = evidence.appendingPathComponent("finish"), deadline = Date().addingTimeInterval(300)
        while Date() < deadline, !FileManager.default.fileExists(atPath: finish.path) {
            let observationStart = ProcessInfo.processInfo.systemUptime
            let sample: [String: Any] = ["selectedCount": model.selectedAssetIDs.count, "mutationCount": service.mutateTagCallCount, "selected": model.primarySelectedAssetID?.uuidString ?? "", "single": model.isSinglePhotoPresented,
                "firstDecision": String(describing: try? service.fetchInspectorDetail(assetID: first.assetID).tags.first { $0.tagID == tag.id }?.decision),
                "secondDecision": String(describing: try? service.fetchInspectorDetail(assetID: second.assetID).tags.first { $0.tagID == tag.id }?.decision),
                "time": model.videoViewingSession.player.currentTime().seconds.isFinite ? model.videoViewingSession.player.currentTime().seconds : -1,
                "rate": model.videoViewingSession.player.rate, "state": String(describing: model.videoViewingSession.state)]
            samples.append(sample)
            let encoded = try JSONSerialization.data(withJSONObject: sample)
            collectionCostsMs.append((ProcessInfo.processInfo.systemUptime - observationStart) * 1_000)
            let writeCost = try await observationLog.append(encoded)
            writeCostsMs.append(writeCost)
            try await Task.sleep(for: .milliseconds(200))
        }
        try JSONEncoder().encode(["mainThreadCollection": collectionCostsMs, "backgroundWrite": writeCostsMs])
            .write(to: evidence.appendingPathComponent("gallery-observation-costs-ms.json"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: finish.path))
        if let analysisEnvironment {
            let times = try await analysisEnvironment.database.pool.read { db in
                try Int64.fetchAll(db, sql: "SELECT actual_ms FROM video_analysis_frame WHERE asset_id = ? ORDER BY actual_ms",
                    arguments: [first.assetID.uuidString.lowercased()])
            }
            let features = try await analysisEnvironment.database.pool.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM video_analysis_feature") ?? 0
            }
            XCTAssertGreaterThanOrEqual(times.count, 3)
            XCTAssertLessThanOrEqual(times.count, VideoAnalysisSamplingPolicy.maximumFrameCount)
            XCTAssertTrue(times.contains { $0 < 500 })
            XCTAssertTrue(times.contains { (1000...2000).contains($0) })
            XCTAssertTrue(times.contains { $0 > 2000 })
            XCTAssertEqual(features, isCandidates ? 2 : 1)
            if isCandidates {
                let analysis = try XCTUnwrap(model.videoAnalysisService)
                let candidates = try analysis.contentCandidates(assetID: first.assetID, expectedRevision: 1)
                let candidate = try XCTUnwrap(candidates.items.first)
                XCTAssertEqual(candidates.items.count, 1)
                XCTAssertEqual(candidate.id, second.assetID)
                XCTAssertGreaterThan(candidate.score, 0.9)
                XCTAssertTrue(samples.contains { ($0["selected"] as? String) == first.assetID.uuidString
                    && abs(($0["time"] as? Double ?? -1) - Double(candidate.currentTimeMs) / 1000) < 0.05 })
                let digests = try await analysisEnvironment.database.pool.read { db in
                    try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM asset_original_content_digest") ?? 0
                }
                XCTAssertEqual(digests, 0, "Content similarity must not create original-byte proofs")
                try JSONSerialization.data(withJSONObject: ["candidateID": candidate.id.uuidString,
                    "fileName": candidate.fileName, "score": candidate.score,
                    "currentTimeMs": candidate.currentTimeMs, "candidateTimeMs": candidate.candidateTimeMs,
                    "originalDigestCount": digests]).write(to: evidence.appendingPathComponent("candidate-result.json"))
            }
            XCTAssertTrue(times.contains { time in time > 1000 && samples.contains {
                abs(($0["time"] as? Double ?? -1) - Double(time) / 1000) < 0.05 && ($0["rate"] as? Float) == 0
            } }, "An actual analysis-frame button must seek the paused player")
            try JSONSerialization.data(withJSONObject: ["timesMs": times, "features": features])
                .write(to: evidence.appendingPathComponent("analysis-result.json"))
            return
        }
        if isBatch {
            XCTAssertTrue(samples.contains { $0["selectedCount"] as? Int == 2 })
            XCTAssertTrue(samples.contains { ($0["firstDecision"] as? String)?.contains("accepted") == true
                && ($0["secondDecision"] as? String)?.contains("accepted") == true && $0["mutationCount"] as? Int == 1 })
            XCTAssertEqual(try service.selectionAggregate(tagIDs: [tag.id], assetIDs: [first.assetID, second.assetID]).first?.unknownCount, 2)
            XCTAssertEqual(model.reviewQueueItems.count, 2)
            return
        }
        XCTAssertTrue(samples.contains { ($0["rate"] as? Float ?? 0) > 0 })
        XCTAssertTrue(samples.contains { ($0["selected"] as? String) == first.assetID.uuidString && ($0["single"] as? Bool) == true })
        XCTAssertTrue(samples.contains { ($0["selected"] as? String) == second.assetID.uuidString && ($0["single"] as? Bool) == true })
        XCTAssertEqual(try service.fetchInspectorDetail(assetID: first.assetID).tags.first { $0.tagID == tag.id }?.decision, .accepted)
        XCTAssertGreaterThan(service.mutateTagCallCount, 0)
        if isReview {
            XCTAssertTrue(samples.contains { ($0["firstDecision"] as? String)?.contains("accepted") == true })
            XCTAssertTrue(samples.contains { ($0["secondDecision"] as? String)?.contains("rejected") == true })
            XCTAssertNotEqual(try service.fetchInspectorDetail(assetID: second.assetID).tags.first { $0.tagID == tag.id }?.decision, .rejected,
                "Undo must restore the second video's decision")
            XCTAssertTrue(model.reviewQueueItems.contains { $0.assetID == second.assetID })
            XCTAssertTrue(model.isSinglePhotoPresented)
        }
    }

    func testVideoViewingResolvesOffGridRevisionAndRejectsPhotoIdentity() async throws {
        let sourceID = UUID()
        let video = Self.makeAsset(sourceID: sourceID, fileName: "revision.mov",
            mediaType: "com.apple.quicktime-movie", mediaKind: .video, contentRevision: 7)
        let photo = Self.makeAsset(sourceID: sourceID)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [video, photo], startsConnected: true)
        service.replaceItems([video, photo])
        let model = LibraryWorkspaceModel(service: service, idlePrewarmInstallEventMonitor: false)
        XCTAssertTrue(model.items.isEmpty, "A slimming member need not be in the paged grid")
        let identity = try await model.videoViewingIdentity(assetID: video.assetID)
        XCTAssertEqual(identity, .init(assetID: video.assetID, revision: 7))
        let changed = Self.makeAsset(sourceID: sourceID, assetID: video.assetID, fileName: "revision.mov",
            mediaType: "com.apple.quicktime-movie", mediaKind: .video, contentRevision: 8)
        service.replaceItems([changed, photo])
        let refreshed = try await model.videoViewingIdentity(assetID: video.assetID)
        XCTAssertEqual(refreshed.revision, 8)
        do {
            _ = try await model.videoViewingIdentity(assetID: photo.assetID)
            XCTFail("Photo identities cannot start video-side actions")
        } catch { XCTAssertEqual(error as? LibraryOriginalAssetOpenError, .unavailable) }
    }

    func testOpeningSelectedVideoPublishesOnlyChangedInspectorDetails() async {
        let sourceID = UUID()
        let video = Self.makeAsset(sourceID: sourceID, fileName: "watch.mov",
                                   mediaType: "com.apple.quicktime-movie", mediaKind: .video, durationMs: 2_000)
        let service = FakeLibraryWorkspaceService(
            connectedSource: .init(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [video], startsConnected: true
        )
        let model = LibraryWorkspaceModel(service: service, idlePrewarmInstallEventMonitor: false)
        await model.start()
        await waitForCatalogScanToFinish(model)
        await model.setMediaKind(.video)
        await waitForItems([video.assetID], model: model)
        await model.selectAsset(video.assetID)
        XCTAssertEqual(model.inspectorDetail?.contentRevision, 1)

        var publishedRevisions: [Int?] = []
        let subscription = model.$inspectorDetail.dropFirst().sink { publishedRevisions.append($0?.contentRevision) }
        defer { subscription.cancel() }
        let priorReads = service.inspectorDetailFetchCallCount
        await model.openSinglePhotoView(assetID: video.assetID)
        XCTAssertTrue(model.isSinglePhotoPresented)
        XCTAssertEqual(service.inspectorDetailFetchCallCount, priorReads + 1)
        XCTAssertTrue(publishedRevisions.isEmpty)

        let updated = Self.makeAsset(sourceID: sourceID, assetID: video.assetID, fileName: "watch.mov",
                                     mediaType: "com.apple.quicktime-movie", mediaKind: .video, durationMs: 2_000,
                                     contentRevision: 2)
        service.replaceItems([updated])
        await model.selectAsset(video.assetID)
        XCTAssertEqual(publishedRevisions, [2])
        XCTAssertEqual(model.inspectorDetail?.contentRevision, 2)
    }

    func testVideoViewingKeepsTagActionsAndStopsOnSourceNavigation() async throws {
        let sourceID = UUID()
        let video = Self.makeAsset(sourceID: sourceID, fileName: "watch.mov",
                                   mediaType: "com.apple.quicktime-movie", mediaKind: .video,
                                   durationMs: 2_000)
        let tag = TagListItem(id: UUID(), displayName: "观看整理", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [video], tags: [tag], startsConnected: true
        )
        let provider = FakeLibraryVideoPlaybackProvider()
        let model = LibraryWorkspaceModel(service: service, videoPlaybackProvider: provider,
                                          videoHoverDelay: .zero, idlePrewarmInstallEventMonitor: false)
        await model.start()
        await waitForCatalogScanToFinish(model)
        await model.setMediaKind(.video)
        await waitForItems([video.assetID], model: model)
        model.beginVideoHover(assetID: video.assetID)
        await waitForVideoHoverPlayback(video.assetID, model: model)
        let resource = try await model.prepareVideoForViewing(assetID: video.assetID)
        XCTAssertNil(model.videoHoverPlayback)
        resource.release()
        XCTAssertEqual(provider.releaseCount, 2)
        await model.openSinglePhotoView(assetID: video.assetID)
        model.beginVideoHover(assetID: video.assetID)
        XCTAssertNil(model.videoHoverPlayback)
        await model.applyTagDecision(tagID: tag.id, action: .accept)
        XCTAssertTrue(model.isSinglePhotoPresented)
        XCTAssertEqual(model.primarySelectedAssetID, video.assetID)
        XCTAssertEqual(service.mutateTagCallCount, 1)
        XCTAssertEqual(try service.fetchInspectorDetail(assetID: video.assetID).tags
            .first(where: { $0.tagID == tag.id })?.decision, .accepted)
        let sample = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/evidence/time-story-phase-1-20260918/synthetic-silent.mp4")
        await model.videoViewingSession.load(identity: .init(assetID: video.assetID, revision: 1)) {
            LibraryVideoPlaybackResource(url: sample)
        }
        XCTAssertEqual(model.videoViewingSession.state, .ready)
        _ = model.beginBrowsingNavigation()
        XCTAssertEqual(model.videoViewingSession.state, .idle)
        XCTAssertNil(model.videoViewingSession.player.currentItem)
    }

    func testVideoHoverStartsOnePlaybackAndReleasesItOnExit() async {
        let sourceID = UUID()
        let video = Self.makeAsset(
            sourceID: sourceID,
            fileName: "hover.mov",
            mediaType: "com.apple.quicktime-movie",
            mediaKind: .video,
            durationMs: 4_000
        )
        let provider = FakeLibraryVideoPlaybackProvider()
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: [video],
                startsConnected: true
            ),
            videoPlaybackProvider: provider,
            videoHoverDelay: .zero,
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()
        await waitForCatalogScanToFinish(model)
        await model.setMediaKind(.video)
        await waitForItems([video.assetID], model: model)

        model.beginVideoHover(assetID: video.assetID)
        await waitForVideoHoverPlayback(video.assetID, model: model)

        XCTAssertEqual(provider.preparedAssetIDs, [video.assetID])
        XCTAssertEqual(model.videoHoverPlayback?.assetID, video.assetID)

        model.endVideoHover(assetID: video.assetID)

        XCTAssertNil(model.videoHoverPlayback)
        XCTAssertEqual(provider.releaseCount, 1)
    }

    func testVideoHoverSwitchKeepsOnlyNewestPlayerAndMediaSwitchStopsIt() async {
        let sourceID = UUID()
        let first = Self.makeAsset(
            sourceID: sourceID,
            fileName: "first.mov",
            mediaType: "com.apple.quicktime-movie",
            mediaKind: .video,
            durationMs: 4_000
        )
        let second = Self.makeAsset(
            sourceID: sourceID,
            fileName: "second.mp4",
            mediaType: "public.mpeg-4",
            mediaKind: .video,
            durationMs: 5_000
        )
        let provider = FakeLibraryVideoPlaybackProvider()
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: [first, second],
                startsConnected: true
            ),
            videoPlaybackProvider: provider,
            videoHoverDelay: .zero,
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()
        await waitForCatalogScanToFinish(model)
        await model.setMediaKind(.video)
        await waitForItems([first.assetID, second.assetID], model: model)

        model.beginVideoHover(assetID: first.assetID)
        await waitForVideoHoverPlayback(first.assetID, model: model)
        model.beginVideoHover(assetID: second.assetID)
        await waitForVideoHoverPlayback(second.assetID, model: model)

        XCTAssertEqual(provider.preparedAssetIDs, [first.assetID, second.assetID])
        XCTAssertEqual(model.videoHoverPlayback?.assetID, second.assetID)

        await model.setMediaKind(.image)

        XCTAssertNil(model.videoHoverPlayback)
        XCTAssertEqual(provider.releaseCount, 2)
    }

    func testVideoHoverExitDuringDelayDoesNotPreparePlayback() async {
        let sourceID = UUID()
        let video = Self.makeAsset(
            sourceID: sourceID,
            fileName: "quick-pass.mov",
            mediaType: "com.apple.quicktime-movie",
            mediaKind: .video,
            durationMs: 4_000
        )
        let provider = FakeLibraryVideoPlaybackProvider()
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: [video],
                startsConnected: true
            ),
            videoPlaybackProvider: provider,
            videoHoverDelay: .seconds(30),
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()
        await waitForCatalogScanToFinish(model)
        await model.setMediaKind(.video)
        await waitForItems([video.assetID], model: model)

        model.beginVideoHover(assetID: video.assetID)
        model.endVideoHover(assetID: video.assetID)
        await Task.yield()

        XCTAssertTrue(provider.preparedAssetIDs.isEmpty)
        XCTAssertNil(model.videoHoverPlayback)
        XCTAssertEqual(provider.releaseCount, 0)
    }

    func testVideoHoverPlaybackFailureFallsBackAndReleasesResource() async {
        let sourceID = UUID()
        let video = Self.makeAsset(
            sourceID: sourceID,
            fileName: "unplayable.mov",
            mediaType: "com.apple.quicktime-movie",
            mediaKind: .video,
            durationMs: 4_000
        )
        let provider = FakeLibraryVideoPlaybackProvider()
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: [video],
                startsConnected: true
            ),
            videoPlaybackProvider: provider,
            videoHoverDelay: .zero,
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()
        await waitForCatalogScanToFinish(model)
        await model.setMediaKind(.video)
        await waitForItems([video.assetID], model: model)

        model.beginVideoHover(assetID: video.assetID)
        await waitForVideoHoverFailure(video.assetID, model: model)

        XCTAssertEqual(model.videoHoverPlayback?.assetID, video.assetID)
        XCTAssertEqual(model.videoHoverPlayback?.isReady, false)
        XCTAssertEqual(provider.releaseCount, 1)
    }

    func testSidebarTagFilterReloadsActiveReviewQueueAndClearsSelection() async {
        let sourceID = UUID()
        let reviewTag = TagListItem(id: UUID(), displayName: "老大", state: .active)
        let placeTag = TagListItem(id: UUID(), displayName: "泰国", state: .active)
        let asset = Self.makeAsset(sourceID: sourceID)
        let item = ReviewQueueItemProjection(
            assetID: asset.assetID,
            fileName: asset.fileName,
            availability: asset.availability,
            acceptedTagCount: 1,
            rejectedTagCount: 0
        )
        let review = FakePersonalizationReviewPort(queueItems: [item])
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID, displayName: "Fixture", state: .active
                ),
                reconciledItems: [asset],
                tags: [reviewTag, placeTag],
                startsConnected: true,
                hasPendingCatalogReconcileJobs: false
            ),
            review: review
        )
        await model.start()
        await model.enterReviewQueue(tagID: reviewTag.id, displayName: reviewTag.displayName)
        await model.selectReviewItem(item.id)

        let filterReadStarted = expectation(description: "Filtered queue read has started")
        let catalogRefreshStarted = expectation(description: "Catalog refresh reloads the filtered queue")
        let releaseFilterRead = DispatchSemaphore(value: 0)
        review.beforeNextFilteredQueueRead {
            filterReadStarted.fulfill()
            _ = releaseFilterRead.wait(timeout: .now() + 5)
        }
        let included = Task { await model.toggleIncludedTagFilter(placeTag.id, matchMode: .any) }
        await fulfillment(of: [filterReadStarted], timeout: 2)

        let pageReads = review.queueFetchCallCount
        review.beforeNextFilteredQueueRead { catalogRefreshStarted.fulfill() }
        await model.refreshReviewState(deferQueueReloadWhileLoading: true)
        XCTAssertEqual(review.queueFetchCallCount, pageReads)
        releaseFilterRead.signal()
        await included.value

        XCTAssertEqual(review.lastQueueTagFilter.decisions, [
            TagDecisionFilter(tagID: placeTag.id, decision: .accepted),
        ])
        XCTAssertEqual(review.lastQueueTagFilter.matchMode, .any)
        XCTAssertTrue(model.selectedAssetIDs.isEmpty)
        XCTAssertNil(model.selectedReviewItemID)
        XCTAssertEqual(model.reviewQueueItems.map(\.assetID), [asset.assetID])
        await fulfillment(of: [catalogRefreshStarted], timeout: 2)

        await model.toggleExcludedTagFilter(placeTag.id)
        XCTAssertTrue(review.lastQueueTagFilter.decisions.isEmpty)
        XCTAssertEqual(review.lastQueueTagFilter.excludedTagIDs, [placeTag.id])

        await model.clearTagFilters()
        XCTAssertTrue(review.lastQueueTagFilter.isEmpty)
    }

    func testReviewVideoTabClearsPhotoQueueAndShowsNoPhotoCounts() async {
        let sourceID = UUID()
        let tag = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let photo = Self.makeAsset(sourceID: sourceID)
        let review = FakePersonalizationReviewPort(
            queueItems: [
                ReviewQueueItemProjection(
                    assetID: photo.assetID,
                    fileName: photo.fileName,
                    availability: photo.availability,
                    acceptedTagCount: 0,
                    rejectedTagCount: 0
                ),
            ]
        )
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: [photo],
                tags: [tag]
            ),
            review: review
        )
        await model.enterReviewQueue(tagID: tag.id, displayName: tag.displayName)
        XCTAssertEqual(model.reviewQueueItems.map(\.assetID), [photo.assetID])

        await model.setMediaKind(.video)

        XCTAssertEqual(model.selectedMediaKind, .video)
        XCTAssertEqual(model.reviewMode, .overview)
        XCTAssertTrue(model.reviewQueueItems.isEmpty)
        XCTAssertTrue(model.suggestionOverviews.isEmpty)
        XCTAssertEqual(model.pendingSuggestionTotal, 0)
    }

    func testTrainingVideoTabQueriesOnlyVideoRunsAndUsesIndependentEmptySlots() async {
        let imageRun = TrainingRunRecord(
            id: UUID(),
            mediaKind: .image,
            method: .featureKnn,
            state: .succeeded,
            createdAtMs: 100,
            startedAtMs: 100,
            finishedAtMs: 101,
            catalogScopeID: "scope",
            jobID: nil,
            sampleSummaryJSON: "{}",
            sampleManifestSHA256: nil,
            configJSON: "{}",
            metricsJSON: "{}",
            artifactKind: "fixture",
            artifactRef: "fixture/image",
            artifactSHA256: String(repeating: "a", count: 64),
            resultSummaryJSON: "{}",
            errorCode: nil
        )
        let workspace = FakeTrainingWorkspacePort(
            runs: [imageRun],
            slots: [
                TrainingWorkspaceSlot(
                    method: .featureKnn,
                    isPublished: true,
                    publishedRunID: imageRun.id,
                    artifactRef: imageRun.artifactRef
                ),
            ]
        )
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: UUID(),
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: []
            ),
            trainingWorkspace: workspace
        )
        await model.refreshTrainingWorkspace()
        XCTAssertEqual(model.trainingRuns.map(\.id), [imageRun.id])

        await model.setTrainingWorkspaceMediaKind(.video)

        XCTAssertEqual(model.selectedMediaKind, .video)
        XCTAssertTrue(model.trainingRuns.isEmpty)
        XCTAssertTrue(model.trainingSlots.allSatisfy { !$0.isPublished })
        XCTAssertEqual(workspace.requestedMediaKinds, [.image, .video])
    }

    func testClearingAssetPropertyFiltersRestoresAllFormatsAndStates() async {
        let sourceID = UUID()
        let availableJPEG = Self.makeAsset(sourceID: sourceID, fileName: "available.jpg")
        let missingPNG = Self.makeAsset(
            sourceID: sourceID,
            fileName: "missing.png",
            mediaType: "public.png",
            availability: .missing
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [availableJPEG, missingPNG]
        )
        let model = LibraryWorkspaceModel(service: service)

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.toggleAvailabilityFilter(.missing)
        await model.toggleMediaTypeFilterGroup(["public.png"])
        XCTAssertEqual(model.items.map(\.assetID), [missingPNG.assetID])

        await model.clearAssetPropertyFilters()

        XCTAssertTrue(model.selectedAvailabilities.isEmpty)
        XCTAssertTrue(model.selectedMediaTypes.isEmpty)
        XCTAssertEqual(model.items.map(\.assetID), [availableJPEG.assetID, missingPNG.assetID])
    }

    func testBulkReviewAcceptanceUsesSingleMutationAndUndoRestoresAll() async {
        let sourceID = UUID()
        let tag = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let assets = (0 ..< 3).map { _ in Self.makeAsset(sourceID: sourceID) }
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: assets,
            tags: [tag]
        )
        let review = FakePersonalizationReviewPort(
            queueItems: assets.map {
                ReviewQueueItemProjection(
                    assetID: $0.assetID,
                    fileName: $0.fileName,
                    availability: $0.availability,
                    acceptedTagCount: 0,
                    rejectedTagCount: 0
                )
            }
        )
        let model = LibraryWorkspaceModel(service: service, review: review)

        await model.enterReviewQueue(tagID: tag.id, displayName: tag.displayName)
        await model.selectAsset(assets[0].assetID)
        await model.selectAsset(assets[1].assetID, additive: true)
        await model.selectAsset(assets[2].assetID, additive: true)
        await model.applyReviewDecision(action: .accept)

        XCTAssertEqual(service.mutateTagCallCount, 1)
        XCTAssertTrue(model.canUndoReviewMutation)
        await model.undoLastReviewMutation()
        XCTAssertEqual(
            try service.selectionAggregate(tagIDs: [tag.id], assetIDs: assets.map(\.assetID)).first?.unknownCount,
            3
        )
    }

    func testSelectAllReviewRejectionUsesSingleMutationForEveryVisibleAsset() async {
        let sourceID = UUID()
        let tag = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let assets = (0 ..< 3).map {
            Self.makeAsset(sourceID: sourceID, fileName: "item-\($0).jpg")
        }
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: assets,
            tags: [tag]
        )
        let review = FakePersonalizationReviewPort(
            queueItems: assets.map {
                ReviewQueueItemProjection(
                    assetID: $0.assetID,
                    fileName: $0.fileName,
                    availability: $0.availability,
                    acceptedTagCount: 0,
                    rejectedTagCount: 0
                )
            }
        )
        let model = LibraryWorkspaceModel(service: service, review: review)

        await model.enterReviewQueue(tagID: tag.id, displayName: tag.displayName)
        await model.selectAllVisibleAssets()
        await model.applyReviewDecision(action: .reject)

        XCTAssertEqual(service.mutateTagCallCount, 1)
        XCTAssertEqual(
            try service.selectionAggregate(
                tagIDs: [tag.id],
                assetIDs: assets.map(\.assetID)
            ).first?.rejectedCount,
            assets.count
        )
        XCTAssertEqual(model.notice, .reviewMutationApplied(count: 3, tagName: "Family"))
    }

    func testMarqueeStyleReviewSelectionAcceptanceMutatesEverySelectedAsset() async {
        let sourceID = UUID()
        let tag = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let assets = (0 ..< 4).map {
            Self.makeAsset(sourceID: sourceID, fileName: "item-\($0).jpg")
        }
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: assets,
            tags: [tag]
        )
        let review = FakePersonalizationReviewPort(
            queueItems: assets.map {
                ReviewQueueItemProjection(
                    assetID: $0.assetID,
                    fileName: $0.fileName,
                    availability: $0.availability,
                    acceptedTagCount: 0,
                    rejectedTagCount: 0
                )
            }
        )
        let model = LibraryWorkspaceModel(service: service, review: review)
        let marqueeSelection = Set(assets[1 ... 2].map(\.assetID))

        await model.enterReviewQueue(tagID: tag.id, displayName: tag.displayName)
        await model.selectAssets(marqueeSelection)
        await model.applyReviewDecision(action: .accept)

        XCTAssertEqual(service.mutateTagCallCount, 1)
        XCTAssertEqual(
            try service.selectionAggregate(
                tagIDs: [tag.id],
                assetIDs: Array(marqueeSelection)
            ).first?.acceptedCount,
            marqueeSelection.count
        )
        XCTAssertEqual(model.notice, .reviewMutationApplied(count: 2, tagName: "Family"))
    }

    func testDeferReviewSelectionAdvancesPreviewAndInspectorWithoutReorderingQueue() async {
        let sourceID = UUID()
        let tag = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let first = Self.makeAsset(sourceID: sourceID, fileName: "first.jpg")
        let second = Self.makeAsset(sourceID: sourceID, fileName: "second.jpg")
        let third = Self.makeAsset(sourceID: sourceID, fileName: "third.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [first, second, third],
            tags: [tag]
        )
        let queueItems = [first, second, third].map {
            ReviewQueueItemProjection(
                assetID: $0.assetID,
                fileName: $0.fileName,
                availability: $0.availability,
                acceptedTagCount: 0,
                rejectedTagCount: 0
            )
        }
        let review = FakePersonalizationReviewPort(queueItems: queueItems)
        let model = LibraryWorkspaceModel(service: service, review: review)

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.enterReviewQueue(tagID: tag.id, displayName: tag.displayName)
        let originalOrder = model.reviewQueueItems.map(\.assetID)
        await model.openSinglePhotoView(assetID: first.assetID)
        await model.deferReviewSelection()

        XCTAssertEqual(service.mutateTagCallCount, 0)
        XCTAssertEqual(model.reviewQueueItems.map(\.assetID), originalOrder)
        XCTAssertEqual(model.selectedAssetIDs, [second.assetID])
        XCTAssertEqual(model.inspectorDetail?.assetID, second.assetID)
        XCTAssertTrue(model.isSinglePhotoPresented)
    }

    func testDeferReviewMultiSelectionAdvancesPastSelectedAssetsWithoutReorderingQueue() async {
        let sourceID = UUID()
        let tag = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let assets = (0 ..< 4).map {
            Self.makeAsset(sourceID: sourceID, fileName: "item-\($0).jpg")
        }
        let queueItems = assets.map {
            ReviewQueueItemProjection(
                assetID: $0.assetID,
                fileName: $0.fileName,
                availability: $0.availability,
                acceptedTagCount: 0,
                rejectedTagCount: 0
            )
        }
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: assets,
                tags: [tag]
            ),
            review: FakePersonalizationReviewPort(queueItems: queueItems)
        )

        await model.enterReviewQueue(tagID: tag.id, displayName: tag.displayName)
        await model.selectAssets(Set(assets[1 ... 2].map(\.assetID)))
        let originalOrder = model.reviewQueueItems.map(\.id)

        await model.deferReviewSelection()

        XCTAssertEqual(model.reviewQueueItems.map(\.id), originalOrder)
        XCTAssertEqual(model.selectedReviewItemID, queueItems[3].id)
        XCTAssertEqual(model.selectedAssetIDs, [assets[3].assetID])
    }

    func testDeferReviewSelectionAdvancesAcrossOriginsForTheSameAsset() async {
        let sourceID = UUID()
        let tag = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let shared = Self.makeAsset(sourceID: sourceID, fileName: "shared.jpg")
        let next = Self.makeAsset(sourceID: sourceID, fileName: "next.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [shared, next],
            tags: [tag]
        )
        let queueItems = [
            ReviewQueueItemProjection(
                assetID: shared.assetID,
                fileName: shared.fileName,
                availability: shared.availability,
                acceptedTagCount: 0,
                rejectedTagCount: 0,
                suggestionOrigin: .personalAdamW,
                score: 0.9
            ),
            ReviewQueueItemProjection(
                assetID: shared.assetID,
                fileName: shared.fileName,
                availability: shared.availability,
                acceptedTagCount: 0,
                rejectedTagCount: 0,
                suggestionOrigin: .personalModel,
                score: 0.8
            ),
            ReviewQueueItemProjection(
                assetID: shared.assetID,
                fileName: shared.fileName,
                availability: shared.availability,
                acceptedTagCount: 0,
                rejectedTagCount: 0,
                suggestionOrigin: .featurePrint,
                score: 0.7
            ),
            ReviewQueueItemProjection(
                assetID: next.assetID,
                fileName: next.fileName,
                availability: next.availability,
                acceptedTagCount: 0,
                rejectedTagCount: 0,
                suggestionOrigin: .personalAdamW,
                score: 0.6
            ),
        ]
        let model = LibraryWorkspaceModel(
            service: service,
            review: FakePersonalizationReviewPort(queueItems: queueItems)
        )

        await model.enterReviewQueue(tagID: tag.id, displayName: tag.displayName)
        XCTAssertEqual(model.displayedReviewQueueItems.map(\.assetID), [shared.assetID, next.assetID])
        await model.selectReviewItem(queueItems[0].id)
        await model.deferReviewSelection()
        XCTAssertEqual(model.selectedReviewItemID, queueItems[3].id)
        model.setReviewGroupsPhotos(false)
        await model.selectReviewItem(queueItems[0].id)
        await model.deferReviewSelection()

        XCTAssertEqual(model.selectedReviewItemID, queueItems[1].id)
        XCTAssertEqual(model.selectedAssetIDs, [shared.assetID])
        XCTAssertEqual(service.mutateTagCallCount, 0)
        XCTAssertEqual(model.reviewQueueItems.map(\.id), queueItems.map(\.id))

        await model.deferReviewSelection()
        XCTAssertEqual(model.selectedReviewItemID, queueItems[2].id)

        await model.deferReviewSelection()
        XCTAssertEqual(model.selectedReviewItemID, queueItems[3].id)
        XCTAssertEqual(model.selectedAssetIDs, [next.assetID])
    }

    func testReviewOverviewRendersSyntheticExpandedCards() async throws {
        let tagID = UUID()
        let overview = SuggestionTagOverview(
            id: tagID, displayName: "家人（合成标签）", acceptedSampleCount: 12, rejectedSampleCount: 6,
            pendingSuggestionCount: 42, taskStatus: .completed, checkedCount: 120, totalCount: 120,
            skippedCount: 0, missingPositiveCount: 0, missingNegativeCount: 0,
            canGenerate: false, canUpdate: true, canGeneratePersonalModel: false,
            canReview: true, canPause: false, canResume: false, canCancel: false, activeJobID: nil)
        let model = LibraryWorkspaceModel(service: FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: UUID(), displayName: "合成来源", state: .active),
            reconciledItems: []), review: FakePersonalizationReviewPort(overviews: [overview]),
            idlePrewarmInstallEventMonitor: false)
        await model.refreshReviewState(reloadActiveQueue: false)
        model.expandedReviewTagIDs.insert(tagID)
        let host = NSHostingView(rootView: ReviewOverviewView(model: model, onOpenQueue: { _, _ in }, onBack: {})
            .frame(width: 1100, height: 760))
        host.frame = NSRect(x: 0, y: 0, width: 1100, height: 760)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        host.layoutSubtreeIfNeeded()
        let representation = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: representation)
        let png = try XCTUnwrap(representation.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 1000)
        if let directory = ProcessInfo.processInfo.environment["IMAGEALL_REVIEW_EVIDENCE_DIR"] {
            let output = URL(fileURLWithPath: directory, isDirectory: true)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            try png.write(to: output.appendingPathComponent("native-overview.png"))
        }
    }

    func testReviewSkipLoadsNextPageAndUndoPreservesLoadedWindowAndSelection() async {
        let sourceID = UUID()
        let tag = TagListItem(id: UUID(), displayName: "Fixture", state: .active)
        let assets = (0..<6).map { Self.makeAsset(sourceID: sourceID, fileName: "item-\($0).jpg") }
        let rows = assets.map { ReviewQueueItemProjection(assetID: $0.assetID, fileName: $0.fileName,
            availability: .available, acceptedTagCount: 0, rejectedTagCount: 0) }
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: assets, tags: [tag])
        let review = FakePersonalizationReviewPort(queueItems: rows, queuePageSize: 2)
        review.decidedAssetIDsProvider = { [weak service] id in service?.decidedAssetIDs(tagID: id) ?? [] }
        let model = LibraryWorkspaceModel(service: service, review: review)
        await model.enterReviewQueue(tagID: tag.id, displayName: tag.displayName)
        await model.selectReviewItem(rows[1].id)
        await model.deferReviewSelection()
        XCTAssertEqual(model.selectedReviewItemID, rows[2].id)
        XCTAssertEqual(model.reviewQueueItems.count, 4)
        await model.loadNextReviewQueuePage(tagID: tag.id)
        await model.selectReviewItem(rows[4].id)
        await model.applyReviewDecision(action: .reject)
        XCTAssertEqual(model.selectedReviewItemID, rows[5].id)
        XCTAssertEqual(model.reviewFeedback, "已标记不属于 1 项“Fixture”媒体")
        await model.undoLastReviewMutation()
        XCTAssertEqual(model.reviewQueueItems.map(\.id), rows.map(\.id))
        XCTAssertEqual(model.selectedReviewItemID, rows[4].id)
        XCTAssertEqual(model.reviewRestoreAnchorID, rows[4].id)
        XCTAssertEqual(model.selectedAssetIDs, [rows[4].assetID])
    }

    func testReviewReadFailurePreservesLoadedPageAndRetries() async {
        let tag = TagListItem(id: UUID(), displayName: "Fixture", state: .active)
        let sourceID = UUID()
        let assets = (0..<3).map { Self.makeAsset(sourceID: sourceID, fileName: "item-\($0).jpg") }
        let rows = assets.map { ReviewQueueItemProjection(assetID: $0.assetID, fileName: $0.fileName,
            availability: .available, acceptedTagCount: 0, rejectedTagCount: 0) }
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: assets, tags: [tag])
        let review = FakePersonalizationReviewPort(queueItems: rows, queuePageSize: 2)
        review.setQueueReadFailure(true)
        let model = LibraryWorkspaceModel(service: service, review: review)
        await model.enterReviewQueue(tagID: tag.id, displayName: tag.displayName)
        XCTAssertNotNil(model.reviewQueueError)
        XCTAssertFalse(model.isLoadingReviewQueue)
        review.setQueueReadFailure(false)
        await model.loadReviewQueueFirstPage(tagID: tag.id)
        XCTAssertNil(model.reviewQueueError)
        await model.selectReviewItem(rows[1].id)
        review.setQueueReadFailure(true)
        await model.deferReviewSelection()
        XCTAssertNotNil(model.reviewQueueError)
        XCTAssertEqual(model.reviewQueueItems.count, 2)
        XCTAssertEqual(model.selectedReviewItemID, rows[1].id)
        review.setQueueReadFailure(false)
        await model.deferReviewSelection()
        XCTAssertNil(model.reviewQueueError)
        XCTAssertEqual(model.selectedReviewItemID, rows[2].id)
    }

    func testTrainingWorkspaceRefreshFiltersRunsAndFallsBackSelection() async {
        func run(
            _ id: UUID,
            method: TrainingRunMethod,
            createdAtMs: Int64
        ) -> TrainingRunRecord {
            TrainingRunRecord(
                id: id,
                method: method,
                state: .succeeded,
                createdAtMs: createdAtMs,
                startedAtMs: createdAtMs,
                finishedAtMs: createdAtMs + 1,
                catalogScopeID: "scope",
                jobID: nil,
                sampleSummaryJSON: "{}",
                sampleManifestSHA256: nil,
                configJSON: "{}",
                metricsJSON: "{}",
                artifactKind: "fixture",
                artifactRef: "fixture/\(id.uuidString.lowercased())",
                artifactSHA256: String(repeating: "a", count: 64),
                resultSummaryJSON: #"{"published":true}"#,
                errorCode: nil
            )
        }
        let centroidID = UUID()
        let adamWID = UUID()
        let featureID = UUID()
        let runs = [
            run(centroidID, method: .personalCentroid, createdAtMs: 300),
            run(adamWID, method: .personalAdamW, createdAtMs: 200),
            run(featureID, method: .featureKnn, createdAtMs: 100),
        ]
        let slots = TrainingRunMethod.allCases.map {
            TrainingWorkspaceSlot(
                method: $0,
                isPublished: $0 != .featureKnn,
                publishedRunID: $0 == .personalCentroid ? centroidID : nil,
                artifactRef: nil
            )
        }
        let workspace = FakeTrainingWorkspacePort(runs: runs, slots: slots)
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: UUID(),
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: []
            ),
            trainingWorkspace: workspace
        )

        await model.refreshTrainingWorkspace()

        XCTAssertEqual(model.trainingRuns.map(\.id), [centroidID, adamWID, featureID])
        XCTAssertEqual(model.selectedTrainingRunID, centroidID)
        XCTAssertEqual(model.trainingSlots, slots)

        model.selectTrainingRun(featureID)
        await model.setTrainingRunMethodFilter(.personalAdamW)

        XCTAssertEqual(model.trainingRunMethodFilter, .personalAdamW)
        XCTAssertEqual(model.trainingRuns.map(\.id), [adamWID])
        XCTAssertEqual(model.selectedTrainingRunID, adamWID)
        XCTAssertEqual(
            workspace.requestedMethods,
            [Optional<TrainingRunMethod>.none, .personalAdamW]
        )
    }

    func testTrainingWorkspaceAutomaticRefreshDoesNotAnimateManualRefreshControl() async {
        let workspace = BlockingTrainingWorkspacePort()
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: UUID(),
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: []
            ),
            trainingWorkspace: workspace
        )

        let refresh = Task {
            await model.refreshTrainingWorkspace(presentation: .automatic)
        }
        for _ in 0 ..< 100 where !workspace.didStart {
            await Task.yield()
        }

        XCTAssertTrue(workspace.didStart)
        XCTAssertFalse(
            model.isRefreshingTrainingWorkspace,
            "后台轮询不应让手动刷新按钮在图标和进度环之间频闪"
        )

        workspace.resume()
        await refresh.value
    }

    func testPersonalCentroidTrainingPublishesLiveWorkspaceActivityUntilCompletion() async throws {
        let sourceID = UUID()
        let tag = TagListItem(id: UUID(), displayName: "板栗", state: .active)
        let assetIDs = [UUID(), UUID()]
        let snapshot = PersonalTrainingSnapshot(
            catalogScopeID: UUID().uuidString.lowercased(),
            personalTagIDs: [tag.id],
            decisions: assetIDs.map {
                PersonalTrainingDecision(
                    assetID: $0,
                    contentRevision: 1,
                    tagID: tag.id,
                    state: .manualAccepted
                )
            }
        )
        let rebuilder = BlockingAppPersonalModelRebuilder(
            result: AppPersonalLinearHeadIdentity(
                catalogScopeID: snapshot.catalogScopeID,
                decisionSnapshotRevision: String(repeating: "1", count: 64),
                labelVocabularyRevision: String(repeating: "2", count: 64),
                encoderIdentity: AppCoreMLModelIdentity(
                    provider: "dinov2",
                    modelID: "facebook/dinov2-small",
                    modelRevision: "fixture",
                    preprocessingRevision: "fixture",
                    embeddingSemantics: "fixture",
                    postprocessingRevision: "fixture",
                    elementType: "float32",
                    elementCount: 1,
                    sourceModelSHA256: String(repeating: "3", count: 64),
                    artifactSHA256: String(repeating: "4", count: 64),
                    manifestSHA256: String(repeating: "5", count: 64),
                    licenseID: "Apache-2.0",
                    licenseSHA256: String(repeating: "6", count: 64)
                ),
                personalTagIDs: [tag.id],
                weightsSHA256: String(repeating: "7", count: 64)
            )
        )
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: [],
                tags: [tag]
            ),
            review: FakePersonalizationReviewPort(trainingSnapshot: snapshot),
            appPersonalModelRebuilder: rebuilder
        )
        await model.start()
        await model.toggleIncludedTagFilter(tag.id)

        let training = Task { await model.rebuildPersonalModel() }
        for _ in 0 ..< 100 where !(await rebuilder.didStart()) {
            await Task.yield()
        }

        let didStart = await rebuilder.didStart()
        XCTAssertTrue(didStart)
        XCTAssertEqual(
            model.trainingWorkspaceActivity,
            TrainingWorkspaceActivity(
                method: .personalCentroid,
                tagNames: ["板栗"],
                scope: .allSources,
                sampleCount: 2,
                phase: .trainingAndPublishing
            )
        )

        await rebuilder.resume()
        await training.value
        XCTAssertNil(model.trainingWorkspaceActivity)
    }

    func testTrainingWorkspaceStartsPersonalModelWithExplicitTagsAndPhotoScope() async throws {
        let sourceID = UUID()
        let hiddenFilterTag = TagListItem(id: UUID(), displayName: "旧筛选", state: .active)
        let requestedTag = TagListItem(id: UUID(), displayName: "板栗", state: .active)
        let hiddenAssetIDs = [UUID(), UUID()]
        let requestedAssetIDs = [UUID(), UUID()]
        let snapshot = PersonalTrainingSnapshot(
            catalogScopeID: UUID().uuidString.lowercased(),
            personalTagIDs: [hiddenFilterTag.id, requestedTag.id],
            decisions: [
                (hiddenFilterTag.id, hiddenAssetIDs[0]),
                (hiddenFilterTag.id, hiddenAssetIDs[1]),
                (requestedTag.id, requestedAssetIDs[0]),
                (requestedTag.id, requestedAssetIDs[1]),
            ].map { tagID, assetID in
                PersonalTrainingDecision(
                    assetID: assetID,
                    contentRevision: 1,
                    tagID: tagID,
                    state: .manualAccepted
                )
            }
        )
        let rebuilder = BlockingAppPersonalModelRebuilder(
            result: AppPersonalLinearHeadIdentity(
                catalogScopeID: snapshot.catalogScopeID,
                decisionSnapshotRevision: String(repeating: "1", count: 64),
                labelVocabularyRevision: String(repeating: "2", count: 64),
                encoderIdentity: AppCoreMLModelIdentity(
                    provider: "dinov2",
                    modelID: "facebook/dinov2-small",
                    modelRevision: "fixture",
                    preprocessingRevision: "fixture",
                    embeddingSemantics: "fixture",
                    postprocessingRevision: "fixture",
                    elementType: "float32",
                    elementCount: 1,
                    sourceModelSHA256: String(repeating: "3", count: 64),
                    artifactSHA256: String(repeating: "4", count: 64),
                    manifestSHA256: String(repeating: "5", count: 64),
                    licenseID: "Apache-2.0",
                    licenseSHA256: String(repeating: "6", count: 64)
                ),
                personalTagIDs: [requestedTag.id],
                weightsSHA256: String(repeating: "7", count: 64)
            )
        )
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: [],
                tags: [hiddenFilterTag, requestedTag]
            ),
            review: FakePersonalizationReviewPort(trainingSnapshot: snapshot),
            appPersonalModelRebuilder: rebuilder
        )
        await model.start()
        await model.toggleIncludedTagFilter(hiddenFilterTag.id)

        let training = Task {
            await model.rebuildPersonalModel(
                tagIDs: [requestedTag.id],
                assetIDs: Set(requestedAssetIDs)
            )
        }
        for _ in 0 ..< 100 where !(await rebuilder.didStart()) {
            await Task.yield()
        }

        let didStart = await rebuilder.didStart()
        XCTAssertTrue(didStart)
        XCTAssertEqual(
            model.trainingWorkspaceActivity,
            TrainingWorkspaceActivity(
                method: .personalCentroid,
                tagNames: ["板栗"],
                scope: .selectedAssets(count: 2),
                sampleCount: 2,
                phase: .trainingAndPublishing
            )
        )

        await rebuilder.resume()
        await training.value
    }

    func testTrainingWorkspaceActivityPresentationExplainsMethodTagsScopeAndProgress() {
        let activity = TrainingWorkspaceActivity(
            method: .personalCentroid,
            tagNames: ["板栗"],
            scope: .allSources,
            sampleCount: 2,
            phase: .preparingEmbeddings(completed: 1, total: 2)
        )

        XCTAssertEqual(
            TrainingWorkspaceActivityPresentation.title(activity),
            "样本匹配模型正在训练"
        )
        XCTAssertEqual(
            TrainingWorkspaceActivityPresentation.detail(activity),
            "标签：板栗 · 范围：所有来源 · 样本：2 张"
        )
        XCTAssertEqual(
            TrainingWorkspaceActivityPresentation.phase(activity),
            "正在准备本地特征 1 / 2"
        )
    }

    func testTrainingWorkspaceMethodPresentationLeadsWithUserGoals() {
        XCTAssertEqual(
            TrainingWorkspaceMethodPresentation(method: .featureKnn),
            TrainingWorkspaceMethodPresentation(
                method: .featureKnn,
                title: "正反样本对比（可选）",
                shortTitle: "正反样本对比",
                technicalName: "特征向量近邻",
                detail: "用已确认属于和不属于该标签的照片作参考，找出新的相似照片并送去审核。",
                requirement: "每个标签至少 2 个属于、2 个不属于",
                systemImage: "sparkle.magnifyingglass"
            )
        )
        XCTAssertEqual(
            TrainingWorkspaceMethodPresentation(method: .personalCentroid),
            TrainingWorkspaceMethodPresentation(
                method: .personalCentroid,
                title: "更新样本匹配模型",
                shortTitle: "样本匹配模型",
                technicalName: "质心模型",
                detail: "将每个标签的已确认照片归纳为代表样本，用于寻找匹配照片；标签互不影响，可单独回滚。",
                requirement: "每个标签至少 2 个已确认样本；无需拒绝样本",
                systemImage: "brain.head.profile"
            )
        )
        XCTAssertEqual(
            TrainingWorkspaceMethodPresentation(method: .personalAdamW),
            TrainingWorkspaceMethodPresentation(
                method: .personalAdamW,
                title: "训练学习识别模型",
                shortTitle: "学习识别模型",
                technicalName: "AdamW 线性模型",
                detail: "用已确认照片在本机训练分类模型，识别可能属于该标签的照片；标签之间互不影响。",
                requirement: "每个标签至少 2 个已确认样本；无需拒绝样本",
                systemImage: "brain.head.profile.fill"
            )
        )
    }

    func testTrainingWorkspaceTagSelectionUsesInspectorChipsWithExplicitCardinality() {
        XCTAssertEqual(
            TrainingWorkspaceTagSelectionPresentation(method: .featureKnn),
            TrainingWorkspaceTagSelectionPresentation(
                title: "要寻找哪种标签的相似照片？",
                detail: "与图库右侧一致：左键选择，右键取消；一次选择一个标签。",
                style: .singleSelectionTagChips
            )
        )
        XCTAssertEqual(
            TrainingWorkspaceTagSelectionPresentation(method: .personalCentroid),
            TrainingWorkspaceTagSelectionPresentation(
                title: "要训练哪些标签？",
                detail: "与图库右侧一致：左键选择，右键取消；可选择多个标签，各自独立训练和发布。",
                style: .multipleSelectionTagChips
            )
        )
        XCTAssertEqual(
            TrainingWorkspaceTagSelectionPresentation(method: .personalAdamW),
            TrainingWorkspaceTagSelectionPresentation(
                title: "要训练哪些标签？",
                detail: "与图库右侧一致：左键选择，右键取消；可选择多个标签，各自独立训练和发布。",
                style: .multipleSelectionTagChips
            )
        )
    }

    func testTrainingWorkspaceAutomaticPlanSelectsOnlyEligiblePersonalTags() throws {
        let readyTagA = UUID(uuidString: "81000000-0000-4000-8000-000000000001")!
        let unreadyTag = UUID(uuidString: "82000000-0000-4000-8000-000000000002")!
        let readyTagB = UUID(uuidString: "83000000-0000-4000-8000-000000000003")!

        func overview(
            id: UUID,
            name: String,
            accepted: Int,
            isEligible: Bool
        ) -> SuggestionTagOverview {
            SuggestionTagOverview(
                id: id,
                displayName: name,
                acceptedSampleCount: accepted,
                rejectedSampleCount: 0,
                pendingSuggestionCount: 0,
                taskStatus: isEligible ? .ready : .notReady,
                checkedCount: 0,
                totalCount: nil,
                skippedCount: 0,
                missingPositiveCount: max(0, 2 - accepted),
                missingNegativeCount: 2,
                canGenerate: false,
                canUpdate: false,
                canGeneratePersonalModel: isEligible,
                canReview: false,
                canPause: false,
                canResume: false,
                canCancel: false,
                activeJobID: nil
            )
        }

        let overviews = [
            overview(id: readyTagA, name: "板栗", accepted: 2, isEligible: true),
            overview(id: unreadyTag, name: "旅行", accepted: 1, isEligible: false),
            overview(id: readyTagB, name: "猫", accepted: 8, isEligible: true),
        ]
        let plan = try XCTUnwrap(
            TrainingWorkspaceAutomaticTrainingPlan(
                method: .personalAdamW,
                overviews: overviews
            )
        )

        XCTAssertEqual(plan.tagIDs, Set([readyTagA, readyTagB]))
        XCTAssertEqual(plan.tagCount, 2)
        XCTAssertEqual(plan.buttonTitle, "自动训练全部 2 个达标标签")
        XCTAssertEqual(plan.assetIDs, [])
        XCTAssertNil(
            TrainingWorkspaceAutomaticTrainingPlan(
                method: .featureKnn,
                overviews: overviews
            )
        )
    }

    func testTrainingWorkspaceLaunchSummaryConfirmsMethodTagsAndPhotoScope() {
        let summary = TrainingWorkspaceLaunchSummary(
            method: .personalCentroid,
            tagNames: ["猫", "板栗"],
            photoScope: .selectedAssets(count: 12)
        )

        XCTAssertEqual(summary.methodText, "样本匹配模型（质心模型）")
        XCTAssertEqual(summary.tagText, "板栗、猫")
        XCTAssertEqual(summary.photoScopeText, "当前选择的 12 张照片")
        XCTAssertEqual(summary.requirementText, "每个标签至少 2 个已确认样本；无需拒绝样本")
    }

    func testTrainingWorkspaceJSONPresentationRedactsProtectedLocatorFields() throws {
        let rendered = try XCTUnwrap(
            TrainingWorkspaceJSONPresentation.pretty(
                #"{"scopeKind":"allActiveSources","path":"/protected/example.jpg","nested":{"bookmark":"secret","sampleCount":4}}"#
            )
        )

        XCTAssertTrue(rendered.contains("scopeKind"))
        XCTAssertTrue(rendered.contains("sampleCount"))
        XCTAssertFalse(rendered.contains("/protected/example.jpg"))
        XCTAssertFalse(rendered.lowercased().contains("bookmark"))
        let legacyMetrics = #"{"bestValidationLoss":0.2,"epochs":[{"validationLoss":0.3}]}"#
        XCTAssertTrue(
            try XCTUnwrap(
                TrainingWorkspaceJSONPresentation.metricsSummary(legacyMetrics)
            ).contains("切分未记录")
        )
        XCTAssertNil(
            TrainingWorkspaceJSONPresentation.safeArtifactReference(
                "/protected/model.json"
            )
        )
        XCTAssertEqual(
            TrainingWorkspaceJSONPresentation.safeArtifactReference(
                "PersonalModels/AdamWHead/v1/objects/model.json"
            ),
            "PersonalModels/AdamWHead/v1/objects/model.json"
        )
    }

    func testTrainingWorkspaceMetricCurveParsesCurrentAndLegacyEpochs() {
        let currentMetrics = #"{"epochs":[{"epoch":2,"evaluationLoss":0.31},{"epoch":1,"evaluationLoss":0.42}]}"#
        XCTAssertEqual(
            TrainingWorkspaceJSONPresentation.metricCurve(currentMetrics),
            [
                TrainingWorkspaceMetricPoint(epoch: 1, loss: 0.42),
                TrainingWorkspaceMetricPoint(epoch: 2, loss: 0.31),
            ]
        )

        let legacyMetrics = #"{"epochs":[{"epoch":1,"validationLoss":0.5},{"epoch":2,"validationLoss":0.4}]}"#
        XCTAssertEqual(
            TrainingWorkspaceJSONPresentation.metricCurve(legacyMetrics),
            [
                TrainingWorkspaceMetricPoint(epoch: 1, loss: 0.5),
                TrainingWorkspaceMetricPoint(epoch: 2, loss: 0.4),
            ]
        )
        XCTAssertTrue(
            TrainingWorkspaceJSONPresentation.metricCurve(
                #"{"epochs":[{"epoch":0,"evaluationLoss":0.2},{"epoch":1,"evaluationLoss":"bad"}]}"#
            ).isEmpty
        )
        XCTAssertTrue(TrainingWorkspaceJSONPresentation.metricCurve("{}").isEmpty)
    }

    func testTrainingWorkspaceViewRendersSelectedRunDetailWithFixtureData() async {
        let run = TrainingRunRecord(
            id: UUID(),
            method: .personalAdamW,
            state: .succeeded,
            createdAtMs: 100,
            startedAtMs: 101,
            finishedAtMs: 102,
            catalogScopeID: "fixture-scope",
            jobID: nil,
            sampleSummaryJSON: #"{"scopeKind":"resolvedSnapshot","sampleCount":4}"#,
            sampleManifestSHA256: nil,
            configJSON: #"{"maxEpochs":10}"#,
            metricsJSON: #"{"schemaVersion":1,"evaluationSplit":"trainFallback","trainSampleCount":4,"validationSampleCount":0,"epochs":[{"epoch":1,"evaluationLoss":0.42},{"epoch":2,"evaluationLoss":0.31}]}"#,
            artifactKind: "personalAdamWHead",
            artifactRef: "PersonalModels/AdamWHead/v1/objects/fixture.json",
            artifactSHA256: String(repeating: "a", count: 64),
            resultSummaryJSON: #"{"published":true}"#,
            errorCode: nil
        )
        let workspace = FakeTrainingWorkspacePort(
            runs: [run],
            slots: TrainingRunMethod.allCases.map {
                TrainingWorkspaceSlot(
                    method: $0,
                    isPublished: $0 == .personalAdamW,
                    publishedRunID: $0 == .personalAdamW ? run.id : nil,
                    artifactRef: nil
                )
            }
        )
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: UUID(),
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: []
            ),
            trainingWorkspace: workspace
        )
        await model.refreshTrainingWorkspace()

        let host = NSHostingView(
            rootView: TrainingWorkspaceView(
                model: model,
                onReturnToLibrary: {}
            )
            .frame(width: 900, height: 650)
        )
        host.layoutSubtreeIfNeeded()

        XCTAssertEqual(model.selectedTrainingRunID, run.id)
        XCTAssertGreaterThan(host.fittingSize.width, 0)
        XCTAssertGreaterThan(host.fittingSize.height, 0)
    }

    func testTrainingWorkspaceLayoutKeepsRunNavigatorCompact() {
        XCTAssertEqual(
            TrainingWorkspaceLayout.navigatorWidth(availableWidth: 1_200),
            264
        )
        XCTAssertEqual(
            TrainingWorkspaceLayout.navigatorWidth(availableWidth: 800),
            210
        )
        XCTAssertEqual(
            TrainingWorkspaceLayout.navigatorWidth(availableWidth: 400),
            168
        )
    }

    func testReviewQueueGridNavigationMovesByRowsAndColumns() async {
        let sourceID = UUID()
        let tag = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let assets = (0 ..< 8).map {
            Self.makeAsset(sourceID: sourceID, fileName: "review-\($0).jpg")
        }
        let queueItems = assets.map {
            ReviewQueueItemProjection(
                assetID: $0.assetID,
                fileName: $0.fileName,
                availability: $0.availability,
                acceptedTagCount: 0,
                rejectedTagCount: 0
            )
        }
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: assets,
                tags: [tag]
            ),
            review: FakePersonalizationReviewPort(queueItems: queueItems)
        )

        await model.enterReviewQueue(tagID: tag.id, displayName: tag.displayName)
        await model.selectAsset(assets[4].assetID)

        await model.moveReviewPrimarySelection(in: .up, columnCount: 3)
        XCTAssertEqual(model.primarySelectedAssetID, assets[1].assetID)

        await model.moveReviewPrimarySelection(in: .down, columnCount: 3)
        XCTAssertEqual(model.primarySelectedAssetID, assets[4].assetID)

        await model.moveReviewPrimarySelection(in: .left, columnCount: 3)
        XCTAssertEqual(model.primarySelectedAssetID, assets[3].assetID)

        await model.moveReviewPrimarySelection(in: .right, columnCount: 3)
        XCTAssertEqual(model.primarySelectedAssetID, assets[4].assetID)
        XCTAssertEqual(model.selectedAssetIDs.count, 1)
    }

    func testReviewQueueArrowNavigationStartsAtFirstItemWhenNothingIsSelected() async {
        let sourceID = UUID()
        let tag = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let first = Self.makeAsset(sourceID: sourceID, fileName: "first.jpg")
        let second = Self.makeAsset(sourceID: sourceID, fileName: "second.jpg")
        let queueItems = [first, second].map {
            ReviewQueueItemProjection(
                assetID: $0.assetID,
                fileName: $0.fileName,
                availability: $0.availability,
                acceptedTagCount: 0,
                rejectedTagCount: 0
            )
        }
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: [first, second],
                tags: [tag]
            ),
            review: FakePersonalizationReviewPort(queueItems: queueItems)
        )
        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.enterReviewQueue(tagID: tag.id, displayName: tag.displayName)
        XCTAssertNil(model.primarySelectedAssetID)

        await model.moveReviewPrimarySelection(in: .up, columnCount: 3)

        XCTAssertEqual(model.primarySelectedAssetID, first.assetID)
        XCTAssertEqual(model.inspectorDetail?.assetID, first.assetID)
    }

    func testReviewQueueLoadsPageFavoriteStatesInOneBatch() async {
        let sourceID = UUID()
        let tag = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let assets = (0 ..< 12).map {
            Self.makeAsset(sourceID: sourceID, fileName: "review-favorite-\($0).jpg")
        }
        let favorite = assets[5]
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: assets,
            tags: [tag],
            favoriteStates: [
                favorite.assetID: MediaFavoriteState(
                    assetID: favorite.assetID,
                    isFavorite: true,
                    photosObservedValue: nil,
                    syncStatus: .localOnly,
                    intentRevision: 1,
                    requestedAtMs: 1,
                    photosObservedModifiedAtMs: nil,
                    lastErrorCode: nil
                ),
            ]
        )
        let reviewItems = assets.map {
            ReviewQueueItemProjection(
                assetID: $0.assetID,
                fileName: $0.fileName,
                availability: $0.availability,
                acceptedTagCount: 0,
                rejectedTagCount: 0
            )
        }
        let model = LibraryWorkspaceModel(
            service: service,
            review: FakePersonalizationReviewPort(queueItems: reviewItems)
        )

        await model.enterReviewQueue(tagID: tag.id, displayName: tag.displayName)

        XCTAssertEqual(service.favoriteStateFetchCallCount, 1)
        XCTAssertTrue(model.favoriteState(for: favorite.assetID).isFavorite)
    }

    func testReviewQueueGridNavigationLoadsNextPageBeforeMovingDown() async {
        let sourceID = UUID()
        let tag = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let assets = (0 ..< 6).map {
            Self.makeAsset(sourceID: sourceID, fileName: "review-\($0).jpg")
        }
        let queueItems = assets.map {
            ReviewQueueItemProjection(
                assetID: $0.assetID,
                fileName: $0.fileName,
                availability: $0.availability,
                acceptedTagCount: 0,
                rejectedTagCount: 0
            )
        }
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: assets,
                tags: [tag]
            ),
            review: FakePersonalizationReviewPort(
                queueItems: queueItems,
                queuePageSize: 4
            )
        )

        await model.enterReviewQueue(tagID: tag.id, displayName: tag.displayName)
        XCTAssertEqual(model.reviewQueueItems.map(\.assetID), Array(assets.prefix(4)).map(\.assetID))
        await model.selectAsset(assets[2].assetID)

        await model.moveReviewPrimarySelection(in: .down, columnCount: 3)

        XCTAssertEqual(model.primarySelectedAssetID, assets[5].assetID)
        XCTAssertEqual(model.reviewQueueItems.map(\.assetID), assets.map(\.assetID))
    }

    func testReviewDecisionFromMiddleOfQueueSelectsNextOriginalItem() async {
        let sourceID = UUID()
        let tag = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let assets = (0 ..< 5).map { Self.makeAsset(sourceID: sourceID, fileName: "item-\($0).jpg") }
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: assets,
            tags: [tag]
        )
        let review = FakePersonalizationReviewPort(
            queueItems: assets.map {
                ReviewQueueItemProjection(
                    assetID: $0.assetID,
                    fileName: $0.fileName,
                    availability: $0.availability,
                    acceptedTagCount: 0,
                    rejectedTagCount: 0
                )
            }
        )
        review.decidedAssetIDsProvider = { [weak service] tagID in
            service?.decidedAssetIDs(tagID: tagID) ?? []
        }
        let model = LibraryWorkspaceModel(service: service, review: review)

        await model.enterReviewQueue(tagID: tag.id, displayName: tag.displayName)
        let originalOrder = model.reviewQueueItems.map(\.assetID)
        await model.openSinglePhotoView(assetID: assets[2].assetID)
        await model.applyReviewDecision(action: .reject)

        XCTAssertEqual(model.reviewQueueItems.map(\.assetID), originalOrder.filter { $0 != assets[2].assetID })
        XCTAssertEqual(model.selectedAssetIDs, [assets[3].assetID])
        XCTAssertTrue(model.isSinglePhotoPresented)
        XCTAssertEqual(model.singlePhotoNavigation?.fileName, "item-3.jpg")
    }

    func testGridReviewDecisionKeepsLoadedQueueStableWithoutReloadingPageOne() async {
        let sourceID = UUID()
        let tag = TagListItem(id: UUID(), displayName: "Snow Leopard", state: .active)
        let assets = (0 ..< 8).map {
            Self.makeAsset(sourceID: sourceID, fileName: "item-\($0).jpg")
        }
        let queueItems = assets.map {
            ReviewQueueItemProjection(
                assetID: $0.assetID,
                fileName: $0.fileName,
                availability: $0.availability,
                acceptedTagCount: 0,
                rejectedTagCount: 0
            )
        }
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: assets,
            tags: [tag]
        )
        let review = FakePersonalizationReviewPort(queueItems: queueItems)
        review.decidedAssetIDsProvider = { [weak service] tagID in
            service?.decidedAssetIDs(tagID: tagID) ?? []
        }
        let model = LibraryWorkspaceModel(service: service, review: review)

        await model.enterReviewQueue(tagID: tag.id, displayName: tag.displayName)
        await model.selectReviewItem(queueItems[4].id)
        XCTAssertEqual(review.queueFetchCallCount, 1)

        await model.applyReviewDecision(action: .accept)

        XCTAssertEqual(review.queueFetchCallCount, 1)
        XCTAssertEqual(
            model.reviewQueueItems.map(\.id),
            queueItems.filter { $0.id != queueItems[4].id }.map(\.id)
        )
        XCTAssertEqual(
            Array(model.reviewQueueItems.prefix(4)).map(\.id),
            Array(queueItems.prefix(4)).map(\.id)
        )
        XCTAssertEqual(model.selectedReviewItemID, queueItems[5].id)
        XCTAssertFalse(model.isSinglePhotoPresented)
    }

    func testReviewDecisionOnLastQueueItemReturnsFromSinglePhoto() async {
        let sourceID = UUID()
        let tag = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let asset = Self.makeAsset(sourceID: sourceID, fileName: "last.jpg")
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: [asset],
            tags: [tag]
        )
        let review = FakePersonalizationReviewPort(
            queueItems: [
                ReviewQueueItemProjection(
                    assetID: asset.assetID,
                    fileName: asset.fileName,
                    availability: asset.availability,
                    acceptedTagCount: 0,
                    rejectedTagCount: 0
                ),
            ]
        )
        review.decidedAssetIDsProvider = { [weak service] tagID in
            service?.decidedAssetIDs(tagID: tagID) ?? []
        }
        let model = LibraryWorkspaceModel(service: service, review: review)

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.enterReviewQueue(tagID: tag.id, displayName: tag.displayName)
        await model.openSinglePhotoView(assetID: asset.assetID)

        await model.applyReviewDecision(action: .accept)

        XCTAssertTrue(model.reviewQueueItems.isEmpty)
        XCTAssertTrue(model.selectedAssetIDs.isEmpty)
        XCTAssertNil(model.inspectorDetail)
        XCTAssertFalse(model.isSinglePhotoPresented)
        XCTAssertNil(model.singlePhotoNavigation)
    }

    func testInspectorClearsSuggestionsWhenMultiSelect() async {
        let sourceID = UUID()
        let first = Self.makeAsset(sourceID: sourceID, fileName: "first.jpg")
        let second = Self.makeAsset(sourceID: sourceID, fileName: "second.jpg")
        let tag = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [first, second],
            tags: [tag]
        )
        let review = FakePersonalizationReviewPort(
            pendingByAsset: [
                first.assetID: [AssetPendingSuggestion(tagID: tag.id, displayName: tag.displayName)],
            ]
        )
        let model = LibraryWorkspaceModel(service: service, review: review)

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAsset(first.assetID)
        XCTAssertEqual(model.assetPendingSuggestions.map(\.tagID), [tag.id])

        await model.selectAsset(second.assetID, additive: true)
        XCTAssertTrue(model.assetPendingSuggestions.isEmpty)
    }

    func testApplyReviewDecisionIgnoredOutsideReviewQueue() async {
        let sourceID = UUID()
        let asset = Self.makeAsset(sourceID: sourceID)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [asset]
        )
        let model = LibraryWorkspaceModel(service: service, review: FakePersonalizationReviewPort())

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.selectAsset(asset.assetID)
        await model.applyReviewDecision(action: .accept)

        XCTAssertEqual(service.mutateTagCallCount, 0)
    }

    func testConfirmSuggestionEnqueueReturnsWithoutDrainingJobs() async {
        let sourceID = UUID()
        let tag = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [Self.makeAsset(sourceID: sourceID)],
            tags: [tag],
            startsConnected: true
        )
        let review = FakePersonalizationReviewPort(
            overviews: [
                SuggestionTagOverview(
                    id: tag.id,
                    displayName: tag.displayName,
                    acceptedSampleCount: 4,
                    rejectedSampleCount: 4,
                    pendingSuggestionCount: 0,
                    taskStatus: .ready,
                    checkedCount: 0,
                    totalCount: nil,
                    skippedCount: 0,
                    missingPositiveCount: 0,
                    missingNegativeCount: 0,
                    canGenerate: true,
                    canUpdate: false,
                    canGeneratePersonalModel: true,
                    canReview: false,
                    canPause: false,
                    canResume: false,
                    canCancel: false,
                    activeJobID: nil
                ),
            ],
            blocksRunPendingJobs: true
        )
        let model = LibraryWorkspaceModel(service: service, review: review)

        await model.start()
        await model.connectFolder()
        await waitForCatalogScanToFinish(model)
        await model.refreshReviewState()
        _ = await model.enqueueSuggestions(tagID: tag.id, mode: .generate)
        let start = ContinuousClock.now
        let confirmed = await model.confirmPendingSuggestionEnqueue()
        let elapsed = start.duration(to: .now)
        XCTAssertTrue(confirmed)
        XCTAssertLessThan(elapsed, .seconds(1))
        XCTAssertEqual(review.enqueueCallCount, 1)
        for _ in 0 ..< 100 where review.runPendingJobsCallCount == 0 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(review.runPendingJobsCallCount, 1)
        review.releaseBlockedPendingJobs()
        for _ in 0 ..< 40 where PersonalizationSuggestionRunner.isWorkerInFlight {
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertFalse(PersonalizationSuggestionRunner.isWorkerInFlight)
    }

    func testFeatureSuggestionCompletionNoticeUsesPersistedThresholdCounts() async {
        let sourceID = UUID()
        let tag = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [],
            tags: [tag],
            startsConnected: true
        )
        let review = FakePersonalizationReviewPort(
            overviews: [
                SuggestionTagOverview(
                    id: tag.id,
                    displayName: tag.displayName,
                    acceptedSampleCount: 4,
                    rejectedSampleCount: 4,
                    pendingSuggestionCount: 0,
                    taskStatus: .ready,
                    checkedCount: 0,
                    totalCount: nil,
                    skippedCount: 0,
                    missingPositiveCount: 0,
                    missingNegativeCount: 0,
                    canGenerate: true,
                    canUpdate: false,
                    canGeneratePersonalModel: true,
                    canReview: false,
                    canPause: false,
                    canResume: false,
                    canCancel: false,
                    activeJobID: nil
                ),
            ],
            featureCompletion: (candidates: 12, aboveThreshold: 4, skipped: 3)
        )
        let model = LibraryWorkspaceModel(service: service, review: review)

        await model.start()
        model.requestEnqueueSuggestions(
            tagID: tag.id,
            displayName: tag.displayName,
            mode: .generate
        )
        let confirmed = await model.confirmPendingSuggestionEnqueue()
        XCTAssertTrue(confirmed)
        for _ in 0 ..< 100 where model.notice == nil {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(
            model.notice,
            .featureKnnSuggestionsCompleted(
                tagName: "Family",
                candidates: 12,
                aboveThreshold: 4,
                reviewable: 0,
                skipped: 3
            )
        )
    }

    func testFeatureSuggestionCompletionOpensReviewQueueFromOverview() async {
        let sourceID = UUID()
        let tag = TagListItem(id: UUID(), displayName: "Family", state: .active)
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(id: sourceID, displayName: "Fixture", state: .active),
            reconciledItems: [],
            tags: [tag],
            startsConnected: true
        )
        let review = FakePersonalizationReviewPort(
            overviews: [
                SuggestionTagOverview(
                    id: tag.id,
                    displayName: tag.displayName,
                    acceptedSampleCount: 4,
                    rejectedSampleCount: 4,
                    pendingSuggestionCount: 4,
                    taskStatus: .ready,
                    checkedCount: 0,
                    totalCount: nil,
                    skippedCount: 0,
                    missingPositiveCount: 0,
                    missingNegativeCount: 0,
                    canGenerate: true,
                    canUpdate: false,
                    canGeneratePersonalModel: true,
                    canReview: true,
                    canPause: false,
                    canResume: false,
                    canCancel: false,
                    activeJobID: nil
                ),
            ],
            featureCompletion: (candidates: 12, aboveThreshold: 4, skipped: 3)
        )
        let model = LibraryWorkspaceModel(service: service, review: review)

        await model.start()
        await model.enterReviewOverview()
        model.requestEnqueueSuggestions(
            tagID: tag.id,
            displayName: tag.displayName,
            mode: .generate
        )
        let confirmed = await model.confirmPendingSuggestionEnqueue()
        XCTAssertTrue(confirmed)
        for _ in 0 ..< 100 where model.reviewMode != .tagQueue(tagID: tag.id, displayName: tag.displayName) {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(model.reviewMode, .tagQueue(tagID: tag.id, displayName: tag.displayName))
    }

    func testPersonalModelSuggestionEnqueueStaysInOverviewWhilePersistentJobRuns() async {
        let sourceID = UUID()
        let tagID = UUID(uuidString: "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee")!
        let candidates = (0..<3).map { index in
            PersonalSuggestionCandidate(
                assetID: UUID(),
                contentRevision: index + 1
            )
        }
        let capability = PersonalModelSuggestionCapability(
            target: PersonalModelSuggestionTarget(
                catalogScopeID: "catalog-fixture",
                bundleID: AppPersonalSuggestionCapabilityMapper.bundleID,
                bundleRevision: String(repeating: "a", count: 64),
                provider: "dinov2",
                modelID: "facebook/dinov2-small",
                modelRevision: "fixture",
                preprocessingRevision: "fixture",
                elementCount: 1,
                labelVocabularyRevision: String(repeating: "b", count: 64),
                weightsSHA256: String(repeating: "c", count: 64),
                policyRevision: AppPersonalSuggestionCapabilityMapper.policyRevision
            ),
            tagIDs: [tagID]
        )
        let hits = [
            AppPersonalTagLibrarySuggestionHit(candidate: candidates[0], score: 3.0),
            AppPersonalTagLibrarySuggestionHit(candidate: candidates[1], score: 2.0),
        ]
        let overview = SuggestionTagOverview(
            id: tagID,
            displayName: "Family",
            acceptedSampleCount: 4,
            rejectedSampleCount: 0,
            pendingSuggestionCount: 0,
            taskStatus: .ready,
            checkedCount: 0,
            totalCount: nil,
            skippedCount: 0,
            missingPositiveCount: 0,
            missingNegativeCount: 2,
            canGenerate: false,
            canUpdate: false,
            canGeneratePersonalModel: true,
            canReview: false,
            canPause: false,
            canResume: false,
            canCancel: false,
            activeJobID: nil
        )
        let service = FakeLibraryWorkspaceService(
            connectedSource: LibrarySourceSummary(
                id: sourceID,
                displayName: "Fixture",
                state: .active
            ),
            reconciledItems: candidates.map {
                Self.makeAsset(sourceID: sourceID, assetID: $0.assetID, fileName: "\($0.assetID.uuidString).png")
            },
            tags: [TagListItem(id: tagID, displayName: "Family", state: .active)],
            startsConnected: true,
            previewData: Data("tag-library-preview".utf8)
        )
        let review = FakePersonalizationReviewPort(
            overviews: [overview],
            personalCandidates: candidates
        )
        let suggester = FakeAppPersonalTagLibrarySuggester(
            batch: AppPersonalTagLibrarySuggestionBatch(
                tagID: tagID,
                capability: capability,
                hits: hits,
                checkedCount: candidates.count,
                aboveThresholdCount: 2,
                skippedCount: 0
            )
        )
        let model = LibraryWorkspaceModel(
            service: service,
            review: review,
            selectedAssetEmbeddingCache: FakeSelectedAssetEmbeddingCache(),
            appPersonalSampleSuggester: FakeAppPersonalSampleSuggester(
                batch: AppPersonalSampleSuggestionBatch(
                    capability: capability,
                    results: [],
                    skippedCount: 0
                )
            ),
            appPersonalTagLibrarySuggester: suggester
        )

        await model.start()
        await model.refreshReviewState()
        await model.enterReviewOverview()
        model.requestEnqueueSuggestions(
            tagID: tagID,
            displayName: "Family",
            mode: .generate,
            method: .personalModel
        )
        let confirmed = await model.confirmPendingSuggestionEnqueue()

        XCTAssertTrue(confirmed)
        XCTAssertEqual(model.reviewMode, .overview)
        if case .waiting = model.personalLibrarySuggestionState {
            // Expected: the review queue is opened only after durable results exist.
        } else {
            XCTFail("Expected a waiting persistent personal-library job")
        }
    }

    func testConfirmSuggestionEnqueueUsesCapturedConfirmationAfterDialogDismissal() async throws {
        let review = FakePersonalizationReviewPort()
        let sourceID = UUID()
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: [],
                startsConnected: true
            ),
            review: review
        )
        let tagID = UUID()

        await model.start()

        model.requestEnqueueSuggestions(
            tagID: tagID,
            displayName: "Family",
            mode: .generate
        )
        let captured = try XCTUnwrap(model.pendingSuggestionConfirmation)
        XCTAssertEqual(captured.selectedSourceIDs, [sourceID])
        model.cancelPendingSuggestionEnqueue()

        let confirmed = await model.confirmPendingSuggestionEnqueue(captured)

        XCTAssertTrue(confirmed)
        XCTAssertEqual(review.enqueueCallCount, 1)
        XCTAssertEqual(review.lastEnqueuedSourceIDs, [sourceID])
    }

    func testReviewSourceFilterIsPassedToPendingCountsAndQueue() async throws {
        let tagID = UUID()
        let review = FakePersonalizationReviewPort(
            overviews: [
                SuggestionTagOverview(
                    id: tagID,
                    displayName: "Family",
                    acceptedSampleCount: 4,
                    rejectedSampleCount: 4,
                    pendingSuggestionCount: 2,
                    taskStatus: .completed,
                    checkedCount: 0,
                    totalCount: nil,
                    skippedCount: 0,
                    missingPositiveCount: 0,
                    missingNegativeCount: 0,
                    canGenerate: false,
                    canUpdate: true,
                    canGeneratePersonalModel: true,
                    canReview: true,
                    canPause: false,
                    canResume: false,
                    canCancel: false,
                    activeJobID: nil
                ),
            ]
        )
        let sourceID = UUID()
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: [],
                startsConnected: true
            ),
            review: review
        )
        await model.start()

        await model.refreshReviewState()
        XCTAssertNil(review.lastPendingCountSourceIDs)
        XCTAssertNil(review.lastOverviewSourceIDs)

        await model.setReviewSourceIncluded(sourceID, false)
        XCTAssertEqual(review.lastPendingCountSourceIDs, [])
        XCTAssertEqual(review.lastOverviewSourceIDs, [])

        await model.enterReviewQueue(tagID: tagID, displayName: "Family")
        XCTAssertEqual(review.lastQueueSourceIDs, [])

        await model.selectAllReviewSources()
        XCTAssertNil(review.lastPendingCountSourceIDs)
    }

    private func waitForCatalogScanToFinish(_ model: LibraryWorkspaceModel) async {
        for _ in 0 ..< 10_000 {
            if !model.isCatalogScanning { return }
            await Task.yield()
        }
        XCTFail("catalog scan did not finish")
    }

    private func waitForCatalogProgress(
        _ progress: CatalogReconcileProgress,
        model: LibraryWorkspaceModel
    ) async {
        for _ in 0 ..< 10_000 {
            if model.catalogReconcileProgress == progress { return }
            await Task.yield()
        }
        XCTFail("catalog progress did not publish")
    }

    private func waitForItems(_ assetIDs: [UUID], model: LibraryWorkspaceModel) async {
        for _ in 0 ..< 10_000 {
            if model.items.map(\.assetID) == assetIDs { return }
            await Task.yield()
        }
        XCTFail("catalog items did not publish")
    }

    private func waitForVideoHoverPlayback(
        _ assetID: UUID,
        model: LibraryWorkspaceModel
    ) async {
        for _ in 0 ..< 10_000 {
            if model.videoHoverPlayback?.assetID == assetID { return }
            await Task.yield()
        }
        XCTFail("video hover playback did not start")
    }

    private func waitForVideoHoverFailure(
        _ assetID: UUID,
        model: LibraryWorkspaceModel
    ) async {
        for _ in 0 ..< 10_000 {
            if model.videoHoverPlayback?.assetID == assetID,
               model.videoHoverPlayback?.didFail == true
            {
                return
            }
            await Task.yield()
        }
        XCTFail("video hover playback did not report failure")
    }

    private func waitForCloudPreviewState(
        _ expected: CloudPreviewPresentationState,
        model: LibraryWorkspaceModel
    ) async {
        for _ in 0 ..< 10_000 {
            if model.cloudPreviewState == expected { return }
            await Task.yield()
        }
        XCTFail("cloud preview state did not become \(expected)")
    }

    private func waitForAssetPageFetchToBlock(_ service: FakeLibraryWorkspaceService) async {
        for _ in 0 ..< 10_000 {
            if service.hasStartedBlockedAssetPageFetch { return }
            await Task.yield()
        }
        XCTFail("asset page fetch did not block")
    }

    private static func makeStandardRuntime(
        client: any LocalModelSuggestionClient
    ) -> LocalModelSuggestionRuntime {
        LocalModelSuggestionRuntime(
            client: client,
            catalogScopeID: "catalog-fixture"
        )
    }

    private static func makePersonalCapability(
        tagIDs: [UUID],
        catalogScopeID: String = "catalog-fixture"
    ) -> PersonalModelSuggestionCapability {
        PersonalModelSuggestionCapability(
            target: PersonalModelSuggestionTarget(
                catalogScopeID: catalogScopeID,
                bundleID: PersonalSuggestionMethod.linearHeadBundleID,
                bundleRevision: "bundle-v1",
                provider: "dinov2",
                modelID: "facebook/dinov2-small",
                modelRevision: "model-v1",
                preprocessingRevision: "preprocessing-v1",
                elementCount: 384,
                labelVocabularyRevision: String(repeating: "b", count: 64),
                weightsSHA256: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                policyRevision: "personal-policy-v1"
            ),
            tagIDs: tagIDs
        )
    }

    private static func isLowercaseSHA256(_ value: String) -> Bool {
        value.count == 64 && value.allSatisfy { ("0" ... "9").contains(String($0))
            || ("a" ... "f").contains(String($0))
        }
    }

    private static func makePersonalTrainingDecisions(
        tagID: UUID,
        assetIDs: [UUID]
    ) -> [PersonalTrainingDecision] {
        precondition(assetIDs.count == 4)
        return assetIDs.enumerated().map { index, assetID in
            PersonalTrainingDecision(
                assetID: assetID,
                contentRevision: 1,
                tagID: tagID,
                state: index < 2 ? .manualAccepted : .manualRejected
            )
        }
    }

    private static func makeStandardSuggestion(
        recommendedState: ModelSuggestionRecommendedState
    ) -> LocalModelSuggestion {
        LocalModelSuggestion(
            track: .standard,
            conceptID: "scene.water",
            tagID: nil,
            score: 0.9,
            recommendedState: recommendedState,
            catalogScopeID: nil,
            bundleID: nil,
            bundleRevision: nil,
            standardPackID: "imageall-public-fixture",
            standardPackRevision: "pack-v1",
            provider: "rgb-linear",
            modelID: "imageall/fixture-scene-linear",
            modelRevision: "model-v1",
            preprocessingRevision: "rgb-channel-mean-v1",
            elementCount: nil,
            labelVocabularyRevision: nil,
            weightsSHA256: nil,
            ontologyID: "imageall-public-fixture",
            ontologyRevision: "ontology-v1",
            mappingRevision: "mapping-v1",
            policyRevision: "policy-v1"
        )
    }

    private static func makePersonalSuggestion(
        tagID: UUID,
        bundleRevision: String = "bundle-v1"
    ) -> LocalModelSuggestion {
        LocalModelSuggestion(
            track: .personal,
            conceptID: nil,
            tagID: tagID,
            score: 1.25,
            recommendedState: .suggested,
            catalogScopeID: "catalog-fixture",
            bundleID: PersonalSuggestionMethod.linearHeadBundleID,
            bundleRevision: bundleRevision,
            standardPackID: nil,
            standardPackRevision: nil,
            provider: "dinov2",
            modelID: "facebook/dinov2-small",
            modelRevision: "model-v1",
            preprocessingRevision: "preprocessing-v1",
            elementCount: 384,
            labelVocabularyRevision: String(repeating: "b", count: 64),
            weightsSHA256: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            ontologyID: nil,
            ontologyRevision: nil,
            mappingRevision: nil,
            policyRevision: "personal-policy-v1"
        )
    }

    private func makeLibrarySlimmingPreviewHarness(
        memberCount: Int = 3,
        recycle: FakeLibrarySlimmingRecyclePort? = nil
    ) async -> (
        model: LibraryWorkspaceModel,
        members: [AssetGridItemProjection],
        cluster: SlimmingCluster
    ) {
        let sourceID = UUID()
        let members = (0 ..< memberCount).map {
            Self.makeAsset(sourceID: sourceID, fileName: "preview-\($0).jpg")
        }
        let cluster = SlimmingCluster(
            id: UUID(),
            kind: .nearDuplicateScene,
            memberAssetIDs: members.map(\.assetID),
            representativeAssetID: members[0].assetID,
            score: 0.95,
            modelIdentity: .featurePrintOnly
        )
        let scan = StubLibrarySlimmingScanPort()
        scan.seedClusters = [cluster]
        let model = LibraryWorkspaceModel(
            service: FakeLibraryWorkspaceService(
                connectedSource: LibrarySourceSummary(
                    id: sourceID,
                    displayName: "Fixture",
                    state: .active
                ),
                reconciledItems: members,
                initialItems: members,
                startsConnected: true,
                hasPendingCatalogReconcileJobs: false
            ),
            librarySlimming: scan,
            librarySlimmingRecycle: recycle,
            idlePrewarmInstallEventMonitor: false
        )
        await model.start()
        await model.selectAssets(Set(members.map(\.assetID)))
        await model.findLibrarySlimmingFromSelection()
        await model.analyzeLibrarySlimming(mode: .seeds)
        model.selectLibrarySlimmingCluster(cluster.id)
        return (model, members, cluster)
    }

    private static func makeAsset(
        sourceID: UUID,
        assetID: UUID = UUID(),
        fileName: String = "sample.jpg",
        relativePath: String? = nil,
        mediaType: String = "public.jpeg",
        mediaKind: MediaKind = .image,
        durationMs: Int64? = nil,
        contentRevision: Int = 1,
        availability: AssetAvailability = .available,
        sourceDisplayName: String = "Fixture"
    ) -> AssetGridItemProjection {
        AssetGridItemProjection(
            assetID: assetID,
            sourceID: sourceID,
            sourceDisplayName: sourceDisplayName,
            sourceState: .active,
            relativePath: relativePath ?? fileName,
            fileName: fileName,
            mediaKind: mediaKind,
            mediaType: mediaType,
            durationMs: durationMs,
            mediaCreatedAtMs: 1,
            mediaModifiedAtMs: 1,
            width: 32,
            height: 32,
            availability: availability,
            contentRevision: contentRevision,
            acceptedTagCount: 0,
            rejectedTagCount: 0
        )
    }
}

final class WorldMapSpikeTests: XCTestCase {
    func testDemoClustersAreDeterministicUniqueAndGeographicallyBounded() throws {
        let first = WorldMapDemoData.clusters(count: 1_000)
        let second = WorldMapDemoData.clusters(count: 1_000)

        XCTAssertEqual(first, second)
        XCTAssertEqual(first.count, 1_000)
        XCTAssertEqual(Set(first.map(\.id)).count, 1_000)
        XCTAssertTrue(first.allSatisfy { (-90 ... 90).contains($0.latitude) })
        XCTAssertTrue(first.allSatisfy { (-180 ... 180).contains($0.longitude) })
        XCTAssertTrue(first.allSatisfy { $0.photoCount > 0 })
        XCTAssertTrue(first.allSatisfy { $0.gpsCount + $0.tagCount == $0.photoCount })
    }

    func testBridgeDecodesReadyCameraAndClusterEvents() throws {
        XCTAssertEqual(
            try WorldMapBridgeDecoder.decode(
                data: Data(#"{"type":"ready","webgl2Available":true}"#.utf8)
            ),
            .ready(webGL2Available: true)
        )

        XCTAssertEqual(
            try WorldMapBridgeDecoder.decode(
                data: Data(
                    #"{"type":"cameraChanged","viewport":{"west":-12.5,"south":20,"east":45.25,"north":70,"centerLongitude":16.4,"centerLatitude":46.2,"zoom":4.5,"bearing":22,"pitch":58}}"#.utf8
                )
            ),
            .cameraChanged(
                WorldMapViewport(
                    west: -12.5,
                    south: 20,
                    east: 45.25,
                    north: 70,
                    centerLongitude: 16.4,
                    centerLatitude: 46.2,
                    zoom: 4.5,
                    bearing: 22,
                    pitch: 58
                )
            )
        )

        XCTAssertEqual(
            try WorldMapBridgeDecoder.decode(
                data: Data(#"{"type":"clusterClicked","clusterID":"demo-0042"}"#.utf8)
            ),
            .clusterClicked(id: "demo-0042")
        )
    }

    func testBridgeRejectsUnknownOrIncompleteEvents() {
        XCTAssertThrowsError(
            try WorldMapBridgeDecoder.decode(
                data: Data(#"{"type":"clusterClicked"}"#.utf8)
            )
        )
        XCTAssertThrowsError(
            try WorldMapBridgeDecoder.decode(
                data: Data(#"{"type":"surprise"}"#.utf8)
            )
        )
    }
}

final class WorldMapCatalogS1Tests: XCTestCase {
    func testCancellingViewportReadLeavesTheCatalogAvailableForTheNextScope() async throws {
        let database = try CatalogDatabase.open(at: makeTempDatabaseURL())
        let repository = GRDBWorldMapCatalogRepository(database: database)
        let sourceID = UUID(), photo = UUID(), video = UUID()
        try await database.pool.write { db in
            try Self.seedSource(db, id: sourceID)
            try Self.seedAsset(db, id: photo, sourceID: sourceID, index: 0)
            try Self.seedAsset(db, id: video, sourceID: sourceID, index: 1)
            try db.execute(sql: "UPDATE asset SET media_kind = 'video' WHERE id = ?",
                           arguments: [video.uuidString.lowercased()])
            try Self.seedLocation(db, assetID: photo, latitude: 3, longitude: 179, sourceKind: "embeddedGPS")
            try Self.seedLocation(db, assetID: video, latitude: 4, longitude: -179, sourceKind: "embeddedGPS")
        }

        let started = expectation(description: "viewport SQLite statement started")
        let resumeRead = DispatchSemaphore(value: 0)
        try await database.pool.read { db in
            db.trace { event in
                if case let .statement(statement) = event, statement.sql.hasPrefix("WITH bucketed") {
                    started.fulfill()
                    _ = resumeRead.wait(timeout: .now() + 6)
                }
            }
        }
        let read = Task { try await repository.loadSnapshot(query: .global) }
        await fulfillment(of: [started], timeout: 5)
        read.cancel()
        resumeRead.signal()
        do {
            _ = try await read.value
            XCTFail("Cancelled viewport read completed successfully")
        } catch is CancellationError {
            // GRDB must release the interrupted reader before the next scope.
        }
        try await database.pool.read { $0.trace(options: []) }

        let videoQuery = WorldMapCatalogQuery(
            bounds: WorldMapCatalogBounds(west: 177, south: 2, east: 183, north: 6), mediaScope: .videos
        )
        let next = try await repository.loadSnapshot(query: videoQuery)
        XCTAssertEqual(next, try repository.fetchSnapshot(query: videoQuery))
        XCTAssertEqual(next.eligiblePhotoCount, 1)
        XCTAssertEqual(next.clusters.first?.longitude, -179)
    }

    func testWorldMapSnapshotCacheRestoresProcessedGlobalSnapshotAcrossInstances() throws {
        let cachesDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("imageall-world-map-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cachesDirectory) }
        let snapshot = Self.cacheFixtureSnapshot()

        let firstSession = WorldMapSnapshotCache(cachesDirectory: cachesDirectory)
        XCTAssertNil(firstSession.snapshot(for: .global))
        firstSession.store(snapshot, for: .global)

        let nextSession = WorldMapSnapshotCache(cachesDirectory: cachesDirectory)
        XCTAssertEqual(nextSession.snapshot(for: .global), snapshot)
    }

    func testWorldMapReusesRevisitedViewsOnlyWithinTheSameCatalogVersion() throws {
        let url = try makeTempDatabaseURL()
        let database = try CatalogDatabase.open(at: url)
        let cacheRoot = url.deletingLastPathComponent()
        let sourceID = UUID()
        let assetID = UUID()
        try database.pool.write { db in
            try Self.seedSource(db, id: sourceID)
            try Self.seedAsset(db, id: assetID, sourceID: sourceID, index: 0)
            try Self.seedLocation(db, assetID: assetID, latitude: 3, longitude: 179, sourceKind: "embeddedGPS")
        }

        let cache = WorldMapSnapshotCache(cachesDirectory: cacheRoot)
        let repo = GRDBWorldMapCatalogRepository(database: database, snapshotCache: cache)
        let viewport = WorldMapCatalogQuery(
            bounds: WorldMapCatalogBounds(west: 177, south: 2, east: 180, north: 6)
        )
        let aggregates = CatalogSQLStatementCounter()
        try database.pool.read { db in
            db.trace { event in
                if case let .statement(statement) = event, statement.sql.hasPrefix("WITH bucketed") {
                    aggregates.increment()
                }
            }
        }
        defer { try? database.pool.read { $0.trace(options: []) } }

        let global = try repo.fetchSnapshot(query: .global)
        let initial = try repo.fetchSnapshot(query: viewport)
        XCTAssertEqual(initial.clusters.first?.longitude, 179)
        XCTAssertEqual(try repo.fetchSnapshot(query: .global), global)
        XCTAssertEqual(try repo.fetchSnapshot(query: viewport), initial)
        XCTAssertEqual(aggregates.value, 2)

        try database.pool.write { db in
            try db.execute(sql: "UPDATE asset_location SET longitude = 178.5 WHERE asset_id = ?",
                           arguments: [assetID.uuidString.lowercased()])
        }
        let changed = try repo.fetchSnapshot(query: viewport)
        XCTAssertEqual(changed.clusters.first?.longitude, 178.5)
        XCTAssertEqual(changed.locatedPhotoCount, 1)
        XCTAssertEqual(try repo.fetchSnapshot(query: viewport), changed)
        XCTAssertEqual(aggregates.value, 3)

        let reopenedCache = WorldMapSnapshotCache(cachesDirectory: cacheRoot)
        XCTAssertEqual(reopenedCache.snapshot(for: .global), global)
        let reopened = GRDBWorldMapCatalogRepository(database: database, snapshotCache: reopenedCache)
        XCTAssertEqual(try reopened.fetchSnapshot(query: .global).clusters.first?.longitude, 178.5)
        XCTAssertEqual(aggregates.value, 4)
    }

    func testWorldMapSnapshotCacheIgnoresCorruptPersistentPayload() throws {
        let cachesDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("imageall-world-map-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cachesDirectory) }
        let cacheDirectory = cachesDirectory
            .appendingPathComponent("WorldMap", isDirectory: true)
            .appendingPathComponent("v1", isDirectory: true)
        try FileManager.default.createDirectory(
            at: cacheDirectory,
            withIntermediateDirectories: true
        )
        try Data("not a world map snapshot".utf8).write(
            to: cacheDirectory.appendingPathComponent("global-snapshot.json")
        )

        let cache = WorldMapSnapshotCache(cachesDirectory: cachesDirectory)

        XCTAssertNil(cache.snapshot(for: .global))
    }

    func testWorldMapSnapshotCacheNeverFollowsSnapshotSymlink() throws {
        let cachesDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("imageall-world-map-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cachesDirectory) }
        let cacheDirectory = cachesDirectory
            .appendingPathComponent("WorldMap", isDirectory: true)
            .appendingPathComponent("v1", isDirectory: true)
        try FileManager.default.createDirectory(
            at: cacheDirectory,
            withIntermediateDirectories: true
        )
        let sentinel = Data("must remain untouched".utf8)
        let targetURL = cachesDirectory.appendingPathComponent("sentinel.json")
        try sentinel.write(to: targetURL)
        try FileManager.default.createSymbolicLink(
            at: cacheDirectory.appendingPathComponent("global-snapshot.json"),
            withDestinationURL: targetURL
        )

        let cache = WorldMapSnapshotCache(cachesDirectory: cachesDirectory)
        XCTAssertNil(cache.snapshot(for: .global))
        cache.store(Self.cacheFixtureSnapshot(), for: .global)

        XCTAssertEqual(try Data(contentsOf: targetURL), sentinel)
    }

    func testLocationBackfillStatusIsReadOnlyAndReportsPerSourceCoverage() throws {
        let database = try CatalogDatabase.open(at: makeTempDatabaseURL())
        let sourceID = UUID()
        let gpsAssetID = UUID()
        let checkedWithoutGPSAssetID = UUID()
        let uncheckedAssetID = UUID()
        try database.pool.write { db in
            try Self.seedSource(db, id: sourceID)
            try Self.seedAsset(db, id: gpsAssetID, sourceID: sourceID, index: 0)
            try Self.seedAsset(db, id: checkedWithoutGPSAssetID, sourceID: sourceID, index: 1)
            try Self.seedAsset(db, id: uncheckedAssetID, sourceID: sourceID, index: 2)
            try Self.seedLocation(
                db,
                assetID: gpsAssetID,
                latitude: 30.2741,
                longitude: 120.1551,
                sourceKind: "embeddedGPS"
            )
            try Self.seedLocation(
                db,
                assetID: checkedWithoutGPSAssetID,
                latitude: nil,
                longitude: nil,
                sourceKind: "none"
            )
        }

        let snapshots = try GRDBWorldMapLocationBackfillRepository(database: database)
            .fetchSnapshots()
        let snapshot = try XCTUnwrap(snapshots.first)
        let jobCount = try database.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM job") ?? -1
        }

        XCTAssertEqual(snapshots.count, 1)
        XCTAssertEqual(snapshot.sourceID, sourceID)
        XCTAssertEqual(snapshot.phase, .ready)
        XCTAssertEqual(snapshot.totalPhotoCount, 3)
        XCTAssertEqual(snapshot.inspectedPhotoCount, 2)
        XCTAssertEqual(snapshot.locatedPhotoCount, 1)
        XCTAssertTrue(snapshot.canStart)
        XCTAssertFalse(snapshot.canCancel)
        XCTAssertEqual(jobCount, 0, "reading backfill status must never enqueue a scan")
    }

    func testVideoOnlyBackfillRechecksLegacyUnknownGPSAndStopsAfterCurrentInspection() throws {
        let database = try CatalogDatabase.open(at: makeTempDatabaseURL())
        let sourceID = UUID(), assetID = UUID(), jobID = UUID()
        try database.pool.write { db in
            try Self.seedSource(db, id: sourceID)
            try Self.seedAsset(db, id: assetID, sourceID: sourceID, index: 0)
            try db.execute(sql: "UPDATE asset SET media_kind = 'video', video_metadata_version = 0 WHERE id = ?",
                           arguments: [assetID.uuidString.lowercased()])
            try Self.seedLocation(db, assetID: assetID, latitude: nil, longitude: nil, sourceKind: "none")
        }
        let repository = GRDBWorldMapLocationBackfillRepository(database: database)
        XCTAssertEqual(try repository.fetchSnapshots().first?.totalPhotoCount, 0)
        let pending = try XCTUnwrap(repository.fetchSnapshots(mediaScope: .all).first)
        XCTAssertEqual(pending.totalPhotoCount, 1)
        XCTAssertEqual(pending.inspectedPhotoCount, 0)
        XCTAssertTrue(pending.canStart)
        let queue = JobTestSupport.makeQueue(database: database)
        var enqueues = 0
        let control = WorldMapLocationBackfillControl(repository: repository, queue: queue,
            clock: FixedJobClock(nowMs: JobTestSupport.baseTimeMs),
            enqueueFolder: { id in
                enqueues += 1
                _ = try queue.enqueue(FolderReconcileJobFactory.makeEnqueueCommand(
                    jobID: jobID, sourceID: id, notBeforeMs: JobTestSupport.baseTimeMs))
            }, requestPhotosFullRepair: { _ in XCTFail("folder must not request Photos") })
        try control.start(sourceID: sourceID, mediaScope: .all)
        XCTAssertEqual(enqueues, 1)
        XCTAssertEqual(try repository.fetchSnapshots(mediaScope: .all).first?.phase, .queued)
        try control.start(sourceID: sourceID, mediaScope: .all)
        XCTAssertEqual(enqueues, 1)
        try control.cancel(sourceID: sourceID)
        try database.pool.write { db in
            try db.execute(sql: "UPDATE asset SET video_metadata_version = ? WHERE id = ?",
                arguments: [AVFoundationFolderVideoMetadataReader.policyVersion, assetID.uuidString.lowercased()])
        }
        let inspected = try XCTUnwrap(repository.fetchSnapshots(mediaScope: .all).first)
        XCTAssertEqual(inspected.inspectedPhotoCount, 1)
        XCTAssertEqual(inspected.locatedPhotoCount, 0)
        XCTAssertEqual(inspected.phase, .completed)
        try control.start(sourceID: sourceID, mediaScope: .all)
        XCTAssertEqual(enqueues, 1)
    }

    func testLocationBackfillRetryResumesTheExistingSourceJob() throws {
        let database = try CatalogDatabase.open(at: makeTempDatabaseURL())
        let sourceID = UUID()
        let assetID = UUID()
        let jobID = UUID()
        try database.pool.write { db in
            try Self.seedSource(db, id: sourceID)
            try Self.seedAsset(db, id: assetID, sourceID: sourceID, index: 0)
        }
        let queue = JobTestSupport.makeQueue(database: database)
        _ = try queue.enqueue(
            FolderReconcileJobFactory.makeEnqueueCommand(
                jobID: jobID,
                sourceID: sourceID,
                notBeforeMs: JobTestSupport.baseTimeMs
            )
        )
        try database.pool.write { db in
            try db.execute(
                sql: "UPDATE job SET state = 'retryableFailed' WHERE id = ?",
                arguments: [jobID.uuidString.lowercased()]
            )
        }
        let control = WorldMapLocationBackfillControl(
            repository: GRDBWorldMapLocationBackfillRepository(database: database),
            queue: queue,
            clock: FixedJobClock(nowMs: JobTestSupport.baseTimeMs + 50),
            enqueueFolder: { _ in XCTFail("retry must not enqueue a second folder job") },
            requestPhotosFullRepair: { _ in XCTFail("folder retry must not touch Photos") }
        )

        try control.start(sourceID: sourceID)

        let resumed = try queue.fetchJob(id: jobID)
        let jobCount = try database.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM job") ?? -1
        }
        XCTAssertEqual(resumed.state, .pending)
        XCTAssertEqual(jobCount, 1)
    }

    func testLocationBackfillCancellationCanBeStartedAgainWithoutReusingTerminalJob() throws {
        let database = try CatalogDatabase.open(at: makeTempDatabaseURL())
        let sourceID = UUID()
        let assetID = UUID()
        let cancelledJobID = UUID()
        let retryJobID = UUID()
        try database.pool.write { db in
            try Self.seedSource(db, id: sourceID)
            try Self.seedAsset(db, id: assetID, sourceID: sourceID, index: 0)
        }
        let queue = JobTestSupport.makeQueue(database: database)
        _ = try queue.enqueue(
            FolderReconcileJobFactory.makeEnqueueCommand(
                jobID: cancelledJobID,
                sourceID: sourceID,
                notBeforeMs: JobTestSupport.baseTimeMs
            )
        )
        let repository = GRDBWorldMapLocationBackfillRepository(database: database)
        let control = WorldMapLocationBackfillControl(
            repository: repository,
            queue: queue,
            clock: FixedJobClock(nowMs: JobTestSupport.baseTimeMs + 50),
            enqueueFolder: { requestedSourceID in
                XCTAssertEqual(requestedSourceID, sourceID)
                _ = try queue.enqueue(
                    FolderReconcileJobFactory.makeEnqueueCommand(
                        jobID: retryJobID,
                        sourceID: requestedSourceID,
                        notBeforeMs: JobTestSupport.baseTimeMs + 50
                    )
                )
            },
            requestPhotosFullRepair: { _ in XCTFail("folder retry must not touch Photos") }
        )

        try control.cancel(sourceID: sourceID)
        let cancelled = try XCTUnwrap(repository.fetchSnapshots().first)
        XCTAssertEqual(cancelled.phase, .cancelled)
        XCTAssertTrue(cancelled.canStart)
        XCTAssertFalse(cancelled.canCancel)

        try control.start(sourceID: sourceID)
        let retried = try XCTUnwrap(repository.fetchSnapshots().first)
        let jobCount = try database.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM job") ?? -1
        }
        XCTAssertEqual(retried.phase, .queued)
        XCTAssertEqual(retried.activeJobID, retryJobID)
        XCTAssertEqual(jobCount, 2)
    }

    func testReadingPlaceTagQueueDoesNotCallTheResolver() async throws {
        let database = try CatalogDatabase.open(at: makeTempDatabaseURL())
        let sourceID = UUID()
        let tagID = UUID()
        let assetID = UUID()
        try await database.pool.write { db in
            try Self.seedSource(db, id: sourceID)
            try Self.seedAsset(db, id: assetID, sourceID: sourceID, index: 0)
            try Self.seedLocation(
                db,
                assetID: assetID,
                latitude: nil,
                longitude: nil,
                sourceKind: "none"
            )
            try Self.seedAcceptedTag(
                db,
                tagID: tagID,
                name: "西湖",
                assetIDs: [assetID]
            )
        }
        let resolver = CountingWorldMapPlaceResolver(candidates: [])
        let service = WorldMapPlaceResolutionService(
            database: database,
            resolver: resolver,
            clock: FixedJobClock(nowMs: 46)
        )

        let items = try service.listTagResolutions()
        let resolverCallCount = await resolver.recordedCallCount()

        XCTAssertEqual(items.map(\.tagID), [tagID])
        XCTAssertEqual(items.first?.status, .unresolved)
        XCTAssertEqual(resolverCallCount, 0)
    }

    func testTwoDifferentResolvedPlaceTagsLeaveTheSamePhotoUnlocated() async throws {
        let database = try CatalogDatabase.open(at: makeTempDatabaseURL())
        let sourceID = UUID()
        let tokyoTagID = UUID()
        let parisTagID = UUID()
        let assetID = UUID()
        try await database.pool.write { db in
            try Self.seedSource(db, id: sourceID)
            try Self.seedAsset(db, id: assetID, sourceID: sourceID, index: 0)
            try Self.seedLocation(
                db,
                assetID: assetID,
                latitude: nil,
                longitude: nil,
                sourceKind: "none"
            )
            try Self.seedAcceptedTag(
                db,
                tagID: tokyoTagID,
                name: "东京",
                assetIDs: [assetID]
            )
            try Self.seedAcceptedTag(
                db,
                tagID: parisTagID,
                name: "巴黎",
                assetIDs: [assetID]
            )
        }
        let tokyoService = WorldMapPlaceResolutionService(
            database: database,
            resolver: StubWorldMapPlaceResolver(
                candidates: [
                    WorldMapPlaceCandidate(
                        placeID: "mapkit-v1-tokyo",
                        displayName: "东京",
                        subtitle: "日本",
                        latitude: 35.6762,
                        longitude: 139.6503,
                        kind: .city
                    ),
                ]
            ),
            clock: FixedJobClock(nowMs: 47)
        )
        let parisService = WorldMapPlaceResolutionService(
            database: database,
            resolver: StubWorldMapPlaceResolver(
                candidates: [
                    WorldMapPlaceCandidate(
                        placeID: "mapkit-v1-paris",
                        displayName: "巴黎",
                        subtitle: "法国",
                        latitude: 48.8566,
                        longitude: 2.3522,
                        kind: .city
                    ),
                ]
            ),
            clock: FixedJobClock(nowMs: 48)
        )

        _ = try await tokyoService.resolveTag(tagID: tokyoTagID)
        _ = try await parisService.resolveTag(tagID: parisTagID)

        let snapshot = try GRDBWorldMapCatalogRepository(database: database)
            .fetchSnapshot(query: .global)
        XCTAssertEqual(snapshot.locatedPhotoCount, 0)
        XCTAssertEqual(snapshot.unlocatedPhotoCount, 1)
    }

    func testClearingResolvedPlaceTagRemovesItsDerivedLocation() async throws {
        let database = try CatalogDatabase.open(at: makeTempDatabaseURL())
        let sourceID = UUID()
        let tagID = UUID()
        let assetID = UUID()

        try await database.pool.write { db in
            try Self.seedSource(db, id: sourceID)
            try Self.seedAsset(db, id: assetID, sourceID: sourceID, index: 0)
            try Self.seedLocation(
                db,
                assetID: assetID,
                latitude: nil,
                longitude: nil,
                sourceKind: "none"
            )
            try Self.seedAcceptedTag(
                db,
                tagID: tagID,
                name: "杭州",
                assetIDs: [assetID]
            )
        }
        let service = WorldMapPlaceResolutionService(
            database: database,
            resolver: StubWorldMapPlaceResolver(
                candidates: [
                    WorldMapPlaceCandidate(
                        placeID: "mapkit-v1-hangzhou",
                        displayName: "杭州",
                        subtitle: "浙江省，中国",
                        latitude: 30.2741,
                        longitude: 120.1551,
                        kind: .city
                    ),
                ]
            ),
            clock: FixedJobClock(nowMs: 44)
        )
        _ = try await service.resolveTag(tagID: tagID)

        _ = try GRDBTagCatalogRepository(database: database).batchClear(
            tagID: tagID,
            assetIDs: [assetID],
            timestampMs: 45
        )

        let location = try await database.pool.read { db in
            try Row.fetchOne(
                db,
                sql: "SELECT latitude, longitude, source_kind FROM asset_location WHERE asset_id = ?",
                arguments: [assetID.uuidString.lowercased()]
            )
        }
        XCTAssertNil(location?["latitude"] as Double?)
        XCTAssertNil(location?["longitude"] as Double?)
        XCTAssertEqual(location?["source_kind"] as String?, "none")
    }

    func testAmbiguousCandidatesStayUnlocatedUntilConfirmationAndUseCachedResults() async throws {
        let database = try CatalogDatabase.open(at: makeTempDatabaseURL())
        let sourceID = UUID()
        let tagID = UUID()
        let assetID = UUID()

        try await database.pool.write { db in
            try Self.seedSource(db, id: sourceID)
            try Self.seedAsset(db, id: assetID, sourceID: sourceID, index: 0)
            try Self.seedLocation(
                db,
                assetID: assetID,
                latitude: nil,
                longitude: nil,
                sourceKind: "none"
            )
            try Self.seedAcceptedTag(
                db,
                tagID: tagID,
                name: "朝阳",
                assetIDs: [assetID]
            )
        }

        let beijing = WorldMapPlaceCandidate(
            placeID: "mapkit-v1-chaoyang-beijing",
            displayName: "朝阳区",
            subtitle: "北京市，中国",
            latitude: 39.9219,
            longitude: 116.4436,
            kind: .region
        )
        let liaoning = WorldMapPlaceCandidate(
            placeID: "mapkit-v1-chaoyang-liaoning",
            displayName: "朝阳市",
            subtitle: "辽宁省，中国",
            latitude: 41.5737,
            longitude: 120.4504,
            kind: .city
        )
        let resolver = CountingWorldMapPlaceResolver(candidates: [beijing, liaoning])
        let service = WorldMapPlaceResolutionService(
            database: database,
            resolver: resolver,
            clock: FixedJobClock(nowMs: 43)
        )

        let ambiguous = try await service.resolveTag(tagID: tagID)
        let beforeConfirmation = try GRDBWorldMapCatalogRepository(database: database)
            .fetchSnapshot(query: .global)
        let cached = try await service.resolveTag(tagID: tagID)
        let resolverCallCount = await resolver.recordedCallCount()

        XCTAssertEqual(ambiguous.status, .ambiguous)
        XCTAssertEqual(ambiguous.candidates, [beijing, liaoning])
        XCTAssertNil(ambiguous.confirmedPlaceID)
        XCTAssertEqual(beforeConfirmation.locatedPhotoCount, 0)
        XCTAssertEqual(cached, ambiguous)
        XCTAssertEqual(resolverCallCount, 1)

        let confirmed = try service.confirmCandidate(
            tagID: tagID,
            placeID: liaoning.placeID
        )
        let afterConfirmation = try GRDBWorldMapCatalogRepository(database: database)
            .fetchSnapshot(query: .global)

        XCTAssertEqual(confirmed.status, .resolved)
        XCTAssertEqual(confirmed.confirmedPlaceID, liaoning.placeID)
        XCTAssertEqual(afterConfirmation.locatedPhotoCount, 1)
        XCTAssertEqual(afterConfirmation.clusters.reduce(0) { $0 + $1.tagCount }, 1)
    }

    func testManualPlaceQueryReplacesTagLookupAndRefreshesDerivedLocation() async throws {
        let database = try CatalogDatabase.open(at: makeTempDatabaseURL())
        let sourceID = UUID()
        let tagID = UUID()
        let assetID = UUID()
        try await database.pool.write { db in
            try Self.seedSource(db, id: sourceID)
            try Self.seedAsset(db, id: assetID, sourceID: sourceID, index: 0)
            try Self.seedLocation(
                db,
                assetID: assetID,
                latitude: nil,
                longitude: nil,
                sourceKind: "none"
            )
            try Self.seedAcceptedTag(
                db,
                tagID: tagID,
                name: "七星街",
                assetIDs: [assetID]
            )
        }

        let defaultCandidate = WorldMapPlaceCandidate(
            placeID: "mapkit-v1-qixingjie-kunming",
            displayName: "七星街",
            subtitle: "昆明市，云南省，中国",
            latitude: 25.0389,
            longitude: 102.7183,
            kind: .poi
        )
        let refinedCandidate = WorldMapPlaceCandidate(
            placeID: "mapkit-v1-qixingjie-lijiang",
            displayName: "七星街",
            subtitle: "丽江市，云南省，中国",
            latitude: 26.8721,
            longitude: 100.2384,
            kind: .poi
        )
        let resolver = QueryAwareWorldMapPlaceResolver(results: [
            "七星街": [defaultCandidate],
            "七星街 丽江 云南 中国": [refinedCandidate],
        ])
        let service = WorldMapPlaceResolutionService(
            database: database,
            resolver: resolver,
            clock: FixedJobClock(nowMs: 49)
        )

        let defaultResolution = try await service.resolveTag(tagID: tagID)
        let refinedResolution = try await service.resolveTag(
            tagID: tagID,
            query: "七星街 丽江 云南 中国"
        )
        let queries = await resolver.recordedQueries()
        let location = try await database.pool.read { db in
            try Row.fetchOne(
                db,
                sql: "SELECT latitude, longitude, source_kind, place_id FROM asset_location WHERE asset_id = ?",
                arguments: [assetID.uuidString.lowercased()]
            )
        }

        XCTAssertEqual(defaultResolution.confirmedPlaceID, defaultCandidate.placeID)
        XCTAssertEqual(refinedResolution.status, .resolved)
        XCTAssertEqual(refinedResolution.confirmedPlaceID, refinedCandidate.placeID)
        XCTAssertEqual(queries, ["七星街", "七星街 丽江 云南 中国"])
        XCTAssertEqual(location?["latitude"] as Double?, refinedCandidate.latitude)
        XCTAssertEqual(location?["longitude"] as Double?, refinedCandidate.longitude)
        XCTAssertEqual(location?["source_kind"] as String?, "placeTag")
        XCTAssertEqual(location?["place_id"] as String?, refinedCandidate.placeID)
    }

    func testMapKitResolverAnchorsInternationalSearchesOutsideChina() async throws {
        let bangkok = WorldMapPlaceCandidate(
            placeID: "mapkit-v1-bangkok",
            displayName: "Bangkok",
            subtitle: "Thailand",
            latitude: 13.7563,
            longitude: 100.5018,
            kind: .city,
            countryCode: "TH"
        )
        let grandPalace = WorldMapPlaceCandidate(
            placeID: "mapkit-v1-grand-palace",
            displayName: "The Grand Palace",
            subtitle: "Bangkok, Thailand",
            latitude: 13.7500,
            longitude: 100.4913,
            kind: .poi,
            countryCode: "TH"
        )
        let newYork = WorldMapPlaceCandidate(
            placeID: "mapkit-v1-new-york",
            displayName: "New York",
            subtitle: "NY, United States",
            latitude: 40.7128,
            longitude: -74.0060,
            kind: .city,
            countryCode: "US"
        )
        let centralPark = WorldMapPlaceCandidate(
            placeID: "mapkit-v1-central-park",
            displayName: "Central Park",
            subtitle: "New York, NY, United States",
            latitude: 40.7812,
            longitude: -73.9665,
            kind: .poi,
            countryCode: "US"
        )
        let yellowstone = WorldMapPlaceCandidate(
            placeID: "mapkit-v1-yellowstone",
            displayName: "Yellowstone National Park",
            subtitle: "United States",
            latitude: 44.4280,
            longitude: -110.5885,
            kind: .poi,
            countryCode: "US"
        )
        let thailandQuery = "大皇宫 曼谷 泰国"
        let unitedStatesQuery = "Central Park New York United States"
        let globalFallbackQuery = "Yellowstone National Park United States"
        let searcher = QueryAwareWorldMapApplePlaceSearcher(
            geocoded: [
                thailandQuery: [bangkok],
                unitedStatesQuery: [newYork],
            ],
            searched: [
                thailandQuery: [grandPalace],
                unitedStatesQuery: [centralPark],
                globalFallbackQuery: [yellowstone],
            ]
        )
        let resolver = MapKitWorldMapPlaceResolver(searcher: searcher)

        let thailandResults = try await resolver.resolve(query: thailandQuery)
        let unitedStatesResults = try await resolver.resolve(query: unitedStatesQuery)
        let globalFallbackResults = try await resolver.resolve(query: globalFallbackQuery)
        let calls = await searcher.recordedSearchCalls()

        XCTAssertEqual(thailandResults, [grandPalace, bangkok])
        XCTAssertEqual(unitedStatesResults, [centralPark, newYork])
        XCTAssertEqual(globalFallbackResults, [yellowstone])
        XCTAssertEqual(
            calls.map(\.query),
            [thailandQuery, unitedStatesQuery, globalFallbackQuery]
        )
        XCTAssertEqual(calls[0].region?.centerLatitude, bangkok.latitude)
        XCTAssertEqual(calls[0].region?.centerLongitude, bangkok.longitude)
        XCTAssertEqual(calls[1].region?.centerLatitude, newYork.latitude)
        XCTAssertEqual(calls[1].region?.centerLongitude, newYork.longitude)
        XCTAssertNil(calls[2].region)
    }

    func testMapKitResolverDoesNotLockThailandCountryQueryToBeijingBusinesses() async throws {
        let beijingRestaurant = WorldMapPlaceCandidate(
            placeID: "mapkit-v1-beijing-thai-restaurant",
            displayName: "泰国菜馆",
            subtitle: "北京市，中国",
            latitude: 39.9042,
            longitude: 116.4074,
            kind: .poi,
            countryCode: "CN"
        )
        let beijingOffice = WorldMapPlaceCandidate(
            placeID: "mapkit-v1-beijing-thailand-office",
            displayName: "泰国国家旅游局北京办事处",
            subtitle: "北京市，中国",
            latitude: 39.9142,
            longitude: 116.4174,
            kind: .poi,
            countryCode: "CN"
        )
        let thailand = WorldMapPlaceCandidate(
            placeID: "mapkit-v1-thailand",
            displayName: "Thailand",
            subtitle: nil,
            latitude: 15.8700,
            longitude: 100.9925,
            kind: .country,
            countryCode: "TH"
        )
        let bangkokThaiRestaurant = WorldMapPlaceCandidate(
            placeID: "mapkit-v1-bangkok-thai-restaurant",
            displayName: "Thai Restaurant",
            subtitle: "Bangkok, Thailand",
            latitude: 13.7563,
            longitude: 100.5018,
            kind: .poi,
            countryCode: "TH"
        )
        let query = "泰国 THAILAND"
        let searcher = QueryAwareWorldMapApplePlaceSearcher(
            geocoded: [
                query: [beijingRestaurant],
                "Thailand": [thailand],
            ],
            searched: [
                query: [
                    beijingRestaurant,
                    beijingOffice,
                    bangkokThaiRestaurant,
                    thailand,
                ],
            ]
        )
        let resolver = MapKitWorldMapPlaceResolver(searcher: searcher)

        let results = try await resolver.resolve(query: query)
        let calls = await searcher.recordedSearchCalls()

        XCTAssertEqual(results, [thailand])
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls[0].region?.centerLatitude, thailand.latitude)
        XCTAssertEqual(calls[0].region?.centerLongitude, thailand.longitude)
    }

    func testMapKitResolverDropsForeignCountryResultsWhenCountryLookupIsUnavailable() async throws {
        let beijingThailandGarden = WorldMapPlaceCandidate(
            placeID: "mapkit-v1-beijing-thailand-garden",
            displayName: "泰国园",
            subtitle: "北京市，中国",
            latitude: 40.446191,
            longitude: 115.958939,
            kind: .poi,
            countryCode: "CN"
        )
        let query = "泰国 THAILAND"
        let searcher = QueryAwareWorldMapApplePlaceSearcher(
            geocoded: [:],
            searched: [query: [beijingThailandGarden]]
        )
        let resolver = MapKitWorldMapPlaceResolver(searcher: searcher)

        let results = try await resolver.resolve(query: query)
        let calls = await searcher.recordedSearchCalls()

        XCTAssertEqual(results, [])
        XCTAssertNil(calls.first?.region)
    }

    func testCascadingResolverUsesInternationalFallbackAfterForeignAppleResultsAreDropped() async throws {
        let thailand = WorldMapPlaceCandidate(
            placeID: "nominatim-v1-relation-2067731",
            displayName: "泰国",
            subtitle: nil,
            latitude: 14.8971921,
            longitude: 100.8327300,
            kind: .country,
            countryCode: "TH"
        )
        let resolver = CascadingWorldMapPlaceResolver(
            primary: StubWorldMapPlaceResolver(candidates: []),
            fallback: StubWorldMapPlaceResolver(candidates: [thailand])
        )

        let results = try await resolver.resolve(query: "泰国 THAILAND")

        XCTAssertEqual(results, [thailand])
    }

    func testNominatimResolverCanonicalizesAndDecodesThailandCountryQuery() async throws {
        let payload = Data(
            #"[{"place_id":123,"osm_type":"relation","osm_id":2067731,"lat":"14.8971921","lon":"100.8327300","name":"ประเทศไทย","display_name":"ประเทศไทย","type":"administrative","addresstype":"country","address":{"country":"ประเทศไทย","country_code":"th"}}]"#.utf8
        )
        let client = StubNominatimWorldMapDataLoader(data: payload)
        let resolver = NominatimWorldMapPlaceResolver(client: client)

        let results = try await resolver.resolve(query: "泰国 THAILAND")
        let requestedURL = await client.requestedURL()

        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].countryCode, "TH")
        XCTAssertEqual(results[0].kind, .country)
        XCTAssertEqual(results[0].latitude, 14.8971921)
        XCTAssertEqual(results[0].longitude, 100.8327300)
        XCTAssertTrue(requestedURL?.absoluteString.contains("q=Thailand") == true)
    }

    func testMapKitResolverDoesNotTreatEnglishPrepositionAsCountryCode() async throws {
        let centralPark = WorldMapPlaceCandidate(
            placeID: "mapkit-v1-central-park-natural-language",
            displayName: "Central Park",
            subtitle: "New York, NY, United States",
            latitude: 40.7812,
            longitude: -73.9665,
            kind: .poi,
            countryCode: "US"
        )
        let india = WorldMapPlaceCandidate(
            placeID: "mapkit-v1-india",
            displayName: "India",
            subtitle: nil,
            latitude: 20.5937,
            longitude: 78.9629,
            kind: .country,
            countryCode: "IN"
        )
        let query = "Central Park in New York"
        let searcher = QueryAwareWorldMapApplePlaceSearcher(
            geocoded: [
                query: [centralPark],
                "India": [india],
            ],
            searched: [query: [centralPark]]
        )
        let resolver = MapKitWorldMapPlaceResolver(searcher: searcher)

        let results = try await resolver.resolve(query: query)
        let calls = await searcher.recordedSearchCalls()

        XCTAssertEqual(results, [centralPark])
        XCTAssertEqual(calls[0].region?.centerLatitude, centralPark.latitude)
        XCTAssertEqual(calls[0].region?.centerLongitude, centralPark.longitude)
    }

    func testLiveMapKitThailandQueriesStayInThailand() async throws {
        guard ProcessInfo.processInfo.environment["IMAGEALL_RUN_LIVE_MAPKIT_TESTS"] == "1" else {
            throw XCTSkip("Set IMAGEALL_RUN_LIVE_MAPKIT_TESTS=1 to call Apple's live MapKit service")
        }

        let searcher = AppleWorldMapPlaceSearcher()
        let appleResolver = MapKitWorldMapPlaceResolver(searcher: searcher)
        let resolver = CascadingWorldMapPlaceResolver(
            primary: appleResolver,
            fallback: NominatimWorldMapPlaceResolver()
        )
        let queries = ["泰国", "泰国 THAILAND", "曼谷 泰国"]

        for query in queries {
            let geocoded: [WorldMapPlaceCandidate]
            do {
                geocoded = try await searcher.geocode(query: query)
            } catch {
                geocoded = []
                print("LIVE MAPKIT QUERY: \(query)")
                print("  GEOCODE ERROR: \(String(reflecting: error))")
            }

            let globallySearched: [WorldMapPlaceCandidate]
            do {
                globallySearched = try await searcher.search(query: query, region: nil)
            } catch {
                globallySearched = []
                print("  GLOBAL SEARCH ERROR: \(String(reflecting: error))")
            }

            let appleResolved = (try? await appleResolver.resolve(query: query)) ?? []
            let resolved = try await resolver.resolve(query: query)

            print("LIVE MAPKIT QUERY: \(query)")
            print("  GEOCODE: \(Self.describe(geocoded))")
            print("  GLOBAL SEARCH: \(Self.describe(globallySearched))")
            print("  APPLE RESOLVER: \(Self.describe(appleResolved))")
            print("  FINAL RESOLVER: \(Self.describe(resolved))")

            XCTAssertFalse(resolved.isEmpty, "\(query) should return at least one place")
            XCTAssertTrue(
                resolved.allSatisfy { $0.countryCode == "TH" },
                "\(query) escaped Thailand: \(Self.describe(resolved))"
            )
        }
    }

    private static func describe(_ candidates: [WorldMapPlaceCandidate]) -> String {
        candidates.map { candidate in
            let subtitle = candidate.subtitle.map { " | \($0)" } ?? ""
            return "\(candidate.displayName)\(subtitle) | \(candidate.kind.rawValue) | "
                + "\(candidate.countryCode ?? "--") | "
                + String(format: "%.5f,%.5f", candidate.latitude, candidate.longitude)
        }.joined(separator: " || ")
    }

    func testUniquePlaceCandidateLocatesAcceptedPhotosWithoutOverwritingGPS() async throws {
        let database = try CatalogDatabase.open(at: makeTempDatabaseURL())
        let sourceID = UUID()
        let tagID = UUID()
        let unlocatedAssetID = UUID()
        let gpsAssetID = UUID()

        try await database.pool.write { db in
            try Self.seedSource(db, id: sourceID)
            try Self.seedAsset(db, id: unlocatedAssetID, sourceID: sourceID, index: 0)
            try Self.seedAsset(db, id: gpsAssetID, sourceID: sourceID, index: 1)
            try Self.seedLocation(
                db,
                assetID: unlocatedAssetID,
                latitude: nil,
                longitude: nil,
                sourceKind: "none"
            )
            try Self.seedLocation(
                db,
                assetID: gpsAssetID,
                latitude: 31.2304,
                longitude: 121.4737,
                sourceKind: "embeddedGPS"
            )
            try Self.seedAcceptedTag(
                db,
                tagID: tagID,
                name: "北京",
                assetIDs: [unlocatedAssetID, gpsAssetID]
            )
        }

        let candidate = WorldMapPlaceCandidate(
            placeID: "mapkit-v1-beijing",
            displayName: "北京",
            subtitle: "北京市，中国",
            latitude: 39.9042,
            longitude: 116.4074,
            kind: .city
        )
        let service = WorldMapPlaceResolutionService(
            database: database,
            resolver: StubWorldMapPlaceResolver(candidates: [candidate]),
            clock: FixedJobClock(nowMs: 42)
        )

        let resolution = try await service.resolveTag(tagID: tagID)
        let snapshot = try GRDBWorldMapCatalogRepository(database: database)
            .fetchSnapshot(query: .global)

        XCTAssertEqual(resolution.status, .resolved)
        XCTAssertEqual(resolution.confirmedPlaceID, candidate.placeID)
        XCTAssertEqual(snapshot.locatedPhotoCount, 2)
        XCTAssertEqual(snapshot.clusters.reduce(0) { $0 + $1.gpsCount }, 1)
        XCTAssertEqual(snapshot.clusters.reduce(0) { $0 + $1.tagCount }, 1)
        XCTAssertTrue(snapshot.clusters.contains { $0.displayName == "北京" })
        try await database.pool.read { db in
            let gpsRow = try Row.fetchOne(
                db,
                sql: "SELECT latitude, longitude, source_kind FROM asset_location WHERE asset_id = ?",
                arguments: [gpsAssetID.uuidString.lowercased()]
            )
            XCTAssertEqual(gpsRow?["latitude"] as Double?, 31.2304)
            XCTAssertEqual(gpsRow?["longitude"] as Double?, 121.4737)
            XCTAssertEqual(gpsRow?["source_kind"] as String?, "embeddedGPS")
        }
    }

    func testCatalogAggregatesGPSLocationsAndCountsCheckedUnlocatedPhotos() throws {
        let database = try CatalogDatabase.open(at: makeTempDatabaseURL())
        let sourceID = UUID()
        let located = [UUID(), UUID(), UUID()]
        let unlocated = UUID()

        try database.pool.write { db in
            try Self.seedSource(db, id: sourceID)
            for (index, assetID) in (located + [unlocated]).enumerated() {
                try Self.seedAsset(db, id: assetID, sourceID: sourceID, index: index)
            }
            try Self.seedLocation(
                db,
                assetID: located[0],
                latitude: 39.9042,
                longitude: 116.4074,
                sourceKind: "embeddedGPS"
            )
            try Self.seedLocation(
                db,
                assetID: located[1],
                latitude: 39.9050,
                longitude: 116.4080,
                sourceKind: "photosGPS"
            )
            try Self.seedLocation(
                db,
                assetID: located[2],
                latitude: 48.8566,
                longitude: 2.3522,
                sourceKind: "embeddedGPS"
            )
            try Self.seedLocation(
                db,
                assetID: unlocated,
                latitude: nil,
                longitude: nil,
                sourceKind: "none"
            )
        }

        let snapshot = try GRDBWorldMapCatalogRepository(database: database).fetchSnapshot(
            query: .global
        )

        XCTAssertEqual(snapshot.eligiblePhotoCount, 4)
        XCTAssertEqual(snapshot.locatedPhotoCount, 3)
        XCTAssertEqual(snapshot.unlocatedPhotoCount, 1)
        XCTAssertEqual(snapshot.clusters.reduce(0) { $0 + $1.photoCount }, 3)
        XCTAssertEqual(snapshot.clusters.reduce(0) { $0 + $1.gpsCount }, 3)
        XCTAssertEqual(snapshot.clusters.reduce(0) { $0 + $1.tagCount }, 0)
        XCTAssertLessThanOrEqual(snapshot.clusters.count, 2_000)
    }

    func testCatalogExcludesActiveRecycleEntriesWithoutNullPoisoning() throws {
        let database = try CatalogDatabase.open(at: makeTempDatabaseURL())
        let sourceID = UUID()
        let visibleAssetID = UUID()
        let recycledAssetID = UUID()

        try database.pool.write { db in
            try Self.seedSource(db, id: sourceID)
            try Self.seedAsset(db, id: visibleAssetID, sourceID: sourceID, index: 0)
            try Self.seedAsset(db, id: recycledAssetID, sourceID: sourceID, index: 1)
            try Self.seedLocation(
                db,
                assetID: visibleAssetID,
                latitude: 31.2304,
                longitude: 121.4737,
                sourceKind: "embeddedGPS"
            )
            try Self.seedLocation(
                db,
                assetID: recycledAssetID,
                latitude: 39.9042,
                longitude: 116.4074,
                sourceKind: "photosGPS"
            )
            try db.execute(
                sql: """
                INSERT INTO recycle_entry (
                    id, asset_id, source_kind, trashed_at_ms, purge_after_ms,
                    state, created_at_ms, updated_at_ms
                ) VALUES (?, ?, 'file', 1, 2, 'recycled', 1, 1)
                """,
                arguments: [
                    UUID().uuidString.lowercased(),
                    recycledAssetID.uuidString.lowercased(),
                ]
            )
            try db.execute(
                sql: """
                INSERT INTO recycle_entry (
                    id, asset_id, source_kind, trashed_at_ms, purge_after_ms,
                    state, created_at_ms, updated_at_ms
                ) VALUES (?, NULL, 'file', 1, 2, 'purged', 1, 1)
                """,
                arguments: [UUID().uuidString.lowercased()]
            )
        }

        let snapshot = try GRDBWorldMapCatalogRepository(database: database)
            .fetchSnapshot(query: .global)

        XCTAssertEqual(snapshot.eligiblePhotoCount, 1)
        XCTAssertEqual(snapshot.locatedPhotoCount, 1)
        XCTAssertEqual(snapshot.clusters.reduce(0) { $0 + $1.photoCount }, 1)
    }

    func testAssetLocationRejectsHalfCoordinatesAndOutOfRangeLatitude() throws {
        let database = try CatalogDatabase.open(at: makeTempDatabaseURL())
        let sourceID = UUID()
        let assetID = UUID()
        try database.pool.write { db in
            try Self.seedSource(db, id: sourceID)
            try Self.seedAsset(db, id: assetID, sourceID: sourceID, index: 0)
        }

        XCTAssertThrowsError(
            try database.pool.write { db in
                try Self.seedLocation(
                    db,
                    assetID: assetID,
                    latitude: 31.2,
                    longitude: nil,
                    sourceKind: "embeddedGPS"
                )
            }
        )
        XCTAssertThrowsError(
            try database.pool.write { db in
                try Self.seedLocation(
                    db,
                    assetID: assetID,
                    latitude: 39.9042,
                    longitude: 116.4074,
                    sourceKind: "placeTag"
                )
            }
        )
        XCTAssertThrowsError(
            try database.pool.write { db in
                try Self.seedLocation(
                    db,
                    assetID: assetID,
                    latitude: 91,
                    longitude: 121.5,
                    sourceKind: "embeddedGPS"
                )
            }
        )
    }

    func testMapMediaScopesKeepCountsSelectionAndGalleryInAgreement() throws {
        let database = try CatalogDatabase.open(at: makeTempDatabaseURL())
        let sourceID = UUID()
        let photo = UUID(), video = UUID(), unlocated = UUID(), missing = UUID()
        try database.pool.write { db in
            try Self.seedSource(db, id: sourceID)
            for (index, id) in [photo, video, unlocated, missing].enumerated() {
                try Self.seedAsset(db, id: id, sourceID: sourceID, index: index)
                if id != photo {
                    try db.execute(sql: "UPDATE asset SET media_kind = 'video' WHERE id = ?",
                                   arguments: [id.uuidString.lowercased()])
                }
                if id != unlocated {
                    try Self.seedLocation(db, assetID: id, latitude: 39.9, longitude: 116.4, sourceKind: "embeddedGPS")
                }
            }
            try db.execute(sql: "UPDATE asset SET availability = 'missing' WHERE id = ?",
                           arguments: [missing.uuidString.lowercased()])
        }
        let map = GRDBWorldMapCatalogRepository(database: database)
        let gallery = GRDBAssetCatalogQueryRepository(database: database)
        for (scope, expected, eligible) in [
            (WorldMapMediaScope.photos, Set([photo]), 1),
            (.videos, Set([video]), 2),
            (.all, Set([photo, video]), 3),
        ] {
            let query = WorldMapCatalogQuery(bounds: nil, mediaScope: scope)
            let snapshot = try map.fetchSnapshot(query: query)
            XCTAssertEqual(snapshot.eligiblePhotoCount, eligible)
            XCTAssertEqual(snapshot.locatedPhotoCount, expected.count)
            XCTAssertEqual(snapshot.unlocatedPhotoCount, eligible - expected.count)
            let backfill = try XCTUnwrap(GRDBWorldMapLocationBackfillRepository(database: database)
                .fetchSnapshots(mediaScope: scope).first)
            XCTAssertEqual(backfill.totalPhotoCount, eligible)
            XCTAssertEqual(backfill.locatedPhotoCount, expected.count)
            let cluster = try XCTUnwrap(snapshot.clusters.first)
            XCTAssertEqual(cluster.photoCount, expected.count)
            XCTAssertEqual(cluster.selectionQuery.effectiveMediaScope, scope)
            let selection = try map.fetchSelection(query: cluster.selectionQuery)
            XCTAssertEqual(Set(selection.assets.map(\.assetID)), expected)
            for asset in selection.assets {
                XCTAssertEqual(asset.mediaKind, asset.assetID == photo ? .image : .video)
                XCTAssertEqual(asset.contentRevision, 1)
            }
            let limited = cluster.selectionQuery.limited(to: 1)
            XCTAssertEqual(limited.effectiveMediaScope, scope)
            XCTAssertEqual(try map.fetchSelection(query: limited).totalPhotoCount, expected.count)
            let page = try gallery.fetchAssetPage(AssetPageRequest(
                filter: AssetPageFilter(worldMapSelection: cluster.selectionQuery),
                sort: .fileNameAscending, cursor: nil, limit: 50))
            XCTAssertEqual(Set(page.items.map(\.assetID)), expected)
        }
        XCTAssertEqual(try gallery.fetchInspectorDetail(assetID: video).gpsCoordinate,
            AssetLocationCoordinate(latitude: 39.9, longitude: 116.4))
        XCTAssertEqual(try gallery.fetchInspectorDetail(assetID: photo).gpsCoordinate,
            AssetLocationCoordinate(latitude: 39.9, longitude: 116.4))
        XCTAssertNil(try gallery.fetchInspectorDetail(assetID: unlocated).gpsCoordinate)
        // A place-tag inference is useful on the map, but is never presented as GPS.
        try database.pool.write { db in
            let placeID = UUID()
            try db.execute(sql: "INSERT INTO place (id, canonical_name, kind, latitude, longitude, created_at_ms, updated_at_ms) VALUES (?, '合成地点', 'city', 39.9, 116.4, 1, 1)", arguments: [placeID.uuidString.lowercased()])
            try db.execute(sql: "INSERT INTO asset_location (asset_id, latitude, longitude, source_kind, place_id, updated_at_ms) VALUES (?, 39.9, 116.4, 'placeTag', ?, 1)", arguments: [unlocated.uuidString.lowercased(), placeID.uuidString.lowercased()])
        }
        XCTAssertNil(try gallery.fetchInspectorDetail(assetID: unlocated).gpsCoordinate)
        let legacy = try JSONDecoder().decode(WorldMapCatalogQuery.self,
            from: JSONEncoder().encode(WorldMapCatalogQuery.global))
        XCTAssertNil(legacy.mediaScope)
        XCTAssertEqual(try map.fetchSnapshot(query: legacy).locatedPhotoCount, 1)
        let cacheRoot = try makeTempDatabaseURL().deletingLastPathComponent()
        let cache = WorldMapSnapshotCache(cachesDirectory: cacheRoot)
        let photos = try map.fetchSnapshot(query: .global)
        let videosQuery = WorldMapCatalogQuery(bounds: nil, mediaScope: .videos)
        let videos = try map.fetchSnapshot(query: videosQuery)
        cache.store(photos, for: .global)
        cache.store(videos, for: videosQuery)
        XCTAssertEqual(cache.snapshot(for: .global), photos)
        XCTAssertEqual(cache.snapshot(for: videosQuery), videos)

        let counter = CatalogSQLStatementCounter()
        try database.pool.read { db in
            db.trace { event in
                if case let .statement(statement) = event,
                   statement.sql.uppercased().hasPrefix("SELECT COUNT(*)\nFROM ASSET") {
                    counter.increment()
                }
            }
        }
        defer { try? database.pool.read { $0.trace(options: []) } }
        let all = WorldMapCatalogQuery(bounds: nil, mediaScope: .all)
        let away = WorldMapCatalogQuery(
            bounds: WorldMapCatalogBounds(west: -10, south: 3, east: 10, north: 12),
            mediaScope: .all
        )
        let globe = try map.fetchSnapshot(query: all)
        let panned = try map.fetchSnapshot(query: away)
        XCTAssertEqual(panned.eligiblePhotoCount, globe.eligiblePhotoCount)
        XCTAssertEqual(panned.locatedPhotoCount, globe.locatedPhotoCount)
        XCTAssertTrue(panned.clusters.isEmpty)
        XCTAssertEqual(counter.value, 2)

        try database.pool.write { db in
            try db.execute(sql: "UPDATE asset SET availability = 'missing' WHERE id = ?",
                           arguments: [unlocated.uuidString.lowercased()])
        }
        let refreshed = try map.fetchSnapshot(query: away)
        XCTAssertEqual(refreshed.eligiblePhotoCount, globe.eligiblePhotoCount - 1)
        XCTAssertEqual(refreshed.locatedPhotoCount, globe.locatedPhotoCount - 1)
        XCTAssertEqual(counter.value, 4)
    }

    func testClusterSelectionDrillsDownToOnlyThatPhotoTowerAndReportsTruncation() throws {
        let database = try CatalogDatabase.open(at: makeTempDatabaseURL())
        let sourceID = UUID()
        let beijing = [UUID(), UUID(), UUID()]
        let paris = UUID()

        try database.pool.write { db in
            try Self.seedSource(db, id: sourceID)
            for (index, assetID) in (beijing + [paris]).enumerated() {
                try Self.seedAsset(db, id: assetID, sourceID: sourceID, index: index)
            }
            for (index, assetID) in beijing.enumerated() {
                try Self.seedLocation(
                    db,
                    assetID: assetID,
                    latitude: 39.9042 + Double(index) * 0.0001,
                    longitude: 116.4074 + Double(index) * 0.0001,
                    sourceKind: "embeddedGPS"
                )
            }
            try Self.seedLocation(
                db,
                assetID: paris,
                latitude: 48.8566,
                longitude: 2.3522,
                sourceKind: "photosGPS"
            )
        }

        let repository = GRDBWorldMapCatalogRepository(database: database)
        let snapshot = try repository.fetchSnapshot(query: .global)
        let beijingCluster = try XCTUnwrap(
            snapshot.clusters.first(where: { $0.photoCount == beijing.count })
        )

        let fullSelection = try repository.fetchSelection(
            query: beijingCluster.selectionQuery
        )
        XCTAssertEqual(fullSelection.totalPhotoCount, 3)
        XCTAssertEqual(Set(fullSelection.assets.map(\.assetID)), Set(beijing))
        XCTAssertFalse(fullSelection.isTruncated)

        let limitedSelection = try repository.fetchSelection(
            query: beijingCluster.selectionQuery.limited(to: 2)
        )
        XCTAssertEqual(limitedSelection.totalPhotoCount, 3)
        XCTAssertEqual(limitedSelection.assets.count, 2)
        XCTAssertTrue(limitedSelection.isTruncated)
        XCTAssertTrue(Set(limitedSelection.assets.map(\.assetID)).isSubset(of: Set(beijing)))

        XCTAssertThrowsError(
            try repository.fetchSelection(
                query: beijingCluster.selectionQuery.limited(
                    to: WorldMapCatalogSelectionQuery.maximumAssetLimit + 1
                )
            )
        ) { error in
            XCTAssertEqual(error as? WorldMapCatalogError, .invalidQuery)
        }
    }

    func testClusterSelectionRetainsViewportClippingInsideTheSameGridBucket() throws {
        let database = try CatalogDatabase.open(at: makeTempDatabaseURL())
        let sourceID = UUID()
        let visibleAssetID = UUID()
        let outsideViewportAssetID = UUID()

        try database.pool.write { db in
            try Self.seedSource(db, id: sourceID)
            try Self.seedAsset(db, id: visibleAssetID, sourceID: sourceID, index: 0)
            try Self.seedAsset(db, id: outsideViewportAssetID, sourceID: sourceID, index: 1)
            try Self.seedLocation(
                db,
                assetID: visibleAssetID,
                latitude: 39.9042,
                longitude: 116.4082,
                sourceKind: "embeddedGPS"
            )
            try Self.seedLocation(
                db,
                assetID: outsideViewportAssetID,
                latitude: 39.9042,
                longitude: 116.4088,
                sourceKind: "embeddedGPS"
            )
        }

        let repository = GRDBWorldMapCatalogRepository(database: database)
        let snapshot = try repository.fetchSnapshot(
            query: WorldMapCatalogQuery(
                bounds: WorldMapCatalogBounds(
                    west: 116.4081,
                    south: 39.9041,
                    east: 116.4085,
                    north: 39.9045
                )
            )
        )
        XCTAssertEqual(snapshot.clusters.count, 1)
        let cluster = try XCTUnwrap(snapshot.clusters.first)

        let selection = try repository.fetchSelection(query: cluster.selectionQuery)

        XCTAssertEqual(cluster.photoCount, 1)
        XCTAssertEqual(selection.totalPhotoCount, 1)
        XCTAssertEqual(selection.assets.map(\.assetID), [visibleAssetID])

        let galleryPage = try GRDBAssetCatalogQueryRepository(database: database)
            .fetchAssetPage(
                AssetPageRequest(
                    filter: AssetPageFilter(
                        mediaKinds: [.image],
                        worldMapSelection: cluster.selectionQuery
                    ),
                    sort: .newest,
                    cursor: nil,
                    limit: 50
                )
            )
        XCTAssertEqual(galleryPage.items.map(\.assetID), [visibleAssetID])
    }

    func testWorldMapGalleryFilterHandlesAntimeridianAndMapEligibility() throws {
        let database = try CatalogDatabase.open(at: makeTempDatabaseURL())
        let sourceID = UUID()
        let eastAssetID = UUID()
        let westAssetID = UUID()
        let middleAssetID = UUID()
        let missingAssetID = UUID()
        let videoAssetID = UUID()
        let assetIDs = [
            eastAssetID,
            westAssetID,
            middleAssetID,
            missingAssetID,
            videoAssetID,
        ]

        try database.pool.write { db in
            try Self.seedSource(db, id: sourceID)
            for (index, assetID) in assetIDs.enumerated() {
                try Self.seedAsset(db, id: assetID, sourceID: sourceID, index: index)
            }
            try Self.seedLocation(
                db,
                assetID: eastAssetID,
                latitude: 1,
                longitude: 179,
                sourceKind: "embeddedGPS"
            )
            try Self.seedLocation(
                db,
                assetID: westAssetID,
                latitude: -1,
                longitude: -179,
                sourceKind: "photosGPS"
            )
            try Self.seedLocation(
                db,
                assetID: middleAssetID,
                latitude: 0,
                longitude: 0,
                sourceKind: "embeddedGPS"
            )
            try Self.seedLocation(
                db,
                assetID: missingAssetID,
                latitude: 2,
                longitude: 178,
                sourceKind: "embeddedGPS"
            )
            try Self.seedLocation(
                db,
                assetID: videoAssetID,
                latitude: 2,
                longitude: -178,
                sourceKind: "embeddedGPS"
            )
            try db.execute(
                sql: "UPDATE asset SET availability = 'missing' WHERE id = ?",
                arguments: [missingAssetID.uuidString.lowercased()]
            )
            try db.execute(
                sql: "UPDATE asset SET media_kind = 'video' WHERE id = ?",
                arguments: [videoAssetID.uuidString.lowercased()]
            )
        }

        let page = try GRDBAssetCatalogQueryRepository(database: database).fetchAssetPage(
            AssetPageRequest(
                filter: AssetPageFilter(
                    worldMapSelection: WorldMapCatalogSelectionQuery(
                        cellDegrees: 360,
                        longitudeBucket: 0,
                        latitudeBucket: 0,
                        bounds: WorldMapCatalogBounds(
                            west: 170,
                            south: -10,
                            east: -170,
                            north: 10
                        )
                    )
                ),
                sort: .fileNameAscending,
                cursor: nil,
                limit: 50
            )
        )

        XCTAssertEqual(Set(page.items.map(\.assetID)), Set([eastAssetID, westAssetID]))
    }

    func testMapCoordinateProbesPreserveLateViewportMatchesAndRoundedBucketEdges() throws {
        let database = try CatalogDatabase.open(at: makeTempDatabaseURL())
        let sourceID = UUID()
        let roundedIntoBucket = UUID()
        let outsideBucket = UUID()
        try database.pool.write { db in
            try Self.seedSource(db, id: sourceID)
            for index in 0..<128 {
                let assetID = UUID()
                try Self.seedAsset(db, id: assetID, sourceID: sourceID, index: index)
                try Self.seedLocation(db, assetID: assetID, latitude: -0.00001, longitude: -1, sourceKind: "embeddedGPS")
            }
            try Self.seedAsset(db, id: roundedIntoBucket, sourceID: sourceID, index: 128)
            try Self.seedLocation(
                db, assetID: roundedIntoBucket, latitude: -Double.ulpOfOne,
                longitude: -Double.ulpOfOne, sourceKind: "embeddedGPS"
            )
            try Self.seedAsset(db, id: outsideBucket, sourceID: sourceID, index: 129)
            try Self.seedLocation(db, assetID: outsideBucket, latitude: 0, longitude: -1e-10, sourceKind: "embeddedGPS")
            for index in 130..<2_048 {
                try Self.seedAsset(db, id: UUID(), sourceID: sourceID, index: index)
            }
        }

        let repository = GRDBWorldMapCatalogRepository(database: database)
        let empty = try repository.fetchSnapshot(query: WorldMapCatalogQuery(
            bounds: WorldMapCatalogBounds(west: 1, south: -0.000001, east: 2, north: 0.001)
        ))
        XCTAssertTrue(empty.clusters.isEmpty)
        XCTAssertEqual(empty.locatedPhotoCount, 130)

        let visibleQuery = WorldMapCatalogQuery(
            bounds: WorldMapCatalogBounds(west: -0.000001, south: -0.00002, east: 0.000001, north: 0.001)
        )
        let visible = try repository.fetchSnapshot(query: visibleQuery)
        XCTAssertEqual(visible.clusters.reduce(0) { $0 + $1.photoCount }, 2)
        let selection = try repository.fetchSelection(query: WorldMapCatalogSelectionQuery(
            cellDegrees: 0.002, longitudeBucket: 90_000, latitudeBucket: 45_000
        ))
        XCTAssertEqual(selection.totalPhotoCount, 1)
        XCTAssertEqual(selection.assets.map(\.assetID), [roundedIntoBucket])

        // Exhaust the latitude probe before it reaches either visible asset.
        // Ineligible coordinates still occupy space in the coordinate index.
        try database.pool.write { db in
            for index in 2_048..<4_096 {
                let assetID = UUID()
                let latitude = -0.000019 + Double(index - 2_048) * 1e-9
                try Self.seedAsset(db, id: assetID, sourceID: sourceID, index: index)
                try Self.seedLocation(db, assetID: assetID, latitude: latitude, longitude: -1, sourceKind: "embeddedGPS")
            }
            try db.execute(sql: """
                UPDATE asset SET availability = 'missing'
                WHERE id IN (SELECT asset_id FROM asset_location WHERE latitude < -0.00001)
                """)
        }
        XCTAssertEqual(try repository.fetchSnapshot(query: visibleQuery), visible)

        // A complete prefix can cross the antimeridian and retain both
        // inclusive endpoints after more than 64 distinct latitudes.
        try database.pool.write { db in
            for index in 0..<96 {
                let assetID = UUID()
                try Self.seedAsset(db, id: assetID, sourceID: sourceID, index: 4_096 + index)
                try Self.seedLocation(db, assetID: assetID, latitude: 1 + Double(index) / 100, longitude: 20,
                                      sourceKind: "embeddedGPS")
            }
            for (index, longitude) in [-180.0, 180.0].enumerated() {
                let assetID = UUID()
                try Self.seedAsset(db, id: assetID, sourceID: sourceID, index: 4_192 + index)
                try Self.seedLocation(db, assetID: assetID, latitude: 2, longitude: longitude, sourceKind: "embeddedGPS")
            }
        }
        let wrapped = try repository.fetchSnapshot(query: WorldMapCatalogQuery(
            bounds: WorldMapCatalogBounds(west: 179.98, south: 1, east: 180.02, north: 2)
        ))
        XCTAssertEqual(wrapped.clusters.reduce(0) { $0 + $1.photoCount }, 2)
        XCTAssertEqual(Set(wrapped.clusters.map(\.longitude)), [-180, 180])
    }

    func testAnalyzedDenseAndSmallMediaScopesKeepViewportResultsExact() throws {
        let url = try makeTempDatabaseURL()
        let database = try CatalogDatabase.open(at: url)
        let sourceID = UUID()
        try database.pool.write { db in
            try Self.seedSource(db, id: sourceID)
            for index in 0..<2_100 {
                let assetID = UUID()
                let id = assetID.uuidString.lowercased()
                try Self.seedAsset(db, id: assetID, sourceID: sourceID, index: index)
                if index < 12 {
                    try db.execute(sql: "UPDATE asset SET media_kind = 'video' WHERE id = ?", arguments: [id])
                }
                let longitude = index < 1_024 ? (index.isMultiple(of: 2) ? -179.8 : 179.8) : 40.0
                try Self.seedLocation(db, assetID: assetID, latitude: 3 + Double(index % 16) / 20,
                                      longitude: longitude, sourceKind: "embeddedGPS")
                if index == 0 || index == 12 {
                    try db.execute(sql: """
                        INSERT INTO recycle_entry (
                            id, asset_id, source_kind, trashed_at_ms, purge_after_ms,
                            state, created_at_ms, updated_at_ms
                        ) VALUES (?, ?, 'file', 1, 2, ?, 1, 1)
                        """, arguments: [UUID().uuidString.lowercased(), id, index == 0 ? "recycled" : "restored"])
                }
            }
        }

        let bounds = WorldMapCatalogBounds(west: 178, south: 2, east: 182, north: 6)
        let all = WorldMapCatalogQuery(bounds: bounds, mediaScope: .all)
        let videos = WorldMapCatalogQuery(bounds: bounds, mediaScope: .videos)
        let before = GRDBWorldMapCatalogRepository(database: database)
        let expectedAll = try before.fetchSnapshot(query: all)
        let expectedVideos = try before.fetchSnapshot(query: videos)
        XCTAssertEqual(expectedAll.eligiblePhotoCount, 2_099)
        XCTAssertEqual(expectedAll.clusters.reduce(0) { $0 + $1.photoCount }, 1_023)
        XCTAssertEqual(expectedVideos.clusters.reduce(0) { $0 + $1.photoCount }, 11)

        try database.pool.write { db in try db.execute(sql: "ANALYZE") }
        let analyzed = try CatalogDatabase.openWithoutMigration(at: url, readonly: true)
        let after = GRDBWorldMapCatalogRepository(database: analyzed)
        XCTAssertEqual(try after.fetchSnapshot(query: all), expectedAll)
        XCTAssertEqual(try after.fetchSnapshot(query: videos), expectedVideos)
    }

    private static func seedSource(_ db: Database, id: UUID) throws {
        try db.execute(
            sql: """
            INSERT INTO source (
                id, kind, display_name, bookmark, created_at_ms, updated_at_ms
            ) VALUES (?, 'folder', 'World Map Fixture', ?, 1, 1)
            """,
            arguments: [id.uuidString.lowercased(), Data("fixture".utf8)]
        )
    }

    private static func cacheFixtureSnapshot() -> WorldMapCatalogSnapshot {
        WorldMapCatalogSnapshot(
            clusters: [
                WorldMapCatalogCluster(
                    id: "cell-10000000-30-12",
                    longitude: 120.1551,
                    latitude: 30.2741,
                    photoCount: 18,
                    gpsCount: 12,
                    tagCount: 6,
                    displayName: "杭州",
                    selectionQuery: WorldMapCatalogSelectionQuery(
                        cellDegrees: 10,
                        longitudeBucket: 30,
                        latitudeBucket: 12
                    )
                ),
            ],
            eligiblePhotoCount: 24,
            locatedPhotoCount: 18,
            unlocatedPhotoCount: 6
        )
    }

    private static func seedAsset(
        _ db: Database,
        id: UUID,
        sourceID: UUID,
        index: Int
    ) throws {
        try db.execute(
            sql: """
            INSERT INTO asset (
                id, source_id, locator_kind, relative_path, locator_state,
                media_type, width, height, content_revision, availability,
                record_created_at_ms, record_updated_at_ms, file_name, media_kind
            ) VALUES (?, ?, 'file', ?, 'current', 'public.jpeg', 10, 10, 1,
                      'available', 1, 1, ?, 'image')
            """,
            arguments: [
                id.uuidString.lowercased(),
                sourceID.uuidString.lowercased(),
                "photo-\(index).jpg",
                "photo-\(index).jpg",
            ]
        )
    }

    private static func seedLocation(
        _ db: Database,
        assetID: UUID,
        latitude: Double?,
        longitude: Double?,
        sourceKind: String
    ) throws {
        try db.execute(
            sql: """
            INSERT INTO asset_location (
                asset_id, latitude, longitude, source_kind, updated_at_ms
            ) VALUES (?, ?, ?, ?, 1)
            """,
            arguments: [
                assetID.uuidString.lowercased(), latitude, longitude, sourceKind,
            ]
        )
    }

    private static func seedAcceptedTag(
        _ db: Database,
        tagID: UUID,
        name: String,
        assetIDs: [UUID]
    ) throws {
        try db.execute(
            sql: """
            INSERT INTO tag (
                id, name, normalized_name, state, created_at_ms, updated_at_ms, group_id
            ) VALUES (?, ?, ?, 'active', 1, 1, ?)
            """,
            arguments: [
                tagID.uuidString.lowercased(),
                name,
                name,
                TagGroupSeed.placesAndScenes.id.uuidString.lowercased(),
            ]
        )
        for assetID in assetIDs {
            try db.execute(
                sql: """
                INSERT INTO asset_tag_decision (asset_id, tag_id, decision, updated_at_ms)
                VALUES (?, ?, 'accepted', 1)
                """,
                arguments: [assetID.uuidString.lowercased(), tagID.uuidString.lowercased()]
            )
        }
    }
}

private struct StubWorldMapPlaceResolver: WorldMapPlaceResolving {
    let candidates: [WorldMapPlaceCandidate]

    func resolve(query _: String) async throws -> [WorldMapPlaceCandidate] {
        candidates
    }
}

private actor StubNominatimWorldMapDataLoader: NominatimWorldMapDataLoading {
    private let data: Data
    private var url: URL?

    init(data: Data) {
        self.data = data
    }

    func data(for request: URLRequest, cacheKey _: String) async throws -> Data {
        url = request.url
        return data
    }

    func requestedURL() -> URL? {
        url
    }
}

private actor CountingWorldMapPlaceResolver: WorldMapPlaceResolving {
    private let candidates: [WorldMapPlaceCandidate]
    private var callCount = 0

    init(candidates: [WorldMapPlaceCandidate]) {
        self.candidates = candidates
    }

    func resolve(query _: String) async throws -> [WorldMapPlaceCandidate] {
        callCount += 1
        return candidates
    }

    func recordedCallCount() -> Int {
        callCount
    }
}

private actor QueryAwareWorldMapPlaceResolver: WorldMapPlaceResolving {
    private let results: [String: [WorldMapPlaceCandidate]]
    private var queries: [String] = []

    init(results: [String: [WorldMapPlaceCandidate]]) {
        self.results = results
    }

    func resolve(query: String) async throws -> [WorldMapPlaceCandidate] {
        queries.append(query)
        return results[query] ?? []
    }

    func recordedQueries() -> [String] {
        queries
    }
}

private actor QueryAwareWorldMapApplePlaceSearcher: WorldMapApplePlaceSearching {
    struct SearchCall: Sendable, Equatable {
        let query: String
        let region: WorldMapPlaceSearchRegion?
    }

    private let geocoded: [String: [WorldMapPlaceCandidate]]
    private let searched: [String: [WorldMapPlaceCandidate]]
    private var searchCalls: [SearchCall] = []

    init(
        geocoded: [String: [WorldMapPlaceCandidate]],
        searched: [String: [WorldMapPlaceCandidate]]
    ) {
        self.geocoded = geocoded
        self.searched = searched
    }

    func geocode(query: String) async throws -> [WorldMapPlaceCandidate] {
        geocoded[query] ?? []
    }

    func search(
        query: String,
        region: WorldMapPlaceSearchRegion?
    ) async throws -> [WorldMapPlaceCandidate] {
        searchCalls.append(SearchCall(query: query, region: region))
        return searched[query] ?? []
    }

    func recordedSearchCalls() -> [SearchCall] {
        searchCalls
    }
}

@MainActor
final class WorldMapWebKitSmokeTests: XCTestCase {
    func testBundledWorldMapUsesLowSaturationMacaronVisualContract() throws {
        let resources = try worldMapResourcesURL()
        let stylesheet = try String(
            contentsOf: resources.appendingPathComponent("world-map.css"),
            encoding: .utf8
        )
        let renderer = try String(
            contentsOf: resources.appendingPathComponent("world-map.js"),
            encoding: .utf8
        )

        XCTAssertTrue(stylesheet.contains("color-scheme: light"))
        XCTAssertTrue(stylesheet.contains("--map-paper: #f4f1eb"))
        XCTAssertFalse(stylesheet.contains("color-scheme: dark"))
        XCTAssertFalse(stylesheet.contains("scanline"))
        XCTAssertTrue(renderer.contains("[147, 191, 208"))
        XCTAssertTrue(renderer.contains("[182, 168, 201"))
        XCTAssertFalse(renderer.contains("[43, 218, 255"))
        XCTAssertFalse(renderer.contains("wireframe: true"))
    }

    func testBundledWorldMapLoadsLocalRuntimeAndReportsReady() async throws {
        let ready = expectation(description: "WorldMap WebKit bridge ready")
        let handler = WorldMapWebKitMessageHandler(ready: ready)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(handler, name: "worldMapBridge")
        let webView = WKWebView(frame: .init(x: 0, y: 0, width: 1_200, height: 760), configuration: configuration)
        let window = NSWindow(
            contentRect: .init(x: 0, y: 0, width: 1_200, height: 760),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = webView
        window.orderBack(nil)
        defer { window.close() }

        let resources = try worldMapResourcesURL()
        let index = resources.appendingPathComponent("index.html")
        XCTAssertTrue(FileManager.default.fileExists(atPath: index.path))
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: resources.appendingPathComponent("maplibre-gl.js").path
            )
        )
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: resources.appendingPathComponent("maplibre-gl-worker.js").path
            )
        )
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: resources.appendingPathComponent("maplibre-gl-worker-source.js").path
            )
        )
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: resources.appendingPathComponent("natural-earth-countries.js").path
            )
        )

        webView.loadFileURL(index, allowingReadAccessTo: resources)
        await fulfillment(of: [ready], timeout: 15)

        XCTAssertTrue(
            handler.eventTypes.contains("ready"),
            "WebKit bridge events: \(handler.eventTypes), errors: \(handler.renderErrors)"
        )
        XCTAssertFalse(
            handler.eventTypes.contains("renderError"),
            "WebKit bridge events: \(handler.eventTypes), errors: \(handler.renderErrors)"
        )
        configuration.userContentController.removeScriptMessageHandler(forName: "worldMapBridge")
        webView.stopLoading()
    }

    func testBundledWorldMapRestoresInjectedCameraBeforeReportingViewport() async throws {
        let ready = expectation(description: "WorldMap WebKit bridge ready")
        let cameraChanged = expectation(description: "WorldMap restored camera")
        let handler = WorldMapWebKitMessageHandler(
            ready: ready,
            cameraChanged: cameraChanged
        )
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(handler, name: "worldMapBridge")
        configuration.userContentController.addUserScript(
            WKUserScript(
                source: """
                globalThis.ImageAllWorldMapInitialCamera = {
                    centerLongitude: 121.4737,
                    centerLatitude: 31.2304,
                    zoom: 5.25,
                    bearing: 18,
                    pitch: 52
                };
                """,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
        )
        let webView = WKWebView(
            frame: .init(x: 0, y: 0, width: 1_200, height: 760),
            configuration: configuration
        )
        let window = NSWindow(
            contentRect: .init(x: 0, y: 0, width: 1_200, height: 760),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = webView
        window.orderBack(nil)
        defer { window.close() }

        let resources = try worldMapResourcesURL()
        webView.loadFileURL(
            resources.appendingPathComponent("index.html"),
            allowingReadAccessTo: resources
        )
        await fulfillment(of: [ready, cameraChanged], timeout: 15)

        let viewport = try XCTUnwrap(handler.lastViewport)
        XCTAssertEqual(viewport.centerLongitude, 121.4737, accuracy: 0.01)
        XCTAssertEqual(viewport.centerLatitude, 31.2304, accuracy: 0.01)
        XCTAssertEqual(viewport.zoom, 5.25, accuracy: 0.01)
        XCTAssertEqual(viewport.bearing, 18, accuracy: 0.01)
        XCTAssertEqual(viewport.pitch, 52, accuracy: 0.01)

        let selectionStates = try await evaluateJavaScriptString(
            """
            (() => {
                const renderer = window.ImageAllWorldMap;
                const clusters = [
                    { id: "shanghai", longitude: 121.4737, latitude: 31.2304,
                      photoCount: 12, gpsCount: 9, tagCount: 3, displayName: "上海" },
                    { id: "restore-me", longitude: 120.58, latitude: 31.3,
                      photoCount: 8, gpsCount: 7, tagCount: 1, displayName: "苏州" }
                ];
                const state = () => {
                    const { selectedClusterID, keyboardClusterID } = renderer.snapshotState();
                    return [selectedClusterID, keyboardClusterID];
                };
                renderer.updateClusters({ revision: 1, clusters }, "restore-me");
                const restored = state();
                renderer.restoreSelection(null);
                const cleared = state();
                renderer.restoreSelection("restore-me");
                const reselected = state();
                renderer.updateClusters({ revision: 2, clusters: [clusters[0]] }, "restore-me");
                return JSON.stringify([restored, cleared, reselected, state()]);
            })();
            """,
            in: webView
        )
        let states = try JSONDecoder().decode([[String?]].self, from: Data(XCTUnwrap(selectionStates).utf8))
        XCTAssertEqual(states, [
            ["restore-me", "restore-me"],
            [nil, "shanghai"],
            ["restore-me", "restore-me"],
            [nil, "shanghai"],
        ])
        XCTAssertFalse(handler.eventTypes.contains("clusterClicked"))

        configuration.userContentController.removeScriptMessageHandler(forName: "worldMapBridge")
        webView.stopLoading()
    }

    func testBundledWorldMapKeyboardNavigatorSelectsVisibleClusterThroughExistingBridge() async throws {
        let ready = expectation(description: "WorldMap WebKit bridge ready")
        let clusterClicked = expectation(description: "Keyboard navigator selected cluster")
        let handler = WorldMapWebKitMessageHandler(
            ready: ready,
            clusterClicked: clusterClicked
        )
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(handler, name: "worldMapBridge")
        let webView = WKWebView(
            frame: .init(x: 0, y: 0, width: 1_200, height: 760),
            configuration: configuration
        )
        let window = NSWindow(
            contentRect: .init(x: 0, y: 0, width: 1_200, height: 760),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = webView
        window.orderBack(nil)
        defer { window.close() }

        let resources = try worldMapResourcesURL()
        webView.loadFileURL(
            resources.appendingPathComponent("index.html"),
            allowingReadAccessTo: resources
        )
        await fulfillment(of: [ready], timeout: 15)

        let snapshotJSON = try await evaluateJavaScriptString(
            """
            window.ImageAllWorldMap.updateClusters({
                revision: 1,
                clusters: [
                    {
                        id: "shanghai", longitude: 121.4737, latitude: 31.2304,
                        photoCount: 42, gpsCount: 30, tagCount: 12, displayName: "上海"
                    },
                    {
                        id: "paris", longitude: 2.3522, latitude: 48.8566,
                        photoCount: 30, gpsCount: 20, tagCount: 10, displayName: "巴黎"
                    },
                    {
                        id: "new-york", longitude: -74.006, latitude: 40.7128,
                        photoCount: 20, gpsCount: 18, tagCount: 2, displayName: "纽约"
                    }
                ]
            });
            const navigatorElement = document.getElementById("cluster-navigator");
            const current = document.getElementById("cluster-navigator-current");
            current.focus();
            navigatorElement.dispatchEvent(new KeyboardEvent("keydown", {
                key: "ArrowRight", bubbles: true, cancelable: true
            }));
            current.click();
            JSON.stringify({
                clusterID: current.dataset.clusterId,
                label: current.getAttribute("aria-label"),
                selectedClusterID: window.ImageAllWorldMap.snapshotState().selectedClusterID,
                previousDisabled: document.getElementById("cluster-navigator-previous").disabled,
                nextDisabled: document.getElementById("cluster-navigator-next").disabled
            });
            """,
            in: webView
        )
        await fulfillment(of: [clusterClicked], timeout: 3)

        let snapshotData = try XCTUnwrap(snapshotJSON?.data(using: .utf8))
        let snapshot = try XCTUnwrap(
            JSONSerialization.jsonObject(with: snapshotData) as? [String: Any]
        )
        XCTAssertEqual(snapshot["clusterID"] as? String, "paris")
        XCTAssertEqual(snapshot["selectedClusterID"] as? String, "paris")
        XCTAssertTrue((snapshot["label"] as? String)?.contains("巴黎，30 项影像") == true)
        XCTAssertEqual(snapshot["previousDisabled"] as? Bool, false)
        XCTAssertEqual(snapshot["nextDisabled"] as? Bool, false)
        XCTAssertEqual(handler.clusterClickedIDs, ["paris"])
        XCTAssertFalse(
            handler.eventTypes.contains("renderError"),
            "WebKit bridge events: \(handler.eventTypes), errors: \(handler.renderErrors)"
        )

        configuration.userContentController.removeScriptMessageHandler(forName: "worldMapBridge")
        webView.stopLoading()
    }

    private func worldMapResourcesURL() throws -> URL {
        let testBundleURL = Bundle(for: Self.self).bundleURL
        let appBundleURL = testBundleURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try XCTUnwrap(Bundle(url: appBundleURL)?.resourceURL)
            .appendingPathComponent("WorldMap", isDirectory: true)
    }

    private func evaluateJavaScriptString(
        _ source: String,
        in webView: WKWebView
    ) async throws -> String? {
        try await withCheckedThrowingContinuation { continuation in
            webView.evaluateJavaScript(source) { result, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: result as? String)
                }
            }
        }
    }
}

@MainActor
private final class WorldMapWebKitMessageHandler: NSObject, WKScriptMessageHandler {
    private let ready: XCTestExpectation
    private let cameraChanged: XCTestExpectation?
    private let clusterClicked: XCTestExpectation?
    private var hasFulfilledReady = false
    private var hasFulfilledCameraChanged = false
    private var hasFulfilledClusterClicked = false
    private(set) var eventTypes: [String] = []
    private(set) var renderErrors: [String] = []
    private(set) var lastViewport: WorldMapViewport?
    private(set) var clusterClickedIDs: [String] = []

    init(
        ready: XCTestExpectation,
        cameraChanged: XCTestExpectation? = nil,
        clusterClicked: XCTestExpectation? = nil
    ) {
        self.ready = ready
        self.cameraChanged = cameraChanged
        self.clusterClicked = clusterClicked
    }

    func userContentController(
        _: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard message.name == "worldMapBridge",
              let body = message.body as? [String: Any],
              let type = body["type"] as? String
        else {
            return
        }
        eventTypes.append(type)
        if type == "renderError", let errorMessage = body["message"] as? String {
            renderErrors.append(errorMessage)
        }
        if type == "ready", !hasFulfilledReady {
            hasFulfilledReady = true
            ready.fulfill()
        }
        if type == "cameraChanged",
           let viewportObject = body["viewport"],
           JSONSerialization.isValidJSONObject(viewportObject),
           let viewportData = try? JSONSerialization.data(withJSONObject: viewportObject),
           let viewport = try? JSONDecoder().decode(WorldMapViewport.self, from: viewportData)
        {
            lastViewport = viewport
            if !hasFulfilledCameraChanged {
                hasFulfilledCameraChanged = true
                cameraChanged?.fulfill()
            }
        }
        if type == "clusterClicked", let clusterID = body["clusterID"] as? String {
            clusterClickedIDs.append(clusterID)
            if !hasFulfilledClusterClicked {
                hasFulfilledClusterClicked = true
                clusterClicked?.fulfill()
            }
        }
    }
}

@MainActor
private final class FakeLibraryOriginalAssetOpener: LibraryOriginalAssetOpening {
    private(set) var openedAssetIDs: [UUID] = []

    func openOriginalAsset(assetID: UUID) async throws {
        openedAssetIDs.append(assetID)
    }
}

@MainActor
private final class FakeLibraryVideoPlaybackProvider: LibraryVideoPlaybackProviding {
    private(set) var preparedAssetIDs: [UUID] = []
    private let releases = VideoPlaybackReleaseCounter()

    var releaseCount: Int {
        releases.value
    }

    func prepareVideoPlayback(assetID: UUID) async throws -> LibraryVideoPlaybackResource {
        preparedAssetIDs.append(assetID)
        let releases = releases
        return LibraryVideoPlaybackResource(
            url: URL(fileURLWithPath: "/tmp/\(assetID.uuidString).mov")
        ) {
            releases.increment()
        }
    }
}

private final class VideoPlaybackReleaseCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.withLock { count }
    }

    func increment() {
        lock.withLock { count += 1 }
    }
}

private final class StubLibrarySlimmingScanPort: LibrarySlimmingScanPort, @unchecked Sendable {
    var lastScanAssetIDs: [UUID] = []
    var lastSeedAssetIDs: [UUID] = []
    var lastUniverseAssetIDs: [UUID] = []
    var seedClusters: [SlimmingCluster] = []

    func scan(
        assetIDs: [UUID],
        onProgress: LibrarySlimmingScanProgressHandler?
    ) throws -> LibrarySlimmingScanResult {
        lastScanAssetIDs = assetIDs
        onProgress?(
            LibrarySlimmingScanProgress(phase: .clustering, completed: 1, total: 1)
        )
        return LibrarySlimmingScanResult(
            clusters: [],
            pendingAnalysisAssetIDs: [],
            analyzedAssetCount: assetIDs.count,
            policyVersion: NearDuplicateScenePolicy.policyVersion
        )
    }

    func scanCatalog(onProgress: LibrarySlimmingScanProgressHandler?) throws -> LibrarySlimmingScanResult {
        try scan(assetIDs: [], onProgress: onProgress)
    }

    func scanSeeds(
        seedAssetIDs: [UUID],
        universeAssetIDs: [UUID],
        onProgress: LibrarySlimmingScanProgressHandler?
    ) throws -> LibrarySlimmingScanResult {
        lastSeedAssetIDs = seedAssetIDs
        lastUniverseAssetIDs = universeAssetIDs
        onProgress?(
            LibrarySlimmingScanProgress(phase: .clustering, completed: 1, total: 1)
        )
        return LibrarySlimmingScanResult(
            clusters: seedClusters,
            pendingAnalysisAssetIDs: [],
            analyzedAssetCount: universeAssetIDs.count,
            policyVersion: NearDuplicateScenePolicy.policyVersion
        )
    }
}

private final class FakeLibrarySlimmingAnalysisJobPort:
    LibrarySlimmingAnalysisJobPort,
    @unchecked Sendable
{
    private let lock = NSLock()
    private let snapshotValue: LibrarySlimmingAnalysisJobSnapshot
    private let summaryValue: LibrarySlimmingAnalysisJobSummary
    private let enqueueError: FingerprintCompletionError?
    private var storedEnqueuedAssetIDs: [UUID] = []
    private var storedReviewDispositions:
        [UUID: LibrarySlimmingClusterReviewDisposition] = [:]

    init(
        snapshot: LibrarySlimmingAnalysisJobSnapshot,
        summary: LibrarySlimmingAnalysisJobSummary,
        reviewDispositions: [UUID: LibrarySlimmingClusterReviewDisposition] = [:],
        enqueueError: FingerprintCompletionError? = nil
    ) {
        snapshotValue = snapshot
        summaryValue = summary
        self.enqueueError = enqueueError
        storedReviewDispositions = reviewDispositions
    }

    var enqueuedAssetIDs: [UUID] {
        lock.withLock { storedEnqueuedAssetIDs }
    }

    func reviewDisposition(for clusterID: UUID) -> LibrarySlimmingClusterReviewDisposition? {
        lock.withLock { storedReviewDispositions[clusterID] }
    }

    func enqueue(
        mode _: LibrarySlimmingAnalyzeMode,
        assetIDs: [UUID],
        seedAssetIDs _: [UUID]
    ) throws -> LibrarySlimmingAnalysisJobSnapshot {
        if let enqueueError { throw enqueueError }
        lock.withLock {
            storedEnqueuedAssetIDs = assetIDs
        }
        return snapshotValue
    }

    func runPending() throws {}

    func pause(jobID _: UUID) throws -> LibrarySlimmingAnalysisJobSnapshot {
        snapshotValue
    }

    func resume(jobID _: UUID) throws -> LibrarySlimmingAnalysisJobSnapshot {
        snapshotValue
    }

    func snapshot(jobID _: UUID) throws -> LibrarySlimmingAnalysisJobSnapshot {
        snapshotValue
    }

    func latestActiveOrCompleted() throws -> LibrarySlimmingAnalysisJobSnapshot? {
        snapshotValue
    }

    func listJobs() throws -> [LibrarySlimmingAnalysisJobSummary] {
        [summaryValue]
    }

    func clusterReviewDispositions(
        jobID _: UUID
    ) throws -> [UUID: LibrarySlimmingClusterReviewDisposition] {
        lock.withLock { storedReviewDispositions }
    }

    func setClusterReviewDisposition(
        jobID _: UUID,
        clusterID: UUID,
        disposition: LibrarySlimmingClusterReviewDisposition?
    ) throws {
        lock.withLock {
            if let disposition {
                storedReviewDispositions[clusterID] = disposition
            } else {
                storedReviewDispositions.removeValue(forKey: clusterID)
            }
        }
    }

    func delete(jobID _: UUID) throws {}
}

private final class ResumeLibrarySlimmingAnalysisJobPort:
    LibrarySlimmingAnalysisJobPort,
    @unchecked Sendable
{
    private let lock = NSLock()
    private let jobID: UUID
    private let failsRunPending: Bool
    private let blocksRunPending: Bool
    private let runPendingReleaseSemaphore = DispatchSemaphore(value: 0)
    private let mediaKind: MediaKind
    private var storedState: JobState
    private var storedResumeCallCount = 0
    private var storedRunPendingCallCount = 0
    private var storedHasStartedBlockedRunPending = false

    init(
        jobID: UUID,
        failsRunPending: Bool = false,
        blocksRunPending: Bool = false,
        mediaKind: MediaKind = .image,
        initialState: JobState = .paused
    ) {
        self.jobID = jobID
        self.failsRunPending = failsRunPending
        self.blocksRunPending = blocksRunPending
        self.mediaKind = mediaKind
        storedState = initialState
    }

    var resumeCallCount: Int {
        lock.withLock { storedResumeCallCount }
    }

    var runPendingCallCount: Int {
        lock.withLock { storedRunPendingCallCount }
    }

    var hasStartedBlockedRunPending: Bool {
        lock.withLock { storedHasStartedBlockedRunPending }
    }

    func releaseBlockedRunPending() {
        runPendingReleaseSemaphore.signal()
    }

    func setState(_ state: JobState) {
        lock.withLock {
            storedState = state
        }
    }

    func enqueue(
        mode _: LibrarySlimmingAnalyzeMode,
        assetIDs _: [UUID],
        seedAssetIDs _: [UUID]
    ) throws -> LibrarySlimmingAnalysisJobSnapshot {
        snapshotValue()
    }

    func runPending() throws {
        lock.withLock {
            storedRunPendingCallCount += 1
            storedState = .running
            storedHasStartedBlockedRunPending = blocksRunPending
        }
        if failsRunPending {
            throw NSError(
                domain: "ImageAllTests.LibrarySlimming",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "测试工作器启动失败"]
            )
        }
        if blocksRunPending {
            runPendingReleaseSemaphore.wait()
        }
        lock.withLock {
            storedState = .completed
        }
    }

    func pause(jobID _: UUID) throws -> LibrarySlimmingAnalysisJobSnapshot {
        snapshotValue()
    }

    func resume(jobID _: UUID) throws -> LibrarySlimmingAnalysisJobSnapshot {
        lock.withLock {
            storedResumeCallCount += 1
            storedState = .pending
        }
        return snapshotValue()
    }

    func snapshot(jobID _: UUID) throws -> LibrarySlimmingAnalysisJobSnapshot {
        snapshotValue()
    }

    func latestActiveOrCompleted() throws -> LibrarySlimmingAnalysisJobSnapshot? {
        snapshotValue()
    }

    func listJobs() throws -> [LibrarySlimmingAnalysisJobSummary] {
        let state = lock.withLock { storedState }
        return [
            LibrarySlimmingAnalysisJobSummary(
                jobID: jobID,
                mode: .currentFilter,
                mediaKind: mediaKind,
                state: state,
                controlRequest: .none,
                progress: JobProgress(completed: 23_040, total: 28_645),
                attempts: 1,
                maxAttempts: 10,
                memberCount: 28_645,
                seedCount: 0,
                clusterCount: 0,
                hasResult: false,
                createdAtMs: 1,
                updatedAtMs: 1
            ),
        ]
    }

    func delete(jobID _: UUID) throws {}

    private func snapshotValue() -> LibrarySlimmingAnalysisJobSnapshot {
        LibrarySlimmingAnalysisJobSnapshot(
            jobID: jobID,
            state: lock.withLock { storedState },
            controlRequest: .none,
            progress: JobProgress(completed: 23_040, total: 28_645),
            result: nil
        )
    }
}

private final class FakeLibrarySlimmingRecyclePort: LibrarySlimmingRecyclePort, @unchecked Sendable {
    private let lock = NSLock()
    private var storedMoveOutcomes: [LibrarySlimmingRecycleMoveOutcome]
    private var storedEntries: [RecycleEntryRecord]
    private var storedEntriesAfterMoves: [[RecycleEntryRecord]]
    private var storedEntriesAfterRestores: [[RecycleEntryRecord]]
    private var remainingRestoreAuthorizationFailures: Int
    private var storedMoveAssetIDCalls: [[UUID]] = []
    private var storedFastDeleteAssetIDCalls: [[UUID]] = []
    private var storedFastDeletedAssetIDs: Set<UUID> = []
    private var storedRestoreEntryIDCalls: [UUID] = []
    private var storedDiscardPreflightEntryIDCalls: [UUID] = []
    private var storedRetryInterruptedEntryIDCalls: [UUID] = []
    private var storedRecoverCallCount = 0
    private var storedReconcileCallCount = 0
    private var storedEnqueuePurgeCallCount = 0
    private var storedIdenticalCleanupMoveCallCount = 0
    private var storedIdenticalCleanupVerificationCallCount = 0
    private let storedRestoredAssetReplacements: [UUID: UUID]
    private var storedIdenticalCleanupPlan: LibrarySlimmingIdenticalCleanupPlan?
    private var storedIdenticalCleanupVerification:
        LibrarySlimmingIdenticalCleanupVerification?
    private let blocksMove: Bool
    private let blocksList: Bool
    private let moveReleaseSemaphore = DispatchSemaphore(value: 0)
    private let listStartedSemaphore = DispatchSemaphore(value: 0)
    private let listReleaseSemaphore = DispatchSemaphore(value: 0)

    init(
        identicalCleanupPlan: LibrarySlimmingIdenticalCleanupPlan? = nil,
        identicalCleanupVerification: LibrarySlimmingIdenticalCleanupVerification? = nil,
        moveOutcomes: [LibrarySlimmingRecycleMoveOutcome] = [],
        entries: [RecycleEntryRecord] = [],
        entriesAfterMoves: [[RecycleEntryRecord]] = [],
        entriesAfterRestores: [[RecycleEntryRecord]] = [],
        restoreAuthorizationFailures: Int = 0,
        restoredAssetReplacements: [UUID: UUID] = [:],
        blocksMove: Bool = false,
        blocksList: Bool = false
    ) {
        storedIdenticalCleanupPlan = identicalCleanupPlan
        storedIdenticalCleanupVerification = identicalCleanupVerification
        storedMoveOutcomes = moveOutcomes
        storedEntries = entries
        storedEntriesAfterMoves = entriesAfterMoves
        storedEntriesAfterRestores = entriesAfterRestores
        remainingRestoreAuthorizationFailures = restoreAuthorizationFailures
        storedRestoredAssetReplacements = restoredAssetReplacements
        self.blocksMove = blocksMove
        self.blocksList = blocksList
    }

    func makeIdenticalCleanupPlan(
        clusters _: [SlimmingCluster]
    ) throws -> LibrarySlimmingIdenticalCleanupPlan {
        try lock.withLock {
            guard let storedIdenticalCleanupPlan else {
                throw LibrarySlimmingRecycleError.cleanupPlanningUnavailable
            }
            return storedIdenticalCleanupPlan
        }
    }

    var moveAssetIDCalls: [[UUID]] {
        lock.withLock { storedMoveAssetIDCalls }
    }

    var fastDeleteAssetIDCalls: [[UUID]] {
        lock.withLock { storedFastDeleteAssetIDCalls }
    }

    func setIdenticalCleanupPlan(_ plan: LibrarySlimmingIdenticalCleanupPlan?) {
        lock.withLock { storedIdenticalCleanupPlan = plan }
    }

    var identicalCleanupVerificationCallCount: Int {
        lock.withLock { storedIdenticalCleanupVerificationCallCount }
    }

    var identicalCleanupMoveCallCount: Int {
        lock.withLock { storedIdenticalCleanupMoveCallCount }
    }

    func moveIdenticalCleanupAssetsToRecycle(
        plan: LibrarySlimmingIdenticalCleanupPlan,
        onProgress: @escaping LibrarySlimmingRecycleMoveProgressHandler
    ) throws -> LibrarySlimmingRecycleMoveOutcome {
        lock.withLock {
            storedIdenticalCleanupMoveCallCount += 1
        }
        return try moveAssetsToRecycle(
            assetIDs: plan.assetIDsToRecycle,
            onProgress: onProgress
        )
    }

    func verifyIdenticalCleanup(
        plan _: LibrarySlimmingIdenticalCleanupPlan
    ) throws -> LibrarySlimmingIdenticalCleanupVerification {
        try lock.withLock {
            storedIdenticalCleanupVerificationCallCount += 1
            guard let storedIdenticalCleanupVerification else {
                throw LibrarySlimmingRecycleError.cleanupPlanningUnavailable
            }
            return storedIdenticalCleanupVerification
        }
    }

    var restoreEntryIDCalls: [UUID] {
        lock.withLock { storedRestoreEntryIDCalls }
    }

    var discardPreflightEntryIDCalls: [UUID] {
        lock.withLock { storedDiscardPreflightEntryIDCalls }
    }

    var retryInterruptedEntryIDCalls: [UUID] {
        lock.withLock { storedRetryInterruptedEntryIDCalls }
    }

    var recoverCallCount: Int {
        lock.withLock { storedRecoverCallCount }
    }

    var enqueuePurgeCallCount: Int {
        lock.withLock { storedEnqueuePurgeCallCount }
    }

    var reconcileCallCount: Int {
        lock.withLock { storedReconcileCallCount }
    }

    func moveAssetsToRecycle(
        assetIDs: [UUID]
    ) throws -> LibrarySlimmingRecycleMoveOutcome {
        lock.withLock {
            storedMoveAssetIDCalls.append(assetIDs)
            guard !storedMoveOutcomes.isEmpty else {
                return LibrarySlimmingRecycleMoveOutcome(
                    recycledEntryIDs: [],
                    skippedPhotosAssetIDs: [],
                    failedAssetIDs: [],
                    authorizationRequiredSourceIDs: [],
                    authorizationRequiredAssetIDs: [],
                    authorizationDeniedPhotosAssetIDs: []
                )
            }
            let outcome = storedMoveOutcomes.removeFirst()
            if !storedEntriesAfterMoves.isEmpty {
                storedEntries = storedEntriesAfterMoves.removeFirst()
            }
            return outcome
        }
    }

    func moveAssetsToRecycle(
        assetIDs: [UUID],
        onProgress: @escaping LibrarySlimmingRecycleMoveProgressHandler
    ) throws -> LibrarySlimmingRecycleMoveOutcome {
        let completedCount = blocksMove ? min(1, assetIDs.count) : assetIDs.count
        onProgress(
            LibrarySlimmingRecycleMoveProgress(
                completedAssetCount: completedCount,
                totalAssetCount: assetIDs.count
            )
        )
        if blocksMove {
            _ = moveReleaseSemaphore.wait(timeout: .now() + 5)
        }
        return try moveAssetsToRecycle(assetIDs: assetIDs)
    }

    func deleteAssetsImmediately(
        assetIDs: [UUID],
        onProgress: @escaping LibrarySlimmingRecycleMoveProgressHandler
    ) throws -> LibrarySlimmingRecycleMoveOutcome {
        onProgress(
            LibrarySlimmingRecycleMoveProgress(
                completedAssetCount: assetIDs.count,
                totalAssetCount: assetIDs.count
            )
        )
        if blocksMove {
            _ = moveReleaseSemaphore.wait(timeout: .now() + 5)
        }
        return lock.withLock {
            storedFastDeleteAssetIDCalls.append(assetIDs)
            guard !storedMoveOutcomes.isEmpty else {
                storedFastDeletedAssetIDs.formUnion(assetIDs)
                return LibrarySlimmingRecycleMoveOutcome(
                    recycledEntryIDs: [],
                    permanentlyDeletedAssetIDs: assetIDs,
                    skippedPhotosAssetIDs: [],
                    failedAssetIDs: [],
                    authorizationRequiredSourceIDs: [],
                    authorizationRequiredAssetIDs: [],
                    authorizationDeniedPhotosAssetIDs: []
                )
            }
            let outcome = storedMoveOutcomes.removeFirst()
            storedFastDeletedAssetIDs.formUnion(outcome.permanentlyDeletedAssetIDs)
            return outcome
        }
    }

    func releaseBlockedMove() {
        moveReleaseSemaphore.signal()
    }

    func listRecycledEntries() throws -> [RecycleEntryRecord] {
        if blocksList {
            listStartedSemaphore.signal()
            _ = listReleaseSemaphore.wait(timeout: .now() + 5)
        }
        return lock.withLock { storedEntries }
    }

    func waitUntilListRefreshStarts() -> Bool {
        listStartedSemaphore.wait(timeout: .now() + 5) == .success
    }

    func releaseBlockedListRefresh() {
        listReleaseSemaphore.signal()
    }

    func restore(entryID: UUID) throws {
        try lock.withLock {
            storedRestoreEntryIDCalls.append(entryID)
            if remainingRestoreAuthorizationFailures > 0 {
                remainingRestoreAuthorizationFailures -= 1
                throw LibrarySlimmingRecycleError.mutationAuthorizationRequired
            }
            if !storedEntriesAfterRestores.isEmpty {
                storedEntries = storedEntriesAfterRestores.removeFirst()
            }
        }
    }

    func discardFailedPreflightEntry(entryID: UUID) throws {
        try lock.withLock {
            guard let entry = storedEntries.first(where: { $0.id == entryID }),
                  entry.isDiscardablePreflightFailure
            else {
                throw LibrarySlimmingRecycleError.invalidState
            }
            storedDiscardPreflightEntryIDCalls.append(entryID)
            storedEntries.removeAll { $0.id == entryID }
        }
    }

    func retryInterruptedEntry(entryID: UUID) throws {
        try lock.withLock {
            guard let entry = storedEntries.first(where: { $0.id == entryID }),
                  entry.resolution == .retryInterruptedOperation
            else {
                throw LibrarySlimmingRecycleError.invalidState
            }
            storedRetryInterruptedEntryIDCalls.append(entryID)
        }
    }

    func purgeNow(entryID _: UUID) throws {}

    func purgeExpired(nowMs _: Int64) throws -> Int { 0 }

    func enqueuePurgeExpired() throws {
        lock.withLock { storedEnqueuePurgeCallCount += 1 }
    }

    func recoverInterruptedOperations() throws -> Int {
        lock.withLock {
            storedRecoverCallCount += 1
            return 0
        }
    }

    func reconcilePhotosRecycleEntries() throws -> Int {
        lock.withLock {
            storedReconcileCallCount += 1
            return 0
        }
    }

    func slimmingHiddenAssetIDs(from assetIDs: [UUID]) throws -> Set<UUID> {
        lock.withLock {
            Set(
                storedEntries
                    .filter { entry in
                        assetIDs.contains(entry.assetID)
                            && entry.state == .recycled
                    }
                    .map(\.assetID)
            )
            .union(storedFastDeletedAssetIDs.intersection(assetIDs))
        }
    }

    func restoredAssetReplacements(from assetIDs: [UUID]) throws -> [UUID: UUID] {
        lock.withLock {
            storedRestoredAssetReplacements.filter { assetIDs.contains($0.key) }
        }
    }
}

@MainActor
private final class FakeFolderMutationAuthorizationPort: FolderMutationAuthorizationPort {
    private(set) var authorizedSourceIDs: [UUID] = []
    private let outcome: FolderMutationAuthorizationOutcome

    init(outcome: FolderMutationAuthorizationOutcome? = nil) {
        self.outcome = outcome ?? .authorized(sourceID: UUID())
    }

    func authorizeMutation(sourceID: UUID) async throws -> FolderMutationAuthorizationOutcome {
        authorizedSourceIDs.append(sourceID)
        switch outcome {
        case .authorized:
            return .authorized(sourceID: sourceID)
        case .cancelled:
            return .cancelled
        }
    }
}

private final class RecordingPhotosLibraryMutationPort: PhotosLibraryMutationPort, @unchecked Sendable {
    private let authorization: PhotosAuthorizationState
    private(set) var requestAuthorizationCallCount = 0

    init(authorization: PhotosAuthorizationState) {
        self.authorization = authorization
    }

    func authorizationState() -> PhotosAuthorizationState {
        authorization
    }

    func requestAuthorization() async -> PhotosAuthorizationState {
        requestAuthorizationCallCount += 1
        return authorization
    }

    func moveToRecentlyDeleted(localIdentifiers _: [String]) throws -> [String] {
        []
    }

    func presence(localIdentifier _: String) throws -> PhotosAssetPresence {
        .missing
    }
}

private final class RecordingLibraryAssetAbsolutePathResolver:
    LibraryAssetAbsolutePathResolving,
    @unchecked Sendable
{
    private let lock = NSLock()
    private let result: LibraryAssetAbsolutePathResolution
    private var storedRequests: [[UUID]] = []

    init(result: LibraryAssetAbsolutePathResolution) {
        self.result = result
    }

    var requests: [[UUID]] {
        lock.withLock { storedRequests }
    }

    func resolveAbsolutePaths(assetIDs: [UUID]) throws -> LibraryAssetAbsolutePathResolution {
        lock.withLock { storedRequests.append(assetIDs) }
        return result
    }
}

@MainActor
private final class RecordingLibraryAssetPathClipboard: LibraryAssetPathClipboardWriting {
    private(set) var writes: [[String]] = []

    func writeAbsolutePaths(_ paths: [String]) -> Bool {
        writes.append(paths)
        return true
    }
}

private final class LibraryWorkspaceManualIdleClock: IdlePrewarmClock, @unchecked Sendable {
    var now: TimeInterval

    init(now: TimeInterval) {
        self.now = now
    }
}

private final class LibraryWorkspaceIdlePrewarmPreference:
    IdleThumbnailPrewarmPreferenceStore,
    @unchecked Sendable
{
    var isEnabled: Bool

    init(isEnabled: Bool) {
        self.isEnabled = isEnabled
    }
}

private struct FixedContextualTagFeedPort: ContextualTagFeedPort {
    let group: ContextualTagFeedGroup

    func generate(tagID _: UUID, anchorAssetID _: UUID, timestampMs _: Int64) throws
        -> ContextualTagFeedGroup?
    {
        nil
    }

    func pendingCount(tagIDs: Set<UUID>?) throws -> Int {
        tagIDs.map { $0.contains(group.tagID) ? 1 : 0 } ?? 1
    }

    func fetchPendingGroups(limit: Int, tagIDs: Set<UUID>?) throws -> [ContextualTagFeedGroup] {
        guard limit > 0, tagIDs.map({ $0.contains(group.tagID) }) ?? true else { return [] }
        return [group]
    }

    func refreshRecentAcceptedAnchors(
        limit _: Int,
        tagIDs _: Set<UUID>?,
        timestampMs _: Int64
    ) throws -> Int {
        0
    }

    func dismiss(feedID _: UUID, revision _: Int, timestampMs _: Int64) throws {}

    func resolve(
        feedID _: UUID,
        revision _: Int,
        selectedAssetIDs _: [UUID],
        decision _: PersistableTagDecision,
        timestampMs _: Int64
    ) throws -> TagMutationPriorStateSnapshot {
        throw ContextualTagFeedError.persistenceFailure
    }

    func undoResolution(
        _: ContextualTagFeedResolutionUndo,
        timestampMs _: Int64
    ) throws {
        throw ContextualTagFeedError.persistenceFailure
    }
}

private final class RecordingContextualTagFeedPort: ContextualTagFeedPort, @unchecked Sendable {
    private let lock = NSLock()
    private var storedGeneratedTagIDs: [UUID] = []
    private var storedRefreshRecentCallCount = 0

    func generatedTagIDs() -> [UUID] {
        lock.withLock { storedGeneratedTagIDs }
    }

    func refreshRecentCallCount() -> Int {
        lock.withLock { storedRefreshRecentCallCount }
    }

    func generate(tagID: UUID, anchorAssetID _: UUID, timestampMs _: Int64) throws
        -> ContextualTagFeedGroup?
    {
        lock.withLock { storedGeneratedTagIDs.append(tagID) }
        return nil
    }

    func pendingCount(tagIDs _: Set<UUID>?) throws -> Int { 0 }

    func fetchPendingGroups(limit _: Int, tagIDs _: Set<UUID>?) throws
        -> [ContextualTagFeedGroup]
    {
        []
    }

    func refreshRecentAcceptedAnchors(
        limit _: Int,
        tagIDs _: Set<UUID>?,
        timestampMs _: Int64
    ) throws -> Int {
        lock.withLock { storedRefreshRecentCallCount += 1 }
        return 0
    }

    func dismiss(feedID _: UUID, revision _: Int, timestampMs _: Int64) throws {}

    func resolve(
        feedID _: UUID,
        revision _: Int,
        selectedAssetIDs _: [UUID],
        decision _: PersistableTagDecision,
        timestampMs _: Int64
    ) throws -> TagMutationPriorStateSnapshot {
        throw ContextualTagFeedError.persistenceFailure
    }

    func undoResolution(
        _: ContextualTagFeedResolutionUndo,
        timestampMs _: Int64
    ) throws {
        throw ContextualTagFeedError.persistenceFailure
    }
}

final class FakeLibraryWorkspaceService: LibraryWorkspacePort, @unchecked Sendable {
    var sceneReviewTags: GRDBTagCatalogRepository?
    var sourceImportFixture: SourceImportUIFixture?
    var fixtureImages: LibraryAssetImageLoader?
    func fetchGalleryOverview() throws -> GalleryOverviewSnapshot {
        guard let fixture = sourceImportFixture else { return .empty }
        return try GRDBAssetCatalogQueryRepository(database: fixture.database).fetchGalleryOverview()
    }

    func interruptedImports(sourceID: UUID) throws -> [InterruptedFolderImport] {
        try sourceImportFixture?.importer.interruptedImports(sourceID: sourceID) ?? []
    }

    func cleanInterruptedImport(sourceID: UUID, batchID: UUID) throws {
        guard let fixture = sourceImportFixture else { throw FolderMediaImportError.invalidInput }
        try fixture.importer.cleanInterruptedImport(sourceID: sourceID, batchID: batchID)
    }

    func importMedia(sourceID: UUID, inputs: [URL]) throws -> FolderMediaImportResult {
        guard let fixture = sourceImportFixture else { throw FolderMediaImportError.invalidInput }
        return try fixture.importer.importMedia(sourceID: sourceID, inputs: inputs)
    }

    // Set before starting the synthetic UI; only this fixture delegates to real catalog queries.
    var mapFixtureDatabase: CatalogDatabase?
    private var storedMapFixtureObservations: [[String: String]] = []
    var mapFixtureObservations: [[String: String]] { lock.withLock { storedMapFixtureObservations } }

    func fetchWorldMapSnapshot(query: WorldMapCatalogQuery) throws -> WorldMapCatalogSnapshot {
        guard let database = mapFixtureDatabase else { return .empty }
        let snapshot = try GRDBWorldMapCatalogRepository(database: database).fetchSnapshot(query: query)
        lock.withLock { storedMapFixtureObservations.append(["kind": "snapshot", "scope": query.effectiveMediaScope.rawValue,
            "located": String(snapshot.locatedPhotoCount), "unlocated": String(snapshot.unlocatedPhotoCount)]) }
        return snapshot
    }

    func fetchWorldMapSelection(query: WorldMapCatalogSelectionQuery) throws -> WorldMapCatalogSelection {
        guard let database = mapFixtureDatabase else { return .empty }
        let selection = try GRDBWorldMapCatalogRepository(database: database).fetchSelection(query: query)
        lock.withLock { storedMapFixtureObservations.append(["kind": "selection", "scope": query.effectiveMediaScope.rawValue,
            "count": String(selection.totalPhotoCount)]) }
        return selection
    }

    private let lock = NSLock()
    private let connectedSource: LibrarySourceSummary
    private let reconciledItems: [AssetGridItemProjection]
    private var storedSources: [LibrarySourceSummary] = []
    private var storedItems: [AssetGridItemProjection] = []
    private var storedReconcileRunCount = 0
    private var storedReconcileRunSourceIDCalls: [Set<UUID>?] = []
    private var storedLibrarySlimmingJobRunCount = 0
    private var storedPhotosConnectCallCount = 0
    private var storedPhotosSyncCallCount = 0
    private var storedPhotosFullRepairCallCount = 0
    private var storedPhotosReactivateCallCount = 0
    private var storedLastPhotosSyncSourceID: UUID?
    private var storedLastPhotosFullRepairSourceID: UUID?
    private var lastPhotosReactivateSourceID: UUID?
    private var storedPhotosLibrarySupportedImageCount = 0
    private var storedPhotosCatalogAssetCount = 0
    private var storedSourceIsReconcileClean = false
    private var storedHasPendingCatalogReconcileJobs = true
    private var storedPhotosRebindCallCount = 0
    private var storedPhotosReconcileRunCount = 0
    private var storedReauthorizeCallCount = 0
    private var storedDisableCallCount = 0
    private var storedDeleteSourceCallCount = 0
    private var storedMutateTagCallCount = 0
    private var storedLastFilter = AssetPageFilter()
    private var storedLastSort: AssetPageSort = .newest
    private let scanFails: Bool
    private let tagMutationFails: Bool
    private let inspectorDetailFails: Bool
    private var remainingInspectorDetailFailuresAfterTagCreation: Int
    private let sourceMutationFails: Bool
    private let sourceDeletionError: DeleteLibrarySourceError?
    private let blocksReconcileRuns: Bool
    private let photosAuthorizationFails: Bool
    private let reboundSource: LibrarySourceSummary?
    private let catalogReconcileProgress: CatalogReconcileProgress?
    private let previewError: PhotosLibraryError?
    private let previewData: Data
    private let thumbnailData: Data
    private let recycledThumbnailData: Data
    private let originalAspectPrewarmData: Data
    private let thumbnailFailureCount: Int
    private let thumbnailFailureError: Error
    private let thumbnailCancelOnCall: Int?
    private let cloudPreviewData: Data
    private let cloudPreviewProgress: [Double]
    private let cloudPreviewProgressGate: AsyncStream<Void>?
    private let cloudPreviewFailureCount: Int
    private var storedRemainingThumbnailFailures: Int
    private var storedThumbnailCancelConsumed = false
    private let reconcileGate = DispatchSemaphore(value: 0)
    private var storedHasStartedBlockedReconcile = false
    private let inspectorDetailGate = DispatchSemaphore(value: 0)
    private var failBlockedInspectorRead = false
    private var remainingBlockedInspectorDetailFetches = 0
    private var storedHasStartedBlockedInspectorDetailFetch = false
    private var storedInspectorDetailFetchCallCount = 0
    private var storedSelectionAggregateCallCount = 0
    private var storedCloudPreviewDownloadCallCount = 0
    private var storedCloudPreviewCancellationCount = 0
    var thumbnailLoadOverride: (@Sendable (Int) async -> Data)?
    private var storedThumbnailLoadCallCount = 0
    private var storedFavoriteStateFetchCallCount = 0
    private var storedActiveFavoriteStateFetches = 0
    private var storedPeakConcurrentFavoriteStateFetches = 0
    private var storedRecycledThumbnailPrewarmAssetIDs: [UUID] = []
    private var storedSquareCacheInventoryCallCount = 0
    private var storedSquareThumbnailAssetIDs: Set<UUID> = []
    private var storedActiveThumbnailLoads = 0
    private var storedPeakConcurrentThumbnailLoads = 0
    private let thumbnailLoadDelayNanoseconds: UInt64
    private let failAfterFavoriteCommit: Bool
    private let beforeFavoriteWrite: (@Sendable (Bool) -> Void)?
    private let favoriteStateFetchDelayNanoseconds: UInt64
    private var storedPreviewLoadCallCount = 0
    private var storedOriginalAspectPrewarmCallCount = 0
    private var storedOriginalAspectCacheInventoryCallCount = 0
    private var storedOriginalAspectThumbnailData: [UUID: Data] = [:]
    private var storedPortableExportCallCount = 0
    private var storedPreviewCacheClearCallCount = 0
    private var storedPhotosOriginalStorageClearCallCount = 0
    private var storedCreateTagAndAcceptCallCount = 0
    private var storedLastCreateTagAssetIDs: Set<UUID> = []
    private var storedAssetPageFetchCallCount = 0
    private var storedEnqueueReconcileCalls: [[UUID]] = []
    private var storedWorldMapLocationBackfillStartCalls: [UUID] = []
    private var storedWorldMapLocationBackfillCancelCalls: [UUID] = []
    private var storedJobActivityItems: [JobActivityItem]
    private var storedJobActivityFetchCallCount = 0
    private var storedJobActivityActionCallCount = 0
    private var folderMonitoringCallback: (@Sendable () -> Void)?
    private let blocksCatalogSourceMonitoring: Bool
    private let catalogSourceMonitoringGate = DispatchSemaphore(value: 0)
    private var storedHasStartedBlockedCatalogSourceMonitoring = false
    private var storedBlockedCatalogSourceMonitoringTimedOut = false
    private var storedTags: [TagListItem]
    private var storedTagGroups: [TagGroupListItem]
    private var storedStandardOntologyInstallCallCount = 0
    private var decisions: [UUID: [UUID: TagDecisionQueryState]] = [:]
    private let exportParentURL: URL?
    private let portableExportResult: PortableCatalogExportResult?
    private let portableExportFails: Bool
    private let portableExportError: Error?
    private var storedPreviewCacheUsage: DerivedImageCacheUsage
    private let previewCacheClearResult: DerivedImageCacheClearResult?
    private let previewCacheClearFails: Bool
    private var storedPhotosOriginalStorageUsage: PhotosOriginalStorageUsage
    private let photosOriginalStorageClearResult: PhotosOriginalStorageClearResult?
    private let previewCacheLocationSelectionResult: AppStorageLocationSelectionResult
    private var storedPreviewCacheLocationSelectionCallCount = 0
    private let jobActivityActionFails: Bool
    private let jobActivityItemsAfterFailedAction: [JobActivityItem]?
    private let blockedSearchText: String?
    private let assetPageSize: Int?
    private let appliesTagPresenceFilter: Bool
    private let assetPageFetchGate = DispatchSemaphore(value: 0)
    private var storedHasStartedBlockedAssetPageFetch = false
    private var storedRestoreDefaultSourceAuthorizationsCallCount = 0
    private let additionalSources: [LibrarySourceSummary]
    private var storedFavoriteStates: [UUID: MediaFavoriteState]
    private var storedSourceFolders: [LibrarySourceFolder]

    init(
        connectedSource: LibrarySourceSummary,
        reconciledItems: [AssetGridItemProjection],
        scanFails: Bool = false,
        tags: [TagListItem] = [],
        tagMutationFails: Bool = false,
        inspectorDetailFails: Bool = false,
        inspectorDetailFailuresAfterTagCreation: Int = 0,
        sourceMutationFails: Bool = false,
        sourceDeletionError: DeleteLibrarySourceError? = nil,
        initialItems: [AssetGridItemProjection] = [],
        startsConnected: Bool = false,
        additionalSources: [LibrarySourceSummary] = [],
        blocksReconcileRuns: Bool = false,
        photosAuthorizationFails: Bool = false,
        reboundSource: LibrarySourceSummary? = nil,
        catalogReconcileProgress: CatalogReconcileProgress? = nil,
        previewError: PhotosLibraryError? = nil,
        previewData: Data = Data(),
        thumbnailData: Data = Data(),
        recycledThumbnailData: Data = Data(),
        originalAspectPrewarmData: Data = Data(),
        thumbnailFailureCount: Int = 0,
        thumbnailFailureError: Error = PhotosLibraryError.libraryUnavailable,
        thumbnailCancelOnCall: Int? = nil,
        thumbnailLoadDelayNanoseconds: UInt64 = 0,
        cloudPreviewData: Data = Data(),
        cloudPreviewProgress: [Double] = [],
        cloudPreviewProgressGate: AsyncStream<Void>? = nil,
        cloudPreviewFailureCount: Int = 0,
        exportParentURL: URL? = nil,
        portableExportResult: PortableCatalogExportResult? = nil,
        portableExportFails: Bool = false,
        portableExportError: Error? = nil,
        previewCacheUsage: DerivedImageCacheUsage = .zero,
        previewCacheClearResult: DerivedImageCacheClearResult? = nil,
        previewCacheClearFails: Bool = false,
        photosOriginalStorageUsage: PhotosOriginalStorageUsage = .zero,
        photosOriginalStorageClearResult: PhotosOriginalStorageClearResult? = nil,
        previewCacheLocationSelectionResult: AppStorageLocationSelectionResult = .cancelled,
        jobActivityItems: [JobActivityItem] = [],
        jobActivityActionFails: Bool = false,
        jobActivityItemsAfterFailedAction: [JobActivityItem]? = nil,
        blockedSearchText: String? = nil,
        assetPageSize: Int? = nil,
        appliesTagPresenceFilter: Bool = false,
        photosLibrarySupportedImageCount: Int = 0,
        photosCatalogAssetCount: Int = 0,
        sourceIsReconcileClean: Bool = false,
        hasPendingCatalogReconcileJobs: Bool? = nil,
        blocksInspectorDetailFetches: Int = 0,
        blocksCatalogSourceMonitoring: Bool = false,
        favoriteStates: [UUID: MediaFavoriteState] = [:],
        failAfterFavoriteCommit: Bool = false,
        beforeFavoriteWrite: (@Sendable (Bool) -> Void)? = nil,
        favoriteStateFetchDelayNanoseconds: UInt64 = 0,
        sourceFolders: [LibrarySourceFolder] = []
    ) {
        self.connectedSource = connectedSource
        self.reconciledItems = reconciledItems
        self.scanFails = scanFails
        self.tagMutationFails = tagMutationFails
        self.inspectorDetailFails = inspectorDetailFails
        remainingInspectorDetailFailuresAfterTagCreation = inspectorDetailFailuresAfterTagCreation
        self.sourceMutationFails = sourceMutationFails
        self.sourceDeletionError = sourceDeletionError
        self.blocksReconcileRuns = blocksReconcileRuns
        self.photosAuthorizationFails = photosAuthorizationFails
        self.reboundSource = reboundSource
        self.catalogReconcileProgress = catalogReconcileProgress
        self.previewError = previewError
        self.previewData = previewData
        self.thumbnailData = thumbnailData
        self.recycledThumbnailData = recycledThumbnailData
        self.originalAspectPrewarmData = originalAspectPrewarmData
        self.thumbnailFailureCount = thumbnailFailureCount
        self.thumbnailFailureError = thumbnailFailureError
        self.thumbnailCancelOnCall = thumbnailCancelOnCall
        self.thumbnailLoadDelayNanoseconds = thumbnailLoadDelayNanoseconds
        self.failAfterFavoriteCommit = failAfterFavoriteCommit
        self.beforeFavoriteWrite = beforeFavoriteWrite
        self.favoriteStateFetchDelayNanoseconds = favoriteStateFetchDelayNanoseconds
        storedRemainingThumbnailFailures = thumbnailFailureCount
        self.cloudPreviewData = cloudPreviewData
        self.cloudPreviewProgress = cloudPreviewProgress
        self.cloudPreviewProgressGate = cloudPreviewProgressGate
        self.cloudPreviewFailureCount = cloudPreviewFailureCount
        self.exportParentURL = exportParentURL
        self.portableExportResult = portableExportResult
        self.portableExportFails = portableExportFails
        self.portableExportError = portableExportError
        storedPreviewCacheUsage = previewCacheUsage
        self.previewCacheClearResult = previewCacheClearResult
        self.previewCacheClearFails = previewCacheClearFails
        storedPhotosOriginalStorageUsage = photosOriginalStorageUsage
        self.photosOriginalStorageClearResult = photosOriginalStorageClearResult
        self.previewCacheLocationSelectionResult = previewCacheLocationSelectionResult
        storedJobActivityItems = jobActivityItems
        self.jobActivityActionFails = jobActivityActionFails
        self.jobActivityItemsAfterFailedAction = jobActivityItemsAfterFailedAction
        self.blockedSearchText = blockedSearchText
        self.assetPageSize = assetPageSize
        self.appliesTagPresenceFilter = appliesTagPresenceFilter
        storedPhotosLibrarySupportedImageCount = photosLibrarySupportedImageCount
        storedPhotosCatalogAssetCount = photosCatalogAssetCount
        storedSourceIsReconcileClean = sourceIsReconcileClean
        storedHasPendingCatalogReconcileJobs = hasPendingCatalogReconcileJobs ?? startsConnected
        remainingBlockedInspectorDetailFetches = blocksInspectorDetailFetches
        self.blocksCatalogSourceMonitoring = blocksCatalogSourceMonitoring
        self.additionalSources = additionalSources
        storedFavoriteStates = favoriteStates
        storedSourceFolders = sourceFolders
        storedSources = startsConnected ? [connectedSource] + additionalSources : []
        storedItems = initialItems
        storedTags = tags.map { tag in
            TagListItem(
                id: tag.id,
                displayName: tag.displayName,
                state: tag.state,
                groupID: tag.groupID == TagGroupSeed.other.id
                    ? TagGroupSeed.classify(displayName: tag.displayName).id
                    : tag.groupID
            )
        }
        storedTagGroups = TagGroupSeed.allCases.map {
            TagGroupListItem(
                id: $0.id,
                displayName: $0.displayName,
                sortOrder: $0.sortOrder,
                isSystem: true
            )
        }
    }

    var hasStartedBlockedReconcile: Bool {
        lock.withLock { storedHasStartedBlockedReconcile }
    }

    var hasStartedBlockedInspectorDetailFetch: Bool {
        lock.withLock { storedHasStartedBlockedInspectorDetailFetch }
    }

    var inspectorDetailFetchCallCount: Int {
        lock.withLock { storedInspectorDetailFetchCallCount }
    }

    var selectionAggregateCallCount: Int {
        lock.withLock { storedSelectionAggregateCallCount }
    }

    func releaseBlockedReconcile() {
        reconcileGate.signal()
    }

    func blockNextInspectorReadUntilFailure() {
        lock.withLock {
            remainingBlockedInspectorDetailFetches = 1
            failBlockedInspectorRead = true
            storedHasStartedBlockedInspectorDetailFetch = false
        }
    }

    func releaseBlockedInspectorDetailFetch() {
        inspectorDetailGate.signal()
    }

    var reconcileRunCount: Int {
        lock.withLock { storedReconcileRunCount }
    }

    var reconcileRunSourceIDCalls: [Set<UUID>?] {
        lock.withLock { storedReconcileRunSourceIDCalls }
    }

    var photosConnectCallCount: Int {
        lock.withLock { storedPhotosConnectCallCount }
    }

    var restoreDefaultSourceAuthorizationsCallCount: Int {
        lock.withLock { storedRestoreDefaultSourceAuthorizationsCallCount }
    }

    var photosSyncCallCount: Int {
        lock.withLock { storedPhotosSyncCallCount }
    }

    var librarySlimmingJobRunCount: Int {
        lock.withLock { storedLibrarySlimmingJobRunCount }
    }

    var photosFullRepairCallCount: Int {
        lock.withLock { storedPhotosFullRepairCallCount }
    }

    var photosReactivateCallCount: Int {
        lock.withLock { storedPhotosReactivateCallCount }
    }

    var lastPhotosSyncSourceID: UUID? {
        lock.withLock { storedLastPhotosSyncSourceID }
    }

    var photosRebindCallCount: Int {
        lock.withLock { storedPhotosRebindCallCount }
    }

    var photosReconcileRunCount: Int {
        lock.withLock { storedPhotosReconcileRunCount }
    }

    var lastFilter: AssetPageFilter {
        lock.withLock { storedLastFilter }
    }

    var reauthorizeCallCount: Int {
        lock.withLock { storedReauthorizeCallCount }
    }

    var disableCallCount: Int {
        lock.withLock { storedDisableCallCount }
    }

    var deleteSourceCallCount: Int {
        lock.withLock { storedDeleteSourceCallCount }
    }

    var mutateTagCallCount: Int {
        lock.withLock { storedMutateTagCallCount }
    }

    var standardOntologyInstallCallCount: Int {
        lock.withLock { storedStandardOntologyInstallCallCount }
    }

    var lastSort: AssetPageSort {
        lock.withLock { storedLastSort }
    }

    var cloudPreviewDownloadCallCount: Int {
        lock.withLock { storedCloudPreviewDownloadCallCount }
    }

    var cloudPreviewCancellationCount: Int {
        lock.withLock { storedCloudPreviewCancellationCount }
    }

    var thumbnailLoadCallCount: Int {
        lock.withLock { storedThumbnailLoadCallCount }
    }

    var favoriteStateFetchCallCount: Int {
        lock.withLock { storedFavoriteStateFetchCallCount }
    }

    var peakConcurrentFavoriteStateFetches: Int {
        lock.withLock { storedPeakConcurrentFavoriteStateFetches }
    }

    var recycledThumbnailPrewarmAssetIDs: [UUID] {
        lock.withLock { storedRecycledThumbnailPrewarmAssetIDs }
    }

    var squareCacheInventoryCallCount: Int {
        lock.withLock { storedSquareCacheInventoryCallCount }
    }

    var peakConcurrentThumbnailLoads: Int {
        lock.withLock { storedPeakConcurrentThumbnailLoads }
    }

    var previewLoadCallCount: Int {
        lock.withLock { storedPreviewLoadCallCount }
    }

    var originalAspectPrewarmCallCount: Int {
        lock.withLock { storedOriginalAspectPrewarmCallCount }
    }

    var originalAspectCacheInventoryCallCount: Int {
        lock.withLock { storedOriginalAspectCacheInventoryCallCount }
    }

    var portableExportCallCount: Int {
        lock.withLock { storedPortableExportCallCount }
    }

    var previewCacheClearCallCount: Int {
        lock.withLock { storedPreviewCacheClearCallCount }
    }

    var photosOriginalStorageClearCallCount: Int {
        lock.withLock { storedPhotosOriginalStorageClearCallCount }
    }

    var previewCacheLocationSelectionCallCount: Int {
        lock.withLock { storedPreviewCacheLocationSelectionCallCount }
    }

    var createTagAndAcceptCallCount: Int {
        lock.withLock { storedCreateTagAndAcceptCallCount }
    }

    var lastCreateTagAssetIDs: Set<UUID> {
        lock.withLock { storedLastCreateTagAssetIDs }
    }

    var assetPageFetchCallCount: Int {
        lock.withLock { storedAssetPageFetchCallCount }
    }

    var enqueueReconcileCalls: [[UUID]] {
        lock.withLock { storedEnqueueReconcileCalls }
    }

    var worldMapLocationBackfillStartCalls: [UUID] {
        lock.withLock { storedWorldMapLocationBackfillStartCalls }
    }

    var worldMapLocationBackfillCancelCalls: [UUID] {
        lock.withLock { storedWorldMapLocationBackfillCancelCalls }
    }

    var hasStartedBlockedAssetPageFetch: Bool {
        lock.withLock { storedHasStartedBlockedAssetPageFetch }
    }

    var hasStartedBlockedCatalogSourceMonitoring: Bool {
        lock.withLock { storedHasStartedBlockedCatalogSourceMonitoring }
    }

    var blockedCatalogSourceMonitoringTimedOut: Bool {
        lock.withLock { storedBlockedCatalogSourceMonitoringTimedOut }
    }

    func releaseBlockedCatalogSourceMonitoring() {
        catalogSourceMonitoringGate.signal()
    }

    func releaseBlockedAssetPageFetch() {
        assetPageFetchGate.signal()
    }

    func replaceItems(_ items: [AssetGridItemProjection]) {
        lock.withLock { storedItems = items }
    }

    var jobActivityFetchCallCount: Int {
        lock.withLock { storedJobActivityFetchCallCount }
    }

    var jobActivityActionCallCount: Int {
        lock.withLock { storedJobActivityActionCallCount }
    }

    func startCatalogSourceMonitoring(onChange: @escaping @Sendable () -> Void) throws {
        lock.withLock {
            folderMonitoringCallback = onChange
            if blocksCatalogSourceMonitoring {
                storedHasStartedBlockedCatalogSourceMonitoring = true
            }
        }
        if blocksCatalogSourceMonitoring,
           catalogSourceMonitoringGate.wait(timeout: .now() + 1) == .timedOut
        {
            lock.withLock { storedBlockedCatalogSourceMonitoringTimedOut = true }
        }
    }

    func stopCatalogSourceMonitoring() {
        lock.withLock { folderMonitoringCallback = nil }
    }

    var isMonitoringSources: Bool {
        lock.withLock { folderMonitoringCallback != nil }
    }

    func triggerFolderMonitoringChange(
        hasPendingReconcile: Bool = true,
        sources: [LibrarySourceSummary]? = nil
    ) {
        let callback = lock.withLock {
            storedHasPendingCatalogReconcileJobs = hasPendingReconcile
            if let sources { storedSources = sources }
            return folderMonitoringCallback
        }
        callback?()
    }

    func fetchPreviewCacheUsage() throws -> DerivedImageCacheUsage {
        lock.withLock { storedPreviewCacheUsage }
    }

    func clearPreviewCache() async throws -> DerivedImageCacheClearResult {
        if previewCacheClearFails {
            throw FakeWorkspaceError.previewCacheClearFailed
        }
        return try lock.withLock {
            storedPreviewCacheClearCallCount += 1
            guard let previewCacheClearResult else {
                throw FakeWorkspaceError.previewCacheClearFailed
            }
            storedPreviewCacheUsage = .zero
            return previewCacheClearResult
        }
    }

    func fetchPhotosOriginalStorageUsage() throws -> PhotosOriginalStorageUsage {
        lock.withLock { storedPhotosOriginalStorageUsage }
    }

    func clearPhotosOriginalStorage() throws -> PhotosOriginalStorageClearResult {
        try lock.withLock {
            storedPhotosOriginalStorageClearCallCount += 1
            guard let photosOriginalStorageClearResult else {
                throw FakeWorkspaceError.photosOriginalStorageClearFailed
            }
            storedPhotosOriginalStorageUsage = .zero
            return photosOriginalStorageClearResult
        }
    }

    func fetchAppStorageLocation() -> AppStorageLocationStatus {
        switch previewCacheLocationSelectionResult {
        case .cancelled:
            AppStorageLocationStatus(
                applicationSupportDirectoryURL: URL(
                    fileURLWithPath: "/Library/Application Support/ImageAll",
                    isDirectory: true
                ),
                cachesDirectoryURL: URL(
                    fileURLWithPath: "/Library/Caches/ImageAll",
                    isDirectory: true
                ),
                preferredExternalRootURL: nil,
                usesExternalStorage: false,
                requiresRestart: false
            )
        case let .restartRequired(status):
            status
        }
    }

    @MainActor
    func chooseExternalAppStorageLocation() async throws -> AppStorageLocationSelectionResult {
        lock.withLock {
            storedPreviewCacheLocationSelectionCallCount += 1
        }
        return previewCacheLocationSelectionResult
    }

    func fetchJobActivity() throws -> [JobActivityItem] {
        lock.withLock {
            storedJobActivityFetchCallCount += 1
            return storedJobActivityItems
        }
    }

    func applyJobActivityAction(_ action: JobActivityAction, jobID: UUID) throws {
        try lock.withLock {
            storedJobActivityActionCallCount += 1
            if jobActivityActionFails {
                if let jobActivityItemsAfterFailedAction {
                    storedJobActivityItems = jobActivityItemsAfterFailedAction
                }
                throw FakeWorkspaceError.jobActivityActionFailed
            }
            guard let index = storedJobActivityItems.firstIndex(where: { $0.id == jobID }) else {
                throw FakeWorkspaceError.notFound
            }
            let item = storedJobActivityItems[index]
            guard item.availableActions.contains(action) else {
                throw FakeWorkspaceError.jobActivityActionFailed
            }
            let nextState: JobState
            let nextControl: JobControlRequest
            switch (item.state, action) {
            case (.pending, .pause):
                (nextState, nextControl) = (.paused, .none)
            case (.pending, .cancel), (.paused, .cancel), (.retryableFailed, .cancel):
                (nextState, nextControl) = (.cancelled, .none)
            case (.running, .pause):
                (nextState, nextControl) = (.running, .pause)
            case (.running, .cancel):
                (nextState, nextControl) = (.running, .cancel)
            case (.paused, .resume), (.retryableFailed, .resume):
                (nextState, nextControl) = (.pending, .none)
            default:
                throw FakeWorkspaceError.jobActivityActionFailed
            }
            storedJobActivityItems[index] = JobActivityItem(
                id: item.id,
                kind: item.kind,
                state: nextState,
                controlRequest: nextControl,
                progress: item.progress
            )
        }
    }

    @MainActor
    func choosePortableExportDirectory() -> URL? {
        exportParentURL
    }

    func exportPortableUserData(to parentDirectoryURL: URL) throws -> PortableCatalogExportResult {
        if let portableExportError {
            throw portableExportError
        }
        if portableExportFails {
            throw FakeWorkspaceError.portableExportFailed
        }
        return try lock.withLock {
            storedPortableExportCallCount += 1
            guard let portableExportResult else {
                throw FakeWorkspaceError.portableExportFailed
            }
            return portableExportResult
        }
    }

    func fetchSources() throws -> [LibrarySourceSummary] {
        lock.withLock { storedSources }
    }

    func fetchSourceFolders(sourceID: UUID) throws -> [LibrarySourceFolder] {
        lock.withLock { storedSourceFolders.filter { $0.sourceID == sourceID } }
    }

    func replaceSourceFolders(_ folders: [LibrarySourceFolder]) {
        lock.withLock { storedSourceFolders = folders }
    }

    func connectFolder() async throws -> ConnectFolderOutcome {
        lock.withLock {
            storedSources = [connectedSource]
            storedHasPendingCatalogReconcileJobs = true
        }
        return .connected(sourceID: connectedSource.id)
    }

    func connectPhotos() async throws -> ConnectPhotosOutcome {
        lock.withLock {
            storedPhotosConnectCallCount += 1
            storedSources = [connectedSource]
            storedHasPendingCatalogReconcileJobs = true
        }
        return .connected(sourceID: connectedSource.id)
    }

    func syncPhotosLibrary(sourceID: UUID) async throws {
        lock.withLock {
            storedPhotosSyncCallCount += 1
            storedLastPhotosSyncSourceID = sourceID
            storedHasPendingCatalogReconcileJobs = true
        }
    }

    func photosLibrarySupportedImageCount() throws -> Int {
        lock.withLock { storedPhotosLibrarySupportedImageCount }
    }

    func photosCatalogAssetCount(sourceID _: UUID) throws -> Int {
        lock.withLock { storedPhotosCatalogAssetCount }
    }

    func requestPhotosFullRepair(sourceID: UUID) async throws {
        lock.withLock {
            storedPhotosFullRepairCallCount += 1
            storedLastPhotosFullRepairSourceID = sourceID
            storedHasPendingCatalogReconcileJobs = true
        }
    }

    func reactivatePhotosLibrary(sourceID: UUID) async throws {
        lock.withLock {
            storedPhotosReactivateCallCount += 1
            lastPhotosReactivateSourceID = sourceID
            storedHasPendingCatalogReconcileJobs = true
            storedSources = storedSources.map { source in
                guard source.id == sourceID else { return source }
                return LibrarySourceSummary(
                    id: source.id,
                    kind: source.kind,
                    displayName: source.displayName,
                    state: .active
                )
            }
        }
    }

    func restoreDefaultSourceAuthorizations() async throws {
        lock.withLock {
            storedRestoreDefaultSourceAuthorizationsCallCount += 1
            storedSources = storedSources.map { source in
                guard source.state == .authorizationRequired else {
                    return source
                }
                return LibrarySourceSummary(
                    id: source.id,
                    kind: source.kind,
                    displayName: source.displayName,
                    state: .active
                )
            }
        }
    }

    func rebindPhotos(unavailableSourceID: UUID) async throws -> RebindPhotosOutcome {
        try lock.withLock {
            guard let reboundSource,
                  storedSources.contains(where: {
                      $0.id == unavailableSourceID && $0.kind == .photos && $0.state == .unavailable
                  })
            else {
                throw FakeWorkspaceError.sourceActionFailed
            }
            storedPhotosRebindCallCount += 1
            storedSources.append(reboundSource)
            storedHasPendingCatalogReconcileJobs = true
            return .rebound(previousSourceID: unavailableSourceID, sourceID: reboundSource.id)
        }
    }

    func reauthorizeFolder(sourceID: UUID) async throws -> ReauthorizeFolderOutcome {
        if sourceMutationFails {
            throw FakeWorkspaceError.sourceActionFailed
        }
        lock.withLock {
            storedReauthorizeCallCount += 1
            storedHasPendingCatalogReconcileJobs = true
            storedSources = storedSources.map {
                guard $0.id == sourceID else { return $0 }
                return LibrarySourceSummary(id: $0.id, displayName: $0.displayName, state: .active)
            }
        }
        return .reauthorized(sourceID: sourceID)
    }

    func disableFolderSource(sourceID: UUID) async throws -> DisableFolderOutcome {
        if sourceMutationFails {
            throw FakeWorkspaceError.sourceActionFailed
        }
        lock.withLock {
            storedDisableCallCount += 1
            storedSources = storedSources.map {
                guard $0.id == sourceID else { return $0 }
                return LibrarySourceSummary(id: $0.id, displayName: $0.displayName, state: .disabled)
            }
        }
        return .disabled(sourceID: sourceID)
    }

    func deleteLibrarySource(sourceID: UUID) async throws -> DeleteLibrarySourceOutcome {
        if sourceMutationFails {
            throw FakeWorkspaceError.sourceActionFailed
        }
        if let sourceDeletionError {
            throw sourceDeletionError
        }
        return try lock.withLock {
            guard storedSources.contains(where: { $0.id == sourceID }) else {
                throw DeleteLibrarySourceError.sourceNotFound
            }
            storedDeleteSourceCallCount += 1
            storedSources.removeAll { $0.id == sourceID }
            let deletedAssetCount = storedItems.filter { $0.sourceID == sourceID }.count
            storedItems.removeAll { $0.sourceID == sourceID }
            return DeleteLibrarySourceOutcome(
                sourceID: sourceID,
                deletedAssetCount: deletedAssetCount
            )
        }
    }

    func enqueueReconcile(sourceIDs: [UUID]) throws {
        if let fixture = sourceImportFixture { try fixture.enqueue(); return }
        guard !sourceIDs.isEmpty else { return }
        lock.withLock {
            storedEnqueueReconcileCalls.append(sourceIDs)
            storedHasPendingCatalogReconcileJobs = true
        }
    }

    func fetchWorldMapLocationBackfillSnapshots(mediaScope: WorldMapMediaScope) throws -> [WorldMapLocationBackfillSnapshot] {
        XCTAssertEqual(mediaScope, .all)
        if let database = mapFixtureDatabase {
            return try GRDBWorldMapLocationBackfillRepository(database: database).fetchSnapshots(mediaScope: mediaScope)
        }
        return []
    }

    func startWorldMapLocationBackfill(sourceID: UUID, mediaScope: WorldMapMediaScope) throws {
        XCTAssertEqual(mediaScope, .all)
        try startWorldMapLocationBackfill(sourceID: sourceID)
    }

    func startWorldMapLocationBackfill(sourceID: UUID) throws {
        lock.withLock {
            storedWorldMapLocationBackfillStartCalls.append(sourceID)
            storedHasPendingCatalogReconcileJobs = true
        }
    }

    func cancelWorldMapLocationBackfill(sourceID: UUID) throws {
        lock.withLock {
            storedWorldMapLocationBackfillCancelCalls.append(sourceID)
        }
    }

    func hasPendingCatalogReconcileJobs() throws -> Bool {
        if let fixture = sourceImportFixture { return try fixture.queue.hasBlockingReconcileWork(nowMs: FolderReconcileTestSupport.baseTimeMs) }
        return lock.withLock { storedHasPendingCatalogReconcileJobs }
    }

    func sourceIsReconcileClean(sourceID: UUID) throws -> Bool {
        lock.withLock { storedSourceIsReconcileClean }
    }

    func fetchCatalogReconcileProgress() throws -> CatalogReconcileProgress? {
        catalogReconcileProgress
    }

    func publishReconciledItems() {
        lock.withLock { storedItems = reconciledItems }
    }

    func runPendingReconcileJobs(sourceIDs: Set<UUID>?) throws {
        if let fixture = sourceImportFixture { try fixture.scan(); return }
        if scanFails {
            throw FakeWorkspaceError.scanFailed
        }
        if blocksReconcileRuns {
            lock.withLock { storedHasStartedBlockedReconcile = true }
            reconcileGate.wait()
        }
        lock.withLock {
            storedReconcileRunCount += 1
            storedReconcileRunSourceIDCalls.append(sourceIDs)
            storedItems = reconciledItems
            storedHasPendingCatalogReconcileJobs = false
        }
    }

    func runPendingPhotosReconcileJobs(sourceIDs _: Set<UUID>?) throws {
        if photosAuthorizationFails {
            lock.withLock {
                storedSources = storedSources.map {
                    guard $0.kind == .photos else { return $0 }
                    return LibrarySourceSummary(
                        id: $0.id,
                        kind: .photos,
                        displayName: $0.displayName,
                        state: .authorizationRequired
                    )
                }
            }
            throw PhotosLibraryError.authorizationDenied
        }
        if scanFails {
            throw FakeWorkspaceError.scanFailed
        }
        lock.withLock {
            storedPhotosReconcileRunCount += 1
            storedItems = reconciledItems
            storedHasPendingCatalogReconcileJobs = false
        }
    }

    func runPendingLibrarySlimmingJobs() throws {
        lock.withLock { storedLibrarySlimmingJobRunCount += 1 }
    }

    func runPendingPersonalizationJobs() throws {}

    func fetchAssetPage(
        filter: AssetPageFilter,
        sort: AssetPageSort,
        cursor: AssetPageCursor?
    ) throws -> AssetPageResult {
        if let database = mapFixtureDatabase {
            lock.withLock { storedLastFilter = filter; storedLastSort = sort }
            return try GRDBAssetCatalogQueryRepository(database: database).fetchAssetPage(
                .init(filter: filter, sort: sort, cursor: cursor, limit: 50))
        }
        if let blockedSearchText, filter.searchText == blockedSearchText {
            lock.withLock { storedHasStartedBlockedAssetPageFetch = true }
            assetPageFetchGate.wait()
        }
        return lock.withLock {
            storedAssetPageFetchCallCount += 1
            storedLastFilter = filter
            storedLastSort = sort
            let search = filter.searchText?.lowercased()
            let filtered = storedItems.filter { item in
                if !filter.sourceIDs.isEmpty,
                   !filter.sourceIDs.contains(item.sourceID)
                {
                    return false
                }
                if let folderScope = filter.folderScope {
                    guard item.sourceID == folderScope.sourceID,
                          item.relativePath?.hasPrefix(
                              folderScope.relativePath + "/"
                          ) == true
                    else {
                        return false
                    }
                }
                if !filter.availabilities.isEmpty,
                   !filter.availabilities.contains(item.availability)
                {
                    return false
                }
                if !filter.mediaTypes.isEmpty,
                   !filter.mediaTypes.contains(item.mediaType)
                {
                    return false
                }
                if !filter.mediaKinds.isEmpty,
                   !filter.mediaKinds.contains(item.mediaKind)
                {
                    return false
                }
                if filter.favorite == .favorited,
                   storedFavoriteStates[item.assetID]?.isFavorite != true
                {
                    return false
                }
                if appliesTagPresenceFilter {
                    let acceptedDecisionCount = decisions[item.assetID]?.values.lazy
                        .filter { $0 == .accepted }
                        .count ?? 0
                    let acceptedTagCount = item.acceptedTagCount + acceptedDecisionCount
                    switch filter.tagPresence {
                    case .any:
                        break
                    case .tagged where acceptedTagCount == 0:
                        return false
                    case .untagged where acceptedTagCount > 0:
                        return false
                    case .tagged, .untagged:
                        break
                    }
                }
                guard let search, !search.isEmpty else { return true }
                return item.fileName?.lowercased().contains(search) == true
            }
            let cursorAssetID: UUID? = cursor.map {
                switch $0.payload {
                case let .numericSort(_, _, assetID),
                     let .timeSort(_, _, assetID),
                     let .embeddedTimeSort(_, _, assetID),
                     let .fileModifiedTimeSort(_, _, assetID),
                     let .fileNameSort(_, _, assetID):
                    assetID
                }
            }
            // If a cursor asset disappeared from the filtered set, stop instead of
            // restarting at offset 0 (which would infinite-loop callers).
            let startIndex: Int
            if let cursorAssetID {
                guard let index = filtered.firstIndex(where: { $0.assetID == cursorAssetID }) else {
                    return AssetPageResult(items: [], nextCursor: nil)
                }
                startIndex = index + 1
            } else {
                startIndex = 0
            }
            let pageItems = Array(
                filtered.dropFirst(startIndex).prefix(assetPageSize ?? filtered.count)
            )
            let hasNextPage = startIndex + pageItems.count < filtered.count
            let nextCursor = hasNextPage ? pageItems.last.map {
                AssetPageCursor(
                    sort: sort,
                    payload: .timeSort(
                        timeEmptyMarker: 0,
                        coalescedTimeMs: $0.mediaModifiedAtMs,
                        assetID: $0.assetID
                    )
                )
            } : nil
            return AssetPageResult(items: pageItems, nextCursor: nextCursor)
        }
    }

    func fetchFavoriteStates(assetIDs: [UUID]) throws -> [UUID: MediaFavoriteState] {
        lock.withLock {
            storedFavoriteStateFetchCallCount += 1
            storedActiveFavoriteStateFetches += 1
            storedPeakConcurrentFavoriteStateFetches = max(
                storedPeakConcurrentFavoriteStateFetches,
                storedActiveFavoriteStateFetches
            )
        }
        if favoriteStateFetchDelayNanoseconds > 0 {
            Thread.sleep(
                forTimeInterval: Double(favoriteStateFetchDelayNanoseconds) / 1_000_000_000
            )
        }
        return lock.withLock {
            defer { storedActiveFavoriteStateFetches -= 1 }
            return Dictionary(uniqueKeysWithValues: Set(assetIDs).map { assetID in
                (assetID, storedFavoriteStates[assetID] ?? .none(assetID: assetID))
            })
        }
    }

    func setFavorite(
        assetIDs: [UUID],
        isFavorite: Bool
    ) throws -> FavoriteMutationSummary {
        beforeFavoriteWrite?(isFavorite)
        return try lock.withLock {
            let uniqueIDs = Set(assetIDs)
            for assetID in uniqueIDs {
                let previous = storedFavoriteStates[assetID] ?? .none(assetID: assetID)
                storedFavoriteStates[assetID] = MediaFavoriteState(
                    assetID: assetID,
                    isFavorite: isFavorite,
                    photosObservedValue: previous.photosObservedValue,
                    syncStatus: .localOnly,
                    intentRevision: previous.intentRevision + 1,
                    requestedAtMs: previous.requestedAtMs + 1,
                    photosObservedModifiedAtMs: previous.photosObservedModifiedAtMs,
                    lastErrorCode: nil
                )
            }
            if failAfterFavoriteCommit { throw CocoaError(.fileReadUnknown) }
            return FavoriteMutationSummary(
                changedCount: uniqueIDs.count,
                localOnlyCount: uniqueIDs.count,
                syncedCount: 0,
                pendingCount: 0,
                failedCount: 0
            )
        }
    }

    func retryPendingFavoriteSync(sourceIDs _: Set<UUID>?) throws -> FavoriteMutationSummary {
        .zero
    }

    func loadThumbnailPayload(assetID: UUID, contentRevision: Int?) async throws -> LibraryImagePayload {
        if let fixtureImages {
            return try await fixtureImages.loadPayload(assetID: assetID, variant: .grid, contentRevision: contentRevision)
        }
        return try await LibraryImagePayload(data: loadThumbnail(assetID: assetID), contentRevision: contentRevision)
    }

    func loadOriginalAspectThumbnailPayloadIfCached(
        assetID: UUID,
        contentRevision: Int?
    ) async throws -> LibraryImagePayload? {
        guard let data = try await loadOriginalAspectThumbnailIfCached(assetID: assetID) else { return nil }
        return LibraryImagePayload(data: data, contentRevision: contentRevision)
    }

    func loadPreviewPayload(assetID: UUID, contentRevision: Int?) async throws -> LibraryImagePayload {
        if let fixtureImages {
            return try await fixtureImages.loadPayload(assetID: assetID, variant: .preview, contentRevision: contentRevision)
        }
        return try await LibraryImagePayload(data: loadPreview(assetID: assetID), contentRevision: contentRevision)
    }

    func loadThumbnail(assetID: UUID) async throws -> Data {
        if let fixture = sourceImportFixture { return try await fixture.images.loadOrGenerate(.init(assetID: assetID, variant: .gridRegular)).encodedBytes }
        let callCount = lock.withLock { () -> Int in
            storedThumbnailLoadCallCount += 1
            storedActiveThumbnailLoads += 1
            storedPeakConcurrentThumbnailLoads = max(
                storedPeakConcurrentThumbnailLoads,
                storedActiveThumbnailLoads
            )
            return storedThumbnailLoadCallCount
        }
        defer {
            lock.withLock { storedActiveThumbnailLoads -= 1 }
        }
        if let thumbnailLoadOverride {
            return await thumbnailLoadOverride(callCount)
        }
        if thumbnailLoadDelayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: thumbnailLoadDelayNanoseconds)
            try Task.checkCancellation()
        }
        if let thumbnailCancelOnCall,
           callCount == thumbnailCancelOnCall,
           lock.withLock({
               guard !storedThumbnailCancelConsumed else { return false }
               storedThumbnailCancelConsumed = true
               return true
           })
        {
            throw CancellationError()
        }
        let shouldFail = lock.withLock { () -> Bool in
            guard storedRemainingThumbnailFailures > 0 else { return false }
            storedRemainingThumbnailFailures -= 1
            return true
        }
        if shouldFail {
            throw thumbnailFailureError
        }
        lock.withLock { storedSquareThumbnailAssetIDs.insert(assetID) }
        return thumbnailData
    }

    func prewarmRecycledFileThumbnail(assetID: UUID) async throws -> Data {
        lock.withLock { storedRecycledThumbnailPrewarmAssetIDs.append(assetID) }
        return recycledThumbnailData
    }

    func loadPreview(assetID: UUID) async throws -> Data {
        if let fixture = sourceImportFixture { return try await fixture.images.loadOrGenerate(.init(assetID: assetID, variant: .preview)).encodedBytes }
        lock.withLock { storedPreviewLoadCallCount += 1 }
        if let previewError {
            throw previewError
        }
        return previewData
    }

    func loadOriginalAspectThumbnailIfCached(assetID: UUID) async throws -> Data? {
        lock.withLock { storedOriginalAspectThumbnailData[assetID] }
    }

    func cachedSquareThumbnailAssetIDs(sourceID _: UUID) async throws -> Set<UUID> {
        lock.withLock {
            storedSquareCacheInventoryCallCount += 1
            return storedSquareThumbnailAssetIDs
        }
    }

    func cachedOriginalAspectThumbnailAssetIDs(sourceID _: UUID) async throws -> Set<UUID> {
        lock.withLock {
            storedOriginalAspectCacheInventoryCallCount += 1
            return Set(storedOriginalAspectThumbnailData.keys)
        }
    }

    func prewarmOriginalAspectThumbnail(assetID: UUID) async throws -> Data {
        lock.withLock {
            storedOriginalAspectPrewarmCallCount += 1
            storedOriginalAspectThumbnailData[assetID] = originalAspectPrewarmData
        }
        return originalAspectPrewarmData
    }

    func downloadCloudPreview(
        assetID: UUID,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> Data {
        let callCount = lock.withLock {
            storedCloudPreviewDownloadCallCount += 1
            return storedCloudPreviewDownloadCallCount
        }
        do {
            for progress in cloudPreviewProgress {
                try Task.checkCancellation()
                onProgress(progress)
                if let cloudPreviewProgressGate {
                    var gate = cloudPreviewProgressGate.makeAsyncIterator()
                    _ = await gate.next()
                }
                for _ in 0 ..< 100 {
                    try Task.checkCancellation()
                    await Task.yield()
                }
            }
            if callCount <= cloudPreviewFailureCount {
                throw FakeWorkspaceError.cloudPreviewFailed
            }
            return cloudPreviewData
        } catch is CancellationError {
            lock.withLock { storedCloudPreviewCancellationCount += 1 }
            throw CancellationError()
        }
    }

    func listTags() throws -> [TagListItem] {
        if let sceneReviewTags { return try sceneReviewTags.listTags(includeArchived: false) }
        return lock.withLock { storedTags }
    }

    func listTagGroups() throws -> [TagGroupListItem] {
        if let sceneReviewTags { return try sceneReviewTags.listTagGroups() }
        return lock.withLock { storedTagGroups }
    }

    func installPresetTags() throws -> TagPresetInstallResult {
        lock.withLock {
            let existingNames = Set(storedTags.map(\.displayName))
            let created: [TagListItem] = TagPresetCatalog.starterDisplayNames.compactMap { displayName in
                guard !existingNames.contains(displayName) else { return nil }
                return TagListItem(
                    id: UUID(),
                    displayName: displayName,
                    state: .active,
                    groupID: TagGroupSeed.classify(displayName: displayName).id
                )
            }
            storedTags.append(contentsOf: created)
            return TagPresetInstallResult(createdTags: created)
        }
    }

    func installStandardOntologyPackage(
        _ package: StandardOntologyPackageInput
    ) throws -> StandardOntologyInstallResult {
        if let sceneReviewTags { return try sceneReviewTags.installStandardOntologyPackage(package, timestampMs: 1_830_000_000_000) }
        return lock.withLock {
            storedStandardOntologyInstallCallCount += 1
            let existingNames = Set(storedTags.map(\.displayName))
            let installed = package.concepts.map { concept in
                storedTags.first(where: { $0.displayName == concept.canonicalName })
                    ?? TagListItem(id: UUID(), displayName: concept.canonicalName, state: .active)
            }
            storedTags.append(contentsOf: installed.filter { !existingNames.contains($0.displayName) })
            return StandardOntologyInstallResult(
                installedTags: installed,
                wasAlreadyInstalled: installed.allSatisfy { existingNames.contains($0.displayName) }
            )
        }
    }

    func setContentRevision(assetID: UUID, contentRevision: Int) {
        lock.withLock {
            guard let index = storedItems.firstIndex(where: { $0.assetID == assetID }) else {
                return
            }
            let item = storedItems[index]
            storedItems[index] = AssetGridItemProjection(
                assetID: item.assetID,
                sourceID: item.sourceID,
                sourceDisplayName: item.sourceDisplayName,
                sourceState: item.sourceState,
                relativePath: item.relativePath,
                fileName: item.fileName,
                mediaKind: item.mediaKind,
                mediaType: item.mediaType,
                durationMs: item.durationMs,
                mediaCreatedAtMs: item.mediaCreatedAtMs,
                mediaModifiedAtMs: item.mediaModifiedAtMs,
                width: item.width,
                height: item.height,
                availability: item.availability,
                contentRevision: contentRevision,
                acceptedTagCount: item.acceptedTagCount,
                rejectedTagCount: item.rejectedTagCount
            )
        }
    }

    func fetchInspectorDetail(assetID: UUID) throws -> AssetInspectorDetail {
        if let database = mapFixtureDatabase {
            return try GRDBAssetCatalogQueryRepository(database: database).fetchInspectorDetail(assetID: assetID)
        }
        let shouldBlock = lock.withLock { () -> Bool in
            storedInspectorDetailFetchCallCount += 1
            guard remainingBlockedInspectorDetailFetches > 0 else { return false }
            remainingBlockedInspectorDetailFetches -= 1
            storedHasStartedBlockedInspectorDetailFetch = true
            return true
        }
        if shouldBlock {
            inspectorDetailGate.wait()
            if lock.withLock({ failBlockedInspectorRead }) { throw FakeWorkspaceError.notFound }
        }
        if inspectorDetailFails {
            throw FakeWorkspaceError.notFound
        }
        return try lock.withLock {
            if storedCreateTagAndAcceptCallCount > 0,
               remainingInspectorDetailFailuresAfterTagCreation > 0
            {
                remainingInspectorDetailFailuresAfterTagCreation -= 1
                throw FakeWorkspaceError.notFound
            }
            guard let item = storedItems.first(where: { $0.assetID == assetID }) else {
                throw FakeWorkspaceError.notFound
            }
            return AssetInspectorDetail(
                assetID: item.assetID,
                sourceID: item.sourceID,
                sourceDisplayName: item.sourceDisplayName,
                sourceState: item.sourceState,
                relativePath: item.relativePath,
                fileName: item.fileName,
                mediaKind: item.mediaKind,
                mediaType: item.mediaType,
                durationMs: item.durationMs,
                mediaCreatedAtMs: item.mediaCreatedAtMs,
                mediaModifiedAtMs: item.mediaModifiedAtMs,
                width: item.width,
                height: item.height,
                availability: item.availability,
                contentRevision: item.contentRevision,
                acceptedTagCount: item.acceptedTagCount,
                rejectedTagCount: item.rejectedTagCount,
                fingerprintSizeBytes: nil,
                fingerprintModifiedAtNs: nil,
                tags: storedTags.map {
                    InspectorTagState(
                        tagID: $0.id,
                        displayName: $0.displayName,
                        tagState: $0.state,
                        decision: decisions[assetID]?[$0.id] ?? .unknown
                    )
                }
            )
        }
    }

    func selectionAggregate(tagIDs: [UUID], assetIDs: [UUID]) throws -> [TagSelectionAggregate] {
        if let database = mapFixtureDatabase {
            return try GRDBTagCatalogRepository(database: database).selectionAggregate(tagIDs: tagIDs, assetIDs: assetIDs)
        }
        return lock.withLock {
            storedSelectionAggregateCallCount += 1
            return tagIDs.map { tagID in
                let states = assetIDs.map { decisions[$0]?[tagID] ?? .unknown }
                return TagSelectionAggregate(
                    tagID: tagID,
                    acceptedCount: states.filter { $0 == .accepted }.count,
                    rejectedCount: states.filter { $0 == .rejected }.count,
                    unknownCount: states.filter { $0 == .unknown }.count
                )
            }
        }
    }

    func mutateTag(
        tagID: UUID,
        assetIDs: [UUID],
        action: LibraryTagDecisionAction
    ) throws -> TagMutationPriorStateSnapshot {
        if let sceneReviewTags {
            let timestamp: Int64 = 1_830_000_000_001
            let result: TagMutationResult
            switch action {
            case .accept: result = try sceneReviewTags.batchAccept(tagID: tagID, assetIDs: assetIDs, timestampMs: timestamp)
            case .reject: result = try sceneReviewTags.batchReject(tagID: tagID, assetIDs: assetIDs, timestampMs: timestamp)
            case .clear: result = try sceneReviewTags.batchClear(tagID: tagID, assetIDs: assetIDs, timestampMs: timestamp)
            }
            return TagMutationPriorStateSnapshot(tagID: tagID, priorStates: result.priorStates)
        }
        if tagMutationFails {
            throw FakeWorkspaceError.tagMutationFailed
        }
        return lock.withLock {
            storedMutateTagCallCount += 1
            let priorStates = assetIDs.map {
                TagMutationPriorState(assetID: $0, priorState: decisions[$0]?[tagID] ?? .unknown)
            }
            for assetID in assetIDs {
                decisions[assetID, default: [:]][tagID] = action.decision
            }
            return TagMutationPriorStateSnapshot(tagID: tagID, priorStates: priorStates)
        }
    }

    func restoreTagMutation(_ snapshot: TagMutationPriorStateSnapshot) throws {
        lock.withLock {
            for prior in snapshot.priorStates {
                decisions[prior.assetID, default: [:]][snapshot.tagID] = prior.priorState
            }
        }
    }


    func createTagAndAccept(
        rawName: String,
        assetIDs: [UUID]
    ) throws -> TagCreateAndApplyResult {
        if tagMutationFails {
            throw FakeWorkspaceError.tagMutationFailed
        }
        return lock.withLock {
            storedCreateTagAndAcceptCallCount += 1
            storedLastCreateTagAssetIDs = Set(assetIDs)
            let tag = TagListItem(
                id: UUID(),
                displayName: rawName,
                state: .active,
                groupID: TagGroupSeed.classify(displayName: rawName).id
            )
            storedTags.append(tag)
            for assetID in assetIDs {
                decisions[assetID, default: [:]][tag.id] = .accepted
            }
            return TagCreateAndApplyResult(
                tagID: tag.id,
                displayName: rawName,
                normalizedName: rawName.lowercased(),
                priorStates: assetIDs.map { TagMutationPriorState(assetID: $0, priorState: .unknown) }
            )
        }
    }

    func renameTag(tagID: UUID, rawName: String) throws -> TagListItem {
        if tagMutationFails {
            throw FakeWorkspaceError.tagMutationFailed
        }
        return try lock.withLock {
            guard let index = storedTags.firstIndex(where: { $0.id == tagID }) else {
                throw FakeWorkspaceError.notFound
            }
            let current = storedTags[index]
            let renamed = TagListItem(
                id: tagID,
                displayName: rawName,
                state: .active,
                groupID: current.groupID
            )
            storedTags[index] = renamed
            return renamed
        }
    }

    func archiveTag(tagID: UUID) throws {
        if tagMutationFails {
            throw FakeWorkspaceError.tagMutationFailed
        }
        lock.withLock {
            storedTags.removeAll { $0.id == tagID }
        }
    }

    func moveTag(tagID: UUID, toGroupID: UUID) throws -> TagListItem {
        if tagMutationFails {
            throw FakeWorkspaceError.tagMutationFailed
        }
        return try lock.withLock {
            guard storedTagGroups.contains(where: { $0.id == toGroupID }) else {
                throw FakeWorkspaceError.notFound
            }
            guard let index = storedTags.firstIndex(where: { $0.id == tagID }) else {
                throw FakeWorkspaceError.notFound
            }
            let current = storedTags[index]
            let moved = TagListItem(
                id: current.id,
                displayName: current.displayName,
                state: current.state,
                groupID: toGroupID
            )
            storedTags[index] = moved
            return moved
        }
    }

    func createTagGroup(rawName: String) throws -> TagGroupListItem {
        if tagMutationFails {
            throw FakeWorkspaceError.tagMutationFailed
        }
        return try lock.withLock {
            if storedTagGroups.contains(where: {
                $0.displayName.caseInsensitiveCompare(rawName) == .orderedSame
            }) {
                throw CatalogQueryError.duplicateTag
            }
            let nextSort = (storedTagGroups.map(\.sortOrder).max() ?? -1) + 1
            let created = TagGroupListItem(
                id: UUID(),
                displayName: rawName,
                sortOrder: nextSort,
                isSystem: false
            )
            storedTagGroups.append(created)
            return created
        }
    }

    func renameTagGroup(groupID: UUID, rawName: String) throws -> TagGroupListItem {
        if tagMutationFails {
            throw FakeWorkspaceError.tagMutationFailed
        }
        return try lock.withLock {
            guard let index = storedTagGroups.firstIndex(where: { $0.id == groupID }) else {
                throw FakeWorkspaceError.notFound
            }
            let current = storedTagGroups[index]
            let renamed = TagGroupListItem(
                id: current.id,
                displayName: rawName,
                sortOrder: current.sortOrder,
                isSystem: current.isSystem
            )
            storedTagGroups[index] = renamed
            return renamed
        }
    }

    func reorderTagGroups(groupIDs: [UUID]) throws -> [TagGroupListItem] {
        if tagMutationFails {
            throw FakeWorkspaceError.tagMutationFailed
        }
        return try lock.withLock {
            let groupsByID = Dictionary(uniqueKeysWithValues: storedTagGroups.map { ($0.id, $0) })
            guard groupIDs.count == storedTagGroups.count,
                  Set(groupIDs).count == groupIDs.count,
                  Set(groupIDs) == Set(storedTagGroups.map(\.id))
            else {
                throw FakeWorkspaceError.notFound
            }
            storedTagGroups = groupIDs.enumerated().compactMap { offset, groupID in
                guard let group = groupsByID[groupID] else { return nil }
                return TagGroupListItem(
                    id: group.id,
                    displayName: group.displayName,
                    sortOrder: offset,
                    isSystem: group.isSystem
                )
            }
            return storedTagGroups
        }
    }

    func deleteTagGroup(groupID: UUID) throws {
        if tagMutationFails {
            throw FakeWorkspaceError.tagMutationFailed
        }
        try lock.withLock {
            guard let group = storedTagGroups.first(where: { $0.id == groupID }) else {
                throw FakeWorkspaceError.notFound
            }
            guard !group.isSystem else {
                throw CatalogQueryError.systemGroupProtected
            }
            storedTagGroups.removeAll { $0.id == groupID }
            let fallback = TagGroupSeed.other.id
            storedTags = storedTags.map { tag in
                guard tag.groupID == groupID else { return tag }
                return TagListItem(
                    id: tag.id,
                    displayName: tag.displayName,
                    state: tag.state,
                    groupID: fallback
                )
            }
        }
    }

    func decidedAssetIDs(tagID: UUID) -> Set<UUID> {
        lock.withLock {
            Set(
                decisions.compactMap { assetID, tagStates in
                    guard let state = tagStates[tagID], state != .unknown else { return nil }
                    return assetID
                }
            )
        }
    }
}

private extension StandardModelSuggestionCapability {
    static let fixture = StandardModelSuggestionCapability(
        target: StandardModelSuggestionTarget(
            standardPackID: "imageall-public-fixture",
            standardPackRevision: "pack-v1"
        ),
        manifestSHA256: "dc7b0a9a8391978a56b7e55f97c1abc73fe9e9834f1c2dd16152fc13883bd873",
        ontologyID: "imageall-public-fixture",
        ontologyRevision: "ontology-v1",
        provider: "rgb-linear",
        modelID: "imageall/fixture-scene-linear",
        modelRevision: "model-v1",
        preprocessingRevision: "rgb-channel-mean-v1",
        mappingRevision: "mapping-v1",
        policyRevision: "policy-v1",
        weightsSHA256: "4129427105a9392e02b5306b657a029f7d0034f05a10d1363254e5f3d579fce9"
    )
}

private final class FakeLocalModelSuggestionClient: LocalModelSuggestionClient, @unchecked Sendable {
    private let lock = NSLock()
    private let result: Result<[LocalModelSuggestion], LocalModelSuggestionClientError>
    private let serviceHealthResult: Result<LocalModelServiceHealth, LocalModelSuggestionClientError>
    private let blocksRequests: Bool
    private let standardCapability: StandardModelSuggestionCapabilityAvailability
    private var storedPersonalCapabilities: [PersonalModelSuggestionCapabilityAvailability]
    private let embeddingResult: Result<PersonalTrainingEmbedding, LocalModelSuggestionClientError>
    private let rebuildResult: Result<PersonalModelSuggestionCapability, LocalModelSuggestionClientError>
    private var storedCallCount = 0
    private var storedServiceHealthCallCount = 0
    private var storedStandardCapabilityCallCount = 0
    private var storedEmbeddingCallCount = 0
    private var storedEmbeddingCacheKeys: [PersonalTrainingEmbeddingCacheKey?] = []
    private var storedRebuildCallCount = 0
    private var storedPersonalCapabilityCallCount = 0
    private var storedLastImageData: Data?
    private var storedLastTarget: ModelSuggestionTarget?
    private var storedLastExpectedActiveBundle: PersonalModelActiveBundleIdentity?
    private var storedLastRebuildSnapshot: PersonalModelRebuildSnapshot?
    private var blockedContinuation: CheckedContinuation<Void, Never>?

    init(
        result: Result<[LocalModelSuggestion], LocalModelSuggestionClientError>,
        serviceHealthResult: Result<LocalModelServiceHealth, LocalModelSuggestionClientError> = .failure(.serviceUnavailable),
        standardCapability: StandardModelSuggestionCapabilityAvailability = .available(.fixture),
        personalCapability: PersonalModelSuggestionCapabilityAvailability = .unavailable,
        personalCapabilities: [PersonalModelSuggestionCapabilityAvailability]? = nil,
        embeddingResult: Result<PersonalTrainingEmbedding, LocalModelSuggestionClientError> = .failure(.serviceUnavailable),
        rebuildResult: Result<PersonalModelSuggestionCapability, LocalModelSuggestionClientError> = .failure(.serviceUnavailable),
        blocksRequests: Bool = false
    ) {
        self.result = result
        self.serviceHealthResult = serviceHealthResult
        self.standardCapability = standardCapability
        storedPersonalCapabilities = personalCapabilities ?? [personalCapability]
        self.embeddingResult = embeddingResult
        self.rebuildResult = rebuildResult
        self.blocksRequests = blocksRequests
    }

    var callCount: Int {
        lock.withLock { storedCallCount }
    }

    var serviceHealthCallCount: Int {
        lock.withLock { storedServiceHealthCallCount }
    }

    var standardCapabilityCallCount: Int {
        lock.withLock { storedStandardCapabilityCallCount }
    }

    var lastImageData: Data? {
        lock.withLock { storedLastImageData }
    }

    var lastTarget: ModelSuggestionTarget? {
        lock.withLock { storedLastTarget }
    }

    var embeddingCallCount: Int {
        lock.withLock { storedEmbeddingCallCount }
    }

    var embeddingCacheKeys: [PersonalTrainingEmbeddingCacheKey?] {
        lock.withLock { storedEmbeddingCacheKeys }
    }

    var rebuildCallCount: Int {
        lock.withLock { storedRebuildCallCount }
    }

    var personalCapabilityCallCount: Int {
        lock.withLock { storedPersonalCapabilityCallCount }
    }

    var lastExpectedActiveBundle: PersonalModelActiveBundleIdentity? {
        lock.withLock { storedLastExpectedActiveBundle }
    }

    var lastRebuildSnapshot: PersonalModelRebuildSnapshot? {
        lock.withLock { storedLastRebuildSnapshot }
    }

    var hasBlockedRequest: Bool {
        lock.withLock { blockedContinuation != nil }
    }

    func releaseBlockedRequest() {
        let continuation = lock.withLock {
            let continuation = blockedContinuation
            blockedContinuation = nil
            return continuation
        }
        continuation?.resume()
    }

    func personalCapability() async throws -> PersonalModelSuggestionCapabilityAvailability {
        lock.withLock {
            let index = min(
                storedPersonalCapabilityCallCount,
                max(0, storedPersonalCapabilities.count - 1)
            )
            storedPersonalCapabilityCallCount += 1
            return storedPersonalCapabilities[index]
        }
    }

    func standardCapability() async throws -> StandardModelSuggestionCapabilityAvailability {
        lock.withLock { storedStandardCapabilityCallCount += 1 }
        return standardCapability
    }

    func serviceHealth() async throws -> LocalModelServiceHealth {
        lock.withLock { storedServiceHealthCallCount += 1 }
        return try serviceHealthResult.get()
    }

    func embedding(
        imageData: Data,
        requestID: String,
        cacheKey: PersonalTrainingEmbeddingCacheKey?
    ) async throws -> PersonalTrainingEmbedding {
        lock.withLock {
            storedEmbeddingCallCount += 1
            storedEmbeddingCacheKeys.append(cacheKey)
        }
        return try embeddingResult.get()
    }

    func rebuildPersonalModel(
        requestID: String,
        expectedActiveBundle: PersonalModelActiveBundleIdentity?,
        snapshot: PersonalModelRebuildSnapshot
    ) async throws -> PersonalModelSuggestionCapability {
        lock.withLock {
            storedRebuildCallCount += 1
            storedLastExpectedActiveBundle = expectedActiveBundle
            storedLastRebuildSnapshot = snapshot
        }
        return try rebuildResult.get()
    }

    func suggestions(
        imageData: Data,
        requestID: String,
        target: ModelSuggestionTarget
    ) async throws -> [LocalModelSuggestion] {
        lock.withLock {
            storedCallCount += 1
            storedLastImageData = imageData
            storedLastTarget = target
        }
        if blocksRequests {
            await withCheckedContinuation { continuation in
                lock.withLock { blockedContinuation = continuation }
            }
        }
        return try result.get()
    }
}

private enum FakeWorkspaceError: Error {
    case scanFailed
    case notFound
    case tagMutationFailed
    case sourceActionFailed
    case cloudPreviewFailed
    case portableExportFailed
    case previewCacheClearFailed
    case photosOriginalStorageClearFailed
    case jobActivityActionFailed
}

private actor FakeAppPersonalModelRebuilder: AppPersonalModelRebuilding {
    private let result: Result<AppPersonalLinearHeadIdentity, Error>
    private var storedCallCount = 0
    private var storedSnapshots: [PersonalTrainingSnapshot] = []

    init(result: Result<AppPersonalLinearHeadIdentity, Error>) {
        self.result = result
    }

    func rebuild(
        snapshotSource: any AppPersonalTrainingSnapshotSource
    ) async throws -> AppPersonalLinearHeadIdentity {
        storedCallCount += 1
        storedSnapshots.append(try await snapshotSource.currentSnapshot())
        return try result.get()
    }

    func callCount() -> Int {
        storedCallCount
    }

    func snapshots() -> [PersonalTrainingSnapshot] {
        storedSnapshots
    }
}

private actor BlockingAppPersonalModelRebuilder: AppPersonalModelRebuilding {
    private let result: AppPersonalLinearHeadIdentity
    private var continuation: CheckedContinuation<Void, Never>?
    private var started = false

    init(result: AppPersonalLinearHeadIdentity) {
        self.result = result
    }

    func rebuild(
        snapshotSource: any AppPersonalTrainingSnapshotSource
    ) async throws -> AppPersonalLinearHeadIdentity {
        _ = try await snapshotSource.currentSnapshot()
        started = true
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
        return result
    }

    func didStart() -> Bool {
        started
    }

    func resume() {
        continuation?.resume()
        continuation = nil
    }
}

private actor FakeAppPersonalSampleSuggester: AppPersonalSampleSuggesting {
    private let batch: AppPersonalSampleSuggestionBatch
    private var storedCandidates: [[PersonalSuggestionCandidate]] = []

    init(batch: AppPersonalSampleSuggestionBatch) {
        self.batch = batch
    }

    func suggest(
        candidates: [PersonalSuggestionCandidate],
        maximumSuggestionsPerAsset _: Int,
        embedding: @escaping @Sendable (PersonalSuggestionCandidate) async throws -> AppCoreMLEmbedding
    ) async throws -> AppPersonalSampleSuggestionBatch {
        storedCandidates.append(candidates)
        for candidate in candidates {
            _ = try await embedding(candidate)
        }
        return batch
    }

    func requestedCandidates() -> [PersonalSuggestionCandidate] {
        storedCandidates.last ?? []
    }
}

private actor FakeAppPersonalTagLibrarySuggester: AppPersonalTagLibrarySuggesting {
    private let batch: AppPersonalTagLibrarySuggestionBatch
    private var storedTagIDs: [UUID] = []
    private var storedCandidates: [[PersonalSuggestionCandidate]] = []

    init(batch: AppPersonalTagLibrarySuggestionBatch) {
        self.batch = batch
    }

    func capability(
        mediaKind _: MediaKind,
        tagID: UUID
    ) async throws -> PersonalModelSuggestionCapability {
        storedTagIDs.append(tagID)
        return batch.capability
    }

    func suggest(
        tagID: UUID,
        candidates: [PersonalSuggestionCandidate],
        maximumPendingCount _: Int,
        minimumScore _: Double,
        embedding: @escaping @Sendable (PersonalSuggestionCandidate) async throws -> AppCoreMLEmbedding,
        progress: (@Sendable (Int, Int, Int) -> Void)?
    ) async throws -> AppPersonalTagLibrarySuggestionBatch {
        storedTagIDs.append(tagID)
        storedCandidates.append(candidates)
        for (index, candidate) in candidates.enumerated() {
            _ = try await embedding(candidate)
            progress?(index + 1, min(index + 1, batch.hits.count), batch.skippedCount)
        }
        return batch
    }

    func requestedTagIDs() -> [UUID] {
        storedTagIDs
    }
}

private struct SelectedAssetEmbeddingCacheRequest: Equatable {
    let assetID: UUID
    let contentRevision: Int
    let imageData: Data
}

private actor FakeSelectedAssetEmbeddingCache: AppSelectedAssetEmbeddingCaching {
    private var storedRequests: [SelectedAssetEmbeddingCacheRequest] = []
    private var cachedKeys: Set<String> = []
    private let failure: Error?

    init(failure: Error? = nil) {
        self.failure = failure
    }

    func cacheSelectedAsset(
        assetID: UUID,
        contentRevision: Int,
        imageData: @escaping @Sendable () async throws -> Data
    ) async throws -> AppCoreMLCachedEmbedding {
        if let failure { throw failure }
        let key = "\(assetID.uuidString.lowercased())|\(contentRevision)"
        let identity = AppCoreMLModelIdentity(
            provider: "dinov2",
            modelID: "facebook/dinov2-small",
            modelRevision: "fixture",
            preprocessingRevision: "fixture",
            embeddingSemantics: "fixture",
            postprocessingRevision: "fixture",
            elementType: "float32",
            elementCount: 1,
            sourceModelSHA256: String(repeating: "1", count: 64),
            artifactSHA256: String(repeating: "2", count: 64),
            manifestSHA256: String(repeating: "3", count: 64),
            licenseID: "Apache-2.0",
            licenseSHA256: String(repeating: "4", count: 64)
        )
        if cachedKeys.contains(key) {
            return AppCoreMLCachedEmbedding(
                identity: identity,
                values: [0.5],
                vectorSHA256: String(repeating: "5", count: 64),
                origin: .cacheHit
            )
        }
        let data = try await imageData()
        cachedKeys.insert(key)
        storedRequests.append(
            SelectedAssetEmbeddingCacheRequest(
                assetID: assetID,
                contentRevision: contentRevision,
                imageData: data
            )
        )
        return AppCoreMLCachedEmbedding(
            identity: identity,
            values: [0.5],
            vectorSHA256: String(repeating: "5", count: 64),
            origin: .generated
        )
    }

    func requests() -> [SelectedAssetEmbeddingCacheRequest] {
        storedRequests
    }
}

private struct FakePersonalSuggestionReplacement: Equatable {
    let candidate: PersonalSuggestionCandidate
    let predictions: [PersonalSuggestionPrediction]
    let expectedCapability: PersonalModelSuggestionCapability
}

private struct FakePersonalTagLibraryReplacement: Equatable {
    let tagID: UUID
    let hits: [AppPersonalTagLibrarySuggestionHit]
    let expectedCapability: PersonalModelSuggestionCapability
    let maximumPendingCount: Int
}

private struct FakeStandardSuggestionReplacement: Equatable {
    let assetID: UUID
    let contentRevision: Int
    let suggestions: [LocalModelSuggestion]
    let expectedTarget: StandardModelSuggestionTarget
}

private final class FakeTrainingWorkspacePort: TrainingWorkspacePort, @unchecked Sendable {
    private let lock = NSLock()
    private let runs: [TrainingRunRecord]
    private let slots: [TrainingWorkspaceSlot]
    private var storedRequestedMethods: [TrainingRunMethod?] = []
    private var storedRequestedMediaKinds: [MediaKind] = []

    init(runs: [TrainingRunRecord], slots: [TrainingWorkspaceSlot]) {
        self.runs = runs
        self.slots = slots
    }

    var requestedMethods: [TrainingRunMethod?] {
        lock.withLock { storedRequestedMethods }
    }

    var requestedMediaKinds: [MediaKind] {
        lock.withLock { storedRequestedMediaKinds }
    }

    func snapshot(
        mediaKind: MediaKind,
        method: TrainingRunMethod?,
        limit: Int
    ) throws -> TrainingWorkspaceSnapshot {
        lock.withLock {
            storedRequestedMethods.append(method)
            storedRequestedMediaKinds.append(mediaKind)
            return TrainingWorkspaceSnapshot(
                runs: Array(
                    runs
                        .filter { $0.mediaKind == mediaKind }
                        .filter { method == nil || $0.method == method }
                        .prefix(limit)
                ),
                slots: mediaKind == .image
                    ? slots
                    : TrainingRunMethod.allCases.map {
                        TrainingWorkspaceSlot(
                            method: $0,
                            isPublished: false,
                            publishedRunID: nil,
                            artifactRef: nil
                        )
                    }
            )
        }
    }
}

private final class BlockingTrainingWorkspacePort: TrainingWorkspacePort, @unchecked Sendable {
    private let lock = NSLock()
    private let release = DispatchSemaphore(value: 0)
    private var storedDidStart = false

    var didStart: Bool {
        lock.withLock { storedDidStart }
    }

    func snapshot(
        mediaKind _: MediaKind,
        method _: TrainingRunMethod?,
        limit _: Int
    ) throws -> TrainingWorkspaceSnapshot {
        lock.withLock { storedDidStart = true }
        release.wait()
        return TrainingWorkspaceSnapshot(
            runs: [],
            slots: TrainingRunMethod.allCases.map {
                TrainingWorkspaceSlot(
                    method: $0,
                    isPublished: false,
                    publishedRunID: nil,
                    artifactRef: nil
                )
            }
        )
    }

    func resume() {
        release.signal()
    }
}

private final class FakePersonalizationReviewPort: PersonalizationReviewPort, @unchecked Sendable {
    private let queueMediaKind: MediaKind
    private let lock = NSLock()
    private var storedOverviews: [SuggestionTagOverview]
    private var storedQueueItems: [ReviewQueueItemProjection]
    private var storedPendingByAsset: [UUID: [AssetPendingSuggestion]]
    private let personalCandidates: [PersonalSuggestionCandidate]
    private var storedActivatedPersonalCapabilities: [PersonalModelSuggestionCapability] = []
    private var storedEnqueuedPersonalCapability: PersonalModelSuggestionCapability?
    private var storedEnqueuedStandardTarget: StandardModelSuggestionTarget?
    private var storedStandardLibraryJob: StandardLibrarySuggestionJobProjection?
    private var storedPersonalLibraryJob: PersonalLibrarySuggestionJobProjection?
    private var storedFeatureSuggestionJob: FeatureSuggestionJobProjection?
    private var storedPersonalSuggestionReplacements: [FakePersonalSuggestionReplacement] = []
    private var storedPersonalTagLibraryReplacements: [FakePersonalTagLibraryReplacement] = []
    private var storedStandardSuggestionReplacements: [FakeStandardSuggestionReplacement] = []
    private var storedPersonalSuggestionInvalidationCallCount = 0
    private var storedPersonalModelRebuildEnqueueCallCount = 0
    private var storedQueueFetchCallCount = 0
    private var storedLastQueueTagFilter = ReviewQueueTagFilter()
    private var storedBeforeFilteredQueueRead: (@Sendable () -> Void)?
    private var failsQueueRead = false
    func setQueueReadFailure(_ fails: Bool) { lock.withLock { failsQueueRead = fails } }
    private var storedReviewStateSnapshotCallCount = 0
    private let queuePageSize: Int?
    private let trainingSnapshot: PersonalTrainingSnapshot?
    private let standardSuggestionReplacementFails: Bool
    private let featureCompletion:
        (candidates: Int, aboveThreshold: Int, skipped: Int)?
    var decidedAssetIDsProvider: (@Sendable (UUID) -> Set<UUID>)?
    let blocksRunPendingJobs: Bool
    private let pendingJobsBlocker = DispatchSemaphore(value: 0)
    private(set) var enqueueCallCount = 0
    private(set) var runPendingJobsCallCount = 0

    init(
        queueMediaKind: MediaKind = .image,
        overviews: [SuggestionTagOverview] = [],
        queueItems: [ReviewQueueItemProjection] = [],
        pendingByAsset: [UUID: [AssetPendingSuggestion]] = [:],
        personalCandidates: [PersonalSuggestionCandidate] = [],
        personalLibraryJob: PersonalLibrarySuggestionJobProjection? = nil,
        standardLibraryJob: StandardLibrarySuggestionJobProjection? = nil,
        trainingSnapshot: PersonalTrainingSnapshot? = nil,
        standardSuggestionReplacementFails: Bool = false,
        blocksRunPendingJobs: Bool = false,
        queuePageSize: Int? = nil,
        featureCompletion: (candidates: Int, aboveThreshold: Int, skipped: Int)? = nil
    ) {
        self.queueMediaKind = queueMediaKind
        storedOverviews = overviews
        storedQueueItems = queueItems
        storedPendingByAsset = pendingByAsset
        self.personalCandidates = personalCandidates
        storedPersonalLibraryJob = personalLibraryJob
        storedStandardLibraryJob = standardLibraryJob
        self.trainingSnapshot = trainingSnapshot
        self.standardSuggestionReplacementFails = standardSuggestionReplacementFails
        self.featureCompletion = featureCompletion
        self.blocksRunPendingJobs = blocksRunPendingJobs
        self.queuePageSize = queuePageSize
    }

    func replaceQueueItems(_ items: [ReviewQueueItemProjection]) {
        lock.withLock { storedQueueItems = items }
    }

    var activatedPersonalCapability: PersonalModelSuggestionCapability? {
        lock.withLock { storedActivatedPersonalCapabilities.last }
    }

    var activatedPersonalCapabilities: [PersonalModelSuggestionCapability] {
        lock.withLock { storedActivatedPersonalCapabilities }
    }

    var enqueuedPersonalCapability: PersonalModelSuggestionCapability? {
        lock.withLock { storedEnqueuedPersonalCapability }
    }

    var enqueuedStandardTarget: StandardModelSuggestionTarget? {
        lock.withLock { storedEnqueuedStandardTarget }
    }

    var personalSuggestionReplacements: [FakePersonalSuggestionReplacement] {
        lock.withLock { storedPersonalSuggestionReplacements }
    }

    var personalTagLibraryReplacements: [FakePersonalTagLibraryReplacement] {
        lock.withLock { storedPersonalTagLibraryReplacements }
    }

    var standardSuggestionReplacements: [FakeStandardSuggestionReplacement] {
        lock.withLock { storedStandardSuggestionReplacements }
    }

    var personalSuggestionInvalidationCallCount: Int {
        lock.withLock { storedPersonalSuggestionInvalidationCallCount }
    }

    var personalModelRebuildEnqueueCallCount: Int {
        lock.withLock { storedPersonalModelRebuildEnqueueCallCount }
    }

    var queueFetchCallCount: Int {
        lock.withLock { storedQueueFetchCallCount }
    }

    var reviewStateSnapshotCallCount: Int {
        lock.withLock { storedReviewStateSnapshotCallCount }
    }

    private(set) var lastEnqueuedSourceIDs: [UUID]?
    private(set) var lastPendingCountSourceIDs: [UUID]?
    private(set) var lastOverviewSourceIDs: [UUID]?
    private(set) var lastQueueSourceIDs: [UUID]?

    func totalPendingSuggestionCount(sourceIDs: [UUID]?) throws -> Int {
        lock.withLock {
            lastPendingCountSourceIDs = sourceIDs
            return storedQueueItems.count
        }
    }

    func tagOverviews(sourceIDs: [UUID]?) throws -> [SuggestionTagOverview] {
        lock.withLock {
            lastOverviewSourceIDs = sourceIDs
            return storedOverviews
        }
    }

    func reviewStateSnapshot(
        mediaKind: MediaKind,
        sourceIDs: [UUID]?
    ) throws -> PersonalizationReviewStateSnapshot {
        lock.withLock {
            storedReviewStateSnapshotCallCount += 1
            lastPendingCountSourceIDs = sourceIDs
            lastOverviewSourceIDs = sourceIDs
            return PersonalizationReviewStateSnapshot(
                totalPendingSuggestionCount: mediaKind == .image ? storedQueueItems.count : 0,
                tagOverviews: mediaKind == .image ? storedOverviews : [],
                personalLibrarySuggestionJob: mediaKind == .image ? storedPersonalLibraryJob : nil,
                standardLibrarySuggestionJob: mediaKind == .image ? storedStandardLibraryJob : nil
            )
        }
    }

    func fetchReviewQueue(
        tagID: UUID,
        sourceIDs: [UUID]?,
        cursor: ReviewQueueCursor?,
        limit: Int
    ) throws -> ReviewQueuePage {
        try lock.withLock {
            if failsQueueRead { throw PersonalizationReviewError.persistenceFailure }
            storedQueueFetchCallCount += 1
            lastQueueSourceIDs = sourceIDs
            let excluded = decidedAssetIDsProvider?(tagID) ?? []
            let visible = storedQueueItems.filter { !excluded.contains($0.assetID) }
            let startIndex = cursor
                .flatMap { String(data: $0.token, encoding: .utf8) }
                .flatMap(Int.init) ?? 0
            let pageSize = min(queuePageSize ?? limit, limit)
            let items = Array(visible.dropFirst(startIndex).prefix(pageSize))
            let nextIndex = startIndex + items.count
            let nextCursor = nextIndex < visible.count
                ? ReviewQueueCursor(token: Data(String(nextIndex).utf8))
                : nil
            return ReviewQueuePage(items: items, nextCursor: nextCursor)
        }
    }

    func fetchReviewQueue(
        mediaKind: MediaKind, tagID: UUID, sourceIDs: [UUID]?,
        cursor: ReviewQueueCursor?, limit: Int
    ) throws -> ReviewQueuePage {
        guard mediaKind == queueMediaKind else { return ReviewQueuePage(items: [], nextCursor: nil) }
        return try fetchReviewQueue(tagID: tagID, sourceIDs: sourceIDs, cursor: cursor, limit: limit)
    }

    func fetchReviewQueue(
        mediaKind: MediaKind,
        tagID: UUID,
        sourceIDs: [UUID]?,
        tagFilter: ReviewQueueTagFilter,
        cursor: ReviewQueueCursor?,
        limit: Int
    ) throws -> ReviewQueuePage {
        let beforeRead = lock.withLock {
            storedLastQueueTagFilter = tagFilter
            guard !tagFilter.isEmpty else { return nil as (@Sendable () -> Void)? }
            defer { storedBeforeFilteredQueueRead = nil }
            return storedBeforeFilteredQueueRead
        }
        beforeRead?()
        guard mediaKind == queueMediaKind else {
            return ReviewQueuePage(items: [], nextCursor: nil)
        }
        return try fetchReviewQueue(
            tagID: tagID, sourceIDs: sourceIDs, cursor: cursor, limit: limit
        )
    }

    var lastQueueTagFilter: ReviewQueueTagFilter {
        lock.withLock { storedLastQueueTagFilter }
    }

    func beforeNextFilteredQueueRead(_ operation: @escaping @Sendable () -> Void) {
        lock.withLock { storedBeforeFilteredQueueRead = operation }
    }

    func pendingSuggestionsForAsset(assetID: UUID) throws -> [AssetPendingSuggestion] {
        lock.withLock { storedPendingByAsset[assetID] ?? [] }
    }

    func personalTrainingSnapshot() throws -> PersonalTrainingSnapshot {
        guard let trainingSnapshot else {
            throw PersonalizationReviewError.persistenceFailure
        }
        return trainingSnapshot
    }

    func personalTrainingSnapshot(limitingToAssetIDs assetIDs: Set<UUID>) throws -> PersonalTrainingSnapshot {
        try personalTrainingSnapshot(limitingToTagIDs: nil, limitingToAssetIDs: assetIDs)
    }

    func personalTrainingSnapshot(
        limitingToTagIDs tagIDs: Set<UUID>,
        limitingToAssetIDs assetIDs: Set<UUID>?
    ) throws -> PersonalTrainingSnapshot {
        try personalTrainingSnapshot(limitingToTagIDs: Optional(tagIDs), limitingToAssetIDs: assetIDs)
    }

    private func personalTrainingSnapshot(
        limitingToTagIDs tagIDs: Set<UUID>?,
        limitingToAssetIDs assetIDs: Set<UUID>?
    ) throws -> PersonalTrainingSnapshot {
        let base = try personalTrainingSnapshot()
        if let tagIDs, tagIDs.isEmpty {
            return PersonalTrainingSnapshot(
                catalogScopeID: base.catalogScopeID,
                personalTagIDs: [],
                decisions: []
            )
        }
        if let assetIDs, assetIDs.isEmpty {
            return PersonalTrainingSnapshot(
                catalogScopeID: base.catalogScopeID,
                personalTagIDs: [],
                decisions: []
            )
        }
        var scopedDecisions = base.decisions
        if let tagIDs {
            scopedDecisions = scopedDecisions.filter { tagIDs.contains($0.tagID) }
        }
        if let assetIDs {
            scopedDecisions = scopedDecisions.filter { assetIDs.contains($0.assetID) }
        }
        let acceptedCounts = Dictionary(
            grouping: scopedDecisions.filter { $0.state == .manualAccepted },
            by: \.tagID
        ).mapValues(\.count)
        let trainableTagIDs = Set(
            acceptedCounts.compactMap { tagID, count in
                count >= 2 ? tagID : nil
            }
        )
        let decisions = scopedDecisions.filter {
            trainableTagIDs.contains($0.tagID) && $0.state == .manualAccepted
        }
        let resolvedTagIDs = Array(trainableTagIDs).sorted {
            $0.uuidString.lowercased() < $1.uuidString.lowercased()
        }
        return PersonalTrainingSnapshot(
            catalogScopeID: base.catalogScopeID,
            personalTagIDs: resolvedTagIDs,
            decisions: decisions
        )
    }

    func enqueuePersonalModelRebuildIfReady() throws -> UUID? {
        lock.withLock {
            storedPersonalModelRebuildEnqueueCallCount += 1
            return UUID()
        }
    }

    func personalSuggestionCandidates(
        afterAssetID: UUID?,
        limit: Int,
        sourceIDs _: [UUID]?,
        excludingDecisionsForTagID: UUID?
    ) throws -> [PersonalSuggestionCandidate] {
        lock.withLock {
            let decided = excludingDecisionsForTagID.flatMap { decidedAssetIDsProvider?($0) } ?? []
            let filtered = personalCandidates.filter { !decided.contains($0.assetID) }
            let startIndex = afterAssetID
                .flatMap { id in filtered.firstIndex(where: { $0.assetID == id }) }
                .map { $0 + 1 } ?? 0
            return Array(filtered.dropFirst(startIndex).prefix(limit))
        }
    }

    func activatePersonalSuggestionBundle(
        _ capability: PersonalModelSuggestionCapability
    ) throws {
        lock.withLock { storedActivatedPersonalCapabilities.append(capability) }
    }

    func replacePersonalSuggestions(
        candidate: PersonalSuggestionCandidate,
        predictions: [PersonalSuggestionPrediction],
        expectedCapability: PersonalModelSuggestionCapability
    ) throws -> Int {
        lock.withLock {
            storedPersonalSuggestionReplacements.append(
                FakePersonalSuggestionReplacement(
                    candidate: candidate,
                    predictions: predictions,
                    expectedCapability: expectedCapability
                )
            )
            return predictions.count
        }
    }

    func replacePersonalTagLibrarySuggestions(
        tagID: UUID,
        hits: [AppPersonalTagLibrarySuggestionHit],
        expectedCapability: PersonalModelSuggestionCapability,
        maximumPendingCount: Int
    ) throws -> Int {
        lock.withLock {
            storedPersonalTagLibraryReplacements.append(
                FakePersonalTagLibraryReplacement(
                    tagID: tagID,
                    hits: hits,
                    expectedCapability: expectedCapability,
                    maximumPendingCount: maximumPendingCount
                )
            )
            return min(hits.count, maximumPendingCount)
        }
    }

    func replaceStandardSuggestions(
        assetID: UUID,
        contentRevision: Int,
        suggestions: [LocalModelSuggestion],
        expectedTarget: StandardModelSuggestionTarget
    ) throws -> Int {
        if standardSuggestionReplacementFails {
            throw PersonalizationReviewError.persistenceFailure
        }
        return lock.withLock {
            storedStandardSuggestionReplacements.append(
                FakeStandardSuggestionReplacement(
                    assetID: assetID,
                    contentRevision: contentRevision,
                    suggestions: suggestions,
                    expectedTarget: expectedTarget
                )
            )
            return suggestions.count
        }
    }

    func invalidateAllPersonalSuggestionBundles() throws {
        lock.withLock {
            storedPersonalSuggestionInvalidationCallCount += 1
            storedActivatedPersonalCapabilities = []
            storedPersonalSuggestionReplacements = []
            storedPersonalTagLibraryReplacements = []
        }
    }

    func enqueueFullLibrarySuggestions(
        tagID: UUID,
        mode: PersonalizationReviewEnqueueMode,
        sourceIDs: [UUID]?
    ) throws -> UUID {
        lock.withLock {
            let jobID = UUID()
            enqueueCallCount += 1
            lastEnqueuedSourceIDs = sourceIDs
            if featureCompletion != nil {
                storedFeatureSuggestionJob = FeatureSuggestionJobProjection(
                    id: jobID,
                    state: .pending,
                    candidateCount: 0,
                    aboveThresholdCount: 0,
                    skippedCount: 0
                )
            }
            return jobID
        }
    }

    func featureSuggestionJob(jobID: UUID) throws -> FeatureSuggestionJobProjection? {
        lock.withLock {
            guard storedFeatureSuggestionJob?.id == jobID else { return nil }
            return storedFeatureSuggestionJob
        }
    }

    func enqueuePersonalLibrarySuggestions(
        capability: PersonalModelSuggestionCapability,
        sourceIDs: [UUID]?
    ) throws -> UUID {
        lock.withLock {
            let jobID = UUID()
            lastEnqueuedSourceIDs = sourceIDs
            storedActivatedPersonalCapabilities = [capability]
            storedEnqueuedPersonalCapability = capability
            storedPersonalLibraryJob = PersonalLibrarySuggestionJobProjection(
                id: jobID,
                state: .pending,
                checkedCount: 0,
                totalCount: nil,
                suggestedCount: 0,
                skippedCount: 0,
                lastErrorCode: nil
            )
            return jobID
        }
    }

    func enqueueStandardLibrarySuggestions(
        target: StandardModelSuggestionTarget,
        sourceIDs: [UUID]?
    ) throws -> UUID {
        lock.withLock {
            let jobID = UUID()
            lastEnqueuedSourceIDs = sourceIDs
            storedEnqueuedStandardTarget = target
            storedStandardLibraryJob = StandardLibrarySuggestionJobProjection(
                id: jobID,
                state: .pending,
                checkedCount: 0,
                totalCount: nil,
                suggestedCount: 0,
                skippedCount: 0,
                lastErrorCode: nil
            )
            return jobID
        }
    }

    func standardLibrarySuggestionJob() throws -> StandardLibrarySuggestionJobProjection? {
        lock.withLock { storedStandardLibraryJob }
    }

    func personalLibrarySuggestionJob() throws -> PersonalLibrarySuggestionJobProjection? {
        lock.withLock { storedPersonalLibraryJob }
    }

    func pauseSuggestionJob(jobID: UUID) throws {}
    func resumeSuggestionJob(jobID: UUID) throws {}
    func cancelSuggestionJob(jobID: UUID) throws {}

    func runPendingSuggestionJobs(maxSteps: Int?) throws -> Bool {
        let didWork = lock.withLock {
            runPendingJobsCallCount += 1
            guard let featureCompletion,
                  let job = storedFeatureSuggestionJob,
                  !job.state.isTerminal
            else {
                return false
            }
            storedFeatureSuggestionJob = FeatureSuggestionJobProjection(
                id: job.id,
                state: .completed,
                candidateCount: featureCompletion.candidates,
                aboveThresholdCount: featureCompletion.aboveThreshold,
                skippedCount: featureCompletion.skipped
            )
            return true
        }
        if blocksRunPendingJobs {
            _ = pendingJobsBlocker.wait(timeout: .now() + 5)
        }
        return didWork
    }

    func releaseBlockedPendingJobs() {
        pendingJobsBlocker.signal()
    }
}

/// Publish a complete JSON array for live readers without serializing the history on the UI thread.
private actor GalleryObservationLog {
    let url: URL
    private var contents = Data("[".utf8)

    init(url: URL) { self.url = url }

    func append(_ sample: Data) throws -> Double {
        let start = ProcessInfo.processInfo.systemUptime
        if contents.count > 1 { contents.append(contentsOf: ",".utf8) }
        contents.append(sample)
        contents.append(contentsOf: "]".utf8)
        defer { contents.removeLast() }
        try contents.write(to: url, options: .atomic)
        return (ProcessInfo.processInfo.systemUptime - start) * 1_000
    }
}

private struct GallerySyntheticVideoProvider: LibraryVideoPlaybackProviding {
    let url: URL
    func prepareVideoPlayback(assetID: UUID) async throws -> LibraryVideoPlaybackResource {
        LibraryVideoPlaybackResource(url: url)
    }
}


final class SourceImportUIFixture: @unchecked Sendable {
    let sourceID: UUID
    let database: CatalogDatabase
    let queue: GRDBJobQueue
    let coordinator: JobExecutionCoordinator
    let images: DerivedImageCacheService
    let importer: FolderSourceMediaImportService
    let target: URL
    let existingBytes: Data
    let bookmarks: FolderReconcileTestSupport.TestBookmarkPort

    init(root: URL, reopening id: UUID? = nil) throws {
        sourceID = id ?? UUID()
        target = root.appendingPathComponent("Target")
        let input = root.appendingPathComponent("Input")
        if id == nil {
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            try FileManager.default.createDirectory(at: input.appendingPathComponent("Nested"), withIntermediateDirectories: true)
        }
        func png(_ red: UInt8, _ green: UInt8, _ blue: UInt8) -> Data {
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 320, pixelsHigh: 240,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 1280, bitsPerPixel: 32)!
            for i in stride(from: 0, to: 320 * 240 * 4, by: 4) {
                rep.bitmapData![i] = red; rep.bitmapData![i+1] = green; rep.bitmapData![i+2] = blue; rep.bitmapData![i+3] = 255
            }
            return rep.representation(using: .png, properties: [:])!
        }
        existingBytes = png(50, 100, 220)
        if id == nil {
            try existingBytes.write(to: target.appendingPathComponent("existing.png"))
            try png(220, 80, 50).write(to: input.appendingPathComponent("red.png"))
            try png(50, 180, 90).write(to: input.appendingPathComponent("Nested/green.png"))
        }
        database = try CatalogDatabase.open(at: root.appendingPathComponent("catalog.sqlite"))
        let bookmark = Data("synthetic-source-only".utf8)
        bookmarks = FolderReconcileTestSupport.TestBookmarkPort(rootByBookmark: [bookmark: target])
        let repository = GRDBFolderSourceAuthorizationRepository(database: database)
        if id == nil {
            try repository.connectFolder(sourceID: sourceID, displayName: "可丢弃导入验收", bookmark: bookmark,
                mutationBookmark: bookmark, jobID: UUID(), nowMs: FolderReconcileTestSupport.baseTimeMs)
        }
        queue = FolderReconcileTestSupport.makeQueue(database: database)
        let access = FolderReconcileTestSupport.makeSourceAccess(database: database, bookmarkPort: bookmarks)
        coordinator = FolderReconcileTestSupport.makeCoordinator(queue: queue, handler: FolderReconcileHandler(rootAccess: access))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Caches/ImageAll"), withIntermediateDirectories: true)
        images = DerivedImageCacheService(database: database, cachesDirectory: root.appendingPathComponent("Caches/ImageAll"),
            sourceAccess: access, clock: FixedJobClock(nowMs: FolderReconcileTestSupport.baseTimeMs))
        importer = FolderSourceMediaImportService(sourceRepository: repository, bookmarkPort: bookmarks)
        try scan()
    }
    func enqueue() throws {
        _ = try queue.enqueueOrReuseActive(FolderReconcileJobFactory.makeEnqueueCommand(jobID: UUID(), sourceID: sourceID,
            notBeforeMs: FolderReconcileTestSupport.baseTimeMs))
    }
    func scan() throws {
        while let result = try coordinator.claimAndExecuteOnce(.init(owner: "source-import-ui", leaseDurationMs: 60000,
            allowedKinds: [FolderReconcileJobFactory.kind], allowedSourceIDs: [sourceID])) {
            guard result.snapshot.state == .completed else { throw FolderMediaImportError.changed }
        }
    }
    func page() throws -> AssetPageResult {
        try GRDBAssetCatalogQueryRepository(database: database).fetchAssetPage(.init(filter: .init(), sort: .fileNameAscending, cursor: nil, limit: 50))
    }
}
