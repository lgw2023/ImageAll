import Foundation
import Testing
@testable import ImageAllLocalLibrary

@MainActor
private final class SyntheticBrowsingSource: LocalLibraryBrowsingSource {
    var canRead = true
    var names = ["a", "b", "c"]
    var visible: Set<String> = ["a", "b", "c"]
    var pageCalls = 0
    var pauseNext = false
    var pending: CheckedContinuation<[LocalObservedAsset], Never>?
    var captured: [LocalObservedAsset] = []

    private var filtered: [String] = []
    func refresh(matching identifiers: Set<String>?, media: LocalMediaFilter) async throws -> Int {
        filtered = names.filter { identifiers?.contains($0) ?? true }
        return filtered.count
    }
    func observations(in range: Range<Int>) async throws -> [LocalObservedAsset] {
        pageCalls += 1
        let page = range.map { LocalObservedAsset(localIdentifier: filtered[$0], kind: "image",
                                                  creationDate: nil, isFavorite: false) }
        if pauseNext {
            pauseNext = false
            captured = page
            return await withCheckedContinuation { pending = $0 }
        }
        return page
    }
    func visibleIdentifiers(in candidates: Set<String>) throws -> Set<String> { candidates.intersection(visible) }
    func resume() {
        pending?.resume(returning: captured)
        pending = nil
    }
}

@MainActor
@Test func browsePermissionContractionPreservesFactsAcrossRestart() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("local.sqlite")
    let store = try LocalLibraryStore(url: url)
    let source = SyntheticBrowsingSource()
    let browser = LocalLibraryBrowser(store: store, source: source, pageSize: 2)
    try await browser.refresh()
    #expect(browser.assets.map(\.localIdentifier) == ["a", "b"])
    let a = try #require(browser.assets.first)
    let tag = try await store.createTag(name: "保留")
    try await store.setDecision(assetID: a.id, tagID: tag, decision: .accepted)
    try await store.setShared(assetID: a.id, shared: true)
    try await store.setFavoriteTarget(assetID: a.id, isFavorite: true)
    let pending = try await store.pendingSharedOperations().map(\.id)
    source.visible = ["b", "c"] // limited authorization keeps its enum but loses an asset
    try await browser.loadMore()
    #expect(browser.assets.map(\.localIdentifier) == ["b", "c"])
    source.canRead = false
    try await browser.refresh()
    #expect(browser.assets.isEmpty && !browser.hasMore)
    let calls = source.pageCalls
    try await browser.loadMore()
    #expect(source.pageCalls == calls)
    let reopened = try LocalLibraryStore(url: url)
    #expect(try await reopened.decisions(assetID: a.id)[tag] == .accepted)
    #expect(try await reopened.pendingSharedOperations().map(\.id) == pending)
    source.canRead = true
    source.visible = ["a", "b", "c"]
    let afterRestart = LocalLibraryBrowser(store: reopened, source: source, pageSize: 2)
    try await afterRestart.refresh()
    #expect(afterRestart.assets.first?.id == a.id)
    #expect(afterRestart.assets.first?.favoriteTarget == true)
}

@MainActor
@Test(arguments: [false, true])
func oldBrowsePageCannotReappearAfterRefresh(deny: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try LocalLibraryStore(url: root.appendingPathComponent("local.sqlite"))
    let source = SyntheticBrowsingSource()
    let browser = LocalLibraryBrowser(store: store, source: source, pageSize: 1)
    try await browser.refresh()
    source.pauseNext = true
    let oldLoad = Task { try await browser.loadMore() }
    while source.pending == nil { await Task.yield() }
    try await browser.loadMore() // repeated UI action must not request the same page twice
    #expect(source.pageCalls == 2)
    source.canRead = !deny
    source.names = ["c"]
    source.visible = ["c"]
    try await browser.refresh()
    source.resume()
    try await oldLoad.value
    #expect(browser.assets.map(\.localIdentifier) == (deny ? [] : ["c"]))
    #expect(!browser.hasMore)
}

@MainActor
@Test func newBatchExcludesPriorScopeAndReplacesOnlyAfterVersionCheck() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try LocalLibraryStore(url: root.appendingPathComponent("local.sqlite"))
    let source = SyntheticBrowsingSource()
    let browser = LocalLibraryBrowser(store: store, source: source, pageSize: 2)
    try await browser.refresh()
    let prior = try #require(browser.assets.first)
    let addedAsset = try #require(browser.assets.last)
    let collection = try await store.createCollection(name: "新内容集合")
    _ = try await store.setMembership(assetID: addedAsset.id, collectionID: collection, included: true)
    #expect(try await store.privateCollectionNameRevisions()[collection] != nil)
    try await store.setShared(assetID: prior.id, shared: true)
    let preview = try await browser.prepareBulkSharePreview(excludingAssetIDs: [prior.id])
    #expect(preview.totalCount == 2)
    #expect(try await store.sharedSelections().map(\.id) == [prior.id])
    let changed = try await browser.confirmBulkSharePreview(preview, replacingSelection: true)
    #expect(changed == 2)
    #expect(try await store.privateCollectionNameRevisions()[collection] == nil)
    #expect(Set(try await store.sharedSelections().map(\.localIdentifier)) == ["b", "c"])
    let stale = try await browser.prepareBulkSharePreview(excludingAssetIDs: [prior.id])
    try await store.setShared(assetID: prior.id, shared: true)
    await #expect(throws: LocalLibraryError.sharePlanExpired) {
        try await browser.confirmBulkSharePreview(stale, replacingSelection: true)
    }
    #expect(try await store.sharedSelections().count == 3)
    try await store.setFavoriteTarget(assetID: prior.id, isFavorite: true)
    let pending = try await store.pendingSharedOperations()
    #expect(!pending.isEmpty)
    let blocked = try await browser.prepareBulkSharePreview(excludingAssetIDs: [prior.id])
    await #expect(throws: LocalLibraryError.migrationSyncPending) {
        try await browser.confirmBulkSharePreview(blocked, replacingSelection: true)
    }
    #expect(try await store.sharedSelections().count == 3)
    #expect(try await store.pendingSharedOperations().map(\.id) == pending.map(\.id))
}

@MainActor
@Test func browseByOrganizationFiltersBeforePagingAndRespectsVisibilityAndCorrections() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try LocalLibraryStore(url: root.appendingPathComponent("library.sqlite"))
    let source = SyntheticBrowsingSource()
    let browser = LocalLibraryBrowser(store: store, source: source, pageSize: 1)
    try await browser.refresh()
    try await browser.loadMore()
    try await browser.loadMore()
    let last = try #require(browser.assets.last)
    let tag = try #require(await store.createTag(name: "片头", acceptingOn: last.id))
    let album = try await store.createCollection(name: "剪辑素材")
    try await store.setMembership(assetID: last.id, collectionID: album, included: true)
    try await browser.refresh(matching: .tag(tag))
    #expect(browser.assets.map(\.localIdentifier) == ["c"] && !browser.hasMore)
    try await store.setDecision(assetID: last.id, tagID: tag, decision: .rejected)
    try await browser.refresh(matching: .tag(tag))
    #expect(browser.assets.isEmpty && !browser.hasMore)
    try await browser.refresh(matching: .collection(album))
    #expect(browser.assets.map(\.id) == [last.id])
    source.visible = ["a", "b"]
    try await browser.refresh(matching: .collection(album))
    #expect(browser.assets.isEmpty)
    try await browser.refresh()
    #expect(browser.assets.map(\.localIdentifier) == ["a"])
    #expect(try await store.sharedSelections().isEmpty)
}
