import AppKit
@preconcurrency import AVFoundation
@preconcurrency import AVKit
import CryptoKit
import Foundation
import ImageIO
import os
import OSLog
import SwiftUI
import UniformTypeIdentifiers

private let thumbnailRecoveryLogger = Logger(
    subsystem: "com.gwlee.ImageAll",
    category: "ThumbnailRecovery"
)

extension MediaKind {
    var displayName: String {
        switch self {
        case .image: "照片"
        case .video: "视频"
        }
    }

    var systemImage: String {
        switch self {
        case .image: "photo.on.rectangle"
        case .video: "play.rectangle"
        }
    }

    var countingNoun: String {
        switch self {
        case .image: "张照片"
        case .video: "个视频"
        }
    }
}

struct MediaKindWorkspaceTabs: View {
    let selection: MediaKind
    let accessibilityIdentifier: String
    let help: String
    let onSelect: (MediaKind) -> Void

    var body: some View {
        HStack(spacing: 4) {
            ForEach(MediaKind.allCases, id: \.self) { mediaKind in
                Button {
                    onSelect(mediaKind)
                } label: {
                    Label(mediaKind.displayName, systemImage: mediaKind.systemImage)
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(selection == mediaKind ? Color.accentColor : Color.secondary)
                .background {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(
                            selection == mediaKind
                                ? Color.accentColor.opacity(0.16)
                                : Color.clear
                        )
                }
                .accessibilityAddTraits(selection == mediaKind ? .isSelected : [])
            }
        }
        .padding(4)
        .background(.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
        .frame(maxWidth: 420)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("媒体类型")
        .accessibilityIdentifier(accessibilityIdentifier)
        .persistentHelp(help)
    }
}

private struct LibraryTagUndoRecord {
    let snapshot: TagMutationPriorStateSnapshot
    let appliedDecision: TagDecisionQueryState
}

private struct ReviewMutationUndoRecord {
    let snapshot: TagMutationPriorStateSnapshot
    let appliedDecision: TagDecisionQueryState
    let tagDisplayName: String
    let affectedCount: Int
    let tagID: UUID
    let mediaKind: MediaKind
    let sourceIDs: [UUID]?
    let queueBefore: [ReviewQueueItemProjection]
    let selection: Set<UUID>
    let selectedRow: ReviewQueueItemID?
    let wasPreviewing: Bool
}

private struct ContextualTagFeedMutationUndoRecord {
    let resolution: ContextualTagFeedResolutionUndo
    let tagDisplayName: String
    let affectedCount: Int
}

enum LibraryGridDensity: Int, CaseIterable, Sendable {
    case micro = 0
    case fine = 1
    case compact = 2
    case standard = 3
    case large = 4
    case extraLarge = 5
    case huge = 6
    case massive = 7
    case giant = 8

    static let `default`: Self = .standard

    var displayName: String {
        switch self {
        case .micro: "微缩"
        case .fine: "精细"
        case .compact: "紧凑"
        case .standard: "标准"
        case .large: "大图"
        case .extraLarge: "较大"
        case .huge: "很大"
        case .massive: "特大"
        case .giant: "巨大"
        }
    }

    var cellWidthRange: ClosedRange<CGFloat> {
        let bounds = Self.cellWidthBounds[rawValue]
        return bounds.lower ... bounds.upper
    }

    /// Preserves the existing compact / standard / large anchors and extends
    /// downward by 8/11 and upward by 15/11 per step.
    private static let cellWidthBounds: [(lower: CGFloat, upper: CGFloat)] = [
        (51, 84),
        (70, 116),
        (96, 160),
        (132, 220),
        (180, 300),
        (245, 409),
        (334, 558),
        (455, 761),
        (620, 1038),
    ]
}

@MainActor
final class LibraryVideoHoverPlayback: ObservableObject {
    let assetID: UUID
    let player: AVQueuePlayer
    @Published private(set) var isReady = false
    @Published private(set) var didFail = false

    private let looper: AVPlayerLooper
    private let resource: LibraryVideoPlaybackResource
    private let asset: AVAsset
    private var readinessTask: Task<Void, Never>?
    private var isStopped = false

    init(assetID: UUID, resource: LibraryVideoPlaybackResource) {
        self.assetID = assetID
        self.resource = resource
        let item = AVPlayerItem(url: resource.url)
        asset = item.asset
        let player = AVQueuePlayer()
        player.isMuted = true
        player.actionAtItemEnd = .none
        self.player = player
        looper = AVPlayerLooper(player: player, templateItem: item)
    }

    func play() {
        guard !isStopped else { return }
        readinessTask?.cancel()
        let asset = asset
        readinessTask = Task { @MainActor [weak self, asset] in
            do {
                let isPlayable = try await asset.load(.isPlayable)
                guard let self, !Task.isCancelled, !self.isStopped else { return }
                guard isPlayable else {
                    self.fail()
                    return
                }
                self.isReady = true
                self.player.play()
            } catch {
                guard let self, !Task.isCancelled, !self.isStopped else { return }
                self.fail()
            }
        }
    }

    func stop() {
        guard !isStopped else { return }
        isStopped = true
        readinessTask?.cancel()
        readinessTask = nil
        player.pause()
        looper.disableLooping()
        player.removeAllItems()
        resource.release()
    }

    private func fail() {
        didFail = true
        stop()
    }
}

enum LibraryThumbnailAspectMode: String, CaseIterable, Sendable {
    case square
    case original

    static let `default`: Self = .square

    var displayName: String {
        switch self {
        case .square: "正方形"
        case .original: "原比例"
        }
    }

    var systemImage: String {
        switch self {
        case .square: "square"
        case .original: "aspectratio"
        }
    }

    var toggled: Self {
        switch self {
        case .square: .original
        case .original: .square
        }
    }

    var imageContentMode: ContentMode {
        switch self {
        case .square: .fill
        case .original: .fit
        }
    }

    func frameAspectRatio(
        imageSize: CGSize? = nil,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil
    ) -> CGFloat {
        guard self == .original else { return 1 }
        if let imageSize,
           imageSize.width.isFinite,
           imageSize.height.isFinite,
           imageSize.width > 0,
           imageSize.height > 0
        {
            return imageSize.width / imageSize.height
        }
        if let pixelWidth,
           let pixelHeight,
           pixelWidth > 0,
           pixelHeight > 0
        {
            return CGFloat(pixelWidth) / CGFloat(pixelHeight)
        }
        return 1
    }
}

struct LibraryGridDensityPicker: View {
    @Binding var selection: LibraryGridDensity
    var help: String
    var displayMode: LibraryToolbarDisplayMode

    init(
        selection: Binding<LibraryGridDensity>,
        help: String = "调整媒体网格缩略图大小",
        displayMode: LibraryToolbarDisplayMode = .iconOnly
    ) {
        _selection = selection
        self.help = help
        self.displayMode = displayMode
    }

    var body: some View {
        Picker(selection: $selection) {
            ForEach(LibraryGridDensity.allCases, id: \.self) { density in
                Text(density.displayName).tag(density)
            }
        } label: {
            switch displayMode {
            case .iconOnly:
                Image(systemName: "square.grid.3x3")
            case .iconAndTitle:
                Label(selection.displayName, systemImage: "square.grid.3x3")
            }
        }
        .pickerStyle(.menu)
        .fixedSize()
        .accessibilityLabel("缩略图大小")
        .persistentHelp(help)
    }
}

struct LibraryThumbnailAspectModeButton: View {
    @Binding var selection: LibraryThumbnailAspectMode
    var displayMode: LibraryToolbarDisplayMode

    init(
        selection: Binding<LibraryThumbnailAspectMode>,
        displayMode: LibraryToolbarDisplayMode = .iconOnly
    ) {
        _selection = selection
        self.displayMode = displayMode
    }

    var body: some View {
        Button {
            selection = selection.toggled
        } label: {
            LibraryToolbarLabel(
                title: selection.displayName,
                systemImage: selection.systemImage,
                displayMode: displayMode
            )
        }
        .fixedSize()
        .accessibilityLabel("缩略图比例")
        .accessibilityValue(selection.displayName)
        .persistentHelp(
            selection == .square
                ? "当前缩略图为正方形。点击后，仅手动生成过原比例缓存的照片和视频会完整显示；其余项目保持正方形。"
                : "当前优先显示已手动缓存的原比例缩略图，未缓存项目仍为正方形。点击切回全部正方形。"
        )
    }
}

enum TrainingWorkspaceRefreshPresentation {
    case userInitiated
    case automatic
}

enum TrainingWorkspaceActivityScope: Equatable, Sendable {
    case allSources
    case selectedAssets(count: Int)
}

enum TrainingWorkspaceActivityPhase: Equatable, Sendable {
    case preparingSamples
    case preparingEmbeddings(completed: Int, total: Int)
    case trainingAndPublishing
}

struct TrainingWorkspaceActivity: Equatable, Sendable {
    let method: TrainingRunMethod
    let tagNames: [String]
    let scope: TrainingWorkspaceActivityScope
    let sampleCount: Int?
    let phase: TrainingWorkspaceActivityPhase
}

enum LibraryGridNavigationDirection: Equatable, Sendable {
    case left
    case right
    case up
    case down
}

enum LibraryGridPageDirection: Equatable, Sendable {
    case up
    case down
}

enum LibraryBrowsingDestination: Equatable, Sendable {
    case galleryOverview
    case worldMap
    case worldMapGallery(WorldMapGalleryScope)
    case all
    case favorites
    case untagged
    case reviewSuggestions
    case contextualTagFeed
    case trainingWorkspace
    case librarySlimming
    case source(UUID)
    case folder(AssetFolderScope)
}

enum LibraryAssetPathCopySurface: Equatable, Sendable {
    case gallery
    case librarySlimming
}

@MainActor
struct AppKitLibraryAssetPathClipboard: LibraryAssetPathClipboardWriting {
    func writeAbsolutePaths(_ paths: [String]) -> Bool {
        guard !paths.isEmpty,
              paths.allSatisfy({ NSString(string: $0).isAbsolutePath })
        else {
            return false
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.setString(paths.joined(separator: "\n"), forType: .string)
    }
}

struct LibraryFolderBreadcrumbItem: Identifiable, Equatable, Sendable {
    var id: String {
        "\(sourceID.uuidString.lowercased())|\(relativePath ?? "")"
    }

    let sourceID: UUID
    let relativePath: String?
    let title: String
}

struct LibrarySourceFolderBranchID: Hashable, Sendable {
    let sourceID: UUID
    let parentRelativePath: String?
}

enum LibrarySourceFolderChildrenState: Equatable, Sendable {
    case notLoaded
    case loading
    case loaded(LibrarySourceFolderPage, isLoadingMore: Bool)
    case failed
}

enum LibrarySlimmingWorkspaceTab: String, Equatable, Sendable {
    case clusters
    case recycleBin
}

struct LibrarySlimmingPreviewNavigationPresentation: Equatable, Sendable {
    let assetID: UUID
    let position: Int
    let totalCount: Int
    let canMovePrevious: Bool
    let canMoveNext: Bool
    let sourceName: String?
}

enum LibraryGridLayout {
    static let spacing: CGFloat = 8
    static let horizontalPadding: CGFloat = 12
    /// Keep a stable trailing gutter so column/cell math never depends on whether
    /// AppKit has currently materialized a legacy vertical scroller.
    static let verticalScrollerReservedWidth: CGFloat = 16

    static func layoutWidth(containerWidth: CGFloat) -> CGFloat {
        max(containerWidth - verticalScrollerReservedWidth, 0)
    }

    static func columnCount(
        containerWidth: CGFloat,
        density: LibraryGridDensity
    ) -> Int {
        let availableWidth = max(layoutWidth(containerWidth: containerWidth) - horizontalPadding * 2, 0)
        let minimumWidth = density.cellWidthRange.lowerBound
        return max(Int((availableWidth + spacing) / (minimumWidth + spacing)), 1)
    }

    static func cellWidth(
        containerWidth: CGFloat,
        density: LibraryGridDensity
    ) -> CGFloat {
        let columns = columnCount(containerWidth: containerWidth, density: density)
        let availableWidth = max(layoutWidth(containerWidth: containerWidth) - horizontalPadding * 2, 0)
        return max(
            (availableWidth - CGFloat(columns - 1) * spacing) / CGFloat(columns),
            1
        )
    }

    static func gridItems(
        containerWidth: CGFloat,
        density: LibraryGridDensity
    ) -> [GridItem] {
        let width = cellWidth(containerWidth: containerWidth, density: density)
        return Array(
            repeating: GridItem(.fixed(width), spacing: spacing),
            count: columnCount(containerWidth: containerWidth, density: density)
        )
    }

    static func pageItemCount(
        containerWidth: CGFloat,
        containerHeight: CGFloat,
        density: LibraryGridDensity
    ) -> Int {
        let columns = columnCount(containerWidth: containerWidth, density: density)
        let width = cellWidth(containerWidth: containerWidth, density: density)
        let rows = max(Int((max(containerHeight, 0) + spacing) / (width + spacing)), 1)
        return columns * rows
    }
}

enum LibraryGridPagingPolicy {
    static func shouldLoadMore<AssetIDs: RandomAccessCollection>(
        currentAssetID: UUID,
        orderedAssetIDs: AssetIDs,
        visibleItemCount: Int
    ) -> Bool where AssetIDs.Element == UUID {
        guard !orderedAssetIDs.isEmpty else { return false }
        let prefetchDistance = min(max(visibleItemCount, 1), orderedAssetIDs.count)
        return orderedAssetIDs.suffix(prefetchDistance).contains(currentAssetID)
    }
}

enum LibraryAssetDetailText {
    static func hoverText(_ item: AssetGridItemProjection) -> String {
        var lines = [
            item.fileName ?? "未命名照片",
            "来源：\(item.sourceDisplayName)",
        ]
        if let relativePath = item.relativePath {
            lines.append("位置：\(relativePath)")
        }
        if let width = item.width, let height = item.height {
            lines.append("尺寸：\(formattedInteger(width)) × \(formattedInteger(height))")
        }
        if let durationMs = item.durationMs {
            lines.append("时长：\(VideoDurationText.format(milliseconds: durationMs))")
        }
        lines.append("格式：\(item.mediaType)")
        if let createdAt = item.mediaCreatedAtMs {
            lines.append("媒体内嵌时间：\(formattedDate(milliseconds: createdAt))")
        }
        if let fileModifiedAt = item.fileModifiedAtMs {
            lines.append("文件修改时间：\(formattedDate(milliseconds: fileModifiedAt))")
        } else if let modifiedAt = item.mediaModifiedAtMs {
            lines.append("媒体修改时间：\(formattedDate(milliseconds: modifiedAt))")
        }
        lines.append("标签：已确认 \(item.acceptedTagCount) · 已拒绝 \(item.rejectedTagCount)")
        lines.append("状态：\(availabilityText(item.availability))")
        return lines.joined(separator: "\n")
    }

    static func reviewHoverText(_ item: ReviewQueueItemProjection) -> String {
        [
            item.fileName ?? "未命名照片",
            "建议来源：\(reviewOriginText(item.suggestionOrigin))",
            "标签：已确认 \(item.acceptedTagCount) · 已拒绝 \(item.rejectedTagCount)",
            "状态：\(availabilityText(item.availability))",
        ].joined(separator: "\n")
    }

    static func availabilityText(_ availability: AssetAvailability) -> String {
        switch availability {
        case .available: "可用"
        case .missing: "文件缺失"
        case .unreadable: "不可读取"
        case .unsupported: "格式不支持"
        case .recycled: "回收站"
        }
    }

    private static func formattedInteger(_ value: Int) -> String {
        NumberFormatter.localizedString(from: NSNumber(value: value), number: .decimal)
    }

    private static func formattedDate(milliseconds: Int64) -> String {
        Date(timeIntervalSince1970: TimeInterval(milliseconds) / 1_000)
            .formatted(date: .abbreviated, time: .shortened)
    }

    private static func reviewOriginText(_ origin: ReviewQueueSuggestionOrigin) -> String {
        switch origin {
        case .featurePrint: "正反对比"
        case .standardModel: "标准模型"
        case .personalModel: "样本匹配模型"
        case .personalAdamW: "学习识别"
        }
    }
}

enum LibraryTagSemanticGroup: Int, CaseIterable, Identifiable, Sendable {
    case people
    case placesAndScenes
    case activities
    case food
    case nature
    case documents
    case other

    var id: Int { rawValue }

    var displayName: String { seed.displayName }

    var seed: TagGroupSeed {
        switch self {
        case .people: .people
        case .placesAndScenes: .placesAndScenes
        case .activities: .activities
        case .food: .food
        case .nature: .nature
        case .documents: .documents
        case .other: .other
        }
    }

    static func group(_ tags: [TagListItem]) -> [LibraryTagSemanticSection] {
        let classified = Dictionary(grouping: tags) { TagGroupSeed.classify(displayName: $0.displayName) }
        return TagGroupSeed.allCases.map { seed in
            LibraryTagSemanticSection(
                group: LibraryTagSemanticGroup(rawValue: seed.rawValue) ?? .other,
                tags: (classified[seed] ?? []).sorted { lhs, rhs in
                    let comparison = lhs.displayName.localizedStandardCompare(rhs.displayName)
                    if comparison == .orderedSame {
                        return lhs.id.uuidString.lowercased() < rhs.id.uuidString.lowercased()
                    }
                    return comparison == .orderedAscending
                }
            )
        }
    }
}

struct LibraryTagSemanticSection: Identifiable, Equatable, Sendable {
    let group: LibraryTagSemanticGroup
    let tags: [TagListItem]

    var id: LibraryTagSemanticGroup { group }
}

struct LibraryTagGroupSection: Identifiable, Equatable, Sendable {
    let group: TagGroupListItem
    let tags: [TagListItem]

    var id: UUID { group.id }

    @MainActor
    static func build(
        groups: [TagGroupListItem],
        tags: [TagListItem],
        orderPreferences: LibraryTagOrderPreferences? = nil
    ) -> [LibraryTagGroupSection] {
        let classified = Dictionary(grouping: tags, by: \.groupID)
        return groups.map { group in
            let groupTags = classified[group.id] ?? []
            let orderedTags: [TagListItem]
            if let orderPreferences {
                orderedTags = orderPreferences.ordered(groupTags, in: group.id)
            } else {
                orderedTags = groupTags.sorted(by: Self.alphabetical)
            }
            return LibraryTagGroupSection(group: group, tags: orderedTags)
        }
    }

    private static func alphabetical(_ lhs: TagListItem, _ rhs: TagListItem) -> Bool {
        let comparison = lhs.displayName.localizedStandardCompare(rhs.displayName)
        if comparison == .orderedSame {
            return lhs.id.uuidString.lowercased() < rhs.id.uuidString.lowercased()
        }
        return comparison == .orderedAscending
    }
}

enum ContextualTagFeedTagScope: Equatable, Sendable {
    case recommended
    case selected(Set<UUID>)

    var tagIDs: Set<UUID>? {
        switch self {
        case .recommended: nil
        case let .selected(tagIDs): tagIDs
        }
    }

    func normalized(activeTagIDs: Set<UUID>) -> Self {
        guard case let .selected(tagIDs) = self else { return self }
        let remaining = tagIDs.intersection(activeTagIDs)
        return remaining.isEmpty ? .recommended : .selected(remaining)
    }

    func excluding(_ excludedTagIDs: Set<UUID>) -> Self {
        guard case let .selected(tagIDs) = self else { return self }
        let remaining = tagIDs.subtracting(excludedTagIDs)
        return remaining.isEmpty ? .recommended : .selected(remaining)
    }
}

@MainActor
final class ContextualTagFeedScopePreferences {
    private static let defaultKeyPrefix = "library.contextual-tag-feed.scope.v1"
    private let defaults: UserDefaults
    private let modeKey: String
    private let tagIDsKey: String
    private let excludedTagIDsKey: String

    init(
        defaults: UserDefaults = .standard,
        keyPrefix: String = defaultKeyPrefix
    ) {
        self.defaults = defaults
        modeKey = "\(keyPrefix).mode"
        tagIDsKey = "\(keyPrefix).tag-ids"
        excludedTagIDsKey = "\(keyPrefix).excluded-tag-ids"
    }

    func load() -> ContextualTagFeedTagScope {
        guard defaults.string(forKey: modeKey) == "selected" else { return .recommended }
        let tagIDs = Set((defaults.stringArray(forKey: tagIDsKey) ?? []).compactMap(UUID.init))
        return tagIDs.isEmpty ? .recommended : .selected(tagIDs)
    }

    func save(_ scope: ContextualTagFeedTagScope) {
        switch scope {
        case .recommended:
            defaults.set("recommended", forKey: modeKey)
            defaults.removeObject(forKey: tagIDsKey)
        case let .selected(tagIDs):
            guard !tagIDs.isEmpty else {
                save(.recommended)
                return
            }
            defaults.set("selected", forKey: modeKey)
            defaults.set(
                tagIDs.map { $0.uuidString.lowercased() }.sorted(),
                forKey: tagIDsKey
            )
        }
    }

    func loadExcludedTagIDs() -> Set<UUID> {
        Set((defaults.stringArray(forKey: excludedTagIDsKey) ?? []).compactMap(UUID.init))
    }

    func saveExcludedTagIDs(_ tagIDs: Set<UUID>) {
        guard !tagIDs.isEmpty else {
            defaults.removeObject(forKey: excludedTagIDsKey)
            return
        }
        defaults.set(
            tagIDs.map { $0.uuidString.lowercased() }.sorted(),
            forKey: excludedTagIDsKey
        )
    }
}

@MainActor
final class LibraryTagGroupCollapsePreferences {
    private static let defaultKey = "library.sidebar.tag-group-collapse.v1"
    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults = .standard, key: String = defaultKey) {
        self.defaults = defaults
        self.key = key
    }

    func isCollapsed(_ groupID: UUID) -> Bool {
        collapsedIDs().contains(groupID.uuidString.lowercased())
    }

    func setCollapsed(_ groupID: UUID, collapsed: Bool) {
        var ids = collapsedIDs()
        let token = groupID.uuidString.lowercased()
        if collapsed {
            ids.insert(token)
        } else {
            ids.remove(token)
        }
        defaults.set(Array(ids).sorted(), forKey: key)
    }

    func toggle(_ groupID: UUID) {
        setCollapsed(groupID, collapsed: !isCollapsed(groupID))
    }

    private func collapsedIDs() -> Set<String> {
        Set(defaults.stringArray(forKey: key) ?? [])
    }
}

@MainActor
final class ContextualTagFeedScopeGroupExpansionPreferences {
    private static let defaultKey = "library.contextual-tag-feed.scope-group-expansion.v1"
    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults = .standard, key: String = defaultKey) {
        self.defaults = defaults
        self.key = key
    }

    func isExpanded(_ groupID: UUID) -> Bool {
        expandedIDs().contains(groupID.uuidString.lowercased())
    }

    func toggle(_ groupID: UUID) {
        var ids = expandedIDs()
        let token = groupID.uuidString.lowercased()
        if ids.contains(token) {
            ids.remove(token)
        } else {
            ids.insert(token)
        }
        defaults.set(Array(ids).sorted(), forKey: key)
    }

    private func expandedIDs() -> Set<String> {
        Set(defaults.stringArray(forKey: key) ?? [])
    }
}

@MainActor
final class LibrarySourceOrderPreferences {
    private static let defaultKey = "library.sidebar.source-order.v1"
    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults = .standard, key: String = defaultKey) {
        self.defaults = defaults
        self.key = key
    }

    func ordered(_ sources: [LibrarySourceSummary]) -> [LibrarySourceSummary] {
        let byID = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
        let savedIDs = loadIDs()
        let orderedKnown = savedIDs.compactMap { byID[$0] }
        let savedSet = Set(savedIDs)
        let appended = sources.filter { !savedSet.contains($0.id) }
        return orderedKnown + appended
    }

    func move(
        sourceID: UUID,
        before targetID: UUID?,
        in sources: [LibrarySourceSummary]
    ) {
        var ids = ordered(sources).map(\.id)
        guard let sourceIndex = ids.firstIndex(of: sourceID) else { return }
        ids.remove(at: sourceIndex)
        if let targetID, let targetIndex = ids.firstIndex(of: targetID) {
            ids.insert(sourceID, at: targetIndex)
        } else {
            ids.append(sourceID)
        }
        defaults.set(ids.map(\.uuidString), forKey: key)
    }

    func move(
        fromOffsets sourceOffsets: IndexSet,
        toOffset destination: Int,
        in sources: [LibrarySourceSummary]
    ) {
        var ids = ordered(sources).map(\.id)
        let validOffsets = sourceOffsets.filter { ids.indices.contains($0) }.sorted()
        guard !validOffsets.isEmpty else { return }
        let movedIDs = validOffsets.map { ids[$0] }
        for offset in validOffsets.reversed() {
            ids.remove(at: offset)
        }
        let removedBeforeDestination = validOffsets.filter { $0 < destination }.count
        let insertionIndex = min(
            max(destination - removedBeforeDestination, 0),
            ids.endIndex
        )
        ids.insert(contentsOf: movedIDs, at: insertionIndex)
        defaults.set(ids.map(\.uuidString), forKey: key)
    }

    func remove(_ sourceID: UUID) {
        var ids = loadIDs()
        ids.removeAll { $0 == sourceID }
        defaults.set(ids.map(\.uuidString), forKey: key)
    }

    private func loadIDs() -> [UUID] {
        (defaults.stringArray(forKey: key) ?? []).compactMap(UUID.init(uuidString:))
    }
}

@MainActor
final class LibraryTagOrderPreferences {
    private static let defaultKey = "library.sidebar.tag-order.v1"
    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults = .standard, key: String = defaultKey) {
        self.defaults = defaults
        self.key = key
    }

    func ordered(_ tags: [TagListItem], in groupID: UUID) -> [TagListItem] {
        let byID = Dictionary(uniqueKeysWithValues: tags.map { ($0.id, $0) })
        let savedIDs = loadIDs(for: groupID)
        let orderedKnown = savedIDs.compactMap { byID[$0] }
        let savedSet = Set(savedIDs)
        let appended = tags
            .filter { !savedSet.contains($0.id) }
            .sorted(by: Self.alphabetical)
        return orderedKnown + appended
    }

    func move(
        fromOffsets sourceOffsets: IndexSet,
        toOffset destination: Int,
        tags: [TagListItem],
        in groupID: UUID
    ) {
        var ids = ordered(tags, in: groupID).map(\.id)
        let validOffsets = sourceOffsets.filter { ids.indices.contains($0) }.sorted()
        guard !validOffsets.isEmpty else { return }
        let movedIDs = validOffsets.map { ids[$0] }
        for offset in validOffsets.reversed() {
            ids.remove(at: offset)
        }
        let removedBeforeDestination = validOffsets.filter { $0 < destination }.count
        let insertionIndex = min(
            max(destination - removedBeforeDestination, 0),
            ids.endIndex
        )
        ids.insert(contentsOf: movedIDs, at: insertionIndex)
        saveIDs(ids, for: groupID)
    }

    func remove(_ tagID: UUID, from groupID: UUID) {
        var storage = loadStorage()
        let groupToken = groupID.uuidString.lowercased()
        let tagToken = tagID.uuidString.lowercased()
        guard var ids = storage[groupToken] else { return }
        ids.removeAll { $0 == tagToken }
        storage[groupToken] = ids
        saveStorage(storage)
    }

    func append(_ tagID: UUID, to groupID: UUID, tags: [TagListItem]) {
        var ids = ordered(tags, in: groupID).map(\.id)
        ids.removeAll { $0 == tagID }
        ids.append(tagID)
        saveIDs(ids, for: groupID)
    }

    private static func alphabetical(_ lhs: TagListItem, _ rhs: TagListItem) -> Bool {
        let comparison = lhs.displayName.localizedStandardCompare(rhs.displayName)
        if comparison == .orderedSame {
            return lhs.id.uuidString.lowercased() < rhs.id.uuidString.lowercased()
        }
        return comparison == .orderedAscending
    }

    private func loadIDs(for groupID: UUID) -> [UUID] {
        let token = groupID.uuidString.lowercased()
        return (loadStorage()[token] ?? []).compactMap(UUID.init(uuidString:))
    }

    private func saveIDs(_ ids: [UUID], for groupID: UUID) {
        var storage = loadStorage()
        storage[groupID.uuidString.lowercased()] = ids.map(\.uuidString)
        saveStorage(storage)
    }

    private func loadStorage() -> [String: [String]] {
        defaults.dictionary(forKey: key) as? [String: [String]] ?? [:]
    }

    private func saveStorage(_ storage: [String: [String]]) {
        defaults.set(storage, forKey: key)
    }
}

struct LibrarySourceReorderMove: Equatable, Sendable {
    let sourceOffset: Int
    let destinationOffset: Int
}

enum LibrarySourceReorderLayout {
    static func destinationOffset(pointerY: CGFloat, rowFrames: [CGRect]) -> Int {
        let framesTopToBottom = rowFrames.sorted { $0.minY < $1.minY }
        return framesTopToBottom.firstIndex { pointerY < $0.midY } ?? framesTopToBottom.count
    }

    static func moveRequest(
        sourceID: UUID,
        localPointerY: CGFloat,
        sourceIDs: [UUID],
        rowFrames: [CGRect]
    ) -> LibrarySourceReorderMove? {
        guard rowFrames.count == sourceIDs.count,
              let sourceOffset = sourceIDs.firstIndex(of: sourceID)
        else { return nil }
        let framesTopToBottom = rowFrames.sorted { $0.minY < $1.minY }
        let pointerY = framesTopToBottom[sourceOffset].minY + localPointerY
        let destinationOffset = destinationOffset(
            pointerY: pointerY,
            rowFrames: framesTopToBottom
        )
        guard destinationOffset != sourceOffset,
              destinationOffset != sourceOffset + 1
        else { return nil }
        return LibrarySourceReorderMove(
            sourceOffset: sourceOffset,
            destinationOffset: destinationOffset
        )
    }
}

enum LibraryTagReorderLayout {
    static let rowThreshold: CGFloat = 8

    static func readingOrder(tagIDs: [UUID], frames: [UUID: CGRect]) -> [UUID] {
        tagIDs
            .compactMap { id -> (UUID, CGRect)? in
                guard let frame = frames[id] else { return nil }
                return (id, frame)
            }
            .sorted { lhs, rhs in
                if abs(lhs.1.midY - rhs.1.midY) > rowThreshold {
                    return lhs.1.midY < rhs.1.midY
                }
                return lhs.1.midX < rhs.1.midX
            }
            .map(\.0)
    }

    static func destinationOffset(
        pointer: CGPoint,
        tagIDs: [UUID],
        frames: [UUID: CGRect]
    ) -> Int {
        let ordered = readingOrder(tagIDs: tagIDs, frames: frames)
        guard !ordered.isEmpty else { return 0 }

        var bestArrayIndex = tagIDs.count
        var bestDistance = CGFloat.greatestFiniteMagnitude

        for insertionIndex in 0...ordered.count {
            let anchor = insertionAnchor(
                at: insertionIndex,
                ordered: ordered,
                frames: frames
            )
            let distance = hypot(pointer.x - anchor.x, pointer.y - anchor.y)
            if distance < bestDistance {
                bestDistance = distance
                bestArrayIndex = insertionArrayIndex(
                    at: insertionIndex,
                    ordered: ordered,
                    tagIDs: tagIDs
                )
            }
        }
        return bestArrayIndex
    }

    static func moveRequest(
        tagID: UUID,
        pointer: CGPoint,
        tagIDs: [UUID],
        frames: [UUID: CGRect]
    ) -> LibrarySourceReorderMove? {
        guard let sourceOffset = tagIDs.firstIndex(of: tagID) else { return nil }
        let destinationOffset = destinationOffset(
            pointer: pointer,
            tagIDs: tagIDs,
            frames: frames
        )
        guard destinationOffset != sourceOffset,
              destinationOffset != sourceOffset + 1
        else { return nil }
        return LibrarySourceReorderMove(
            sourceOffset: sourceOffset,
            destinationOffset: destinationOffset
        )
    }

    static func targetGroupID(
        pointer: CGPoint,
        groupFrames: [UUID: CGRect]
    ) -> UUID? {
        groupFrames.first { _, frame in frame.contains(pointer) }?.key
    }

    private static func insertionArrayIndex(
        at insertionIndex: Int,
        ordered: [UUID],
        tagIDs: [UUID]
    ) -> Int {
        if insertionIndex >= ordered.count {
            return tagIDs.count
        }
        let id = ordered[insertionIndex]
        return tagIDs.firstIndex(of: id) ?? tagIDs.count
    }

    private static func insertionAnchor(
        at insertionIndex: Int,
        ordered: [UUID],
        frames: [UUID: CGRect]
    ) -> CGPoint {
        if insertionIndex == 0,
           let firstID = ordered.first,
           let frame = frames[firstID]
        {
            return CGPoint(x: frame.minX - 3, y: frame.midY)
        }
        if insertionIndex >= ordered.count,
           let lastID = ordered.last,
           let frame = frames[lastID]
        {
            return CGPoint(x: frame.maxX + 3, y: frame.midY)
        }
        let beforeID = ordered[insertionIndex - 1]
        let afterID = ordered[insertionIndex]
        guard let before = frames[beforeID], let after = frames[afterID] else {
            return .zero
        }
        if abs(before.midY - after.midY) <= rowThreshold {
            return CGPoint(
                x: (before.maxX + after.minX) / 2,
                y: (before.midY + after.midY) / 2
            )
        }
        return CGPoint(x: after.minX - 3, y: after.midY)
    }
}

struct LibraryWorkspaceLayoutState: Equatable {
    static let inspectorCollapseWidth: CGFloat = 840

    private(set) var isSidebarPresented = true
    private(set) var isInspectorPresented = true
    private var hasAppliedNarrowInspectorCollapse = false
    private var inspectorPresentationBeforeReview: Bool?

    mutating func updateWindowWidth(_ width: CGFloat) {
        if width >= Self.inspectorCollapseWidth {
            hasAppliedNarrowInspectorCollapse = false
        } else if !hasAppliedNarrowInspectorCollapse {
            isInspectorPresented = false
            hasAppliedNarrowInspectorCollapse = true
        }
    }

    mutating func toggleSidebar() {
        setSidebarPresented(!isSidebarPresented)
    }

    mutating func toggleInspector() {
        setInspectorPresented(!isInspectorPresented)
    }

    mutating func setSidebarPresented(_ isPresented: Bool) {
        isSidebarPresented = isPresented
    }

    mutating func setInspectorPresented(_ isPresented: Bool) {
        isInspectorPresented = isPresented
    }

    mutating func prepareForLibrarySlimming() {
        isInspectorPresented = false
    }

    mutating func prepareForContextualTagFeed() {
        isInspectorPresented = true
    }

    mutating func prepareForReviewOverview() {
        rememberInspectorPresentationBeforeReviewIfNeeded()
        isInspectorPresented = false
    }

    mutating func prepareForReviewQueue() {
        rememberInspectorPresentationBeforeReviewIfNeeded()
        isInspectorPresented = true
    }

    mutating func finishReviewWorkspace() {
        guard let inspectorPresentationBeforeReview else { return }
        isInspectorPresented = inspectorPresentationBeforeReview
        self.inspectorPresentationBeforeReview = nil
    }

    private mutating func rememberInspectorPresentationBeforeReviewIfNeeded() {
        if inspectorPresentationBeforeReview == nil {
            inspectorPresentationBeforeReview = isInspectorPresented
        }
    }
}

enum LibraryWorkspaceCommand: Hashable {
    case showAllPhotos
    case showReviewSuggestions
    case showActivity
    case toggleSidebar
    case toggleInspector
    case showSource(UUID)
    case showTag(UUID)
    case acceptTag(UUID)
    case rejectTag(UUID)
    case clearTagDecision(UUID)
    case createTag
    case connectFolder
    case rescanCurrentSource
    case toggleSinglePhoto
    case showKeyboardShortcuts
}

struct LibraryWorkspaceCommandItem: Identifiable, Equatable {
    let command: LibraryWorkspaceCommand
    let title: String
    let systemImage: String
    let isEnabled: Bool

    var id: LibraryWorkspaceCommand { command }
}

/// Optional bounded test seam for thumbnail loads. Production runs without an
/// app-level ceiling and lets Swift plus the image frameworks schedule work.
actor LibraryThumbnailLoadGate {
    private var available: Int
    private var waiters: [Waiter] = []

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    init(limit: Int) {
        precondition(limit > 0)
        available = limit
    }

    func withPermit<T: Sendable>(
        _ operation: @Sendable () async throws -> T
    ) async throws -> T {
        try await acquire()
        defer { release() }
        return try await operation()
    }

    private func acquire() async throws {
        // Check before taking a slot. After a waiter is resumed it already owns
        // the permit; throwing here would leak it because withPermit has not
        // installed its defer-release yet.
        try Task.checkCancellation()
        if available > 0 {
            available -= 1
            return
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                waiters.append(Waiter(id: waiterID, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func release() {
        if let waiter = waiters.first {
            waiters.removeFirst()
            waiter.continuation.resume()
        } else {
            available += 1
        }
    }
}

private struct LibraryThumbnailLoadScheduler: Sendable {
    private let gate: LibraryThumbnailLoadGate?

    init(limit: Int?) {
        gate = limit.map { LibraryThumbnailLoadGate(limit: $0) }
    }

    func withPermit<T: Sendable>(
        _ operation: @Sendable () async throws -> T
    ) async throws -> T {
        if let gate {
            return try await gate.withPermit(operation)
        }
        return try await operation()
    }
}

/// Coalesces identical visible-cell requests before any optional test gate.
/// The epoch keeps source deletion/invalidation isolated from older work
/// without retaining a stale result cache.
private actor LibraryThumbnailLoadInFlightCoordinator {
    private struct Key: Hashable, Sendable {
        let assetID: UUID
        let contentRevision: Int?
        let epoch: Int
    }

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<LibraryImagePayload, Error>
    }

    private struct Entry {
        let id: UUID
        var task: Task<Void, Never>?
        var waiters: [Waiter]
    }

    private var entries: [Key: Entry] = [:]

    func loadSquare(
        assetID: UUID,
        contentRevision: Int?,
        epoch: Int,
        service: any LibraryWorkspacePort,
        scheduler: LibraryThumbnailLoadScheduler
    ) async throws -> LibraryImagePayload {
        try await run(assetID: assetID, contentRevision: contentRevision, epoch: epoch) {
            try await scheduler.withPermit {
                try Task.checkCancellation()
                return try await service.loadThumbnailPayload(assetID: assetID, contentRevision: contentRevision)
            }
        }
    }

    private func run(
        assetID: UUID,
        contentRevision: Int?,
        epoch: Int,
        operation: @Sendable @escaping () async throws -> LibraryImagePayload
    ) async throws -> LibraryImagePayload {
        let key = Key(assetID: assetID, contentRevision: contentRevision, epoch: epoch)
        try Task.checkCancellation()
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                register(
                    waiter: Waiter(id: waiterID, continuation: continuation),
                    key: key,
                    operation: operation
                )
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID, key: key) }
        }
    }

    private func register(
        waiter: Waiter,
        key: Key,
        operation: @Sendable @escaping () async throws -> LibraryImagePayload
    ) {
        if entries[key] != nil {
            entries[key]?.waiters.append(waiter)
            return
        }
        let entryID = UUID()
        entries[key] = Entry(id: entryID, task: nil, waiters: [waiter])
        let task = Task { [self] in
            do {
                finish(key: key, entryID: entryID, result: .success(try await operation()))
            } catch {
                finish(key: key, entryID: entryID, result: .failure(error))
            }
        }
        entries[key]?.task = task
    }

    private func cancelWaiter(id: UUID, key: Key) {
        guard var entry = entries[key],
              let index = entry.waiters.firstIndex(where: { $0.id == id })
        else { return }
        let waiter = entry.waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
        if entry.waiters.isEmpty {
            entries.removeValue(forKey: key)
            entry.task?.cancel()
        } else {
            entries[key] = entry
        }
    }

    private func finish(key: Key, entryID: UUID, result: Result<LibraryImagePayload, Error>) {
        guard entries[key]?.id == entryID,
              let entry = entries.removeValue(forKey: key)
        else { return }
        for waiter in entry.waiters {
            waiter.continuation.resume(with: result)
        }
    }
}

/// Thumbnail bytes with a true least-recently-used eviction order.
/// Generation-stamped records keep both reads and writes O(1) in the common
/// path while avoiding `removeAll` and `removeFirst` work during scrolling.
struct LibraryThumbnailMemoryCache: Sendable {
    private struct Entry {
        let payload: LibraryImagePayload
        let version: Int
    }

    private struct OrderRecord {
        let assetID: UUID
        let generation: UInt64
    }

    private let capacity: Int
    private let byteCapacity: Int
    private(set) var totalBytes = 0
    private var entries: [UUID: Entry] = [:]
    private var latestGenerationByAssetID: [UUID: UInt64] = [:]
    private var order: [OrderRecord] = []
    private var orderHead = 0
    private var nextGeneration: UInt64 = 0

    init(capacity: Int, byteCapacity: Int = 64 * 1_024 * 1_024) {
        precondition(capacity > 0 && byteCapacity > 0)
        self.capacity = capacity
        self.byteCapacity = byteCapacity
        entries.reserveCapacity(capacity)
        latestGenerationByAssetID.reserveCapacity(capacity)
        order.reserveCapacity(capacity)
    }

    var count: Int { entries.count }

    mutating func data(for assetID: UUID, contentRevision: Int? = nil) -> Data? {
        payload(for: assetID, contentRevision: contentRevision)?.data
    }

    mutating func payload(for assetID: UUID, contentRevision: Int?) -> LibraryImagePayload? {
        guard let entry = entries[assetID],
              contentRevision == nil || entry.payload.contentRevision == contentRevision
        else { return nil }
        recordAccess(for: assetID)
        compactOrderIfNeeded()
        return entry.payload
    }

    func version(for assetID: UUID) -> Int {
        entries[assetID]?.version ?? 0
    }

    func containsNewerRevision(assetID: UUID, than contentRevision: Int?) -> Bool {
        guard let cachedRevision = entries[assetID]?.payload.contentRevision else { return false }
        return contentRevision.map { cachedRevision > $0 } ?? true
    }

    @discardableResult
    mutating func store(_ data: Data, for assetID: UUID, contentRevision: Int? = nil) -> Bool {
        guard !data.isEmpty, !containsNewerRevision(assetID: assetID, than: contentRevision) else { return false }
        let previous = entries[assetID]
        if let previous,
           previous.payload.contentRevision == contentRevision,
           previous.payload.data == data
        {
            return false
        }

        // Oversized values remain usable by the caller, but must not retain an
        // obsolete cached version or evict every other thumbnail.
        guard data.count <= byteCapacity else {
            let removed = removeValue(for: assetID)
            compactOrderIfNeeded()
            return removed
        }
        totalBytes -= previous?.payload.data.count ?? 0
        totalBytes += data.count
        nextGeneration &+= 1
        entries[assetID] = Entry(
            payload: LibraryImagePayload(data: data, contentRevision: contentRevision),
            version: (previous?.version ?? 0) &+ 1
        )
        latestGenerationByAssetID[assetID] = nextGeneration
        order.append(OrderRecord(assetID: assetID, generation: nextGeneration))

        evictIfNeeded()
        compactOrderIfNeeded()
        return true
    }

    mutating func removeAll() {
        totalBytes = 0
        entries.removeAll(keepingCapacity: true)
        latestGenerationByAssetID.removeAll(keepingCapacity: true)
        order.removeAll(keepingCapacity: true)
        orderHead = 0
    }

    private mutating func recordAccess(for assetID: UUID) {
        nextGeneration &+= 1
        latestGenerationByAssetID[assetID] = nextGeneration
        order.append(OrderRecord(assetID: assetID, generation: nextGeneration))
    }

    private mutating func evictIfNeeded() {
        while entries.count > capacity || totalBytes > byteCapacity, orderHead < order.count {
            let candidate = order[orderHead]
            orderHead += 1
            guard latestGenerationByAssetID[candidate.assetID] == candidate.generation else {
                continue
            }
            removeValue(for: candidate.assetID)
        }
    }

    @discardableResult
    private mutating func removeValue(for assetID: UUID) -> Bool {
        let removed = entries.removeValue(forKey: assetID)
        totalBytes -= removed?.payload.data.count ?? 0
        latestGenerationByAssetID.removeValue(forKey: assetID)
        return removed != nil
    }

    private mutating func compactOrderIfNeeded() {
        let liveCount = max(entries.count, 1)
        let maximumRecords = max(capacity * 2, liveCount * 4)
        guard orderHead > capacity || order.count > maximumRecords else { return }
        order = order[orderHead...].filter { record in
            latestGenerationByAssetID[record.assetID] == record.generation
        }
        orderHead = 0
    }
}

private struct LibraryThumbnailLoadState: Sendable {
    var epoch = 0
    var cache = LibraryThumbnailMemoryCache(capacity: 3_000)
}

private enum LibraryPreferredThumbnailPayload: Sendable {
    case original(LibraryImagePayload)
    case square(LibraryImagePayload)
    case cachedSquare(LibraryImagePayload)
}

@MainActor
final class LibraryDecodedThumbnailCache {
    private let cache: NSCache<NSString, NSImage>
    let totalCostLimit: Int

    init(
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
        cache: NSCache<NSString, NSImage> = NSCache()
    ) {
        self.cache = cache
        let proportionalBudget = physicalMemoryBytes / 128
        totalCostLimit = proportionalBudget > UInt64(Int.max)
            ? Int.max
            : Int(proportionalBudget)
        cache.totalCostLimit = totalCostLimit
    }

    func image(
        assetID: UUID,
        contentRevision: Int?,
        cacheVersion: Int,
        aspectMode: LibraryThumbnailAspectMode,
        originalAspectGeneration: Int
    ) -> NSImage? {
        cache.object(
            forKey: key(
                assetID: assetID,
                contentRevision: contentRevision,
                cacheVersion: cacheVersion,
                aspectMode: aspectMode,
                originalAspectGeneration: originalAspectGeneration
            )
        )
    }

    func store(
        _ image: NSImage,
        assetID: UUID,
        contentRevision: Int?,
        cacheVersion: Int,
        aspectMode: LibraryThumbnailAspectMode,
        originalAspectGeneration: Int
    ) {
        let width = max(Int(image.size.width.rounded(.up)), 1)
        let height = max(Int(image.size.height.rounded(.up)), 1)
        let (pixelCount, pixelOverflow) = width.multipliedReportingOverflow(by: height)
        let (byteCount, byteOverflow) = pixelCount.multipliedReportingOverflow(by: 4)
        let cost = pixelOverflow || byteOverflow ? Int.max : byteCount
        cache.setObject(
            image,
            forKey: key(
                assetID: assetID,
                contentRevision: contentRevision,
                cacheVersion: cacheVersion,
                aspectMode: aspectMode,
                originalAspectGeneration: originalAspectGeneration
            ),
            cost: cost
        )
    }

    func removeAll() {
        cache.removeAllObjects()
    }

    private func key(
        assetID: UUID,
        contentRevision: Int?,
        cacheVersion: Int,
        aspectMode: LibraryThumbnailAspectMode,
        originalAspectGeneration: Int
    ) -> NSString {
        let revision = contentRevision.map(String.init) ?? ""
        let rawKey = "\(assetID.uuidString.lowercased())|\(revision)|\(cacheVersion)"
            + "|\(aspectMode.rawValue)|\(originalAspectGeneration)"
        return rawKey as NSString
    }
}

enum AssetThumbnailLoadResult: Equatable, Sendable {
    case loaded(Data)
    case cloudOnly
    /// Definitive failure for the current catalog facts (authorization, missing asset, etc.).
    case unavailable
    /// Task or waiter was cancelled; caller must not settle the cell as permanently blank.
    case cancelled
    /// Transient decode/I/O/PhotoKit failure that should be retried while the cell stays visible.
    case failed
}

struct LibrarySlimmingIdenticalCleanupExecutionProgress: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case validatingPlan
        case recyclingAssets
        case requestingAuthorization
        case refreshingState
        case verifyingResult
    }

    let phase: Phase
    let completedAssetCount: Int
    let totalAssetCount: Int
}

@MainActor
final class LibraryWorkspaceModel: ObservableObject {
    @Published private(set) var phase: LibraryWorkspacePhase = .loading
    @Published private(set) var isRecoveringThumbnails = false
    @Published private(set) var thumbnailRecoveryGeneration = 0
    @Published private(set) var sources: [LibrarySourceSummary] = []
    @Published private(set) var sourceFolderBranches: [
        LibrarySourceFolderBranchID: LibrarySourceFolderChildrenState
    ] = [:]
    @Published private(set) var sourceFolderSearchStates: [
        UUID: LibrarySourceFolderChildrenState
    ] = [:]
    private var sourceFolderCacheRevision = 0
    private var sourceFolderSearchRequestIDs: [UUID: UUID] = [:]
    @Published private(set) var selectedFolderScope: AssetFolderScope?
    @Published private(set) var folderNavigationRevision = 0
    @Published private(set) var items: [AssetGridItemProjection] = []
    @Published private(set) var selectedAssetIDs: Set<UUID> = []
    @Published private(set) var isSinglePhotoPresented = false
    private var inspectorSelection: Set<UUID> = []
    private var inspectorRequestID = UUID()
    @Published private(set) var inspectorDetail: AssetInspectorDetail?
    @Published private(set) var inspectorTags: [LibraryInspectorTagPresentation] = []
    @Published private(set) var tags: [TagListItem] = []
    @Published private(set) var tagGroups: [TagGroupListItem] = []
    @Published private(set) var tagGroupCollapseRevision = 0
    @Published private(set) var searchText = ""
    @Published private(set) var selectedTagFilterIDs: Set<UUID> = []
    @Published private(set) var excludedTagFilterIDs: Set<UUID> = []
    @Published private(set) var tagMatchMode: TagMatchMode = .all
    @Published private(set) var tagPresence: TagPresenceFilter = .any
    @Published private(set) var selectedAvailabilities: [AssetAvailability] = []
    @Published private(set) var selectedMediaKind: MediaKind = .image {
        didSet {
            guard oldValue != selectedMediaKind else { return }
            videoDurationFilter = .any
            videoOrientationFilter = .any
            if selectedMediaKind == .image && (sort == .durationShortest || sort == .durationLongest) {
                sort = .fileNameAscending
            }
        }
    }
    @Published private(set) var selectedMediaTypes: [String] = []
    @Published private(set) var videoDurationFilter: VideoDurationFilter = .any
    @Published private(set) var videoOrientationFilter: VideoOrientationFilter = .any
    @Published private(set) var worldMapGalleryScope: WorldMapGalleryScope?
    @Published private(set) var sort: AssetPageSort = .fileNameAscending
    @Published private(set) var gridDensity: LibraryGridDensity = .default
    @Published private(set) var thumbnailAspectMode: LibraryThumbnailAspectMode = .default
    @Published private(set) var notice: LibraryWorkspaceNotice? {
        didSet {
            if oldValue != notice {
                noticeRevision &+= 1
            }
        }
    }
    private var noticeRevision: UInt64 = 0
    @Published private(set) var pendingSuggestionTotal = 0
    @Published private(set) var contextualTagFeedPendingCount = 0
    @Published private(set) var contextualTagFeedTagScope: ContextualTagFeedTagScope
    @Published private(set) var excludedContextualTagFeedTagIDs: Set<UUID>
    @Published private(set) var contextualTagFeedScopeGroupExpansionRevision = 0
    @Published private(set) var currentContextualTagFeed: ContextualTagFeedGroup?
    @Published private(set) var selectedContextualTagFeedAssetIDs: Set<UUID> = []
    @Published private(set) var contextualTagFeedInspectorTags: [LibraryInspectorTagPresentation] = []
    @Published private(set) var contextualTagFeedAnchorTargetDecision: LibraryInspectorTagDecisionState = .unknown
    @Published private(set) var isLoadingContextualTagFeed = false
    @Published private(set) var contextualTagFeedStatusMessage: String?
    private(set) var isCatalogScanning = false
    @Published private(set) var isCatalogScanProgressVisible = false
    @Published private(set) var catalogReconcileProgress: CatalogReconcileProgress?
    @Published private(set) var assetGridRevision = 0
    @Published private(set) var suggestionOverviews: [SuggestionTagOverview] = []
    @Published private(set) var reviewMode: ReviewWorkspaceMode?
    @Published private(set) var reviewQueueItems: [ReviewQueueItemProjection] = []
    @Published var expandedReviewTagIDs: Set<UUID> = []
    @Published var reviewGroupsPhotos = true
    @Published private(set) var isLoadingReviewQueue = false
    @Published private(set) var reviewQueueError: String?
    @Published private(set) var reviewOverviewError: String?
    @Published private(set) var isApplyingReviewDecision = false
    @Published private(set) var reviewFeedback: String?
    @Published private(set) var reviewRestoreAnchorID: ReviewQueueItemID?
    @Published private(set) var selectedReviewItemID: ReviewQueueItemID?
    @Published fileprivate(set) var reviewNextCursor: ReviewQueueCursor?
    /// `nil` = all active sources; otherwise only the selected subset (may be empty).
    @Published private(set) var reviewFilterSourceIDs: Set<UUID>?
    @Published var pendingSuggestionConfirmation: SuggestionEnqueueConfirmation?
    @Published private(set) var assetPendingSuggestions: [AssetPendingSuggestion] = []
    @Published private(set) var cloudPreviewState: CloudPreviewPresentationState = .hidden
    @Published private(set) var localModelSuggestionState: LocalModelSuggestionPresentationState = .hidden
    @Published private(set) var localModelServiceHealthState: LocalModelServiceHealthPresentationState = .unchecked
    @Published private(set) var localModelSuggestionTrack: ModelSuggestionTrack = .standard
    @Published private(set) var personalLibrarySuggestionState: PersonalLibrarySuggestionPresentationState = .idle
    @Published private(set) var personalLibrarySuggestionJobID: UUID?
    @Published private(set) var standardLibrarySuggestionState: StandardLibrarySuggestionPresentationState = .idle
    @Published private(set) var standardLibrarySuggestionJobID: UUID?
    @Published private(set) var isRebuildingPersonalModel = false
    @Published private(set) var isRebuildingPersonalAdamWModel = false
    @Published private(set) var isCachingSelectedAssetEmbedding = false
    @Published private(set) var isGeneratingAppPersonalSampleSuggestions = false
    @Published private(set) var appPersonalSampleSuggestionProgress:
        (checked: Int, suggested: Int, skipped: Int, total: Int)?
    @Published private(set) var isGeneratingAppPersonalTagLibrarySuggestions = false
    @Published private(set) var appPersonalTagLibrarySuggestionProgress:
        (checked: Int, suggested: Int, skipped: Int, total: Int)?
    @Published private(set) var isExportingPortableData = false
    @Published private(set) var previewCacheUsage = DerivedImageCacheUsage.zero
    @Published private(set) var photosOriginalStorageUsage = PhotosOriginalStorageUsage.zero
    @Published private(set) var appStorageLocation: AppStorageLocationStatus?
    @Published private(set) var isClearingPreviewCache = false
    @Published private(set) var isClearingPhotosOriginalStorage = false
    @Published private(set) var isChoosingAppStorageLocation = false
    @Published private(set) var isIdleThumbnailPrewarmEnabled: Bool
    /// Bumped when suggestion thresholds change so SwiftUI re-reads effective values.
    @Published private(set) var suggestionThresholdEpoch = 0
    @Published private(set) var sourceThumbnailPrewarmProgress: SourceThumbnailPrewarmProgress?
    @Published private(set) var originalAspectThumbnailCacheGeneration = 0
    @Published private(set) var isBatchAuthorizingSources = false
    @Published private(set) var jobActivityItems: [JobActivityItem] = []
    @Published private(set) var jobActivityActionInFlightIDs: Set<UUID> = []
    @Published private(set) var sourceOrderRevision = 0
    @Published private(set) var tagOrderRevision = 0
    @Published private(set) var isOpeningOriginal = false
    @Published private(set) var videoHoverPlayback: LibraryVideoHoverPlayback?
    @Published private(set) var trainingRuns: [TrainingRunRecord] = []
    @Published private(set) var trainingSlots: [TrainingWorkspaceSlot] =
        TrainingRunMethod.allCases.map {
            TrainingWorkspaceSlot(
                method: $0,
                isPublished: false,
                publishedRunID: nil,
                artifactRef: nil
            )
        }
    @Published private(set) var trainingRunMethodFilter: TrainingRunMethod?
    @Published private(set) var selectedTrainingRunID: UUID?
    @Published private(set) var isRefreshingTrainingWorkspace = false
    @Published private(set) var trainingWorkspaceActivity: TrainingWorkspaceActivity?
    @Published private(set) var librarySlimmingClusters: [LibrarySlimmingClusterPresentation] = []
    @Published private(set) var favoriteStates: [UUID: MediaFavoriteState] = [:]
    @Published private(set) var favoriteStatusMessage: String?
    @Published private(set) var favoriteNavigationNonce = UUID()
    @Published private(set) var librarySlimmingAnalysisJobs: [LibrarySlimmingAnalysisJobPresentation] = []
    @Published private(set) var selectedLibrarySlimmingClusterID: UUID?
    @Published private(set) var librarySlimmingClusterQueueScope:
        LibrarySlimmingClusterQueueScope = .pending
    @Published private(set) var librarySlimmingClusterReviewDispositions:
        [UUID: LibrarySlimmingClusterReviewDisposition] = [:]
    @Published private(set) var librarySlimmingClusterReviewPendingIDs: Set<UUID> = []
    @Published private(set) var librarySlimmingPreviewAssetID: UUID?
    @Published private(set) var librarySlimmingPendingCount = 0
    @Published private(set) var isAnalyzingLibrarySlimming = false
    @Published private(set) var librarySlimmingStatusMessage: String?
    @Published private(set) var showsPhotosOriginalStorageConfigurationPrompt = false
    @Published private(set) var librarySlimmingRecycleActionMessage: String?
    @Published private(set) var librarySlimmingScanProgress: LibrarySlimmingScanProgress?
    @Published private(set) var librarySlimmingAnalyzeMode: LibrarySlimmingAnalyzeMode = .catalog
    /// `nil` means every active source; an empty set intentionally means no source.
    @Published private(set) var librarySlimmingCatalogSourceIDs: Set<UUID>?
    @Published private(set) var librarySlimmingAnalysisJobID: UUID?
    @Published private(set) var librarySlimmingAnalysisJobState: JobState?
    @Published private(set) var librarySlimmingAnalysisControlRequest: JobControlRequest = .none
    @Published private(set) var librarySlimmingSeedAssetIDs: [UUID] = []
    @Published private(set) var selectedLibrarySlimmingMemberIDs: Set<UUID> = []
    @Published private(set) var librarySlimmingRecyclePendingAssetIDs: Set<UUID> = []
    @Published private(set) var hasCompletedLibrarySlimmingScan = false
    @Published private(set) var librarySlimmingWorkspaceTab: LibrarySlimmingWorkspaceTab = .clusters
    @Published private(set) var librarySlimmingRecycleEntries: [RecycleEntryRecord] = []
    @Published private(set) var librarySlimmingRecycleSearchText = ""
    @Published private(set) var librarySlimmingRecycleSourceFilterID: UUID?
    @Published private var librarySlimmingThumbnailReloadVersions: [UUID: Int] = [:]
    @Published private(set) var librarySlimmingMemberSourceNames: [UUID: String] = [:]
    @Published private(set) var librarySlimmingSceneThresholds = NearDuplicateSceneThresholds.factory
    @Published private(set) var sourceSimilarityIndexStatus: SourceSimilarityIndexStatus?
    @Published private(set) var isInitializingSourceSimilarityIndex = false
    @Published var showsLibrarySlimmingThresholdEditor = false
    @Published private(set) var isMutatingLibrarySlimmingRecycle = false
    @Published private(set) var isPreparingLibrarySlimmingIdenticalCleanup = false
    @Published private(set) var librarySlimmingIdenticalCleanupExecutionProgress:
        LibrarySlimmingIdenticalCleanupExecutionProgress?
    @Published private(set) var librarySlimmingIdenticalCleanupPostDeleteReport:
        LibrarySlimmingIdenticalCleanupPostDeleteReport?
    /// Bumped when toolbar asks the sidebar view to switch into 图库瘦身.
    @Published private(set) var librarySlimmingNavigationNonce = UUID()
    private var shouldAutoAnalyzeLibrarySlimmingSeeds = false
    private var librarySlimmingSeedAnalyzeNavigationRequestID: UUID?

    fileprivate let review: any PersonalizationReviewPort
    private let contextualTagFeed: any ContextualTagFeedPort
    let discovery: DiscoveryContext?
    private let service: any LibraryWorkspacePort
    private let trainingWorkspace: (any TrainingWorkspacePort)?
    private let librarySlimming: (any LibrarySlimmingScanPort)?
    private let librarySlimmingAnalysis: (any LibrarySlimmingAnalysisJobPort)?
    private let librarySlimmingSourceIndex: (any SourceSimilarityIndexPort)?
    private let librarySlimmingRecycle: (any LibrarySlimmingRecyclePort)?
    private let librarySlimmingRecycleConfirmationPreferences:
        any LibrarySlimmingRecycleConfirmationPreferenceStore
    private let librarySlimmingThresholds: (any NearDuplicateSceneThresholdWriting)?
    private let librarySlimmingMutationAuthorization: (any FolderMutationAuthorizationPort)?
    private let photosLibraryMutation: (any PhotosLibraryMutationPort)?
    private let standardModelSuggestions: LocalModelSuggestionRuntime?
    private let localModelSuggestions: LocalModelSuggestionRuntime?
    private let appPersonalModelRebuilder: (any AppPersonalModelRebuilding)?
    private let appPersonalAdamWModelRebuilder: (any AppPersonalModelRebuilding)?
    private let selectedAssetEmbeddingCache: (any AppSelectedAssetEmbeddingCaching)?
    private let idleFeaturePrintCache: (any SyncFeatureVectorLoading)?
    private let appPersonalSampleSuggester: (any AppPersonalSampleSuggesting)?
    private let appPersonalTagLibrarySuggester: (any AppPersonalTagLibrarySuggesting)?
    private let appPersonalAdamWTagLibrarySuggester: (any AppPersonalTagLibrarySuggesting)?
    private let suggestionThresholds: (any SuggestionThresholdPort)?
    private let assetAbsolutePathResolver: any LibraryAssetAbsolutePathResolving
    private let assetPathClipboard: any LibraryAssetPathClipboardWriting
    private let originalAssetOpener: any LibraryOriginalAssetOpening
    let videoViewingSession = LibraryVideoViewingSession()
    var videoAnalysisService: FolderVideoAnalysisService?
    private let videoPlaybackProvider: any LibraryVideoPlaybackProviding
    private let timeStoryRuntime: TimeStoryFeatureRuntime?
    private let sourceOrderPreferences: LibrarySourceOrderPreferences
    private let tagOrderPreferences: LibraryTagOrderPreferences
    private let tagGroupCollapsePreferences: LibraryTagGroupCollapsePreferences
    private let contextualTagFeedScopePreferences: ContextualTagFeedScopePreferences
    private let contextualTagFeedScopeGroupExpansionPreferences:
        ContextualTagFeedScopeGroupExpansionPreferences
    private let clock: any JobClock
    private var lastTagMutation: LibraryTagUndoRecord?
    fileprivate var lastReviewMutation: ReviewMutationUndoRecord?
    private var lastContextualTagFeedMutation: ContextualTagFeedMutationUndoRecord?
    private var personalizationRunnerTask: Task<Void, Never>?
    private var librarySlimmingAnalysisRunnerTask: Task<Void, Never>?
    private var librarySlimmingAnalysisProgressMonitorTask: Task<Void, Never>?
    private var librarySlimmingSourceLoadTask: Task<Void, Never>?
    private var sourceSimilarityIndexRunnerTask: Task<Void, Never>?
    private var catalogReconcileTask: Task<Void, Never>?
    private var catalogReconcileRetryTask: Task<Void, Never>?
    private var catalogReconcileRetryScheduleID: UUID?
    private var catalogReconcileRunRequested = false
    private var isLibrarySlimmingWorkspaceActive = false
    private var librarySlimmingCatalogRefreshPendingAfterExit = false
    private var librarySlimmingCatalogRefreshSourceIDs: Set<UUID> = []
    private var reportsLibrarySlimmingCatalogRefreshCompletion = false
    private var librarySlimmingIdenticalCleanupExecutionID: UUID?
    private var cloudPreviewTask: Task<Void, Never>?
    private var cloudPreviewRequestID: UUID?
    private var localModelSuggestionRequestID: UUID?
    private var searchDebounceTask: Task<Void, Never>?
    private var videoHoverTask: Task<Void, Never>?
    private var videoHoverRequestID: UUID?
    private var pendingVideoHoverAssetID: UUID?
    private var pendingFavoriteStateLoadAssetIDs: Set<UUID> = []
    private var favoriteStateLoadInFlightAssetIDs: Set<UUID> = []
    @Published private var optimisticFavorites: [UUID: (intent: UUID, state: MediaFavoriteState)] = [:]
    // A write can commit even if its verification read fails. Keep that display
    // separate from the revisioned rows returned by the catalog.
    private var unverifiedFavoriteStates: [UUID: MediaFavoriteState] = [:]
    private var favoriteWriteTask: Task<Void, Never>?
    private var favoriteStateLoadTask: Task<Void, Never>?
    private var assetPageRequestID: UUID?
    private var reviewPageRequestID: UUID?
    private var needsReviewQueueRefreshAfterRead = false
    private var hasAppPersonalSampleSuggestionResult = false
    private var hiddenRecycledAssetIDs: Set<UUID> = []
    private let thumbnailLoads = OSAllocatedUnfairLock(initialState: LibraryThumbnailLoadState())
    private let decodedThumbnailCache = LibraryDecodedThumbnailCache()
    private let thumbnailLoadGate: LibraryThumbnailLoadScheduler
    private let thumbnailLoadInFlight = LibraryThumbnailLoadInFlightCoordinator()
    private var thumbnailLoadEpoch: Int { thumbnailLoads.withLock { $0.epoch } }
    private var thumbnailSystemicFailureAssetIDs: Set<UUID> = []
    private var thumbnailSystemicFailureWindowStartedAtNanoseconds: UInt64?
    private var thumbnailRecoveryTask: Task<Void, Never>?
    private let thumbnailRecoveryFailureThreshold: Int
    private let thumbnailRecoveryFailureWindowNanoseconds: UInt64
    private let thumbnailRecoveryInitialDelayNanoseconds: UInt64
    private let thumbnailRecoveryMaximumDelayNanoseconds: UInt64
    private let idleThumbnailPrewarmPreferenceStore: any IdleThumbnailPrewarmPreferenceStore
    private let idlePrewarmClock: any IdlePrewarmClock
    private let idlePrewarmThresholdSeconds: TimeInterval
    private let idlePrewarmMonitorTickSeconds: TimeInterval
    private let idlePrewarmInstallEventMonitor: Bool
    private var idleThumbnailPrewarmController: IdleThumbnailPrewarmController?
    private var idlePrewarmSkippedAssetIDs: Set<UUID> = []
    private var idleRecycleThumbnailBackfillSkippedAssetIDs: Set<UUID> = []
    private var idlePrewarmEmbeddingUnavailable = false
    private var sourceThumbnailPrewarmTask: Task<Void, Never>?
    private var sourceThumbnailPrewarmGeneration = 0
    private var sourceThumbnailPrewarmTargetSourceIDs: [UUID] = []
    private var suspendedSourceThumbnailPrewarm:
        (sourceIDs: [UUID], kind: SourceThumbnailPrewarmKind)?
    private var browsingNavigationRequestID: UUID?
    private var selectionAnchorID: UUID?
    private var contextualTagFeedSelectionAnchorID: UUID?
    private var contextualTagFeedInspectorRequestID: UUID?
    private var librarySlimmingSelectionAnchorID: UUID?
    private var keepsFastDeleteMembersVisible = false
    private struct LibrarySlimmingOptimisticRecycleSnapshot {
        let clusters: [LibrarySlimmingClusterPresentation]
        let selectedClusterID: UUID?
        let selectedMemberIDs: Set<UUID>
        let selectionAnchorID: UUID?
        let previewAssetID: UUID?
        let attemptedAssetIDs: Set<UUID>
    }
    private struct FeatureSuggestionCompletionContext: Equatable {
        let tagID: UUID
        let displayName: String
    }

    private var featureSuggestionCompletionContexts: [UUID: FeatureSuggestionCompletionContext] = [:]
    private var isTrainingWorkspaceRefreshInFlight = false
    private var selectedTagFilterDecisions: [UUID: PersistableTagDecision] = [:]
    private var selectedSourceID: UUID?
    private var isBrowsingFavorites = false
    private var nextCursor: AssetPageCursor?
    private var started = false
    private var catalogSourceMonitoringTask: Task<Void, Never>?
    private var isLibrarySlimmingMaintenanceRunning = false
    private var isLoadingMore = false
    fileprivate var isLoadingMoreReviewQueue = false
    private let catalogProgressRefreshInterval: Duration
    private let searchDebounceInterval: Duration
    private let videoHoverDelay: Duration

    init(
        service: any LibraryWorkspacePort,
        discovery: DiscoveryContext? = nil,
        review: any PersonalizationReviewPort = EmptyPersonalizationReviewPort(),
        contextualTagFeed: any ContextualTagFeedPort = EmptyContextualTagFeedPort(),
        trainingWorkspace: (any TrainingWorkspacePort)? = nil,
        librarySlimming: (any LibrarySlimmingScanPort)? = nil,
        librarySlimmingAnalysis: (any LibrarySlimmingAnalysisJobPort)? = nil,
        librarySlimmingSourceIndex: (any SourceSimilarityIndexPort)? = nil,
        librarySlimmingRecycle: (any LibrarySlimmingRecyclePort)? = nil,
        librarySlimmingRecycleConfirmationPreferences:
            any LibrarySlimmingRecycleConfirmationPreferenceStore =
            UserDefaultsLibrarySlimmingRecycleConfirmationPreferenceStore(),
        librarySlimmingMutationAuthorization: (any FolderMutationAuthorizationPort)? = nil,
        photosLibraryMutation: (any PhotosLibraryMutationPort)? = nil,
        librarySlimmingThresholds: (any NearDuplicateSceneThresholdWriting)? = nil,
        localModelSuggestions: LocalModelSuggestionRuntime? = nil,
        standardModelSuggestions: LocalModelSuggestionRuntime? = nil,
        appPersonalModelRebuilder: (any AppPersonalModelRebuilding)? = nil,
        appPersonalAdamWModelRebuilder: (any AppPersonalModelRebuilding)? = nil,
        selectedAssetEmbeddingCache: (any AppSelectedAssetEmbeddingCaching)? = nil,
        idleFeaturePrintCache: (any SyncFeatureVectorLoading)? = nil,
        appPersonalSampleSuggester: (any AppPersonalSampleSuggesting)? = nil,
        appPersonalTagLibrarySuggester: (any AppPersonalTagLibrarySuggesting)? = nil,
        appPersonalAdamWTagLibrarySuggester: (any AppPersonalTagLibrarySuggesting)? = nil,
        suggestionThresholds: (any SuggestionThresholdPort)? = nil,
        assetAbsolutePathResolver: any LibraryAssetAbsolutePathResolving =
            UnavailableLibraryAssetAbsolutePathResolver(),
        assetPathClipboard: any LibraryAssetPathClipboardWriting =
            AppKitLibraryAssetPathClipboard(),
        originalAssetOpener: any LibraryOriginalAssetOpening = UnavailableLibraryOriginalAssetOpener(),
        videoPlaybackProvider: any LibraryVideoPlaybackProviding =
            UnavailableLibraryVideoPlaybackProvider(),
        timeStoryRuntime: TimeStoryFeatureRuntime? = nil,
        sourceOrderPreferences: LibrarySourceOrderPreferences = LibrarySourceOrderPreferences(),
        tagOrderPreferences: LibraryTagOrderPreferences = LibraryTagOrderPreferences(),
        tagGroupCollapsePreferences: LibraryTagGroupCollapsePreferences = LibraryTagGroupCollapsePreferences(),
        contextualTagFeedScopePreferences: ContextualTagFeedScopePreferences = ContextualTagFeedScopePreferences(),
        contextualTagFeedScopeGroupExpansionPreferences:
            ContextualTagFeedScopeGroupExpansionPreferences =
            ContextualTagFeedScopeGroupExpansionPreferences(),
        clock: any JobClock = SystemJobClock(),
        catalogProgressRefreshInterval: Duration = .milliseconds(750),
        searchDebounceInterval: Duration = .milliseconds(300),
        videoHoverDelay: Duration = .milliseconds(350),
        thumbnailLoadConcurrencyLimit: Int? = nil,
        thumbnailRecoveryFailureThreshold: Int = 3,
        thumbnailRecoveryFailureWindowNanoseconds: UInt64 = 2_000_000_000,
        thumbnailRecoveryInitialDelayNanoseconds: UInt64 = 250_000_000,
        thumbnailRecoveryMaximumDelayNanoseconds: UInt64 = 5_000_000_000,
        idleThumbnailPrewarmPreferenceStore: any IdleThumbnailPrewarmPreferenceStore =
            UserDefaultsIdleThumbnailPrewarmPreferenceStore(),
        idlePrewarmClock: any IdlePrewarmClock = SystemIdlePrewarmClock(),
        idlePrewarmThresholdSeconds: TimeInterval = IdleThumbnailPrewarmDefaults.idleThresholdSeconds,
        idlePrewarmMonitorTickSeconds: TimeInterval = IdleThumbnailPrewarmDefaults.monitorTickSeconds,
        idlePrewarmInstallEventMonitor: Bool = true
    ) {
        self.service = service
        self.discovery = discovery
        self.review = review
        self.contextualTagFeed = contextualTagFeed
        self.trainingWorkspace = trainingWorkspace
        self.librarySlimming = librarySlimming
        self.librarySlimmingAnalysis = librarySlimmingAnalysis
        self.librarySlimmingSourceIndex = librarySlimmingSourceIndex
        self.librarySlimmingRecycle = librarySlimmingRecycle
        self.librarySlimmingRecycleConfirmationPreferences =
            librarySlimmingRecycleConfirmationPreferences
        self.librarySlimmingMutationAuthorization = librarySlimmingMutationAuthorization
        self.photosLibraryMutation = photosLibraryMutation
        self.librarySlimmingThresholds = librarySlimmingThresholds
        librarySlimmingSceneThresholds = librarySlimmingThresholds?.thresholds() ?? .factory
        self.localModelSuggestions = localModelSuggestions
        self.standardModelSuggestions = standardModelSuggestions ?? localModelSuggestions
        self.appPersonalModelRebuilder = appPersonalModelRebuilder
        self.appPersonalAdamWModelRebuilder = appPersonalAdamWModelRebuilder
        self.idleThumbnailPrewarmPreferenceStore = idleThumbnailPrewarmPreferenceStore
        self.idlePrewarmClock = idlePrewarmClock
        self.idlePrewarmThresholdSeconds = idlePrewarmThresholdSeconds
        self.idlePrewarmMonitorTickSeconds = idlePrewarmMonitorTickSeconds
        self.idlePrewarmInstallEventMonitor = idlePrewarmInstallEventMonitor
        isIdleThumbnailPrewarmEnabled = idleThumbnailPrewarmPreferenceStore.isEnabled
        self.selectedAssetEmbeddingCache = selectedAssetEmbeddingCache
        self.idleFeaturePrintCache = idleFeaturePrintCache
        self.appPersonalSampleSuggester = appPersonalSampleSuggester
        self.appPersonalTagLibrarySuggester = appPersonalTagLibrarySuggester
        self.appPersonalAdamWTagLibrarySuggester = appPersonalAdamWTagLibrarySuggester
        self.suggestionThresholds = suggestionThresholds
        self.assetAbsolutePathResolver = assetAbsolutePathResolver
        self.assetPathClipboard = assetPathClipboard
        self.originalAssetOpener = originalAssetOpener
        self.videoPlaybackProvider = videoPlaybackProvider
        self.timeStoryRuntime = timeStoryRuntime
        self.sourceOrderPreferences = sourceOrderPreferences
        self.tagOrderPreferences = tagOrderPreferences
        self.tagGroupCollapsePreferences = tagGroupCollapsePreferences
        self.contextualTagFeedScopePreferences = contextualTagFeedScopePreferences
        self.contextualTagFeedScopeGroupExpansionPreferences =
            contextualTagFeedScopeGroupExpansionPreferences
        contextualTagFeedTagScope = contextualTagFeedScopePreferences.load()
        excludedContextualTagFeedTagIDs =
            contextualTagFeedScopePreferences.loadExcludedTagIDs()
        self.clock = clock
        self.catalogProgressRefreshInterval = catalogProgressRefreshInterval
        self.searchDebounceInterval = searchDebounceInterval
        self.videoHoverDelay = videoHoverDelay
        self.thumbnailLoadGate = LibraryThumbnailLoadScheduler(limit: thumbnailLoadConcurrencyLimit)
        self.thumbnailRecoveryFailureThreshold = max(2, thumbnailRecoveryFailureThreshold)
        self.thumbnailRecoveryFailureWindowNanoseconds = max(
            1,
            thumbnailRecoveryFailureWindowNanoseconds
        )
        self.thumbnailRecoveryInitialDelayNanoseconds = thumbnailRecoveryInitialDelayNanoseconds
        self.thumbnailRecoveryMaximumDelayNanoseconds = max(
            thumbnailRecoveryInitialDelayNanoseconds,
            thumbnailRecoveryMaximumDelayNanoseconds
        )
    }

    var suggestionThresholdPortForSettings: (any SuggestionThresholdPort)? {
        suggestionThresholds
    }

    func makeTimeStoryWorkspaceModel(for tag: TagListItem) -> TimeStoryWorkspaceModel? {
        guard let timeStoryRuntime else { return nil }
        return TimeStoryWorkspaceModel(runtime: timeStoryRuntime, tag: tag)
    }

    func loadTimeStoryHome() async throws -> ([TimeStoryProjectSummary], [StoryStyleTemplate]) {
        guard let timeStoryRuntime else { throw TimeStoryError.projectNotFound }
        let store = timeStoryRuntime.store
        return try await Task.detached(priority: .userInitiated) {
            let templates = StoryStyleCatalog(directory: store.rootDirectory.deletingLastPathComponent()
                .appendingPathComponent("StyleTemplates/v1"))
            return (try store.list(), try templates.load())
        }.value
    }

    var selectedTrainingRun: TrainingRunRecord? {
        guard let selectedTrainingRunID else { return nil }
        return trainingRuns.first(where: { $0.id == selectedTrainingRunID })
    }

    var supportsTrainingWorkspace: Bool {
        trainingWorkspace != nil
    }

    var supportsLibrarySlimming: Bool {
        librarySlimming != nil
    }

    var activeLibrarySlimmingSources: [LibrarySourceSummary] {
        orderedSources.filter { $0.state == .active }
    }

    var canAnalyzeLibrarySlimmingCatalog: Bool {
        supportsLibrarySlimming && !resolvedLibrarySlimmingCatalogSourceIDs.isEmpty
    }

    var librarySlimmingCatalogSourceSelectionTitle: String {
        let active = activeLibrarySlimmingSources
        let selected = resolvedLibrarySlimmingCatalogSources
        guard !selected.isEmpty else { return "未选择来源" }
        if selected.count == active.count {
            return "全部来源（\(active.count)）"
        }
        if selected.count == 1 {
            return selected[0].displayName
        }
        return "已选 \(selected.count) 个来源"
    }

    var librarySlimmingCatalogSourceScopeCaption: String {
        let active = activeLibrarySlimmingSources
        let selected = resolvedLibrarySlimmingCatalogSources
        guard !selected.isEmpty else { return "分析范围：未选择来源" }
        if selected.count == active.count {
            return "分析范围：全部 \(active.count) 个来源"
        }
        return "分析范围：\(selected.map(\.displayName).joined(separator: "、"))"
    }

    var librarySlimmingCatalogAnalyzeActionTitle: String {
        resolvedLibrarySlimmingCatalogSources.count == activeLibrarySlimmingSources.count
            ? "分析全部来源"
            : "分析所选来源"
    }

    var librarySlimmingCatalogAnalyzeRunningTitle: String {
        resolvedLibrarySlimmingCatalogSources.count == activeLibrarySlimmingSources.count
            ? "正在分析全部来源…"
            : "正在分析所选来源…"
    }

    func isLibrarySlimmingCatalogSourceIncluded(_ sourceID: UUID) -> Bool {
        guard activeLibrarySlimmingSources.contains(where: { $0.id == sourceID }) else {
            return false
        }
        guard let selected = librarySlimmingCatalogSourceIDs else { return true }
        return selected.contains(sourceID)
    }

    func setLibrarySlimmingCatalogSourceIncluded(_ sourceID: UUID, _ included: Bool) {
        let activeIDs = Set(activeLibrarySlimmingSources.map(\.id))
        guard activeIDs.contains(sourceID) else { return }
        var selected = librarySlimmingCatalogSourceIDs ?? activeIDs
        if included {
            selected.insert(sourceID)
        } else {
            selected.remove(sourceID)
        }
        selected.formIntersection(activeIDs)
        librarySlimmingCatalogSourceIDs = selected == activeIDs ? nil : selected
    }

    func selectAllLibrarySlimmingCatalogSources() {
        librarySlimmingCatalogSourceIDs = nil
    }

    func clearLibrarySlimmingCatalogSourceSelection() {
        librarySlimmingCatalogSourceIDs = []
    }

    private var resolvedLibrarySlimmingCatalogSources: [LibrarySourceSummary] {
        let active = activeLibrarySlimmingSources
        guard let selected = librarySlimmingCatalogSourceIDs else { return active }
        return active.filter { selected.contains($0.id) }
    }

    private var resolvedLibrarySlimmingCatalogSourceIDs: [UUID] {
        resolvedLibrarySlimmingCatalogSources.map(\.id)
    }

    var supportsResumableLibrarySlimmingAnalysis: Bool {
        librarySlimmingAnalysis != nil
    }

    var supportsSourceSimilarityIndex: Bool {
        librarySlimmingSourceIndex != nil
    }

    /// ADR-045 LS-P10: initialization targets exactly one selected source; ready indexes
    /// may be rebuilt on demand, but a build already in flight must not be duplicated.
    var canInitializeSourceSimilarityIndex: Bool {
        guard librarySlimmingSourceIndex != nil, selectedSourceID != nil else { return false }
        switch sourceSimilarityIndexStatus?.state {
        case nil, .stale, .failed, .ready:
            return true
        case .building:
            return false
        }
    }

    var sourceSimilarityIndexCaption: String? {
        guard supportsSourceSimilarityIndex else { return nil }
        guard selectedSourceID != nil else {
            return "来源索引：请选择单个来源"
        }
        guard let status = sourceSimilarityIndexStatus else {
            return "来源索引：未初始化"
        }
        switch status.state {
        case .building:
            return "来源索引：构建中 \(status.indexedCount)/\(status.assetCount)"
        case .ready:
            return "来源索引：就绪 \(status.indexedCount)/\(status.assetCount) · \(status.clusterCount) 簇"
        case .stale:
            return "来源索引：需要重建"
        case .failed:
            return "来源索引：失败" + (status.lastError.map { "（\($0)）" } ?? "")
        }
    }

    var canPauseLibrarySlimmingAnalysis: Bool {
        guard let selected = selectedLibrarySlimmingAnalysisJob else { return false }
        return selected.state == .running && selected.controlRequest == .none
    }

    var canResumeLibrarySlimmingAnalysis: Bool {
        guard let selected = selectedLibrarySlimmingAnalysisJob else { return false }
        guard !selected.hasResult else { return false }
        switch selected.state {
        case .pending, .paused, .retryableFailed:
            return true
        case .running, .completed, .terminalFailed, .cancelled:
            return false
        }
    }

    var canDeleteSelectedLibrarySlimmingAnalysisJob: Bool {
        guard let selected = selectedLibrarySlimmingAnalysisJob else { return false }
        return selected.state != .running
    }

    var selectedLibrarySlimmingAnalysisJob: LibrarySlimmingAnalysisJobPresentation? {
        guard let id = librarySlimmingAnalysisJobID else { return nil }
        return librarySlimmingAnalysisJobs.first(where: { $0.id == id })
    }

    var supportsLibrarySlimmingRecycle: Bool {
        librarySlimmingRecycle != nil
    }

    var selectedAssetDeleteDisabledReason: String? {
        if !supportsLibrarySlimmingRecycle {
            return "删除服务未就绪"
        }
        if isMutatingLibrarySlimmingRecycle {
            return "正在处理删除或回收…"
        }
        if selectedAssetIDs.isEmpty {
            return "请先选择要删除的照片或视频"
        }
        if selectedAssetDeletionCandidateCount == 0 {
            return "所选项目均有红心保护；请先取消红心再删除"
        }
        return nil
    }

    var canDeleteSelectedAssetsImmediately: Bool {
        selectedAssetDeleteDisabledReason == nil
    }

    var selectedAssetDeletionFavoriteProtectionCount: Int {
        selectedAssetIDs.lazy.filter {
            self.favoriteState(for: $0).isDeletionProtected
        }.count
    }

    var selectedAssetDeletionCandidateCount: Int {
        selectedAssetIDs.count - selectedAssetDeletionFavoriteProtectionCount
    }

    var supportsLibrarySlimmingThresholds: Bool {
        librarySlimmingThresholds != nil
    }

    func refreshLibrarySlimmingSceneThresholds() {
        librarySlimmingSceneThresholds = librarySlimmingThresholds?.thresholds() ?? .factory
    }

    func updateLibrarySlimmingSceneThresholds(_ thresholds: NearDuplicateSceneThresholds) {
        guard let librarySlimmingThresholds else { return }
        librarySlimmingThresholds.setThresholds(thresholds)
        librarySlimmingSceneThresholds = librarySlimmingThresholds.thresholds()
        librarySlimmingStatusMessage = "阈值已更新，将在下次分析生效"
    }

    func resetLibrarySlimmingSceneThresholds() {
        guard let librarySlimmingThresholds else { return }
        librarySlimmingThresholds.resetToFactory()
        librarySlimmingSceneThresholds = librarySlimmingThresholds.thresholds()
        librarySlimmingStatusMessage = "已恢复默认阈值，将在下次分析生效"
    }

    var selectedLibrarySlimmingCluster: LibrarySlimmingClusterPresentation? {
        guard let selectedLibrarySlimmingClusterID else { return nil }
        return librarySlimmingClusters.first(where: { $0.id == selectedLibrarySlimmingClusterID })
    }

    var visibleLibrarySlimmingClusters: [LibrarySlimmingClusterPresentation] {
        librarySlimmingClusters.filter {
            librarySlimmingClusterQueueScope.matches(
                librarySlimmingClusterReviewDispositions[$0.id]
            )
        }
    }

    func librarySlimmingClusterCount(in scope: LibrarySlimmingClusterQueueScope) -> Int {
        librarySlimmingClusters.lazy.filter {
            scope.matches(self.librarySlimmingClusterReviewDispositions[$0.id])
        }.count
    }

    func librarySlimmingClusterReviewDisposition(
        for clusterID: UUID
    ) -> LibrarySlimmingClusterReviewDisposition? {
        librarySlimmingClusterReviewDispositions[clusterID]
    }

    func selectLibrarySlimmingClusterQueueScope(_ scope: LibrarySlimmingClusterQueueScope) {
        guard librarySlimmingClusterQueueScope != scope else {
            ensureLibrarySlimmingClusterSelection()
            return
        }
        librarySlimmingClusterQueueScope = scope
        ensureLibrarySlimmingClusterSelection()
    }

    func setLibrarySlimmingClusterReviewDisposition(
        clusterID: UUID,
        disposition: LibrarySlimmingClusterReviewDisposition?
    ) async {
        guard let analysis = librarySlimmingAnalysis,
              let jobID = librarySlimmingAnalysisJobID,
              librarySlimmingClusters.contains(where: { $0.id == clusterID }),
              !librarySlimmingClusterReviewPendingIDs.contains(clusterID),
              librarySlimmingClusterReviewDispositions[clusterID] != disposition
        else { return }

        let previousClusters = librarySlimmingClusters
        let previousDisposition = librarySlimmingClusterReviewDispositions[clusterID]
        let previousVisibleClusters = visibleLibrarySlimmingClusters
        let previousSelection = selectedLibrarySlimmingClusterID
        let currentCluster = librarySlimmingClusters.first { $0.id == clusterID }
        let removesResolvedHistoricalRecord = disposition == nil
            && currentCluster?.isHistoricalProcessedRecord == true
            && (currentCluster?.memberAssetIDs.count ?? 2) < 2
        if removesResolvedHistoricalRecord {
            librarySlimmingClusters.removeAll { $0.id == clusterID }
        }
        if let disposition {
            librarySlimmingClusterReviewDispositions[clusterID] = disposition
        } else {
            librarySlimmingClusterReviewDispositions.removeValue(forKey: clusterID)
        }
        librarySlimmingClusterReviewPendingIDs.insert(clusterID)
        ensureLibrarySlimmingClusterSelection(
            afterRemoving: clusterID,
            from: previousVisibleClusters
        )
        defer { librarySlimmingClusterReviewPendingIDs.remove(clusterID) }

        do {
            try await Self.offMain {
                try analysis.setClusterReviewDisposition(
                    jobID: jobID,
                    clusterID: clusterID,
                    disposition: disposition
                )
            }
            switch disposition {
            case .confirmed:
                librarySlimmingStatusMessage = "已收进确认队列，可随时打开重新处理。"
            case .ignored:
                librarySlimmingStatusMessage = "已收进忽略队列，可随时打开重新处理。"
            case nil:
                librarySlimmingStatusMessage = removesResolvedHistoricalRecord
                    ? "历史记录已移出审阅队列；当前不足两项，无需返回待处理。"
                    : "已移回待处理队列。"
            }
        } catch {
            librarySlimmingClusters = previousClusters
            if let previousDisposition {
                librarySlimmingClusterReviewDispositions[clusterID] = previousDisposition
            } else {
                librarySlimmingClusterReviewDispositions.removeValue(forKey: clusterID)
            }
            selectedLibrarySlimmingClusterID = previousSelection
            ensureLibrarySlimmingClusterSelection()
            librarySlimmingStatusMessage = "无法保存分组状态：\(error.localizedDescription)"
        }
    }

    var librarySlimmingPreviewNavigation:
        LibrarySlimmingPreviewNavigationPresentation?
    {
        guard let assetID = librarySlimmingPreviewAssetID,
              let cluster = selectedLibrarySlimmingCluster,
              let index = cluster.memberAssetIDs.firstIndex(of: assetID)
        else { return nil }
        return LibrarySlimmingPreviewNavigationPresentation(
            assetID: assetID,
            position: index + 1,
            totalCount: cluster.memberAssetIDs.count,
            canMovePrevious: index > 0,
            canMoveNext: index < cluster.memberAssetIDs.count - 1,
            sourceName: librarySlimmingSourceName(for: assetID)
        )
    }

    func librarySlimmingSourceName(for assetID: UUID) -> String? {
        librarySlimmingMemberSourceNames[assetID]
    }

    var librarySlimmingSelectedClusterSourceSummary: String? {
        guard let cluster = selectedLibrarySlimmingCluster else { return nil }
        var order: [String] = []
        var seen = Set<String>()
        for assetID in cluster.memberAssetIDs {
            guard let sourceName = librarySlimmingMemberSourceNames[assetID] else {
                continue
            }
            if seen.insert(sourceName).inserted {
                order.append(sourceName)
            }
        }
        guard !order.isEmpty else { return nil }
        return order.joined(separator: " · ")
    }

    func selectLibrarySlimmingCluster(_ clusterID: UUID?) {
        videoViewingSession.stop()
        librarySlimmingPreviewAssetID = nil
        selectedLibrarySlimmingClusterID = clusterID
        selectedLibrarySlimmingMemberIDs = []
        librarySlimmingSelectionAnchorID = nil
        refreshSelectedLibrarySlimmingMemberSources()
    }

    func toggleLibrarySlimmingPreview() {
        if librarySlimmingPreviewAssetID != nil {
            closeLibrarySlimmingPreview()
            return
        }
        guard librarySlimmingWorkspaceTab == .clusters,
              let cluster = selectedLibrarySlimmingCluster,
              !selectedLibrarySlimmingMemberIDs.isEmpty
        else { return }
        let assetID = if let anchorID = librarySlimmingSelectionAnchorID,
                         selectedLibrarySlimmingMemberIDs.contains(anchorID)
        {
            anchorID
        } else {
            cluster.memberAssetIDs.first {
                selectedLibrarySlimmingMemberIDs.contains($0)
            }
        }
        guard let assetID else { return }
        selectedLibrarySlimmingMemberIDs = [assetID]
        librarySlimmingSelectionAnchorID = assetID
        librarySlimmingPreviewAssetID = assetID
    }

    func closeLibrarySlimmingPreview() {
        videoViewingSession.stop()
        librarySlimmingPreviewAssetID = nil
    }

    func moveLibrarySlimmingPreview(by offset: Int) {
        guard offset != 0,
              let assetID = librarySlimmingPreviewAssetID,
              let cluster = selectedLibrarySlimmingCluster,
              let currentIndex = cluster.memberAssetIDs.firstIndex(of: assetID)
        else { return }
        let targetIndex = min(
            max(0, currentIndex + offset),
            cluster.memberAssetIDs.count - 1
        )
        guard targetIndex != currentIndex else { return }
        let targetID = cluster.memberAssetIDs[targetIndex]
        selectedLibrarySlimmingMemberIDs = [targetID]
        librarySlimmingSelectionAnchorID = targetID
        librarySlimmingPreviewAssetID = targetID
    }

    func prepareLibrarySlimmingPreviewDeletion() -> Bool {
        guard let assetID = librarySlimmingPreviewAssetID,
              selectedLibrarySlimmingCluster?.memberAssetIDs.contains(assetID) == true
        else { return false }
        selectedLibrarySlimmingMemberIDs = [assetID]
        librarySlimmingSelectionAnchorID = assetID
        return canMoveSelectedLibrarySlimmingMembersToRecycle
    }

    func ensureLibrarySlimmingClusterSelection() {
        ensureLibrarySlimmingClusterSelection(afterRemoving: nil, from: [])
    }

    private func ensureLibrarySlimmingClusterSelection(
        afterRemoving removedClusterID: UUID?,
        from previousVisibleClusters: [LibrarySlimmingClusterPresentation]
    ) {
        let visibleClusters = visibleLibrarySlimmingClusters
        guard !visibleClusters.isEmpty else {
            if selectedLibrarySlimmingClusterID != nil {
                selectLibrarySlimmingCluster(nil)
            }
            return
        }
        if let selectedLibrarySlimmingClusterID,
           visibleClusters.contains(where: { $0.id == selectedLibrarySlimmingClusterID })
        {
            return
        }
        let nextID = Self.nearestRemainingLibrarySlimmingClusterID(
            afterRemoving: removedClusterID,
            from: previousVisibleClusters,
            remainingClusters: visibleClusters
        )
        selectLibrarySlimmingCluster(nextID ?? visibleClusters.first?.id)
    }

    func selectLibrarySlimmingAnalysisJob(_ jobID: UUID?) {
        guard let jobID else {
            librarySlimmingAnalysisJobID = nil
            librarySlimmingAnalysisJobState = nil
            librarySlimmingAnalysisControlRequest = .none
            librarySlimmingClusters = []
            librarySlimmingClusterQueueScope = .pending
            librarySlimmingClusterReviewDispositions = [:]
            librarySlimmingClusterReviewPendingIDs = []
            librarySlimmingMemberSourceNames = [:]
            librarySlimmingPendingCount = 0
            hasCompletedLibrarySlimmingScan = false
            selectedLibrarySlimmingClusterID = nil
            selectedLibrarySlimmingMemberIDs = []
            librarySlimmingSelectionAnchorID = nil
            librarySlimmingSourceLoadTask?.cancel()
            return
        }
        guard librarySlimmingAnalysisJobs.contains(where: { $0.id == jobID }) else { return }
        Task { await loadLibrarySlimmingAnalysisJob(jobID) }
    }

    func refreshSourceSimilarityIndexStatus() async {
        guard let sourceIndex = librarySlimmingSourceIndex, let sourceID = selectedSourceID else {
            sourceSimilarityIndexStatus = nil
            return
        }
        let mediaKind = selectedMediaKind
        do {
            sourceSimilarityIndexStatus = try await Self.offMain {
                try sourceIndex.status(sourceID: sourceID, mediaKind: mediaKind)
            }
        } catch {
            sourceSimilarityIndexStatus = nil
        }
    }

    func initializeSourceSimilarityIndex() async {
        guard let sourceIndex = librarySlimmingSourceIndex,
              let sourceID = selectedSourceID,
              canInitializeSourceSimilarityIndex
        else {
            return
        }
        isInitializingSourceSimilarityIndex = true
        librarySlimmingStatusMessage = "正在为当前来源建立相似索引…"
        let mediaKind = selectedMediaKind
        do {
            _ = try await Self.offMain {
                try sourceIndex.enqueueBuild(sourceID: sourceID, mediaKind: mediaKind)
            }
            await refreshSourceSimilarityIndexStatus()
            try await Self.offMain(priority: .utility) {
                try sourceIndex.runPending()
            }
            await refreshSourceSimilarityIndexStatus()
            if sourceSimilarityIndexStatus?.state == .building {
                startSourceSimilarityIndexAutoRunner()
            } else {
                isInitializingSourceSimilarityIndex = false
                librarySlimmingStatusMessage = sourceSimilarityIndexStatus?.state == .ready
                    ? "来源索引已就绪。"
                    : "来源索引构建未完成，请稍后重试。"
            }
        } catch {
            isInitializingSourceSimilarityIndex = false
            librarySlimmingStatusMessage = "初始化来源索引失败：\(error.localizedDescription)"
        }
    }

    private func startSourceSimilarityIndexAutoRunner() {
        guard sourceSimilarityIndexRunnerTask == nil,
              let sourceIndex = librarySlimmingSourceIndex
        else {
            return
        }
        sourceSimilarityIndexRunnerTask = Task { @MainActor [weak self] in
            defer { self?.sourceSimilarityIndexRunnerTask = nil }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(5))
                } catch {
                    return
                }
                _ = try? await Self.offMain(priority: .utility) {
                    try sourceIndex.runPending()
                }
                await self?.refreshSourceSimilarityIndexStatus()
                if self?.sourceSimilarityIndexStatus?.state != .building {
                    self?.isInitializingSourceSimilarityIndex = false
                    if self?.sourceSimilarityIndexStatus?.state == .ready {
                        self?.librarySlimmingStatusMessage = "来源索引已就绪。"
                    }
                    return
                }
            }
        }
    }

    func refreshLibrarySlimmingAnalysisJobs() async {
        guard let analysis = librarySlimmingAnalysis else {
            librarySlimmingAnalysisJobs = []
            return
        }
        let mediaKind = selectedMediaKind
        do {
            let jobs = try await Self.offMain {
                try analysis.listJobs(mediaKind: mediaKind)
            }
            publishSlimmingValue(\.librarySlimmingAnalysisJobs, jobs.map(LibrarySlimmingAnalysisJobPresentation.init))
            if let selected = librarySlimmingAnalysisJobID,
               !librarySlimmingAnalysisJobs.contains(where: { $0.id == selected })
            {
                if let latest = librarySlimmingAnalysisJobs.first {
                    await loadLibrarySlimmingAnalysisJob(latest.id)
                } else {
                    selectLibrarySlimmingAnalysisJob(nil)
                }
            }
            ensureLibrarySlimmingClusterSelection()
        } catch {
            librarySlimmingStatusMessage = "无法加载分析记录：\(error.localizedDescription)"
        }
    }

    func deleteLibrarySlimmingAnalysisJob(_ jobID: UUID) async {
        guard let analysis = librarySlimmingAnalysis else { return }
        do {
            try await Self.offMain {
                try analysis.delete(jobID: jobID)
            }
            let wasSelected = librarySlimmingAnalysisJobID == jobID
            librarySlimmingAnalysisJobs.removeAll { $0.id == jobID }
            if wasSelected {
                if let next = librarySlimmingAnalysisJobs.first {
                    await loadLibrarySlimmingAnalysisJob(next.id)
                } else {
                    selectLibrarySlimmingAnalysisJob(nil)
                    librarySlimmingStatusMessage = "已删除分析记录。"
                }
            } else {
                librarySlimmingStatusMessage = "已删除分析记录。"
            }
        } catch {
            librarySlimmingStatusMessage = "删除失败：\(error.localizedDescription)"
        }
    }

    private func loadLibrarySlimmingAnalysisJob(
        _ jobID: UUID,
        forceSelect: Bool = true
    ) async {
        guard let analysis = librarySlimmingAnalysis else { return }
        do {
            let loaded = try await Self.offMain {
                (
                    try analysis.snapshot(jobID: jobID),
                    try analysis.clusterReviewDispositions(jobID: jobID)
                )
            }
            if forceSelect, librarySlimmingAnalysisJobID != jobID {
                librarySlimmingClusterQueueScope = .pending
            }
            publishSlimmingValue(\.librarySlimmingClusterReviewDispositions, loaded.1)
            publishSlimmingValue(\.librarySlimmingClusterReviewPendingIDs, [])
            applyLibrarySlimmingJobSnapshot(loaded.0, forceSelect: forceSelect)
            ensureLibrarySlimmingClusterSelection()
        } catch {
            librarySlimmingStatusMessage = "无法打开分析记录：\(error.localizedDescription)"
        }
    }

    func selectLibrarySlimmingMember(
        _ assetID: UUID,
        additive: Bool,
        extendRange: Bool = false
    ) {
        guard let cluster = selectedLibrarySlimmingCluster,
              cluster.memberAssetIDs.contains(assetID)
        else { return }
        if extendRange,
           let anchorID = librarySlimmingSelectionAnchorID,
           let anchorIndex = cluster.memberAssetIDs.firstIndex(of: anchorID),
           let targetIndex = cluster.memberAssetIDs.firstIndex(of: assetID)
        {
            let range = min(anchorIndex, targetIndex) ... max(anchorIndex, targetIndex)
            let rangeIDs = Set(range.map { cluster.memberAssetIDs[$0] })
            selectedLibrarySlimmingMemberIDs = additive
                ? selectedLibrarySlimmingMemberIDs.union(rangeIDs)
                : rangeIDs
        } else if additive {
            if selectedLibrarySlimmingMemberIDs.contains(assetID) {
                selectedLibrarySlimmingMemberIDs.remove(assetID)
            } else {
                selectedLibrarySlimmingMemberIDs.insert(assetID)
            }
            librarySlimmingSelectionAnchorID = assetID
        } else {
            selectedLibrarySlimmingMemberIDs = [assetID]
            librarySlimmingSelectionAnchorID = assetID
        }
    }

    func selectLibrarySlimmingMembers(
        _ assetIDs: Set<UUID>,
        additive: Bool = false
    ) {
        guard let cluster = selectedLibrarySlimmingCluster else { return }
        let normalizedIDs = assetIDs.intersection(cluster.memberAssetIDs)
        if additive {
            selectedLibrarySlimmingMemberIDs.formUnion(normalizedIDs)
        } else {
            selectedLibrarySlimmingMemberIDs = normalizedIDs
        }
        librarySlimmingSelectionAnchorID = cluster.memberAssetIDs.first {
            selectedLibrarySlimmingMemberIDs.contains($0)
        }
    }

    var canFindLibrarySlimmingFromSelection: Bool {
        supportsLibrarySlimming && !selectedAssetIDs.isEmpty
    }

    /// Sidebar destination plus gallery filters always define a scan universe for current-filter analysis.
    var hasLibrarySlimmingFilterScope: Bool {
        true
    }

    /// Whether seed lookup should search a narrowed universe instead of the full available catalog.
    var hasNarrowedLibrarySlimmingUniverse: Bool {
        tagPresence != .any
            || selectedSourceID != nil
            || worldMapGalleryScope != nil
            || hasActiveTagFilters
            || !selectedAvailabilities.isEmpty
            || !selectedMediaTypes.isEmpty
            || videoDurationFilter != .any || videoOrientationFilter != .any
            || !TagNameNormalizer.trimUnicodeWhiteSpace(searchText).isEmpty
    }

    var librarySlimmingFilterScopeSummary: String {
        var parts: [String] = [browsingTitle]
        if let tagSummary = tagFilterSummaryText() {
            parts.append(tagSummary)
        }
        let trimmedSearch = TagNameNormalizer.trimUnicodeWhiteSpace(searchText)
        if !trimmedSearch.isEmpty {
            parts.append("搜索「\(trimmedSearch)」")
        }
        if !selectedAvailabilities.isEmpty {
            let names = selectedAvailabilities
                .map(LibraryAssetDetailText.availabilityText)
                .joined(separator: "、")
            parts.append("可用性：\(names)")
        }
        if !selectedMediaTypes.isEmpty {
            parts.append("格式筛选")
        }
        if videoDurationFilter != .any { parts.append(videoDurationFilter.title) }
        if videoOrientationFilter != .any { parts.append(videoOrientationFilter.title) }
        return parts.joined(separator: " · ")
    }

    var librarySlimmingCurrentFilterActionTitle: String {
        guard let selectedSourceID,
              let source = sources.first(where: { $0.id == selectedSourceID })
        else {
            return "分析当前筛选"
        }
        return "分析来源：\(source.displayName)"
    }

    var librarySlimmingCurrentFilterRunningTitle: String {
        guard let selectedSourceID,
              let source = sources.first(where: { $0.id == selectedSourceID })
        else {
            return "正在分析当前筛选…"
        }
        return "正在分析：\(source.displayName)…"
    }

    var librarySlimmingFilterScopeCaption: String {
        "筛选范围：\(librarySlimmingFilterScopeSummary)"
    }

    func findLibrarySlimmingFromSelection() async {
        guard canFindLibrarySlimmingFromSelection else { return }
        librarySlimmingSeedAssetIDs = selectedAssetIDs.sorted {
            $0.uuidString.lowercased() < $1.uuidString.lowercased()
        }
        librarySlimmingAnalyzeMode = .seeds
        shouldAutoAnalyzeLibrarySlimmingSeeds = true
        librarySlimmingNavigationNonce = UUID()
    }

    func bindPendingLibrarySlimmingSeedAnalyzeIfNeeded(to navigationRequestID: UUID) {
        guard shouldAutoAnalyzeLibrarySlimmingSeeds else { return }
        librarySlimmingSeedAnalyzeNavigationRequestID = navigationRequestID
    }

    func cancelPendingLibrarySlimmingSeedAnalyze() {
        shouldAutoAnalyzeLibrarySlimmingSeeds = false
        librarySlimmingSeedAnalyzeNavigationRequestID = nil
    }

    func consumePendingLibrarySlimmingSeedAnalyzeIfNeeded(
        navigationRequestID: UUID? = nil
    ) async {
        if let navigationRequestID {
            guard shouldAutoAnalyzeLibrarySlimmingSeeds,
                  librarySlimmingSeedAnalyzeNavigationRequestID == navigationRequestID
            else { return }
        } else {
            guard shouldAutoAnalyzeLibrarySlimmingSeeds else { return }
        }
        cancelPendingLibrarySlimmingSeedAnalyze()
        await analyzeLibrarySlimming(mode: .seeds)
    }

    func selectLibrarySlimmingWorkspaceTab(_ tab: LibrarySlimmingWorkspaceTab) {
        librarySlimmingWorkspaceTab = tab
    }

    func openLibrarySlimmingRecycleBin(for sourceID: UUID) {
        librarySlimmingRecycleSourceFilterID = sourceID
        librarySlimmingRecycleSearchText = ""
        selectLibrarySlimmingWorkspaceTab(.recycleBin)
        librarySlimmingNavigationNonce = UUID()
    }

    func clearLibrarySlimmingRecycleSourceFilter() {
        librarySlimmingRecycleSourceFilterID = nil
    }

    var librarySlimmingRecycleSourceFilterTitle: String? {
        guard let sourceID = librarySlimmingRecycleSourceFilterID else { return nil }
        return sources.first(where: { $0.id == sourceID })?.displayName ?? "指定来源"
    }

    func refreshLibrarySlimmingRecycleEntries() async {
        guard let recycle = librarySlimmingRecycle else {
            librarySlimmingRecycleEntries = []
            return
        }
        let mediaKind = selectedMediaKind
        do {
            let entries = try await Self.offMain {
                try recycle.listRecycleBinEntries()
            }
            librarySlimmingRecycleEntries = entries.filter { $0.mediaKind == mediaKind }
        } catch {
            librarySlimmingStatusMessage = "无法加载回收站：\(error.localizedDescription)"
        }
    }

    var filteredLibrarySlimmingRecycleEntries: [RecycleEntryRecord] {
        let sourceFilteredEntries: [RecycleEntryRecord]
        if let sourceID = librarySlimmingRecycleSourceFilterID {
            sourceFilteredEntries = librarySlimmingRecycleEntries.filter {
                $0.sourceID == sourceID
            }
        } else {
            sourceFilteredEntries = librarySlimmingRecycleEntries
        }
        let query = trimmedLibrarySlimmingRecycleSearchText
        guard !query.isEmpty else {
            return sourceFilteredEntries
        }
        let foldedQuery = query.folding(
            options: [.caseInsensitive, .diacriticInsensitive],
            locale: .current
        )
        return sourceFilteredEntries.filter { entry in
            guard let fileName = entry.fileName else { return false }
            return fileName.folding(
                options: [.caseInsensitive, .diacriticInsensitive],
                locale: .current
            )
            .contains(foldedQuery)
        }
    }

    var trimmedLibrarySlimmingRecycleSearchText: String {
        TagNameNormalizer.trimUnicodeWhiteSpace(librarySlimmingRecycleSearchText)
    }

    func updateLibrarySlimmingRecycleSearchText(_ text: String) {
        librarySlimmingRecycleSearchText = text
    }

    func refreshLibrarySlimmingRecycleSource(_ sourceID: UUID) async {
        guard sources.contains(where: { $0.id == sourceID && $0.state == .active }) else {
            librarySlimmingStatusMessage =
                "来源当前不可用；请先在左侧来源列表恢复访问权限。"
            return
        }
        await refreshLibrarySlimmingCatalog(
            preferredSourceIDs: [sourceID],
            reportsStatus: true,
            successMessage: "正在刷新这个来源；完成后请重新分析，再重试清理。"
        )
    }

    var skipsLibrarySlimmingMoveToRecycleConfirmation: Bool {
        librarySlimmingRecycleConfirmationPreferences.skipsMoveConfirmation
    }

    func setSkipsLibrarySlimmingMoveToRecycleConfirmation(_ skips: Bool) {
        librarySlimmingRecycleConfirmationPreferences.skipsMoveConfirmation = skips
    }

    var shouldConfirmSelectedLibrarySlimmingMoveToRecycle: Bool {
        selectedLibrarySlimmingFavoriteProtectionCount > 0
            || LibrarySlimmingMoveConfirmationPolicy.requiresConfirmation(
            assetCount: selectedLibrarySlimmingRemovalCandidateCount,
            skipsSmallMoveConfirmation: skipsLibrarySlimmingMoveToRecycleConfirmation,
            isIdenticalCleanup: false
        )
    }

    var selectedLibrarySlimmingFavoriteProtectionCount: Int {
        selectedLibrarySlimmingMemberIDs.lazy.filter {
            self.favoriteState(for: $0).isDeletionProtected
        }.count
    }

    var selectedLibrarySlimmingRemovalCandidateCount: Int {
        selectedLibrarySlimmingMemberIDs.count
            - selectedLibrarySlimmingFavoriteProtectionCount
    }

    var canPersistentlySkipSelectedLibrarySlimmingMoveConfirmation: Bool {
        selectedLibrarySlimmingFavoriteProtectionCount == 0
            && LibrarySlimmingMoveConfirmationPolicy.canPersistentlySkip(
            assetCount: selectedLibrarySlimmingRemovalCandidateCount
        )
    }

    var canMoveSelectedLibrarySlimmingMembersToRecycle: Bool {
        librarySlimmingMoveToRecycleDisabledReason == nil
    }

    var librarySlimmingIdenticalGroupCount: Int {
        actionablePendingLibrarySlimmingClusters.filter {
            $0.kind == .byteIdentical
                || (selectedMediaKind == .image
                    && $0.kind == .perceptualDuplicate
                    && $0.cluster.score == 1)
        }.count
    }

    private var actionablePendingLibrarySlimmingClusters:
        [LibrarySlimmingClusterPresentation]
    {
        librarySlimmingClusters.filter {
            librarySlimmingClusterReviewDispositions[$0.id] == nil
                && !$0.isHistoricalProcessedRecord
                && ($0.isSeedOnlyResult || $0.memberAssetIDs.count >= 2)
        }
    }

    var isRunningLibrarySlimmingIdenticalCleanup: Bool {
        librarySlimmingIdenticalCleanupExecutionProgress != nil
    }

    var canPrepareLibrarySlimmingIdenticalCleanup: Bool {
        librarySlimmingIdenticalCleanupDisabledReason == nil
    }

    var librarySlimmingIdenticalCleanupDisabledReason: String? {
        if !supportsLibrarySlimmingRecycle {
            return "回收站服务未就绪"
        }
        if librarySlimmingIdenticalGroupCount == 0 {
            return "当前分析结果中没有完全相同或视觉匹配 100% 的分组"
        }
        if isPreparingLibrarySlimmingIdenticalCleanup {
            return "正在计算清理方案…"
        }
        if isAnalyzingLibrarySlimming {
            return "请先等待当前分析完成或暂停"
        }
        if isCatalogScanning {
            return "请先等待照片来源刷新完成"
        }
        if isInitializingSourceSimilarityIndex {
            return "请先等待来源索引初始化完成"
        }
        if isMutatingLibrarySlimmingRecycle {
            return "正在处理删除或回收…"
        }
        return nil
    }

    var librarySlimmingMoveToRecycleDisabledReason: String? {
        if !supportsLibrarySlimmingRecycle {
            return "回收站服务未就绪"
        }
        if isMutatingLibrarySlimmingRecycle {
            return "正在处理删除或回收…"
        }
        if selectedLibrarySlimmingMemberIDs.isEmpty {
            return "请先选择要删除或回收的照片"
        }
        if selectedLibrarySlimmingRemovalCandidateCount == 0 {
            return "所选项目均有红心保护；请先取消红心再删除或回收"
        }
        return nil
    }

    func moveSelectedLibrarySlimmingMembersToRecycle() async {
        guard canMoveSelectedLibrarySlimmingMembersToRecycle,
              !selectedLibrarySlimmingMemberIDs.isEmpty
        else { return }
        await moveLibrarySlimmingAssetsToRecycle(
            Array(selectedLibrarySlimmingMemberIDs),
            identicalCleanupPlan: nil,
            removalMode: .recoverableRecycle
        )
    }

    func deleteSelectedLibrarySlimmingMembersImmediately() async {
        guard canMoveSelectedLibrarySlimmingMembersToRecycle,
              !selectedLibrarySlimmingMemberIDs.isEmpty
        else { return }
        await moveLibrarySlimmingAssetsToRecycle(
            Array(selectedLibrarySlimmingMemberIDs),
            identicalCleanupPlan: nil,
            removalMode: .releaseSourceSpace
        )
    }

    func deleteSelectedAssetsImmediately() async {
        guard canDeleteSelectedAssetsImmediately else { return }
        let assetIDs = selectedAssetIDs.sorted {
            $0.uuidString.lowercased() < $1.uuidString.lowercased()
        }
        let singlePhotoAssetID = isSinglePhotoPresented ? primarySelectedAssetID : nil
        let singlePhotoReplacementAssetID = singlePhotoAssetID.flatMap {
            replacementSinglePhotoAssetID(afterRemoving: $0)
        }
        await moveLibrarySlimmingAssetsToRecycle(
            assetIDs,
            identicalCleanupPlan: nil,
            removalMode: .releaseSourceSpace
        )
        guard let singlePhotoAssetID,
              !displayedAssetIDsInGridOrder.contains(singlePhotoAssetID),
              let singlePhotoReplacementAssetID,
              displayedAssetIDsInGridOrder.contains(singlePhotoReplacementAssetID)
        else { return }
        if reviewMode != nil,
           let reviewItem = reviewQueueItems.first(where: {
               $0.assetID == singlePhotoReplacementAssetID
           })
        {
            await selectReviewItem(reviewItem.id)
        } else {
            await selectAsset(singlePhotoReplacementAssetID)
        }
        isSinglePhotoPresented = true
    }

    private func replacementSinglePhotoAssetID(afterRemoving assetID: UUID) -> UUID? {
        let orderedAssetIDs = displayedAssetIDsInGridOrder
        guard let removedIndex = orderedAssetIDs.firstIndex(of: assetID) else {
            return nil
        }
        if removedIndex + 1 < orderedAssetIDs.count {
            return orderedAssetIDs[removedIndex + 1]
        }
        guard removedIndex > 0 else { return nil }
        return orderedAssetIDs[removedIndex - 1]
    }

    func prepareLibrarySlimmingIdenticalCleanup()
        async -> LibrarySlimmingIdenticalCleanupPlan?
    {
        guard canPrepareLibrarySlimmingIdenticalCleanup,
              let recycle = librarySlimmingRecycle
        else { return nil }
        isPreparingLibrarySlimmingIdenticalCleanup = true
        librarySlimmingRecycleActionMessage = nil
        librarySlimmingIdenticalCleanupPostDeleteReport = nil
        defer { isPreparingLibrarySlimmingIdenticalCleanup = false }
        do {
            let clusters = actionablePendingLibrarySlimmingClusters.map(\.cluster)
            let plan = try await Self.offMain {
                try recycle.makeIdenticalCleanupPlan(clusters: clusters)
            }
            guard !plan.isEmpty else {
                let skipped = plan.skippedGroupCount > 0
                    ? "；另有 \(plan.skippedGroupCount) 组因来源状态变化已跳过"
                    : ""
                let message = "当前没有可安全一键清理的重复照片\(skipped)"
                librarySlimmingStatusMessage = message
                librarySlimmingRecycleActionMessage = message
                return nil
            }
            return plan
        } catch {
            let message = "无法生成一键清理方案：\(error.localizedDescription)"
            librarySlimmingStatusMessage = message
            librarySlimmingRecycleActionMessage = message
            return nil
        }
    }

    func moveLibrarySlimmingIdenticalRedundancyToRecycle(
        plan: LibrarySlimmingIdenticalCleanupPlan
    ) async {
        await removeLibrarySlimmingIdenticalRedundancy(
            plan: plan,
            removalMode: .recoverableRecycle
        )
    }

    func deleteLibrarySlimmingIdenticalRedundancyImmediately(
        plan: LibrarySlimmingIdenticalCleanupPlan
    ) async {
        await removeLibrarySlimmingIdenticalRedundancy(
            plan: plan,
            removalMode: .releaseSourceSpace
        )
    }

    private func removeLibrarySlimmingIdenticalRedundancy(
        plan: LibrarySlimmingIdenticalCleanupPlan,
        removalMode: LibrarySlimmingRemovalMode
    ) async {
        guard !plan.isEmpty,
              canPrepareLibrarySlimmingIdenticalCleanup,
              !isRunningLibrarySlimmingIdenticalCleanup,
              !isMutatingLibrarySlimmingRecycle,
              let recycle = librarySlimmingRecycle
        else { return }
        let executionID = UUID()
        librarySlimmingIdenticalCleanupExecutionID = executionID
        librarySlimmingIdenticalCleanupExecutionProgress =
            LibrarySlimmingIdenticalCleanupExecutionProgress(
                phase: .validatingPlan,
                completedAssetCount: 0,
                totalAssetCount: plan.assetIDsToRecycle.count
            )
        isMutatingLibrarySlimmingRecycle = true
        defer {
            isMutatingLibrarySlimmingRecycle = false
            finishLibrarySlimmingIdenticalCleanupExecution(executionID: executionID)
        }
        do {
            let clusters = actionablePendingLibrarySlimmingClusters.map(\.cluster)
            let refreshedPlan = try await Self.offMain {
                try recycle.makeIdenticalCleanupPlan(clusters: clusters)
            }
            guard refreshedPlan == plan else {
                let message = "分析结果或来源状态已变化，请重新预览一键清理方案。"
                librarySlimmingStatusMessage = message
                librarySlimmingRecycleActionMessage = message
                return
            }
        } catch {
            let message = "无法复核一键清理方案：\(error.localizedDescription)"
            librarySlimmingStatusMessage = message
            librarySlimmingRecycleActionMessage = message
            return
        }
        await moveLibrarySlimmingAssetsToRecycle(
            plan.assetIDsToRecycle,
            identicalCleanupPlan: plan,
            removalMode: removalMode,
            mutationStateAlreadyHeld: true
        )
    }

    func dismissLibrarySlimmingIdenticalCleanupPostDeleteReport() {
        librarySlimmingIdenticalCleanupPostDeleteReport = nil
    }

    private func moveLibrarySlimmingAssetsToRecycle(
        _ requestedAssetIDs: [UUID],
        identicalCleanupPlan: LibrarySlimmingIdenticalCleanupPlan?,
        removalMode: LibrarySlimmingRemovalMode,
        mutationStateAlreadyHeld: Bool = false
    ) async {
        guard !requestedAssetIDs.isEmpty,
              let recycle = librarySlimmingRecycle
        else { return }
        var removalAssetIDs = requestedAssetIDs
        var protectedFavoriteCount = 0
        if identicalCleanupPlan == nil {
            guard await refreshFavoriteStatesForRemoval(assetIDs: requestedAssetIDs) else {
                return
            }
            let protectedAssetIDs = Set(requestedAssetIDs.filter {
                favoriteState(for: $0).isDeletionProtected
            })
            protectedFavoriteCount = protectedAssetIDs.count
            removalAssetIDs.removeAll { protectedAssetIDs.contains($0) }
            guard !removalAssetIDs.isEmpty else {
                let message = librarySlimmingFavoriteRetentionMessage(
                    count: protectedFavoriteCount
                )
                librarySlimmingStatusMessage = message
                librarySlimmingRecycleActionMessage = message
                return
            }
        }
        let assetIDs = removalAssetIDs
        if mutationStateAlreadyHeld {
            guard isMutatingLibrarySlimmingRecycle else { return }
        } else {
            guard !isMutatingLibrarySlimmingRecycle else { return }
            isMutatingLibrarySlimmingRecycle = true
        }
        let pendingAssetIDs = Set(assetIDs)
        keepsFastDeleteMembersVisible = removalMode == .releaseSourceSpace
        let optimisticSnapshot = beginOptimisticLibrarySlimmingRecycle(
            assetIDs: pendingAssetIDs
        )
        librarySlimmingRecyclePendingAssetIDs.formUnion(pendingAssetIDs)
        librarySlimmingRecycleActionMessage = nil
        librarySlimmingStatusMessage = removalMode == .releaseSourceSpace
            ? "正在核验并删除所选照片，完成后将从结果中移除…"
            : "已从结果中隐藏，正在等待后台磁盘任务暂停…"
        await suspendBackgroundThumbnailWorkForRecycle()
        defer {
            librarySlimmingRecyclePendingAssetIDs.subtract(pendingAssetIDs)
            keepsFastDeleteMembersVisible = false
            resumeBackgroundThumbnailWorkAfterRecycle()
            if !mutationStateAlreadyHeld {
                isMutatingLibrarySlimmingRecycle = false
            }
        }
        do {
            let cleanupExecutionID = identicalCleanupPlan == nil
                ? nil
                : librarySlimmingIdenticalCleanupExecutionID
            let totalAssetCount = assetIDs.count
            if let cleanupExecutionID {
                setLibrarySlimmingIdenticalCleanupExecutionPhase(
                    .recyclingAssets,
                    completedAssetCount: 0,
                    totalAssetCount: totalAssetCount,
                    executionID: cleanupExecutionID
                )
            }
            let initialProgressHandler = makeLibrarySlimmingRecycleProgressHandler(
                executionID: cleanupExecutionID,
                baseCompletedAssetCount: 0,
                overallTotalAssetCount: totalAssetCount,
                removalMode: removalMode
            )
            var outcome = try await Self.offMain {
                try LibrarySlimmingRemovalExecutor.perform(
                    recycle: recycle,
                    assetIDs: assetIDs,
                    identicalCleanupPlan: identicalCleanupPlan,
                    removalMode: removalMode,
                    onProgress: initialProgressHandler
                )
            }
            if !outcome.authorizationRequiredSourceIDs.isEmpty,
               let mutationAuthorization = librarySlimmingMutationAuthorization
            {
                if let cleanupExecutionID {
                    setLibrarySlimmingIdenticalCleanupExecutionPhase(
                        .requestingAuthorization,
                        totalAssetCount: totalAssetCount,
                        executionID: cleanupExecutionID
                    )
                }
                librarySlimmingStatusMessage = "请在系统文件夹窗口中确认来源写入权限…"
                librarySlimmingRecycleActionMessage = librarySlimmingStatusMessage
                NSApp?.activate(ignoringOtherApps: true)
                var authorizedAtLeastOneSource = false
                for sourceID in outcome.authorizationRequiredSourceIDs {
                    do {
                        if case .authorized = try await mutationAuthorization.authorizeMutation(
                            sourceID: sourceID
                        ) {
                            authorizedAtLeastOneSource = true
                        }
                    } catch {
                        continue
                    }
                }
                if authorizedAtLeastOneSource, !outcome.authorizationRequiredAssetIDs.isEmpty {
                    let retryAssetIDs = outcome.authorizationRequiredAssetIDs
                    let baseCompletedAssetCount = identicalCleanupPlan == nil
                        ? completedLibrarySlimmingRecycleAssetCount(
                            totalAssetCount: totalAssetCount,
                            outcome: outcome
                        )
                        : 0
                    if let cleanupExecutionID {
                        setLibrarySlimmingIdenticalCleanupExecutionPhase(
                            .recyclingAssets,
                            completedAssetCount: baseCompletedAssetCount,
                            totalAssetCount: totalAssetCount,
                            executionID: cleanupExecutionID
                        )
                    }
                    let retryProgressHandler = makeLibrarySlimmingRecycleProgressHandler(
                        executionID: cleanupExecutionID,
                        baseCompletedAssetCount: baseCompletedAssetCount,
                        overallTotalAssetCount: totalAssetCount,
                        removalMode: removalMode
                    )
                    let retry = try await Self.offMain {
                        try LibrarySlimmingRemovalExecutor.perform(
                            recycle: recycle,
                            assetIDs: retryAssetIDs,
                            identicalCleanupPlan: identicalCleanupPlan,
                            removalMode: removalMode,
                            onProgress: retryProgressHandler
                        )
                    }
                    if identicalCleanupPlan != nil {
                        outcome = retry
                    } else {
                        LibrarySlimmingRemovalOutcomeMerger.merge(
                            retry,
                            into: &outcome,
                            replacingFailuresFor: retryAssetIDs,
                            authorizationGate: .folderMutation
                        )
                    }
                }
            }
            if !outcome.authorizationDeniedPhotosAssetIDs.isEmpty,
               let photosLibraryMutation
            {
                if let cleanupExecutionID {
                    setLibrarySlimmingIdenticalCleanupExecutionPhase(
                        .requestingAuthorization,
                        totalAssetCount: totalAssetCount,
                        executionID: cleanupExecutionID
                    )
                }
                librarySlimmingStatusMessage = "请在系统对话框中允许 ImageAll 访问照片库…"
                librarySlimmingRecycleActionMessage = librarySlimmingStatusMessage
                NSApp?.activate(ignoringOtherApps: true)
                let auth = await photosLibraryMutation.requestAuthorization()
                if auth == .authorized {
                    let retryAssetIDs = outcome.authorizationDeniedPhotosAssetIDs
                    let baseCompletedAssetCount = identicalCleanupPlan == nil
                        ? completedLibrarySlimmingRecycleAssetCount(
                            totalAssetCount: totalAssetCount,
                            outcome: outcome
                        )
                        : 0
                    if let cleanupExecutionID {
                        setLibrarySlimmingIdenticalCleanupExecutionPhase(
                            .recyclingAssets,
                            completedAssetCount: baseCompletedAssetCount,
                            totalAssetCount: totalAssetCount,
                            executionID: cleanupExecutionID
                        )
                    }
                    let retryProgressHandler = makeLibrarySlimmingRecycleProgressHandler(
                        executionID: cleanupExecutionID,
                        baseCompletedAssetCount: baseCompletedAssetCount,
                        overallTotalAssetCount: totalAssetCount,
                        removalMode: removalMode
                    )
                    let retry = try await Self.offMain {
                        try LibrarySlimmingRemovalExecutor.perform(
                            recycle: recycle,
                            assetIDs: retryAssetIDs,
                            identicalCleanupPlan: identicalCleanupPlan,
                            removalMode: removalMode,
                            onProgress: retryProgressHandler
                        )
                    }
                    if identicalCleanupPlan != nil {
                        outcome = retry
                    } else {
                        LibrarySlimmingRemovalOutcomeMerger.merge(
                            retry,
                            into: &outcome,
                            replacingFailuresFor: retryAssetIDs,
                            authorizationGate: .photosLibrary
                        )
                    }
                }
            }
            if let cleanupExecutionID {
                setLibrarySlimmingIdenticalCleanupExecutionPhase(
                    .refreshingState,
                    totalAssetCount: totalAssetCount,
                    executionID: cleanupExecutionID
                )
            }
            let recycled = try await Self.offMain {
                try recycle.slimmingHiddenAssetIDs(from: assetIDs)
            }
            noteLibrarySlimmingCatalogMutation(assetIDs: recycled)
            invalidateRecycledAssetsInActiveWorkspace(recycled)
            settleOptimisticLibrarySlimmingRecycle(
                snapshot: optimisticSnapshot,
                recycledAssetIDs: recycled
            )
            var parts: [String] = []
            if let identicalCleanupPlan {
                let completedGroups = identicalCleanupPlan.decisions.filter { decision in
                    Set(decision.assetIDsToRecycle).isSubset(of: recycled)
                }.count
                if completedGroups == identicalCleanupPlan.groupCount {
                    parts.append("已清理 \(completedGroups) 组重复照片")
                } else if completedGroups > 0 {
                    parts.append(
                        "已清理 \(completedGroups)/\(identicalCleanupPlan.groupCount) 组重复照片"
                    )
                }
            }
            if !outcome.recycledEntryIDs.isEmpty {
                let title = removalMode == .releaseSourceSpace
                    ? "已移入系统最近删除"
                    : "已移入可恢复回收站"
                parts.append("\(title) \(outcome.recycledEntryIDs.count) 张")
            }
            if !outcome.permanentlyDeletedAssetIDs.isEmpty {
                parts.append(
                    "已永久删除 \(outcome.permanentlyDeletedAssetIDs.count) 张，来源空间已可回收"
                )
            }
            if !outcome.durabilityPendingAssetIDs.isEmpty {
                parts.append(
                    "已提交快速删除 \(outcome.durabilityPendingAssetIDs.count) 张，等待后台确认磁盘状态"
                )
            }
            if protectedFavoriteCount > 0 {
                parts.append(
                    librarySlimmingFavoriteRetentionMessage(
                        count: protectedFavoriteCount
                    )
                )
            }
            if !outcome.authorizationDeniedPhotosAssetIDs.isEmpty {
                parts.append(
                    "Photos 未授权 \(outcome.authorizationDeniedPhotosAssetIDs.count) 张，请在系统设置中允许 ImageAll 访问照片库"
                )
            }
            if !outcome.authorizationRequiredSourceIDs.isEmpty {
                parts.append("部分来源需要写入授权")
            }
            if !outcome.failedAssetIDs.isEmpty {
                if outcome.hasOnlySourceChangedFailures,
                   outcome.recycledEntryIDs.isEmpty,
                   outcome.permanentlyDeletedAssetIDs.isEmpty,
                   outcome.authorizationRequiredSourceIDs.isEmpty,
                   outcome.authorizationDeniedPhotosAssetIDs.isEmpty,
                   outcome.mutationAuthorizationInvalidAssetIDs.isEmpty,
                   outcome.photosMutationFailedAssetIDs.isEmpty
                {
                    parts.append(
                        removalMode == .releaseSourceSpace
                            ? "未删除 \(outcome.failedAssetIDs.count) 张，照片已保留（文件校验未通过；请刷新该来源后重试）"
                            : "失败 \(outcome.failedAssetIDs.count) 张（来源已变化；请立即刷新照片来源，等待完成后重新分析，再重试）"
                    )
                } else if outcome.hasOnlyMutationAuthorizationInvalidFailures,
                   outcome.recycledEntryIDs.isEmpty,
                   outcome.permanentlyDeletedAssetIDs.isEmpty,
                   outcome.authorizationRequiredSourceIDs.isEmpty,
                   outcome.authorizationDeniedPhotosAssetIDs.isEmpty,
                   outcome.photosMutationFailedAssetIDs.isEmpty,
                   outcome.sourceChangedAssetIDs.isEmpty
                {
                    parts.append(
                        "失败 \(outcome.failedAssetIDs.count) 张（已有来源权限不可用；请从左侧来源菜单更新回收权限后重试）"
                    )
                } else if outcome.hasOnlyPhotosMutationFailures,
                          outcome.mutationAuthorizationInvalidAssetIDs.isEmpty,
                          outcome.authorizationRequiredSourceIDs.isEmpty,
                          outcome.authorizationDeniedPhotosAssetIDs.isEmpty,
                          outcome.sourceChangedAssetIDs.isEmpty
                {
                    parts.append(photosMutationFailureMessage(for: outcome))
                } else {
                    parts.append("失败 \(outcome.failedAssetIDs.count) 张")
                }
            }
            let message = parts.isEmpty ? "未处理任何照片" : parts.joined(separator: " · ")
            librarySlimmingStatusMessage = message
            librarySlimmingRecycleActionMessage = message
            if !mutationStateAlreadyHeld {
                isMutatingLibrarySlimmingRecycle = false
            }
            await refreshLibrarySlimmingRecycleEntries()
            noteLibrarySlimmingCatalogMutation(assetIDs: recycled)
            if let identicalCleanupPlan {
                if let cleanupExecutionID {
                    setLibrarySlimmingIdenticalCleanupExecutionPhase(
                        .verifyingResult,
                        totalAssetCount: totalAssetCount,
                        executionID: cleanupExecutionID
                    )
                }
                await verifyLibrarySlimmingIdenticalCleanupAfterDeletion(
                    plan: identicalCleanupPlan,
                    recycle: recycle,
                    removalMode: removalMode
                )
            }
            _ = try? await Self.offMain {
                try recycle.enqueuePurgeExpired()
            }
            if removalMode == .releaseSourceSpace,
               !outcome.permanentlyDeletedAssetIDs.isEmpty
                || !outcome.durabilityPendingAssetIDs.isEmpty
            {
                let cleanupNowMs = Int64(Date().timeIntervalSince1970 * 1_000)
                Task(priority: .utility) {
                    try? await CatalogBlockingExecutor.shared.run(priority: .utility) {
                        _ = try? recycle.recoverInterruptedOperations()
                        _ = try? recycle.purgeExpired(nowMs: cleanupNowMs)
                    }
                }
            }
        } catch {
            settleOptimisticLibrarySlimmingRecycle(
                snapshot: optimisticSnapshot,
                recycledAssetIDs: []
            )
            let action = removalMode == .releaseSourceSpace
                ? "快速删除"
                : "移入可恢复回收站"
            let message = "\(action)失败：\(error.localizedDescription)"
            librarySlimmingStatusMessage = message
            librarySlimmingRecycleActionMessage = message
            if let identicalCleanupPlan {
                if let executionID = librarySlimmingIdenticalCleanupExecutionID {
                    setLibrarySlimmingIdenticalCleanupExecutionPhase(
                        .verifyingResult,
                        totalAssetCount: assetIDs.count,
                        executionID: executionID
                    )
                }
                await verifyLibrarySlimmingIdenticalCleanupAfterDeletion(
                    plan: identicalCleanupPlan,
                    recycle: recycle,
                    removalMode: removalMode
                )
            }
        }
    }

    private func refreshFavoriteStatesForRemoval(assetIDs: [UUID]) async -> Bool {
        let requestedAssetIDs = Set(assetIDs)
        let service = service
        do {
            let refreshed = try await Self.offMain(priority: .utility) {
                try service.fetchFavoriteStates(assetIDs: Array(requestedAssetIDs))
            }
            guard requestedAssetIDs.isSubset(of: refreshed.keys) else {
                let message = "无法核验红心保护，未删除或回收任何项目"
                favoriteStatusMessage = message
                librarySlimmingStatusMessage = message
                librarySlimmingRecycleActionMessage = message
                return false
            }
            mergeFavoriteStates(refreshed)
            return true
        } catch {
            let message = "无法核验红心保护，未删除或回收任何项目"
            favoriteStatusMessage = message
            librarySlimmingStatusMessage = message
            librarySlimmingRecycleActionMessage = message
            return false
        }
    }

    private func librarySlimmingFavoriteRetentionMessage(count: Int) -> String {
        selectedMediaKind == .video
            ? "已保留 \(count) 个红心视频"
            : "已保留 \(count) 张红心照片"
    }

    private func setLibrarySlimmingIdenticalCleanupExecutionPhase(
        _ phase: LibrarySlimmingIdenticalCleanupExecutionProgress.Phase,
        completedAssetCount: Int = 0,
        totalAssetCount: Int,
        executionID: UUID
    ) {
        guard librarySlimmingIdenticalCleanupExecutionID == executionID else { return }
        librarySlimmingIdenticalCleanupExecutionProgress =
            LibrarySlimmingIdenticalCleanupExecutionProgress(
                phase: phase,
                completedAssetCount: min(
                    max(0, completedAssetCount),
                    max(0, totalAssetCount)
                ),
                totalAssetCount: max(0, totalAssetCount)
            )
    }

    private func makeLibrarySlimmingRecycleProgressHandler(
        executionID: UUID?,
        baseCompletedAssetCount: Int,
        overallTotalAssetCount: Int,
        removalMode: LibrarySlimmingRemovalMode
    ) -> LibrarySlimmingRecycleMoveProgressHandler {
        { [weak self] progress in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let completed = min(
                    overallTotalAssetCount,
                    baseCompletedAssetCount + progress.completedAssetCount
                )
                if let executionID {
                    guard self.librarySlimmingIdenticalCleanupExecutionID == executionID,
                          self.librarySlimmingIdenticalCleanupExecutionProgress?.phase
                            == .recyclingAssets
                    else { return }
                    self.setLibrarySlimmingIdenticalCleanupExecutionPhase(
                        .recyclingAssets,
                        completedAssetCount: completed,
                        totalAssetCount: overallTotalAssetCount,
                        executionID: executionID
                    )
                } else if self.isMutatingLibrarySlimmingRecycle {
                    self.librarySlimmingStatusMessage = self.librarySlimmingRecycleProgressMessage(
                        progress,
                        completedAssetCount: completed,
                        totalAssetCount: overallTotalAssetCount,
                        removalMode: removalMode
                    )
                }
            }
        }
    }

    private func beginOptimisticLibrarySlimmingRecycle(
        assetIDs: Set<UUID>
    ) -> LibrarySlimmingOptimisticRecycleSnapshot {
        let snapshot = LibrarySlimmingOptimisticRecycleSnapshot(
            clusters: librarySlimmingClusters,
            selectedClusterID: selectedLibrarySlimmingClusterID,
            selectedMemberIDs: selectedLibrarySlimmingMemberIDs,
            selectionAnchorID: librarySlimmingSelectionAnchorID,
            previewAssetID: librarySlimmingPreviewAssetID,
            attemptedAssetIDs: assetIDs
        )
        // A fast-delete request is not a committed deletion. Keep its cards and
        // selection stable until the service confirms the outcome.
        guard !keepsFastDeleteMembersVisible else { return snapshot }
        librarySlimmingClusters = filterLibrarySlimmingClustersRemoving(
            assetIDs: assetIDs,
            from: librarySlimmingClusters
        )
        selectedLibrarySlimmingMemberIDs.subtract(assetIDs)
        if let anchorID = librarySlimmingSelectionAnchorID,
           assetIDs.contains(anchorID)
        {
            librarySlimmingSelectionAnchorID = nil
        }
        if let selected = selectedLibrarySlimmingClusterID,
           !librarySlimmingClusters.contains(where: { $0.id == selected })
        {
            selectedLibrarySlimmingClusterID = Self.nearestRemainingLibrarySlimmingClusterID(
                afterRemoving: selected,
                from: snapshot.clusters,
                remainingClusters: librarySlimmingClusters
            )
            selectedLibrarySlimmingMemberIDs = []
            librarySlimmingSelectionAnchorID = nil
        }
        updateLibrarySlimmingPreviewAfterRecycle(
            snapshot: snapshot,
            remainingClusters: librarySlimmingClusters
        )
        refreshSelectedLibrarySlimmingMemberSources()
        return snapshot
    }

    private func settleOptimisticLibrarySlimmingRecycle(
        snapshot: LibrarySlimmingOptimisticRecycleSnapshot,
        recycledAssetIDs: Set<UUID>
    ) {
        if keepsFastDeleteMembersVisible {
            // Once the outcome is known, later async refreshes must use durable
            // visibility, not the temporary keep-visible exception.
            librarySlimmingRecyclePendingAssetIDs.subtract(snapshot.attemptedAssetIDs)
            keepsFastDeleteMembersVisible = false
        }
        let failedAssetIDs = snapshot.attemptedAssetIDs.subtracting(recycledAssetIDs)
        librarySlimmingClusters = snapshot.clusters.compactMap { cluster in
            let remaining = cluster.memberAssetIDs.filter { !recycledAssetIDs.contains($0) }
            let minimumMemberCount = cluster.isSeedOnlyResult ? 1 : 2
            // A failed optimistic item must visibly return even when it was the
            // only selected seed or the only member left after a partial move.
            return cluster.retainingMemberAssetIDs(
                remaining,
                allowBelowMinimum: remaining.count < minimumMemberCount
                    && !failedAssetIDs.isDisjoint(with: remaining)
            )
        }
        if let previous = snapshot.selectedClusterID,
           let restoredCluster = librarySlimmingClusters.first(where: { $0.id == previous })
        {
            selectedLibrarySlimmingClusterID = previous
            selectedLibrarySlimmingMemberIDs = snapshot.selectedMemberIDs
                .subtracting(recycledAssetIDs)
                .intersection(restoredCluster.memberAssetIDs)
            if let anchor = snapshot.selectionAnchorID,
               !recycledAssetIDs.contains(anchor),
               restoredCluster.memberAssetIDs.contains(anchor)
            {
                librarySlimmingSelectionAnchorID = anchor
            } else {
                librarySlimmingSelectionAnchorID = nil
            }
        } else {
            selectedLibrarySlimmingClusterID = Self.nearestRemainingLibrarySlimmingClusterID(
                afterRemoving: snapshot.selectedClusterID,
                from: snapshot.clusters,
                remainingClusters: librarySlimmingClusters
            )
            selectedLibrarySlimmingMemberIDs = []
            librarySlimmingSelectionAnchorID = nil
        }
        updateLibrarySlimmingPreviewAfterRecycle(
            snapshot: snapshot,
            remainingClusters: librarySlimmingClusters
        )
        refreshSelectedLibrarySlimmingMemberSources()
    }

    private func updateLibrarySlimmingPreviewAfterRecycle(
        snapshot: LibrarySlimmingOptimisticRecycleSnapshot,
        remainingClusters: [LibrarySlimmingClusterPresentation]
    ) {
        guard let previewAssetID = snapshot.previewAssetID else { return }
        let replacement = Self.replacementLibrarySlimmingPreviewAssetID(
            previewAssetID: previewAssetID,
            selectedClusterID: snapshot.selectedClusterID,
            previousClusters: snapshot.clusters,
            remainingClusters: remainingClusters
        )
        librarySlimmingPreviewAssetID = replacement
        if let replacement {
            selectedLibrarySlimmingMemberIDs = [replacement]
            librarySlimmingSelectionAnchorID = replacement
        }
    }

    private static func replacementLibrarySlimmingPreviewAssetID(
        previewAssetID: UUID,
        selectedClusterID: UUID?,
        previousClusters: [LibrarySlimmingClusterPresentation],
        remainingClusters: [LibrarySlimmingClusterPresentation]
    ) -> UUID? {
        guard let selectedClusterID,
              let previousCluster = previousClusters.first(where: {
                  $0.id == selectedClusterID
              }),
              let remainingCluster = remainingClusters.first(where: {
                  $0.id == selectedClusterID
              })
        else { return nil }
        if remainingCluster.memberAssetIDs.contains(previewAssetID) {
            return previewAssetID
        }
        guard let previousIndex = previousCluster.memberAssetIDs.firstIndex(
            of: previewAssetID
        ) else { return nil }

        let remainingMemberIDs = Set(remainingCluster.memberAssetIDs)
        if let next = previousCluster.memberAssetIDs
            .dropFirst(previousIndex + 1)
            .first(where: { remainingMemberIDs.contains($0) })
        {
            return next
        }
        return previousCluster.memberAssetIDs
            .prefix(previousIndex)
            .reversed()
            .first(where: { remainingMemberIDs.contains($0) })
    }

    private static func nearestRemainingLibrarySlimmingClusterID(
        afterRemoving selectedClusterID: UUID?,
        from previousClusters: [LibrarySlimmingClusterPresentation],
        remainingClusters: [LibrarySlimmingClusterPresentation]
    ) -> UUID? {
        guard !remainingClusters.isEmpty else { return nil }
        guard let selectedClusterID else { return remainingClusters.first?.id }
        if remainingClusters.contains(where: { $0.id == selectedClusterID }) {
            return selectedClusterID
        }
        guard let selectedIndex = previousClusters.firstIndex(where: {
            $0.id == selectedClusterID
        }) else {
            return remainingClusters.first?.id
        }

        let remainingIDs = Set(remainingClusters.map(\.id))
        if let next = previousClusters.dropFirst(selectedIndex + 1).first(where: {
            remainingIDs.contains($0.id)
        }) {
            return next.id
        }
        return previousClusters.prefix(selectedIndex).reversed().first(where: {
            remainingIDs.contains($0.id)
        })?.id
    }

    private func librarySlimmingRecycleProgressMessage(
        _ progress: LibrarySlimmingRecycleMoveProgress,
        completedAssetCount: Int,
        totalAssetCount: Int,
        removalMode: LibrarySlimmingRemovalMode
    ) -> String {
        let count = "\(completedAssetCount)/\(totalAssetCount)"
        let bytes: String
        if progress.totalFileBytes > 0 {
            bytes = " · \(ByteCountFormatter.string(fromByteCount: progress.copiedBytes, countStyle: .file))/\(ByteCountFormatter.string(fromByteCount: progress.totalFileBytes, countStyle: .file))"
        } else {
            bytes = ""
        }
        if removalMode == .releaseSourceSpace {
            return switch progress.phase {
            case .waitingForBackgroundIO:
                "等待后台磁盘任务暂停…\(count)"
            case .preparing:
                "快速清理中：正在核对删除范围…\(count)"
            case .verifyingSource:
                "快速清理中：正在确认原文件身份…\(count)"
            case .deletingSource:
                "快速清理中：正在释放来源空间…\(count)"
            case .syncingSourceDirectory:
                "快速清理中：正在同步来源目录…\(count)"
            case .photosSystemMutation:
                "等待系统照片服务移入“最近删除”…\(count)"
            case .completedAsset:
                "快速清理中：已完成 \(count)"
            case .copying, .syncingDestination, .verifyingDestination:
                "快速清理中：正在处理…\(count)"
            }
        }
        return switch progress.phase {
        case .waitingForBackgroundIO:
            "等待后台磁盘任务暂停…\(count)"
        case .preparing:
            "后台安全转移中：正在准备…\(count)"
        case .copying:
            "后台安全转移中：正在复制…\(count)\(bytes)"
        case .syncingDestination:
            "后台安全转移中：正在同步目标文件…\(count)\(bytes)"
        case .verifyingDestination:
            "后台安全转移中：正在校验目标文件…\(count)\(bytes)"
        case .verifyingSource:
            "后台安全转移中：正在复核源文件…\(count)\(bytes)"
        case .deletingSource:
            "后台安全转移中：正在移除源文件…\(count)\(bytes)"
        case .syncingSourceDirectory:
            "后台安全转移中：正在同步源目录…\(count)\(bytes)"
        case .photosSystemMutation:
            "等待系统照片服务移入“最近删除”…\(count)"
        case .completedAsset:
            "后台安全转移中：已完成 \(count)\(bytes)"
        }
    }

    private func photosMutationFailureMessage(
        for outcome: LibrarySlimmingRecycleMoveOutcome
    ) -> String {
        let count = outcome.failedAssetIDs.count
        let categories = outcome.photosMutationFailureCategories
        if !categories.isEmpty,
           categories.allSatisfy({ $0 == .userCancelled })
        {
            return "失败 \(count) 张（已取消系统删除确认，照片未移动）"
        }
        if categories.contains(.authorization) {
            return "失败 \(count) 张（系统拒绝照片写入；请在系统设置中允许 ImageAll 完全访问照片库后重试）"
        }
        if categories.contains(.libraryUnavailable) {
            return "失败 \(count) 张（系统照片库暂不可用；请打开「照片」App，确认系统图库已载入后重试）"
        }
        if categories.contains(.unsupported) {
            return "失败 \(count) 张（当前照片或系统不支持这次删除请求；请刷新来源后重试）"
        }
        let diagnosticCodes = Array(Set(outcome.photosMutationFailureCodes)).sorted()
        let diagnostic = diagnosticCodes.isEmpty
            ? ""
            : "；诊断码 \(diagnosticCodes.joined(separator: ", "))"
        return "失败 \(count) 张（系统照片服务未完成操作，照片仍保留；请重试，若持续失败请打开「照片」App确认系统图库可用\(diagnostic)）"
    }

    private func completedLibrarySlimmingRecycleAssetCount(
        totalAssetCount: Int,
        outcome: LibrarySlimmingRecycleMoveOutcome
    ) -> Int {
        let retryableAssetIDs = Set(outcome.authorizationRequiredAssetIDs)
            .union(outcome.authorizationDeniedPhotosAssetIDs)
        return max(0, totalAssetCount - retryableAssetIDs.count)
    }

    private func finishLibrarySlimmingIdenticalCleanupExecution(executionID: UUID) {
        guard librarySlimmingIdenticalCleanupExecutionID == executionID else { return }
        librarySlimmingIdenticalCleanupExecutionProgress = nil
        librarySlimmingIdenticalCleanupExecutionID = nil
    }

    private func verifyLibrarySlimmingIdenticalCleanupAfterDeletion(
        plan: LibrarySlimmingIdenticalCleanupPlan,
        recycle: any LibrarySlimmingRecyclePort,
        removalMode: LibrarySlimmingRemovalMode
    ) async {
        let countUnit = selectedMediaKind == .video ? "段" : "张"
        do {
            let verification = try await Self.offMain {
                try recycle.verifyIdenticalCleanup(plan: plan)
            }
            librarySlimmingIdenticalCleanupPostDeleteReport = .verified(verification)
            var parts = [
                "已完成去重 \(verification.verifiedGroupCount)/\(verification.targetGroupCount) 组",
                removalMode == .releaseSourceSpace
                    ? "已从活动图库永久移除 \(verification.recycledRedundantAssetCount) \(countUnit)"
                    : "已移入回收站 \(verification.recycledRedundantAssetCount) \(countUnit)",
            ]
            if verification.unresolvedGroupCount > 0 {
                parts.append("尚未完成 \(verification.unresolvedGroupCount) 组")
            }
            if verification.remainingRedundantAssetCount > 0 {
                parts.append("仍有冗余 \(verification.remainingRedundantAssetCount) \(countUnit)")
            }
            if verification.unresolvedAssetCount > 0 {
                parts.append("状态待确认 \(verification.unresolvedAssetCount) \(countUnit)")
            }
            let message = parts.joined(separator: " · ")
            librarySlimmingStatusMessage = message
            librarySlimmingRecycleActionMessage = message
        } catch {
            librarySlimmingIdenticalCleanupPostDeleteReport = .unavailable(
                message: "删除动作已经结束，但无法读取删除后的实际资产状态：\(error.localizedDescription)"
            )
        }
    }

    private func invalidateRecycledAssetsInActiveWorkspace(_ assetIDs: Set<UUID>) {
        guard !assetIDs.isEmpty else { return }
        hiddenRecycledAssetIDs.formUnion(assetIDs)

        // A query that started before the database transaction may still carry
        // an available projection. Invalidate those completions before changing
        // the visible collections so they cannot make a recycled asset flash back.
        assetPageRequestID = UUID()
        reviewPageRequestID = UUID()

        let removedSelectedReviewItem = selectedReviewItemID.map { selectedID in
            reviewQueueItems.contains {
                $0.id == selectedID && assetIDs.contains($0.assetID)
            }
        } ?? false

        items.removeAll { assetIDs.contains($0.assetID) }
        reviewQueueItems.removeAll { assetIDs.contains($0.assetID) }
        selectedAssetIDs.subtract(assetIDs)
        librarySlimmingSeedAssetIDs.removeAll { assetIDs.contains($0) }

        if removedSelectedReviewItem {
            selectedReviewItemID = nil
        }
        if let selectionAnchorID, assetIDs.contains(selectionAnchorID) {
            self.selectionAnchorID = nil
        }
        if let inspectorAssetID = inspectorDetail?.assetID,
           assetIDs.contains(inspectorAssetID)
        {
            inspectorDetail = nil
            inspectorTags = []
            assetPendingSuggestions = []
        }
        if selectedAssetIDs.isEmpty {
            isSinglePhotoPresented = false
        }

        resetCloudPreviewIfSelectionChanged()
        resetLocalModelSuggestionsForSelection()
    }

    func restoreLibrarySlimmingRecycleEntry(_ entryID: UUID) async {
        guard let recycle = librarySlimmingRecycle else { return }
        let entry = librarySlimmingRecycleEntries.first(where: { $0.id == entryID })
        isMutatingLibrarySlimmingRecycle = true
        defer { isMutatingLibrarySlimmingRecycle = false }
        do {
            try await Self.offMain {
                try recycle.restore(entryID: entryID)
            }
            if let entry {
                hiddenRecycledAssetIDs.remove(entry.assetID)
                markLibrarySlimmingThumbnailForReload(entry.assetID)
            }
            librarySlimmingStatusMessage = "已从回收站恢复"
            await refreshLibrarySlimmingRecycleEntries()
            await refreshActiveWorkspaceAfterRecycleRestore()
        } catch LibrarySlimmingRecycleError.photosRestoreRequiresPhotosApp {
            librarySlimmingStatusMessage =
                "Photos 资产需在系统「照片 → 最近删除」中恢复；恢复后将自动对账"
            await refreshLibrarySlimmingRecycleEntries()
        } catch LibrarySlimmingRecycleError.photosAuthorizationRequired {
            librarySlimmingStatusMessage = "恢复失败：需要 Photos 读写授权"
        } catch LibrarySlimmingRecycleError.mutationAuthorizationInvalid {
            librarySlimmingStatusMessage =
                "恢复失败：已有来源权限不可用，请从左侧来源菜单更新回收权限后重试"
        } catch LibrarySlimmingRecycleError.mutationAuthorizationRequired {
            guard let sourceID = entry?.sourceID,
                  let mutationAuthorization = librarySlimmingMutationAuthorization
            else {
                librarySlimmingStatusMessage = "恢复失败：需要重新授权来源写入权限"
                return
            }
            do {
                librarySlimmingStatusMessage = "请在系统文件夹窗口中确认来源写入权限…"
                librarySlimmingRecycleActionMessage = librarySlimmingStatusMessage
                NSApp?.activate(ignoringOtherApps: true)
                guard case .authorized = try await mutationAuthorization.authorizeMutation(
                    sourceID: sourceID
                ) else {
                    librarySlimmingStatusMessage = "已取消写入授权，照片仍保留在回收站"
                    return
                }
                try await Self.offMain {
                    try recycle.restore(entryID: entryID)
                }
                if let entry {
                    hiddenRecycledAssetIDs.remove(entry.assetID)
                    markLibrarySlimmingThumbnailForReload(entry.assetID)
                }
                librarySlimmingStatusMessage = "已从回收站恢复"
                await refreshLibrarySlimmingRecycleEntries()
                await refreshActiveWorkspaceAfterRecycleRestore()
            } catch LibrarySlimmingRecycleError.restoreConflict {
                librarySlimmingStatusMessage = "恢复失败：原路径已存在文件"
            } catch LibrarySlimmingRecycleError.photosRestoreRequiresPhotosApp {
                librarySlimmingStatusMessage =
                    "Photos 资产需在系统「照片 → 最近删除」中恢复；恢复后将自动对账"
                await refreshLibrarySlimmingRecycleEntries()
            } catch {
                librarySlimmingStatusMessage = "恢复失败：\(error.localizedDescription)"
            }
        } catch LibrarySlimmingRecycleError.restoreConflict {
            librarySlimmingStatusMessage = "恢复失败：原路径已存在文件"
        } catch {
            librarySlimmingStatusMessage = "恢复失败：\(error.localizedDescription)"
        }
    }

    func discardLibrarySlimmingPreflightFailure(_ entryID: UUID) async {
        guard let recycle = librarySlimmingRecycle else { return }
        isMutatingLibrarySlimmingRecycle = true
        defer { isMutatingLibrarySlimmingRecycle = false }
        do {
            try await Self.offMain {
                try recycle.discardFailedPreflightEntry(entryID: entryID)
            }
            librarySlimmingStatusMessage =
                "已撤销未执行的回收意图；原位置和 ImageAll 隔离区中的文件均未修改"
            await refreshLibrarySlimmingRecycleEntries()
        } catch {
            librarySlimmingStatusMessage =
                "无法安全撤销：该项目不再符合“文件操作开始前失败”的条件"
            await refreshLibrarySlimmingRecycleEntries()
        }
    }

    func retryInterruptedLibrarySlimmingRecycleEntry(_ entryID: UUID) async {
        guard let recycle = librarySlimmingRecycle else { return }
        isMutatingLibrarySlimmingRecycle = true
        defer { isMutatingLibrarySlimmingRecycle = false }
        do {
            try await Self.offMain {
                try recycle.retryInterruptedEntry(entryID: entryID)
            }
            librarySlimmingStatusMessage = "已重新检查并协调回收状态"
            await refreshLibrarySlimmingRecycleEntries()
        } catch LibrarySlimmingRecycleError.mutationAuthorizationRequired {
            librarySlimmingStatusMessage =
                "重新检查需要来源写入授权；请从左侧来源菜单更新回收权限后重试"
        } catch {
            librarySlimmingStatusMessage =
                "仍无法确定文件位置，项目会继续阻止来源删除以保护可恢复内容"
            await refreshLibrarySlimmingRecycleEntries()
        }
    }

    func explainUnresolvedLibrarySlimmingRecycleEntry(_ entryID: UUID) {
        guard let entry = librarySlimmingRecycleEntries.first(where: { $0.id == entryID })
        else { return }
        librarySlimmingStatusMessage = switch entry.problem {
        case .sourceAuthorizationRequired:
            "文件操作尚未开始，原文件没有修改。请更新来源回收权限后回到分析结果重试；也可以移除这条失败记录。"
        case .sourceAuthorizationInvalid:
            "已保存的来源回收权限失效。请重新选择原来源更新权限，再回到分析结果重试。"
        case .migrationProtected:
            "迁移归档、恢复副本或备份受保护，原文件未删除。重复分析不会解除保护。"
        case .sourceChanged:
            "目录中的文件与分析时记录不一致，ImageAll 已停止删除以避免误删。请刷新来源、等待完成、重新分析后再试。"
        case .photosAuthorizationRequired:
            "尚未取得 Apple Photos 完整读写权限，因此没有提交移入“最近删除”。授权后可回到分析结果重试。"
        case .photosAssetNotFound:
            "执行前已无法用同一 Photos 标识找到该媒体，因此没有提交删除。请刷新 Photos 来源并重新分析。"
        case .photosUserCancelled:
            "系统的删除确认已取消，媒体没有被 ImageAll 视为已移入“最近删除”。可回到分析结果重新发起。"
        case .photosMutationFailed:
            "Apple Photos 没有确认完成本次删除，ImageAll 因此保留当前媒体状态。可回到分析结果重试。"
        case .fileIO:
            "文件操作没有得到可证明的完整结果。若原位置和隔离区都已登记，可重新检查两处位置；否则请回到分析结果重试。"
        case .locationConflict:
            "原位置与 ImageAll 隔离区同时存在内容。为避免覆盖或误删，ImageAll 会保留两份并等待人工处理。"
        case .locationMissing:
            "ImageAll 无法在原位置或隔离区确认唯一内容，因此不会继续删除。请先核对来源磁盘和文件位置。"
        case .unknown, nil:
            "本次操作没有形成可证明的完成状态。ImageAll 不会继续删除；请回到分析结果重新检查后再试。"
        }
    }

    private func refreshActiveWorkspaceAfterRecycleRestore() async {
        await loadFirstPage(remountGrid: false)
        await refreshReviewState()
        if let selectedJobID = librarySlimmingAnalysisJobID {
            await loadLibrarySlimmingAnalysisJob(selectedJobID, forceSelect: false)
        }
    }

    func librarySlimmingThumbnailReloadVersion(for assetID: UUID) -> Int {
        librarySlimmingThumbnailReloadVersions[assetID, default: 0]
    }

    private func markLibrarySlimmingThumbnailForReload(_ assetID: UUID) {
        librarySlimmingThumbnailReloadVersions[assetID, default: 0] &+= 1
    }

    func purgeLibrarySlimmingRecycleEntry(_ entryID: UUID) async {
        guard let recycle = librarySlimmingRecycle else { return }
        isMutatingLibrarySlimmingRecycle = true
        defer { isMutatingLibrarySlimmingRecycle = false }
        do {
            try await Self.offMain {
                try recycle.purgeNow(entryID: entryID)
            }
            librarySlimmingStatusMessage = "已永久删除"
            await refreshLibrarySlimmingRecycleEntries()
        } catch LibrarySlimmingRecycleError.photosManagedBySystem {
            librarySlimmingStatusMessage =
                "Photos 资产的恢复和永久删除由系统「照片」App 管理"
        } catch {
            librarySlimmingStatusMessage = "永久删除失败：\(error.localizedDescription)"
        }
    }

    func analyzeLibrarySlimming(mode: LibrarySlimmingAnalyzeMode? = nil) async {
        guard let librarySlimming else { return }
        let resolvedMode = mode ?? librarySlimmingAnalyzeMode
        if resolvedMode == .seeds {
            // A direct/manual seed analysis consumes the same one-shot request
            // used by navigation. Leaving it armed can start a duplicate scan
            // later and overwrite the result of a recycle/delete action.
            cancelPendingLibrarySlimmingSeedAnalyze()
        }
        let catalogSourceIDs = resolvedLibrarySlimmingCatalogSourceIDs
        if resolvedMode == .catalog, catalogSourceIDs.isEmpty {
            librarySlimmingStatusMessage = "请至少选择一个要分析的来源。"
            return
        }
        if let librarySlimmingAnalysis {
            await analyzeLibrarySlimmingWithJob(
                analysis: librarySlimmingAnalysis,
                mode: resolvedMode,
                catalogSourceIDs: catalogSourceIDs
            )
            return
        }
        guard !isAnalyzingLibrarySlimming else { return }
        librarySlimmingAnalyzeMode = resolvedMode
        isAnalyzingLibrarySlimming = true
        hasCompletedLibrarySlimmingScan = false
        let mediaKind = selectedMediaKind
        let mediaNoun = mediaKind == .video ? "视频" : "照片"
        librarySlimmingStatusMessage = "正在分析相同与相似\(mediaNoun)…"
        librarySlimmingScanProgress = nil
        selectedLibrarySlimmingMemberIDs = []
        librarySlimmingSelectionAnchorID = nil
        defer {
            isAnalyzingLibrarySlimming = false
            librarySlimmingScanProgress = nil
        }
        do {
            let progressHandler: LibrarySlimmingScanProgressHandler = { [weak self] progress in
                Task { @MainActor in
                    self?.librarySlimmingScanProgress = progress
                    self?.librarySlimmingStatusMessage = progress.caption
                }
            }
            let scanPort = librarySlimming
            let workspaceService = service
            let result: LibrarySlimmingScanResult
            switch resolvedMode {
            case .catalog:
                let filter = AssetPageFilter(
                    sourceIDs: catalogSourceIDs,
                    availabilities: [.available],
                    mediaKinds: [mediaKind]
                )
                result = try await Self.offMain {
                    let assetIDs = try workspaceService.fetchLibrarySlimmingAssetIDs(
                        filter: filter,
                        sort: .newest
                    )
                    return try scanPort.scan(
                        assetIDs: assetIDs,
                        mediaKind: mediaKind,
                        onProgress: progressHandler
                    )
                }
            case .currentFilter:
                let filter = currentFilter
                let pageSort = sort
                result = try await Self.offMain {
                    let assetIDs = try workspaceService.fetchLibrarySlimmingAssetIDs(
                        filter: filter,
                        sort: pageSort
                    )
                    return try scanPort.scan(
                        assetIDs: assetIDs,
                        mediaKind: mediaKind,
                        onProgress: progressHandler
                    )
                }
            case .seeds:
                let seeds = librarySlimmingSeedAssetIDs
                guard !seeds.isEmpty else {
                    librarySlimmingStatusMessage = "请先在图库中选择种子\(mediaNoun)。"
                    return
                }
                let narrowed = hasNarrowedLibrarySlimmingUniverse
                let filter = narrowed
                    ? currentFilter
                    : AssetPageFilter(availabilities: [.available], mediaKinds: [mediaKind])
                let pageSort = narrowed ? sort : AssetPageSort.newest
                result = try await Self.offMain {
                    let universe = try workspaceService.fetchLibrarySlimmingAssetIDs(
                        filter: filter,
                        sort: pageSort
                    )
                    return try scanPort.scanSeeds(
                        seedAssetIDs: seeds,
                        universeAssetIDs: universe,
                        mediaKind: mediaKind,
                        onProgress: progressHandler
                    )
                }
            }
            applyLibrarySlimmingResult(result)
        } catch FingerprintCompletionError.photosOriginalStorageNotConfigured {
            showsPhotosOriginalStorageConfigurationPrompt = true
            librarySlimmingStatusMessage =
                "需要先在设置中选择 Photos 原图副本的保存位置。"
        } catch {
            librarySlimmingStatusMessage = "分析失败：\(error.localizedDescription)"
        }
    }

    private func analyzeLibrarySlimmingWithJob(
        analysis: any LibrarySlimmingAnalysisJobPort,
        mode: LibrarySlimmingAnalyzeMode,
        catalogSourceIDs: [UUID]
    ) async {
        librarySlimmingAnalyzeMode = mode
        isAnalyzingLibrarySlimming = true
        hasCompletedLibrarySlimmingScan = false
        librarySlimmingStatusMessage = "正在建立可暂停、可续跑的分析任务…"
        librarySlimmingScanProgress = nil
        selectedLibrarySlimmingMemberIDs = []
        librarySlimmingSelectionAnchorID = nil
        do {
            let workspaceService = service
            let mediaKind = selectedMediaKind
            let mediaNoun = mediaKind == .video ? "视频" : "照片"
            let filter: AssetPageFilter
            let pageSort: AssetPageSort
            let seeds: [UUID]
            switch mode {
            case .catalog:
                filter = AssetPageFilter(
                    sourceIDs: catalogSourceIDs,
                    availabilities: [.available],
                    mediaKinds: [mediaKind]
                )
                pageSort = .newest
                seeds = []
            case .currentFilter:
                filter = currentFilter
                pageSort = sort
                seeds = []
            case .seeds:
                seeds = librarySlimmingSeedAssetIDs
                guard !seeds.isEmpty else {
                    isAnalyzingLibrarySlimming = false
                    librarySlimmingStatusMessage = "请先在图库中选择种子\(mediaNoun)。"
                    return
                }
                let narrowed = hasNarrowedLibrarySlimmingUniverse
                filter = narrowed
                    ? currentFilter
                    : AssetPageFilter(availabilities: [.available], mediaKinds: [mediaKind])
                pageSort = narrowed ? sort : .newest
            }
            let assetIDs = try await Self.offMain {
                try workspaceService.fetchLibrarySlimmingAssetIDs(
                    filter: filter,
                    sort: pageSort
                )
            }
            guard !assetIDs.isEmpty else {
                isAnalyzingLibrarySlimming = false
                librarySlimmingStatusMessage = "当前范围没有可分析的\(mediaNoun)。"
                return
            }
            let snapshot = try await Self.offMain {
                try analysis.enqueue(
                    mode: mode,
                    assetIDs: assetIDs,
                    seedAssetIDs: seeds,
                    mediaKind: mediaKind
                )
            }
            await refreshLibrarySlimmingAnalysisJobs()
            librarySlimmingClusterQueueScope = .pending
            librarySlimmingClusterReviewDispositions = [:]
            librarySlimmingClusterReviewPendingIDs = []
            applyLibrarySlimmingJobSnapshot(snapshot, forceSelect: true)
            librarySlimmingStatusMessage = "后台自动补全内容指纹与相似度向量…"
            librarySlimmingAnalysisJobState = .running
            startLibrarySlimmingAnalysisAutoRunner()
        } catch FingerprintCompletionError.photosOriginalStorageNotConfigured {
            isAnalyzingLibrarySlimming = false
            showsPhotosOriginalStorageConfigurationPrompt = true
            librarySlimmingStatusMessage =
                "需要先在设置中选择 Photos 原图副本的保存位置。"
        } catch {
            isAnalyzingLibrarySlimming = false
            librarySlimmingStatusMessage = "分析失败：\(error.localizedDescription)"
        }
    }

    func dismissPhotosOriginalStorageConfigurationPrompt() {
        showsPhotosOriginalStorageConfigurationPrompt = false
    }

    func pauseLibrarySlimmingAnalysis() async {
        guard let analysis = librarySlimmingAnalysis,
              let jobID = librarySlimmingAnalysisJobID,
              canPauseLibrarySlimmingAnalysis
        else {
            return
        }
        do {
            let snapshot = try await Self.offMain {
                try analysis.pause(jobID: jobID)
            }
            await refreshLibrarySlimmingAnalysisJobs()
            applyLibrarySlimmingJobSnapshot(snapshot, forceSelect: false)
            librarySlimmingStatusMessage = snapshot.state == .paused
                ? "分析已暂停，可稍后继续。"
                : "正在安全暂停…"
        } catch {
            librarySlimmingStatusMessage = "暂停失败：\(error.localizedDescription)"
        }
    }

    func resumeLibrarySlimmingAnalysis() async {
        guard let analysis = librarySlimmingAnalysis,
              let jobID = librarySlimmingAnalysisJobID,
              canResumeLibrarySlimmingAnalysis
        else {
            return
        }
        isAnalyzingLibrarySlimming = true
        do {
            let resumed = try await Self.offMain {
                try analysis.resume(jobID: jobID)
            }
            await refreshLibrarySlimmingAnalysisJobs()
            applyLibrarySlimmingJobSnapshot(resumed, forceSelect: false)
            librarySlimmingStatusMessage = "正在从已保存进度继续并自动补全…"
            librarySlimmingAnalysisJobState = .running
            startLibrarySlimmingAnalysisProgressMonitorIfNeeded()
            try await Self.offMain(priority: .utility) {
                try analysis.runPending()
            }
            await refreshLibrarySlimmingAnalysisJobs()
            let snapshot = try await Self.offMain {
                try analysis.snapshot(jobID: jobID)
            }
            applyLibrarySlimmingJobSnapshot(snapshot, forceSelect: false)
            if snapshot.state == .retryableFailed
                || snapshot.state == .pending
                || snapshot.state == .running
            {
                startLibrarySlimmingAnalysisAutoRunner()
            }
        } catch {
            isAnalyzingLibrarySlimming = false
            librarySlimmingStatusMessage = "继续分析失败：\(error.localizedDescription)"
        }
    }

    private func publishSlimmingValue<Value: Equatable>(
        _ keyPath: ReferenceWritableKeyPath<LibraryWorkspaceModel, Value>, _ value: Value
    ) {
        if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
    }

    private func applyLibrarySlimmingJobSnapshot(
        _ snapshot: LibrarySlimmingAnalysisJobSnapshot,
        forceSelect: Bool
    ) {
        publishSlimmingValue(\.librarySlimmingSeedAssetIDs, snapshot.seedAssetIDs)
        let wasAlreadySelected = librarySlimmingAnalysisJobID == snapshot.jobID
        if forceSelect || librarySlimmingAnalysisJobID == nil {
            publishSlimmingValue(\.librarySlimmingAnalysisJobID, snapshot.jobID)
        }
        let isSelected = librarySlimmingAnalysisJobID == snapshot.jobID
        if let summary = librarySlimmingAnalysisJobs.first(where: { $0.id == snapshot.jobID }) {
            publishSlimmingValue(\.librarySlimmingAnalyzeMode, summary.mode)
        }
        if isSelected {
            publishSlimmingValue(\.librarySlimmingAnalysisJobState, snapshot.state)
            publishSlimmingValue(\.librarySlimmingAnalysisControlRequest, snapshot.controlRequest)
            let memberCount = librarySlimmingAnalysisJobs
                .first(where: { $0.id == snapshot.jobID })?.memberCount ?? 0
            if let mapped = snapshot.scanProgress ?? LibrarySlimmingJobProgressPresentation.scanProgress(
                completed: snapshot.progress.completed,
                progressTotal: snapshot.progress.total ?? 0,
                memberCount: memberCount
            ) {
                publishSlimmingValue(\.librarySlimmingScanProgress, mapped)
                if snapshot.state == .running || snapshot.state == .pending {
                    publishSlimmingValue(\.librarySlimmingStatusMessage, mapped.caption)
                }
            } else if snapshot.state != .running && snapshot.state != .pending {
                publishSlimmingValue(\.librarySlimmingScanProgress, nil)
            }
            if let result = snapshot.result {
                applyLibrarySlimmingResult(
                    result,
                    preserveSelection: !forceSelect && wasAlreadySelected
                )
            } else if forceSelect {
                publishSlimmingValue(\.librarySlimmingClusters, [])
                publishSlimmingValue(\.librarySlimmingMemberSourceNames, [:])
                publishSlimmingValue(\.librarySlimmingPendingCount, 0)
                publishSlimmingValue(\.hasCompletedLibrarySlimmingScan, false)
                publishSlimmingValue(\.selectedLibrarySlimmingClusterID, nil)
                publishSlimmingValue(\.selectedLibrarySlimmingMemberIDs, [])
                publishSlimmingValue(\.librarySlimmingSelectionAnchorID, nil)
                switch snapshot.state {
                case .paused:
                    publishSlimmingValue(\.librarySlimmingStatusMessage, "分析已暂停，可稍后继续。")
                case .retryableFailed:
                    publishSlimmingValue(\.librarySlimmingStatusMessage, "分析会在条件恢复后自动续跑，也可现在继续。")
                case .terminalFailed:
                    publishSlimmingValue(\.librarySlimmingStatusMessage, "分析未完成，请重新发起。")
                case .cancelled:
                    publishSlimmingValue(\.librarySlimmingStatusMessage, "分析已取消。")
                case .pending, .running:
                    break
                case .completed:
                    publishSlimmingValue(\.librarySlimmingStatusMessage, "分析任务已完成。")
                }
            }
        }
        let anyActive = librarySlimmingAnalysisJobs.contains {
            $0.state == .pending || $0.state == .running
        } || snapshot.state == .pending || snapshot.state == .running
        publishSlimmingValue(\.isAnalyzingLibrarySlimming, anyActive)
    }

    private func applyLibrarySlimmingResult(
        _ result: LibrarySlimmingScanResult,
        preserveSelection: Bool = false
    ) {
        let previousClusterID = selectedLibrarySlimmingClusterID
        let previousMemberIDs = selectedLibrarySlimmingMemberIDs
        let resolvedClusters = resolveRestoredLibrarySlimmingMembers(result.clusters)
        let hiddenAssetIDs = librarySlimmingHiddenAssetIDs(in: resolvedClusters)
        var availableCount = 0
        var presentations = resolvedClusters.enumerated().compactMap { index, cluster in
            let availableMembers = hiddenAssetIDs.isEmpty ? cluster.memberAssetIDs : cluster.memberAssetIDs.filter {
                !hiddenAssetIDs.contains($0)
            }
            let originalMemberCount = result.clusters[index].memberAssetIDs.count
            if availableMembers.count >= 2 {
                let availableCluster = SlimmingCluster(
                    id: cluster.id,
                    kind: cluster.kind,
                    memberAssetIDs: availableMembers,
                    representativeAssetID: availableMembers.contains(cluster.representativeAssetID)
                        ? cluster.representativeAssetID
                        : availableMembers[0],
                    score: cluster.score,
                    modelIdentity: cluster.modelIdentity
                )
                availableCount += 1
                if librarySlimmingClusterReviewDispositions[cluster.id] != nil,
                   availableMembers.count < originalMemberCount
                {
                    return LibrarySlimmingClusterPresentation(
                        historical: cluster,
                        availableMemberAssetIDs: availableMembers,
                        originalMemberCount: originalMemberCount,
                        mediaKind: selectedMediaKind
                    )
                }
                return LibrarySlimmingClusterPresentation(
                    availableCluster,
                    mediaKind: selectedMediaKind
                )
            }
            guard librarySlimmingClusterReviewDispositions[cluster.id] != nil else {
                return nil
            }
            return LibrarySlimmingClusterPresentation(
                historical: cluster,
                availableMemberAssetIDs: availableMembers,
                originalMemberCount: originalMemberCount,
                mediaKind: selectedMediaKind
            )
        }
        let seedOnlyAssetIDs = availableCount == 0
            ? visibleUnclusteredLibrarySlimmingSeedAssetIDs(
                pending: Set(result.pendingAnalysisAssetIDs)
            )
            : []
        if !seedOnlyAssetIDs.isEmpty {
            presentations.append(
                LibrarySlimmingClusterPresentation(
                    seedAssetIDs: seedOnlyAssetIDs,
                    mediaKind: selectedMediaKind
                )
            )
        }
        publishSlimmingValue(\.librarySlimmingClusters, presentations)
        publishSlimmingValue(\.librarySlimmingPendingCount, result.pendingAnalysisAssetIDs.count)
        publishSlimmingValue(\.hasCompletedLibrarySlimmingScan, true)
        if preserveSelection,
           let previousClusterID,
           let refreshedCluster = librarySlimmingClusters.first(where: {
               $0.id == previousClusterID
           })
        {
            publishSlimmingValue(\.selectedLibrarySlimmingClusterID, previousClusterID)
            publishSlimmingValue(\.selectedLibrarySlimmingMemberIDs, previousMemberIDs.intersection(
                refreshedCluster.memberAssetIDs
            ))
            if let anchorID = librarySlimmingSelectionAnchorID,
               !refreshedCluster.memberAssetIDs.contains(anchorID)
            {
                publishSlimmingValue(\.librarySlimmingSelectionAnchorID, nil)
            }
        } else {
            publishSlimmingValue(\.selectedLibrarySlimmingClusterID, librarySlimmingClusters.first?.id)
            publishSlimmingValue(\.selectedLibrarySlimmingMemberIDs, [])
            publishSlimmingValue(\.librarySlimmingSelectionAnchorID, nil)
        }
        refreshSelectedLibrarySlimmingMemberSources()
        let unit = selectedMediaKind == .video ? "段" : "张"
        let mediaName = selectedMediaKind == .video ? "视频" : "照片"
        var status: String
        if availableCount == 0, !seedOnlyAssetIDs.isEmpty,
           result.pendingAnalysisAssetIDs.isEmpty
        {
            status =
                "未发现相似项；已保留 \(seedOnlyAssetIDs.count) \(unit)种子\(mediaName)，可继续选择操作。"
        } else if availableCount == 0, result.pendingAnalysisAssetIDs.isEmpty {
            status = "已分析 \(result.analyzedAssetCount) \(unit)，未发现相同或相似簇。"
        } else if availableCount == 0 {
            status =
                "已分析 \(result.analyzedAssetCount) \(unit)，暂无成簇结果；\(result.pendingAnalysisAssetIDs.count) \(unit)因不可读取或格式问题待处理。"
        } else if result.pendingAnalysisAssetIDs.isEmpty {
            status =
                "完成：\(availableCount) 个簇 · 已分析 \(result.analyzedAssetCount) \(unit)。"
        } else {
            status =
                "完成：\(availableCount) 个簇 · \(result.pendingAnalysisAssetIDs.count) \(unit)因不可读取或格式问题待处理。"
        }
        if let notice = result.photosOriginalVideoSummary?.caption {
            status = status + " " + notice
        }
        publishSlimmingValue(\.librarySlimmingStatusMessage, status)
    }

    private func visibleUnclusteredLibrarySlimmingSeedAssetIDs(
        pending: Set<UUID>
    ) -> [UUID] {
        guard librarySlimmingAnalyzeMode == .seeds,
              !librarySlimmingSeedAssetIDs.isEmpty
        else { return [] }
        var seeds = librarySlimmingSeedAssetIDs
        if let recycle = librarySlimmingRecycle,
           let replacements = try? recycle.restoredAssetReplacements(from: seeds),
           !replacements.isEmpty
        {
            seeds = seeds.map { replacements[$0] ?? $0 }
        }
        var seen = Set<UUID>()
        seeds = seeds.filter {
            seen.insert($0).inserted
                && !pending.contains($0)
        }
        if let recycle = librarySlimmingRecycle,
           let hidden = try? recycle.slimmingHiddenAssetIDs(from: seeds),
           !hidden.isEmpty
        {
            seeds.removeAll(where: hidden.contains)
        }
        return seeds
    }

    private func resolveRestoredLibrarySlimmingMembers(
        _ clusters: [SlimmingCluster]
    ) -> [SlimmingCluster] {
        guard let recycle = librarySlimmingRecycle else { return clusters }
        let memberIDs = clusters.flatMap(\.memberAssetIDs)
        guard !memberIDs.isEmpty,
              let replacements = try? recycle.restoredAssetReplacements(from: memberIDs),
              !replacements.isEmpty
        else {
            return clusters
        }
        // Restoration preserves the original index for historical member counts.
        return clusters.map { cluster in
            var seen = Set<UUID>()
            let members = cluster.memberAssetIDs.compactMap { assetID -> UUID? in
                let resolved = replacements[assetID] ?? assetID
                return seen.insert(resolved).inserted ? resolved : nil
            }
            guard !members.isEmpty else { return cluster }
            let representative = replacements[cluster.representativeAssetID]
                ?? cluster.representativeAssetID
            return SlimmingCluster(
                id: cluster.id,
                kind: cluster.kind,
                memberAssetIDs: members,
                representativeAssetID: members.contains(representative)
                    ? representative
                    : members[0],
                score: cluster.score,
                modelIdentity: cluster.modelIdentity
            )
        }
    }

    private func librarySlimmingHiddenAssetIDs(
        in clusters: [SlimmingCluster]
    ) -> Set<UUID> {
        var hidden = librarySlimmingRecyclePendingAssetIDs
        if let recycle = librarySlimmingRecycle {
            let memberIDs = clusters.flatMap(\.memberAssetIDs)
            guard !memberIDs.isEmpty else { return [] }
            hidden.formUnion(
                (try? recycle.slimmingHiddenAssetIDs(from: memberIDs)) ?? []
            )
        }
        if keepsFastDeleteMembersVisible {
            hidden.subtract(librarySlimmingRecyclePendingAssetIDs)
        }
        return hidden
    }

    private func filterLibrarySlimmingClustersRemoving(
        assetIDs hidden: Set<UUID>,
        from clusters: [LibrarySlimmingClusterPresentation]
    ) -> [LibrarySlimmingClusterPresentation] {
        clusters.compactMap { cluster in
            let remaining = cluster.memberAssetIDs.filter { !hidden.contains($0) }
            return cluster.retainingMemberAssetIDs(remaining)
        }
    }

    private func refreshSelectedLibrarySlimmingMemberSources() {
        librarySlimmingSourceLoadTask?.cancel()
        guard let cluster = selectedLibrarySlimmingCluster else { return }

        let memberIDs = Set(cluster.memberAssetIDs)
        for item in items where memberIDs.contains(item.assetID) {
            if librarySlimmingMemberSourceNames[item.assetID] != item.sourceDisplayName {
                librarySlimmingMemberSourceNames[item.assetID] = item.sourceDisplayName
            }
        }
        let missingAssetIDs = cluster.memberAssetIDs.filter {
            librarySlimmingMemberSourceNames[$0] == nil
        }
        guard !missingAssetIDs.isEmpty else { return }

        let workspaceService = service
        let clusterID = cluster.id
        librarySlimmingSourceLoadTask = Task { @MainActor [weak self] in
            var offset = 0
            while offset < missingAssetIDs.count {
                guard !Task.isCancelled else { return }
                let end = min(offset + (offset == 0 ? 16 : 128), missingAssetIDs.count)
                let ids = Array(missingAssetIDs[offset..<end])
                let names: [UUID: String]
                do {
                    names = try await Self.cancellableOffMain {
                        try workspaceService.fetchSlimmingMemberSourceNames(assetIDs: ids)
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    var recovered: [UUID: String] = [:]
                    for id in ids {
                        guard !Task.isCancelled else { return }
                        recovered[id] = try? await Self.cancellableOffMain {
                            try workspaceService.fetchInspectorDetail(assetID: id).sourceDisplayName
                        }
                    }
                    names = recovered
                }
                guard !Task.isCancelled, let self, selectedLibrarySlimmingClusterID == clusterID else { return }
                var additions: [UUID: String] = [:]
                for id in ids where librarySlimmingMemberSourceNames[id] == nil {
                    additions[id] = names[id] ?? "来源不可用"
                }
                if !additions.isEmpty {
                    librarySlimmingMemberSourceNames.merge(additions) { current, _ in current }
                }
                offset = end
            }
        }
    }

    func ensureLibrarySlimmingAnalysisMonitoring() {
        guard librarySlimmingAnalysis != nil else { return }
        guard hasActiveLibrarySlimmingAnalysisJob() else { return }
        isAnalyzingLibrarySlimming = true
        startLibrarySlimmingAnalysisProgressMonitorIfNeeded()
        startLibrarySlimmingAnalysisAutoRunner()
    }

    private func hasActiveLibrarySlimmingAnalysisJob() -> Bool {
        librarySlimmingAnalysisJobs.contains {
            $0.state == .pending || $0.state == .running || $0.state == .retryableFailed
        }
    }

    private func refreshActiveLibrarySlimmingAnalysisProgress() async {
        guard let analysis = librarySlimmingAnalysis else { return }
        if let selectedID = librarySlimmingAnalysisJobID {
            let snapshot = try? await Self.offMain {
                try analysis.snapshot(jobID: selectedID)
            }
            if let snapshot {
                applyLibrarySlimmingJobSnapshot(snapshot, forceSelect: false)
            }
        }
        await refreshLibrarySlimmingAnalysisJobs()
    }

    private func startLibrarySlimmingAnalysisProgressMonitorIfNeeded() {
        guard librarySlimmingAnalysisProgressMonitorTask == nil,
              librarySlimmingAnalysis != nil
        else {
            return
        }
        librarySlimmingAnalysisProgressMonitorTask = Task { @MainActor [weak self] in
            defer { self?.librarySlimmingAnalysisProgressMonitorTask = nil }
            while !Task.isCancelled {
                guard let self else { return }
                guard self.hasActiveLibrarySlimmingAnalysisJob() else { return }
                await self.refreshActiveLibrarySlimmingAnalysisProgress()
                do {
                    try await Task.sleep(for: self.catalogProgressRefreshInterval)
                } catch {
                    return
                }
            }
        }
    }

    private func startLibrarySlimmingAnalysisAutoRunner() {
        startLibrarySlimmingAnalysisProgressMonitorIfNeeded()
        guard librarySlimmingAnalysisRunnerTask == nil,
              let analysis = librarySlimmingAnalysis
        else {
            return
        }
        librarySlimmingAnalysisRunnerTask = Task { @MainActor [weak self] in
            defer { self?.librarySlimmingAnalysisRunnerTask = nil }
            while !Task.isCancelled {
                guard let self else { return }
                guard self.hasActiveLibrarySlimmingAnalysisJob() else {
                    self.isAnalyzingLibrarySlimming = false
                    return
                }
                _ = try? await Self.offMain(priority: .utility) {
                    try analysis.runPending()
                }
                await self.refreshActiveLibrarySlimmingAnalysisProgress()
                if !self.hasActiveLibrarySlimmingAnalysisJob() {
                    self.isAnalyzingLibrarySlimming = false
                    return
                }
                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    return
                }
            }
        }
    }

    func compareTagFeedback(_ tag: UUID, generateMissing: Bool = false) async throws -> FeedbackEvaluation.Report {
        guard let discovery, let idleFeaturePrintCache else { throw PersonalizedSuggestionError.insufficientSamples }
        let evaluator = FeedbackEvaluation(database: discovery.catalog.database, cache: idleFeaturePrintCache)
        let worker = Task.detached(priority: .userInitiated) {
            try evaluator.evaluate(tag: tag, generateMissing: generateMissing)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: { worker.cancel() }
    }

    func refreshTrainingWorkspace(
        presentation: TrainingWorkspaceRefreshPresentation = .userInitiated
    ) async {
        guard let trainingWorkspace, !isTrainingWorkspaceRefreshInFlight else { return }
        isTrainingWorkspaceRefreshInFlight = true
        if presentation == .userInitiated {
            isRefreshingTrainingWorkspace = true
        }
        defer {
            isTrainingWorkspaceRefreshInFlight = false
            if presentation == .userInitiated {
                isRefreshingTrainingWorkspace = false
            }
        }
        let method = trainingRunMethodFilter
        let mediaKind = selectedMediaKind
        do {
            let snapshot = try await Self.offMain {
                try trainingWorkspace.snapshot(
                    mediaKind: mediaKind,
                    method: method,
                    limit: 200
                )
            }
            trainingRuns = snapshot.runs
            trainingSlots = snapshot.slots
            if let selectedTrainingRunID,
               trainingRuns.contains(where: { $0.id == selectedTrainingRunID })
            {
                return
            }
            selectedTrainingRunID = trainingRuns.first?.id
        } catch {
            trainingRuns = []
            trainingSlots = TrainingRunMethod.allCases.map {
                TrainingWorkspaceSlot(
                    method: $0,
                    isPublished: false,
                    publishedRunID: nil,
                    artifactRef: nil
                )
            }
            selectedTrainingRunID = nil
        }
    }

    func setTrainingRunMethodFilter(_ method: TrainingRunMethod?) async {
        guard trainingRunMethodFilter != method else { return }
        trainingRunMethodFilter = method
        await refreshTrainingWorkspace(presentation: .automatic)
    }

    func setTrainingWorkspaceMediaKind(_ mediaKind: MediaKind) async {
        guard selectedMediaKind != mediaKind else { return }
        selectedMediaKind = mediaKind
        trainingWorkspaceActivity = nil
        selectedTrainingRunID = nil
        await refreshTrainingWorkspace(presentation: .automatic)
    }

    func setLibrarySlimmingWorkspaceMediaKind(_ mediaKind: MediaKind) async {
        guard selectedMediaKind != mediaKind else { return }
        selectedMediaKind = mediaKind
        selectedLibrarySlimmingClusterID = nil
        selectedLibrarySlimmingMemberIDs = []
        librarySlimmingAnalysisJobID = nil
        librarySlimmingClusters = []
        librarySlimmingClusterQueueScope = .pending
        librarySlimmingClusterReviewDispositions = [:]
        librarySlimmingClusterReviewPendingIDs = []
        librarySlimmingPendingCount = 0
        await refreshLibrarySlimmingAnalysisJobs()
        ensureLibrarySlimmingAnalysisMonitoring()
        await refreshSourceSimilarityIndexStatus()
        await refreshLibrarySlimmingRecycleEntries()
    }

    func selectTrainingRun(_ id: UUID?) {
        guard id == nil || trainingRuns.contains(where: { $0.id == id }) else { return }
        selectedTrainingRunID = id
    }

    var orderedSources: [LibrarySourceSummary] {
        _ = sourceOrderRevision
        return sourceOrderPreferences.ordered(sources)
    }

    func sourceFolderChildren(
        sourceID: UUID,
        parentRelativePath: String?
    ) -> LibrarySourceFolderChildrenState {
        sourceFolderBranches[
            LibrarySourceFolderBranchID(
                sourceID: sourceID,
                parentRelativePath: parentRelativePath
            )
        ] ?? .notLoaded
    }

    func loadSourceFolderChildren(
        sourceID: UUID,
        parentRelativePath: String?
    ) async {
        let branchID = LibrarySourceFolderBranchID(
            sourceID: sourceID,
            parentRelativePath: parentRelativePath
        )
        switch sourceFolderBranches[branchID] ?? .notLoaded {
        case .notLoaded, .failed:
            break
        case .loading, .loaded:
            return
        }

        sourceFolderBranches[branchID] = .loading
        let cacheRevision = sourceFolderCacheRevision
        let service = service
        do {
            let page = try await Self.offMain(priority: .utility) {
                try service.fetchSourceFolderPage(
                    sourceID: sourceID,
                    parentRelativePath: parentRelativePath,
                    offset: 0,
                    limit: 100
                )
            }
            guard cacheRevision == sourceFolderCacheRevision else { return }
            sourceFolderBranches[branchID] = .loaded(page, isLoadingMore: false)
        } catch {
            guard cacheRevision == sourceFolderCacheRevision else { return }
            sourceFolderBranches[branchID] = .failed
        }
    }

    func loadMoreSourceFolderChildren(
        sourceID: UUID,
        parentRelativePath: String?
    ) async {
        let branchID = LibrarySourceFolderBranchID(
            sourceID: sourceID,
            parentRelativePath: parentRelativePath
        )
        guard case let .loaded(currentPage, isLoadingMore) = sourceFolderBranches[branchID],
              !isLoadingMore,
              let nextOffset = currentPage.nextOffset
        else {
            return
        }

        sourceFolderBranches[branchID] = .loaded(currentPage, isLoadingMore: true)
        let cacheRevision = sourceFolderCacheRevision
        let service = service
        do {
            let nextPage = try await Self.offMain(priority: .utility) {
                try service.fetchSourceFolderPage(
                    sourceID: sourceID,
                    parentRelativePath: parentRelativePath,
                    offset: nextOffset,
                    limit: 100
                )
            }
            guard cacheRevision == sourceFolderCacheRevision else { return }
            let mergedPage = LibrarySourceFolderPage(
                folders: currentPage.folders + nextPage.folders,
                totalCount: nextPage.totalCount,
                nextOffset: nextPage.nextOffset
            )
            sourceFolderBranches[branchID] = .loaded(mergedPage, isLoadingMore: false)
        } catch {
            guard cacheRevision == sourceFolderCacheRevision else { return }
            sourceFolderBranches[branchID] = .loaded(currentPage, isLoadingMore: false)
        }
    }

    func sourceFolderSearchState(sourceID: UUID) -> LibrarySourceFolderChildrenState {
        sourceFolderSearchStates[sourceID] ?? .notLoaded
    }

    func searchSourceFolders(sourceID: UUID, text: String) async {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            sourceFolderSearchRequestIDs.removeValue(forKey: sourceID)
            sourceFolderSearchStates.removeValue(forKey: sourceID)
            return
        }
        let requestID = UUID()
        sourceFolderSearchRequestIDs[sourceID] = requestID
        sourceFolderSearchStates[sourceID] = .loading
        let service = service
        do {
            let page = try await Self.offMain(priority: .userInitiated) {
                try service.searchSourceFolders(
                    sourceID: sourceID,
                    text: query,
                    limit: 50
                )
            }
            guard sourceFolderSearchRequestIDs[sourceID] == requestID else { return }
            sourceFolderSearchStates[sourceID] = .loaded(page, isLoadingMore: false)
        } catch {
            guard sourceFolderSearchRequestIDs[sourceID] == requestID else { return }
            sourceFolderSearchStates[sourceID] = .failed
        }
    }

    var tagGroupSections: [LibraryTagGroupSection] {
        _ = tagGroupCollapseRevision
        _ = tagOrderRevision
        return LibraryTagGroupSection.build(
            groups: tagGroups,
            tags: tags,
            orderPreferences: tagOrderPreferences
        )
    }

    func isTagGroupCollapsed(_ groupID: UUID) -> Bool {
        _ = tagGroupCollapseRevision
        return tagGroupCollapsePreferences.isCollapsed(groupID)
    }

    func toggleTagGroupCollapsed(_ groupID: UUID) {
        tagGroupCollapsePreferences.toggle(groupID)
        tagGroupCollapseRevision &+= 1
    }

    func isContextualTagFeedScopeGroupExpanded(_ groupID: UUID) -> Bool {
        _ = contextualTagFeedScopeGroupExpansionRevision
        return contextualTagFeedScopeGroupExpansionPreferences.isExpanded(groupID)
    }

    func toggleContextualTagFeedScopeGroupExpanded(_ groupID: UUID) {
        contextualTagFeedScopeGroupExpansionPreferences.toggle(groupID)
        contextualTagFeedScopeGroupExpansionRevision &+= 1
    }

    func moveSource(_ sourceID: UUID, before targetID: UUID?) {
        sourceOrderPreferences.move(
            sourceID: sourceID,
            before: targetID,
            in: sources
        )
        sourceOrderRevision &+= 1
    }

    func moveSources(fromOffsets sourceOffsets: IndexSet, toOffset destination: Int) {
        sourceOrderPreferences.move(
            fromOffsets: sourceOffsets,
            toOffset: destination,
            in: sources
        )
        sourceOrderRevision &+= 1
    }

    func moveTags(
        in groupID: UUID,
        fromOffsets sourceOffsets: IndexSet,
        toOffset destination: Int
    ) {
        let groupTags = tags.filter { $0.groupID == groupID }
        tagOrderPreferences.move(
            fromOffsets: sourceOffsets,
            toOffset: destination,
            tags: groupTags,
            in: groupID
        )
        tagOrderRevision &+= 1
    }

    func moveSource(_ sourceID: UUID, to targetID: UUID) {
        let ordered = orderedSources
        guard let sourceIndex = ordered.firstIndex(where: { $0.id == sourceID }),
              let targetIndex = ordered.firstIndex(where: { $0.id == targetID }),
              sourceIndex != targetIndex
        else { return }
        let beforeID: UUID?
        if sourceIndex < targetIndex {
            beforeID = ordered.indices.contains(targetIndex + 1)
                ? ordered[targetIndex + 1].id
                : nil
        } else {
            beforeID = targetID
        }
        moveSource(sourceID, before: beforeID)
    }

    func suggestionThresholdDefaults() -> SuggestionThresholdDefaults? {
        guard let suggestionThresholds else { return nil }
        return try? suggestionThresholds.defaults()
    }

    func effectiveSuggestionMinScore(
        tagID: UUID,
        method: SuggestionScoreThresholdMethod
    ) -> Double {
        _ = suggestionThresholdEpoch
        guard let suggestionThresholds else { return 0 }
        return (try? suggestionThresholds.effectiveMinScore(tagID: tagID, method: method)) ?? 0
    }

    func suggestionThresholdOverride(
        tagID: UUID,
        method: SuggestionScoreThresholdMethod
    ) -> Double? {
        _ = suggestionThresholdEpoch
        guard let suggestionThresholds else { return nil }
        return try? suggestionThresholds.overrideMinScore(tagID: tagID, method: method)
    }

    func suggestionThresholdReferences(
        tagID: UUID
    ) async -> [SuggestionScoreThresholdMethod: SuggestionThresholdReference] {
        guard let suggestionThresholds else { return [:] }
        return (try? await Self.offMain {
            var references:
                [SuggestionScoreThresholdMethod: SuggestionThresholdReference] = [:]
            for method in SuggestionScoreThresholdMethod.allCases {
                if let reference = try suggestionThresholds.referenceSuggestion(
                    tagID: tagID,
                    method: method
                ) {
                    references[method] = reference
                }
            }
            return references
        }) ?? [:]
    }

    func setSuggestionThresholdDefault(
        method: SuggestionScoreThresholdMethod,
        minScore: Double
    ) {
        guard let suggestionThresholds else { return }
        do {
            try suggestionThresholds.setDefault(
                method: method,
                minScore: minScore,
                updatedAtMs: clock.nowMs
            )
            suggestionThresholdEpoch += 1
        } catch {
            notice = .suggestionThresholdUpdateFailed
        }
    }

    func setSuggestionThresholdOverride(
        tagID: UUID,
        method: SuggestionScoreThresholdMethod,
        minScore: Double
    ) {
        guard let suggestionThresholds else { return }
        do {
            try suggestionThresholds.setOverride(
                tagID: tagID,
                method: method,
                minScore: minScore,
                updatedAtMs: clock.nowMs
            )
            suggestionThresholdEpoch += 1
        } catch {
            notice = .suggestionThresholdUpdateFailed
        }
    }

    func clearSuggestionThresholdOverride(
        tagID: UUID,
        method: SuggestionScoreThresholdMethod
    ) {
        guard let suggestionThresholds else { return }
        do {
            try suggestionThresholds.clearOverride(tagID: tagID, method: method)
            suggestionThresholdEpoch += 1
        } catch {
            notice = .suggestionThresholdUpdateFailed
        }
    }

    func listSuggestionThresholdOverrides() -> [SuggestionTagThresholdOverrideRow] {
        guard let suggestionThresholds else { return [] }
        return (try? suggestionThresholds.listTagOverrides()) ?? []
    }

    func prunePendingSuggestionsBelowThreshold(
        tagID: UUID,
        displayName: String,
        method: SuggestionScoreThresholdMethod
    ) {
        guard let suggestionThresholds else { return }
        do {
            let minScore = try suggestionThresholds.effectiveMinScore(tagID: tagID, method: method)
            let deleted = try suggestionThresholds.prunePendingBelowThreshold(
                tagID: tagID,
                method: method,
                minScore: minScore
            )
            notice = .suggestionThresholdPruned(
                tagName: displayName,
                methodName: SuggestionScoreThresholdMethodPresentation.displayName(method),
                deletedCount: deleted
            )
            Task { await refreshReviewState() }
        } catch {
            notice = .suggestionThresholdUpdateFailed
        }
    }

    deinit {
        searchDebounceTask?.cancel()
        videoHoverTask?.cancel()
        thumbnailRecoveryTask?.cancel()
        librarySlimmingSourceLoadTask?.cancel()
        catalogReconcileRetryTask?.cancel()
        catalogSourceMonitoringTask?.cancel()
        service.stopCatalogSourceMonitoring()
    }

    var selectedMediaImportSource: LibrarySourceSummary? { sources.first { $0.id == selectedSourceID } }
    @Published private(set) var isImportingMedia = false

    var isBusy: Bool {
        isImportingMedia || phase == .loading
            || phase == .scanning
            || isCatalogScanning
            || isBatchAuthorizingSources
            || isRunningLibrarySlimmingIdenticalCleanup
    }

    var supportsPersonalModelRebuild: Bool {
        appPersonalModelRebuilder != nil || localModelSuggestions != nil
    }

    var supportsPersonalAdamWModelRebuild: Bool {
        appPersonalAdamWModelRebuilder != nil
    }

    var supportsSelectedAssetEmbeddingCache: Bool {
        selectedAssetEmbeddingCache != nil
    }

    var canCacheSelectedAssetEmbedding: Bool {
        supportsSelectedAssetEmbeddingCache
            && !selectedAssetIDs.isEmpty
            && !isCachingSelectedAssetEmbedding
    }

    var supportsPersonalLibrarySuggestions: Bool {
        localModelSuggestions != nil || appPersonalSampleSuggester != nil
    }

    var supportsAppPersonalSampleSuggestions: Bool {
        appPersonalSampleSuggester != nil && selectedAssetEmbeddingCache != nil
    }

    var usesAppPersonalSampleSuggestionsPath: Bool {
        supportsAppPersonalSampleSuggestions && localModelSuggestions == nil
    }

    var canGenerateAppPersonalSampleSuggestions: Bool {
        supportsAppPersonalSampleSuggestions
            && !isGeneratingAppPersonalSampleSuggestions
            && !isGeneratingAppPersonalTagLibrarySuggestions
            && !isRebuildingPersonalModel
            && !isRebuildingPersonalAdamWModel
            && !isGeneratingPersonalLibrarySuggestions
            && !isGeneratingStandardLibrarySuggestions
    }

    func canGenerateAppPersonalTagLibrarySuggestions(for overview: SuggestionTagOverview) -> Bool {
        supportsAppPersonalSampleSuggestions
            && appPersonalTagLibrarySuggester != nil
            && overview.canGeneratePersonalModel
            && !isGeneratingAppPersonalSampleSuggestions
            && !isGeneratingAppPersonalTagLibrarySuggestions
            && !isRebuildingPersonalModel
            && !isRebuildingPersonalAdamWModel
            && !isGeneratingPersonalLibrarySuggestions
            && !isGeneratingStandardLibrarySuggestions
    }

    func canGenerateAppPersonalAdamWTagLibrarySuggestions(for overview: SuggestionTagOverview) -> Bool {
        supportsAppPersonalSampleSuggestions
            && appPersonalAdamWTagLibrarySuggester != nil
            && overview.canGeneratePersonalModel
            && !isGeneratingAppPersonalSampleSuggestions
            && !isGeneratingAppPersonalTagLibrarySuggestions
            && !isRebuildingPersonalModel
            && !isRebuildingPersonalAdamWModel
            && !isGeneratingPersonalLibrarySuggestions
            && !isGeneratingStandardLibrarySuggestions
    }

    func reviewGenerationDisabledReason(
        for overview: SuggestionTagOverview,
        method: SuggestionGenerationMethod
    ) -> String? {
        guard !activeReviewSources.isEmpty else { return "没有可用的照片来源，请先连接或启用来源。" }
        if method == .featureKnn {
            if overview.canGenerate || overview.canUpdate { return nil }
            if overview.activeJobID != nil { return "这个标签已有生成任务，请等待完成或先处理当前任务。" }
            if overview.missingPositiveCount > 0 || overview.missingNegativeCount > 0 {
                return "仅正反样本对比需要双方各 2 张：还需确认 \(overview.missingPositiveCount) 张、拒绝 \(overview.missingNegativeCount) 张。可直接使用按样本匹配或用模型识别；它们不要求拒绝样本。"
            }
            return "这个标签当前不支持正反样本对比。"
        }
        let canGenerate = method == .personalModel
            ? canGenerateAppPersonalTagLibrarySuggestions(for: overview)
            : canGenerateAppPersonalAdamWTagLibrarySuggestions(for: overview)
        if canGenerate { return nil }
        guard supportsAppPersonalSampleSuggestions else { return "本机标签建议功能当前不可用。" }
        if method == .personalAdamW, appPersonalAdamWTagLibrarySuggester == nil {
            return "学习识别模型当前不可用，请先在训练工程中检查模型。"
        }
        if method == .personalModel, appPersonalTagLibrarySuggester == nil {
            return "样本匹配模型当前不可用，请先在训练工程中检查模型。"
        }
        if isRebuildingPersonalModel || isRebuildingPersonalAdamWModel {
            return "模型正在训练，请等待训练完成。"
        }
        if isGeneratingAppPersonalSampleSuggestions || isGeneratingAppPersonalTagLibrarySuggestions
            || isGeneratingPersonalLibrarySuggestions || isGeneratingStandardLibrarySuggestions {
            return "已有建议生成任务，请等待完成或先处理当前任务。"
        }
        if overview.activeJobID != nil { return "这个标签已有生成任务，请先处理当前任务。" }
        if overview.acceptedSampleCount < 2 {
            return "还需确认 \(2 - overview.acceptedSampleCount) 张属于这个标签的照片；此模型不要求拒绝样本。"
        }
        return "这个标签当前不支持使用此模型生成建议。"
    }

    var usesBundledStandardScenePackage: Bool { standardModelSuggestions?.client is AppSceneSuggestionClient }
    var supportsLegacyPersonalPreview: Bool { localModelSuggestions != nil }

    var supportsStandardLibrarySuggestions: Bool {
        standardModelSuggestions != nil
    }

    var isGeneratingPersonalLibrarySuggestions: Bool {
        if isGeneratingAppPersonalSampleSuggestions || isGeneratingAppPersonalTagLibrarySuggestions {
            return true
        }
        switch personalLibrarySuggestionState {
        case .waiting, .running, .paused, .retryableFailure:
            return true
        default:
            return false
        }
    }

    var isGeneratingStandardLibrarySuggestions: Bool {
        switch standardLibrarySuggestionState {
        case .waiting, .running, .paused, .retryableFailure:
            return true
        default:
            return false
        }
    }

    /// Source setup is for an initialized catalog with no sources, not a no-result query.
    var canSetUpFirstMediaSource: Bool {
        (phase == .empty || phase == .content || phase == .failed(.connectionFailed))
            && sources.isEmpty && items.isEmpty
    }

    var showsSourceOnboardingPresetTags: Bool {
        canSetUpFirstMediaSource && tags.isEmpty
    }

    var showsSourceOnboardingInGrid: Bool {
        canSetUpFirstMediaSource && reviewMode == nil && !isBrowsingFavorites
            && selectedFolderScope == nil && !hasNarrowedLibrarySlimmingUniverse
    }

    var canUndoTagMutation: Bool {
        lastTagMutation != nil
    }

    var canUndoContextualTagFeedMutation: Bool {
        lastContextualTagFeedMutation != nil
    }

    var primarySelectedAssetID: UUID? {
        guard selectedAssetIDs.count == 1 else { return nil }
        return selectedAssetIDs.first
    }

    var singlePhotoNavigation: LibrarySinglePhotoNavigationPresentation? {
        guard isSinglePhotoPresented, let assetID = primarySelectedAssetID else {
            return nil
        }
        if case .tagQueue = reviewMode {
            guard let index = displayedReviewQueueItems.firstIndex(where: {
                if let selectedReviewItemID {
                    return $0.id == selectedReviewItemID
                }
                return $0.assetID == assetID
            }) else {
                return nil
            }
            return LibrarySinglePhotoNavigationPresentation(
                fileName: displayedReviewQueueItems[index].fileName ?? "照片",
                position: index + 1,
                loadedCount: displayedReviewQueueItems.count,
                canMovePrevious: index > 0,
                canMoveNext: index < displayedReviewQueueItems.count - 1 || reviewNextCursor != nil
            )
        }
        guard let index = items.firstIndex(where: { $0.assetID == assetID }) else {
            return nil
        }
        return LibrarySinglePhotoNavigationPresentation(
            fileName: items[index].fileName ?? "照片",
            position: index + 1,
            loadedCount: items.count,
            canMovePrevious: index > 0,
            canMoveNext: index < items.count - 1 || nextCursor != nil
        )
    }

    var hasAssetPropertyFilters: Bool {
        !selectedAvailabilities.isEmpty || !selectedMediaTypes.isEmpty
            || videoDurationFilter != .any || videoOrientationFilter != .any
    }

    var selectedSourceIsPhotos: Bool {
        guard let selectedSourceID else { return false }
        return isPhotosSource(selectedSourceID)
    }

    var selectedBrowsingSourceID: UUID? {
        selectedSourceID
    }

    var selectedBrowsingSourceTitle: String {
        guard let selectedSourceID,
              let source = sources.first(where: { $0.id == selectedSourceID })
        else {
            return "全部来源"
        }
        return source.displayName
    }

    var browsingTitle: String {
        if reviewMode != nil {
            return "待审核建议"
        }
        if let worldMapGalleryScope {
            return "\(worldMapGalleryScope.displayName) · \(worldMapGalleryScope.selectionQuery.effectiveMediaScope.title)世界"
        }
        if selectedFolderScope != nil {
            return folderBreadcrumb.map(\.title).joined(separator: " › ")
        }
        if tagPresence == .untagged {
            let baseTitle = selectedMediaKind == .image ? "无标签照片" : "无标签视频"
            if selectedSourceID != nil {
                return "\(baseTitle) · \(selectedBrowsingSourceTitle)"
            }
            return baseTitle
        }
        if let selectedSourceID,
           let source = sources.first(where: { $0.id == selectedSourceID })
        {
            return source.displayName
        }
        if isBrowsingFavorites {
            return selectedMediaKind == .image ? "红心照片" : "红心视频"
        }
        return selectedMediaKind == .image ? "全部照片" : "全部视频"
    }

    private func phoneFolderTitle(sourceID: UUID, path: String) -> String {
        for branch in sourceFolderBranches.values {
            if case let .loaded(page, _) = branch,
               let folder = page.folders.first(where: { $0.sourceID == sourceID && $0.relativePath == path }) {
                return folder.name
            }
        }
        return path == "collections" ? "集合" : "相簿"
    }

    var folderBreadcrumb: [LibraryFolderBreadcrumbItem] {
        guard let scope = selectedFolderScope,
              let source = sources.first(where: { $0.id == scope.sourceID })
        else {
            return []
        }
        var result = [
            LibraryFolderBreadcrumbItem(
                sourceID: scope.sourceID,
                relativePath: nil,
                title: source.displayName
            ),
        ]
        var accumulated = ""
        for component in scope.relativePath.split(separator: "/") {
            accumulated = accumulated.isEmpty
                ? String(component)
                : accumulated + "/" + component
            result.append(
                LibraryFolderBreadcrumbItem(
                    sourceID: scope.sourceID,
                    relativePath: accumulated,
                    title: source.isPhoneImport ? phoneFolderTitle(sourceID: scope.sourceID, path: accumulated) : String(component)
                )
            )
        }
        return result
    }

    var selectionSummaryTitle: String {
        let count = selectedAssetIDs.count
        return "已选择 \(count) \(selectedMediaKind.countingNoun)"
    }

    var selectedPhotosSourceNeedsAuthorization: Bool {
        guard let selectedSourceID else { return false }
        return sources.first(where: { $0.id == selectedSourceID })?.state == .authorizationRequired
    }

    var selectedUnavailablePhotosSource: LibrarySourceSummary? {
        guard let selectedSourceID else { return nil }
        return sources.first(where: {
            $0.id == selectedSourceID && $0.kind == .photos && $0.state == .unavailable
        })
    }

    var canRescan: Bool {
        if let selectedSourceID {
            return sources.first(where: { $0.id == selectedSourceID })?.state == .active
        }
        return sources.contains { $0.state == .active }
    }

    var rescanToolbarTitle: String {
        if let selectedSourceID, isPhotosSource(selectedSourceID) {
            return "立即同步"
        }
        if selectedSourceID == nil,
           sources.count == 1,
           sources.first?.kind == .photos
        {
            return "立即同步"
        }
        return "立即重扫"
    }

    func workspaceCommands(
        matching query: String,
        layout: LibraryWorkspaceLayoutState = LibraryWorkspaceLayoutState()
    ) -> [LibraryWorkspaceCommandItem] {
        let hasSelection = !selectedAssetIDs.isEmpty
        var commands = [
            LibraryWorkspaceCommandItem(
                command: .showAllPhotos,
                title: "前往全部照片",
                systemImage: "photo.on.rectangle.angled",
                isEnabled: true
            ),
            LibraryWorkspaceCommandItem(
                command: .showReviewSuggestions,
                title: "前往待审核建议",
                systemImage: "sparkles",
                isEnabled: true
            ),
            LibraryWorkspaceCommandItem(
                command: .showActivity,
                title: "显示活动",
                systemImage: "clock.arrow.circlepath",
                isEnabled: true
            ),
            LibraryWorkspaceCommandItem(
                command: .toggleSidebar,
                title: layout.isSidebarPresented ? "隐藏侧栏" : "显示侧栏",
                systemImage: "sidebar.left",
                isEnabled: true
            ),
            LibraryWorkspaceCommandItem(
                command: .toggleInspector,
                title: layout.isInspectorPresented ? "隐藏检查器" : "显示检查器",
                systemImage: "sidebar.right",
                isEnabled: true
            ),
        ]

        commands.append(contentsOf: sources.map { source in
            LibraryWorkspaceCommandItem(
                command: .showSource(source.id),
                title: "前往来源：\(source.displayName)",
                systemImage: source.kind == .photos ? "photo.on.rectangle" : "externaldrive",
                isEnabled: true
            )
        })
        commands.append(contentsOf: tags.map { tag in
            LibraryWorkspaceCommandItem(
                command: .showTag(tag.id),
                title: "筛选标签：\(tag.displayName)",
                systemImage: "tag",
                isEnabled: true
            )
        })
        for tag in tags {
            commands.append(contentsOf: [
                LibraryWorkspaceCommandItem(
                    command: .acceptTag(tag.id),
                    title: "确认标签：\(tag.displayName)",
                    systemImage: "checkmark.circle",
                    isEnabled: hasSelection
                ),
                LibraryWorkspaceCommandItem(
                    command: .rejectTag(tag.id),
                    title: "拒绝标签：\(tag.displayName)",
                    systemImage: "xmark.circle",
                    isEnabled: hasSelection
                ),
                LibraryWorkspaceCommandItem(
                    command: .clearTagDecision(tag.id),
                    title: "清除标签决定：\(tag.displayName)",
                    systemImage: "minus.circle",
                    isEnabled: hasSelection
                ),
            ])
        }
        commands.append(contentsOf: [
            LibraryWorkspaceCommandItem(
                command: .createTag,
                title: "新建标签",
                systemImage: "tag.fill",
                isEnabled: hasSelection
            ),
            LibraryWorkspaceCommandItem(
                command: .connectFolder,
                title: "连接文件夹",
                systemImage: "folder.badge.plus",
                isEnabled: !isBusy
            ),
            LibraryWorkspaceCommandItem(
                command: .rescanCurrentSource,
                title: "重扫当前来源",
                systemImage: "arrow.clockwise",
                isEnabled: !isBusy && canRescan
            ),
            LibraryWorkspaceCommandItem(
                command: .toggleSinglePhoto,
                title: isSinglePhotoPresented ? "返回照片网格" : "切换单图查看",
                systemImage: isSinglePhotoPresented ? "square.grid.2x2" : "photo",
                isEnabled: primarySelectedAssetID != nil
            ),
            LibraryWorkspaceCommandItem(
                command: .showKeyboardShortcuts,
                title: "显示快捷键",
                systemImage: "keyboard",
                isEnabled: true
            ),
        ])

        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else { return commands }
        return commands.filter { $0.title.localizedCaseInsensitiveContains(trimmedQuery) }
    }

    func isPhotosSource(_ sourceID: UUID) -> Bool {
        sources.first(where: { $0.id == sourceID })?.kind == .photos
    }

    func start() async {
        guard !started else { return }
        started = true
        startCatalogSourceMonitoring()
        await reload(runPendingJobs: false)
        await refreshContextualTagFeed(generateRecentAnchors: false)
        await runLibrarySlimmingMaintenance()
        await restoreDefaultSourceAuthorizations()
        let favoriteService = service
        _ = try? await Self.offMain(priority: .utility) {
            try favoriteService.retryPendingFavoriteSync(sourceIDs: nil)
        }
        // Resume durable work before the potentially expensive PhotoKit count
        // used by first-connect reconciliation. A large Photos library must not
        // delay an already queued folder-only personalization task.
        if !isCatalogScanning {
            startCatalogReconcileRunnerIfNeeded()
        }
        startPersonalizationRunnerIfNeeded()
        for source in sources where source.kind == .photos && source.state == .active {
            await ensurePhotosLibraryIndexed(sourceID: source.id)
        }
        startIdleThumbnailPrewarmIfNeeded()
    }

    private func startCatalogSourceMonitoring() {
        guard catalogSourceMonitoringTask == nil else { return }
        let service = service
        let onCatalogChange: @Sendable () -> Void = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // A source may recover without any scan being queued. Publish
                // its state independently of the reconcile runner.
                if let refreshed = try? await Self.offMain({ try service.fetchSources() }) {
                    self.publishSourceAccessChanges(refreshed)
                }
                self.startCatalogReconcileRunnerIfNeeded(presentsProgressImmediately: false)
            }
        }
        catalogSourceMonitoringTask = Task(priority: .utility) { [weak self] in
            do {
                try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                    try service.startCatalogSourceMonitoring(onChange: onCatalogChange)
                }
                if Task.isCancelled {
                    service.stopCatalogSourceMonitoring()
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    self?.notice = .backgroundScanFailed
                }
            }
        }
    }

    var canRefreshLibrarySlimmingCatalog: Bool {
        !isCatalogScanning
            && !isMutatingLibrarySlimmingRecycle
            && !resolvedLibrarySlimmingCatalogSources.isEmpty
    }

    /// Catalog source events are still recorded while this workspace is open,
    /// but they must not launch repeated full-source reconciliation around each
    /// user-confirmed recycle operation.
    func setLibrarySlimmingWorkspaceActive(_ isActive: Bool) {
        guard isLibrarySlimmingWorkspaceActive != isActive else { return }
        isLibrarySlimmingWorkspaceActive = isActive
        if !isActive {
            closeLibrarySlimmingPreview()
        }
        guard !isActive, librarySlimmingCatalogRefreshPendingAfterExit else { return }

        let requestedSourceIDs = librarySlimmingCatalogRefreshSourceIDs
        librarySlimmingCatalogRefreshPendingAfterExit = false
        librarySlimmingCatalogRefreshSourceIDs = []
        Task { @MainActor [weak self] in
            await self?.refreshLibrarySlimmingCatalog(
                preferredSourceIDs: requestedSourceIDs,
                reportsStatus: false
            )
        }
    }

    /// Explicit user refresh is the only catalog reconcile allowed to start
    /// while the library-slimming workspace remains visible.
    func refreshLibrarySlimmingCatalog() async {
        let selectedSourceIDs = Set(resolvedLibrarySlimmingCatalogSourceIDs)
        guard !selectedSourceIDs.isEmpty else {
            librarySlimmingStatusMessage = "请至少选择一个要刷新的照片来源。"
            return
        }
        await refreshLibrarySlimmingCatalog(
            preferredSourceIDs: selectedSourceIDs,
            reportsStatus: true
        )
    }

    private func refreshLibrarySlimmingCatalog(
        preferredSourceIDs: Set<UUID>,
        reportsStatus: Bool,
        successMessage: String? = nil
    ) async {
        let activeSourceIDs = Set(
            sources.lazy
                .filter { $0.state == .active }
                .map(\.id)
        )
        guard !activeSourceIDs.isEmpty else {
            if reportsStatus {
                librarySlimmingStatusMessage = "当前没有可刷新的照片来源"
            }
            return
        }
        let preferredActiveSourceIDs = preferredSourceIDs.intersection(activeSourceIDs)
        let requestedSourceIDs = preferredActiveSourceIDs.isEmpty
            ? activeSourceIDs
            : preferredActiveSourceIDs
        let service = service
        do {
            try await Self.offMain(priority: .utility) {
                try service.enqueueReconcile(
                    sourceIDs: requestedSourceIDs.sorted {
                        $0.uuidString < $1.uuidString
                    }
                )
            }
            librarySlimmingCatalogRefreshPendingAfterExit = false
            librarySlimmingCatalogRefreshSourceIDs = []
            if reportsStatus {
                librarySlimmingStatusMessage = successMessage ?? "正在刷新照片来源…"
                reportsLibrarySlimmingCatalogRefreshCompletion = true
            }
            startCatalogReconcileRunnerIfNeeded(
                allowInLibrarySlimming: true,
                sourceIDs: requestedSourceIDs
            )
        } catch {
            if reportsStatus {
                librarySlimmingStatusMessage = "刷新来源失败：\(error.localizedDescription)"
            } else {
                notice = .backgroundScanFailed
            }
        }
    }

    private func noteLibrarySlimmingCatalogMutation(assetIDs: Set<UUID>) {
        guard !assetIDs.isEmpty else { return }
        librarySlimmingCatalogRefreshPendingAfterExit = true
        librarySlimmingCatalogRefreshSourceIDs.formUnion(
            librarySlimmingRecycleEntries.lazy
                .filter { assetIDs.contains($0.assetID) }
                .map(\.sourceID)
        )
    }

    func applicationDidBecomeActive() async {
        await runLibrarySlimmingMaintenance()
    }

    private func runLibrarySlimmingMaintenance() async {
        guard let recycle = librarySlimmingRecycle,
              !isLibrarySlimmingMaintenanceRunning
        else {
            return
        }
        isLibrarySlimmingMaintenanceRunning = true
        defer { isLibrarySlimmingMaintenanceRunning = false }

        _ = try? await Self.offMain(priority: .utility) {
            try recycle.recoverInterruptedOperations()
        }
        _ = try? await Self.offMain(priority: .utility) {
            try recycle.enqueuePurgeExpired()
        }
        let service = service
        _ = try? await Self.offMain(priority: .utility) {
            try service.runPendingLibrarySlimmingJobs()
        }
        if librarySlimmingAnalysis != nil {
            await refreshLibrarySlimmingAnalysisJobs()
            if let selected = librarySlimmingAnalysisJobID {
                await loadLibrarySlimmingAnalysisJob(selected, forceSelect: false)
            } else if let latest = librarySlimmingAnalysisJobs.first {
                await loadLibrarySlimmingAnalysisJob(latest.id)
            }
            let hasActive = librarySlimmingAnalysisJobs.contains {
                $0.state == .pending || $0.state == .running || $0.state == .retryableFailed
            }
            if hasActive {
                startLibrarySlimmingAnalysisAutoRunner()
            }
        }
        _ = try? await Self.offMain(priority: .utility) {
            try recycle.enqueuePurgeExpired()
        }
        if librarySlimmingWorkspaceTab == .recycleBin {
            await refreshLibrarySlimmingRecycleEntries()
        }
    }

    func setIdleThumbnailPrewarmEnabled(_ enabled: Bool) {
        idleThumbnailPrewarmPreferenceStore.isEnabled = enabled
        isIdleThumbnailPrewarmEnabled = enabled
        idleThumbnailPrewarmController?.isEnabled = enabled
    }

    func noteUserInteractionForIdlePrewarm() {
        idleThumbnailPrewarmController?.noteUserInteraction()
    }

    func evaluateIdleThumbnailPrewarmForTesting() {
        idleThumbnailPrewarmController?.evaluateIdleState()
    }

    var isIdleThumbnailPrewarmingForTesting: Bool {
        idleThumbnailPrewarmController?.isPrewarming == true
    }

    private func startIdleThumbnailPrewarmIfNeeded() {
        guard idleThumbnailPrewarmController == nil else { return }
        let controller = IdleThumbnailPrewarmController(
            preferenceStore: idleThumbnailPrewarmPreferenceStore,
            clock: idlePrewarmClock,
            idleThresholdSeconds: idlePrewarmThresholdSeconds,
            monitorTickSeconds: idlePrewarmMonitorTickSeconds,
            installEventMonitor: idlePrewarmInstallEventMonitor
        ) { [weak self] generation in
            await self?.runIdleThumbnailPrewarm(generation: generation)
        }
        idleThumbnailPrewarmController = controller
        isIdleThumbnailPrewarmEnabled = idleThumbnailPrewarmPreferenceStore.isEnabled
        controller.start()
    }

    private func runIdleThumbnailPrewarm(generation: Int) async {
        if librarySlimmingWorkspaceTab == .recycleBin {
            await runIdleRecycleThumbnailBackfill(generation: generation)
            guard idlePrewarmIsCurrentGeneration(generation), !Task.isCancelled else { return }
        }

        let gridItems = items
        for item in gridItems {
            if Task.isCancelled { return }
            guard idlePrewarmIsCurrentGeneration(generation) else { return }
            let assetID = item.assetID
            if cachedThumbnailData(for: assetID, contentRevision: item.contentRevision) == nil {
                await warmGridThumbnailForIdlePrewarm(item: item, generation: generation)
                guard idlePrewarmIsCurrentGeneration(generation), !Task.isCancelled else { return }
            }
            await warmFeaturePrintForIdlePrewarm(assetID: assetID, generation: generation)
            guard idlePrewarmIsCurrentGeneration(generation), !Task.isCancelled else { return }
            await warmEmbeddingForIdlePrewarm(
                assetID: assetID,
                contentRevision: item.contentRevision,
                generation: generation
            )
        }
    }

    /// Missing recycle thumbnails are historical presentation debt. Repair
    /// them one at a time while idle, strictly from ImageAll's quarantine.
    private func runIdleRecycleThumbnailBackfill(generation: Int) async {
        let entries = librarySlimmingRecycleEntries.filter {
            $0.sourceKind == .file
                && $0.state == .recycled
                && !idleRecycleThumbnailBackfillSkippedAssetIDs.contains($0.assetID)
        }
        let service = service
        for entry in entries {
            guard idlePrewarmIsCurrentGeneration(generation), !Task.isCancelled else { return }
            if cachedThumbnailData(for: entry.assetID) != nil {
                continue
            }
            do {
                try Task.checkCancellation()
                let data: Data
                if let cached = try await service.loadThumbnailIfCached(assetID: entry.assetID) {
                    data = cached
                } else {
                    data = try await service.prewarmRecycledFileThumbnail(
                        assetID: entry.assetID
                    )
                }
                guard idlePrewarmIsCurrentGeneration(generation), !Task.isCancelled else { return }
                rememberThumbnailData(data, for: entry.assetID)
                markLibrarySlimmingThumbnailForReload(entry.assetID)
            } catch is CancellationError {
                return
            } catch {
                idleRecycleThumbnailBackfillSkippedAssetIDs.insert(entry.assetID)
            }
            await Task.yield()
        }
    }

    private func idlePrewarmIsCurrentGeneration(_ generation: Int) -> Bool {
        idleThumbnailPrewarmController?.currentPrewarmGeneration == generation
    }

    private func warmGridThumbnailForIdlePrewarm(item: AssetGridItemProjection, generation: Int) async {
        guard idlePrewarmIsCurrentGeneration(generation) else { return }
        let service = service
        do {
            try Task.checkCancellation()
            let payload = try await service.loadThumbnailPayload(
                assetID: item.assetID,
                contentRevision: item.contentRevision
            )
            guard idlePrewarmIsCurrentGeneration(generation), !Task.isCancelled,
                  payload.contentRevision == item.contentRevision
            else { return }
            rememberThumbnailData(payload.data, for: item.assetID, contentRevision: payload.contentRevision)
        } catch is CancellationError {
            return
        } catch {
            // Best-effort; browsing remains available.
        }
    }

    private func warmFeaturePrintForIdlePrewarm(assetID: UUID, generation: Int) async {
        guard let loader = idleFeaturePrintCache else { return }
        guard !idlePrewarmSkippedAssetIDs.contains(assetID) else { return }
        guard idlePrewarmIsCurrentGeneration(generation) else { return }
        do {
            try Task.checkCancellation()
            _ = try await Self.cancellableOffMain(priority: .utility) {
                try loader.loadOrGenerateSync(assetID: assetID)
            }
            guard idlePrewarmIsCurrentGeneration(generation) else { return }
        } catch is CancellationError {
            return
        } catch {
            idlePrewarmSkippedAssetIDs.insert(assetID)
        }
    }

    private func warmEmbeddingForIdlePrewarm(
        assetID: UUID,
        contentRevision: Int,
        generation: Int
    ) async {
        guard contentRevision > 0,
              !idlePrewarmEmbeddingUnavailable,
              let cache = selectedAssetEmbeddingCache
        else { return }
        guard !idlePrewarmSkippedAssetIDs.contains(assetID) else { return }
        guard idlePrewarmIsCurrentGeneration(generation) else { return }
        let service = service
        do {
            try Task.checkCancellation()
            _ = try await cache.cacheSelectedAsset(
                assetID: assetID,
                contentRevision: contentRevision,
                imageData: {
                    try Task.checkCancellation()
                    guard !Task.isCancelled else { throw CancellationError() }
                    return try await service.loadPreview(assetID: assetID)
                }
            )
            guard idlePrewarmIsCurrentGeneration(generation) else { return }
        } catch is CancellationError {
            return
        } catch AppSelectedAssetEmbeddingCacheError.modelUnavailable {
            idlePrewarmEmbeddingUnavailable = true
        } catch PhotosLibraryError.cloudOnly {
            idlePrewarmSkippedAssetIDs.insert(assetID)
        } catch {
            idlePrewarmSkippedAssetIDs.insert(assetID)
        }
    }

    var isPrewarmingSourceThumbnails: Bool {
        sourceThumbnailPrewarmProgress != nil
    }

    func prewarmSourceThumbnails(sourceID: UUID) {
        startSourceThumbnailPrewarm(sourceIDs: [sourceID], kind: .square)
    }

    func prewarmSourceOriginalAspectThumbnails(sourceID: UUID) {
        startSourceThumbnailPrewarm(sourceIDs: [sourceID], kind: .originalAspect)
    }

    func prewarmAllSourceThumbnails() {
        startSourceThumbnailPrewarm(
            sourceIDs: orderedSources.map(\.id),
            kind: .square,
            isAllSourcesRequest: true
        )
    }

    func prewarmAllSourceOriginalAspectThumbnails() {
        startSourceThumbnailPrewarm(
            sourceIDs: orderedSources.map(\.id),
            kind: .originalAspect,
            isAllSourcesRequest: true
        )
    }

    /// Explicit source prewarming can issue sustained reads against the same
    /// external disk as recycle. Suspend it for the short interactive window
    /// and resume the requested source afterward. Idle prewarming is cancelled
    /// by recording this user interaction and can restart after the idle delay.
    private func suspendBackgroundThumbnailWorkForRecycle() async {
        await idleThumbnailPrewarmController?.noteUserInteractionAndWaitForPrewarmToStop()

        let runningTask = sourceThumbnailPrewarmTask
        if suspendedSourceThumbnailPrewarm == nil,
           let progress = sourceThumbnailPrewarmProgress
        {
            let remainingSourceIDs = sourceThumbnailPrewarmTargetSourceIDs.isEmpty
                ? [progress.sourceID]
                : sourceThumbnailPrewarmTargetSourceIDs
            suspendedSourceThumbnailPrewarm = (remainingSourceIDs, progress.kind)
            if progress.kind == .originalAspect,
               progress.warmed > 0 || progress.completedSourceCount > 0
            {
                originalAspectThumbnailCacheGeneration &+= 1
            }
        }
        if runningTask != nil {
            sourceThumbnailPrewarmGeneration &+= 1
            runningTask?.cancel()
            sourceThumbnailPrewarmTask = nil
            sourceThumbnailPrewarmProgress = nil
            sourceThumbnailPrewarmTargetSourceIDs = []
        }
        await runningTask?.value
    }

    private func resumeBackgroundThumbnailWorkAfterRecycle() {
        guard let suspended = suspendedSourceThumbnailPrewarm else { return }
        suspendedSourceThumbnailPrewarm = nil
        startSourceThumbnailPrewarm(
            sourceIDs: suspended.sourceIDs,
            kind: suspended.kind,
            isAllSourcesRequest: suspended.sourceIDs.count > 1
        )
    }

    private func startSourceThumbnailPrewarm(
        sourceIDs requestedSourceIDs: [UUID],
        kind: SourceThumbnailPrewarmKind,
        isAllSourcesRequest: Bool = false
    ) {
        guard !isPrewarmingSourceThumbnails else { return }
        let requested = Set(requestedSourceIDs)
        let eligibleSources = orderedSources.filter {
            requested.contains($0.id)
                && ($0.state == .active || $0.state == .unavailable)
        }
        guard let firstSource = eligibleSources.first else { return }

        noteUserInteractionForIdlePrewarm()
        notice = nil
        sourceThumbnailPrewarmGeneration += 1
        sourceThumbnailPrewarmTargetSourceIDs = eligibleSources.map(\.id)
        sourceThumbnailPrewarmProgress = SourceThumbnailPrewarmProgress(
            sourceID: firstSource.id,
            sourceDisplayName: firstSource.displayName,
            kind: kind,
            completed: 0,
            total: 0,
            warmed: 0,
            failed: 0,
            completedSourceCount: 0,
            totalSourceCount: eligibleSources.count
        )
        let sourceIDs = eligibleSources.map(\.id)
        sourceThumbnailPrewarmTask = Task(priority: .utility) { [weak self] in
            await self?.runSourceThumbnailPrewarm(
                sourceIDs: sourceIDs,
                kind: kind,
                isAllSourcesRequest: isAllSourcesRequest
            )
        }
    }

    func cancelSourceThumbnailPrewarm() {
        guard let progress = sourceThumbnailPrewarmProgress else { return }
        sourceThumbnailPrewarmGeneration += 1
        sourceThumbnailPrewarmTask?.cancel()
        sourceThumbnailPrewarmTask = nil
        sourceThumbnailPrewarmProgress = nil
        sourceThumbnailPrewarmTargetSourceIDs = []
        if progress.kind == .originalAspect,
           progress.warmed > 0 || progress.completedSourceCount > 0
        {
            originalAspectThumbnailCacheGeneration &+= 1
        }
        if progress.isBatch {
            notice = .allSourceThumbnailPrewarmCancelled(
                completedSourceCount: progress.completedSourceCount,
                totalSourceCount: progress.totalSourceCount
            )
        } else {
            notice = switch progress.kind {
            case .square:
                .sourceThumbnailPrewarmCancelled(
                    sourceDisplayName: progress.sourceDisplayName,
                    completed: progress.completed,
                    total: progress.total
                )
            case .originalAspect:
                .sourceOriginalAspectThumbnailPrewarmCancelled(
                    sourceDisplayName: progress.sourceDisplayName,
                    completed: progress.completed,
                    total: progress.total
                )
            }
        }
    }

    private struct SourceThumbnailPrewarmResult {
        let warmed: Int
        let reused: Int
        let ineligible: Int
        let failed: Int
        let total: Int
    }

    private func runSourceThumbnailPrewarm(
        sourceIDs: [UUID],
        kind: SourceThumbnailPrewarmKind,
        isAllSourcesRequest: Bool
    ) async {
        let generation = sourceThumbnailPrewarmGeneration
        let service = service
        defer {
            if sourceThumbnailPrewarmGeneration == generation {
                sourceThumbnailPrewarmTask = nil
                sourceThumbnailPrewarmProgress = nil
                sourceThumbnailPrewarmTargetSourceIDs = []
            }
        }

        var totalWarmed = 0
        var totalReused = 0
        var totalIneligible = 0
        var totalFailed = 0
        var totalAssets = 0
        var failedSourceCount = 0

        for (sourceIndex, sourceID) in sourceIDs.enumerated() {
            guard sourceThumbnailPrewarmGeneration == generation, !Task.isCancelled else { return }
            sourceThumbnailPrewarmTargetSourceIDs = Array(sourceIDs[sourceIndex...])
            let sourceDisplayName = sources.first(where: { $0.id == sourceID })?.displayName
                ?? "来源"
            sourceThumbnailPrewarmProgress = SourceThumbnailPrewarmProgress(
                sourceID: sourceID,
                sourceDisplayName: sourceDisplayName,
                kind: kind,
                completed: 0,
                total: 0,
                warmed: 0,
                failed: 0,
                completedSourceCount: sourceIndex,
                totalSourceCount: sourceIDs.count
            )
            guard let result = await runSourceThumbnailPrewarm(
                sourceID: sourceID,
                sourceDisplayName: sourceDisplayName,
                kind: kind,
                sourceIndex: sourceIndex,
                totalSourceCount: sourceIDs.count,
                generation: generation,
                service: service
            ) else {
                guard sourceThumbnailPrewarmGeneration == generation, !Task.isCancelled else { return }
                failedSourceCount += 1
                continue
            }
            totalWarmed += result.warmed
            totalReused += result.reused
            totalIneligible += result.ineligible
            totalFailed += result.failed
            totalAssets += result.total
        }

        guard sourceThumbnailPrewarmGeneration == generation else { return }
        if kind == .originalAspect, totalWarmed > 0 {
            originalAspectThumbnailCacheGeneration &+= 1
        }

        if isAllSourcesRequest || sourceIDs.count > 1 {
            notice = switch kind {
            case .square:
                .allSourceThumbnailPrewarmCompleted(
                    sourceCount: sourceIDs.count,
                    warmed: totalWarmed,
                    reused: totalReused,
                    ineligible: totalIneligible,
                    failed: totalFailed,
                    total: totalAssets,
                    failedSourceCount: failedSourceCount
                )
            case .originalAspect:
                .allSourceOriginalAspectThumbnailPrewarmCompleted(
                    sourceCount: sourceIDs.count,
                    warmed: totalWarmed,
                    reused: totalReused,
                    ineligible: totalIneligible,
                    failed: totalFailed,
                    total: totalAssets,
                    failedSourceCount: failedSourceCount
                )
            }
        } else if failedSourceCount > 0 {
            notice = kind == .square
                ? .sourceThumbnailPrewarmFailed
                : .sourceOriginalAspectThumbnailPrewarmFailed
        } else {
            let sourceDisplayName = sources.first(where: { $0.id == sourceIDs[0] })?.displayName
                ?? "来源"
            notice = switch kind {
            case .square:
                .sourceThumbnailPrewarmCompleted(
                    sourceDisplayName: sourceDisplayName,
                    warmed: totalWarmed,
                    reused: totalReused,
                    ineligible: totalIneligible,
                    failed: totalFailed,
                    total: totalAssets
                )
            case .originalAspect:
                .sourceOriginalAspectThumbnailPrewarmCompleted(
                    sourceDisplayName: sourceDisplayName,
                    warmed: totalWarmed,
                    reused: totalReused,
                    ineligible: totalIneligible,
                    failed: totalFailed,
                    total: totalAssets
                )
            }
        }
    }

    private func runSourceThumbnailPrewarm(
        sourceID: UUID,
        sourceDisplayName: String,
        kind: SourceThumbnailPrewarmKind,
        sourceIndex: Int,
        totalSourceCount: Int,
        generation: Int,
        service: any LibraryWorkspacePort
    ) async -> SourceThumbnailPrewarmResult? {

        var assets: [AssetGridItemProjection] = []
        do {
            var cursor: AssetPageCursor?
            // Match the workspace "no search" filter shape (empty string, not nil).
            let filter = AssetPageFilter(sourceIDs: [sourceID], searchText: "")
            var pageCount = 0
            repeat {
                guard sourceThumbnailPrewarmGeneration == generation, !Task.isCancelled else { return nil }
                pageCount += 1
                // Safety cap: production pages are 100 items; this bounds pathological cursors.
                guard pageCount <= 100_000 else { break }
                let page = try service.fetchAssetPage(
                    filter: filter,
                    sort: .newest,
                    cursor: cursor
                )
                // Fail closed on a stuck cursor so a bad page implementation cannot spin forever.
                if page.items.isEmpty {
                    break
                }
                assets.append(contentsOf: page.items)
                let next = page.nextCursor
                if next == cursor {
                    break
                }
                cursor = next
            } while cursor != nil
        } catch {
            return nil
        }

        guard sourceThumbnailPrewarmGeneration == generation else { return nil }
        var cachedAssetIDs: Set<UUID> = []
        switch kind {
        case .square:
            do {
                cachedAssetIDs = try await service.cachedSquareThumbnailAssetIDs(
                    sourceID: sourceID
                )
            } catch {
                // Inventory failure falls back to the previous safe behavior for
                // eligible assets. Cache hits still avoid regeneration inside the loader.
            }
        case .originalAspect:
            do {
                cachedAssetIDs = try await service.cachedOriginalAspectThumbnailAssetIDs(
                    sourceID: sourceID
                )
            } catch {
                for asset in assets {
                    guard sourceThumbnailPrewarmGeneration == generation, !Task.isCancelled else {
                        return nil
                    }
                    do {
                        if try await service.loadOriginalAspectThumbnailIfCached(
                            assetID: asset.assetID
                        ) != nil {
                            cachedAssetIDs.insert(asset.assetID)
                        }
                    } catch is CancellationError {
                        return nil
                    } catch {
                        // A failed cache probe must not prevent repair through explicit prewarm.
                    }
                }
            }
        }

        let listedAssetIDs = Set(assets.map(\.assetID))
        cachedAssetIDs.formIntersection(listedAssetIDs)
        let assetsToWarm = assets.filter {
            !cachedAssetIDs.contains($0.assetID) && Self.canGenerateThumbnail(for: $0)
        }
        let reused = cachedAssetIDs.count
        let ineligible = max(0, assets.count - reused - assetsToWarm.count)
        let assetIDsToWarm = assetsToWarm.map(\.assetID)

        guard sourceThumbnailPrewarmGeneration == generation else { return nil }
        sourceThumbnailPrewarmProgress = SourceThumbnailPrewarmProgress(
            sourceID: sourceID,
            sourceDisplayName: sourceDisplayName,
            kind: kind,
            completed: 0,
            total: assetIDsToWarm.count,
            warmed: 0,
            failed: 0,
            reused: reused,
            ineligible: ineligible,
            completedSourceCount: sourceIndex,
            totalSourceCount: totalSourceCount
        )

        var warmed = 0
        var failed = 0
        for (index, assetID) in assetIDsToWarm.enumerated() {
            guard sourceThumbnailPrewarmGeneration == generation, !Task.isCancelled else { return nil }
            do {
                try Task.checkCancellation()
                switch kind {
                case .square:
                    let payload = try await service.loadThumbnailPayload(assetID: assetID, contentRevision: nil)
                    guard sourceThumbnailPrewarmGeneration == generation, !Task.isCancelled else { return nil }
                    rememberThumbnailData(payload.data, for: assetID, contentRevision: payload.contentRevision)
                case .originalAspect:
                    _ = try await service.prewarmOriginalAspectThumbnail(assetID: assetID)
                    guard sourceThumbnailPrewarmGeneration == generation, !Task.isCancelled else { return nil }
                }
                warmed += 1
            } catch is CancellationError {
                return nil
            } catch {
                guard sourceThumbnailPrewarmGeneration == generation else { return nil }
                failed += 1
            }
            guard sourceThumbnailPrewarmGeneration == generation else { return nil }
            sourceThumbnailPrewarmProgress = SourceThumbnailPrewarmProgress(
                sourceID: sourceID,
                sourceDisplayName: sourceDisplayName,
                kind: kind,
                completed: index + 1,
                total: assetIDsToWarm.count,
                warmed: warmed,
                failed: failed,
                reused: reused,
                ineligible: ineligible,
                completedSourceCount: sourceIndex,
                totalSourceCount: totalSourceCount
            )
        }

        guard sourceThumbnailPrewarmGeneration == generation else { return nil }
        return SourceThumbnailPrewarmResult(
            warmed: warmed,
            reused: reused,
            ineligible: ineligible,
            failed: failed,
            total: assets.count
        )
    }

    private static func canGenerateThumbnail(for asset: AssetGridItemProjection) -> Bool {
        guard asset.sourceState == .active, asset.availability == .available else {
            return false
        }
        return switch asset.mediaKind {
        case .image:
            ApprovedSourceMediaTypes.contains(asset.mediaType)
        case .video:
            ApprovedSourceMediaTypes.isVideoMediaType(asset.mediaType)
                && (asset.durationMs ?? 0) > 0
        }
    }

    func exportPortableUserData() async {
        guard !isExportingPortableData else { return }
        notice = nil
        guard let parentDirectoryURL = service.choosePortableExportDirectory() else { return }

        isExportingPortableData = true
        defer { isExportingPortableData = false }
        let service = service
        do {
            let result = try await Self.offMain {
                try service.exportPortableUserData(to: parentDirectoryURL)
            }
            notice = .portableExportCompleted(
                bundleName: result.bundleURL.lastPathComponent,
                recordCount: result.totalRecordCount
            )
        } catch PortableCatalogExportError.destinationOverlapsSource {
            notice = .portableExportDestinationOverlapsSource
        } catch PortableCatalogExportError.destinationIsolationIndeterminate {
            notice = .portableExportIsolationIndeterminate
        } catch {
            notice = .portableExportFailed
        }
    }

    func refreshPreviewCacheUsage() async {
        let service = service
        do {
            let usage = try await Self.offMain {
                (
                    preview: try service.fetchPreviewCacheUsage(),
                    photosOriginals: try service.fetchPhotosOriginalStorageUsage()
                )
            }
            previewCacheUsage = usage.preview
            photosOriginalStorageUsage = usage.photosOriginals
            appStorageLocation = service.fetchAppStorageLocation()
        } catch {
            notice = .previewCacheActionFailed
        }
    }

    func chooseExternalAppStorageLocation() async {
        guard !isChoosingAppStorageLocation else { return }
        isChoosingAppStorageLocation = true
        notice = nil
        defer { isChoosingAppStorageLocation = false }

        do {
            switch try await service.chooseExternalAppStorageLocation() {
            case .cancelled:
                return
            case let .restartRequired(status):
                appStorageLocation = status
                notice = .appStorageLocationRequiresRestart
            }
        } catch {
            notice = .appStorageLocationActionFailed
        }
    }

    func refreshLocalModelServiceHealth() async {
        guard let localModelSuggestions else {
            localModelServiceHealthState = .unavailable
            return
        }
        localModelServiceHealthState = .checking
        do {
            switch try await localModelSuggestions.client.serviceHealth() {
            case let .ready(serviceVersion, provider):
                localModelServiceHealthState = .ready(
                    serviceVersion: serviceVersion,
                    provider: provider
                )
            case let .degraded(serviceVersion):
                localModelServiceHealthState = .degraded(
                    serviceVersion: serviceVersion
                )
            }
        } catch {
            localModelServiceHealthState = .unavailable
        }
    }

    func clearPreviewCache() async {
        guard !isClearingPreviewCache else { return }
        isClearingPreviewCache = true
        notice = nil
        defer { isClearingPreviewCache = false }
        let service = service
        do {
            let result = try await service.clearPreviewCache()
            previewCacheUsage = try await Self.offMain {
                try service.fetchPreviewCacheUsage()
            }
            notice = .previewCacheCleared(
                removedEntries: result.removedEntries,
                partialReclaim: result.partialReclaim
            )
        } catch {
            notice = .previewCacheActionFailed
            await refreshPreviewCacheUsage()
        }
    }

    var canClearPhotosOriginalStorage: Bool {
        photosOriginalStorageUsage.entryCount > 0
            && !isAnalyzingLibrarySlimming
            && !isClearingPhotosOriginalStorage
    }

    func clearPhotosOriginalStorage() async {
        guard canClearPhotosOriginalStorage else { return }
        isClearingPhotosOriginalStorage = true
        notice = nil
        defer { isClearingPhotosOriginalStorage = false }
        let service = service
        do {
            let result = try await Self.offMain {
                try service.clearPhotosOriginalStorage()
            }
            photosOriginalStorageUsage = try await Self.offMain {
                try service.fetchPhotosOriginalStorageUsage()
            }
            notice = .photosOriginalStorageCleared(
                removedEntries: result.removedEntries,
                partialReclaim: result.partialReclaim
            )
        } catch {
            notice = .photosOriginalStorageActionFailed
            do {
                photosOriginalStorageUsage = try await Self.offMain {
                    try service.fetchPhotosOriginalStorageUsage()
                }
            } catch {
                // Preserve the last known usage when refresh also fails.
            }
        }
    }

    func refreshJobActivity() async {
        let service = service
        do {
            jobActivityItems = try await Self.offMain {
                try service.fetchJobActivity()
            }
        } catch {
            notice = .jobActivityActionFailed
        }
    }

    func isApplyingJobActivityAction(_ jobID: UUID) -> Bool {
        jobActivityActionInFlightIDs.contains(jobID)
    }

    func applyJobActivityAction(_ action: JobActivityAction, to jobID: UUID) async {
        guard let item = jobActivityItems.first(where: { $0.id == jobID }),
              item.availableActions.contains(action),
              !jobActivityActionInFlightIDs.contains(jobID)
        else {
            return
        }
        jobActivityActionInFlightIDs.insert(jobID)
        notice = nil
        defer { jobActivityActionInFlightIDs.remove(jobID) }
        let service = service
        do {
            jobActivityItems = try await Self.offMain {
                try service.applyJobActivityAction(action, jobID: jobID)
                return try service.fetchJobActivity()
            }
            if action == .resume {
                switch item.kind {
                case .folderReconcile, .photosReconcile:
                    startCatalogReconcileRunnerIfNeeded()
                case .personalizationSuggestions, .standardSuggestions:
                    startPersonalizationRunnerIfNeeded()
                case .librarySlimmingAnalysis,
                     .librarySlimmingSourceIndex,
                     .librarySlimmingPurge,
                     .background:
                    break
                }
            }
            await refreshReviewState()
        } catch {
            if let refreshed = try? await Self.offMain({ try service.fetchJobActivity() }) {
                jobActivityItems = refreshed
            }
            await refreshReviewState()
            notice = .jobActivityActionFailed
        }
    }

    func connectFolder() async {
        guard !isBusy else { return }
        phase = .scanning
        do {
            switch try await service.connectFolder() {
            case .cancelled:
                await reload(runPendingJobs: false)
            case .connected:
                await reload(runPendingJobs: true)
            }
        } catch {
            phase = .failed(.connectionFailed)
        }
    }

    func connectPhotos() async {
        guard !isBusy else { return }
        notice = nil
        do {
            let outcome = try await service.connectPhotos()
            let service = service
            sources = try await Self.offMain { try service.fetchSources() }
            switch outcome {
            case .connected:
                phase = .scanning
                await loadFirstPage()
                startCatalogReconcileRunnerIfNeeded()
            case .alreadyConnected:
                phase = sources.isEmpty ? .empty : .content
                notice = .photosAlreadyConnected
            }
        } catch PhotosLibraryError.authorizationDenied, PhotosLibraryError.authorizationRestricted {
            let service = service
            if let refreshed = try? await Self.offMain({ try service.fetchSources() }) {
                sources = refreshed
            }
            phase = sources.isEmpty ? .empty : .content
            notice = .photosAuthorizationRequired
        } catch {
            phase = .failed(.connectionFailed)
        }
    }

    func rebindPhotos(from unavailableSourceID: UUID) async {
        guard !isBusy,
              sources.contains(where: {
                  $0.id == unavailableSourceID && $0.kind == .photos && $0.state == .unavailable
              })
        else {
            return
        }
        let previousPhase = phase
        notice = nil
        phase = .scanning
        do {
            _ = try await service.rebindPhotos(unavailableSourceID: unavailableSourceID)
            let service = service
            sources = try await Self.offMain { try service.fetchSources() }
            await loadFirstPage()
            startCatalogReconcileRunnerIfNeeded()
        } catch PhotosLibraryError.authorizationDenied, PhotosLibraryError.authorizationRestricted {
            phase = previousPhase
            notice = .photosAuthorizationRequired
        } catch {
            phase = previousPhase
            notice = .sourceActionFailed
        }
    }

    func reauthorizeSource(_ sourceID: UUID) async {
        guard !isBusy else { return }
        let previousPhase = phase
        notice = nil
        do {
            if sources.first(where: { $0.id == sourceID })?.kind == .photos {
                try await service.reactivatePhotosLibrary(sourceID: sourceID)
                let service = service
                sources = try await Self.offMain { try service.fetchSources() }
                await loadFirstPage()
                startCatalogReconcileRunnerIfNeeded()
                notice = .photosSyncQueued
                return
            }
            switch try await service.reauthorizeFolder(sourceID: sourceID) {
            case .cancelled:
                return
            case .reauthorized:
                break
            }

            let service = service
            sources = try await Self.offMain { try service.fetchSources() }
            await loadFirstPage()
            startCatalogReconcileRunnerIfNeeded()
        } catch {
            phase = previousPhase
            notice = .sourceActionFailed
        }
    }

    func refreshFolderMutationAuthorization(_ sourceID: UUID) async {
        guard !isBusy,
              sources.contains(where: {
                  $0.id == sourceID && $0.kind == .folder && $0.state == .active
              }),
              let mutationAuthorization = librarySlimmingMutationAuthorization
        else { return }
        do {
            switch try await mutationAuthorization.authorizeMutation(sourceID: sourceID) {
            case .authorized:
                librarySlimmingStatusMessage = "已更新来源回收权限，可以重新执行删除或恢复。"
            case .cancelled:
                return
            }
        } catch {
            notice = .sourceActionFailed
        }
    }

    var sourceAccessAuthorizationTargetCount: Int {
        sources.filter { source in
            switch source.kind {
            case .folder:
                source.state == .unavailable || source.state == .authorizationRequired
            case .photos:
                source.state == .authorizationRequired
            }
        }.count
    }

    var sourceMutationAuthorizationTargetCount: Int {
        guard librarySlimmingMutationAuthorization != nil else { return 0 }
        return sources.filter { $0.kind == .folder && $0.state == .active }.count
    }

    var canRequestPhotosLibraryWriteAuthorization: Bool {
        photosLibraryMutation != nil
            && sources.contains { $0.kind == .photos && $0.state == .active }
    }

    func reauthorizeAllSourcesRequiringAccess() async {
        guard !isBusy else { return }
        let targets = orderedSources.filter { source in
            switch source.kind {
            case .folder:
                source.state == .unavailable || source.state == .authorizationRequired
            case .photos:
                source.state == .authorizationRequired
            }
        }
        guard !targets.isEmpty else { return }

        isBatchAuthorizingSources = true
        notice = nil
        defer { isBatchAuthorizingSources = false }
        var completed = 0
        do {
            for source in targets {
                switch source.kind {
                case .folder:
                    switch try await service.reauthorizeFolder(sourceID: source.id) {
                    case .cancelled:
                        let service = service
                        sources = try await Self.offMain { try service.fetchSources() }
                        await loadFirstPage()
                        startCatalogReconcileRunnerIfNeeded()
                        notice = .sourceAccessAuthorizationBatchCancelled(
                            completed: completed,
                            total: targets.count
                        )
                        return
                    case .reauthorized:
                        break
                    }
                case .photos:
                    try await service.reactivatePhotosLibrary(sourceID: source.id)
                }
                completed += 1
            }
            let service = service
            sources = try await Self.offMain { try service.fetchSources() }
            await loadFirstPage()
            startCatalogReconcileRunnerIfNeeded()
            notice = .sourceAccessAuthorizationBatchCompleted(sourceCount: completed)
        } catch {
            let service = service
            if let refreshed = try? await Self.offMain({ try service.fetchSources() }) {
                sources = refreshed
                await loadFirstPage()
            }
            notice = .sourceActionFailed
        }
    }

    func refreshAllFolderMutationAuthorizations() async {
        guard !isBusy, let mutationAuthorization = librarySlimmingMutationAuthorization else {
            return
        }
        let targets = orderedSources.filter { $0.kind == .folder && $0.state == .active }
        guard !targets.isEmpty else { return }

        isBatchAuthorizingSources = true
        notice = nil
        defer { isBatchAuthorizingSources = false }
        var completed = 0
        do {
            for source in targets {
                switch try await mutationAuthorization.authorizeMutation(sourceID: source.id) {
                case .authorized:
                    completed += 1
                case .cancelled:
                    notice = .sourceMutationAuthorizationBatchCancelled(
                        completed: completed,
                        total: targets.count
                    )
                    return
                }
            }
            librarySlimmingStatusMessage = "已更新全部 \(completed) 个文件夹来源的回收权限。"
            notice = .sourceMutationAuthorizationBatchCompleted(sourceCount: completed)
        } catch {
            notice = .sourceActionFailed
        }
    }

    func requestPhotosLibraryWriteAuthorization(for sourceID: UUID) async {
        guard !isBusy,
              sources.contains(where: {
                  $0.id == sourceID && $0.kind == .photos && $0.state == .active
              }),
              let photosLibraryMutation
        else { return }
        let auth = await photosLibraryMutation.requestAuthorization()
        switch auth {
        case .authorized:
            librarySlimmingStatusMessage = "已获得照片库写入权限，可以重新执行移入回收站。"
        case .denied, .restricted:
            librarySlimmingStatusMessage =
                "未获得照片库写入权限，请在系统设置中允许 ImageAll 访问照片库后重试。"
        case .notDetermined:
            librarySlimmingStatusMessage = "尚未完成照片库写入授权，请重试。"
        }
    }

    func disableSource(_ sourceID: UUID) async {
        guard !isBusy else { return }
        notice = nil
        do {
            _ = try await service.disableFolderSource(sourceID: sourceID)
            let service = service
            sources = try await Self.offMain { try service.fetchSources() }
            await loadFirstPage()
            await refreshJobActivity()
            if let source = sources.first(where: { $0.id == sourceID }) {
                notice = .sourceDisabled(displayName: source.displayName)
            }
        } catch {
            notice = .sourceActionFailed
        }
    }

    func deleteSource(_ sourceID: UUID) async -> Bool {
        guard !isBusy,
              let source = sources.first(where: { $0.id == sourceID })
        else { return false }
        notice = nil
        stopSourceThumbnailPrewarmForDeletion(sourceID: sourceID)
        let service = service
        do {
            let outcome = try await service.deleteLibrarySource(sourceID: sourceID)
            selectedSourceID = nil
            selectedFolderScope = nil
            sourceFolderCacheRevision &+= 1
            sourceFolderBranches = sourceFolderBranches.filter { branchID, _ in
                branchID.sourceID != sourceID
            }
            sourceFolderSearchRequestIDs.removeValue(forKey: sourceID)
            sourceFolderSearchStates.removeValue(forKey: sourceID)
            sourceOrderPreferences.remove(sourceID)
            sourceOrderRevision &+= 1
            if var selectedSourceIDs = librarySlimmingCatalogSourceIDs {
                selectedSourceIDs.remove(sourceID)
                librarySlimmingCatalogSourceIDs = selectedSourceIDs
            }
            if librarySlimmingRecycleSourceFilterID == sourceID {
                librarySlimmingRecycleSourceFilterID = nil
            }
            librarySlimmingCatalogRefreshSourceIDs.remove(sourceID)
            sourceSimilarityIndexStatus = nil
            assetPageRequestID = UUID()
            reviewPageRequestID = UUID()
            thumbnailLoads.withLock {
                $0.epoch &+= 1
                $0.cache.removeAll()
            }
            resetThumbnailRecoveryForContextChange()
            decodedThumbnailCache.removeAll()
            selectedAssetIDs = []
            selectedReviewItemID = nil
            isSinglePhotoPresented = false
            inspectorDetail = nil
            inspectorTags = []
            await reload(runPendingJobs: false)
            notice = .sourceDeleted(
                displayName: source.displayName,
                assetCount: outcome.deletedAssetCount
            )
            return true
        } catch let error as DeleteLibrarySourceError {
            if case let .unresolvedRecycleEntries(blockers) = error {
                notice = .sourceDeletionBlockedByRecycle(
                    sourceID: sourceID,
                    displayName: source.displayName,
                    blockers: blockers
                )
            } else {
                notice = .sourceActionFailed
            }
            return false
        } catch {
            notice = .sourceActionFailed
            return false
        }
    }

    private func stopSourceThumbnailPrewarmForDeletion(sourceID: UUID) {
        if sourceThumbnailPrewarmTargetSourceIDs.contains(sourceID) {
            sourceThumbnailPrewarmGeneration &+= 1
            sourceThumbnailPrewarmTask?.cancel()
            sourceThumbnailPrewarmTask = nil
            sourceThumbnailPrewarmProgress = nil
            sourceThumbnailPrewarmTargetSourceIDs = []
        }
        if let suspended = suspendedSourceThumbnailPrewarm {
            let remaining = suspended.sourceIDs.filter { $0 != sourceID }
            suspendedSourceThumbnailPrewarm = remaining.isEmpty
                ? nil
                : (remaining, suspended.kind)
        }
        idleThumbnailPrewarmController?.noteUserInteraction()
    }

    func interruptedImports(sourceID: UUID) async throws -> [InterruptedFolderImport] {
        let service = service
        return try await Self.offMain { try service.interruptedImports(sourceID: sourceID) }
    }

    func cleanInterruptedImport(sourceID: UUID, batchID: UUID) async throws {
        let service = service
        try await Self.offMain { try service.cleanInterruptedImport(sourceID: sourceID, batchID: batchID) }
    }

    func importMedia(sourceID: UUID, inputs: [URL]) async throws -> String {
        guard !isBusy else { throw FolderMediaImportError.changed }
        isImportingMedia = true
        defer { isImportingMedia = false }
        let service = service
        let result = try await Self.offMain { try service.importMedia(sourceID: sourceID, inputs: inputs) }
        do {
            try await Self.offMain { try service.enqueueReconcile(sourceIDs: [sourceID]) }
            startCatalogReconcileRunnerIfNeeded()
            return "已复制 \(result.count) 个媒体文件，正在更新来源索引。保存于 \(result.directory.lastPathComponent)。"
        } catch {
            return "已复制 \(result.count) 个媒体文件，索引刷新失败；请对原来源执行“立即重扫”，无需再次导入。保存于 \(result.directory.lastPathComponent)。"
        }
    }

    func rescan() async {
        guard !isBusy, !sources.isEmpty else { return }
        if let selectedSourceID, isPhotosSource(selectedSourceID) {
            await syncPhotosLibrary(sourceID: selectedSourceID)
            return
        }
        if selectedSourceID == nil,
           sources.count == 1,
           let photosSource = sources.first,
           photosSource.kind == .photos,
           photosSource.state == .active
        {
            await syncPhotosLibrary(sourceID: photosSource.id)
            return
        }
        let service = service
        let sourceIDs = selectedSourceID.map { [$0] } ?? sources.map(\.id)
        do {
            try await Self.offMain {
                try service.enqueueReconcile(sourceIDs: sourceIDs)
            }
        } catch {
            if items.isEmpty {
                phase = .failed(.scanFailed)
            } else {
                notice = .backgroundScanFailed
            }
            return
        }
        startCatalogReconcileRunnerIfNeeded()
    }

    func refreshAllSources() async {
        guard !isBusy else { return }
        let activeSources = orderedSources.filter { $0.state == .active }
        guard !activeSources.isEmpty else { return }

        notice = nil
        let folderSourceIDs = activeSources.filter { $0.kind == .folder }.map(\.id)
        let photosSourceIDs = activeSources.filter { $0.kind == .photos }.map(\.id)
        do {
            if !folderSourceIDs.isEmpty {
                let service = service
                try await Self.offMain {
                    try service.enqueueReconcile(sourceIDs: folderSourceIDs)
                }
            }
            for sourceID in photosSourceIDs {
                try await service.syncPhotosLibrary(sourceID: sourceID)
            }
            startCatalogReconcileRunnerIfNeeded()
            notice = .allSourcesRefreshQueued(sourceCount: activeSources.count)
        } catch {
            notice = .sourceActionFailed
        }
    }

    func syncPhotosLibrary(sourceID: UUID) async {
        guard !isBusy else { return }
        notice = nil
        do {
            try await enqueuePhotosLibrarySync(sourceID: sourceID)
            notice = .photosSyncQueued
        } catch {
            notice = .sourceActionFailed
        }
    }

    private func enqueuePhotosLibrarySync(sourceID: UUID) async throws {
        let service = service
        try await service.syncPhotosLibrary(sourceID: sourceID)
        startCatalogReconcileRunnerIfNeeded()
    }

    /// Startup-only integrity check: enqueue full repair when the catalog is
    /// clearly incomplete, otherwise a quiet incremental sync only when the
    /// source is not already reconcile-clean. Source switching must not re-run
    /// this — that caused visible grid flicker.
    private func ensurePhotosLibraryIndexed(sourceID: UUID) async {
        let service = service
        do {
            let hasActiveReconcile = try await Self.offMain {
                try service.fetchJobActivity().contains { item in
                    guard item.sourceID == sourceID,
                          item.kind == .photosReconcile
                    else {
                        return false
                    }
                    switch item.state {
                    case .pending, .running, .paused, .retryableFailed:
                        return true
                    case .completed, .terminalFailed, .cancelled:
                        return false
                    }
                }
            }
            if hasActiveReconcile {
                // The queued/running reconcile already owns the complete
                // PhotoKit enumeration. Avoid a second startup count walking
                // every asset in parallel and competing with that durable job.
                startCatalogReconcileRunnerIfNeeded()
                return
            }
            let needsFullRepair = try await Self.offMain {
                let libraryCount = try service.photosLibrarySupportedImageCount()
                let catalogCount = try service.photosCatalogAssetCount(sourceID: sourceID)
                guard libraryCount > 0 else { return false }
                return catalogCount * 100 < libraryCount * 95
            }
            var enqueuedWork = false
            if needsFullRepair {
                try await service.requestPhotosFullRepair(sourceID: sourceID)
                enqueuedWork = true
            } else {
                let isClean = try await Self.offMain {
                    try service.sourceIsReconcileClean(sourceID: sourceID)
                }
                if !isClean {
                    try await service.syncPhotosLibrary(sourceID: sourceID)
                    enqueuedWork = true
                }
            }
            if enqueuedWork {
                startCatalogReconcileRunnerIfNeeded()
            }
        } catch {
            // Startup self-heal stays silent; toolbar actions still surface errors.
        }
    }

    func requestPhotosFullRepair(sourceID: UUID) async {
        guard !isBusy else { return }
        notice = nil
        let service = service
        do {
            try await service.requestPhotosFullRepair(sourceID: sourceID)
            startCatalogReconcileRunnerIfNeeded()
            notice = .photosFullRepairQueued
        } catch {
            notice = .sourceActionFailed
        }
    }

    var hasActiveTagFilters: Bool {
        !selectedTagFilterIDs.isEmpty || !excludedTagFilterIDs.isEmpty
    }

    func tagFilterSummaryText() -> String? {
        Self.makeTagFilterSummaryText(
            tags: tags,
            includedTagIDs: selectedTagFilterIDs,
            excludedTagIDs: excludedTagFilterIDs,
            matchMode: tagMatchMode
        )
    }

    static func makeTagFilterSummaryText(
        tags: [TagListItem],
        includedTagIDs: Set<UUID>,
        excludedTagIDs: Set<UUID>,
        matchMode: TagMatchMode
    ) -> String? {
        let tagNames = Dictionary(uniqueKeysWithValues: tags.map { ($0.id, $0.displayName) })
        let includedNames = includedTagIDs.compactMap { tagNames[$0] }.sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
        let excludedNames = excludedTagIDs.compactMap { tagNames[$0] }.sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
        guard !includedNames.isEmpty || !excludedNames.isEmpty else { return nil }

        var parts: [String] = []
        if !includedNames.isEmpty {
            let joiner = matchMode == .all ? " 且 " : " 或 "
            parts.append(includedNames.joined(separator: joiner))
        }
        if !excludedNames.isEmpty {
            parts.append("排除 " + excludedNames.joined(separator: "、"))
        }
        return parts.joined(separator: " · ")
    }

    private func publishTagMutationNotice(
        count: Int,
        tagDisplayName: String,
        action: LibraryTagMutationFeedbackKind
    ) {
        guard count > 0 else { return }
        notice = .tagBatchMutationApplied(
            count: count,
            tagDisplayName: tagDisplayName,
            action: action
        )
    }

    private func tagDisplayName(for tagID: UUID) -> String {
        tags.first(where: { $0.id == tagID })?.displayName ?? "标签"
    }

    private static func tagMutationFeedbackKind(
        for action: LibraryTagDecisionAction
    ) -> LibraryTagMutationFeedbackKind {
        switch action {
        case .accept: .accepted
        case .reject: .rejected
        case .clear: .cleared
        }
    }

    func selectSource(_ sourceID: UUID?) async {
        guard selectedSourceID != sourceID || selectedFolderScope != nil else { return }
        stopVideoHoverPlayback()
        videoViewingSession.stop()
        selectedSourceID = sourceID
        selectedFolderScope = nil
        // Navigation only swaps the visible filter. Photos integrity / sync is
        // handled once at start() so switching sources stays flicker-free.
        await loadFirstPage(remountGrid: true)
        await refreshSourceSimilarityIndexStatus()
    }

    func beginBrowsingNavigation() -> UUID {
        stopVideoHoverPlayback()
        videoViewingSession.stop()
        let requestID = UUID()
        browsingNavigationRequestID = requestID
        // Invalidate a page query started by the prior sidebar selection even
        // before the newest navigation task gets scheduled on the main actor.
        assetPageRequestID = UUID()
        thumbnailLoads.withLock { $0.epoch &+= 1 }
        resetThumbnailRecoveryForContextChange()
        return requestID
    }

    func navigate(
        to destination: LibraryBrowsingDestination,
        requestID: UUID
    ) async {
        guard browsingNavigationRequestID == requestID else { return }

        switch destination {
        case .galleryOverview, .worldMap:
            isBrowsingFavorites = false
            cancelPendingLibrarySlimmingSeedAnalyze()
            clearReviewModeState()
            worldMapGalleryScope = nil
            guard browsingNavigationRequestID == requestID else { return }
        case .reviewSuggestions:
            isBrowsingFavorites = false
            cancelPendingLibrarySlimmingSeedAnalyze()
            worldMapGalleryScope = nil
            // Re-check before mutating: a newer sidebar selection may have
            // invalidated this request between the top guard and this case.
            guard browsingNavigationRequestID == requestID else { return }
            await enterReviewOverview()
            guard browsingNavigationRequestID == requestID else { return }
        case .contextualTagFeed:
            isBrowsingFavorites = false
            cancelPendingLibrarySlimmingSeedAnalyze()
            clearReviewModeState()
            worldMapGalleryScope = nil
            guard browsingNavigationRequestID == requestID else { return }
            await refreshContextualTagFeed(generateRecentAnchors: true)
            guard browsingNavigationRequestID == requestID else { return }
        case .trainingWorkspace:
            isBrowsingFavorites = false
            cancelPendingLibrarySlimmingSeedAnalyze()
            clearReviewModeState()
            worldMapGalleryScope = nil
            guard browsingNavigationRequestID == requestID else { return }
            await refreshTrainingWorkspace(presentation: .automatic)
        case .librarySlimming:
            isBrowsingFavorites = false
            clearReviewModeState()
            worldMapGalleryScope = nil
            guard browsingNavigationRequestID == requestID else { return }
            await refreshLibrarySlimmingAnalysisJobs()
            if librarySlimmingAnalysisJobID == nil, let latest = librarySlimmingAnalysisJobs.first {
                await loadLibrarySlimmingAnalysisJob(latest.id)
            }
            await consumePendingLibrarySlimmingSeedAnalyzeIfNeeded(
                navigationRequestID: requestID
            )

        case .all, .favorites, .untagged, .source, .folder, .worldMapGallery:
            cancelPendingLibrarySlimmingSeedAnalyze()
            clearReviewModeState()
            applyGalleryBrowsingFilters(for: destination)
            await loadFirstPage(remountGrid: true)
            guard browsingNavigationRequestID == requestID else { return }
            await refreshReviewState()
        }
    }

    func loadMoreIfNeeded(
        currentAssetID: UUID,
        visibleItemCount: Int = 1
    ) async {
        guard LibraryGridPagingPolicy.shouldLoadMore(
            currentAssetID: currentAssetID,
            orderedAssetIDs: items.lazy.map(\.assetID),
            visibleItemCount: visibleItemCount
        ),
              let cursor = nextCursor,
              !isLoadingMore
        else {
            return
        }
        isLoadingMore = true
        defer { isLoadingMore = false }

        let service = service
        let filter = currentFilter
        let sort = sort
        let requestID = assetPageRequestID
        do {
            let result = try await Self.offMain {
                let page = try service.fetchAssetPage(filter: filter, sort: sort, cursor: cursor)
                let favorites = try service.fetchFavoriteStates(assetIDs: page.items.map(\.assetID))
                return (page, favorites)
            }
            let page = result.0
            guard assetPageRequestID == requestID else { return }
            mergeFavoriteStates(result.1)
            items.append(contentsOf: page.items)
            nextCursor = page.nextCursor
        } catch {
            guard assetPageRequestID == requestID else { return }
            phase = .failed(.catalogFailed)
        }
    }

    /// Soft-restores existing source authorizations (Photos TCC + folder bookmarks)
    /// without presenting pickers for every source.
    private func restoreDefaultSourceAuthorizations() async {
        do {
            try await service.restoreDefaultSourceAuthorizations()
            let service = service
            publishSourceAccessChanges(try await Self.offMain { try service.fetchSources() })
        } catch {
            // Keep previous source list; user can still reauthorize manually.
        }
    }

    private func publishSourceAccessChanges(_ refreshed: [LibrarySourceSummary]) {
        guard refreshed != sources else { return }
        let inaccessibleIDs = Set(sources.filter { $0.state != .active }.map(\.id))
        let restoredIDs = Set(refreshed.filter {
            $0.state == .active && inaccessibleIDs.contains($0.id)
        }.map(\.id))
        sources = refreshed
        if items.contains(where: { restoredIDs.contains($0.sourceID) }) {
            // Retry visible placeholders through the existing thumbnail task
            // identity; this does not enqueue a source scan or a prewarm job.
            thumbnailRecoveryGeneration &+= 1
        }
    }

    func thumbnailData(assetID: UUID, contentRevision: Int? = nil) async -> Data? {
        if case let .loaded(data) = await loadThumbnailResult(assetID: assetID, contentRevision: contentRevision) {
            return data
        }
        return nil
    }

    func cachedThumbnailData(for assetID: UUID, contentRevision: Int? = nil) -> Data? {
        thumbnailLoads.withLock { $0.cache.data(for: assetID, contentRevision: contentRevision) }
    }

    func thumbnailCacheVersion(for assetID: UUID) -> Int {
        thumbnailLoads.withLock { $0.cache.version(for: assetID) }
    }

    func cachedThumbnailImage(
        for assetID: UUID,
        contentRevision: Int,
        aspectMode: LibraryThumbnailAspectMode
    ) -> NSImage? {
        decodedThumbnailCache.image(
            assetID: assetID,
            contentRevision: contentRevision,
            cacheVersion: thumbnailCacheVersion(for: assetID),
            aspectMode: aspectMode,
            originalAspectGeneration: aspectMode == .original
                ? originalAspectThumbnailCacheGeneration
                : 0
        )
    }

    func rememberThumbnailImage(
        _ image: NSImage,
        for assetID: UUID,
        contentRevision: Int,
        aspectMode: LibraryThumbnailAspectMode
    ) {
        decodedThumbnailCache.store(
            image,
            assetID: assetID,
            contentRevision: contentRevision,
            cacheVersion: thumbnailCacheVersion(for: assetID),
            aspectMode: aspectMode,
            originalAspectGeneration: aspectMode == .original
                ? originalAspectThumbnailCacheGeneration
                : 0
        )
    }

    func rememberThumbnailData(_ data: Data, for assetID: UUID, contentRevision: Int? = nil) {
        thumbnailLoads.withLock { _ = $0.cache.store(data, for: assetID, contentRevision: contentRevision) }
    }

    func loadThumbnailResult(assetID: UUID, contentRevision: Int? = nil) async -> AssetThumbnailLoadResult {
        await loadThumbnailResult(assetID: assetID, contentRevision: contentRevision, recordsSystemicFailure: true)
    }

    private func loadThumbnailResult(
        assetID: UUID,
        contentRevision: Int? = nil,
        recordsSystemicFailure: Bool,
        aspectMode: LibraryThumbnailAspectMode = .square
    ) async -> AssetThumbnailLoadResult {
        if aspectMode == .square, let cached = cachedThumbnailData(for: assetID, contentRevision: contentRevision) {
            return .loaded(cached)
        }
        let loadEpoch = thumbnailLoadEpoch
        do {
            let resolved: LibraryPreferredThumbnailPayload
            if aspectMode == .original {
                resolved = try await fetchPreferredThumbnail(
                    assetID: assetID, contentRevision: contentRevision, epoch: loadEpoch
                )
            } else {
                resolved = .square(try await thumbnailLoadInFlight.loadSquare(
                    assetID: assetID, contentRevision: contentRevision, epoch: loadEpoch,
                    service: service, scheduler: thumbnailLoadGate
                ))
            }
            guard !Task.isCancelled, loadEpoch == thumbnailLoadEpoch else { return .cancelled }

            let payload: LibraryImagePayload
            let isSquare: Bool
            switch resolved {
            case let .original(value):
                payload = value
                isSquare = false
            case let .square(value):
                payload = value
                isSquare = true
            case let .cachedSquare(value):
                if thumbnailLoads.withLock({
                    $0.cache.containsNewerRevision(assetID: assetID, than: value.contentRevision)
                }) { return .cancelled }
                return .loaded(value.data)
            }
            guard contentRevision == nil || payload.contentRevision == contentRevision else { return .cancelled }
            let isCurrent = thumbnailLoads.withLock { state in
                guard !state.cache.containsNewerRevision(assetID: assetID, than: payload.contentRevision)
                else { return false }
                if isSquare {
                    state.cache.store(payload.data, for: assetID, contentRevision: payload.contentRevision)
                }
                return true
            }
            guard isCurrent else { return .cancelled }
            if isSquare, recordsSystemicFailure { noteThumbnailLoadSucceeded(assetID: assetID) }
            return .loaded(payload.data)
        } catch where Task.isCancelled || thumbnailLoads.withLock({
            $0.epoch != loadEpoch || $0.cache.containsNewerRevision(assetID: assetID, than: contentRevision)
        }) {
            return .cancelled
        } catch is CancellationError {
            return .cancelled
        } catch DerivedImageError.derivedSourceChanged where contentRevision != nil {
            return .cancelled
        } catch PhotosLibraryError.cloudOnly {
            return .cloudOnly
        } catch PhotosLibraryError.authorizationDenied,
                PhotosLibraryError.authorizationRestricted,
                DerivedImageError.derivedAssetNotFound,
                DerivedImageError.derivedAssetIneligible,
                DerivedImageError.derivedAuthorizationRequired
        {
            return .unavailable
        } catch {
            if recordsSystemicFailure { noteThumbnailLoadFailed(assetID: assetID) }
            return .failed
        }
    }

    private func noteThumbnailLoadFailed(assetID: UUID) {
        let nowNanoseconds = DispatchTime.now().uptimeNanoseconds
        if let windowStartedAt = thumbnailSystemicFailureWindowStartedAtNanoseconds,
           nowNanoseconds &- windowStartedAt > thumbnailRecoveryFailureWindowNanoseconds
        {
            thumbnailSystemicFailureAssetIDs.removeAll()
            thumbnailSystemicFailureWindowStartedAtNanoseconds = nowNanoseconds
        } else if thumbnailSystemicFailureWindowStartedAtNanoseconds == nil {
            thumbnailSystemicFailureWindowStartedAtNanoseconds = nowNanoseconds
        }
        thumbnailSystemicFailureAssetIDs.insert(assetID)
        guard thumbnailSystemicFailureAssetIDs.count >= thumbnailRecoveryFailureThreshold,
              thumbnailRecoveryTask == nil
        else {
            return
        }

        isRecoveringThumbnails = true
        thumbnailRecoveryLogger.warning(
            "Starting shared recovery after \(self.thumbnailSystemicFailureAssetIDs.count, privacy: .public) distinct thumbnail failures"
        )
        let initialDelay = thumbnailRecoveryInitialDelayNanoseconds
        let maximumDelay = thumbnailRecoveryMaximumDelayNanoseconds
        thumbnailRecoveryTask = Task { [weak self] in
            var probeAssetID = assetID
            var delayNanoseconds = initialDelay
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: delayNanoseconds)
                } catch {
                    return
                }
                guard let self else { return }
                let result = await self.loadThumbnailResult(
                    assetID: probeAssetID,
                    recordsSystemicFailure: false
                )
                switch result {
                case .loaded:
                    self.finishThumbnailRecovery()
                    return
                case .cloudOnly, .unavailable:
                    self.thumbnailSystemicFailureAssetIDs.remove(probeAssetID)
                    guard let nextProbeAssetID = self.thumbnailSystemicFailureAssetIDs.first else {
                        self.stopThumbnailRecoveryWithoutReload()
                        return
                    }
                    probeAssetID = nextProbeAssetID
                case .cancelled, .failed:
                    break
                }
                if delayNanoseconds < maximumDelay {
                    let doubled = delayNanoseconds.multipliedReportingOverflow(by: 2)
                    delayNanoseconds = doubled.overflow
                        ? maximumDelay
                        : min(doubled.partialValue, maximumDelay)
                }
            }
        }
    }

    private func noteThumbnailLoadSucceeded(assetID: UUID) {
        thumbnailSystemicFailureAssetIDs.remove(assetID)
        guard isRecoveringThumbnails else { return }
        thumbnailRecoveryTask?.cancel()
        finishThumbnailRecovery()
    }

    private func finishThumbnailRecovery() {
        thumbnailRecoveryTask = nil
        thumbnailSystemicFailureAssetIDs.removeAll()
        thumbnailSystemicFailureWindowStartedAtNanoseconds = nil
        isRecoveringThumbnails = false
        thumbnailRecoveryGeneration &+= 1
        thumbnailRecoveryLogger.notice(
            "Thumbnail recovery succeeded; reload generation \(self.thumbnailRecoveryGeneration, privacy: .public)"
        )
    }

    private func stopThumbnailRecoveryWithoutReload() {
        thumbnailRecoveryTask = nil
        thumbnailSystemicFailureAssetIDs.removeAll()
        thumbnailSystemicFailureWindowStartedAtNanoseconds = nil
        isRecoveringThumbnails = false
        thumbnailRecoveryLogger.notice("Thumbnail recovery stopped without a viable probe asset")
    }

    private func resetThumbnailRecoveryForContextChange() {
        thumbnailRecoveryTask?.cancel()
        thumbnailRecoveryTask = nil
        thumbnailSystemicFailureAssetIDs.removeAll()
        thumbnailSystemicFailureWindowStartedAtNanoseconds = nil
        isRecoveringThumbnails = false
    }

    // A miss in the auxiliary cache can continue on the same background path.
    // The square request still shares the normal cache, coalescing and permit.
    private nonisolated func fetchPreferredThumbnail(
        assetID: UUID,
        contentRevision: Int?,
        epoch: Int
    ) async throws -> LibraryPreferredThumbnailPayload {
        let service = service
        do {
            if let payload = try await thumbnailLoadGate.withPermit({
                try Task.checkCancellation()
                return try await service.loadOriginalAspectThumbnailPayloadIfCached(
                    assetID: assetID,
                    contentRevision: contentRevision
                )
            }) {
                return .original(payload)
            }
        } catch where Task.isCancelled || thumbnailLoads.withLock({
            $0.epoch != epoch || $0.cache.containsNewerRevision(assetID: assetID, than: contentRevision)
        }) {
            throw CancellationError()
        } catch is CancellationError {
            throw CancellationError()
        } catch DerivedImageError.derivedSourceChanged where contentRevision != nil {
            throw CancellationError()
        } catch {
            // The auxiliary cache must not mask a usable square thumbnail.
        }
        try Task.checkCancellation()
        let cached = try thumbnailLoads.withLock { state in
            guard state.epoch == epoch,
                  contentRevision == nil || !state.cache.containsNewerRevision(assetID: assetID, than: contentRevision)
            else { throw CancellationError() }
            return state.cache.payload(for: assetID, contentRevision: contentRevision)
        }
        if let cached { return .cachedSquare(cached) }
        return .square(try await thumbnailLoadInFlight.loadSquare(
            assetID: assetID, contentRevision: contentRevision, epoch: epoch,
            service: service, scheduler: thumbnailLoadGate
        ))
    }

    /// Retries transient thumbnail failures while the requesting SwiftUI task remains active.
    /// Cancellation settles as `.cancelled` without being promoted to a permanent blank state.
    func loadThumbnailResultWithRetry(
        assetID: UUID,
        maxAttempts: Int = 8
    ) async -> AssetThumbnailLoadResult {
        await loadThumbnailResultWithRetry(
            assetID: assetID,
            aspectMode: .square,
            maxAttempts: maxAttempts
        )
    }

    func loadThumbnailResultWithRetry(
        assetID: UUID,
        contentRevision: Int? = nil,
        aspectMode: LibraryThumbnailAspectMode,
        maxAttempts: Int = 8
    ) async -> AssetThumbnailLoadResult {
        if aspectMode == .square,
           let cached = cachedThumbnailData(for: assetID, contentRevision: contentRevision)
        {
            return .loaded(cached)
        }
        precondition(maxAttempts > 0)
        var attempt = 0
        while true {
            if Task.isCancelled {
                return .cancelled
            }
            let result = await loadThumbnailResult(
                assetID: assetID, contentRevision: contentRevision,
                recordsSystemicFailure: true, aspectMode: aspectMode
            )
            switch result {
            case .loaded, .cloudOnly, .unavailable, .cancelled:
                return result
            case .failed:
                attempt += 1
                if isRecoveringThumbnails {
                    return .failed
                }
                if attempt >= maxAttempts {
                    // Stay retryable for the visible-cell loop; only definitive
                    // eligibility/auth failures settle as `.unavailable`.
                    return .failed
                }
                let delayNanoseconds = UInt64(
                    min(50_000_000.0 * pow(2.0, Double(attempt - 1)), 1_200_000_000.0)
                )
                do {
                    try await Task.sleep(nanoseconds: delayNanoseconds)
                } catch is CancellationError {
                    return .cancelled
                } catch {
                    return .cancelled
                }
            }
        }
    }

    /// Recycle-bin previews are presentation-only and never justify reading the
    /// original source again. A cache miss settles immediately as unavailable.
    func loadRecycleThumbnailResult(
        assetID: UUID,
        aspectMode: LibraryThumbnailAspectMode
    ) async -> AssetThumbnailLoadResult {
        let service = service
        let loadEpoch = thumbnailLoadEpoch
        do {
            if aspectMode == .original,
               let original = try await thumbnailLoadGate.withPermit({
                   try Task.checkCancellation()
                   return try await service.loadOriginalAspectThumbnailIfCached(
                       assetID: assetID
                   )
               })
            {
                guard loadEpoch == thumbnailLoadEpoch else { return .cancelled }
                return .loaded(original)
            }
            if let cached = cachedThumbnailData(for: assetID) {
                return .loaded(cached)
            }
            let square = try await thumbnailLoadGate.withPermit {
                try Task.checkCancellation()
                return try await service.loadThumbnailIfCached(assetID: assetID)
            }
            guard loadEpoch == thumbnailLoadEpoch else { return .cancelled }
            guard let square else { return .unavailable }
            rememberThumbnailData(square, for: assetID)
            return .loaded(square)
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .unavailable
        }
    }

    func warmGridThumbnail(for assetID: UUID, contentRevision: Int? = nil) async {
        _ = await loadThumbnailResultWithRetry(assetID: assetID, contentRevision: contentRevision, aspectMode: .square)
    }

    func localPreviewPayload(assetID: UUID, contentRevision: Int?) async throws -> LibraryImagePayload {
        let payload = try await service.loadPreviewPayload(assetID: assetID, contentRevision: contentRevision)
        try Task.checkCancellation()
        guard contentRevision == nil || contentRevision == payload.contentRevision else {
            throw DerivedImageError.derivedSourceChanged
        }
        return payload
    }

    func previewData(assetID: UUID, contentRevision: Int? = nil) async -> Data? {
        do {
            let payload = try await localPreviewPayload(assetID: assetID, contentRevision: contentRevision)
            if primarySelectedAssetID == assetID,
               cloudPreviewState.assetID == assetID
            {
                cloudPreviewState = .hidden
            }
            Task { [weak self] in
                await self?.warmGridThumbnail(for: assetID, contentRevision: payload.contentRevision)
            }
            return payload.data
        } catch PhotosLibraryError.cloudOnly {
            if primarySelectedAssetID == assetID {
                cloudPreviewState = .available(assetID: assetID)
            }
            return nil
        } catch {
            return nil
        }
    }

    func downloadCloudPreview(assetID: UUID) {
        guard primarySelectedAssetID == assetID else { return }
        cancelCloudPreviewTask(resetToAvailable: false)
        let requestID = UUID()
        cloudPreviewRequestID = requestID
        cloudPreviewState = .downloading(assetID: assetID, progress: 0)
        let service = service
        let model = self
        cloudPreviewTask = Task {
            do {
                let data = try await service.downloadCloudPreview(assetID: assetID) { progress in
                    Task { @MainActor in
                        guard model.cloudPreviewRequestID == requestID,
                              model.primarySelectedAssetID == assetID
                        else {
                            return
                        }
                        model.cloudPreviewState = .downloading(
                            assetID: assetID,
                            progress: min(max(progress, 0), 1)
                        )
                    }
                }
                try Task.checkCancellation()
                guard model.cloudPreviewRequestID == requestID,
                      model.primarySelectedAssetID == assetID
                else {
                    return
                }
                model.cloudPreviewState = .downloaded(assetID: assetID, data: data)
                model.cloudPreviewRequestID = nil
                model.cloudPreviewTask = nil
            } catch is CancellationError {
                guard model.cloudPreviewRequestID == requestID else { return }
                model.cloudPreviewState = .available(assetID: assetID)
                model.cloudPreviewRequestID = nil
                model.cloudPreviewTask = nil
            } catch {
                guard model.cloudPreviewRequestID == requestID else { return }
                model.cloudPreviewState = .failed(assetID: assetID)
                model.cloudPreviewRequestID = nil
                model.cloudPreviewTask = nil
            }
        }
    }

    func cancelCloudPreviewDownload(assetID: UUID) {
        guard cloudPreviewState.assetID == assetID else { return }
        cancelCloudPreviewTask(resetToAvailable: true)
    }

    func retryCloudPreviewDownload(assetID: UUID) {
        guard cloudPreviewState == .failed(assetID: assetID) else { return }
        downloadCloudPreview(assetID: assetID)
    }

    func selectAsset(
        _ assetID: UUID,
        additive: Bool = false,
        extendRange: Bool = false
    ) async {
        await selectAsset(assetID, additive: additive, extendRange: extendRange, reviewItemID: nil, openViewer: false)
    }

    private func selectAsset(
        _ assetID: UUID,
        additive: Bool = false,
        extendRange: Bool = false,
        reviewItemID: ReviewQueueItemID?,
        openViewer: Bool
    ) async {
        let orderedAssetIDs = extendRange ? displayedAssetIDsInGridOrder : []
        if extendRange,
           let anchorID = selectionAnchorID,
           let anchorIndex = orderedAssetIDs.firstIndex(of: anchorID),
           let targetIndex = orderedAssetIDs.firstIndex(of: assetID)
        {
            let range = min(anchorIndex, targetIndex) ... max(anchorIndex, targetIndex)
            let rangeIDs = Set(range.map { orderedAssetIDs[$0] })
            selectedAssetIDs = additive ? selectedAssetIDs.union(rangeIDs) : rangeIDs
        } else if additive {
            if selectedAssetIDs.contains(assetID) {
                selectedAssetIDs.remove(assetID)
            } else {
                selectedAssetIDs.insert(assetID)
            }
            selectionAnchorID = assetID
        } else {
            if selectedAssetIDs != [assetID] { selectedAssetIDs = [assetID] }
            selectionAnchorID = assetID
        }
        if reviewMode != nil {
            if selectedAssetIDs.count == 1, let selectedAssetID = selectedAssetIDs.first {
                selectedReviewItemID = reviewItemID ?? reviewQueueItems.first(where: {
                    $0.assetID == selectedAssetID
                })?.id
            } else {
                selectedReviewItemID = nil
            }
        }
        let presentsViewer = openViewer || (isSinglePhotoPresented && selectedAssetIDs.count == 1)
        if isSinglePhotoPresented != presentsViewer { isSinglePhotoPresented = presentsViewer }
        resetCloudPreviewIfSelectionChanged()
        resetLocalModelSuggestionsForSelection()
        let selectionRefreshed = await refreshInspector()
        if selectionRefreshed == .refreshed, notice == .tagSelectionRefreshFailed {
            notice = nil
        }
    }

    func selectAssets(
        _ assetIDs: Set<UUID>,
        additive: Bool = false,
        shouldRefreshInspector: Bool = true
    ) async {
        let visibleIDs = Set(displayedAssetIDsInGridOrder)
        let normalizedIDs = assetIDs.intersection(visibleIDs)

        if additive {
            selectedAssetIDs.formUnion(normalizedIDs)
        } else {
            selectedAssetIDs = normalizedIDs
        }

        if let firstSelected = displayedAssetIDsInGridOrder.first(where: { selectedAssetIDs.contains($0) }) {
            selectionAnchorID = firstSelected
        } else {
            selectionAnchorID = nil
        }
        if reviewMode != nil {
            if selectedAssetIDs.count == 1, let selectedAssetID = selectedAssetIDs.first {
                selectedReviewItemID = reviewQueueItems.first(where: {
                    $0.assetID == selectedAssetID
                })?.id
            } else {
                selectedReviewItemID = nil
            }
        }

        if selectedAssetIDs.count != 1 {
            isSinglePhotoPresented = false
        }
        resetCloudPreviewIfSelectionChanged()
        resetLocalModelSuggestionsForSelection()

        guard shouldRefreshInspector else { return }

        let selectionRefreshed = await refreshInspector()
        if selectionRefreshed == .refreshed, notice == .tagSelectionRefreshFailed {
            notice = nil
        }
    }

    func selectReviewItem(_ itemID: ReviewQueueItemID) async {
        guard let item = reviewQueueItems.first(where: { $0.id == itemID }) else { return }
        await selectAsset(item.assetID, reviewItemID: itemID, openViewer: false)
    }

    func selectAllVisibleAssets(additive: Bool = false) async {
        await selectAssets(Set(displayedAssetIDsInGridOrder), additive: additive)
    }

    func absolutePathCopyMenuTitle(
        contextAssetID: UUID,
        surface: LibraryAssetPathCopySurface,
        mediaKind: MediaKind
    ) -> String {
        let targetCount = absolutePathCopyTargetAssetIDs(
            contextAssetID: contextAssetID,
            surface: surface
        ).count
        let noun = mediaKind == .video ? "视频" : "图片"
        if targetCount > 1 {
            return "复制所选\(noun)绝对路径（\(targetCount)）"
        }
        return "复制该\(noun)绝对路径"
    }

    func absolutePathCopyMenuHelp(
        contextAssetID: UUID,
        surface: LibraryAssetPathCopySurface
    ) -> String {
        let targetCount = absolutePathCopyTargetAssetIDs(
            contextAssetID: contextAssetID,
            surface: surface
        ).count
        if targetCount > 1 {
            return "按当前显示顺序复制 \(targetCount) 个已选文件夹媒体的绝对路径；每行一个。Apple Photos 不提供稳定的原文件绝对路径。"
        }
        return "复制该文件夹媒体的绝对路径。Apple Photos 不提供稳定的原文件绝对路径。"
    }

    func copyAbsolutePaths(
        contextAssetID: UUID,
        surface: LibraryAssetPathCopySurface
    ) async {
        let assetIDs = absolutePathCopyTargetAssetIDs(
            contextAssetID: contextAssetID,
            surface: surface
        )
        guard !assetIDs.isEmpty else { return }
        let resolver = assetAbsolutePathResolver
        do {
            let result = try await Self.offMain {
                try resolver.resolveAbsolutePaths(assetIDs: assetIDs)
            }
            let unavailableCount = max(0, result.unavailableAssetCount)
            guard !result.absolutePaths.isEmpty else {
                notice = .assetAbsolutePathsUnavailable(selectedCount: assetIDs.count)
                return
            }
            guard assetPathClipboard.writeAbsolutePaths(result.absolutePaths) else {
                notice = .assetAbsolutePathCopyFailed
                return
            }
            notice = .assetAbsolutePathsCopied(
                copiedCount: result.absolutePaths.count,
                unavailableCount: unavailableCount
            )
        } catch {
            notice = .assetAbsolutePathCopyFailed
        }
    }

    private func absolutePathCopyTargetAssetIDs(
        contextAssetID: UUID,
        surface: LibraryAssetPathCopySurface
    ) -> [UUID] {
        switch surface {
        case .gallery:
            guard displayedAssetIDsInGridOrder.contains(contextAssetID) else { return [] }
            guard selectedAssetIDs.contains(contextAssetID) else { return [contextAssetID] }
            return displayedAssetIDsInGridOrder.filter(selectedAssetIDs.contains)
        case .librarySlimming:
            guard let cluster = selectedLibrarySlimmingCluster,
                  cluster.memberAssetIDs.contains(contextAssetID)
            else {
                return []
            }
            guard selectedLibrarySlimmingMemberIDs.contains(contextAssetID) else {
                return [contextAssetID]
            }
            return cluster.memberAssetIDs.filter(selectedLibrarySlimmingMemberIDs.contains)
        }
    }

    private var displayedAssetIDsInGridOrder: [UUID] {
        if reviewMode != nil {
            reviewQueueItems.map(\.assetID)
        } else {
            items.map(\.assetID)
        }
    }

    func requestLocalModelSuggestions() async {
        guard let runtime = standardModelSuggestions,
              let assetID = primarySelectedAssetID
        else {
            return
        }
        let requestID = UUID()
        localModelSuggestionTrack = .standard
        localModelSuggestionRequestID = requestID
        localModelSuggestionState = .loading(assetID: assetID)

        do {
            let availability = try await runtime.client.standardCapability()
            guard localModelSuggestionRequestID == requestID,
                  primarySelectedAssetID == assetID
            else {
                return
            }
            guard case let .available(capability) = availability else {
                throw LocalModelSuggestionClientError.serviceUnavailable
            }
            let package = try StandardOntologyCatalog.approvedPackage(for: capability)
            let expectedTarget = capability.target
            let service = service
            _ = try await Self.offMain {
                try service.installStandardOntologyPackage(package)
            }
            tags = try await Self.offMain { try service.listTags() }
            tagGroups = try await Self.offMain { try service.listTagGroups() }
            guard localModelSuggestionRequestID == requestID,
                  primarySelectedAssetID == assetID
            else {
                return
            }
            let requestedDetail = try await Self.offMain {
                try service.fetchInspectorDetail(assetID: assetID)
            }
            guard requestedDetail.assetID == assetID,
                  requestedDetail.contentRevision > 0
            else {
                throw LocalModelSuggestionClientError.identityMismatch
            }
            let imageData: Data
            if case let .downloaded(downloadedAssetID, data) = cloudPreviewState,
               downloadedAssetID == assetID
            {
                imageData = data
            } else {
                imageData = try await service.loadPreview(assetID: assetID)
            }
            let suggestions = try await runtime.client.suggestions(
                imageData: imageData,
                requestID: requestID.uuidString.lowercased(),
                target: .standard(expectedTarget)
            )
            guard localModelSuggestionRequestID == requestID,
                  primarySelectedAssetID == assetID
            else {
                return
            }
            let currentDetail = try await Self.offMain {
                try service.fetchInspectorDetail(assetID: assetID)
            }
            guard localModelSuggestionRequestID == requestID,
                  primarySelectedAssetID == assetID
            else {
                return
            }
            guard currentDetail.assetID == assetID,
                  currentDetail.contentRevision == requestedDetail.contentRevision
            else {
                throw LocalModelSuggestionClientError.identityMismatch
            }
            let reviewPort = review
            try await Self.offMain {
                _ = try reviewPort.replaceStandardSuggestions(
                    assetID: assetID,
                    contentRevision: requestedDetail.contentRevision,
                    suggestions: suggestions,
                    expectedTarget: expectedTarget
                )
            }
            guard localModelSuggestionRequestID == requestID,
                  primarySelectedAssetID == assetID
            else {
                return
            }
            localModelSuggestionState = .results(assetID: assetID, suggestions: suggestions)
            localModelSuggestionRequestID = nil
            await refreshReviewState()
        } catch PhotosLibraryError.cloudOnly {
            guard localModelSuggestionRequestID == requestID,
                  primarySelectedAssetID == assetID
            else {
                return
            }
            localModelSuggestionState = .previewUnavailable(assetID: assetID)
            localModelSuggestionRequestID = nil
        } catch LocalModelSuggestionClientError.serviceUnavailable {
            guard localModelSuggestionRequestID == requestID,
                  primarySelectedAssetID == assetID
            else {
                return
            }
            localModelSuggestionState = .serviceUnavailable(assetID: assetID)
            localModelSuggestionRequestID = nil
        } catch {
            guard localModelSuggestionRequestID == requestID,
                  primarySelectedAssetID == assetID
            else {
                return
            }
            localModelSuggestionState = .failed(assetID: assetID)
            localModelSuggestionRequestID = nil
        }
    }

    func requestPersonalModelSuggestions() async {
        guard let runtime = localModelSuggestions,
              let assetID = primarySelectedAssetID
        else {
            return
        }
        let requestID = UUID()
        localModelSuggestionTrack = .personal
        localModelSuggestionRequestID = requestID
        localModelSuggestionState = .loading(assetID: assetID)

        do {
            let availability = try await runtime.client.personalCapability()
            guard localModelSuggestionRequestID == requestID,
                  primarySelectedAssetID == assetID
            else {
                return
            }
            guard case let .available(capability) = availability else {
                localModelSuggestionState = .personalUnavailable(assetID: assetID)
                localModelSuggestionRequestID = nil
                return
            }
            let activeTagIDs = Set(tags.filter { $0.state == .active }.map(\.id))
            try Self.validatePersonalCapability(
                capability,
                catalogScopeID: runtime.catalogScopeID,
                mediaKind: selectedMediaKind,
                activeTagIDs: activeTagIDs
            )

            let imageData: Data
            if case let .downloaded(downloadedAssetID, data) = cloudPreviewState,
               downloadedAssetID == assetID
            {
                imageData = data
            } else {
                imageData = try await service.loadPreview(assetID: assetID)
            }
            let suggestions = try await runtime.client.suggestions(
                imageData: imageData,
                requestID: requestID.uuidString.lowercased(),
                target: .personal(capability.target)
            )
            let currentActiveTagIDs = Set(tags.filter { $0.state == .active }.map(\.id))
            guard localModelSuggestionRequestID == requestID,
                  primarySelectedAssetID == assetID
            else {
                return
            }
            _ = try Self.personalPredictions(
                suggestions,
                capability: capability,
                activeTagIDs: currentActiveTagIDs
            )
            localModelSuggestionState = .results(assetID: assetID, suggestions: suggestions)
            localModelSuggestionRequestID = nil
        } catch PhotosLibraryError.cloudOnly {
            guard localModelSuggestionRequestID == requestID,
                  primarySelectedAssetID == assetID
            else {
                return
            }
            localModelSuggestionState = .previewUnavailable(assetID: assetID)
            localModelSuggestionRequestID = nil
        } catch LocalModelSuggestionClientError.serviceUnavailable {
            guard localModelSuggestionRequestID == requestID,
                  primarySelectedAssetID == assetID
            else {
                return
            }
            localModelSuggestionState = .serviceUnavailable(assetID: assetID)
            localModelSuggestionRequestID = nil
        } catch {
            guard localModelSuggestionRequestID == requestID,
                  primarySelectedAssetID == assetID
            else {
                return
            }
            localModelSuggestionState = .failed(assetID: assetID)
            localModelSuggestionRequestID = nil
        }
    }

    func generateStandardLibrarySuggestions() async {
        guard !isGeneratingStandardLibrarySuggestions else { return }
        guard let runtime = standardModelSuggestions else {
            standardLibrarySuggestionState = .serviceUnavailable
            return
        }

        standardLibrarySuggestionState = .waiting(checked: 0, suggested: 0, skipped: 0)
        do {
            let availability = try await runtime.client.standardCapability()
            guard case let .available(capability) = availability else {
                throw LocalModelSuggestionClientError.serviceUnavailable
            }
            let package = try StandardOntologyCatalog.approvedPackage(for: capability)
            let service = service
            _ = try await Self.offMain {
                try service.installStandardOntologyPackage(package)
            }
            tags = try await Self.offMain { try service.listTags() }
            tagGroups = try await Self.offMain { try service.listTagGroups() }
            let reviewPort = review
            let sourceIDs = resolvedReviewSourceFilter
            let mediaKind = selectedMediaKind
            try await Self.offMain {
                _ = try reviewPort.enqueueStandardLibrarySuggestions(
                    mediaKind: mediaKind,
                    target: capability.target,
                    sourceIDs: sourceIDs
                )
            }
            await refreshReviewState()
            startPersonalizationRunnerIfNeeded()
        } catch PersonalizationReviewError.activeJobConflict {
            await refreshReviewState()
            startPersonalizationRunnerIfNeeded()
        } catch LocalModelSuggestionClientError.serviceUnavailable {
            standardLibrarySuggestionState = .serviceUnavailable
        } catch is CancellationError {
            standardLibrarySuggestionState = .idle
        } catch {
            standardLibrarySuggestionState = .failed
        }
    }

    func generatePersonalLibrarySuggestions() async {
        if localModelSuggestions == nil, supportsAppPersonalSampleSuggestions {
            await generateAppPersonalSampleSuggestions()
            return
        }
        guard !isGeneratingPersonalLibrarySuggestions,
              !isRebuildingPersonalModel
        else { return }
        hasAppPersonalSampleSuggestionResult = false
        guard let runtime = localModelSuggestions else {
            personalLibrarySuggestionState = .serviceUnavailable
            return
        }

        personalLibrarySuggestionState = .waiting(checked: 0, suggested: 0, skipped: 0)

        do {
            let availability = try await runtime.client.personalCapability()
            guard case let .available(capability) = availability else {
                let reviewPort = review
                let mediaKind = selectedMediaKind
                try await Self.offMain {
                    try reviewPort.invalidatePersonalSuggestionBundles(mediaKind: mediaKind)
                }
                await refreshReviewState()
                personalLibrarySuggestionState = .personalUnavailable
                return
            }
            try Self.validatePersonalCapability(
                capability,
                catalogScopeID: runtime.catalogScopeID,
                mediaKind: selectedMediaKind,
                activeTagIDs: Set(tags.filter { $0.state == .active }.map(\.id))
            )

            let reviewPort = review
            let sourceIDs = resolvedReviewSourceFilter
            try await Self.offMain {
                _ = try reviewPort.enqueuePersonalLibrarySuggestions(
                    capability: capability,
                    sourceIDs: sourceIDs
                )
            }
            await refreshReviewState()
            startPersonalizationRunnerIfNeeded()
        } catch PersonalizationReviewError.activeJobConflict {
            await refreshReviewState()
            startPersonalizationRunnerIfNeeded()
        } catch LocalModelSuggestionClientError.identityMismatch {
            await invalidatePersonalLibrarySuggestionBundle()
            personalLibrarySuggestionState = .failed
        } catch let LocalModelSuggestionClientError.rejected(statusCode, code)
            where statusCode == 409 && code == "personal_bundle_mismatch"
        {
            await invalidatePersonalLibrarySuggestionBundle()
            personalLibrarySuggestionState = .failed
        } catch let LocalModelSuggestionClientError.rejected(statusCode, code)
            where statusCode == 503 && code == "personal_bundle_unavailable"
        {
            await invalidatePersonalLibrarySuggestionBundle()
            personalLibrarySuggestionState = .personalUnavailable
        } catch LocalModelSuggestionClientError.serviceUnavailable {
            personalLibrarySuggestionState = .serviceUnavailable
        } catch let LocalModelSuggestionClientError.rejected(statusCode, _)
            where statusCode == 503
        {
            personalLibrarySuggestionState = .serviceUnavailable
        } catch is CancellationError {
            personalLibrarySuggestionState = .idle
        } catch {
            personalLibrarySuggestionState = .failed
        }
    }

    func generateAppPersonalSampleSuggestions() async {
        guard canGenerateAppPersonalSampleSuggestions,
              let suggester = appPersonalSampleSuggester,
              let cache = selectedAssetEmbeddingCache
        else {
            return
        }

        hasAppPersonalSampleSuggestionResult = false
        isGeneratingAppPersonalSampleSuggestions = true
        appPersonalSampleSuggestionProgress = nil
        notice = nil
        personalLibrarySuggestionState = .waiting(checked: 0, suggested: 0, skipped: 0)
        defer {
            isGeneratingAppPersonalSampleSuggestions = false
            appPersonalSampleSuggestionProgress = nil
        }

        do {
            let candidates = try await resolveAppPersonalSampleCandidates()
            guard !candidates.isEmpty else {
                notice = .personalSampleSuggestionsNotReady
                personalLibrarySuggestionState = .personalUnavailable
                return
            }

            let total = candidates.count
            personalLibrarySuggestionState = .running(
                checked: 0,
                suggested: 0,
                skipped: 0
            )
            appPersonalSampleSuggestionProgress = (0, 0, 0, total)

            let service = service
            let batch = try await suggester.suggest(
                mediaKind: selectedMediaKind,
                candidates: candidates,
                maximumSuggestionsPerAsset:
                    AppPersonalSampleSuggestionLimits.defaultMaximumSuggestionsPerAsset,
                embedding: { candidate in
                    let result = try await cache.cacheSelectedAsset(
                        assetID: candidate.assetID,
                        contentRevision: candidate.contentRevision,
                        imageData: {
                            try await service.loadPreview(assetID: candidate.assetID)
                        }
                    )
                    return AppCoreMLEmbedding(identity: result.identity, values: result.values)
                }
            )

            let reviewPort = review
            let inserted = try await Self.offMain {
                // Activate and persist per tag: each personal model is single-tag.
                for capability in batch.capabilities {
                    try reviewPort.activatePersonalSuggestionBundle(capability)
                }
                var inserted = 0
                for result in batch.results {
                    let predictionsByTag = Dictionary(
                        grouping: result.predictions,
                        by: \.tagID
                    )
                    for capability in batch.capabilities {
                        guard let tagID = capability.tagIDs.first,
                              let predictions = predictionsByTag[tagID],
                              !predictions.isEmpty
                        else {
                            continue
                        }
                        inserted += try reviewPort.replacePersonalSuggestions(
                            candidate: result.candidate,
                            predictions: predictions,
                            expectedCapability: capability
                        )
                    }
                }
                return inserted
            }

            let checked = candidates.count
            let skipped = batch.skippedCount
            await refreshReviewState()
            hasAppPersonalSampleSuggestionResult = true
            personalLibrarySuggestionState = .completed(
                checked: checked,
                suggested: inserted,
                skipped: skipped
            )
            notice = .personalSampleSuggestionsCompleted(
                checked: checked,
                suggested: inserted,
                skipped: skipped
            )
        } catch AppPersonalSampleSuggestionError.personalUnavailable {
            notice = .personalSampleSuggestionsNotReady
            personalLibrarySuggestionState = .personalUnavailable
        } catch AppPersonalSampleSuggestionError.modelUnavailable {
            notice = .personalSampleSuggestionsModelUnavailable
            personalLibrarySuggestionState = .serviceUnavailable
        } catch is CancellationError {
            personalLibrarySuggestionState = .idle
        } catch {
            notice = .personalSampleSuggestionsFailed
            personalLibrarySuggestionState = .failed
        }
    }

    func generateAppPersonalTagLibrarySuggestions(
        tagID: UUID,
        displayName: String,
        sourceIDs: [UUID]? = nil,
        method: SuggestionGenerationMethod = .personalModel
    ) async {
        guard method == .personalModel || method == .personalAdamW else { return }
        guard let overview = suggestionOverviews.first(where: { $0.id == tagID }) else {
            notice = method == .personalAdamW
                ? .personalAdamWTagLibrarySuggestionsNotReady
                : .personalTagLibrarySuggestionsNotReady
            personalLibrarySuggestionState = .personalUnavailable
            return
        }
        guard selectedAssetEmbeddingCache != nil else {
            notice = .personalTagLibrarySuggestionsModelUnavailable
            personalLibrarySuggestionState = .serviceUnavailable
            return
        }
        let suggester: any AppPersonalTagLibrarySuggesting
        let thresholdMethod: SuggestionScoreThresholdMethod
        switch method {
        case .personalModel:
            guard canGenerateAppPersonalTagLibrarySuggestions(for: overview),
                  let value = appPersonalTagLibrarySuggester
            else {
                notice = .personalTagLibrarySuggestionsNotReady
                personalLibrarySuggestionState = .personalUnavailable
                return
            }
            suggester = value
            thresholdMethod = .personalCentroid
        case .personalAdamW:
            guard canGenerateAppPersonalAdamWTagLibrarySuggestions(for: overview),
                  let value = appPersonalAdamWTagLibrarySuggester
            else {
                notice = appPersonalAdamWTagLibrarySuggester == nil
                    ? .personalAdamWTagLibrarySuggestionsNotReady
                    : .personalAdamWTagLibrarySuggestionsTagNotInModel
                personalLibrarySuggestionState = .personalUnavailable
                return
            }
            suggester = value
            thresholdMethod = .personalAdamW
        case .featureKnn:
            return
        }

        hasAppPersonalSampleSuggestionResult = false
        isGeneratingAppPersonalTagLibrarySuggestions = true
        appPersonalTagLibrarySuggestionProgress = nil
        notice = nil
        personalLibrarySuggestionState = .waiting(checked: 0, suggested: 0, skipped: 0)
        defer {
            isGeneratingAppPersonalTagLibrarySuggestions = false
            appPersonalTagLibrarySuggestionProgress = nil
        }

        do {
            let capability = try await suggester.capability(
                mediaKind: selectedMediaKind,
                tagID: tagID
            )
            let minimumScore = effectiveSuggestionMinScore(
                tagID: tagID,
                method: thresholdMethod
            )
            let maximumPendingCount = PendingSuggestionGenerationPolicy.unlimitedCount
            let reviewPort = review
            let resolvedSourceIDs = sourceIDs ?? resolvedReviewSourceFilter
            _ = try await Self.offMain {
                try reviewPort.enqueuePersonalLibrarySuggestions(
                    capability: capability,
                    sourceIDs: resolvedSourceIDs,
                    minimumScore: minimumScore,
                    maximumPendingCount: maximumPendingCount
                )
            }
            await refreshReviewState()
            startPersonalizationRunnerIfNeeded()
        } catch PersonalizationReviewError.activeJobConflict {
            await refreshReviewState()
            startPersonalizationRunnerIfNeeded()
        } catch AppPersonalTagLibrarySuggestionError.personalUnavailable {
            notice = method == .personalAdamW
                ? .personalAdamWTagLibrarySuggestionsNotReady
                : .personalTagLibrarySuggestionsNotReady
            personalLibrarySuggestionState = .personalUnavailable
        } catch AppPersonalTagLibrarySuggestionError.tagNotInPersonalModel {
            notice = method == .personalAdamW
                ? .personalAdamWTagLibrarySuggestionsTagNotInModel
                : .personalTagLibrarySuggestionsTagNotInModel
            personalLibrarySuggestionState = .personalUnavailable
        } catch AppPersonalTagLibrarySuggestionError.modelUnavailable {
            notice = .personalTagLibrarySuggestionsModelUnavailable
            personalLibrarySuggestionState = .serviceUnavailable
        } catch is CancellationError {
            notice = nil
            personalLibrarySuggestionState = .idle
        } catch {
            notice = method == .personalAdamW
                ? .personalAdamWTagLibrarySuggestionsFailed
                : .personalTagLibrarySuggestionsFailed
            personalLibrarySuggestionState = .failed
        }
    }

    private func resolveAppPersonalSampleCandidates() async throws -> [PersonalSuggestionCandidate] {
        let limit = PendingSuggestionGenerationPolicy.unlimitedCount
        let selected = selectedAssetIDs
        if !selected.isEmpty {
            let orderedIDs = displayedAssetIDsInGridOrder.filter(selected.contains)
            let remaining = selected.subtracting(orderedIDs).sorted {
                $0.uuidString.lowercased() < $1.uuidString.lowercased()
            }
            let assetIDs = Array((orderedIDs + remaining).prefix(limit))
            let itemsByID = Dictionary(uniqueKeysWithValues: items.map { ($0.assetID, $0) })
            let service = service
            var candidates: [PersonalSuggestionCandidate] = []
            for assetID in assetIDs {
                let contentRevision: Int
                if let item = itemsByID[assetID], item.contentRevision > 0 {
                    contentRevision = item.contentRevision
                } else {
                    let detail = try await Self.offMain {
                        try service.fetchInspectorDetail(assetID: assetID)
                    }
                    guard detail.assetID == assetID, detail.contentRevision > 0 else {
                        continue
                    }
                    contentRevision = detail.contentRevision
                }
                candidates.append(
                    PersonalSuggestionCandidate(
                        assetID: assetID,
                        contentRevision: contentRevision
                    )
                )
            }
            return candidates
        }

        let reviewPort = review
        let mediaKind = selectedMediaKind
        return try await Self.offMain {
            try reviewPort.personalSuggestionCandidates(
                mediaKind: mediaKind,
                afterAssetID: nil,
                limit: limit,
                sourceIDs: nil,
                excludingDecisionsForTagID: nil
            )
        }
    }

    private func invalidatePersonalLibrarySuggestionBundle() async {
        let reviewPort = review
        let mediaKind = selectedMediaKind
        try? await Self.offMain {
            try reviewPort.invalidatePersonalSuggestionBundles(mediaKind: mediaKind)
        }
        await refreshReviewState()
    }

    private static func validatePersonalCapability(
        _ capability: PersonalModelSuggestionCapability,
        catalogScopeID: String,
        mediaKind: MediaKind,
        activeTagIDs: Set<UUID>
    ) throws {
        let target = capability.target
        guard target.catalogScopeID == catalogScopeID,
              target.mediaKind == mediaKind,
              !target.bundleID.isEmpty,
              !target.bundleRevision.isEmpty,
              !target.provider.isEmpty,
              !target.modelID.isEmpty,
              !target.modelRevision.isEmpty,
              !target.preprocessingRevision.isEmpty,
              target.elementCount > 0,
              isLowercaseSHA256(target.labelVocabularyRevision),
              isLowercaseSHA256(target.weightsSHA256),
              !target.policyRevision.isEmpty,
              // Personal models are published/scored per tag.
              capability.tagIDs.count == 1,
              Set(capability.tagIDs).isSubset(of: activeTagIDs)
        else {
            throw LocalModelSuggestionClientError.identityMismatch
        }
    }


    private static func personalPredictions(
        _ suggestions: [LocalModelSuggestion],
        capability: PersonalModelSuggestionCapability,
        activeTagIDs: Set<UUID>
    ) throws -> [PersonalSuggestionPrediction] {
        let tagIDs = suggestions.compactMap(\.tagID)
        guard tagIDs.count == suggestions.count,
              Set(tagIDs).count == tagIDs.count,
              suggestions.allSatisfy({ suggestion in
                  guard let tagID = suggestion.tagID else { return false }
                  return suggestion.score.isFinite
                      && suggestion.track == .personal
                      && suggestion.conceptID == nil
                      && suggestion.recommendedState == .suggested
                      && capability.tagIDs.contains(tagID)
                      && activeTagIDs.contains(tagID)
                      && suggestion.catalogScopeID == capability.target.catalogScopeID
                      && suggestion.bundleID == capability.target.bundleID
                      && suggestion.bundleRevision == capability.target.bundleRevision
                      && suggestion.provider == capability.target.provider
                      && suggestion.modelID == capability.target.modelID
                      && suggestion.modelRevision == capability.target.modelRevision
                      && suggestion.preprocessingRevision == capability.target.preprocessingRevision
                      && suggestion.elementCount == capability.target.elementCount
                      && suggestion.labelVocabularyRevision == capability.target.labelVocabularyRevision
                      && suggestion.weightsSHA256 == capability.target.weightsSHA256
                      && suggestion.policyRevision == capability.target.policyRevision
                      && suggestion.standardPackID == nil
                      && suggestion.standardPackRevision == nil
              })
        else {
            throw LocalModelSuggestionClientError.identityMismatch
        }
        return suggestions.compactMap { suggestion in
            suggestion.tagID.map {
                PersonalSuggestionPrediction(tagID: $0, score: suggestion.score)
            }
        }
    }

    private static func isLowercaseSHA256(_ value: String) -> Bool {
        value.count == 64 && value.allSatisfy {
            ("0" ... "9").contains(String($0)) || ("a" ... "f").contains(String($0))
        }
    }

    func applyLocalModelSuggestionDecision(
        _ suggestion: LocalModelSuggestion,
        action: LibraryTagDecisionAction
    ) async {
        guard suggestion.track == .personal,
              let tagID = suggestion.tagID,
              tags.contains(where: { $0.id == tagID && $0.state == .active }),
              case let .results(assetID, suggestions) = localModelSuggestionState,
              primarySelectedAssetID == assetID,
              suggestions.contains(suggestion),
              action == .accept || action == .reject
        else {
            return
        }
        guard await applyTagDecision(tagID: tagID, action: action, assetIDs: [assetID]) else {
            return
        }
        localModelSuggestionState = .results(
            assetID: assetID,
            suggestions: suggestions.filter { $0 != suggestion }
        )
    }

    func rebuildPersonalModel() async {
        guard !isRebuildingPersonalModel,
              !isRebuildingPersonalAdamWModel,
              !isGeneratingPersonalLibrarySuggestions
        else { return }
        if let appPersonalModelRebuilder {
            await rebuildAppPersonalModel(
                using: appPersonalModelRebuilder,
                family: .centroid,
                trainingTagIDs: Set(
                    selectedTagFilterDecisions.compactMap {
                        $0.value == .accepted ? $0.key : nil
                    }
                ),
                selectedAssetIDs: selectedAssetIDs
            )
            return
        }
        guard let runtime = localModelSuggestions else {
            notice = .personalModelRebuildServiceUnavailable
            return
        }
        isRebuildingPersonalModel = true
        notice = nil
        defer { isRebuildingPersonalModel = false }

        do {
            let snapshot = try review.personalTrainingSnapshot()
            let activeTagIDs = Set(tags.filter { $0.state == .active }.map(\.id))
            guard snapshot.catalogScopeID == runtime.catalogScopeID,
                  !snapshot.personalTagIDs.isEmpty,
                  Set(snapshot.personalTagIDs).count == snapshot.personalTagIDs.count,
                  Set(snapshot.personalTagIDs).isSubset(of: activeTagIDs),
                  Self.hasMinimumPersonalTrainingSamples(snapshot)
            else {
                notice = .personalModelRebuildNotReady
                return
            }

            let expectedActiveBundle: PersonalModelActiveBundleIdentity?
            switch try await runtime.client.personalCapability() {
            case .unavailable:
                expectedActiveBundle = nil
            case let .available(capability):
                guard capability.target.catalogScopeID == runtime.catalogScopeID else {
                    throw LocalModelSuggestionClientError.identityMismatch
                }
                expectedActiveBundle = PersonalModelActiveBundleIdentity(
                    bundleRevision: capability.target.bundleRevision,
                    weightsSHA256: capability.target.weightsSHA256
                )
            }

            let revisions = Set(snapshot.decisions.map {
                PersonalTrainingAssetRevision(
                    assetID: $0.assetID,
                    contentRevision: $0.contentRevision
                )
            }).sorted(by: PersonalTrainingAssetRevision.isOrderedBefore)
            var encoder: PersonalTrainingEncoderIdentity?
            var embeddings: [PersonalTrainingEmbeddingRow] = []
            for revision in revisions {
                try Task.checkCancellation()
                let imageData = try await service.loadPreview(assetID: revision.assetID)
                let embedding = try await runtime.client.embedding(
                    imageData: imageData,
                    requestID: UUID().uuidString.lowercased(),
                    cacheKey: PersonalTrainingEmbeddingCacheKey(
                        catalogScopeID: runtime.catalogScopeID,
                        assetID: revision.assetID,
                        contentRevision: revision.contentRevision
                    )
                )
                if let encoder {
                    guard encoder == embedding.encoder else {
                        throw LocalModelSuggestionClientError.identityMismatch
                    }
                } else {
                    encoder = embedding.encoder
                }
                embeddings.append(
                    PersonalTrainingEmbeddingRow(
                        assetID: revision.assetID,
                        contentRevision: revision.contentRevision,
                        values: embedding.values
                    )
                )
            }

            try Task.checkCancellation()
            guard try review.personalTrainingSnapshot() == snapshot,
                  let encoder
            else {
                throw LocalModelSuggestionClientError.identityMismatch
            }
            let tagIDs = snapshot.personalTagIDs.sorted {
                $0.uuidString.lowercased() < $1.uuidString.lowercased()
            }
            let rebuildSnapshot = PersonalModelRebuildSnapshot(
                catalogScopeID: snapshot.catalogScopeID,
                decisionSnapshotRevision: Self.decisionSnapshotRevision(snapshot),
                encoder: encoder,
                personalTagIDs: tagIDs,
                labelVocabularyRevision: Self.labelVocabularyRevision(tagIDs),
                embeddings: embeddings,
                decisions: snapshot.decisions
            )
            let requestID = UUID().uuidString.lowercased()
            let rebuilt = try await runtime.client.rebuildPersonalModel(
                requestID: requestID,
                expectedActiveBundle: expectedActiveBundle,
                snapshot: rebuildSnapshot
            )
            guard case let .available(confirmed) = try await runtime.client.personalCapability(),
                  confirmed == rebuilt
            else {
                throw LocalModelSuggestionClientError.identityMismatch
            }
            notice = .personalModelRebuildCompleted(
                tagCount: tagIDs.count,
                sampleCount: embeddings.count
            )
        } catch PhotosLibraryError.cloudOnly {
            notice = .personalModelRebuildPreviewUnavailable
        } catch LocalModelSuggestionClientError.serviceUnavailable {
            notice = .personalModelRebuildServiceUnavailable
        } catch let LocalModelSuggestionClientError.rejected(statusCode, code)
            where statusCode == 503
                && (code == "model_unavailable" || code == "personal_rebuild_unavailable")
        {
            notice = .personalModelRebuildServiceUnavailable
        } catch is CancellationError {
            notice = nil
        } catch {
            notice = .personalModelRebuildFailed
        }
    }

    func rebuildPersonalModel(tagIDs: Set<UUID>, assetIDs: Set<UUID>) async {
        guard !isRebuildingPersonalModel,
              !isRebuildingPersonalAdamWModel,
              !isGeneratingPersonalLibrarySuggestions,
              let rebuilder = appPersonalModelRebuilder
        else {
            if appPersonalModelRebuilder == nil {
                notice = .personalModelRebuildServiceUnavailable
            }
            return
        }
        await rebuildAppPersonalModel(
            using: rebuilder,
            family: .centroid,
            trainingTagIDs: tagIDs,
            selectedAssetIDs: assetIDs
        )
    }

    func cacheSelectedAssetEmbedding() async {
        guard !isCachingSelectedAssetEmbedding,
              let cache = selectedAssetEmbeddingCache,
              !selectedAssetIDs.isEmpty
        else {
            return
        }
        isCachingSelectedAssetEmbedding = true
        notice = nil
        defer { isCachingSelectedAssetEmbedding = false }

        let selected = selectedAssetIDs
        let orderedIDs = displayedAssetIDsInGridOrder.filter(selected.contains)
        let remaining = selected.subtracting(orderedIDs).sorted {
            $0.uuidString.lowercased() < $1.uuidString.lowercased()
        }
        let assetIDs = orderedIDs + remaining
        let itemsByID = Dictionary(uniqueKeysWithValues: items.map { ($0.assetID, $0) })
        let service = service

        var prepared = 0
        var skipped = 0
        var cloudOnly = 0
        var failed = 0

        for assetID in assetIDs {
            do {
                let contentRevision: Int
                if let item = itemsByID[assetID], item.contentRevision > 0 {
                    contentRevision = item.contentRevision
                } else {
                    let detail = try await Self.offMain {
                        try service.fetchInspectorDetail(assetID: assetID)
                    }
                    guard detail.assetID == assetID, detail.contentRevision > 0 else {
                        throw AppSelectedAssetEmbeddingCacheError.invalidAsset
                    }
                    contentRevision = detail.contentRevision
                }

                let downloadedData: Data?
                if case let .downloaded(downloadedAssetID, data) = cloudPreviewState,
                   downloadedAssetID == assetID
                {
                    downloadedData = data
                } else {
                    downloadedData = nil
                }

                let result = try await cache.cacheSelectedAsset(
                    assetID: assetID,
                    contentRevision: contentRevision,
                    imageData: {
                        if let downloadedData { return downloadedData }
                        return try await service.loadPreview(assetID: assetID)
                    }
                )
                if result.origin == .cacheHit {
                    skipped += 1
                } else {
                    prepared += 1
                }
            } catch AppSelectedAssetEmbeddingCacheError.modelUnavailable {
                notice = .selectedAssetEmbeddingModelUnavailable
                return
            } catch PhotosLibraryError.cloudOnly {
                cloudOnly += 1
            } catch {
                failed += 1
            }
        }

        if assetIDs.count == 1 {
            if prepared == 1 || skipped == 1 {
                notice = .selectedAssetEmbeddingCached
            } else if cloudOnly == 1 {
                notice = .selectedAssetEmbeddingPreviewUnavailable
            } else {
                notice = .selectedAssetEmbeddingFailed
            }
            return
        }

        notice = .selectedAssetEmbeddingBatchCompleted(
            prepared: prepared,
            skipped: skipped,
            cloudOnly: cloudOnly,
            failed: failed
        )
    }

    func rebuildPersonalAdamWModel() async {
        guard !isRebuildingPersonalModel,
              !isRebuildingPersonalAdamWModel,
              !isGeneratingPersonalLibrarySuggestions,
              let rebuilder = appPersonalAdamWModelRebuilder
        else {
            if appPersonalAdamWModelRebuilder == nil {
                notice = .personalModelRebuildServiceUnavailable
            }
            return
        }
        await rebuildAppPersonalModel(
            using: rebuilder,
            family: .adamW,
            trainingTagIDs: Set(
                selectedTagFilterDecisions.compactMap {
                    $0.value == .accepted ? $0.key : nil
                }
            ),
            selectedAssetIDs: selectedAssetIDs
        )
    }

    func rebuildPersonalAdamWModel(tagIDs: Set<UUID>, assetIDs: Set<UUID>) async {
        guard !isRebuildingPersonalModel,
              !isRebuildingPersonalAdamWModel,
              !isGeneratingPersonalLibrarySuggestions,
              let rebuilder = appPersonalAdamWModelRebuilder
        else {
            if appPersonalAdamWModelRebuilder == nil {
                notice = .personalModelRebuildServiceUnavailable
            }
            return
        }
        await rebuildAppPersonalModel(
            using: rebuilder,
            family: .adamW,
            trainingTagIDs: tagIDs,
            selectedAssetIDs: assetIDs
        )
    }

    private func rebuildAppPersonalModel(
        using rebuilder: any AppPersonalModelRebuilding,
        family: AppPersonalLinearHeadFamily,
        trainingTagIDs requestedTrainingTagIDs: Set<UUID>,
        selectedAssetIDs: Set<UUID>
    ) async {
        switch family {
        case .centroid:
            isRebuildingPersonalModel = true
        case .adamW:
            isRebuildingPersonalAdamWModel = true
        }
        notice = nil
        defer {
            isRebuildingPersonalModel = false
            isRebuildingPersonalAdamWModel = false
            trainingWorkspaceActivity = nil
        }

        do {
            let activeTagIDs = Set(tags.filter { $0.state == .active }.map(\.id))
            let trainingTagIDs = requestedTrainingTagIDs.intersection(activeTagIDs)
            guard !trainingTagIDs.isEmpty else {
                notice = family == .adamW
                    ? .personalAdamWRebuildTagSelectionRequired
                    : .personalModelRebuildTagSelectionRequired
                return
            }
            let method = family.trainingRunMethod
            let orderedTagIDs = trainingTagIDs.sorted {
                $0.uuidString.lowercased() < $1.uuidString.lowercased()
            }
            let scope: TrainingWorkspaceActivityScope = selectedAssetIDs.isEmpty
                ? .allSources
                : .selectedAssets(count: selectedAssetIDs.count)
            let review = review
            let mediaKind = selectedMediaKind
            let refreshTask = startTrainingWorkspaceAutoRefresh()
            defer { refreshTask?.cancel() }
            // One selected tag => one independent training_run / 训练工程.
            // Tags queue sequentially through the rebuilder but never share a
            // multi-tag snapshot; failure/skip of one tag does not unwind others.
            var totalSampleCount = 0
            var trainedTagCount = 0
            var skippedNotReadyCount = 0
            var failedTagCount = 0
            var cancelled = false
            var lastFailureNotice: LibraryWorkspaceNotice?
            for tagID in orderedTagIDs {
                let currentTagName = tags.first(where: { $0.id == tagID })?.displayName
                    ?? tagID.uuidString
                trainingWorkspaceActivity = TrainingWorkspaceActivity(
                    method: method,
                    tagNames: [currentTagName],
                    scope: scope,
                    sampleCount: nil,
                    phase: .preparingSamples
                )
                let singleTagIDs: Set<UUID> = [tagID]
                let snapshotSource = AppPersonalTrainingSnapshotPortSource {
                    try review.personalTrainingSnapshot(
                        mediaKind: mediaKind,
                        limitingToTagIDs: singleTagIDs,
                        limitingToAssetIDs: selectedAssetIDs.isEmpty ? nil : selectedAssetIDs
                    )
                }
                let snapshot: PersonalTrainingSnapshot
                do {
                    snapshot = try await snapshotSource.currentSnapshot()
                } catch {
                    failedTagCount += 1
                    lastFailureNotice = family == .adamW
                        ? .personalAdamWRebuildFailed
                        : .personalModelRebuildFailed
                    continue
                }
                guard Self.hasMinimumPersonalTrainingSamples(snapshot) else {
                    skippedNotReadyCount += 1
                    continue
                }
                let sampleCount = Set(snapshot.decisions.map {
                    PersonalTrainingAssetRevision(
                        assetID: $0.assetID,
                        contentRevision: $0.contentRevision
                    )
                }).count
                trainingWorkspaceActivity = TrainingWorkspaceActivity(
                    method: method,
                    tagNames: [currentTagName],
                    scope: scope,
                    sampleCount: sampleCount,
                    phase: .preparingEmbeddings(completed: 0, total: sampleCount)
                )
                guard await ensurePersonalTrainingSampleEmbeddingsCached(snapshot) else {
                    // ensurePersonalTrainingSampleEmbeddingsCached already set notice.
                    failedTagCount += 1
                    lastFailureNotice = notice
                    notice = nil
                    continue
                }
                trainingWorkspaceActivity = TrainingWorkspaceActivity(
                    method: method,
                    tagNames: [currentTagName],
                    scope: scope,
                    sampleCount: sampleCount,
                    phase: .trainingAndPublishing
                )
                do {
                    _ = try await rebuilder.rebuild(snapshotSource: snapshotSource)
                    totalSampleCount += sampleCount
                    trainedTagCount += 1
                } catch let error as AppPersonalModelRebuildError {
                    switch error {
                    case .cancelled:
                        cancelled = true
                    case .invalidSnapshot:
                        skippedNotReadyCount += 1
                    case .modelUnavailable:
                        failedTagCount += 1
                        lastFailureNotice = .personalModelRebuildServiceUnavailable
                    case .embeddingUnavailable:
                        failedTagCount += 1
                        lastFailureNotice = .personalModelRebuildCacheUnavailable
                    case .alreadyRunning, .staleSnapshot:
                        failedTagCount += 1
                        lastFailureNotice = family == .adamW
                            ? .personalAdamWRebuildFailed
                            : .personalModelRebuildFailed
                    }
                    if cancelled { break }
                } catch is CancellationError {
                    cancelled = true
                    break
                } catch {
                    failedTagCount += 1
                    lastFailureNotice = family == .adamW
                        ? .personalAdamWRebuildFailed
                        : .personalModelRebuildFailed
                }
            }
            if cancelled {
                notice = nil
            } else if trainedTagCount > 0 {
                switch family {
                case .centroid:
                    notice = .personalModelRebuildCompleted(
                        tagCount: trainedTagCount,
                        sampleCount: totalSampleCount
                    )
                case .adamW:
                    notice = .personalAdamWRebuildCompleted(
                        tagCount: trainedTagCount,
                        sampleCount: totalSampleCount
                    )
                }
            } else if skippedNotReadyCount > 0, failedTagCount == 0 {
                notice = family == .adamW
                    ? .personalAdamWRebuildNotReady
                    : .personalModelRebuildNotReady
            } else {
                notice = lastFailureNotice ?? (family == .adamW
                    ? .personalAdamWRebuildFailed
                    : .personalModelRebuildFailed)
            }
        } catch {
            notice = family == .adamW
                ? .personalAdamWRebuildFailed
                : .personalModelRebuildFailed
        }
        await refreshTrainingWorkspace(presentation: .automatic)
    }

    private func startTrainingWorkspaceAutoRefresh() -> Task<Void, Never>? {
        guard trainingWorkspace != nil else { return nil }
        return Task { @MainActor [weak self] in
            while !Task.isCancelled {
                await self?.refreshTrainingWorkspace(presentation: .automatic)
                do {
                    try await Task.sleep(for: .milliseconds(500))
                } catch {
                    return
                }
            }
        }
    }

    /// Prepares embeddings for the resolved training snapshot samples.
    /// Returns false when preparation failed and `notice` was already set.
    private func ensurePersonalTrainingSampleEmbeddingsCached(
        _ snapshot: PersonalTrainingSnapshot
    ) async -> Bool {
        guard let cache = selectedAssetEmbeddingCache else {
            return true
        }
        let revisions = Set(snapshot.decisions.map {
            PersonalTrainingAssetRevision(
                assetID: $0.assetID,
                contentRevision: $0.contentRevision
            )
        }).sorted(by: PersonalTrainingAssetRevision.isOrderedBefore)
        guard !revisions.isEmpty else {
            return true
        }

        let service = service
        var cloudOnly = 0
        var failed = 0
        for (index, revision) in revisions.enumerated() {
            do {
                _ = try await cache.cacheSelectedAsset(
                    assetID: revision.assetID,
                    contentRevision: revision.contentRevision,
                    imageData: {
                        try await service.loadPreview(assetID: revision.assetID)
                    }
                )
            } catch AppSelectedAssetEmbeddingCacheError.modelUnavailable {
                notice = .selectedAssetEmbeddingModelUnavailable
                return false
            } catch PhotosLibraryError.cloudOnly {
                cloudOnly += 1
            } catch {
                failed += 1
            }
            if let activity = trainingWorkspaceActivity {
                trainingWorkspaceActivity = TrainingWorkspaceActivity(
                    method: activity.method,
                    tagNames: activity.tagNames,
                    scope: activity.scope,
                    sampleCount: activity.sampleCount,
                    phase: .preparingEmbeddings(
                        completed: index + 1,
                        total: revisions.count
                    )
                )
            }
        }

        if cloudOnly > 0 {
            notice = .personalModelRebuildPreviewUnavailable
            return false
        }
        if failed > 0 {
            notice = .personalModelRebuildCacheUnavailable
            return false
        }
        return true
    }

    private struct PersonalTrainingAssetRevision: Hashable {
        let assetID: UUID
        let contentRevision: Int

        static func isOrderedBefore(
            _ lhs: PersonalTrainingAssetRevision,
            _ rhs: PersonalTrainingAssetRevision
        ) -> Bool {
            let lhsID = lhs.assetID.uuidString.lowercased()
            let rhsID = rhs.assetID.uuidString.lowercased()
            return lhsID == rhsID
                ? lhs.contentRevision < rhs.contentRevision
                : lhsID < rhsID
        }
    }

    private static func hasMinimumPersonalTrainingSamples(
        _ snapshot: PersonalTrainingSnapshot
    ) -> Bool {
        guard !snapshot.personalTagIDs.isEmpty else {
            return false
        }
        return snapshot.personalTagIDs.allSatisfy { tagID in
            snapshot.decisions.filter {
                $0.tagID == tagID && $0.state == .manualAccepted
            }.count >= 2
        }
    }

    private static func labelVocabularyRevision(_ tagIDs: [UUID]) -> String {
        sha256(tagIDs.map { $0.uuidString.lowercased() }.joined(separator: "\n"))
    }

    private static func decisionSnapshotRevision(_ snapshot: PersonalTrainingSnapshot) -> String {
        let decisions = snapshot.decisions.sorted { lhs, rhs in
            let lhsKey = "\(lhs.tagID.uuidString.lowercased())|\(lhs.assetID.uuidString.lowercased())|\(lhs.contentRevision)|\(lhs.state.rawValue)"
            let rhsKey = "\(rhs.tagID.uuidString.lowercased())|\(rhs.assetID.uuidString.lowercased())|\(rhs.contentRevision)|\(rhs.state.rawValue)"
            return lhsKey < rhsKey
        }
        let lines = ["catalog|\(snapshot.catalogScopeID)"]
            + snapshot.personalTagIDs.map { "tag|\($0.uuidString.lowercased())" }.sorted()
            + decisions.map {
                "decision|\($0.assetID.uuidString.lowercased())|\($0.contentRevision)|\($0.tagID.uuidString.lowercased())|\($0.state.rawValue)"
            }
        return sha256(lines.joined(separator: "\n"))
    }

    private static func sha256(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    func toggleSinglePhotoView() {
        guard primarySelectedAssetID != nil else { return }
        stopVideoHoverPlayback()
        if isSinglePhotoPresented { videoViewingSession.stop() }
        isSinglePhotoPresented.toggle()
    }

    func openSinglePhotoView(assetID: UUID) async {
        guard items.contains(where: { $0.assetID == assetID })
            || reviewQueueItems.contains(where: { $0.assetID == assetID })
        else { return }
        stopVideoHoverPlayback()
        await selectAsset(assetID, reviewItemID: nil, openViewer: true)
    }

    func openSinglePhotoView(reviewItemID: ReviewQueueItemID) async {
        guard reviewQueueItems.contains(where: { $0.id == reviewItemID }) else { return }
        stopVideoHoverPlayback()
        await selectAsset(reviewItemID.assetID, reviewItemID: reviewItemID, openViewer: true)
    }

    func closeSinglePhotoView() {
        videoViewingSession.stop()
        isSinglePhotoPresented = false
    }

    /// Slimming members may not be in the current paged grid. Resolve their current
    /// catalog identity instead of inventing a revision for playback-side actions.
    func videoViewingIdentity(assetID: UUID) async throws -> LibraryVideoViewingSession.Identity {
        let service = service
        let detail = try await Self.offMain(priority: .userInitiated) {
            try service.fetchInspectorDetail(assetID: assetID)
        }
        try Task.checkCancellation()
        guard detail.assetID == assetID, detail.mediaKind == .video, detail.sourceState == .active else {
            throw LibraryOriginalAssetOpenError.unavailable
        }
        return .init(assetID: assetID, revision: detail.contentRevision)
    }

    func prepareVideoForViewing(assetID: UUID) async throws -> LibraryVideoPlaybackResource {
        stopVideoHoverPlayback()
        return try await videoPlaybackProvider.prepareVideoPlayback(assetID: assetID)
    }

    func recordVideoTechnicalMetadataForViewing(
        assetID: UUID, expectedRevision: Int, metadata: VideoTechnicalMetadata
    ) async {
        let service = service
        let persisted = try? await Self.offMain {
            try service.recordVideoTechnicalMetadata(
                assetID: assetID, expectedRevision: expectedRevision, metadata: metadata
            )
        }
        guard persisted == true, primarySelectedAssetID == assetID else { return }
        _ = await refreshInspector()
    }

    func downloadCloudVideoForViewing(
        assetID: UUID, expectedRevision: Int, grant: PhotosCloudDownloadGrant,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> LibraryVideoPlaybackResource {
        stopVideoHoverPlayback()
        return try await videoPlaybackProvider.downloadCloudVideoForPlayback(
            assetID: assetID, expectedRevision: expectedRevision, grant: grant, onProgress: onProgress
        )
    }

    func beginVideoHover(assetID: UUID) {
        guard !isSinglePhotoPresented, librarySlimmingPreviewAssetID == nil,
              let item = items.first(where: { $0.assetID == assetID }),
              item.mediaKind == .video,
              item.availability == .available
        else {
            return
        }
        if videoHoverPlayback?.assetID == assetID || pendingVideoHoverAssetID == assetID {
            return
        }

        stopVideoHoverPlayback()
        let requestID = UUID()
        videoHoverRequestID = requestID
        pendingVideoHoverAssetID = assetID
        let provider = videoPlaybackProvider
        let delay = videoHoverDelay
        videoHoverTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
                try Task.checkCancellation()
                let resource = try await provider.prepareVideoPlayback(assetID: assetID)
                guard let self,
                      !Task.isCancelled,
                      self.videoHoverRequestID == requestID,
                      self.pendingVideoHoverAssetID == assetID
                else {
                    resource.release()
                    return
                }
                let playback = LibraryVideoHoverPlayback(
                    assetID: assetID,
                    resource: resource
                )
                self.videoHoverPlayback = playback
                self.pendingVideoHoverAssetID = nil
                self.videoHoverTask = nil
                playback.play()
            } catch {
                guard let self, self.videoHoverRequestID == requestID else { return }
                self.pendingVideoHoverAssetID = nil
                self.videoHoverTask = nil
            }
        }
    }

    func endVideoHover(assetID: UUID) {
        guard pendingVideoHoverAssetID == assetID || videoHoverPlayback?.assetID == assetID else {
            return
        }
        stopVideoHoverPlayback()
    }

    func stopVideoHoverPlayback() {
        videoHoverRequestID = nil
        pendingVideoHoverAssetID = nil
        videoHoverTask?.cancel()
        videoHoverTask = nil
        if let playback = videoHoverPlayback {
            playback.stop()
            videoHoverPlayback = nil
        }
    }

    func moveSinglePhotoSelection(by offset: Int) async {
        guard isSinglePhotoPresented, offset != 0 else { return }
        videoViewingSession.stop()
        if reviewMode != nil {
            await moveReviewPrimarySelection(
                in: offset > 0 ? .right : .left,
                columnCount: abs(offset)
            )
        } else {
            await movePrimarySelection(by: offset)
        }
    }

    func movePrimarySelection(by offset: Int) async {
        guard offset != 0, let currentID = primarySelectedAssetID else { return }

        if offset > 0,
           let currentIndex = items.firstIndex(where: { $0.assetID == currentID }),
           currentIndex + offset >= items.count,
           let lastLoadedID = items.last?.assetID
        {
            await loadMoreIfNeeded(currentAssetID: lastLoadedID)
        }

        guard let currentIndex = items.firstIndex(where: { $0.assetID == currentID }) else {
            return
        }
        let targetIndex = min(max(currentIndex + offset, 0), items.count - 1)
        guard targetIndex != currentIndex else { return }
        await selectAsset(items[targetIndex].assetID)
    }

    func movePrimarySelection(
        in direction: LibraryGridNavigationDirection,
        columnCount: Int
    ) async {
        if primarySelectedAssetID == nil {
            guard let firstAssetID = items.first?.assetID else { return }
            await selectAsset(firstAssetID)
            return
        }
        let columns = max(columnCount, 1)
        let offset = switch direction {
        case .left: -1
        case .right: 1
        case .up: -columns
        case .down: columns
        }
        await movePrimarySelection(by: offset)
    }

    func movePrimarySelection(
        byPage direction: LibraryGridPageDirection,
        pageItemCount: Int
    ) async {
        if primarySelectedAssetID == nil {
            guard let firstAssetID = items.first?.assetID else { return }
            await selectAsset(firstAssetID)
            return
        }
        let distance = max(pageItemCount, 1)
        await movePrimarySelection(by: direction == .down ? distance : -distance)
    }

    func openSelectedOriginal() async {
        guard selectedAssetIDs.count == 1,
              let assetID = primarySelectedAssetID,
              !isOpeningOriginal
        else { return }
        await openOriginalAssetInSystemPlayer(assetID: assetID)
    }

    func openOriginalAssetInSystemPlayer(assetID: UUID) async {
        guard !isOpeningOriginal else { return }
        isOpeningOriginal = true
        defer { isOpeningOriginal = false }
        do {
            notice = nil
            try await originalAssetOpener.openOriginalAsset(assetID: assetID)
        } catch {
            notice = .originalOpenFailed
        }
    }

    func applyTagDecision(tagID: UUID, action: LibraryTagDecisionAction) async {
        let assetIDs = Array(selectedAssetIDs)
        _ = await applyTagDecision(tagID: tagID, action: action, assetIDs: assetIDs)
    }

    @discardableResult
    private func applyTagDecision(
        tagID: UUID,
        action: LibraryTagDecisionAction,
        assetIDs: [UUID]
    ) async -> Bool {
        guard !assetIDs.isEmpty else { return false }
        let service = service
        do {
            notice = nil
            let snapshot = try await Self.offMain {
                try service.mutateTag(tagID: tagID, assetIDs: assetIDs, action: action)
            }
            await didApplyTagDecision(snapshot, action: action, assetIDs: assetIDs)
            return true
        } catch {
            notice = tagNotice(for: error)
            return false
        }
    }

    func reviewDiscoverySuggestion(
        _ suggestion: DiscoveryMatch.Suggestion, on item: DiscoveryMatch, decision: PersistableTagDecision
    ) async throws {
        guard let discovery else { throw CatalogQueryError.tagUndoConflict }
        let snapshot = try await discovery.catalog.review(suggestion, on: item, decision: decision, now: clock.nowMs)
        await didApplyTagDecision(snapshot, action: decision == .accepted ? .accept : .reject, assetIDs: [item.id])
    }

    private func didApplyTagDecision(
        _ snapshot: TagMutationPriorStateSnapshot, action: LibraryTagDecisionAction, assetIDs: [UUID]
    ) async {
        let tagID = snapshot.tagID
        lastTagMutation = LibraryTagUndoRecord(snapshot: snapshot, appliedDecision: action.decision)
        applyGridDecision(snapshot: snapshot, newDecision: action.decision)
        if action == .accept {
            await generateContextualTagFeeds(tagID: tagID, anchorAssetIDs: assetIDs)
        }
        await enqueueAutomaticPersonalModelRebuildIfReady()
        if mutationAffectsCurrentFilter(tagID: tagID) {
            // Keep the already-loaded window mounted. Replacing it with page one
            // remounts a deeply paged LazyVGrid and moves the user's viewport.
            await reloadLoadedAssetWindow()
        }
        await refreshInspector()
        await refreshReviewState()
        publishTagMutationNotice(
            count: assetIDs.count,
            tagDisplayName: tagDisplayName(for: tagID),
            action: Self.tagMutationFeedbackKind(for: action)
        )
    }

    func requestTagDecision(tagID: UUID, action: LibraryTagDecisionAction) async {
        await applyTagDecision(tagID: tagID, action: action)
    }

    func undoLastTagMutation() async {
        guard let undo = lastTagMutation else { return }
        let service = service
        do {
            notice = nil
            try await Self.offMain { try service.restoreTagMutation(undo.snapshot) }
            if lastTagMutation?.snapshot == undo.snapshot {
                restoreGridDecision(undo)
                lastTagMutation = nil
            } else {
                await reloadLoadedAssetWindow()
            }
            await enqueueAutomaticPersonalModelRebuildIfReady()
            if mutationAffectsCurrentFilter(tagID: undo.snapshot.tagID) {
                await reloadLoadedAssetWindow()
            }
            await refreshInspector()
            if currentContextualTagFeed != nil {
                await refreshContextualTagFeedInspector()
            }
        } catch CatalogQueryError.tagUndoConflict {
            if lastTagMutation?.snapshot == undo.snapshot { lastTagMutation = nil }
            await reloadLoadedAssetWindow()
            await refreshReviewState()
            await refreshInspector()
            notice = .tagUndoConflict
        } catch {
            notice = .tagMutationFailed
            return
        }
    }

    func createAndAcceptTag(named rawName: String) async {
        let assetIDs = Array(selectedAssetIDs)
        await createAndAcceptTag(named: rawName, assetIDs: assetIDs)
    }

    private func createAndAcceptTag(named rawName: String, assetIDs: [UUID]) async {
        guard !assetIDs.isEmpty else { return }
        let service = service
        do {
            notice = nil
            let result = try await Self.offMain {
                try service.createTagAndAccept(rawName: rawName, assetIDs: assetIDs)
            }
            let snapshot = result.restoreSnapshot()
            lastTagMutation = LibraryTagUndoRecord(snapshot: snapshot, appliedDecision: .accepted)
            applyGridDecision(snapshot: snapshot, newDecision: .accepted)
            tags.append(TagListItem(
                id: result.tagID,
                displayName: result.displayName,
                state: .active,
                groupID: TagGroupSeed.classify(displayName: result.displayName).id
            ))
            tags.sort { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
            await generateContextualTagFeeds(tagID: result.tagID, anchorAssetIDs: assetIDs)
            await enqueueAutomaticPersonalModelRebuildIfReady()
            if tagPresence != .any || !TagNameNormalizer.trimUnicodeWhiteSpace(searchText).isEmpty {
                await reloadLoadedAssetWindow()
            }
            let selectionRefreshed = await refreshInspector()
            guard selectionRefreshed != .superseded else { return }
            if selectionRefreshed == .failed {
                restoreCommittedNewTagPresentation(result, assetIDs: assetIDs)
                notice = .tagSelectionRefreshFailed
            } else {
                publishTagMutationNotice(
                    count: assetIDs.count,
                    tagDisplayName: result.displayName,
                    action: .createdAndApplied
                )
            }
        } catch {
            notice = tagNotice(for: error)
        }
    }

    func requestCreateAndAcceptTag(named rawName: String) async {
        guard case let .success(name) = TagNameNormalizer.validateAndNormalize(rawName) else {
            return
        }
        await createAndAcceptTag(named: name.displayName)
    }

    func installPresetTags() async {
        let service = service
        do {
            notice = nil
            let result = try await Self.offMain { try service.installPresetTags() }
            guard !result.createdTags.isEmpty else {
                notice = .presetTagsAlreadyAvailable
                return
            }
            tags.append(contentsOf: result.createdTags)
            tags.sort { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
            lastTagMutation = nil
            notice = .presetTagsInstalled(createdCount: result.createdTags.count)
            await refreshInspector()
        } catch {
            notice = tagNotice(for: error)
        }
    }

    func renameTag(_ tagID: UUID, to rawName: String) async -> Bool {
        let service = service
        do {
            notice = nil
            let renamed = try await Self.offMain {
                try service.renameTag(tagID: tagID, rawName: rawName)
            }
            guard let index = tags.firstIndex(where: { $0.id == tagID }) else {
                notice = .tagMutationFailed
                return false
            }
            tags[index] = renamed
            tags.sort { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
            lastTagMutation = nil
            await loadFirstPage()
            await refreshInspector()
            return true
        } catch {
            notice = tagNotice(for: error)
            return false
        }
    }

    private func removeArchivedTagFromFilters(_ tagID: UUID) {
        selectedTagFilterDecisions.removeValue(forKey: tagID)
        selectedTagFilterIDs.remove(tagID)
        excludedTagFilterIDs.remove(tagID)
        if excludedContextualTagFeedTagIDs.remove(tagID) != nil {
            contextualTagFeedScopePreferences.saveExcludedTagIDs(
                excludedContextualTagFeedTagIDs
            )
        }
        let normalizedScope = contextualTagFeedTagScope
            .normalized(activeTagIDs: Set(tags.map(\.id)))
            .excluding(excludedContextualTagFeedTagIDs)
        if normalizedScope != contextualTagFeedTagScope {
            contextualTagFeedTagScope = normalizedScope
            contextualTagFeedScopePreferences.save(normalizedScope)
        }
    }

    func archiveTag(_ tagID: UUID) async -> Bool {
        let service = service
        do {
            notice = nil
            try await Self.offMain { try service.archiveTag(tagID: tagID) }
            tags.removeAll { $0.id == tagID }
            removeArchivedTagFromFilters(tagID)
            lastTagMutation = nil
            await enqueueAutomaticPersonalModelRebuildIfReady()
            await loadFirstPage()
            await refreshInspector()
            await refreshContextualTagFeed(generateRecentAnchors: false)
            return true
        } catch {
            notice = tagNotice(for: error)
            return false
        }
    }

    func moveTag(_ tagID: UUID, toGroupID: UUID) async -> Bool {
        guard let previous = prepareMoveTag(tagID, toGroupID: toGroupID) else {
            return false
        }
        return await persistMoveTag(tagID, toGroupID: toGroupID, previous: previous)
    }

    /// Synchronously applies a move in memory so drop targets can return success immediately.
    @discardableResult
    func acceptAndEnqueueMoveTag(_ tagID: UUID, toGroupID: UUID) -> Bool {
        guard let previous = prepareMoveTag(tagID, toGroupID: toGroupID) else {
            return false
        }
        Task { _ = await self.persistMoveTag(tagID, toGroupID: toGroupID, previous: previous) }
        return true
    }

    private func prepareMoveTag(_ tagID: UUID, toGroupID: UUID) -> TagListItem? {
        guard tagGroups.contains(where: { $0.id == toGroupID }),
              let index = tags.firstIndex(where: { $0.id == tagID })
        else {
            return nil
        }
        let current = tags[index]
        guard current.groupID != toGroupID else {
            return nil
        }
        notice = nil
        tagOrderPreferences.remove(tagID, from: current.groupID)
        tags[index] = TagListItem(
            id: current.id,
            displayName: current.displayName,
            state: current.state,
            groupID: toGroupID
        )
        let destinationTags = tags.filter { $0.groupID == toGroupID }
        tagOrderPreferences.append(tagID, to: toGroupID, tags: destinationTags)
        tagOrderRevision &+= 1
        return current
    }

    private func persistMoveTag(
        _ tagID: UUID,
        toGroupID: UUID,
        previous: TagListItem
    ) async -> Bool {
        let service = service
        do {
            let moved = try await Self.offMain {
                try service.moveTag(tagID: tagID, toGroupID: toGroupID)
            }
            if let index = tags.firstIndex(where: { $0.id == tagID }) {
                tags[index] = moved
            } else {
                tags.append(moved)
            }
            return true
        } catch {
            if let index = tags.firstIndex(where: { $0.id == tagID }) {
                tags[index] = previous
            }
            notice = tagGroupNotice(for: error)
            return false
        }
    }

    func createTagGroup(named rawName: String) async -> Bool {
        let service = service
        do {
            notice = nil
            let created = try await Self.offMain {
                try service.createTagGroup(rawName: rawName)
            }
            tagGroups.append(created)
            tagGroups.sort {
                if $0.sortOrder != $1.sortOrder {
                    return $0.sortOrder < $1.sortOrder
                }
                return $0.id.uuidString.lowercased() < $1.id.uuidString.lowercased()
            }
            return true
        } catch {
            notice = tagGroupNotice(for: error)
            return false
        }
    }

    func renameTagGroup(_ groupID: UUID, to rawName: String) async -> Bool {
        let service = service
        do {
            notice = nil
            let renamed = try await Self.offMain {
                try service.renameTagGroup(groupID: groupID, rawName: rawName)
            }
            guard let index = tagGroups.firstIndex(where: { $0.id == groupID }) else {
                notice = .tagMutationFailed
                return false
            }
            tagGroups[index] = renamed
            return true
        } catch {
            notice = tagGroupNotice(for: error)
            return false
        }
    }

    func moveTagGroups(
        fromOffsets sourceOffsets: IndexSet,
        toOffset destination: Int
    ) async -> Bool {
        let previous = tagGroups
        let validOffsets = sourceOffsets.filter { previous.indices.contains($0) }.sorted()
        guard !validOffsets.isEmpty else { return false }

        var reordered = previous
        let movedGroups = validOffsets.map { reordered[$0] }
        for offset in validOffsets.reversed() {
            reordered.remove(at: offset)
        }
        let removedBeforeDestination = validOffsets.filter { $0 < destination }.count
        let insertionIndex = min(
            max(destination - removedBeforeDestination, 0),
            reordered.endIndex
        )
        reordered.insert(contentsOf: movedGroups, at: insertionIndex)
        guard reordered.map(\.id) != previous.map(\.id) else { return false }

        notice = nil
        tagGroups = reordered.enumerated().map { offset, group in
            TagGroupListItem(
                id: group.id,
                displayName: group.displayName,
                sortOrder: offset,
                isSystem: group.isSystem
            )
        }
        let requestedGroupIDs = reordered.map(\.id)

        let service = service
        do {
            tagGroups = try await Self.offMain {
                try service.reorderTagGroups(groupIDs: requestedGroupIDs)
            }
            return true
        } catch {
            tagGroups = previous
            notice = tagGroupNotice(for: error)
            return false
        }
    }

    func moveTagGroup(_ groupID: UUID, by offset: Int) async -> Bool {
        guard offset != 0,
              let sourceOffset = tagGroups.firstIndex(where: { $0.id == groupID })
        else { return false }
        let targetOffset = sourceOffset + offset
        guard tagGroups.indices.contains(targetOffset) else { return false }
        let destination = targetOffset < sourceOffset ? targetOffset : targetOffset + 1
        return await moveTagGroups(
            fromOffsets: IndexSet(integer: sourceOffset),
            toOffset: destination
        )
    }

    func deleteTagGroup(_ groupID: UUID) async -> Bool {
        let service = service
        do {
            notice = nil
            try await Self.offMain { try service.deleteTagGroup(groupID: groupID) }
            tagGroups.removeAll { $0.id == groupID }
            let fallback = TagGroupSeed.other.id
            tags = tags.map { tag in
                guard tag.groupID == groupID else { return tag }
                return TagListItem(
                    id: tag.id,
                    displayName: tag.displayName,
                    state: tag.state,
                    groupID: fallback
                )
            }
            return true
        } catch {
            notice = tagGroupNotice(for: error)
            return false
        }
    }

    private func reload(runPendingJobs: Bool) async {
        phase = .loading
        let service = service
        do {
            sources = try await Self.offMain { try service.fetchSources() }
            tags = try await Self.offMain { try service.listTags() }
            tagGroups = try await Self.offMain { try service.listTagGroups() }
        } catch {
            phase = .failed(.catalogFailed)
            return
        }

        guard !sources.isEmpty else {
            sourceFolderCacheRevision &+= 1
            sourceFolderBranches = [:]
            sourceFolderSearchRequestIDs = [:]
            sourceFolderSearchStates = [:]
            items = []
            nextCursor = nil
            phase = .empty
            return
        }

        await loadFirstPage()
        await refreshReviewState()
        if runPendingJobs {
            startCatalogReconcileRunnerIfNeeded()
            startPersonalizationRunnerIfNeeded()
        }
    }

    private var remoteTagRefreshPending = false
    private var remoteTagRefreshRunning = false

    func remoteTagsDidChange() {
        remoteTagRefreshPending = true
        guard !remoteTagRefreshRunning else { return }
        remoteTagRefreshRunning = true
        Task { [weak self] in
            guard let self else { return }
            defer { remoteTagRefreshRunning = false }
            // Coalesce offline submissions and repeat if another commit lands during a read.
            while remoteTagRefreshPending {
                try? await Task.sleep(for: .milliseconds(200))
                remoteTagRefreshPending = false
                await refreshRemoteTagLibrary()
                if phase == .content, reviewMode == nil {
                    await reloadLoadedAssetWindow()
                }
                await refreshInspector()
                if currentContextualTagFeed != nil { await refreshContextualTagFeedInspector() }
                await refreshReviewState(deferQueueReloadWhileLoading: true)
            }
        }
    }

    private func refreshRemoteTagLibrary() async {
        let service = service
        do {
            let (updated, groups) = try await Self.offMain {
                (try service.listTags(), try service.listTagGroups())
            }
            if groups != tagGroups { tagGroups = groups }
            guard updated != tags else { return }
            let removed = Set(tags.map(\.id)).subtracting(updated.map(\.id))
            tags = updated
            for id in removed { removeArchivedTagFromFilters(id) }
            if case let .tagQueue(tagID, _) = reviewMode {
                if let tag = updated.first(where: { $0.id == tagID }) {
                    reviewMode = .tagQueue(tagID: tagID, displayName: tag.displayName)
                } else {
                    applyReviewOverviewPresentation()
                }
            }
        } catch {
            notice = .tagSelectionRefreshFailed
        }
    }

    func reloadPublishedPhoneLibrary() async {
        await reload(runPendingJobs: false)
        await refreshFolderNavigation()
    }

    func refreshFolderNavigation() async {
        sourceFolderCacheRevision &+= 1
        if !sourceFolderBranches.isEmpty { sourceFolderBranches = [:] }
        sourceFolderSearchRequestIDs = [:]
        if !sourceFolderSearchStates.isEmpty { sourceFolderSearchStates = [:] }
        await reconcileSelectedFolderAfterRefresh()
    }

    private func reconcileSelectedFolderAfterRefresh() async {
        guard var scope = selectedFolderScope else { return }
        let service = service
        do {
            while true {
                let candidateScope = scope
                let exists = try await Self.offMain(priority: .utility) {
                    try service.sourceFolderExists(candidateScope)
                }
                if exists {
                    if scope != selectedFolderScope {
                        selectedFolderScope = scope
                        folderNavigationRevision &+= 1
                    }
                    return
                }
                var components = scope.relativePath.split(separator: "/").map(String.init)
                guard components.count > 1 else {
                    selectedFolderScope = nil
                    folderNavigationRevision &+= 1
                    return
                }
                components.removeLast()
                scope = AssetFolderScope(
                    sourceID: scope.sourceID,
                    relativePath: components.joined(separator: "/")
                )
            }
        } catch {
            // A transient catalog read failure must not force the user out of
            // the selected folder.
        }
    }

    private func startCatalogReconcileRunnerIfNeeded(
        allowInLibrarySlimming: Bool = false,
        sourceIDs: Set<UUID>? = nil,
        presentsProgressImmediately: Bool = true
    ) {
        guard allowInLibrarySlimming || !isLibrarySlimmingWorkspaceActive else { return }
        catalogReconcileRunRequested = true
        guard catalogReconcileTask == nil else { return }
        let service = service
        let hasPendingWork = (try? service.hasPendingCatalogReconcileJobs()) ?? true
        guard hasPendingWork else {
            catalogReconcileRunRequested = false
            scheduleCatalogReconcileRetryIfNeeded()
            return
        }
        catalogReconcileRetryTask?.cancel()
        catalogReconcileRetryTask = nil
        catalogReconcileRetryScheduleID = nil
        isCatalogScanning = true
        if presentsProgressImmediately { isCatalogScanProgressVisible = true }
        catalogReconcileTask = Task { [weak self] in
            guard let self else { return }
            let progressMonitor = Task { [weak self] in
                await self?.monitorCatalogReconcileProgress(presentsProgressImmediately: presentsProgressImmediately)
            }
            repeat {
                self.catalogReconcileRunRequested = false
                do {
                    // Keep catalog reconcile below interactive QoS so sidebar
                    // navigation and thumbnail reads stay responsive mid-scan.
                    try await Self.offMain(priority: .utility) {
                        try service.runPendingReconcileJobs(sourceIDs: sourceIDs)
                        try service.runPendingPhotosReconcileJobs(sourceIDs: sourceIDs)
                    }
                    if let refreshed = try? await Self.offMain({ try service.fetchSources() }),
                       self.sources != refreshed {
                        self.sources = refreshed
                    }
                    await self.refreshFolderNavigation()
                    await self.reloadLoadedAssetWindow()
                    await self.refreshReviewState(deferQueueReloadWhileLoading: true)
                    self.startPersonalizationRunnerIfNeeded()
                } catch {
                    self.catalogReconcileRunRequested = false
                    if self.reportsLibrarySlimmingCatalogRefreshCompletion {
                        self.librarySlimmingStatusMessage = "照片来源刷新失败，请稍后重试"
                        self.reportsLibrarySlimmingCatalogRefreshCompletion = false
                    }
                    if let refreshed = try? await Self.offMain({ try service.fetchSources() }) {
                        self.sources = refreshed
                    }
                    if self.sources.contains(where: { $0.kind == .photos && $0.state == .authorizationRequired }) {
                        self.phase = .content
                        self.notice = .photosAuthorizationRequired
                    } else if self.items.isEmpty {
                        self.phase = .failed(.scanFailed)
                    } else {
                        self.notice = .backgroundScanFailed
                    }
                }
            } while self.catalogReconcileRunRequested
            progressMonitor.cancel()
            await progressMonitor.value
            if self.catalogReconcileProgress != nil { self.catalogReconcileProgress = nil }
            self.catalogReconcileTask = nil
            if self.catalogReconcileRunRequested {
                self.startCatalogReconcileRunnerIfNeeded(presentsProgressImmediately: presentsProgressImmediately)
            } else {
                if case .failed = self.phase {
                    // Preserve the visible scan failure instead of letting a
                    // final empty-page refresh overwrite it with `.content`.
                } else {
                    await self.reloadLoadedAssetWindow()
                }
                self.isCatalogScanning = false
                // Refresh command availability even when a quick scan never showed progress.
                self.isCatalogScanProgressVisible = false
                if self.reportsLibrarySlimmingCatalogRefreshCompletion {
                    self.librarySlimmingStatusMessage = "照片来源已刷新"
                    self.reportsLibrarySlimmingCatalogRefreshCompletion = false
                }
                self.scheduleCatalogReconcileRetryIfNeeded()
            }
        }
    }

    private func scheduleCatalogReconcileRetryIfNeeded() {
        let scheduleID = UUID()
        catalogReconcileRetryTask?.cancel()
        catalogReconcileRetryScheduleID = scheduleID
        let service = service
        let clock = clock
        catalogReconcileRetryTask = Task { @MainActor [weak self] in
            let retryAtMs: Int64?
            do {
                retryAtMs = try await Self.offMain(priority: .utility) {
                    try service.nextCatalogReconcileRetryAtMs()
                }
            } catch {
                guard let self, self.catalogReconcileRetryScheduleID == scheduleID else { return }
                self.catalogReconcileRetryTask = nil
                self.catalogReconcileRetryScheduleID = nil
                return
            }
            guard !Task.isCancelled,
                  let self,
                  self.catalogReconcileRetryScheduleID == scheduleID,
                  let retryAtMs
            else {
                if let self, self.catalogReconcileRetryScheduleID == scheduleID {
                    self.catalogReconcileRetryTask = nil
                    self.catalogReconcileRetryScheduleID = nil
                }
                return
            }

            let delayMs = max(0, retryAtMs - clock.nowMs)
            let maximumDelayMs = Int64(UInt64.max / 1_000_000)
            let delayNanoseconds = UInt64(min(delayMs, maximumDelayMs)) * 1_000_000
            if delayNanoseconds > 0 {
                do {
                    try await Task.sleep(nanoseconds: delayNanoseconds)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled,
                  self.catalogReconcileRetryScheduleID == scheduleID
            else { return }
            self.catalogReconcileRetryTask = nil
            self.catalogReconcileRetryScheduleID = nil
            self.startCatalogReconcileRunnerIfNeeded()
        }
    }

    private func monitorCatalogReconcileProgress(presentsProgressImmediately: Bool) async {
        if !presentsProgressImmediately {
            // A routine watcher update can finish in a frame or two. Publishing
            // progress immediately makes the workspace lay out before results are ready.
            do { try await Task.sleep(for: .milliseconds(32)) } catch { return }
        }
        let service = service
        // Soft refresh for Photos *and* folder scans: keep retrying until the
        // first batch appears, then only occasionally append newer indexed
        // assets — never remount the LazyVGrid.
        var lastPublishedProgressCompleted = 0
        var lastSoftReloadAtCompleted = 0
        var publishedFirstBatch = !items.isEmpty
        var lastMonitoredSourceID = selectedSourceID
        var hadCatalogProgress = false
        var lastProgressSourceID: UUID?
        let softReloadStride = 64
        while !Task.isCancelled {
            if lastMonitoredSourceID != selectedSourceID {
                lastMonitoredSourceID = selectedSourceID
                lastPublishedProgressCompleted = 0
                lastSoftReloadAtCompleted = 0
                publishedFirstBatch = !items.isEmpty
            }
            if let progress = try? await Self.offMain({
                try service.fetchCatalogReconcileProgress()
            }) {
                guard !Task.isCancelled else { return }
                if !isCatalogScanProgressVisible { isCatalogScanProgressVisible = true }
                if catalogReconcileProgress != progress { catalogReconcileProgress = progress }
                hadCatalogProgress = true
                lastProgressSourceID = progress.sourceID
                if isViewingCatalogProgressScope(progress), progress.completed > 0 {
                    let progressed = progress.completed > lastPublishedProgressCompleted
                    if progressed {
                        lastPublishedProgressCompleted = progress.completed
                    }
                    // Empty grid must keep retrying even when progress stalls,
                    // otherwise the first publish after a static progress tick is missed.
                    let waitingForFirstBatch = !publishedFirstBatch
                    let shouldSoftReload =
                        waitingForFirstBatch
                        || (progressed && progress.completed - lastSoftReloadAtCompleted >= softReloadStride)
                    if shouldSoftReload {
                        await loadFirstPage(remountGrid: false)
                        publishedFirstBatch = !items.isEmpty
                        if progressed {
                            lastSoftReloadAtCompleted = progress.completed
                        }
                    }
                }
            } else if hadCatalogProgress {
                hadCatalogProgress = false
                catalogReconcileProgress = nil
                if isViewingCompletedCatalogProgressScope(sourceID: lastProgressSourceID) {
                    await loadFirstPage(remountGrid: false)
                }
                lastProgressSourceID = nil
            }
            do {
                try await Task.sleep(for: catalogProgressRefreshInterval)
            } catch {
                return
            }
        }
    }

    /// Soft-reload only when the user is looking at the scanning scope (or "全部").
    private func isViewingCatalogProgressScope(_ progress: CatalogReconcileProgress) -> Bool {
        if selectedSourceID == nil {
            return true
        }
        switch progress.sourceKind {
        case .photos:
            return selectedSourceIsPhotos
        case .folder:
            if let scanningID = progress.sourceID {
                return selectedSourceID == scanningID
            }
            guard let selected = sources.first(where: { $0.id == selectedSourceID }) else {
                return false
            }
            return selected.displayName == progress.sourceDisplayName
        }
    }

    private func isViewingCompletedCatalogProgressScope(sourceID: UUID?) -> Bool {
        if selectedSourceID == nil {
            return true
        }
        if let sourceID {
            if let selected = sources.first(where: { $0.id == selectedSourceID }),
               selected.kind == .photos,
               let completed = sources.first(where: { $0.id == sourceID }),
               completed.kind == .photos
            {
                return true
            }
            return selectedSourceID == sourceID
        }
        return selectedSourceIsPhotos
    }

    private func loadFirstPage(remountGrid: Bool = true) async {
        let requestID = UUID()
        assetPageRequestID = requestID
        let service = service
        let filter = currentFilter
        let sort = sort
        do {
            let result = try await Self.offMain {
                let page = try service.fetchAssetPage(filter: filter, sort: sort, cursor: nil)
                let favorites = try service.fetchFavoriteStates(assetIDs: page.items.map(\.assetID))
                return (page, favorites)
            }
            let page = result.0
            guard assetPageRequestID == requestID else { return }
            mergeFavoriteStates(result.1)
            let visibleItems = page.items.filter {
                !hiddenRecycledAssetIDs.contains($0.assetID)
            }
            let refreshedItems: [AssetGridItemProjection]
            let refreshedCursor: AssetPageCursor?
            if remountGrid {
                refreshedItems = visibleItems
                refreshedCursor = page.nextCursor
            } else {
                // Progress polling is a soft refresh. It may run after the user
                // has paged far beyond the first 100 assets, so replacing the
                // grid here would collapse the visible window and strand the
                // LazyVGrid's already-completed pagination task.
                let firstPageIDs = Set(visibleItems.map(\.assetID))
                refreshedItems = visibleItems + items.filter {
                    !firstPageIDs.contains($0.assetID)
                        && !hiddenRecycledAssetIDs.contains($0.assetID)
                }
                refreshedCursor = nextCursor ?? page.nextCursor
            }
            if !remountGrid,
               refreshedItems == items,
               refreshedCursor == nextCursor
            {
                return
            }
            items = refreshedItems
            nextCursor = refreshedCursor
            if remountGrid {
                assetGridRevision += 1
            }
            let hadSelection = !selectedAssetIDs.isEmpty
            let visibleIDs = Set(refreshedItems.map(\.assetID))
            selectedAssetIDs.formIntersection(visibleIDs)
            resetCloudPreviewIfSelectionChanged()
            if selectedAssetIDs.isEmpty {
                isSinglePhotoPresented = false
                inspectorDetail = nil
                inspectorTags = []
                if hadSelection {
                    notice = .selectionHiddenByFilter
                }
            } else if selectedAssetIDs.count == 1,
                      let selectedAssetID = selectedAssetIDs.first,
                      inspectorDetail?.assetID != selectedAssetID
            {
                _ = await refreshInspector()
            }
            phase = .content
        } catch {
            guard assetPageRequestID == requestID else { return }
            phase = .failed(.catalogFailed)
        }
    }

    /// Reconciles the currently loaded pagination depth after catalog or tag
    /// mutations. Unlike a first-page refresh, this preserves the user's
    /// scrollable window while also removing assets that no longer satisfy the
    /// active filter.
    private func reloadLoadedAssetWindow() async {
        let requestID = UUID()
        assetPageRequestID = requestID
        let service = service
        let filter = currentFilter
        let sort = sort
        let minimumItemCount = max(items.count, 1)
        let knownFavoriteAssetIDs = Set(favoriteStates.keys)
        do {
            let result = try await Self.offMain {
                let page = try service.fetchAssetWindow(
                    filter: filter,
                    sort: sort,
                    minimumItemCount: minimumItemCount
                )
                let missingFavoriteAssetIDs = page.items.lazy
                    .map(\.assetID)
                    .filter { !knownFavoriteAssetIDs.contains($0) }
                let favorites: [UUID: MediaFavoriteState] = missingFavoriteAssetIDs.isEmpty
                    ? [:]
                    : try service.fetchFavoriteStates(assetIDs: Array(missingFavoriteAssetIDs))
                return (page, favorites)
            }
            guard assetPageRequestID == requestID else { return }
            let page = result.0
            mergeFavoriteStates(result.1)
            let visibleItems = page.items.filter {
                !hiddenRecycledAssetIDs.contains($0.assetID)
            }
            if visibleItems == items, page.nextCursor == nextCursor {
                return
            }
            items = visibleItems
            nextCursor = page.nextCursor
            let hadSelection = !selectedAssetIDs.isEmpty
            if hadSelection {
                let visibleIDs = Set(visibleItems.map(\.assetID))
                let retainedSelection = selectedAssetIDs.intersection(visibleIDs)
                if selectedAssetIDs != retainedSelection { selectedAssetIDs = retainedSelection }
            }
            resetCloudPreviewIfSelectionChanged()
            if selectedAssetIDs.isEmpty {
                if isSinglePhotoPresented { isSinglePhotoPresented = false }
                if inspectorDetail != nil { inspectorDetail = nil }
                if !inspectorTags.isEmpty { inspectorTags = [] }
                if hadSelection {
                    notice = .selectionHiddenByFilter
                }
            } else if selectedAssetIDs.count == 1,
                      let selectedAssetID = selectedAssetIDs.first,
                      inspectorDetail?.assetID != selectedAssetID
            {
                _ = await refreshInspector()
            }
            if phase != .content { phase = .content }
        } catch {
            guard assetPageRequestID == requestID else { return }
            phase = .failed(.catalogFailed)
        }
    }

    func applySearchText(_ text: String) async {
        searchText = text
        await loadFirstPage()
    }

    func scheduleSearchText(_ text: String) {
        searchDebounceTask?.cancel()
        let interval = text.isEmpty ? Duration.zero : searchDebounceInterval
        searchDebounceTask = Task { [weak self] in
            do {
                try await Task.sleep(for: interval)
            } catch {
                return
            }
            await self?.applySearchText(text)
        }
    }

    func submitSearchText(_ text: String) async {
        searchDebounceTask?.cancel()
        searchDebounceTask = nil
        await applySearchText(text)
    }

    func toggleAcceptedTagFilter(_ tagID: UUID) async {
        await toggleIncludedTagFilter(tagID, matchMode: .any)
    }

    func toggleIncludedTagFilter(_ tagID: UUID, matchMode: TagMatchMode = .any) async {
        excludedTagFilterIDs.remove(tagID)
        if selectedTagFilterDecisions[tagID] == .accepted {
            selectedTagFilterDecisions.removeValue(forKey: tagID)
            selectedTagFilterIDs.remove(tagID)
        } else {
            selectedTagFilterDecisions[tagID] = .accepted
            selectedTagFilterIDs.insert(tagID)
            tagPresence = .any
            // Mode follows the gesture that adds the tag: plain click = union,
            // ⌘-click = intersection. Removing a tag does not change mode.
            tagMatchMode = matchMode
        }
        await reloadAfterTagFilterChange()
    }

    func filterToSingleIncludedTag(_ tagID: UUID) async {
        selectedTagFilterDecisions = [tagID: .accepted]
        selectedTagFilterIDs = [tagID]
        excludedTagFilterIDs = []
        tagPresence = .any
        await reloadAfterTagFilterChange()
    }

    func clearTagFilters() async {
        guard hasActiveTagFilters else { return }
        selectedTagFilterDecisions = [:]
        selectedTagFilterIDs = []
        excludedTagFilterIDs = []
        await reloadAfterTagFilterChange()
    }

    func toggleExcludedTagFilter(_ tagID: UUID) async {
        selectedTagFilterDecisions.removeValue(forKey: tagID)
        selectedTagFilterIDs.remove(tagID)
        if excludedTagFilterIDs.contains(tagID) {
            excludedTagFilterIDs.remove(tagID)
        } else {
            excludedTagFilterIDs.insert(tagID)
            tagPresence = .any
        }
        await reloadAfterTagFilterChange()
    }

    func isTagFilterIncluded(_ tagID: UUID) -> Bool {
        selectedTagFilterDecisions[tagID] == .accepted
    }

    func isTagFilterExcluded(_ tagID: UUID) -> Bool {
        excludedTagFilterIDs.contains(tagID)
    }

    func setTagMatchMode(_ mode: TagMatchMode) async {
        tagMatchMode = mode
        await reloadAfterTagFilterChange()
    }

    func setTagPresence(_ presence: TagPresenceFilter) async {
        tagPresence = presence
        if presence != .any {
            selectedTagFilterDecisions = [:]
            selectedTagFilterIDs = []
            excludedTagFilterIDs = []
        }
        await loadFirstPage()
    }

    func setGridDensity(_ density: LibraryGridDensity) {
        gridDensity = density
    }

    func setThumbnailAspectMode(_ mode: LibraryThumbnailAspectMode) {
        thumbnailAspectMode = mode
    }

    func toggleAvailabilityFilter(_ availability: AssetAvailability) async {
        if let index = selectedAvailabilities.firstIndex(of: availability) {
            selectedAvailabilities.remove(at: index)
        } else {
            selectedAvailabilities.append(availability)
        }
        await loadFirstPage()
    }

    func clearAvailabilityFilters() async {
        guard !selectedAvailabilities.isEmpty else { return }
        selectedAvailabilities = []
        await loadFirstPage()
    }

    func toggleMediaTypeFilterGroup(_ mediaTypes: [String]) async {
        let mediaTypes = mediaTypes.filter { !$0.isEmpty }
        guard !mediaTypes.isEmpty else { return }

        if mediaTypes.allSatisfy(selectedMediaTypes.contains) {
            selectedMediaTypes.removeAll { mediaTypes.contains($0) }
        } else {
            for mediaType in mediaTypes where !selectedMediaTypes.contains(mediaType) {
                selectedMediaTypes.append(mediaType)
            }
        }
        await loadFirstPage()
    }

    func clearMediaTypeFilters() async {
        guard !selectedMediaTypes.isEmpty else { return }
        selectedMediaTypes = []
        await loadFirstPage()
    }

    func setVideoDurationFilter(_ filter: VideoDurationFilter) async {
        guard selectedMediaKind == .video else { return }
        videoDurationFilter = filter
        await loadFirstPage()
    }

    func setVideoOrientationFilter(_ filter: VideoOrientationFilter) async {
        guard selectedMediaKind == .video else { return }
        videoOrientationFilter = filter
        await loadFirstPage()
    }

    func setMediaKind(_ mediaKind: MediaKind) async {
        guard selectedMediaKind != mediaKind || worldMapGalleryScope?.selectionQuery.effectiveMediaScope == .all else { return }
        if let scope = worldMapGalleryScope {
            let query = scope.selectionQuery
            worldMapGalleryScope = WorldMapGalleryScope(
                clusterID: scope.clusterID, displayName: scope.displayName, photoCount: scope.photoCount,
                selectionQuery: WorldMapCatalogSelectionQuery(
                    cellDegrees: query.cellDegrees, longitudeBucket: query.longitudeBucket,
                    latitudeBucket: query.latitudeBucket, bounds: query.bounds,
                    maximumAssets: query.maximumAssets, mediaScope: mediaKind == .video ? .videos : .photos))
        }
        stopVideoHoverPlayback()
        videoViewingSession.stop()
        assetPageRequestID = UUID()
        searchDebounceTask?.cancel()
        selectedMediaKind = mediaKind
        selectedMediaTypes = []
        videoDurationFilter = .any
        videoOrientationFilter = .any
        selectedAssetIDs = []
        selectionAnchorID = nil
        isSinglePhotoPresented = false
        inspectorDetail = nil
        inspectorTags = []
        assetPendingSuggestions = []
        cloudPreviewState = .hidden
        if reviewMode != nil {
            reviewPageRequestID = UUID()
            reviewMode = .overview
            reviewQueueItems = []
            reviewNextCursor = nil
            selectedReviewItemID = nil
            suggestionOverviews = []
            pendingSuggestionTotal = 0
            await refreshReviewState()
            return
        }
        await loadFirstPage()
    }

    func clearAssetPropertyFilters() async {
        guard hasAssetPropertyFilters else { return }
        selectedAvailabilities = []
        selectedMediaTypes = []
        videoDurationFilter = .any
        videoOrientationFilter = .any
        await loadFirstPage()
    }

    func isMediaTypeFilterGroupSelected(_ mediaTypes: [String]) -> Bool {
        !mediaTypes.isEmpty && mediaTypes.allSatisfy(selectedMediaTypes.contains)
    }

    func setSort(_ newSort: AssetPageSort) async {
        guard sort != newSort else { return }
        sort = newSort
        await loadFirstPage()
    }

    func setTagDecisionFilter(
        tagID: UUID,
        decision: PersistableTagDecision?
    ) async {
        selectedTagFilterDecisions[tagID] = decision
        selectedTagFilterIDs = Set(selectedTagFilterDecisions.keys)
        // Decision-panel include/reject must not leave the same tag excluded.
        excludedTagFilterIDs.remove(tagID)
        if decision != nil {
            tagPresence = .any
        }
        await reloadAfterTagFilterChange()
    }

    func showAcceptedTag(_ tagID: UUID) async {
        await filterToSingleIncludedTag(tagID)
    }

    func tagFilterDecision(for tagID: UUID) -> PersistableTagDecision? {
        selectedTagFilterDecisions[tagID]
    }

    private func reloadAfterTagFilterChange() async {
        if case let .tagQueue(tagID, _) = reviewMode {
            reviewPageRequestID = UUID()
            reviewQueueItems = []
            reviewNextCursor = nil
            selectedReviewItemID = nil
            selectedAssetIDs = []
            isSinglePhotoPresented = false
            await loadReviewQueueFirstPage(tagID: tagID)
        } else if reviewMode == nil {
            await loadFirstPage()
        }
    }

    private var reviewQueueTagFilter: ReviewQueueTagFilter {
        ReviewQueueTagFilter(
            decisions: tags.compactMap { tag in
                selectedTagFilterDecisions[tag.id].map {
                    TagDecisionFilter(tagID: tag.id, decision: $0)
                }
            },
            excludedTagIDs: excludedTagFilterIDs.sorted {
                $0.uuidString < $1.uuidString
            },
            matchMode: tagMatchMode
        )
    }

    private var currentFilter: AssetPageFilter {
        AssetPageFilter(
            sourceIDs: selectedSourceID.map { [$0] } ?? [],
            folderScope: selectedFolderScope,
            tagDecisionFilters: tags
                .filter { selectedTagFilterIDs.contains($0.id) }
                .compactMap { tag in
                    selectedTagFilterDecisions[tag.id].map {
                        TagDecisionFilter(tagID: tag.id, decision: $0)
                    }
                },
            excludedTagIDs: Array(excludedTagFilterIDs),
            tagMatchMode: tagMatchMode,
            availabilities: selectedAvailabilities,
            mediaKinds: worldMapGalleryScope.map { scope in
                switch scope.selectionQuery.effectiveMediaScope {
                case .photos: [.image]
                case .videos: [.video]
                case .all: []
                }
            } ?? [selectedMediaKind],
            mediaTypes: selectedMediaTypes,
            videoDuration: selectedMediaKind == .video ? videoDurationFilter : .any,
            videoOrientation: selectedMediaKind == .video ? videoOrientationFilter : .any,
            tagPresence: tagPresence,
            favorite: isBrowsingFavorites ? .favorited : .any,
            searchText: searchText,
            worldMapSelection: worldMapGalleryScope?.selectionQuery
        )
    }

    func dismissNotice() {
        notice = nil
    }

    func favoriteState(for assetID: UUID) -> MediaFavoriteState {
        optimisticFavorites[assetID]?.state ?? unverifiedFavoriteStates[assetID] ?? favoriteStates[assetID] ?? .none(assetID: assetID)
    }

    var favoritePendingSyncCount: Int {
        favoriteStates.values.lazy.filter { $0.syncStatus == .pending }.count
    }

    var favoriteFailedSyncCount: Int {
        favoriteStates.values.lazy.filter { $0.syncStatus == .failed }.count
    }

    func ensureFavoriteStatesLoaded(assetIDs: [UUID]) async {
        let requestedIDs = Set(assetIDs)
        let missingIDs = requestedIDs.filter { favoriteStates[$0] == nil || unverifiedFavoriteStates[$0] != nil }
        pendingFavoriteStateLoadAssetIDs.formUnion(
            missingIDs.subtracting(favoriteStateLoadInFlightAssetIDs)
        )
        let joinsInFlightLoad = !requestedIDs.isDisjoint(
            with: favoriteStateLoadInFlightAssetIDs
        )
        guard !pendingFavoriteStateLoadAssetIDs.isEmpty || joinsInFlightLoad else { return }

        if favoriteStateLoadTask == nil {
            favoriteStateLoadTask = Task { [weak self] in
                guard let self else { return }
                await self.drainFavoriteStateLoadQueue()
            }
        }
        await favoriteStateLoadTask?.value
    }

    private func drainFavoriteStateLoadQueue() async {
        await Task.yield()
        while !pendingFavoriteStateLoadAssetIDs.isEmpty {
            let queuedIDs = pendingFavoriteStateLoadAssetIDs
            pendingFavoriteStateLoadAssetIDs.removeAll()
            let batchIDs = queuedIDs.filter {
                favoriteStates[$0] == nil || unverifiedFavoriteStates[$0] != nil
            }
            guard !batchIDs.isEmpty else { continue }

            favoriteStateLoadInFlightAssetIDs.formUnion(batchIDs)
            let service = service
            do {
                let fetched = try await Self.offMain(priority: .utility) {
                    try service.fetchFavoriteStates(assetIDs: Array(batchIDs))
                }
                mergeFavoriteStates(fetched)
                for id in fetched.keys { unverifiedFavoriteStates.removeValue(forKey: id) }
            } catch {
                favoriteStatusMessage = "无法读取红心状态。"
            }
            favoriteStateLoadInFlightAssetIDs.subtract(batchIDs)
        }
        favoriteStateLoadTask = nil
    }

    func toggleFavorite(assetID: UUID) async {
        if favoriteStates[assetID] == nil || unverifiedFavoriteStates[assetID] != nil {
            await ensureFavoriteStatesLoaded(assetIDs: [assetID])
            guard favoriteStates[assetID] != nil, unverifiedFavoriteStates[assetID] == nil else {
                favoriteStatusMessage = "无法确认当前红心状态，请再试一次。"
                return
            }
        }
        await writeFavorite(assetIDs: [assetID], isFavorite: !favoriteState(for: assetID).isFavorite)
    }

    func setFavorite(assetIDs: [UUID], isFavorite: Bool) async {
        let uniqueIDs = Array(Set(assetIDs))
        guard !uniqueIDs.isEmpty else { return }
        await ensureFavoriteStatesLoaded(assetIDs: uniqueIDs)
        await writeFavorite(assetIDs: uniqueIDs, isFavorite: isFavorite)
    }

    private func writeFavorite(assetIDs uniqueIDs: [UUID], isFavorite: Bool) async {
        let intent = UUID()
        var targets: [UUID: MediaFavoriteState] = [:]
        for assetID in uniqueIDs {
            let old = favoriteState(for: assetID)
            let target = MediaFavoriteState(
                assetID: assetID,
                isFavorite: isFavorite,
                photosObservedValue: old.photosObservedValue,
                syncStatus: old.photosObservedValue == nil ? .localOnly : .pending,
                intentRevision: old.intentRevision + 1,
                requestedAtMs: clock.nowMs,
                photosObservedModifiedAtMs: old.photosObservedModifiedAtMs,
                lastErrorCode: nil
            )
            optimisticFavorites[assetID] = (intent, target)
            targets[assetID] = target
        }
        if isBrowsingFavorites, !isFavorite {
            removeUnfavoritedItemsFromLoadedWindow(Set(uniqueIDs))
        }

        let preceding = favoriteWriteTask
        let write = Task {
            await preceding?.value
            let service = service
            let summary = try? await Self.offMain {
                try service.setFavorite(assetIDs: uniqueIDs, isFavorite: isFavorite)
            }
            let refreshed = try? await Self.offMain {
                try service.fetchFavoriteStates(assetIDs: uniqueIDs)
            }
            if let refreshed { mergeFavoriteStates(refreshed) }
            for id in uniqueIDs {
                if refreshed?[id] != nil {
                    unverifiedFavoriteStates.removeValue(forKey: id)
                } else if summary != nil {
                    unverifiedFavoriteStates[id] = targets[id]
                } else {
                    unverifiedFavoriteStates[id] = unverifiedFavoriteStates[id] ?? favoriteStates[id] ?? .none(assetID: id)
                }
            }
            guard finishFavoriteIntent(intent, assetIDs: uniqueIDs) else { return }
            if summary == nil && isBrowsingFavorites && !isFavorite { await reloadLoadedAssetWindow() }
            guard uniqueIDs.allSatisfy({ refreshed?[$0] != nil }) else {
                favoriteStatusMessage = "暂时无法核对红心状态，下次操作时会重新读取。"
                return
            }
            guard let summary else {
                favoriteStatusMessage = "红心操作未全部完成，已重新读取当前状态。"
                return
            }
            let action = isFavorite ? "已加入红心" : "已取消红心"
            if summary.failedCount > 0 {
                favoriteStatusMessage = "\(action) \(summary.changedCount) 项；\(summary.failedCount) 项 Photos 同步失败，可重试。"
            } else if summary.pendingCount > 0 {
                favoriteStatusMessage = "\(action) \(summary.changedCount) 项；\(summary.pendingCount) 项等待 Photos 同步。"
            } else {
                favoriteStatusMessage = "\(action) \(summary.changedCount) 项。"
            }
        }
        favoriteWriteTask = write
        await write.value
        if optimisticFavorites.isEmpty { favoriteWriteTask = nil }
    }

    private func finishFavoriteIntent(_ intent: UUID, assetIDs: [UUID]) -> Bool {
        let current = assetIDs.filter { optimisticFavorites[$0]?.intent == intent }
        for assetID in current { optimisticFavorites.removeValue(forKey: assetID) }
        return !current.isEmpty
    }

    private func mergeFavoriteStates(_ states: [UUID: MediaFavoriteState]) {
        favoriteStates.merge(states) { current, latest in
            current.intentRevision > latest.intentRevision ? current : latest
        }
    }

    func retryPendingFavoriteSync() async {
        let service = service
        do {
            let summary = try await Self.offMain {
                try service.retryPendingFavoriteSync(sourceIDs: nil)
            }
            let visibleIDs = items.map(\.assetID)
            let refreshed = try await Self.offMain {
                try service.fetchFavoriteStates(assetIDs: visibleIDs)
            }
            mergeFavoriteStates(refreshed)
            favoriteStatusMessage = summary.failedCount == 0 && summary.pendingCount == 0
                ? "Photos 红心同步已完成。"
                : "仍有 \(summary.pendingCount) 项待同步、\(summary.failedCount) 项失败。"
        } catch {
            favoriteStatusMessage = "重试 Photos 红心同步失败。"
        }
    }

    func requestFavoriteNavigation() {
        favoriteNavigationNonce = UUID()
    }

    private func removeUnfavoritedItemsFromLoadedWindow(_ removedIDs: Set<UUID>) {
        guard !removedIDs.isEmpty else { return }
        let oldItems = items
        let primaryIndex = primarySelectedAssetID.flatMap { selectedID in
            oldItems.firstIndex(where: { $0.assetID == selectedID })
        }
        items.removeAll { removedIDs.contains($0.assetID) }
        selectedAssetIDs.subtract(removedIDs)
        if selectedAssetIDs.isEmpty,
           let primaryIndex,
           !items.isEmpty
        {
            let replacementIndex = min(primaryIndex, items.count - 1)
            selectedAssetIDs = [items[replacementIndex].assetID]
            Task { _ = await refreshInspector() }
        }
    }

    private func tagNotice(for error: Error) -> LibraryWorkspaceNotice {
        switch error as? CatalogQueryError {
        case .invalidTagName:
            .invalidTagName
        case .duplicateTag:
            .duplicateTag
        default:
            .tagMutationFailed
        }
    }

    private func tagGroupNotice(for error: Error) -> LibraryWorkspaceNotice {
        switch error as? CatalogQueryError {
        case .invalidTagName:
            .invalidTagGroupName
        case .duplicateTag:
            .duplicateTagGroup
        case .systemGroupProtected:
            .systemTagGroupProtected
        default:
            .tagMutationFailed
        }
    }

    private func mutationAffectsCurrentFilter(tagID: UUID) -> Bool {
        selectedTagFilterIDs.contains(tagID) ||
        excludedTagFilterIDs.contains(tagID) ||
        tagPresence != .any ||
        !TagNameNormalizer.trimUnicodeWhiteSpace(searchText).isEmpty
    }

    private func applyGridDecision(
        snapshot: TagMutationPriorStateSnapshot,
        newDecision: TagDecisionQueryState
    ) {
        for prior in snapshot.priorStates {
            replaceGridDecision(
                assetID: prior.assetID,
                oldDecision: prior.priorState,
                newDecision: newDecision
            )
        }
    }

    private func restoreGridDecision(_ undo: LibraryTagUndoRecord) {
        for prior in undo.snapshot.priorStates {
            replaceGridDecision(
                assetID: prior.assetID,
                oldDecision: undo.appliedDecision,
                newDecision: prior.priorState
            )
        }
    }

    private func replaceGridDecision(
        assetID: UUID,
        oldDecision: TagDecisionQueryState,
        newDecision: TagDecisionQueryState
    ) {
        guard let index = items.firstIndex(where: { $0.assetID == assetID }) else { return }
        switch oldDecision {
        case .accepted:
            items[index].acceptedTagCount = max(0, items[index].acceptedTagCount - 1)
        case .rejected:
            items[index].rejectedTagCount = max(0, items[index].rejectedTagCount - 1)
        case .unknown:
            break
        }
        switch newDecision {
        case .accepted:
            items[index].acceptedTagCount += 1
        case .rejected:
            items[index].rejectedTagCount += 1
        case .unknown:
            break
        }
    }


    private enum InspectorRefreshResult {
        case refreshed, superseded, failed
    }

    @discardableResult
    private func refreshInspector() async -> InspectorRefreshResult {
        resetCloudPreviewIfSelectionChanged()
        let requestID = UUID()
        inspectorRequestID = requestID
        let selectionSnapshot = selectedAssetIDs
        if inspectorSelection != selectionSnapshot {
            inspectorSelection = selectionSnapshot
            if inspectorDetail != nil { inspectorDetail = nil }
            if !inspectorTags.isEmpty { inspectorTags = [] }
            if !assetPendingSuggestions.isEmpty { assetPendingSuggestions = [] }
        }
        let assetIDs = Array(selectionSnapshot)
        guard !assetIDs.isEmpty else { return .refreshed }

        let service = service
        let reviewPort = review
        let availableTags = tags
        do {
            if assetIDs.count == 1, let assetID = assetIDs.first {
                let detail = try await Self.offMain(priority: .high) {
                    try service.fetchInspectorDetail(assetID: assetID)
                }
                let pending = try await Self.offMain(priority: .high) {
                    try reviewPort.pendingSuggestionsForAsset(assetID: assetID)
                }
                guard inspectorRequestID == requestID, selectedAssetIDs == selectionSnapshot else { return .superseded }
                let tagPresentation = detail.tags
                    .filter { $0.tagState == .active }
                    .map {
                        LibraryInspectorTagPresentation(
                            id: $0.tagID,
                            displayName: $0.displayName,
                            decision: LibraryInspectorTagDecisionState($0.decision)
                        )
                    }
                if inspectorDetail != detail { inspectorDetail = detail }
                if inspectorTags != tagPresentation { inspectorTags = tagPresentation }
                if assetPendingSuggestions != pending { assetPendingSuggestions = pending }
            } else {
                let aggregates = try await Self.offMain {
                    try service.selectionAggregate(tagIDs: availableTags.map(\.id), assetIDs: assetIDs)
                }
                guard inspectorRequestID == requestID, selectedAssetIDs == selectionSnapshot else { return .superseded }
                let aggregateByTagID = Dictionary(uniqueKeysWithValues: aggregates.map { ($0.tagID, $0) })
                inspectorDetail = nil
                assetPendingSuggestions = []
                inspectorTags = availableTags.compactMap { tag in
                    guard let aggregate = aggregateByTagID[tag.id] else { return nil }
                    let decision: LibraryInspectorTagDecisionState
                    if aggregate.acceptedCount == assetIDs.count {
                        decision = .accepted
                    } else if aggregate.rejectedCount == assetIDs.count {
                        decision = .rejected
                    } else if aggregate.unknownCount == assetIDs.count {
                        decision = .unknown
                    } else {
                        decision = .mixed
                    }
                    return LibraryInspectorTagPresentation(
                        id: tag.id,
                        displayName: tag.displayName,
                        decision: decision
                    )
                }
            }
            return .refreshed
        } catch {
            guard inspectorRequestID == requestID, selectedAssetIDs == selectionSnapshot else { return .superseded }
            inspectorDetail = nil
            inspectorTags = []
            assetPendingSuggestions = []
            return .failed
        }
    }

    private func restoreCommittedNewTagPresentation(
        _ result: TagCreateAndApplyResult,
        assetIDs: [UUID]
    ) {
        let committedAssetIDs = Set(assetIDs)
        guard !selectedAssetIDs.isEmpty,
              selectedAssetIDs.isSubset(of: committedAssetIDs)
        else {
            return
        }
        inspectorTags.append(
            LibraryInspectorTagPresentation(
                id: result.tagID,
                displayName: result.displayName,
                decision: .accepted
            )
        )
        inspectorTags.sort {
            $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }
    }

    private static func offMain<T: Sendable>(
        priority: TaskPriority = .userInitiated,
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await CatalogBlockingExecutor.shared.run(
            priority: priority,
            operation
        )
    }

    /// Cancellation is observed before and after the synchronous operation. A
    /// running legacy operation cannot be interrupted safely midway through.
    private static func cancellableOffMain<T: Sendable>(
        priority: TaskPriority = .utility,
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let result = try await offMain(priority: priority, operation)
        try Task.checkCancellation()
        return result
    }

    private func resetCloudPreviewIfSelectionChanged() {
        guard cloudPreviewState.assetID != nil,
              cloudPreviewState.assetID != primarySelectedAssetID
        else {
            return
        }
        cancelCloudPreviewTask(resetToAvailable: false)
        cloudPreviewState = .hidden
    }

    private func resetLocalModelSuggestionsForSelection() {
        localModelSuggestionRequestID = nil
        if localModelSuggestionTrack != .standard { localModelSuggestionTrack = .standard }
        let newState: LocalModelSuggestionPresentationState
        if standardModelSuggestions != nil, let assetID = primarySelectedAssetID {
            newState = .ready(assetID: assetID)
        } else {
            newState = .hidden
        }
        if localModelSuggestionState != newState { localModelSuggestionState = newState }
    }

    private func cancelCloudPreviewTask(resetToAvailable: Bool) {
        let assetID = cloudPreviewState.assetID
        cloudPreviewRequestID = nil
        cloudPreviewTask?.cancel()
        cloudPreviewTask = nil
        if resetToAvailable, let assetID {
            cloudPreviewState = .available(assetID: assetID)
        }
    }
}

extension LibraryWorkspaceModel: RemoteWorkspaceNoticePort, RemoteWorkspaceNoticeRecording {
    func recordSourceDeletionBlocked(
        sourceID: UUID,
        displayName: String,
        blockers: LibrarySourceDeletionBlockers
    ) async {
        notice = .sourceDeletionBlockedByRecycle(
            sourceID: sourceID,
            displayName: displayName,
            blockers: blockers
        )
    }

    func currentWorkspaceNotice() async -> WorkspaceNoticeProjection? {
        guard let notice else { return nil }
        return WorkspaceNoticeProjection(
            id: String(noticeRevision),
            severity: Self.remoteNoticeSeverity(notice),
            message: LibraryWorkspaceView.noticeText(notice),
            actions: remoteNoticeActions(notice)
        )
    }

    func dismissWorkspaceNotice(noticeID: String) async -> Bool {
        guard notice != nil, noticeID == String(noticeRevision) else { return false }
        dismissNotice()
        return true
    }

    func performWorkspaceNoticeAction(noticeID: String, actionID: String) async -> Bool {
        guard let notice, noticeID == String(noticeRevision) else { return false }
        switch notice {
        case .tagBatchMutationApplied:
            guard actionID == "undoTagMutation", canUndoTagMutation else { return false }
            await undoLastTagMutation()
            return true
        case .sourceDeletionBlockedByRecycle:
            guard actionID == "openRecycleBin" else { return false }
            // Web owns its own navigation state. Validating the notice revision here prevents
            // a stale browser action from opening the wrong source after Mac state changes.
            return true
        default:
            return false
        }
    }

    private func remoteNoticeActions(
        _ notice: LibraryWorkspaceNotice
    ) -> [WorkspaceNoticeActionProjection] {
        switch notice {
        case .tagBatchMutationApplied where canUndoTagMutation:
            [WorkspaceNoticeActionProjection(
                id: "undoTagMutation",
                kind: .undoTagMutation,
                title: "撤销",
                sourceID: nil
            )]
        case let .sourceDeletionBlockedByRecycle(sourceID, _, _):
            [WorkspaceNoticeActionProjection(
                id: "openRecycleBin",
                kind: .openRecycleBin,
                title: "前往回收站",
                sourceID: sourceID
            )]
        default:
            []
        }
    }

    private static func remoteNoticeSeverity(
        _ notice: LibraryWorkspaceNotice
    ) -> WorkspaceNoticeSeverity {
        switch notice {
        case .selectionHiddenByFilter:
            .information
        case .presetTagsInstalled, .presetTagsAlreadyAvailable,
             .portableExportCompleted, .previewCacheCleared,
             .photosOriginalStorageCleared,
             .sourceThumbnailPrewarmCompleted,
             .sourceThumbnailPrewarmCancelled,
             .sourceOriginalAspectThumbnailPrewarmCompleted,
             .sourceOriginalAspectThumbnailPrewarmCancelled,
             .allSourceThumbnailPrewarmCompleted,
             .allSourceOriginalAspectThumbnailPrewarmCompleted,
             .allSourcesRefreshQueued,
             .sourceAccessAuthorizationBatchCompleted,
             .sourceMutationAuthorizationBatchCompleted,
             .appStorageLocationRequiresRestart,
             .personalModelRebuildCompleted, .personalAdamWRebuildCompleted,
             .selectedAssetEmbeddingCached,
             .selectedAssetEmbeddingBatchCompleted,
             .personalSampleSuggestionsCompleted,
             .featureKnnSuggestionsCompleted,
             .personalTagLibrarySuggestionsCompleted,
             .personalAdamWTagLibrarySuggestionsCompleted,
             .suggestionThresholdPruned,
             .tagBatchMutationApplied, .photosAlreadyConnected,
             .photosSyncQueued, .photosFullRepairQueued,
             .assetAbsolutePathsCopied,
             .sourceDisabled, .sourceDeleted:
            .success
        default:
            .warning
        }
    }
}

extension LibraryWorkspaceModel {
    var isReviewMode: Bool { reviewMode != nil }

    var contextualTagFeedScopeTitle: String {
        let excludedSuffix = excludedContextualTagFeedTagIDs.isEmpty
            ? ""
            : " · 反选 \(excludedContextualTagFeedTagIDs.count)"
        return switch contextualTagFeedTagScope {
        case .recommended:
            "范围：智能推荐\(excludedSuffix)"
        case let .selected(tagIDs):
            "范围：\(tagIDs.count) 个标签\(excludedSuffix)"
        }
    }

    func isInContextualTagFeedScope(_ tagID: UUID) -> Bool {
        guard case let .selected(tagIDs) = contextualTagFeedTagScope else { return false }
        return tagIDs.contains(tagID)
    }

    func isExcludedFromContextualTagFeed(_ tagID: UUID) -> Bool {
        excludedContextualTagFeedTagIDs.contains(tagID)
    }

    func useRecommendedContextualTagFeedScope() async {
        guard contextualTagFeedTagScope != .recommended else { return }
        contextualTagFeedTagScope = .recommended
        contextualTagFeedScopePreferences.save(.recommended)
        await refreshContextualTagFeed(generateRecentAnchors: true)
    }

    func toggleContextualTagFeedScopeTag(_ tagID: UUID) async {
        if excludedContextualTagFeedTagIDs.remove(tagID) != nil {
            contextualTagFeedScopePreferences.saveExcludedTagIDs(
                excludedContextualTagFeedTagIDs
            )
        }
        let nextScope: ContextualTagFeedTagScope
        switch contextualTagFeedTagScope {
        case .recommended:
            nextScope = .selected([tagID])
        case let .selected(currentTagIDs):
            var tagIDs = currentTagIDs
            if tagIDs.contains(tagID) {
                tagIDs.remove(tagID)
            } else {
                tagIDs.insert(tagID)
            }
            nextScope = tagIDs.isEmpty ? .recommended : .selected(tagIDs)
        }
        contextualTagFeedTagScope = nextScope
        contextualTagFeedScopePreferences.save(nextScope)
        await refreshContextualTagFeed(generateRecentAnchors: true)
    }

    func toggleExcludedContextualTagFeedTag(_ tagID: UUID) async {
        var nextScope = contextualTagFeedTagScope
        if excludedContextualTagFeedTagIDs.contains(tagID) {
            excludedContextualTagFeedTagIDs.remove(tagID)
        } else {
            excludedContextualTagFeedTagIDs.insert(tagID)
            if case var .selected(tagIDs) = nextScope, tagIDs.remove(tagID) != nil {
                nextScope = tagIDs.isEmpty ? .recommended : .selected(tagIDs)
            }
        }
        contextualTagFeedTagScope = nextScope
        contextualTagFeedScopePreferences.save(nextScope)
        contextualTagFeedScopePreferences.saveExcludedTagIDs(
            excludedContextualTagFeedTagIDs
        )
        await refreshContextualTagFeed(generateRecentAnchors: false)
    }

    func clearExcludedContextualTagFeedTags() async {
        guard !excludedContextualTagFeedTagIDs.isEmpty else { return }
        excludedContextualTagFeedTagIDs = []
        contextualTagFeedScopePreferences.saveExcludedTagIDs([])
        await refreshContextualTagFeed(generateRecentAnchors: false)
    }

    func refreshContextualTagFeed(generateRecentAnchors: Bool = true) async {
        guard !isLoadingContextualTagFeed else { return }
        let activeTagIDs = Set(tags.filter { $0.state == .active }.map(\.id))
        let normalizedExcludedTagIDs = excludedContextualTagFeedTagIDs
            .intersection(activeTagIDs)
        if normalizedExcludedTagIDs != excludedContextualTagFeedTagIDs {
            excludedContextualTagFeedTagIDs = normalizedExcludedTagIDs
            contextualTagFeedScopePreferences.saveExcludedTagIDs(
                normalizedExcludedTagIDs
            )
        }
        let normalizedScope = contextualTagFeedTagScope
            .normalized(activeTagIDs: activeTagIDs)
            .excluding(normalizedExcludedTagIDs)
        if normalizedScope != contextualTagFeedTagScope {
            contextualTagFeedTagScope = normalizedScope
            contextualTagFeedScopePreferences.save(normalizedScope)
        }
        let scopedTagIDs: Set<UUID>? = switch normalizedScope {
        case .recommended:
            normalizedExcludedTagIDs.isEmpty
                ? nil
                : activeTagIDs.subtracting(normalizedExcludedTagIDs)
        case let .selected(tagIDs):
            tagIDs.subtracting(normalizedExcludedTagIDs)
        }
        isLoadingContextualTagFeed = true
        if generateRecentAnchors {
            contextualTagFeedStatusMessage = nil
        }
        defer { isLoadingContextualTagFeed = false }
        let feed = contextualTagFeed
        let timestampMs = clock.nowMs
        do {
            let snapshot = try await Self.offMain(priority: .utility) {
                if generateRecentAnchors {
                    _ = try feed.refreshRecentAcceptedAnchors(
                        limit: 200,
                        tagIDs: scopedTagIDs,
                        timestampMs: timestampMs
                    )
                }
                return (
                    count: try feed.pendingCount(tagIDs: scopedTagIDs),
                    group: try feed.fetchPendingGroups(
                        limit: 1,
                        tagIDs: scopedTagIDs
                    ).first
                )
            }
            contextualTagFeedPendingCount = snapshot.count
            let priorGroupID = currentContextualTagFeed?.id
            let priorRevision = currentContextualTagFeed?.revision
            currentContextualTagFeed = snapshot.group
            if let group = snapshot.group {
                let orderedMemberIDs = group.members.map(\.assetID)
                let orderedCandidateIDs = group.members.compactMap {
                    $0.role == .candidate ? $0.assetID : nil
                }
                if priorGroupID != group.id || priorRevision != group.revision {
                    selectedContextualTagFeedAssetIDs = Set(orderedCandidateIDs)
                    contextualTagFeedSelectionAnchorID = orderedCandidateIDs.first
                } else {
                    selectedContextualTagFeedAssetIDs = ContextualTagFeedSelectionLogic
                        .normalizedMemberSelection(
                            selectedContextualTagFeedAssetIDs,
                            orderedMemberIDs: orderedMemberIDs
                        )
                    if contextualTagFeedSelectionAnchorID.map(
                        orderedMemberIDs.contains
                    ) != true {
                        contextualTagFeedSelectionAnchorID = orderedMemberIDs.first(where: {
                            selectedContextualTagFeedAssetIDs.contains($0)
                        })
                    }
                }
            } else {
                selectedContextualTagFeedAssetIDs = []
                contextualTagFeedSelectionAnchorID = nil
            }
            await refreshContextualTagFeedInspector()
        } catch {
            contextualTagFeedStatusMessage = "智能推流暂时无法刷新，请稍后重试。"
        }
    }

    var contextualTagFeedMemberAssetIDs: [UUID] {
        currentContextualTagFeed?.members.map(\.assetID) ?? []
    }

    var contextualTagFeedCandidateAssetIDs: [UUID] {
        currentContextualTagFeed?.members.compactMap {
            $0.role == .candidate ? $0.assetID : nil
        } ?? []
    }

    var selectedContextualTagFeedCandidateAssetIDs: Set<UUID> {
        ContextualTagFeedSelectionLogic.candidateDecisionSelection(
            selectedContextualTagFeedAssetIDs,
            orderedCandidateIDs: contextualTagFeedCandidateAssetIDs
        )
    }

    var isContextualTagFeedAnchorSelected: Bool {
        guard let anchorAssetID = currentContextualTagFeed?.anchorAssetID else { return false }
        return selectedContextualTagFeedAssetIDs.contains(anchorAssetID)
    }

    var isCurrentContextualTagFeedAnchorValid: Bool {
        contextualTagFeedAnchorTargetDecision == .accepted
    }

    var areAllContextualTagFeedCandidatesSelected: Bool {
        let candidateIDs = contextualTagFeedCandidateAssetIDs
        return !candidateIDs.isEmpty
            && selectedContextualTagFeedCandidateAssetIDs == Set(candidateIDs)
    }

    func selectContextualTagFeedCandidate(
        _ assetID: UUID,
        additive: Bool,
        extendRange: Bool = false
    ) {
        let result = ContextualTagFeedSelectionLogic.selectionAfterClick(
            currentSelection: selectedContextualTagFeedAssetIDs,
            anchorID: contextualTagFeedSelectionAnchorID,
            orderedMemberIDs: contextualTagFeedMemberAssetIDs,
            clickedID: assetID,
            additive: additive,
            extendRange: extendRange
        )
        selectedContextualTagFeedAssetIDs = result.selectedAssetIDs
        contextualTagFeedSelectionAnchorID = result.anchorAssetID
        scheduleContextualTagFeedInspectorRefresh()
    }

    func selectContextualTagFeedCandidates(_ assetIDs: Set<UUID>) {
        let memberIDs = contextualTagFeedMemberAssetIDs
        selectedContextualTagFeedAssetIDs = ContextualTagFeedSelectionLogic
            .normalizedMemberSelection(assetIDs, orderedMemberIDs: memberIDs)
        contextualTagFeedSelectionAnchorID = memberIDs.first(where: {
            selectedContextualTagFeedAssetIDs.contains($0)
        })
        scheduleContextualTagFeedInspectorRefresh()
    }

    func selectAllContextualTagFeedCandidates() {
        let candidateIDs = contextualTagFeedCandidateAssetIDs
        selectedContextualTagFeedAssetIDs = Set(candidateIDs)
        contextualTagFeedSelectionAnchorID = candidateIDs.first
        scheduleContextualTagFeedInspectorRefresh()
    }

    func clearContextualTagFeedSelection() {
        selectedContextualTagFeedAssetIDs = []
        contextualTagFeedSelectionAnchorID = nil
        scheduleContextualTagFeedInspectorRefresh()
    }

    private func scheduleContextualTagFeedInspectorRefresh() {
        Task { await refreshContextualTagFeedInspector() }
    }

    @discardableResult
    func refreshContextualTagFeedInspector() async -> Bool {
        let requestID = UUID()
        contextualTagFeedInspectorRequestID = requestID
        guard let group = currentContextualTagFeed else {
            contextualTagFeedInspectorTags = []
            contextualTagFeedAnchorTargetDecision = .unknown
            return true
        }
        let memberIDs = Set(group.members.map(\.assetID))
        let selectedIDs = selectedContextualTagFeedAssetIDs.intersection(memberIDs)
        let availableTags = tags.filter { $0.state == .active }
        let service = service
        do {
            let result = try await Self.offMain(priority: .high) {
                let selectedAggregates = selectedIDs.isEmpty
                    ? []
                    : try service.selectionAggregate(
                        tagIDs: availableTags.map(\.id),
                        assetIDs: Array(selectedIDs)
                    )
                let anchorAggregate = try service.selectionAggregate(
                    tagIDs: [group.tagID],
                    assetIDs: [group.anchorAssetID]
                ).first
                return (selectedAggregates, anchorAggregate)
            }
            guard contextualTagFeedInspectorRequestID == requestID,
                  currentContextualTagFeed?.id == group.id,
                  currentContextualTagFeed?.revision == group.revision,
                  selectedContextualTagFeedAssetIDs.intersection(memberIDs) == selectedIDs
            else { return false }

            if selectedIDs.isEmpty {
                contextualTagFeedInspectorTags = []
            } else {
                let aggregateByTagID = Dictionary(
                    uniqueKeysWithValues: result.0.map { ($0.tagID, $0) }
                )
                contextualTagFeedInspectorTags = availableTags.compactMap { tag in
                    guard let aggregate = aggregateByTagID[tag.id] else { return nil }
                    let decision: LibraryInspectorTagDecisionState
                    if aggregate.acceptedCount == selectedIDs.count {
                        decision = .accepted
                    } else if aggregate.rejectedCount == selectedIDs.count {
                        decision = .rejected
                    } else if aggregate.unknownCount == selectedIDs.count {
                        decision = .unknown
                    } else {
                        decision = .mixed
                    }
                    return LibraryInspectorTagPresentation(
                        id: tag.id,
                        displayName: tag.displayName,
                        decision: decision
                    )
                }
            }
            if let anchorAggregate = result.1 {
                contextualTagFeedAnchorTargetDecision = anchorAggregate.acceptedCount == 1
                    ? .accepted
                    : anchorAggregate.rejectedCount == 1 ? .rejected : .unknown
            } else {
                contextualTagFeedAnchorTargetDecision = .unknown
            }
            return true
        } catch {
            guard contextualTagFeedInspectorRequestID == requestID else { return false }
            contextualTagFeedInspectorTags = []
            contextualTagFeedAnchorTargetDecision = .unknown
            return false
        }
    }

    func requestContextualTagFeedTagDecision(
        tagID: UUID,
        action: LibraryTagDecisionAction
    ) async {
        guard let group = currentContextualTagFeed else { return }
        let memberIDs = Set(group.members.map(\.assetID))
        let assetIDs = Array(selectedContextualTagFeedAssetIDs.intersection(memberIDs))
        guard !assetIDs.isEmpty else { return }
        let service = service
        do {
            let snapshot = try await Self.offMain {
                try service.mutateTag(tagID: tagID, assetIDs: assetIDs, action: action)
            }
            lastTagMutation = LibraryTagUndoRecord(
                snapshot: snapshot,
                appliedDecision: action.decision
            )
            applyGridDecision(snapshot: snapshot, newDecision: action.decision)
            let displayName = tagDisplayName(for: tagID)
            contextualTagFeedStatusMessage = switch action {
            case .accept:
                "已为选中的 \(assetIDs.count) 项媒体打上“\(displayName)”标签。"
            case .reject:
                "已把选中的 \(assetIDs.count) 张照片标为不属于“\(displayName)”。"
            case .clear:
                "已取消选中的 \(assetIDs.count) 张照片对“\(displayName)”的标签决定。"
            }
            await enqueueAutomaticPersonalModelRebuildIfReady()
            await refreshContextualTagFeedInspector()
            await refreshReviewState(reloadActiveQueue: false)
        } catch {
            contextualTagFeedStatusMessage = "照片标签没有修改，请重试。"
        }
    }

    func createAndAcceptContextualTagFeedTag(named rawName: String) async {
        guard case let .success(name) = TagNameNormalizer.validateAndNormalize(rawName),
              let group = currentContextualTagFeed
        else { return }
        let memberIDs = Set(group.members.map(\.assetID))
        let assetIDs = Array(selectedContextualTagFeedAssetIDs.intersection(memberIDs))
        guard !assetIDs.isEmpty else { return }
        let service = service
        do {
            let result = try await Self.offMain {
                try service.createTagAndAccept(rawName: name.displayName, assetIDs: assetIDs)
            }
            let snapshot = result.restoreSnapshot()
            lastTagMutation = LibraryTagUndoRecord(snapshot: snapshot, appliedDecision: .accepted)
            applyGridDecision(snapshot: snapshot, newDecision: .accepted)
            tags.append(TagListItem(
                id: result.tagID,
                displayName: result.displayName,
                state: .active,
                groupID: TagGroupSeed.classify(displayName: result.displayName).id
            ))
            tags.sort { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
            contextualTagFeedStatusMessage =
                "已创建“\(result.displayName)”并应用到选中的 \(assetIDs.count) 张照片。"
            await enqueueAutomaticPersonalModelRebuildIfReady()
            await refreshContextualTagFeedInspector()
            await refreshReviewState(reloadActiveQueue: false)
        } catch {
            contextualTagFeedStatusMessage = "新标签没有创建，请检查名称后重试。"
        }
    }

    func resolveCurrentContextualTagFeed(decision: PersistableTagDecision) async {
        guard let group = currentContextualTagFeed,
              isCurrentContextualTagFeedAnchorValid,
              let plan = ContextualTagFeedResolutionPlan.make(
                  orderedCandidateAssetIDs: contextualTagFeedCandidateAssetIDs,
                  selectedAssetIDs: Array(selectedContextualTagFeedCandidateAssetIDs),
                  selectedDecision: decision
              )
        else { return }
        let feed = contextualTagFeed
        let timestampMs = clock.nowMs
        do {
            let snapshot = try await Self.offMain {
                try feed.resolve(
                    feedID: group.id,
                    revision: group.revision,
                    selectedAssetIDs: plan.selectedAssetIDs,
                    decision: decision,
                    timestampMs: timestampMs
                )
            }
            lastContextualTagFeedMutation = ContextualTagFeedMutationUndoRecord(
                resolution: ContextualTagFeedResolutionUndo(
                    feedID: group.id,
                    resolvedRevision: group.revision + 1,
                    resolvedAtMs: timestampMs,
                    selectedAssetIDs: plan.selectedAssetIDs,
                    selectedDecision: decision,
                    snapshot: snapshot
                ),
                tagDisplayName: group.tagDisplayName,
                affectedCount: plan.affectedCount
            )
            contextualTagFeedStatusMessage =
                "已处理本组：\(plan.acceptedAssetIDs.count) 项属于“\(group.tagDisplayName)”，"
                    + "\(plan.rejectedAssetIDs.count) 项不属于。"
            await enqueueAutomaticPersonalModelRebuildIfReady()
            await refreshContextualTagFeed(generateRecentAnchors: false)
            await refreshReviewState(reloadActiveQueue: false)
        } catch ContextualTagFeedError.feedChanged {
            contextualTagFeedStatusMessage = "这组媒体已经变化，已为你刷新。"
            await refreshContextualTagFeed(generateRecentAnchors: true)
        } catch {
            contextualTagFeedStatusMessage = "标签没有提交，请重试。"
        }
    }

    func undoLastContextualTagFeedMutation() async {
        guard let undo = lastContextualTagFeedMutation else { return }
        let feed = contextualTagFeed
        let timestampMs = clock.nowMs
        do {
            try await Self.offMain {
                try feed.undoResolution(undo.resolution, timestampMs: timestampMs)
            }
            lastContextualTagFeedMutation = nil
            contextualTagFeedStatusMessage =
                "已撤销：恢复 \(undo.affectedCount) 项媒体对“\(undo.tagDisplayName)”的原标签状态。"
            await enqueueAutomaticPersonalModelRebuildIfReady()
            await refreshContextualTagFeed(generateRecentAnchors: false)
            await refreshReviewState(reloadActiveQueue: false)
        } catch ContextualTagFeedError.feedChanged {
            lastContextualTagFeedMutation = nil
            contextualTagFeedStatusMessage = "无法撤销：相关媒体或推流组已经发生变化。"
        } catch {
            contextualTagFeedStatusMessage = "撤销没有完成，请重试。"
        }
    }

    func dismissCurrentContextualTagFeed() async {
        guard let group = currentContextualTagFeed else { return }
        let feed = contextualTagFeed
        let timestampMs = clock.nowMs
        do {
            try await Self.offMain {
                try feed.dismiss(
                    feedID: group.id,
                    revision: group.revision,
                    timestampMs: timestampMs
                )
            }
            contextualTagFeedStatusMessage = "已忽略这组；没有把任何媒体写成负样本。"
            await refreshContextualTagFeed(generateRecentAnchors: false)
        } catch ContextualTagFeedError.feedChanged {
            contextualTagFeedStatusMessage = "这组媒体已经变化，已为你刷新。"
            await refreshContextualTagFeed(generateRecentAnchors: false)
        } catch {
            contextualTagFeedStatusMessage = "没有忽略这组，请重试。"
        }
    }

    private func generateContextualTagFeeds(tagID: UUID, anchorAssetIDs: [UUID]) async {
        guard !excludedContextualTagFeedTagIDs.contains(tagID),
              contextualTagFeedTagScope.tagIDs?.contains(tagID) ?? true
        else { return }
        let feed = contextualTagFeed
        let timestampMs = clock.nowMs
        _ = try? await Self.offMain(priority: .utility) {
            for assetID in anchorAssetIDs.prefix(200) {
                _ = try feed.generate(
                    tagID: tagID,
                    anchorAssetID: assetID,
                    timestampMs: timestampMs
                )
            }
        }
        await refreshContextualTagFeed(generateRecentAnchors: false)
    }

    var canUndoReviewMutation: Bool { lastReviewMutation != nil }

    var personalLibrarySuggestionJobActivity: JobActivityItem? {
        guard let personalLibrarySuggestionJobID else { return nil }
        return jobActivityItems.first { $0.id == personalLibrarySuggestionJobID }
    }

    var standardLibrarySuggestionJobActivity: JobActivityItem? {
        guard let standardLibrarySuggestionJobID else { return nil }
        return jobActivityItems.first { $0.id == standardLibrarySuggestionJobID }
    }

    func applyStandardLibrarySuggestionAction(_ action: JobActivityAction) async {
        guard let activity = standardLibrarySuggestionJobActivity,
              activity.availableActions.contains(action)
        else {
            return
        }
        await applyJobActivityAction(action, to: activity.id)
    }

    func applyPersonalLibrarySuggestionAction(_ action: JobActivityAction) async {
        guard let activity = personalLibrarySuggestionJobActivity,
              activity.availableActions.contains(action)
        else {
            return
        }
        await applyJobActivityAction(action, to: activity.id)
    }

    func refreshReviewState(
        reloadActiveQueue: Bool = true,
        deferQueueReloadWhileLoading: Bool = false
    ) async {
        let reviewPort = review
        let sourceFilter = resolvedReviewSourceFilter
        let mediaKind = selectedMediaKind
        do {
            let snapshot = try await Self.offMain {
                try reviewPort.reviewStateSnapshot(
                    mediaKind: mediaKind,
                    sourceIDs: sourceFilter
                )
            }
            if reviewOverviewError != nil { reviewOverviewError = nil }
            if pendingSuggestionTotal != snapshot.totalPendingSuggestionCount {
                pendingSuggestionTotal = snapshot.totalPendingSuggestionCount
            }
            if suggestionOverviews != snapshot.tagOverviews {
                suggestionOverviews = snapshot.tagOverviews
            }
            let personalJob = snapshot.personalLibrarySuggestionJob
            if personalLibrarySuggestionJobID != personalJob?.id {
                personalLibrarySuggestionJobID = personalJob?.id
            }
            // The immediate sample run owns its presentation until a persistent job takes over.
            if !isGeneratingAppPersonalSampleSuggestions,
               !hasAppPersonalSampleSuggestionResult || personalJob?.state.isTerminal == false
            {
                hasAppPersonalSampleSuggestionResult = false
                let presentation = personalJob.map { Self.personalLibraryPresentation(for: $0) } ?? .idle
                if personalLibrarySuggestionState != presentation {
                    personalLibrarySuggestionState = presentation
                }
            }
            let standardJob = snapshot.standardLibrarySuggestionJob
            if let standardJob {
                if standardLibrarySuggestionJobID != standardJob.id {
                    standardLibrarySuggestionJobID = standardJob.id
                }
                let presentation = Self.standardLibraryPresentation(for: standardJob)
                if standardLibrarySuggestionState != presentation {
                    standardLibrarySuggestionState = presentation
                }
            } else {
                if standardLibrarySuggestionJobID != nil {
                    standardLibrarySuggestionJobID = nil
                }
                if standardLibrarySuggestionState != .idle {
                    standardLibrarySuggestionState = .idle
                }
            }
            if reviewMode == .overview {
                let service = service
                if let activity = try? await Self.offMain({
                    try service.fetchJobActivity()
                }), jobActivityItems != activity {
                    jobActivityItems = activity
                }
            }
            if reloadActiveQueue,
               case let .tagQueue(tagID, _) = reviewMode
            {
                if deferQueueReloadWhileLoading, isLoadingReviewQueue {
                    needsReviewQueueRefreshAfterRead = true
                } else {
                    await loadReviewQueueFirstPage(tagID: tagID)
                }
            }
            if let assetID = primarySelectedAssetID, reviewMode == nil {
                let pending = try await Self.offMain {
                    try reviewPort.pendingSuggestionsForAsset(assetID: assetID)
                }
                if assetPendingSuggestions != pending {
                    assetPendingSuggestions = pending
                }
            } else if !assetPendingSuggestions.isEmpty {
                assetPendingSuggestions = []
            }
        } catch {
            reviewOverviewError = "审核概览刷新失败，保留上次结果。"
        }
    }

    private static func personalLibraryPresentation(
        for job: PersonalLibrarySuggestionJobProjection
    ) -> PersonalLibrarySuggestionPresentationState {
        let counts = (
            checked: job.checkedCount,
            suggested: job.suggestedCount,
            skipped: job.skippedCount
        )
        switch job.state {
        case .pending:
            return .waiting(
                checked: counts.checked,
                suggested: counts.suggested,
                skipped: counts.skipped
            )
        case .running:
            return .running(
                checked: counts.checked,
                suggested: counts.suggested,
                skipped: counts.skipped
            )
        case .paused:
            return .paused(
                checked: counts.checked,
                suggested: counts.suggested,
                skipped: counts.skipped
            )
        case .retryableFailed:
            return .retryableFailure(
                checked: counts.checked,
                suggested: counts.suggested,
                skipped: counts.skipped
            )
        case .completed:
            return .completed(
                checked: counts.checked,
                suggested: counts.suggested,
                skipped: counts.skipped
            )
        case .cancelled:
            return .cancelled(
                checked: counts.checked,
                suggested: counts.suggested,
                skipped: counts.skipped
            )
        case .terminalFailed:
            return job.lastErrorCode == .personalLibraryBundleUnavailable
                ? .personalUnavailable
                : .failed
        }
    }

    private static func standardLibraryPresentation(
        for job: StandardLibrarySuggestionJobProjection
    ) -> StandardLibrarySuggestionPresentationState {
        let counts = (
            checked: job.checkedCount,
            suggested: job.suggestedCount,
            skipped: job.skippedCount
        )
        switch job.state {
        case .pending:
            return .waiting(
                checked: counts.checked,
                suggested: counts.suggested,
                skipped: counts.skipped
            )
        case .running:
            return .running(
                checked: counts.checked,
                suggested: counts.suggested,
                skipped: counts.skipped
            )
        case .paused:
            return .paused(
                checked: counts.checked,
                suggested: counts.suggested,
                skipped: counts.skipped
            )
        case .retryableFailed:
            return .retryableFailure(
                checked: counts.checked,
                suggested: counts.suggested,
                skipped: counts.skipped
            )
        case .completed:
            return .completed(
                checked: counts.checked,
                suggested: counts.suggested,
                skipped: counts.skipped
            )
        case .cancelled:
            return .cancelled(
                checked: counts.checked,
                suggested: counts.suggested,
                skipped: counts.skipped
            )
        case .terminalFailed:
            return .failed
        }
    }

    /// Applies review/gallery presentation synchronously so sidebar navigation
    /// never renders the photo grid for one frame before async work completes.
    func applyImmediateBrowsingPresentation(for destination: LibraryBrowsingDestination) {
        setLibrarySlimmingWorkspaceActive(destination == .librarySlimming)
        switch destination {
        case .galleryOverview, .worldMap:
            isBrowsingFavorites = false
            clearReviewModeState()
            worldMapGalleryScope = nil
            items = []
            nextCursor = nil
            selectedAssetIDs = []
            isSinglePhotoPresented = false
            inspectorDetail = nil
            inspectorTags = []
        case .reviewSuggestions:
            isBrowsingFavorites = false
            selectedMediaKind = .image
            worldMapGalleryScope = nil
            applyReviewOverviewPresentation()
        case .contextualTagFeed, .trainingWorkspace, .librarySlimming:
            isBrowsingFavorites = false
            selectedMediaKind = .image
            worldMapGalleryScope = nil
            clearReviewModeState()
            isSinglePhotoPresented = false
        case .all, .favorites, .untagged, .source, .folder, .worldMapGallery:
            clearReviewModeState()
            applyGalleryBrowsingFilters(for: destination)
            // Drop stale gallery rows so the previous filter cannot paint under
            // the newly selected sidebar destination before loadFirstPage.
            items = []
            nextCursor = nil
            selectedAssetIDs = []
            isSinglePhotoPresented = false
            inspectorDetail = nil
            inspectorTags = []
            phase = .loading
        }
    }

    func enterReviewOverview() async {
        applyReviewOverviewPresentation()
        await refreshReviewState()
    }

    private func applyReviewOverviewPresentation() {
        reviewPageRequestID = UUID()
        reviewMode = .overview
        selectedAssetIDs = []
        selectedReviewItemID = nil
        isSinglePhotoPresented = false
    }

    private func applyGalleryBrowsingFilters(for destination: LibraryBrowsingDestination) {
        switch destination {
        case .galleryOverview, .worldMap:
            break
        case let .worldMapGallery(scope):
            isBrowsingFavorites = false
            searchDebounceTask?.cancel()
            searchDebounceTask = nil
            selectedMediaKind = scope.selectionQuery.effectiveMediaScope == .videos ? .video : .image
            selectedSourceID = nil
            selectedFolderScope = nil
            selectedTagFilterDecisions = [:]
            selectedTagFilterIDs = []
            excludedTagFilterIDs = []
            tagPresence = .any
            selectedAvailabilities = []
            selectedMediaTypes = []
            videoDurationFilter = .any
            videoOrientationFilter = .any
            searchText = ""
            worldMapGalleryScope = scope
        case .all:
            isBrowsingFavorites = false
            worldMapGalleryScope = nil
            selectedSourceID = nil
            selectedFolderScope = nil
            tagPresence = .any
        case .favorites:
            isBrowsingFavorites = true
            worldMapGalleryScope = nil
            selectedSourceID = nil
            selectedFolderScope = nil
            tagPresence = .any
            selectedTagFilterDecisions = [:]
            selectedTagFilterIDs = []
            excludedTagFilterIDs = []
        case .untagged:
            isBrowsingFavorites = false
            worldMapGalleryScope = nil
            selectedSourceID = nil
            selectedFolderScope = nil
            tagPresence = .untagged
            selectedTagFilterDecisions = [:]
            selectedTagFilterIDs = []
            excludedTagFilterIDs = []
        case let .source(sourceID):
            isBrowsingFavorites = false
            worldMapGalleryScope = nil
            selectedSourceID = sourceID
            selectedFolderScope = nil
            tagPresence = .any
        case let .folder(scope):
            isBrowsingFavorites = false
            worldMapGalleryScope = nil
            selectedSourceID = scope.sourceID
            selectedFolderScope = scope
            tagPresence = .any
        case .reviewSuggestions, .contextualTagFeed, .trainingWorkspace, .librarySlimming:
            isBrowsingFavorites = false
            worldMapGalleryScope = nil
            break
        }
    }

    func fetchGalleryOverview() async throws -> GalleryOverviewSnapshot {
        let service = service
        return try await Self.offMain(priority: .utility) {
            try service.fetchGalleryOverview()
        }
    }

    func cachedWorldMapSnapshot(
        query: WorldMapCatalogQuery
    ) -> WorldMapCatalogSnapshot? {
        service.cachedWorldMapSnapshot(query: query)
    }

    func fetchWorldMapSnapshot(
        query: WorldMapCatalogQuery
    ) async throws -> WorldMapCatalogSnapshot {
        try await service.loadWorldMapSnapshot(query: query)
    }

    func fetchWorldMapSelection(
        query: WorldMapCatalogSelectionQuery
    ) async throws -> WorldMapCatalogSelection {
        let service = service
        return try await Self.offMain(priority: .utility) {
            try service.fetchWorldMapSelection(query: query)
        }
    }

    func fetchWorldMapLocationBackfillSnapshots() async throws
        -> [WorldMapLocationBackfillSnapshot]
    {
        let service = service
        return try await Self.offMain(priority: .utility) {
            try service.fetchWorldMapLocationBackfillSnapshots(mediaScope: .all)
        }
    }

    func startWorldMapLocationBackfill(sourceID: UUID) async throws {
        let service = service
        try await Self.offMain(priority: .utility) {
            try service.startWorldMapLocationBackfill(sourceID: sourceID, mediaScope: .all)
        }
        startCatalogReconcileRunnerIfNeeded(sourceIDs: [sourceID])
    }

    func cancelWorldMapLocationBackfill(sourceID: UUID) async throws {
        let service = service
        try await Self.offMain(priority: .utility) {
            try service.cancelWorldMapLocationBackfill(sourceID: sourceID)
        }
    }

    func fetchWorldMapPlaceTagResolutions() async throws -> [WorldMapPlaceTagResolution] {
        let service = service
        return try await Self.offMain(priority: .utility) {
            try service.fetchWorldMapPlaceTagResolutions()
        }
    }

    func resolveWorldMapPlaceTag(tagID: UUID) async throws -> WorldMapPlaceTagResolution {
        try await service.resolveWorldMapPlaceTag(tagID: tagID)
    }

    func searchWorldMapPlaceTag(
        tagID: UUID,
        query: String
    ) async throws -> WorldMapPlaceTagResolution {
        try await service.searchWorldMapPlaceTag(tagID: tagID, query: query)
    }

    func confirmWorldMapPlaceCandidate(
        tagID: UUID,
        placeID: String
    ) async throws -> WorldMapPlaceTagResolution {
        let service = service
        return try await Self.offMain(priority: .utility) {
            try service.confirmWorldMapPlaceCandidate(tagID: tagID, placeID: placeID)
        }
    }

    func ignoreWorldMapPlaceTag(tagID: UUID) async throws -> WorldMapPlaceTagResolution {
        let service = service
        return try await Self.offMain(priority: .utility) {
            try service.ignoreWorldMapPlaceTag(tagID: tagID)
        }
    }

    func enterReviewQueue(tagID: UUID, displayName: String) async {
        reviewPageRequestID = UUID()
        reviewQueueItems = []
        reviewQueueError = nil
        reviewFeedback = nil
        reviewNextCursor = nil
        selectedAssetIDs = []
        selectedReviewItemID = nil
        isSinglePhotoPresented = false
        reviewMode = .tagQueue(tagID: tagID, displayName: displayName)
        // Let the overview List finish tearing down before the first review-grid layout pass.
        await Task.yield()
        await loadReviewQueueFirstPage(tagID: tagID)
    }

    func exitReviewMode() async {
        clearReviewModeState()
        await loadFirstPage()
        await refreshReviewState()
    }

    private func clearReviewModeState() {
        reviewPageRequestID = UUID()
        needsReviewQueueRefreshAfterRead = false
        reviewMode = nil
        reviewQueueItems = []
        selectedReviewItemID = nil
        reviewNextCursor = nil
    }

    func loadReviewQueueFirstPage(tagID: UUID) async {
        let requestID = UUID()
        reviewPageRequestID = requestID
        needsReviewQueueRefreshAfterRead = false
        isLoadingReviewQueue = true
        reviewQueueError = nil
        defer { finishReviewQueueFirstPage(requestID: requestID) }
        let reviewPort = review
        let sourceFilter = resolvedReviewSourceFilter
        let tagFilter = reviewQueueTagFilter
        let mediaKind = selectedMediaKind
        let service = service
        do {
            let result = try await Self.offMain {
                let page = try reviewPort.fetchReviewQueue(
                    mediaKind: mediaKind,
                    tagID: tagID,
                    sourceIDs: sourceFilter,
                    tagFilter: tagFilter,
                    cursor: nil,
                    limit: 100
                )
                let favorites = (try? service.fetchFavoriteStates(
                    assetIDs: page.items.map(\.assetID)
                )) ?? [:]
                return (page, favorites)
            }
            guard reviewPageRequestID == requestID else { return }
            let page = result.0
            mergeFavoriteStates(result.1)
            let refreshedItems = page.items.filter {
                !hiddenRecycledAssetIDs.contains($0.assetID)
            }
            if refreshedItems == reviewQueueItems,
               page.nextCursor == reviewNextCursor
            {
                return
            }
            reviewQueueItems = refreshedItems
            selectedAssetIDs.formIntersection(Set(refreshedItems.map(\.assetID)))
            if let selectedReviewItemID,
               !reviewQueueItems.contains(where: { $0.id == selectedReviewItemID })
            {
                if selectedAssetIDs.count == 1,
                   let selectedAssetID = selectedAssetIDs.first,
                   let replacement = reviewQueueItems.first(where: {
                       $0.assetID == selectedAssetID
                   })
                {
                    self.selectedReviewItemID = replacement.id
                } else {
                    self.selectedReviewItemID = nil
                    selectedAssetIDs = []
                    isSinglePhotoPresented = false
                }
            }
            reviewNextCursor = page.nextCursor
        } catch {
            guard reviewPageRequestID == requestID else { return }
            reviewQueueError = "无法载入审核建议，请重试。"
        }
    }

    private func finishReviewQueueFirstPage(requestID: UUID) {
        guard reviewPageRequestID == requestID else { return }
        isLoadingReviewQueue = false
        guard needsReviewQueueRefreshAfterRead else { return }
        needsReviewQueueRefreshAfterRead = false
        Task { [weak self] in
            guard let self, self.reviewPageRequestID == requestID,
                  case let .tagQueue(tagID, _) = self.reviewMode
            else { return }
            await self.loadReviewQueueFirstPage(tagID: tagID)
        }
    }

    func loadMoreReviewQueueIfNeeded(currentAssetID: UUID, tagID: UUID) async {
        guard currentAssetID == reviewQueueItems.last?.assetID else { return }
        await loadNextReviewQueuePage(tagID: tagID)
    }

    func loadNextReviewQueuePage(tagID: UUID) async {
        guard let cursor = reviewNextCursor, !isLoadingMoreReviewQueue else { return }
        reviewQueueError = nil
        isLoadingMoreReviewQueue = true
        defer { isLoadingMoreReviewQueue = false }
        let requestID = reviewPageRequestID
        let reviewPort = review
        let sourceFilter = resolvedReviewSourceFilter
        let tagFilter = reviewQueueTagFilter
        let mediaKind = selectedMediaKind
        let service = service
        do {
            let result = try await Self.offMain {
                let page = try reviewPort.fetchReviewQueue(
                    mediaKind: mediaKind,
                    tagID: tagID,
                    sourceIDs: sourceFilter,
                    tagFilter: tagFilter,
                    cursor: cursor,
                    limit: 100
                )
                let favorites = (try? service.fetchFavoriteStates(
                    assetIDs: page.items.map(\.assetID)
                )) ?? [:]
                return (page, favorites)
            }
            guard reviewPageRequestID == requestID else { return }
            let page = result.0
            mergeFavoriteStates(result.1)
            let existing = Set(reviewQueueItems.map(\.id))
            reviewQueueItems.append(contentsOf: page.items.filter {
                !hiddenRecycledAssetIDs.contains($0.assetID) && !existing.contains($0.id)
            })
            reviewNextCursor = page.nextCursor
        } catch {
            guard reviewPageRequestID == requestID else { return }
            reviewQueueError = "后续建议载入失败，已载入内容仍可审核。"
        }
    }

    var displayedReviewQueueItems: [ReviewQueueItemProjection] {
        guard reviewGroupsPhotos else { return reviewQueueItems }
        var seen = Set<UUID>()
        return reviewQueueItems.filter { seen.insert($0.assetID).inserted }
    }

    func setReviewGroupsPhotos(_ grouped: Bool) {
        reviewGroupsPhotos = grouped
        if grouped, let assetID = primarySelectedAssetID {
            selectedReviewItemID = displayedReviewQueueItems.first { $0.assetID == assetID }?.id
        }
    }

    var activeReviewSources: [LibrarySourceSummary] {
        sources.filter { $0.state == .active }
    }

    /// `nil` means no source filter (all active). Empty array means match nothing.
    var resolvedReviewSourceFilter: [UUID]? {
        guard let selected = reviewFilterSourceIDs else { return nil }
        let activeIDs = activeReviewSources.map(\.id)
        return activeIDs.filter(selected.contains)
    }

    var reviewSourceFilterSummaryText: String {
        let active = activeReviewSources
        guard let selected = reviewFilterSourceIDs else {
            return "显示全部 \(active.count) 个来源的待审核建议"
        }
        let names = active.filter { selected.contains($0.id) }.map(\.displayName)
        if names.isEmpty {
            return "未选择来源，待审核列表为空"
        }
        if names.count == active.count {
            return "显示全部 \(active.count) 个来源的待审核建议"
        }
        return "仅显示：\(names.joined(separator: "、"))"
    }

    func isReviewSourceIncluded(_ sourceID: UUID) -> Bool {
        guard let selected = reviewFilterSourceIDs else { return true }
        return selected.contains(sourceID)
    }

    func setReviewSourceIncluded(_ sourceID: UUID, _ included: Bool) async {
        let activeIDs = Set(activeReviewSources.map(\.id))
        guard activeIDs.contains(sourceID) else { return }
        var selected = reviewFilterSourceIDs ?? activeIDs
        if included {
            selected.insert(sourceID)
        } else {
            selected.remove(sourceID)
        }
        selected.formIntersection(activeIDs)
        reviewFilterSourceIDs = selected == activeIDs ? nil : selected
        await reloadReviewSourceScope()
    }

    func selectAllReviewSources() async {
        reviewFilterSourceIDs = nil
        await reloadReviewSourceScope()
    }

    private func reloadReviewSourceScope() async {
        let mode = reviewMode
        reviewPageRequestID = UUID()
        reviewQueueItems = []
        reviewNextCursor = nil
        selectedReviewItemID = nil
        selectedAssetIDs = []
        isSinglePhotoPresented = false
        await refreshReviewState(reloadActiveQueue: false)
        if reviewMode == mode, case let .tagQueue(tagID, _) = mode {
            await loadReviewQueueFirstPage(tagID: tagID)
        }
    }

    func toggleSuggestionEnqueueSource(_ sourceID: UUID) {
        guard var pending = pendingSuggestionConfirmation else { return }
        if pending.selectedSourceIDs.contains(sourceID) {
            pending.selectedSourceIDs.remove(sourceID)
        } else {
            pending.selectedSourceIDs.insert(sourceID)
        }
        pendingSuggestionConfirmation = pending
    }

    func moveReviewPrimarySelection(
        in direction: LibraryGridNavigationDirection,
        columnCount: Int
    ) async {
        guard case let .tagQueue(tagID, _) = reviewMode else { return }
        guard let currentItemID = selectedReviewItemID else {
            guard let firstItemID = displayedReviewQueueItems.first?.id else { return }
            await selectReviewItem(firstItemID)
            return
        }

        let columns = max(columnCount, 1)
        let offset = switch direction {
        case .left: -1
        case .right: 1
        case .up: -columns
        case .down: columns
        }

        if offset > 0,
           let currentIndex = displayedReviewQueueItems.firstIndex(where: { $0.id == currentItemID }),
           currentIndex + offset >= displayedReviewQueueItems.count,
           let lastLoadedID = displayedReviewQueueItems.last?.assetID
        {
            _ = lastLoadedID
            await loadNextReviewQueuePage(tagID: tagID)
        }

        guard let currentIndex = displayedReviewQueueItems.firstIndex(where: { $0.id == currentItemID }) else {
            return
        }
        let targetIndex = min(max(currentIndex + offset, 0), displayedReviewQueueItems.count - 1)
        guard targetIndex != currentIndex else { return }
        await selectReviewItem(displayedReviewQueueItems[targetIndex].id)
    }

    func moveReviewPrimarySelection(
        byPage direction: LibraryGridPageDirection,
        pageItemCount: Int
    ) async {
        let distance = max(pageItemCount, 1)
        await moveReviewPrimarySelection(
            in: direction == .down ? .down : .up,
            columnCount: distance
        )
    }

    func requestEnqueueSuggestions(
        tagID: UUID,
        displayName: String,
        mode: PersonalizationReviewEnqueueMode,
        method: SuggestionGenerationMethod = .featureKnn
    ) {
        let available = activeReviewSources.map {
            SuggestionEnqueueSourceOption(id: $0.id, displayName: $0.displayName)
        }
        guard !available.isEmpty else { return }
        let selected: Set<UUID>
        if let filter = reviewFilterSourceIDs {
            let availableIDs = Set(available.map(\.id))
            let intersection = filter.intersection(availableIDs)
            selected = intersection.isEmpty ? availableIDs : intersection
        } else {
            selected = Set(available.map(\.id))
        }
        pendingSuggestionConfirmation = SuggestionEnqueueConfirmation(
            tagID: tagID,
            mediaKind: selectedMediaKind,
            displayName: displayName,
            mode: mode,
            method: method,
            availableSources: available,
            selectedSourceIDs: selected,
            effectiveMinScore: effectiveSuggestionMinScore(
                tagID: tagID,
                method: method.thresholdMethod
            )
        )
    }

    func confirmPendingSuggestionEnqueue(
        _ capturedConfirmation: SuggestionEnqueueConfirmation? = nil
    ) async -> Bool {
        guard let pending = capturedConfirmation ?? pendingSuggestionConfirmation else {
            return false
        }
        guard pending.canStart else { return false }
        pendingSuggestionConfirmation = nil
        let selectedSourceIDs = Array(pending.selectedSourceIDs).sorted {
            $0.uuidString.lowercased() < $1.uuidString.lowercased()
        }
        switch pending.method {
        case .featureKnn:
            let reviewPort = review
            do {
                notice = nil
                let jobID = try await Self.offMain {
                    try reviewPort.enqueueFullLibrarySuggestions(
                        mediaKind: pending.mediaKind,
                        tagID: pending.tagID,
                        mode: pending.mode,
                        sourceIDs: selectedSourceIDs,
                        representation: pending.representation
                    )
                }
                featureSuggestionCompletionContexts[jobID] = FeatureSuggestionCompletionContext(
                    tagID: pending.tagID,
                    displayName: pending.displayName
                )
                startPersonalizationRunnerIfNeeded()
                await refreshReviewState()
                await refreshTrainingWorkspace(presentation: .automatic)
                return true
            } catch let error as PersonalizationReviewError {
                notice = reviewNotice(for: error)
                return false
            } catch {
                notice = .reviewActionFailed
                return false
            }
        case .personalModel:
            await generateAppPersonalTagLibrarySuggestions(
                tagID: pending.tagID,
                displayName: pending.displayName,
                sourceIDs: selectedSourceIDs,
                method: .personalModel
            )
            if case .waiting = personalLibrarySuggestionState {
                return true
            }
            return false
        case .personalAdamW:
            await generateAppPersonalTagLibrarySuggestions(
                tagID: pending.tagID,
                displayName: pending.displayName,
                sourceIDs: selectedSourceIDs,
                method: .personalAdamW
            )
            if case .waiting = personalLibrarySuggestionState {
                return true
            }
            return false
        }
    }

    func cancelPendingSuggestionEnqueue() {
        pendingSuggestionConfirmation = nil
    }

    private func startPersonalizationRunnerIfNeeded() {
        guard personalizationRunnerTask == nil else { return }
        let reviewPort = review
        let worker = PersonalizationSuggestionRunner.startLoop(review: reviewPort) { [weak self] in
            guard let self else { return }
            // Keep an open review session stable while background model jobs report progress.
            // Fresh suggestions are loaded when the queue is entered or its source filter changes.
            await self.refreshReviewState(reloadActiveQueue: false)
            await self.refreshTrainingWorkspace(presentation: .automatic)
            await self.refreshFeatureSuggestionCompletionNotices()
        }
        personalizationRunnerTask = Task { [weak self] in
            await worker.value
            guard let self else { return }
            await self.refreshFeatureSuggestionCompletionNotices()
            self.personalizationRunnerTask = nil
        }
    }

    private func refreshFeatureSuggestionCompletionNotices() async {
        let pendingContexts = featureSuggestionCompletionContexts
        guard !pendingContexts.isEmpty else { return }
        let reviewPort = review
        for (jobID, context) in pendingContexts {
            guard let completion = try? await Self.offMain({
                try reviewPort.featureSuggestionJob(jobID: jobID)
            }) else {
                continue
            }
            switch completion.state {
            case .completed:
                let pendingCount = suggestionOverviews.first(where: {
                    $0.id == context.tagID
                })?.pendingSuggestionCount ?? 0
                notice = .featureKnnSuggestionsCompleted(
                    tagName: context.displayName,
                    candidates: completion.candidateCount,
                    aboveThreshold: completion.aboveThresholdCount,
                    reviewable: pendingCount,
                    skipped: completion.skippedCount
                )
                featureSuggestionCompletionContexts.removeValue(forKey: jobID)
                if pendingCount > 0, reviewMode == .overview {
                    await enterReviewQueue(
                        tagID: context.tagID,
                        displayName: context.displayName
                    )
                }
            case .terminalFailed, .cancelled:
                featureSuggestionCompletionContexts.removeValue(forKey: jobID)
            case .pending, .running, .paused, .retryableFailed:
                break
            }
        }
    }

    private func enqueueAutomaticPersonalModelRebuildIfReady() async {
        guard localModelSuggestions != nil else { return }
        let reviewPort = review
        do {
            let jobID = try await Self.offMain {
                try reviewPort.enqueuePersonalModelRebuildIfReady()
            }
            if jobID != nil {
                startPersonalizationRunnerIfNeeded()
            }
        } catch {
            // Automatic retraining is best-effort; manual rebuild remains available.
        }
    }

    func enqueueSuggestions(tagID: UUID, mode: PersonalizationReviewEnqueueMode) async -> Bool {
        guard let overview = suggestionOverviews.first(where: { $0.id == tagID }) else { return false }
        requestEnqueueSuggestions(
            tagID: tagID,
            displayName: overview.displayName,
            mode: mode
        )
        return true
    }

    func pauseSuggestionJob(_ jobID: UUID) async {
        let reviewPort = review
        try? await Self.offMain { try reviewPort.pauseSuggestionJob(jobID: jobID) }
        await refreshReviewState()
    }

    func resumeSuggestionJob(_ jobID: UUID) async {
        let reviewPort = review
        try? await Self.offMain { try reviewPort.resumeSuggestionJob(jobID: jobID) }
        startPersonalizationRunnerIfNeeded()
        await refreshReviewState()
    }

    func cancelSuggestionJob(_ jobID: UUID) async {
        let reviewPort = review
        try? await Self.offMain { try reviewPort.cancelSuggestionJob(jobID: jobID) }
        await refreshReviewState()
    }

    func applyReviewDecision(action: LibraryTagDecisionAction) async {
        guard case let .tagQueue(tagID, displayName) = reviewMode,
              !isApplyingReviewDecision, !isLoadingReviewQueue else { return }
        let selected = selectedAssetIDs.intersection(Set(reviewQueueItems.map(\.assetID)))
        let assetIDs = Array(selected)
        guard !assetIDs.isEmpty else { return }
        isApplyingReviewDecision = true
        defer { isApplyingReviewDecision = false }
        let queueBefore = reviewQueueItems
        let displayedBefore = displayedReviewQueueItems
        let selectedRow = selectedReviewItemID
        let wasPreviewing = isSinglePhotoPresented
        let mediaKind = selectedMediaKind
        let sourceIDs = resolvedReviewSourceFilter
        let requestID = reviewPageRequestID
        let workspace = service
        do {
            notice = nil
            let snapshot = try await Self.offMain {
                try workspace.mutateTag(tagID: tagID, assetIDs: assetIDs, action: action)
            }
            reviewRestoreAnchorID = nil
            lastReviewMutation = ReviewMutationUndoRecord(
                snapshot: snapshot, appliedDecision: action.decision,
                tagDisplayName: displayName, affectedCount: assetIDs.count,
                tagID: tagID, mediaKind: mediaKind, sourceIDs: sourceIDs,
                queueBefore: queueBefore, selection: selected,
                selectedRow: selectedRow, wasPreviewing: wasPreviewing
            )
            guard reviewPageRequestID == requestID else { return }
            notice = .reviewMutationApplied(count: assetIDs.count, tagName: displayName)
            reviewFeedback = "已\(action == .accept ? "确认" : "标记不属于") \(assetIDs.count) 项“\(displayName)”媒体"
            reviewQueueItems.removeAll { selected.contains($0.assetID) }
            if reviewQueueItems.isEmpty, reviewNextCursor != nil {
                await loadNextReviewQueuePage(tagID: tagID)
            }
            guard reviewPageRequestID == requestID else { return }
            if let next = Self.nextReviewQueueSelection(
                in: displayedReviewQueueItems, afterRemoving: selected,
                from: displayedBefore, selectedRow: selectedRow
            ) ?? displayedReviewQueueItems.first?.id {
                selectedReviewItemID = next
                selectedAssetIDs = [next.assetID]
            } else {
                selectedReviewItemID = nil
                selectedAssetIDs = []
                isSinglePhotoPresented = false
            }
            if action == .accept {
                await generateContextualTagFeeds(tagID: tagID, anchorAssetIDs: assetIDs)
            }
            await enqueueAutomaticPersonalModelRebuildIfReady()
            await refreshReviewState(reloadActiveQueue: false)
            await refreshInspector()
        } catch {
            notice = .tagMutationFailed
            reviewFeedback = "审核操作未完成，请重试。"
        }
    }

    func deferReviewSelection() async {
        guard case let .tagQueue(tagID, _) = reviewMode,
              !isApplyingReviewDecision, !reviewQueueItems.isEmpty else { return }
        // Selection and pagination are independent of whether a grid cell has appeared.
        let queue = displayedReviewQueueItems
        let selectedIndex = selectedReviewItemID.flatMap { id in queue.firstIndex { $0.id == id } }
            ?? queue.lastIndex { selectedAssetIDs.contains($0.assetID) }
        while selectedIndex == displayedReviewQueueItems.count - 1, let previousCursor = reviewNextCursor {
            await loadNextReviewQueuePage(tagID: tagID)
            if reviewQueueError != nil || reviewNextCursor == previousCursor { return }
        }
        if let next = Self.deferredReviewSelection(
            in: displayedReviewQueueItems, selectedAssetIDs: selectedAssetIDs,
            selectedRow: selectedReviewItemID
        ) {
            await selectReviewItem(next)
            reviewFeedback = "已跳过，未记录标签决定。"
        }
    }

    private static func deferredReviewSelection(
        in queue: [ReviewQueueItemProjection],
        selectedAssetIDs: Set<UUID>,
        selectedRow: ReviewQueueItemID?
    ) -> ReviewQueueItemID? {
        if let selectedRow,
           let selectedIndex = queue.firstIndex(where: { $0.id == selectedRow })
        {
            let nextIndex = queue.index(after: selectedIndex)
            return nextIndex < queue.endIndex ? queue[nextIndex].id : queue.first?.id
        }
        guard !selectedAssetIDs.isEmpty else { return nil }
        let lastSelectedIndex = queue.enumerated()
            .filter { selectedAssetIDs.contains($0.element.assetID) }
            .map(\.offset)
            .max()
        guard let lastSelectedIndex else { return nil }
        if let next = queue.dropFirst(lastSelectedIndex + 1).first(where: {
            !selectedAssetIDs.contains($0.assetID)
        }) {
            return next.id
        }
        return queue.first(where: { !selectedAssetIDs.contains($0.assetID) })?.id
            ?? queue.first?.id
    }

    private static func nextReviewQueueSelection(
        in queue: [ReviewQueueItemProjection],
        afterRemoving selected: Set<UUID>,
        from original: [ReviewQueueItemProjection],
        selectedRow: ReviewQueueItemID?
    ) -> ReviewQueueItemID? {
        if let selectedRow,
           let selectedIndex = original.firstIndex(where: { $0.id == selectedRow }),
           let next = original.dropFirst(selectedIndex + 1).first(where: { candidate in
               !selected.contains(candidate.assetID)
                   && queue.contains(where: { $0.id == candidate.id })
           }),
           queue.contains(where: { $0.id == next.id })
        {
            return next.id
        }
        guard let lastSelectedIndex = original.enumerated()
            .filter({ selected.contains($0.element.assetID) })
            .map(\.offset)
            .max()
        else { return queue.first?.id }

        if let next = original.enumerated()
            .first(where: { $0.offset > lastSelectedIndex && !selected.contains($0.element.assetID) })?
            .element.id,
            queue.contains(where: { $0.id == next })
        {
            return next
        }
        return queue.first?.id
    }

    func undoLastReviewMutation() async {
        guard let undo = lastReviewMutation, !isApplyingReviewDecision else { return }
        isApplyingReviewDecision = true
        defer { isApplyingReviewDecision = false }
        let workspace = service
        let reviewPort = review
        let requestID = reviewPageRequestID
        do {
            notice = nil
            try await Self.offMain { try workspace.restoreTagMutation(undo.snapshot) }
            lastReviewMutation = nil
            reviewFeedback = "已撤销 \(undo.affectedCount) 项“\(undo.tagDisplayName)”媒体的审核。"
            if case let .tagQueue(tagID, _) = reviewMode,
               tagID == undo.tagID, selectedMediaKind == undo.mediaKind,
               resolvedReviewSourceFilter == undo.sourceIDs {
                // Validate restored rows against the current revision without replacing the visible window.
                let validRows = try await Self.offMain {
                    var rows: [ReviewQueueItemProjection] = []
                    var cursor: ReviewQueueCursor?
                    repeat {
                        let page = try reviewPort.fetchReviewQueue(
                            mediaKind: undo.mediaKind, tagID: undo.tagID,
                            sourceIDs: undo.sourceIDs, cursor: cursor, limit: 100
                        )
                        rows.append(contentsOf: page.items)
                        cursor = page.nextCursor
                    } while cursor != nil && rows.count < undo.queueBefore.count + 100
                    return rows.filter { undo.selection.contains($0.assetID) }
                }
                guard reviewPageRequestID == requestID else { return }
                var restored = validRows.reduce(into: [ReviewQueueItemID: ReviewQueueItemProjection]()) { $0[$1.id] = $1 }
                for (index, oldRow) in undo.queueBefore.enumerated() {
                    guard let row = restored.removeValue(forKey: oldRow.id),
                          !hiddenRecycledAssetIDs.contains(row.assetID),
                          !reviewQueueItems.contains(where: { $0.id == row.id }) else { continue }
                    reviewQueueItems.insert(row, at: min(index, reviewQueueItems.count))
                }
                let restoredSelection = undo.selection.intersection(Set(displayedReviewQueueItems.map(\.assetID)))
                selectedAssetIDs = restoredSelection
                selectedReviewItemID = displayedReviewQueueItems.first { $0.id == undo.selectedRow }?.id
                    ?? displayedReviewQueueItems.first { restoredSelection.contains($0.assetID) }?.id
                reviewRestoreAnchorID = selectedReviewItemID
                isSinglePhotoPresented = undo.wasPreviewing && selectedReviewItemID != nil
                if restoredSelection.count < undo.selection.count {
                    reviewFeedback = "已撤销人工决定；建议已更新，部分媒体可能不再出现。"
                }
            }
            await enqueueAutomaticPersonalModelRebuildIfReady()
            await refreshReviewState(reloadActiveQueue: false)
            await refreshInspector()
        } catch CatalogQueryError.tagUndoConflict {
            if lastReviewMutation?.snapshot == undo.snapshot { lastReviewMutation = nil }
            await refreshReviewState()
            await refreshInspector()
            reviewFeedback = "相关决定已更改，没有撤销任何一项。"
            notice = .tagUndoConflict
        } catch {
            reviewFeedback = lastReviewMutation == nil
                ? "人工决定已撤销，建议恢复读取失败，请刷新重试。"
                : "撤销未完成，请重试。"
            notice = .tagMutationFailed
        }
    }

    func applyInspectorSuggestion(tagID: UUID, action: LibraryTagDecisionAction) async {
        guard let assetID = primarySelectedAssetID else { return }
        let workspace = service
        do {
            notice = nil
            _ = try await Self.offMain {
                try workspace.mutateTag(tagID: tagID, assetIDs: [assetID], action: action)
            }
            assetPendingSuggestions.removeAll { $0.tagID == tagID }
            if action == .accept {
                await generateContextualTagFeeds(tagID: tagID, anchorAssetIDs: [assetID])
            }
            await enqueueAutomaticPersonalModelRebuildIfReady()
            await refreshInspector()
            await refreshReviewState()
        } catch {
            notice = .tagMutationFailed
        }
    }

    private func reviewNotice(for error: PersonalizationReviewError) -> LibraryWorkspaceNotice {
        switch error {
        case let .insufficientSamples(positive, negative):
            .insufficientSuggestionSamples(positiveMissing: positive, negativeMissing: negative)
        case .activeJobConflict:
            .reviewJobConflict
        default:
            .reviewActionFailed
        }
    }

#if DEBUG
    var selectionAnchorIDForTesting: UUID? { selectionAnchorID }
#endif
}

enum LibrarySidebarSelection: Hashable {
    case galleryOverview
    case worldMap
    case worldMapGallery
    case all
    case favorites
    case untagged
    case reviewSuggestions
    case contextualTagFeed
    case trainingWorkspace
    case timeStory
    case librarySlimming
    case phoneArchive
    case source(UUID)
    case folder(AssetFolderScope)
}

private struct LibrarySourceFolderOutline: View {
    @ObservedObject var model: LibraryWorkspaceModel
    let sourceID: UUID
    let parentRelativePath: String?
    @Binding var selection: LibrarySidebarSelection?
    @Binding var expandedFolderScopes: Set<AssetFolderScope>

    private var isPhoneImport: Bool { model.sources.first { $0.id == sourceID }?.isPhoneImport == true }

    @ViewBuilder
    var body: some View {
        switch model.sourceFolderChildren(
            sourceID: sourceID,
            parentRelativePath: parentRelativePath
        ) {
        case .notLoaded, .loading:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(isPhoneImport ? "正在载入相簿…" : "正在载入子文件夹…")
                    .foregroundStyle(.secondary)
            }
            .task {
                await model.loadSourceFolderChildren(
                    sourceID: sourceID,
                    parentRelativePath: parentRelativePath
                )
            }
        case .failed:
            Button(isPhoneImport ? "重新载入相簿" : "重新载入子文件夹") {
                Task {
                    await model.loadSourceFolderChildren(
                        sourceID: sourceID,
                        parentRelativePath: parentRelativePath
                    )
                }
            }
            .buttonStyle(.plain)
        case let .loaded(page, isLoadingMore):
            if page.totalCount > 500 {
                Label("共 \(page.totalCount) 个子文件夹，按需显示", systemImage: "gauge.with.dots.needle.33percent")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if parentRelativePath == nil {
                    LibrarySourceFolderSearchControls(
                        model: model,
                        sourceID: sourceID,
                        selection: $selection
                    )
                }
            }
            if page.folders.isEmpty {
                Text(isPhoneImport ? "没有子相簿或集合" : "没有已索引的子文件夹")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(page.folders) { folder in
                DisclosureGroup(
                    isExpanded: expansionBinding(for: folder.id)
                ) {
                    if expandedFolderScopes.contains(folder.id) {
                        LibrarySourceFolderOutline(
                            model: model,
                            sourceID: folder.sourceID,
                            parentRelativePath: folder.relativePath,
                            selection: $selection,
                            expandedFolderScopes: $expandedFolderScopes
                        )
                    }
                } label: {
                    folderLabel(folder)
                }
                .tag(LibrarySidebarSelection.folder(folder.id))
                .onTapGesture {
                    selection = .folder(folder.id)
                }
            }
            if page.nextOffset != nil {
                Button {
                    Task {
                        await model.loadMoreSourceFolderChildren(
                            sourceID: sourceID,
                            parentRelativePath: parentRelativePath
                        )
                    }
                } label: {
                    HStack(spacing: 6) {
                        if isLoadingMore {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text("显示更多（\(page.folders.count)/\(page.totalCount)）")
                    }
                }
                .buttonStyle(.plain)
                .disabled(isLoadingMore)
            }
        }
    }

    private func folderLabel(_ folder: LibrarySourceFolder) -> some View {
        Label(folder.name, systemImage: isPhoneImport ? "rectangle.stack" : "folder")
            .accessibilityIdentifier("sourceFolder-\(folder.id)")
            .lineLimit(1)
            .contentShape(Rectangle())
            .persistentHelp(isPhoneImport ? "查看“\(folder.name)”及其子相簿中的照片和视频。" : "只显示“\(folder.relativePath)”目录及其所有子目录中的媒体。")
    }

    private func expansionBinding(for scope: AssetFolderScope) -> Binding<Bool> {
        Binding(
            get: { expandedFolderScopes.contains(scope) },
            set: { isExpanded in
                if isExpanded {
                    expandedFolderScopes.insert(scope)
                    Task {
                        await model.loadSourceFolderChildren(
                            sourceID: scope.sourceID,
                            parentRelativePath: scope.relativePath
                        )
                    }
                } else {
                    expandedFolderScopes.remove(scope)
                }
            }
        )
    }
}

private struct LibrarySourceFolderSearchControls: View {
    @ObservedObject var model: LibraryWorkspaceModel
    let sourceID: UUID
    @Binding var selection: LibrarySidebarSelection?
    @State private var query = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                TextField("搜索此来源的目录", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { submitSearch() }
                Button {
                    submitSearch()
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .buttonStyle(.borderless)
                .disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            searchResults
        }
        .onChange(of: query) { _, newValue in
            if newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Task { await model.searchSourceFolders(sourceID: sourceID, text: "") }
            }
        }
    }

    @ViewBuilder
    private var searchResults: some View {
        switch model.sourceFolderSearchState(sourceID: sourceID) {
        case .notLoaded:
            EmptyView()
        case .loading:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("正在搜索目录…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .failed:
            Button("搜索失败，重试") { submitSearch() }
                .buttonStyle(.plain)
        case let .loaded(page, _):
            if page.folders.isEmpty {
                Text("没有匹配的目录")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(page.folders) { folder in
                    Button {
                        selection = .folder(folder.id)
                    } label: {
                        Label(folder.relativePath, systemImage: "folder")
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                }
                if page.totalCount > page.folders.count {
                    Text("显示前 \(page.folders.count) 个结果，共 \(page.totalCount) 个；请缩小搜索范围。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func submitSearch() {
        Task { await model.searchSourceFolders(sourceID: sourceID, text: query) }
    }
}

/// Toggling the transient window does not invalidate the gallery behind it.
@MainActor
private final class LibraryCommandPresenter: NSObject, NSPopoverDelegate {
    private let popover = NSPopover()
    final class Anchor: NSView {
        var makeContent: (() -> NSViewController)?
    }
    weak var anchor: Anchor?
    var isPresented: Bool { popover.isShown }

    override init() {
        super.init()
        popover.animates = false
        popover.behavior = .transient
        popover.delegate = self
    }

    func toggle() {
        if isPresented { close(); return }
        guard let anchor, anchor.window != nil, let host = anchor.makeContent?() else { return }
        popover.contentViewController = host
        popover.contentSize = NSSize(width: 460, height: 500)
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
    }

    func close() { popover.close() }

    func popoverDidClose(_ notification: Notification) {
        popover.contentViewController = nil
    }
}

private struct LibraryCommandAnchor<Content: View>: NSViewRepresentable {
    let presenter: LibraryCommandPresenter
    @ViewBuilder let content: () -> Content

    func makeNSView(context: Context) -> LibraryCommandPresenter.Anchor { .init() }
    func updateNSView(_ anchor: LibraryCommandPresenter.Anchor, context: Context) {
        presenter.anchor = anchor
        anchor.makeContent = { [content] in
            let host = NSHostingController(rootView: content())
            host.sizingOptions = []
            return host
        }
    }

    func makeCoordinator() -> LibraryCommandPresenter { presenter }

    static func dismantleNSView(_ anchor: LibraryCommandPresenter.Anchor, coordinator: LibraryCommandPresenter) {
        anchor.makeContent = nil
        if coordinator.anchor === anchor {
            coordinator.close()
            coordinator.anchor = nil
        }
    }
}

private struct LibraryCommandList: View {
    @ObservedObject var model: LibraryWorkspaceModel
    let layoutState: LibraryWorkspaceLayoutState
    let execute: (LibraryWorkspaceCommand) -> Void
    let dismiss: () -> Void
    @State private var commandSearchText = ""
    @FocusState private var commandSearchFieldFocused: Bool

    var body: some View {
        let commands = model.workspaceCommands(matching: commandSearchText, layout: layoutState)
        return VStack(alignment: .leading, spacing: 12) {
            Text("命令")
                .font(.headline)
            TextField("搜索命令", text: $commandSearchText)
                .textFieldStyle(.roundedBorder)
                .focused($commandSearchFieldFocused)
                .onSubmit {
                    if let command = commands.first(where: \.isEnabled) {
                        execute(command.command)
                    }
                }

            if commands.isEmpty {
                ContentUnavailableView.search(text: commandSearchText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(commands) { item in
                    Button {
                        execute(item.command)
                    } label: {
                        Label(item.title, systemImage: item.systemImage)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!item.isEnabled)
                    .help(item.title)
                }
                .listStyle(.inset)
            }
        }
        .padding()
        .frame(width: 460, height: 500)
        .accessibilityIdentifier("libraryCommandPalette")
        .background {
            LibraryCommandShortcut { dismiss() }
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
        .onAppear {
            commandSearchFieldFocused = true
        }
        .onExitCommand {
            dismiss()
        }
    }
}

private struct LibraryCommandShortcut: NSViewRepresentable {
    let toggle: () -> Void

    func makeNSView(context: Context) -> ShortcutView { ShortcutView() }
    func updateNSView(_ view: ShortcutView, context: Context) { view.toggle = toggle }
    static func dismantleNSView(_ view: ShortcutView, coordinator: ()) { view.stopMonitoring() }

    final class ShortcutView: NSView {
        var toggle: (() -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window, event.window === window, window.attachedSheet == nil,
                      event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
                      event.charactersIgnoringModifiers?.lowercased() == "k" else { return event }
                if !event.isARepeat { toggle?() }
                return nil
            }
        }

        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}

private struct LibraryMediaFormatFilterOption {
    let title: String
    let mediaTypes: [String]
}

struct LibraryTagFlowLayout: Layout {
    let horizontalSpacing: CGFloat = 6
    let verticalSpacing: CGFloat = 6

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache _: inout ()
    ) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                y += rowHeight + verticalSpacing
                x = 0
                rowHeight = 0
            }
            usedWidth = max(usedWidth, x + size.width)
            x += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(
            width: proposal.width ?? usedWidth,
            height: subviews.isEmpty ? 0 : y + rowHeight
        )
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal _: ProposedViewSize,
        subviews: Subviews,
        cache _: inout ()
    ) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                y += rowHeight + verticalSpacing
                x = bounds.minX
                rowHeight = 0
            }
            subview.place(
                at: CGPoint(x: x, y: y),
                anchor: .topLeading,
                proposal: ProposedViewSize(size)
            )
            x += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

private struct LibrarySourceRowFramePreferenceKey: PreferenceKey {
    static let defaultValue: [UUID: CGRect] = [:]

    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue()) { _, latest in latest }
    }
}

private struct LibraryTagChipFramePreferenceKey: PreferenceKey {
    static let defaultValue: [UUID: CGRect] = [:]

    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue()) { _, latest in latest }
    }
}

private struct LibraryTagGroupContainerFramePreferenceKey: PreferenceKey {
    static let defaultValue: [UUID: CGRect] = [:]

    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue()) { _, latest in latest }
    }
}

private struct LibraryInspectorTagChipFramePreferenceKey: PreferenceKey {
    static let defaultValue: [UUID: CGRect] = [:]

    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue()) { _, latest in latest }
    }
}

private struct LibraryInspectorTagGroupContainerFramePreferenceKey: PreferenceKey {
    static let defaultValue: [UUID: CGRect] = [:]

    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue()) { _, latest in latest }
    }
}

private enum LibraryTagReorderSurface: Equatable {
    case sidebar
    case inspector
}

/// Captures macOS right-clicks without stealing left-click / drag from SwiftUI.
struct LibraryRightClickCatcher: NSViewRepresentable {
    var enabled: Bool
    var action: () -> Void

    func makeNSView(context: Context) -> NSView {
        let view = RightClickNSView()
        view.enabled = enabled
        view.action = action
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let view = nsView as? RightClickNSView else { return }
        view.enabled = enabled
        view.action = action
    }

    private final class RightClickNSView: NSView {
        var enabled = true
        var action: (() -> Void)?
        private var monitor: Any?

        override func hitTest(_ point: CGPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                installMonitorIfNeeded()
            } else {
                removeMonitor()
            }
        }

        private func installMonitorIfNeeded() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown]) { [weak self] event in
                guard let self, self.enabled, let window = self.window else { return event }
                guard event.window === window else { return event }
                let locationInView = self.convert(event.locationInWindow, from: nil)
                guard self.bounds.contains(locationInView) else { return event }
                self.action?()
                return nil
            }
        }

        fileprivate func removeMonitor() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
        (nsView as? RightClickNSView)?.removeMonitor()
    }
}

struct LibraryInspectorTagDecisionChip: View {
    let tag: TagListItem
    let decision: LibraryInspectorTagDecisionState
    let isEnabled: Bool
    var supportsReordering = false
    let onAccept: () -> Void
    let onClear: () -> Void
    var helpTextOverride: String? = nil
    var accessibilityValueOverride: String? = nil
    var accessibilityHintOverride: String? = nil

    var body: some View {
        HStack(spacing: 5) {
            Label {
                Text(tag.displayName)
                    .lineLimit(1)
            } icon: {
                Image(systemName: "tag")
            }
            if decision == .accepted {
                Image(systemName: "checkmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            } else if decision == .rejected {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if decision == .mixed {
                Text("混")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 28)
        .frame(maxWidth: 180, alignment: .leading)
        .fixedSize(horizontal: true, vertical: false)
        .contentShape(Rectangle())
        .background {
            if decision == .accepted {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.accentColor.opacity(0.18))
            } else if decision == .mixed {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.accentColor.opacity(0.08))
                    .overlay {
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(
                                Color.accentColor.opacity(0.55),
                                style: StrokeStyle(lineWidth: 1, dash: [3, 2])
                            )
                    }
            } else {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color(nsColor: .controlBackgroundColor).opacity(0.75))
            }
        }
        .foregroundStyle(Color.primary)
        .opacity(isEnabled ? 1 : 0.72)
        .onTapGesture {
            guard isEnabled else { return }
            onAccept()
        }
        .background {
            LibraryRightClickCatcher(enabled: isEnabled, action: onClear)
        }
        .persistentHelp(helpTextOverride ?? helpText)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { if isEnabled { onAccept() } }
        .accessibilityAction(named: "取消标签") { if isEnabled { onClear() } }
        .accessibilityLabel(tag.displayName)
        .accessibilityValue(accessibilityValueOverride ?? accessibilityValue)
        .accessibilityHint(
            accessibilityHintOverride
                ?? (isEnabled
                    ? "左键打上标签，右键取消标签"
                    : "先选择媒体再打标签")
        )
    }

    private var accessibilityValue: String {
        switch decision {
        case .accepted: "已打上标签"
        case .rejected: "已明确不属于"
        case .mixed: "所选媒体状态不一致"
        case .unknown: "未打上标签"
        }
    }

    private var helpText: String {
        let reorderSuffix = supportsReordering ? "；拖拽可调整顺序" : ""
        guard isEnabled else {
            return "选择媒体后，左键打上标签，右键取消\(reorderSuffix)"
        }
        switch decision {
        case .accepted:
            return "已打上“\(tag.displayName)”；左键保持打上，右键取消\(reorderSuffix)"
        case .mixed:
            return "所选媒体对该标签状态不一致；左键全部打上，右键全部取消\(reorderSuffix)"
        case .rejected:
            return "已标记为不属于“\(tag.displayName)”；左键改为接受，右键清除决定\(reorderSuffix)"
        case .unknown:
            return "左键打上“\(tag.displayName)”，右键取消\(reorderSuffix)"
        }
    }
}

private struct LibrarySlimmingIdenticalCleanupBlockingOverlay: View {
    let progress: LibrarySlimmingIdenticalCleanupExecutionProgress

    var body: some View {
        ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)
            Rectangle()
                .fill(Color.black.opacity(0.12))

            VStack(spacing: 18) {
                Image(systemName: phaseSystemImage)
                    .font(.system(size: 34, weight: .semibold))
                    .foregroundStyle(.orange)
                    .frame(width: 58, height: 58)
                    .background(.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 14))

                VStack(spacing: 7) {
                    Text("正在优先执行一键清理")
                        .font(.title2.weight(.semibold))
                    Text(phaseTitle)
                        .font(.headline)
                    Text(phaseDetail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if progress.phase == .recyclingAssets, progress.totalAssetCount > 0 {
                    VStack(spacing: 7) {
                        ProgressView(
                            value: Double(progress.completedAssetCount),
                            total: Double(progress.totalAssetCount)
                        )
                        Text(
                            "已处理 \(progress.completedAssetCount.formatted()) / "
                                + "\(progress.totalAssetCount.formatted()) 张"
                        )
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }
                } else {
                    ProgressView()
                        .controlSize(.large)
                }

                Label("为避免删除冲突，其他操作已暂时锁定", systemImage: "lock.fill")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.orange)

                Text("请等待删除与删除后核验完成，不要退出 ImageAll。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 34)
            .padding(.vertical, 30)
            .frame(width: 520)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
            .overlay(
                RoundedRectangle(cornerRadius: 18)
                    .strokeBorder(Color.primary.opacity(0.08))
            )
            .shadow(color: .black.opacity(0.22), radius: 28, y: 12)
        }
        .ignoresSafeArea()
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("librarySlimmingIdenticalCleanupBlockingProgress")
        .accessibilityLabel(
            progress.phase == .recyclingAssets
                ? "\(phaseTitle)，已处理 \(progress.completedAssetCount) / "
                    + "\(progress.totalAssetCount) 张，其他操作已锁定"
                : "\(phaseTitle)，其他操作已锁定"
        )
    }

    private var phaseTitle: String {
        switch progress.phase {
        case .validatingPlan:
            "正在复核清理方案"
        case .recyclingAssets:
            "正在移入回收站"
        case .requestingAuthorization:
            "正在等待系统授权"
        case .refreshingState:
            "正在刷新删除状态"
        case .verifyingResult:
            "正在进行删除后核验"
        }
    }

    private var phaseDetail: String {
        switch progress.phase {
        case .validatingPlan:
            "重新读取照片与来源状态，确认清理范围没有变化。"
        case .recyclingAssets:
            "按已确认的优先级逐项处理；这里显示本次运行的实际进度。"
        case .requestingAuthorization:
            "如有系统窗口，请先完成照片或文件夹访问授权。"
        case .refreshingState:
            "重新读取回收记录和当前可用状态。"
        case .verifyingResult:
            "实打实统计已完成去重、仍有冗余和状态待确认的照片。"
        }
    }

    private var phaseSystemImage: String {
        switch progress.phase {
        case .validatingPlan:
            "checkmark.shield"
        case .recyclingAssets:
            "trash.square.fill"
        case .requestingAuthorization:
            "lock.open"
        case .refreshingState:
            "arrow.clockwise"
        case .verifyingResult:
            "checkmark.seal"
        }
    }
}

enum JobActivityPresentation {
    static func title(for kind: JobActivityKind) -> String {
        switch kind {
        case .folderReconcile: "文件夹同步"
        case .photosReconcile: "Apple Photos 同步"
        case .personalizationSuggestions: "个性化建议"
        case .standardSuggestions: "标准模型建议"
        case .librarySlimmingAnalysis: "图库瘦身分析"
        case .librarySlimmingSourceIndex: "来源相似索引"
        case .librarySlimmingPurge: "回收站到期清理"
        case .background: "后台任务"
        }
    }

    static func stateText(for item: JobActivityItem) -> String {
        if item.kind == .librarySlimmingPurge, item.state == .pending {
            return "等待到期"
        }
        return switch (item.state, item.controlRequest) {
        case (.running, .pause): "正在暂停"
        case (.running, .cancel): "正在取消"
        case (.pending, _) where item.lastErrorCode != nil: "等待重试"
        case (.pending, _): "等待中"
        case (.running, _): "运行中"
        case (.paused, _): "已暂停"
        case (.retryableFailed, _): "等待重试"
        case (.completed, _): "已完成"
        case (.terminalFailed, _): "失败"
        case (.cancelled, _): "已取消"
        }
    }

    static func progressText(for item: JobActivityItem) -> String {
        if let lastErrorCode = item.lastErrorCode {
            let attemptText = item.maxAttempts > 0
                ? " · 已尝试 \(item.attempts) / \(item.maxAttempts) 次"
                : ""
            return failureDescription(for: lastErrorCode) + attemptText
        }
        if item.kind == .librarySlimmingAnalysis,
           item.state != .completed, item.state != .cancelled,
           let detail = item.progressDetail {
            return detail
        }
        if item.kind == .librarySlimmingPurge {
            if item.state == .pending {
                return "首批项目到期后自动清理"
            }
            return "已清理 \(item.progress.completed)"
        }
        if let total = item.progress.total {
            return "进度 \(item.progress.completed) / \(total)"
        }
        return "已处理 \(item.progress.completed)"
    }

    private static func failureDescription(for code: JobSafeErrorCode) -> String {
        if code == .photosAuthorizationRequired {
            return "上次同步未完成：需要 Apple Photos 访问权限"
        }
        if code == .photosSourceUnavailable {
            return "上次同步未完成：系统照片图库当前不可用"
        }
        if code == .photosPersistenceFailure {
            return "上次同步未完成：索引保存失败"
        }
        if code == .folderAuthorizationRequired {
            return "上次扫描未完成：需要重新授权文件夹"
        }
        if code == .folderSourceUnavailable {
            return "上次扫描未完成：文件夹当前不可用"
        }
        return "上次任务未完成"
    }
}

private struct SourceDeletionBlockedAlertModifier: ViewModifier {
    @ObservedObject var model: LibraryWorkspaceModel

    func body(content: Content) -> some View {
        content.alert(
            "来源尚未删除",
            isPresented: Binding(
                get: { blockedNotice != nil },
                set: { if !$0 { model.dismissNotice() } }
            ),
            presenting: blockedNotice
        ) { notice in
            if case let .sourceDeletionBlockedByRecycle(sourceID, _, _) = notice {
                Button("前往回收站") {
                    model.openLibrarySlimmingRecycleBin(for: sourceID)
                }
                Button("稍后处理", role: .cancel) {}
            }
        } message: { notice in
            Text(LibraryWorkspaceView.noticeText(notice))
        }
    }

    private var blockedNotice: LibraryWorkspaceNotice? {
        guard let notice = model.notice,
              case .sourceDeletionBlockedByRecycle = notice
        else {
            return nil
        }
        return notice
    }
}

private struct SourceLifecycleConfirmationModifier: ViewModifier {
    @ObservedObject var model: LibraryWorkspaceModel
    @Binding var sourcePendingDisable: LibrarySourceSummary?
    @Binding var photosSourcePendingReactivation: LibrarySourceSummary?

    func body(content: Content) -> some View {
        content
            .confirmationDialog(
                sourcePendingDisable.map { "停用“\($0.displayName)”？" } ?? "停用来源？",
                isPresented: Binding(
                    get: { sourcePendingDisable != nil },
                    set: { if !$0 { sourcePendingDisable = nil } }
                ),
                titleVisibility: .visible,
                presenting: sourcePendingDisable
            ) { source in
                Button("停用来源", role: .destructive) {
                    sourcePendingDisable = nil
                    Task { await model.disableSource(source.id) }
                }
                .persistentHelp("停止这个来源的自动同步和后台任务；保留 ImageAll 中的索引、标签与缓存。")
                Button("取消", role: .cancel) {
                    sourcePendingDisable = nil
                }
                .persistentHelp("关闭确认窗口，不修改来源状态。")
            } message: { _ in
                Text("停用后不会再自动同步 Apple Photos，现有索引、人工标签和缓存仍会保留。以后只能通过明确的“重新启用”操作恢复；Apple Photos 中的原图不会被修改或删除。")
            }
            .confirmationDialog(
                photosSourcePendingReactivation.map {
                    "重新启用“\($0.displayName)”？"
                } ?? "重新启用来源？",
                isPresented: Binding(
                    get: { photosSourcePendingReactivation != nil },
                    set: { if !$0 { photosSourcePendingReactivation = nil } }
                ),
                titleVisibility: .visible,
                presenting: photosSourcePendingReactivation
            ) { source in
                Button("重新启用并同步") {
                    photosSourcePendingReactivation = nil
                    Task { await model.reauthorizeSource(source.id) }
                }
                .persistentHelp("把这个 Apple Photos 来源恢复为活跃状态，并排入一次增量同步。")
                Button("取消", role: .cancel) {
                    photosSourcePendingReactivation = nil
                }
                .persistentHelp("保持来源停用，不启动任何同步任务。")
            } message: { _ in
                Text("这会恢复 Apple Photos 自动观察与后台同步。普通“连接 Apple Photos”和批量重新授权都不会执行这个操作。")
            }
    }
}

struct LibraryWorkspaceView: View {
    @Environment(\.openSettings) private var openSettings
    @EnvironmentObject private var toolbarDisplayModeSettings: ToolbarDisplayModeSettingsModel
    private static let sourceDropRowHeight: CGFloat = 40
    private static let sourceReorderCoordinateSpace = "library-source-reorder"
    private static let inspectorTagReorderCoordinateSpace = "library-inspector-tag-reorder"
    private static let mediaFormatFilterOptions = [
        LibraryMediaFormatFilterOption(title: "JPEG", mediaTypes: [UTType.jpeg.identifier]),
        LibraryMediaFormatFilterOption(title: "PNG", mediaTypes: [UTType.png.identifier]),
        LibraryMediaFormatFilterOption(
            title: "HEIC / HEIF",
            mediaTypes: [UTType.heic.identifier, UTType.heif.identifier]
        ),
        LibraryMediaFormatFilterOption(title: "TIFF", mediaTypes: [UTType.tiff.identifier]),
        LibraryMediaFormatFilterOption(title: "WebP", mediaTypes: [UTType.webP.identifier]),
        LibraryMediaFormatFilterOption(title: "JPEG 2000", mediaTypes: [ApprovedSourceMediaTypes.jpeg2000Identifier]),
        LibraryMediaFormatFilterOption(title: "GIF", mediaTypes: [UTType.gif.identifier]),
        LibraryMediaFormatFilterOption(title: "SVG", mediaTypes: [ApprovedSourceMediaTypes.svgIdentifier]),
        LibraryMediaFormatFilterOption(
            title: "AI",
            mediaTypes: [ApprovedSourceMediaTypes.illustratorIdentifier]
        ),
        LibraryMediaFormatFilterOption(
            title: "RAW",
            mediaTypes: [
                ApprovedSourceMediaTypes.fujiRawIdentifier,
                ApprovedSourceMediaTypes.adobeRawIdentifier,
                "public.camera-raw-image",
            ]
        ),
    ]

    @ObservedObject var model: LibraryWorkspaceModel
    private let selectPhoneImportSettings: (() -> Void)?

    init(
        model: LibraryWorkspaceModel,
        initialSelection: LibrarySidebarSelection? = nil,
        selectPhoneImportSettings: (() -> Void)? = nil
    ) {
        self.model = model
        self.selectPhoneImportSettings = selectPhoneImportSettings
        if let initialSelection { _selection = State(initialValue: initialSelection) }
    }
    @State private var selection: LibrarySidebarSelection? = .galleryOverview
    @State private var worldMapNavigationState = WorldMapNavigationState.empty
    @State private var worldMapGalleryScope: WorldMapGalleryScope?
    @State private var discoverySession: DiscoverySession?

    private func openDiscovery() {
        let browsing: UUID?
        if case let .source(id) = selection { browsing = id } else { browsing = nil }
        guard let context = model.discovery, discoverySession == nil else { return }
        discoverySession = context.open(browsing: browsing, sources: model.sources)
    }

    private var discoveryPresentation: Binding<DiscoverySession?> {
        Binding(get: { discoverySession }, set: { next in
            if next == nil { closeDiscovery() }
        })
    }

    private func closeDiscovery() {
        discoverySession?.revoke()
        discoverySession = nil
    }

    @State private var searchText = ""
    @State private var newTagName = ""
    @State private var sourcePendingDisable: LibrarySourceSummary?
    @State private var sourcePendingDeletion: LibrarySourceSummary?
    @State private var photosSourcePendingRebind: LibrarySourceSummary?
    @State private var photosSourcePendingReactivation: LibrarySourceSummary?
    @State private var photosSourcePendingFullRepair: LibrarySourceSummary?
    @State private var tagPendingRename: TagListItem?
    @State private var renamedTagName = ""
    @State private var tagPendingArchive: TagListItem?
    @State private var timeStoryTag: TagListItem?
    @State private var showStorySubjectPicker = false
    @State private var storyWorkspaces: [UUID: TimeStoryWorkspaceModel] = [:]
    @State private var storyHomeProjects: [TimeStoryProjectSummary] = []
    @State private var storyHomeTemplates = StoryStyleTemplate.builtins
    @State private var storyHomeLoading = false
    @State private var storyHomeError: String?
    @State private var pendingStoryHomeTemplate: StoryStyleTemplate?
    @State private var tagGroupPendingRename: TagGroupListItem?
    @State private var renamedTagGroupName = ""
    @State private var tagGroupPendingDelete: TagGroupListItem?
    @State private var showCreateTagGroupAlert = false
    @State private var newTagGroupName = ""
    @State private var tagDropTargetGroupID: UUID?
    @State private var showPhotosConnectionExplanation = false
    @State private var phoneLibraryError: String?
    @State private var showPreviewCachePanel = false
    @State private var showPreviewCacheClearConfirmation = false
    @State private var showPhotosOriginalStorageClearConfirmation = false
    @State private var showJobActivityPanel = false
    @State private var showSelectedAssetDeleteConfirmation = false
    @State private var mediaImportSource: LibrarySourceSummary?
    @State private var commandPresenter = LibraryCommandPresenter()
    @State private var toolbarMenuOverflow = LibraryToolbarMenuOverflowContext()
    @State private var showsKeyboardShortcuts = false
    @State private var gridColumnCount = 1
    @State private var gridPageItemCount = 1
    @State private var gridCellFrames = LibraryGridCellFrameStore()
    @State private var sourceRowFrames: [UUID: CGRect] = [:]
    @State private var draggedSourceID: UUID?
    @State private var sourceInsertionOffset: Int?
    @State private var expandedSourceIDs: Set<UUID> = []
    @State private var expandedFolderScopes: Set<AssetFolderScope> = []
    @State private var draggedTagID: UUID?
    @State private var draggedTagGroupID: UUID?
    @State private var activeTagReorderSurface: LibraryTagReorderSurface?
    @State private var draggedReorderingTagGroupID: UUID?
    @State private var tagGroupInsertionOffset: Int?
    @State private var activeTagGroupReorderSurface: LibraryTagReorderSurface?
    @State private var tagChipFrames: [UUID: CGRect] = [:]
    @State private var tagGroupContainerFrames: [UUID: CGRect] = [:]
    @State private var inspectorTagChipFrames: [UUID: CGRect] = [:]
    @State private var inspectorTagGroupContainerFrames: [UUID: CGRect] = [:]
    @State private var tagInsertionGroupID: UUID?
    @State private var tagInsertionOffset: Int?
    @State private var isMarqueeSelecting = false
    @State private var gridScrollTargetID: UUID?
    @State private var layoutState: LibraryWorkspaceLayoutState = {
        var state = LibraryWorkspaceLayoutState()
        state.setInspectorPresented(false)
        return state
    }()
    @FocusState private var newTagFieldFocused: Bool
    @FocusState private var contentFocused: Bool

    private var workspaceWithSourceControls: some View {
        VStack(spacing: 0) {
            NavigationSplitView(columnVisibility: sidebarColumnVisibility) {
                sidebar
                    .navigationSplitViewColumnWidth(min: 180, ideal: 220, max: 300)
            } detail: {
                workspaceDetail
            }
            .inspector(isPresented: inspectorVisibility) {
                workspaceInspectorColumn
            }

            if let notice = model.notice {
                noticeBar(notice)
            }
        }
        .frame(minWidth: 640, minHeight: 560)
        .background(alignment: .top) {
            if showsBrowseToolbar {
                LibraryToolbarMenuOverflowAnchor(overflow: toolbarMenuOverflow)
                    .frame(width: 1, height: 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            if showsBrowseToolbar {
                LibraryCommandShortcut { commandPresenter.toggle() }
                    .frame(width: 1, height: 1)
                    .accessibilityHidden(true)
                    .background {
                        LibraryCommandAnchor(presenter: commandPresenter) {
                            LibraryCommandList(model: model, layoutState: layoutState,
                                               execute: execute, dismiss: { commandPresenter.close() })
                        }
                    }
            }
        }
        .background {
            GeometryReader { proxy in
                Color.clear
                    .onAppear {
                        layoutState.updateWindowWidth(proxy.size.width)
                    }
                    .onChange(of: proxy.size.width) { _, width in
                        layoutState.updateWindowWidth(width)
                    }
            }
        }
        .sheet(item: discoveryPresentation) { session in
            LibraryDiscoveryView(session: session, model: model)
        }
        .sheet(
            item: Binding(
                get: { model.pendingSuggestionConfirmation },
                set: { model.pendingSuggestionConfirmation = $0 }
            )
        ) { pending in
            SuggestionEnqueueConfirmationSheet(model: model, pending: pending)
        }
        .sheet(item: $mediaImportSource) { source in
            SourceMediaImportSheet(source: source, model: model)
        }
        .sheet(isPresented: $showSelectedAssetDeleteConfirmation) {
            LibraryFastDeleteConfirmationSheet(
                selectedCount: model.selectedAssetDeletionCandidateCount,
                mediaKind: model.selectedMediaKind,
                favoriteCount: model.selectedAssetDeletionFavoriteProtectionCount,
                onConfirm: {
                    showSelectedAssetDeleteConfirmation = false
                    Task { await model.deleteSelectedAssetsImmediately() }
                },
                onCancel: {
                    showSelectedAssetDeleteConfirmation = false
                }
            )
        }
        .toolbar {
            ToolbarItemGroup {
                libraryToolbarLayoutItems
                if showsBrowseToolbar {
                    libraryToolbarPersonalizationItems
                    libraryToolbarBrowseAndActionItems
                } else if selection == .librarySlimming || selection == .contextualTagFeed {
                    libraryGridPresentationToolbarItems
                }
            }
        }
        .toolbar(removing: .sidebarToggle)
        .modifier(SourceLifecycleConfirmationModifier(
            model: model,
            sourcePendingDisable: $sourcePendingDisable,
            photosSourcePendingReactivation: $photosSourcePendingReactivation
        ))
        .confirmationDialog(
            sourcePendingDeletion.map { "从 ImageAll 删除“\($0.displayName)”？" } ?? "删除来源？",
            isPresented: Binding(
                get: { sourcePendingDeletion != nil },
                set: { if !$0 { sourcePendingDeletion = nil } }
            ),
            titleVisibility: .visible,
            presenting: sourcePendingDeletion
        ) { source in
            Button("删除来源", role: .destructive) {
                sourcePendingDeletion = nil
                Task {
                    if await model.deleteSource(source.id) {
                        selection = .all
                    }
                }
            }
            .persistentHelp("删除这个来源及其照片在 ImageAll 中的记录、预览和原图缓存；不会删除原照片。")
            Button("取消", role: .cancel) {
                sourcePendingDeletion = nil
            }
            .persistentHelp("关闭确认窗口，不删除任何内容。")
        } message: { _ in
            Text("该来源、照片索引、与这些照片直接关联的标签/审核/分析明细及预览/原图缓存会从 ImageAll 中删除，且无法在 App 内撤销。磁盘原文件或 Apple Photos 中的照片不会被修改或删除。")
        }
        .modifier(SourceDeletionBlockedAlertModifier(model: model))
        .confirmationDialog(
            "连接当前系统照片图库？",
            isPresented: Binding(
                get: { photosSourcePendingRebind != nil },
                set: { if !$0 { photosSourcePendingRebind = nil } }
            ),
            titleVisibility: .visible,
            presenting: photosSourcePendingRebind
        ) { source in
            Button("保留历史并连接") {
                photosSourcePendingRebind = nil
                Task { await model.rebindPhotos(from: source.id) }
            }
            .persistentHelp("保留旧图库历史，并把当前系统照片图库连接为一个新的独立来源。")
            Button("取消", role: .cancel) {
                photosSourcePendingRebind = nil
            }
            .persistentHelp("关闭确认窗口，不连接当前系统照片图库。")
        } message: { _ in
            Text("ImageAll 会保留旧图库的索引、人工标签和历史，并为当前系统照片图库创建一个新的来源。不会迁移或合并无法确认身份的照片，也不会修改 Apple Photos 中的原图。")
        }
        .confirmationDialog(
            "连接 Apple Photos？",
            isPresented: $showPhotosConnectionExplanation,
            titleVisibility: .visible
        ) {
            Button("继续并请求照片权限") {
                Task { await model.connectPhotos() }
            }
            .persistentHelp("向 macOS 请求照片访问权限，并在授权后连接系统照片图库。")
            Button("取消", role: .cancel) {}
                .persistentHelp("关闭说明窗口，不请求照片访问权限。")
        } message: {
            Text("ImageAll 平时只读访问静态照片和元数据，在自身容器保存索引、标签和缓存；只有你在“图库瘦身”、普通图库检查器或单图查看中明确确认删除时，才会经系统 Photos 将所选照片移入“最近删除”。普通浏览不会自动下载 iCloud 原图；“相同”检测可能按需读取或下载原图，只有你在 App 设置中选择保存位置后才会长期保留完整副本。")
        }
        .confirmationDialog(
            photosSourcePendingFullRepair.map { "对“\($0.displayName)”执行完整修复扫描？" } ?? "完整修复扫描？",
            isPresented: Binding(
                get: { photosSourcePendingFullRepair != nil },
                set: { if !$0 { photosSourcePendingFullRepair = nil } }
            ),
            titleVisibility: .visible,
            presenting: photosSourcePendingFullRepair
        ) { source in
            Button("开始完整修复扫描") {
                photosSourcePendingFullRepair = nil
                selection = .source(source.id)
                Task {
                    await model.selectSource(source.id)
                    await model.requestPhotosFullRepair(sourceID: source.id)
                }
            }
            .persistentHelp("重新扫描整个 Apple Photos 图库，并在后台修复错误的缺失状态。")
            Button("取消", role: .cancel) {
                photosSourcePendingFullRepair = nil
            }
            .persistentHelp("关闭确认窗口，不启动完整修复扫描。")
        } message: { _ in
            Text("这会重新扫描整个 Apple Photos 图库，并在后台修复先前可能误标为缺失的照片。扫描期间仍可浏览已有索引；大图库可能需要数分钟。")
        }
    }

    @ViewBuilder
    private var workspaceInspector: some View {
        if selection == .galleryOverview {
            ContentUnavailableView(
                "图库总览",
                systemImage: "chart.bar.xaxis",
                description: Text("总览页已在主窗口展示聚合统计。")
            )
        } else if selection == .worldMap {
            ContentUnavailableView(
                "照片世界",
                systemImage: "globe.asia.australia.fill",
                description: Text("在主窗口拖拽、缩放和选择照片建筑。")
            )
        } else if selection == .trainingWorkspace {
            TrainingWorkspaceInspectorView(model: model)
        } else if selection == .contextualTagFeed {
            ContextualTagFeedInspectorView(model: model)
        } else if selection == .librarySlimming {
            LibrarySlimmingInspectorView(model: model)
        } else {
            inspector
        }
    }

    @ViewBuilder
    private var workspaceInspectorColumn: some View {
        if selection == .librarySlimming {
            workspaceInspector
                .inspectorColumnWidth(min: 220, ideal: 260, max: 320)
        } else {
            workspaceInspector
                .inspectorColumnWidth(min: 240, ideal: 300, max: 380)
        }
    }

    private var isPhoneSourceSelected: Bool {
        if selection == .phoneArchive { return true }
        return false
    }

    private var showsBrowseToolbar: Bool {
        selection != .galleryOverview && selection != .worldMap && selection != .timeStory
            && selection != .librarySlimming && selection != .contextualTagFeed && !isPhoneSourceSelected
    }

    // Build the selected destination's detail type independently of the other pages.
    private var workspaceDetail: AnyView {
        switch selection {
        case .galleryOverview:
            AnyView(GalleryOverviewView(
                model: model,
                sourceOnboarding: model.canSetUpFirstMediaSource ? sourceOnboarding : nil,
                hasIndexedAssets: !model.items.isEmpty,
                onFind: openDiscovery
            )
            .equatable()
            .navigationTitle("图库总览"))
        case .timeStory:
            AnyView(storyWorkspaceContent.navigationTitle("时光故事"))
        case .worldMap:
            AnyView(WorldMapWorkspaceView(
                model: model,
                navigationState: $worldMapNavigationState,
                onBrowseCluster: { scope in
                    worldMapGalleryScope = scope
                    searchText = ""
                    selection = .worldMapGallery
                }
            ).navigationTitle("照片世界"))
        case .contextualTagFeed:
            AnyView(ContextualTagFeedView(
                model: model,
                onLater: { selection = .all },
                onShowScopeInspector: {
                    layoutState.setInspectorPresented(true)
                }
            ).navigationTitle("智能推流"))
        case .trainingWorkspace:
            AnyView(TrainingWorkspaceView(
                model: model,
                onReturnToLibrary: { selection = .all }
            )
            .navigationTitle("训练工程")
            .searchable(
                text: $searchText,
                placement: .toolbar,
                prompt: "搜索文件名、路径、标签或来源"
            )
            .onSubmit(of: .search) {
                Task { await model.submitSearchText(searchText) }
            }
            .onChange(of: searchText) { _, newValue in
                model.scheduleSearchText(newValue)
            })
        case .librarySlimming:
            AnyView(LibrarySlimmingWorkspaceView(
                model: model,
                onReturnToLibrary: { selection = .all }
            ).navigationTitle("图库瘦身"))
        case .phoneArchive:
            AnyView(PhoneArchiveGalleryView().navigationTitle("Mac 已入库归档"))
        default:
            AnyView(libraryKeyboardEnabledContent)
        }
    }

    private var libraryKeyboardEnabledContent: some View {
        libraryContent
            .navigationTitle(model.browsingTitle)
            .toolbar {
                if model.discovery != nil {
                    Button("查找与取材", systemImage: "sparkle.magnifyingglass", action: openDiscovery)
                        .help("自然语言查找、复核候选与 Agent 取材")
                }
            }
            .searchable(
                text: $searchText,
                placement: .toolbar,
                prompt: "搜索文件名、路径、标签或来源"
            )
            .onSubmit(of: .search) {
                Task { await model.submitSearchText(searchText) }
            }
            .onChange(of: searchText) { _, newValue in
                model.scheduleSearchText(newValue)
            }
            .focusable()
            .focused($contentFocused)
            .focusEffectDisabled()
            .onKeyPress(.space) {
                guard model.primarySelectedAssetID != nil else { return .ignored }
                if model.isSinglePhotoPresented, model.items.first(where: { $0.assetID == model.primarySelectedAssetID })?.mediaKind == .video {
                    model.videoViewingSession.togglePlayback()
                } else {
                    model.toggleSinglePhotoView()
                }
                return .handled
            }
            .onKeyPress(.escape) {
                guard model.isSinglePhotoPresented else { return .ignored }
                model.closeSinglePhotoView()
                return .handled
            }
            .onKeyPress(.delete, action: handleSelectedAssetDeleteKeyPress)
            // macOS Backspace can arrive as DEL (U+007F), distinct from .delete (U+0008).
            .onKeyPress(KeyEquivalent("\u{7F}"), action: handleSelectedAssetDeleteKeyPress)
            .onKeyPress(.deleteForward, action: handleSelectedAssetDeleteKeyPress)
            .onDeleteCommand {
                _ = handleSelectedAssetDeleteKeyPress()
            }
            .reviewKeyboardShortcutHandling(
                isEnabled: reviewKeyboardShortcutsEnabled,
                onShortcut: handleReviewShortcut
            )
            .onKeyPress(keys: [.init("a")], action: handleSelectAllKeyPress)
            .onKeyPress(
                keys: [.leftArrow, .rightArrow, .upArrow, .downArrow],
                action: handleGridNavigationKey
            )
    }

    private var previewCachePanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("应用存储与预览缓存")
                .font(.headline)
            Text("预览缓存")
                .font(.subheadline)
            LabeledContent("条目", value: "\(model.previewCacheUsage.entryCount)")
            LabeledContent(
                "已登记用量",
                value: formattedByteCount(model.previewCacheUsage.registeredBytes)
            )
            Divider()
            Text("长期 Photos 原图")
                .font(.subheadline)
            LabeledContent(
                "原图副本",
                value: "\(model.photosOriginalStorageUsage.entryCount)"
            )
            LabeledContent(
                "登记用量",
                value: formattedByteCount(
                    UInt64(max(0, model.photosOriginalStorageUsage.registeredBytes))
                )
            )
            Text("保留策略：涉及 Apple Photos 原图的相同检测会先要求在 App 设置中选择保存位置。这里的统计也包含旧版本留下的副本。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("其他应用资料与缓存位置")
                .font(.subheadline)
            if let location = model.appStorageLocation {
                LabeledContent(
                    "存储位置",
                    value: location.usesExternalStorage ? "外置磁盘" : "内置磁盘"
                )
                if location.requiresRestart {
                    Text("状态：待重启迁移")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Text("已保存外置根位置。重新启动 ImageAll 后会显示迁移任务与进度，并在目录库打开前完成整包迁移。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if location.usesExternalStorage {
                    Text("状态：外置存储已生效")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("状态：使用内置 Application Support / Caches")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text("应用资料")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(location.applicationSupportDirectoryURL.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Text("全部缓存")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(location.cachesDirectoryURL.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                if location.requiresRestart,
                   let root = location.preferredExternalRootURL
                {
                    Text("重启后应用资料")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(
                        UserDefaultsAppStorageLocationStore
                            .applicationSupportDirectory(under: root).path
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    Text("重启后全部缓存")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(
                        UserDefaultsAppStorageLocationStore
                            .cacheDirectory(under: root).path
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                }
            }
            Button {
                Task { await model.chooseExternalAppStorageLocation() }
            } label: {
                Label("选择外置应用存储位置…", systemImage: "externaldrive.badge.plus")
            }
            .disabled(
                model.isChoosingAppStorageLocation
                    || model.isClearingPreviewCache
                    || model.isClearingPhotosOriginalStorage
            )
            .persistentHelp("选择外置磁盘上的应用数据根目录；保存后需要重启才能迁移并生效。")
            Divider()
            Button("清理预览缓存", role: .destructive) {
                showPreviewCacheClearConfirmation = true
            }
            .disabled(
                model.previewCacheUsage.entryCount == 0 || model.isClearingPreviewCache
            )
            .persistentHelp("打开清理确认；只删除可重建的缩略图和单图预览缓存。")
            Button("清理全部长期原图副本", role: .destructive) {
                showPhotosOriginalStorageClearConfirmation = true
            }
            .disabled(!model.canClearPhotosOriginalStorage)
            .persistentHelp("打开清理确认；删除 ImageAll 自有的 Photos 原图副本，不修改 Apple Photos。")
            if model.isAnalyzingLibrarySlimming,
               model.photosOriginalStorageUsage.entryCount > 0
            {
                Text("相同检测运行期间不能清理；暂停或完成后可操作。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        .frame(width: 380)
        .confirmationDialog(
            "清理预览缓存？",
            isPresented: $showPreviewCacheClearConfirmation,
            titleVisibility: .visible
        ) {
            Button("清理预览缓存", role: .destructive) {
                showPreviewCachePanel = false
                Task { await model.clearPreviewCache() }
            }
            .persistentHelp("确认删除可重建的预览缓存；原照片、标签和模型不会被删除。")
            Button("取消", role: .cancel) {}
                .persistentHelp("关闭确认窗口并保留预览缓存。")
        } message: {
            Text("只会删除可重建的网格缩略图和单图预览；不会删除原照片、人工标签、Feature Print 或个性化模型。iCloud 预览之后需要再次手动获取。")
        }
        .confirmationDialog(
            "清理全部长期原图副本？",
            isPresented: $showPhotosOriginalStorageClearConfirmation,
            titleVisibility: .visible
        ) {
            Button("清理全部长期原图副本", role: .destructive) {
                Task { await model.clearPhotosOriginalStorage() }
            }
            .persistentHelp("确认删除 ImageAll 长期保存的 Photos 原图副本；Apple Photos 不会被修改。")
            Button("取消", role: .cancel) {}
                .persistentHelp("关闭确认窗口并保留长期原图副本。")
        } message: {
            Text("只删除 ImageAll 在用户配置位置或旧版 Application Support 中保存的 Photos 原图副本及其缓存索引。不会修改 Apple Photos、人工标签或已计算的相同检测结果；以后再次需要原图时，“相同”检测可能重新从 iCloud 下载。")
        }
    }

    private var jobActivityPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("活动")
                    .font(.headline)
                Spacer()
                Button {
                    Task { await model.refreshJobActivity() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .persistentHelp("重新读取后台任务的最新进度和可用操作。")
            }

            if model.usesAppPersonalSampleSuggestionsPath,
               model.personalLibrarySuggestionState != .idle {
                ReviewGenerationStatusView(model: model, showsHistory: true)
            }

            if model.jobActivityItems.isEmpty {
                if !model.usesAppPersonalSampleSuggestionsPath || model.personalLibrarySuggestionState == .idle {
                    ContentUnavailableView(
                        "暂无活动",
                        systemImage: "clock",
                        description: Text("同步和个性化任务会显示在这里。")
                    )
                    .frame(height: 150)
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(model.jobActivityItems) { item in
                            jobActivityRow(item)
                            if item.id != model.jobActivityItems.last?.id {
                                Divider()
                            }
                        }
                    }
                }
                .frame(maxHeight: 420)
            }
        }
        .padding()
        .frame(width: 380)
    }

    private func jobActivityRow(_ item: JobActivityItem) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline) {
                Text(JobActivityPresentation.title(for: item.kind))
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(JobActivityPresentation.stateText(for: item))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(JobActivityPresentation.progressText(for: item))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            if !item.availableActions.isEmpty {
                HStack {
                    ForEach(item.availableActions, id: \.self) { action in
                        Button(jobActivityActionTitle(action), role: action == .cancel ? .destructive : nil) {
                            Task { await model.applyJobActivityAction(action, to: item.id) }
                        }
                        .disabled(model.isApplyingJobActivityAction(item.id))
                        .persistentHelp(jobActivityActionHelp(action))
                    }
                }
                .controlSize(.small)
            }
        }
        .padding(.vertical, 10)
    }

    private func jobActivityActionTitle(_ action: JobActivityAction) -> String {
        switch action {
        case .pause: "暂停"
        case .resume: "继续"
        case .cancel: "取消"
        }
    }

    private func jobActivityActionHelp(_ action: JobActivityAction) -> String {
        switch action {
        case .pause:
            "暂停这个后台任务，并保存已完成的进度。"
        case .resume:
            "从保存的进度继续这个后台任务。"
        case .cancel:
            "取消这个后台任务；已经安全完成的结果会保留。"
        }
    }

    private func formattedByteCount(_ bytes: UInt64) -> String {
        guard let signedBytes = Int64(exactly: bytes) else { return "超过可显示范围" }
        return ByteCountFormatter.string(fromByteCount: signedBytes, countStyle: .file)
    }

    var body: some View {
        ZStack {
            workspaceWithSourceControls
                .disabled(model.isRunningLibrarySlimmingIdenticalCleanup)

            if let progress = model.librarySlimmingIdenticalCleanupExecutionProgress {
                LibrarySlimmingIdenticalCleanupBlockingOverlay(progress: progress)
                    .zIndex(100)
            }
        }
        .onReceive(
            NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)
        ) { _ in
            model.stopVideoHoverPlayback()
        }
        .onReceive(NotificationCenter.default.publisher(for: .phoneNativeLibraryChanged)) { _ in
            phoneLibraryError = PhoneNativeLibraryProcess.lastError
            Task { await model.reloadPublishedPhoneLibrary() }
        }
        .alert("手机来源暂未就绪", isPresented: Binding(
            get: { phoneLibraryError != nil }, set: { if !$0 { phoneLibraryError = nil } }
        )) {
            Button("好", role: .cancel) { phoneLibraryError = nil }
        } message: {
            Text(phoneLibraryError ?? "")
        }
        .onReceive(NotificationCenter.default.publisher(for: .phoneNativeLibraryOpen)) { notification in
            guard let sourceID = notification.object as? UUID else { return }
            Task {
                await model.reloadPublishedPhoneLibrary()
                selection = .source(sourceID)
            }
        }
        .onDisappear {
            closeDiscovery()
            model.stopVideoHoverPlayback()
        }
        .alert(
            "需要设置 Photos 原图副本位置",
            isPresented: Binding(
                get: { model.showsPhotosOriginalStorageConfigurationPrompt },
                set: { showing in
                    if !showing {
                        model.dismissPhotosOriginalStorageConfigurationPrompt()
                    }
                }
            )
        ) {
            SettingsLink {
                Text("打开设置")
            }
            Button("暂不分析", role: .cancel) {
                model.dismissPhotosOriginalStorageConfigurationPrompt()
            }
        } message: {
            Text("相同检测需要读取并保存 Apple Photos 的完整原图。请在“设置 → 通用 → Photos 原图副本”选择保存位置，重新启动 ImageAll 后再分析。当前分析尚未开始。")
        }
        .alert(
            "重命名标签",
            isPresented: Binding(
                get: { tagPendingRename != nil },
                set: {
                    if !$0 {
                        tagPendingRename = nil
                        renamedTagName = ""
                    }
                }
            ),
            presenting: tagPendingRename
        ) { tag in
            TextField("标签名称", text: $renamedTagName)
            Button("重命名") {
                let candidate = renamedTagName
                tagPendingRename = nil
                renamedTagName = ""
                Task { _ = await model.renameTag(tag.id, to: candidate) }
            }
            .disabled(TagNameNormalizer.trimUnicodeWhiteSpace(renamedTagName).isEmpty)
            .persistentHelp("保存新的标签名称；已有人工确认、拒绝和历史都会保留。")
            Button("取消", role: .cancel) {
                tagPendingRename = nil
                renamedTagName = ""
            }
            .persistentHelp("放弃名称修改并关闭窗口。")
        } message: { tag in
            Text("为“\(tag.displayName)”输入新名称。现有人工标签决定会保留。")
        }
        .alert(
            "新建分组",
            isPresented: $showCreateTagGroupAlert
        ) {
            TextField("分组名称", text: $newTagGroupName)
            Button("创建") {
                let candidate = newTagGroupName
                newTagGroupName = ""
                showCreateTagGroupAlert = false
                Task { _ = await model.createTagGroup(named: candidate) }
            }
            .disabled(TagNameNormalizer.trimUnicodeWhiteSpace(newTagGroupName).isEmpty)
            .persistentHelp("使用输入的名称创建一个可折叠标签分组。")
            Button("取消", role: .cancel) {
                newTagGroupName = ""
                showCreateTagGroupAlert = false
            }
            .persistentHelp("放弃新建分组并关闭窗口。")
        } message: {
            Text("创建一个可折叠的标签分组，之后可把标签拖入该组。")
        }
        .alert(
            "重命名分组",
            isPresented: Binding(
                get: { tagGroupPendingRename != nil },
                set: {
                    if !$0 {
                        tagGroupPendingRename = nil
                        renamedTagGroupName = ""
                    }
                }
            ),
            presenting: tagGroupPendingRename
        ) { group in
            TextField("分组名称", text: $renamedTagGroupName)
            Button("重命名") {
                let candidate = renamedTagGroupName
                let groupID = group.id
                tagGroupPendingRename = nil
                renamedTagGroupName = ""
                Task { _ = await model.renameTagGroup(groupID, to: candidate) }
            }
            .disabled(TagNameNormalizer.trimUnicodeWhiteSpace(renamedTagGroupName).isEmpty)
            .persistentHelp("保存新的分组名称；组内标签不会改变。")
            Button("取消", role: .cancel) {
                tagGroupPendingRename = nil
                renamedTagGroupName = ""
            }
            .persistentHelp("放弃分组名称修改并关闭窗口。")
        } message: { group in
            Text("为“\(group.displayName)”输入新名称。")
        }
        .confirmationDialog(
            tagGroupPendingDelete.map { "删除“\($0.displayName)”分组？" } ?? "删除分组？",
            isPresented: Binding(
                get: { tagGroupPendingDelete != nil },
                set: { if !$0 { tagGroupPendingDelete = nil } }
            ),
            titleVisibility: .visible,
            presenting: tagGroupPendingDelete
        ) { group in
            Button("删除分组", role: .destructive) {
                let groupID = group.id
                tagGroupPendingDelete = nil
                Task { _ = await model.deleteTagGroup(groupID) }
            }
            .persistentHelp("删除这个自定义分组，并把其中标签移到“其他”；不会删除标签决定。")
            Button("取消", role: .cancel) {
                tagGroupPendingDelete = nil
            }
            .persistentHelp("关闭确认窗口并保留分组。")
        } message: { _ in
            Text("组内标签会移到「\(TagGroupSeed.other.displayName)」。系统默认分组不可删除。")
        }
        .confirmationDialog(
            tagPendingArchive.map { "归档“\($0.displayName)”标签？" } ?? "归档标签？",
            isPresented: Binding(
                get: { tagPendingArchive != nil },
                set: { if !$0 { tagPendingArchive = nil } }
            ),
            titleVisibility: .visible,
            presenting: tagPendingArchive
        ) { tag in
            Button("归档标签", role: .destructive) {
                let hadTagFilters = model.isTagFilterIncluded(tag.id) || model.isTagFilterExcluded(tag.id)
                tagPendingArchive = nil
                Task {
                    if await model.archiveTag(tag.id), hadTagFilters {
                        await model.clearTagFilters()
                    }
                }
            }
            .persistentHelp("从界面隐藏这个标签，但保留已经保存的人工决定和历史。")
            Button("取消", role: .cancel) {
                tagPendingArchive = nil
            }
            .persistentHelp("关闭确认窗口并保留标签可见。")
        } message: { _ in
            Text("标签会从侧栏和编辑器隐藏，但已保存的人工确认、拒绝和历史都会保留。")
        }
        .sheet(isPresented: $showsKeyboardShortcuts) {
            keyboardShortcuts
        }
        .task { await model.start() }
        .onChange(of: searchText) { _, _ in
            model.noteUserInteractionForIdlePrewarm()
        }
        .onChange(of: selection) { _, newValue in
            model.noteUserInteractionForIdlePrewarm()
            if newValue == .timeStory {
                layoutState.setInspectorPresented(false)
                return
            }
            if newValue == .phoneArchive {
                layoutState.setInspectorPresented(false)
                return
            }
            let destination: LibraryBrowsingDestination = switch newValue {
            case .galleryOverview:
                .galleryOverview
            case .worldMap:
                .worldMap
            case .worldMapGallery:
                worldMapGalleryScope.map(LibraryBrowsingDestination.worldMapGallery) ?? .all
            case .all, .none, .timeStory:
                .all
            case .favorites:
                .favorites
            case .untagged:
                .untagged
            case .reviewSuggestions:
                .reviewSuggestions
            case .contextualTagFeed:
                .contextualTagFeed
            case .trainingWorkspace:
                .trainingWorkspace
            case .librarySlimming:
                .librarySlimming
            case .phoneArchive:
                .all // handled above by the dedicated Mac archive branch
            case let .source(sourceID):
                .source(sourceID)
            case let .folder(scope):
                .folder(scope)
            }
            if case let .folder(scope) = destination {
                expandFolderAncestors(scope)
            }
            if destination == .reviewSuggestions {
                layoutState.prepareForReviewOverview()
            } else {
                layoutState.finishReviewWorkspace()
            }
            if destination == .galleryOverview || destination == .worldMap {
                layoutState.setInspectorPresented(false)
            } else if destination == .contextualTagFeed {
                layoutState.prepareForContextualTagFeed()
            } else if case .worldMapGallery = destination {
                layoutState.setInspectorPresented(true)
            } else if destination == .librarySlimming {
                layoutState.prepareForLibrarySlimming()
            }
            model.applyImmediateBrowsingPresentation(for: destination)
            let requestID = model.beginBrowsingNavigation()
            if destination == .librarySlimming {
                model.bindPendingLibrarySlimmingSeedAnalyzeIfNeeded(to: requestID)
            } else {
                model.cancelPendingLibrarySlimmingSeedAnalyze()
            }
            Task {
                await model.navigate(to: destination, requestID: requestID)
            }
        }
        .onChange(of: model.reviewMode) { _, newValue in
            guard selection == .reviewSuggestions else { return }
            switch newValue {
            case .some(.overview):
                layoutState.prepareForReviewOverview()
            case .some(.tagQueue):
                layoutState.prepareForReviewQueue()
            case .none:
                layoutState.finishReviewWorkspace()
            }
        }
        .onChange(of: model.librarySlimmingNavigationNonce) { _, _ in
            if selection != .librarySlimming {
                selection = .librarySlimming
            } else {
                Task { await model.consumePendingLibrarySlimmingSeedAnalyzeIfNeeded() }
            }
        }
        .onChange(of: model.favoriteNavigationNonce) { _, _ in
            selection = .favorites
        }
        .onChange(of: model.folderNavigationRevision) { _, _ in
            if let scope = model.selectedFolderScope {
                selection = .folder(scope)
                expandFolderAncestors(scope)
            } else if case let .folder(scope) = selection {
                selection = .source(scope.sourceID)
            }
        }
    }

    private var sidebarColumnVisibility: Binding<NavigationSplitViewVisibility> {
        Binding(
            get: { layoutState.isSidebarPresented ? .all : .detailOnly },
            set: { layoutState.setSidebarPresented($0 != .detailOnly) }
        )
    }

    private var inspectorVisibility: Binding<Bool> {
        Binding(
            get: { selection != .timeStory && layoutState.isInspectorPresented },
            set: { layoutState.setInspectorPresented($0) }
        )
    }

    private var keyboardShortcuts: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("快捷键")
                    .font(.title2.bold())
                Spacer()
                Button("完成") {
                    showsKeyboardShortcuts = false
                }
                .keyboardShortcut(.defaultAction)
                .persistentHelp("关闭快捷键说明窗口。")
            }
            shortcutRow("打开命令面板", keys: "⌘K")
            shortcutRow("全选当前照片", keys: "⌘A")
            shortcutRow("切换单图查看", keys: "Space")
            shortcutRow("返回照片网格", keys: "Esc")
            shortcutRow("删除所选照片或视频（先确认）", keys: "Backspace / Delete")
            shortcutRow("移动照片选择", keys: "←  ↑  ↓  →")
            shortcutRow("按当前网格页幅翻页", keys: "Page Up / Page Down")
            Spacer()
        }
        .padding(24)
        .frame(width: 460, height: 330)
        .onExitCommand {
            showsKeyboardShortcuts = false
        }
    }

    private func shortcutRow(_ title: String, keys: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(keys)
                .font(.body.monospaced())
                .foregroundStyle(.secondary)
        }
    }

    private func execute(_ command: LibraryWorkspaceCommand) {
        commandPresenter.close()
        if command == .showKeyboardShortcuts {
            showsKeyboardShortcuts = true
            return
        }

        switch command {
        case .showAllPhotos:
            selection = .all
        case .showReviewSuggestions:
            selection = .reviewSuggestions
        case .showActivity:
            Task { @MainActor in
                await Task.yield()
                showJobActivityPanel = true
                await model.refreshJobActivity()
            }
        case .toggleSidebar:
            layoutState.toggleSidebar()
        case .toggleInspector:
            layoutState.toggleInspector()
        case let .showSource(sourceID):
            selection = .source(sourceID)
        case let .showTag(tagID):
            Task { await model.filterToSingleIncludedTag(tagID) }
        case let .acceptTag(tagID):
            Task { await model.requestTagDecision(tagID: tagID, action: .accept) }
        case let .rejectTag(tagID):
            Task { await model.requestTagDecision(tagID: tagID, action: .reject) }
        case let .clearTagDecision(tagID):
            Task { await model.requestTagDecision(tagID: tagID, action: .clear) }
        case .createTag:
            newTagFieldFocused = true
        case .connectFolder:
            Task { await model.connectFolder() }
        case .rescanCurrentSource:
            Task { await model.rescan() }
        case .toggleSinglePhoto:
            model.toggleSinglePhotoView()
        case .showKeyboardShortcuts:
            break
        }
    }

    private func handleSelectAllKeyPress(_ keyPress: KeyPress) -> KeyPress.Result {
        guard keyPress.modifiers.contains(.command) else { return .ignored }
        return handleSelectAllKey()
    }

    private func handleSelectAllKey() -> KeyPress.Result {
        guard contentFocused, !model.isSinglePhotoPresented else { return .ignored }
        let hasVisibleItems = model.reviewMode == nil
            ? !model.items.isEmpty
            : !model.reviewQueueItems.isEmpty
        guard hasVisibleItems else { return .ignored }
        Task { await model.selectAllVisibleAssets() }
        return .handled
    }

    private func handleGridNavigationKey(_ keyPress: KeyPress) -> KeyPress.Result {
        let hasNavigableItems = model.reviewMode == nil
            ? !model.items.isEmpty
            : !model.reviewQueueItems.isEmpty
        guard hasNavigableItems else { return .ignored }
        let direction: LibraryGridNavigationDirection
        switch keyPress.key {
        case .leftArrow: direction = .left
        case .rightArrow: direction = .right
        case .upArrow: direction = .up
        case .downArrow: direction = .down
        default: return .ignored
        }

        if model.isSinglePhotoPresented, direction == .up || direction == .down {
            return .ignored
        }
        if model.reviewMode != nil {
            guard direction == .left || direction == .right else { return .ignored }
            Task {
                await model.moveReviewPrimarySelection(in: direction, columnCount: 1)
            }
            return .handled
        }

        Task {
            await model.movePrimarySelection(in: direction, columnCount: gridColumnCount)
            gridScrollTargetID = model.primarySelectedAssetID
        }
        return .handled
    }

    private func handleSelectedAssetDeleteKeyPress() -> KeyPress.Result {
        // Text editing keeps Delete even when the gallery still has a selection.
        let responder = NSApp.keyWindow?.firstResponder
        guard !(responder is NSTextView),
              !(responder is NSTextField),
              !commandPresenter.isPresented,
              !showsKeyboardShortcuts,
              !showSelectedAssetDeleteConfirmation,
              model.canDeleteSelectedAssetsImmediately
        else { return .ignored }
        showSelectedAssetDeleteConfirmation = true
        return .handled
    }

    private var gridPageKeyHandlingEnabled: Bool {
        !model.isSinglePhotoPresented
            && model.reviewMode == nil
            && !model.items.isEmpty
    }

    private func handleGridPageNavigation(_ direction: LibraryGridPageDirection) {
        guard gridPageKeyHandlingEnabled else { return }
        contentFocused = true
        Task {
            await model.movePrimarySelection(
                byPage: direction,
                pageItemCount: gridPageItemCount
            )
            gridScrollTargetID = model.primarySelectedAssetID
        }
    }

    private func handleReviewShortcut(_ action: ReviewKeyboardShortcutAction) {
        switch action {
        case .accept:
            Task { await model.applyReviewDecision(action: .accept) }
        case .reject:
            Task { await model.applyReviewDecision(action: .reject) }
        case .deferSelection:
            Task { await model.deferReviewSelection() }
        }
    }

    private var reviewKeyboardShortcutsEnabled: Bool {
        if case .tagQueue = model.reviewMode {
            return true
        }
        return false
    }

    private var sidebar: some View {
        let orderedSources = model.orderedSources
        return List(selection: $selection) {
            Section("图库") {
                Label("图库总览", systemImage: "chart.bar.xaxis")
                    .tag(LibrarySidebarSelection.galleryOverview)
                Label("照片世界", systemImage: "globe.asia.australia.fill")
                    .tag(LibrarySidebarSelection.worldMap)
                Label("时光故事", systemImage: "film.stack")
                    .tag(LibrarySidebarSelection.timeStory)
                    .accessibilityIdentifier("timeStorySidebarEntry")
                Label("全部\(model.selectedMediaKind.displayName)", systemImage: model.selectedMediaKind.systemImage)
                    .tag(LibrarySidebarSelection.all)
                Label("红心收藏", systemImage: "heart.fill")
                    .foregroundStyle(selection == .favorites ? .red : .primary)
                    .tag(LibrarySidebarSelection.favorites)
                Label("无标签", systemImage: "tag.slash")
                    .tag(LibrarySidebarSelection.untagged)
                HStack {
                    Label("待审核建议", systemImage: "sparkles")
                    Spacer()
                    if model.pendingSuggestionTotal > 0 {
                        Text("\(model.pendingSuggestionTotal)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .tag(LibrarySidebarSelection.reviewSuggestions)
                HStack {
                    Label("智能推流", systemImage: "sparkles.rectangle.stack")
                    Spacer()
                    if model.contextualTagFeedPendingCount > 0 {
                        Text("\(model.contextualTagFeedPendingCount)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .tag(LibrarySidebarSelection.contextualTagFeed)
                Label("训练工程", systemImage: "hammer")
                    .tag(LibrarySidebarSelection.trainingWorkspace)
                Label("图库瘦身", systemImage: "square.stack.3d.up")
                    .tag(LibrarySidebarSelection.librarySlimming)
            }
            Section {
                ForEach(orderedSources) { source in
                    if source.kind == .folder {
                        DisclosureGroup(
                            isExpanded: sourceExpansionBinding(for: source.id)
                        ) {
                            if expandedSourceIDs.contains(source.id) {
                                LibrarySourceFolderOutline(
                                    model: model,
                                    sourceID: source.id,
                                    parentRelativePath: nil,
                                    selection: $selection,
                                    expandedFolderScopes: $expandedFolderScopes
                                )
                            }
                        } label: {
                            sourceNavigationRow(source, orderedSources: orderedSources)
                        }
                        .tag(LibrarySidebarSelection.source(source.id))
                        .onTapGesture {
                            selection = .source(source.id)
                        }
                    } else {
                        sourceNavigationRow(source, orderedSources: orderedSources)
                            .tag(LibrarySidebarSelection.source(source.id))
                            .onTapGesture {
                                selection = .source(source.id)
                            }
                    }
                }
                Button {
                    Task { await model.connectFolder() }
                } label: {
                    Label("连接文件夹…", systemImage: "plus")
                }
                .buttonStyle(.plain)
                .disabled(model.isBusy)
                .persistentHelp("选择一个本地文件夹作为照片来源；ImageAll 只索引，不修改原文件。")
                if model.sources.contains(where: { $0.kind == .photos && $0.state == .active }) {
                    Label("已连接 Apple Photos", systemImage: "checkmark.circle")
                        .foregroundStyle(.secondary)
                } else if !model.sources.contains(where: { $0.kind == .photos }) {
                    Button {
                        showPhotosConnectionExplanation = true
                    } label: {
                        Label("连接 Apple Photos…", systemImage: "photo.on.rectangle")
                    }
                    .buttonStyle(.plain)
                    .disabled(model.isBusy)
                    .persistentHelp("请求照片访问权限，并连接当前系统 Apple Photos 图库。")
                }
            } header: {
                HStack(spacing: 6) {
                    Text("来源")
                    Spacer(minLength: 0)
                    Menu {
                        allSourceActionItems
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .accessibilityLabel("所有来源操作")
                    .persistentHelp("统一更新、缓存或处理全部来源的权限。")
                }
                .contentShape(Rectangle())
                .contextMenu {
                    allSourceActionItems
                }
            }
            Section("标签") {
                ForEach(model.tagGroupSections) { section in
                    let isCollapsed = model.isTagGroupCollapsed(section.group.id)
                    VStack(alignment: .leading, spacing: 6) {
                        tagGroupHeader(section, surface: .sidebar)

                        if !isCollapsed {
                            let tagIDs = section.tags.map(\.id)
                            LibraryTagFlowLayout {
                                ForEach(section.tags, id: \.id) { tag in
                                    tagRow(tag)
                                        .background {
                                            GeometryReader { proxy in
                                                Color.clear.preference(
                                                    key: LibraryTagChipFramePreferenceKey.self,
                                                    value: [
                                                        tag.id: proxy.frame(
                                                            in: .named(Self.sourceReorderCoordinateSpace)
                                                        ),
                                                    ]
                                                )
                                            }
                                        }
                                        .overlay {
                                            tagInsertionIndicator(
                                                for: tag.id,
                                                in: section,
                                                surface: .sidebar
                                            )
                                        }
                                        .opacity(
                                            draggedTagID == tag.id &&
                                                activeTagReorderSurface == .sidebar
                                                ? 0.55
                                                : 1
                                        )
                                        .simultaneousGesture(
                                            tagReorderGesture(
                                                tagID: tag.id,
                                                groupID: section.group.id,
                                                tagIDs: tagIDs,
                                                surface: .sidebar
                                            )
                                        )
                                }
                            }
                        }
                    }
                    .padding(.vertical, 3)
                    .padding(4)
                    .background {
                        GeometryReader { proxy in
                            Color.clear
                                .preference(
                                    key: LibraryTagGroupContainerFramePreferenceKey.self,
                                    value: [
                                        section.group.id: proxy.frame(
                                            in: .named(Self.sourceReorderCoordinateSpace)
                                        ),
                                    ]
                                )
                                .overlay {
                                    if tagDropTargetGroupID == section.group.id,
                                       activeTagReorderSurface == .sidebar
                                    {
                                        RoundedRectangle(cornerRadius: 8)
                                            .fill(Color.accentColor.opacity(0.12))
                                    }
                                }
                        }
                    }
                    .overlay {
                        tagGroupInsertionIndicator(
                            for: section.group.id,
                            sections: model.tagGroupSections,
                            surface: .sidebar
                        )
                    }
                    .opacity(
                        draggedReorderingTagGroupID == section.group.id &&
                            activeTagGroupReorderSurface == .sidebar
                            ? 0.65
                            : 1
                    )
                }
                Button {
                    newTagGroupName = ""
                    showCreateTagGroupAlert = true
                } label: {
                    Label("新建分组…", systemImage: "folder.badge.plus")
                }
                .buttonStyle(.plain)
                .disabled(model.isBusy)
                .persistentHelp("创建一个新的可折叠标签分组。")
                Button {
                    Task { await model.installPresetTags() }
                } label: {
                    Label("添加常用标签", systemImage: "tag.fill")
                }
                .buttonStyle(.plain)
                .disabled(model.isBusy)
                .persistentHelp("安装一组可编辑的常用标签；不会分析照片或自动应用标签。")
                Button {
                    newTagFieldFocused = true
                } label: {
                    Label("新建标签…", systemImage: "plus")
                }
                .buttonStyle(.plain)
                .disabled(model.selectedAssetIDs.isEmpty)
                .persistentHelp("把光标移到新标签输入框，为当前所选照片创建并确认标签。")
            }
        }
        .coordinateSpace(name: Self.sourceReorderCoordinateSpace)
        .coordinateSpace(name: Self.sourceReorderCoordinateSpace)
        .onPreferenceChange(LibrarySourceRowFramePreferenceKey.self) { frames in
            sourceRowFrames = frames
        }
        .onPreferenceChange(LibraryTagChipFramePreferenceKey.self) { frames in
            tagChipFrames = frames
        }
        .onPreferenceChange(LibraryTagGroupContainerFramePreferenceKey.self) { frames in
            tagGroupContainerFrames = frames
        }
        .listStyle(.sidebar)
        .navigationTitle("ImageAll")
    }

    @ViewBuilder
    private var allSourceActionItems: some View {
        Button("在图库中查看全部") {
            selection = .all
        }
        .persistentHelp("切换到全部\(model.selectedMediaKind.displayName)；不会改变任何来源。")

        Button("立即更新所有来源") {
            Task { await model.refreshAllSources() }
        }
        .disabled(
            model.isBusy
                || model.isPrewarmingSourceThumbnails
                || !model.sources.contains(where: { $0.state == .active })
        )
        .persistentHelp("一次为全部活跃文件夹排队重扫，并同步全部活跃 Apple Photos 来源。")

        Divider()

        Button("缓存所有来源的缩略图") {
            model.prewarmAllSourceThumbnails()
        }
        .disabled(
            model.isBusy
                || model.isPrewarmingSourceThumbnails
                || !model.sources.contains(where: {
                    $0.state == .active || $0.state == .unavailable
                })
        )
        .persistentHelp("依次检查全部来源的网格缩略图；复用已有缓存，只生成当前可处理的缺失项。")

        Button("缓存所有来源的原比例缩略图") {
            model.prewarmAllSourceOriginalAspectThumbnails()
        }
        .disabled(
            model.isBusy
                || model.isPrewarmingSourceThumbnails
                || !model.sources.contains(where: {
                    $0.state == .active || $0.state == .unavailable
                })
        )
        .persistentHelp("依次检查全部来源的原比例网格缓存；复用已有缓存，只生成当前可处理的缺失项。")

        Divider()

        Menu("批量处理权限") {
            Button("依次重新授权需要访问权限的来源（\(model.sourceAccessAuthorizationTargetCount)）…") {
                Task { await model.reauthorizeAllSourcesRequiringAccess() }
            }
            .disabled(
                model.isBusy
                    || model.isPrewarmingSourceThumbnails
                    || model.sourceAccessAuthorizationTargetCount == 0
            )
            .persistentHelp("按来源依次显示系统授权窗口；取消任意一次会停止后续来源。")

            Button("依次更新全部文件夹回收权限（\(model.sourceMutationAuthorizationTargetCount)）…") {
                Task { await model.refreshAllFolderMutationAuthorizations() }
            }
            .disabled(
                model.isBusy
                    || model.isPrewarmingSourceThumbnails
                    || model.sourceMutationAuthorizationTargetCount == 0
            )
            .persistentHelp("按文件夹依次确认写入授权；只用于明确的回收或恢复，不会立即修改照片。")

            if model.canRequestPhotosLibraryWriteAuthorization,
               let photosSource = model.sources.first(where: {
                   $0.kind == .photos && $0.state == .active
               })
            {
                Button("请求 Apple Photos 写入权限…") {
                    Task {
                        await model.requestPhotosLibraryWriteAuthorization(for: photosSource.id)
                    }
                }
                .disabled(model.isBusy || model.isPrewarmingSourceThumbnails)
                .persistentHelp("Apple Photos 权限由系统图库统一管理，只需请求一次。")
            }
        }

        Divider()

        Text("删除来源仍需逐个确认")
            .foregroundStyle(.secondary)
    }

    private func tagGroupHeader(
        _ section: LibraryTagGroupSection,
        surface: LibraryTagReorderSurface
    ) -> some View {
        let isCollapsed = model.isTagGroupCollapsed(section.group.id)
        return HStack(spacing: 4) {
            Button {
                model.toggleTagGroupCollapsed(section.group.id)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 10)
                    Text(section.group.displayName)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .textCase(nil)
                    if !section.tags.isEmpty {
                        Text("\(section.tags.count)")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .simultaneousGesture(
                tagGroupReorderGesture(groupID: section.group.id, surface: surface)
            )
            .persistentHelp(
                isCollapsed
                    ? "展开“\(section.group.displayName)”分组；拖拽标题可调整分组顺序。"
                    : "折叠“\(section.group.displayName)”分组；拖拽标题可调整分组顺序。"
            )

            Menu {
                tagGroupActionItems(section)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.caption2.weight(.semibold))
                    .frame(width: 18, height: 18)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel("“\(section.group.displayName)”分组操作")
            .persistentHelp(
                section.group.isSystem
                    ? "重命名或移动这个内置标签分组。"
                    : "重命名、移动或删除这个标签分组。"
            )
        }
        .contentShape(Rectangle())
        .contextMenu {
            tagGroupActionItems(section)
        }
    }

    @ViewBuilder
    private func tagGroupActionItems(_ section: LibraryTagGroupSection) -> some View {
        let sections = model.tagGroupSections
        let groupIndex = sections.firstIndex(where: { $0.group.id == section.group.id })

        Button("重命名分组…") {
            renamedTagGroupName = section.group.displayName
            tagGroupPendingRename = section.group
        }
        .persistentHelp("打开重命名窗口；内置分组也可以修改显示名称。")

        Divider()

        Button("上移分组") {
            Task { _ = await model.moveTagGroup(section.group.id, by: -1) }
        }
        .disabled(groupIndex == nil || groupIndex == sections.startIndex)
        .persistentHelp("将这个分组向上移动一位并保存顺序。")

        Button("下移分组") {
            Task { _ = await model.moveTagGroup(section.group.id, by: 1) }
        }
        .disabled(groupIndex == nil || groupIndex == sections.index(before: sections.endIndex))
        .persistentHelp("将这个分组向下移动一位并保存顺序。")

        if !section.group.isSystem {
            Divider()
            Button("删除分组", role: .destructive) {
                tagGroupPendingDelete = section.group
            }
            .persistentHelp("打开删除确认；组内标签会移到默认兜底分组。")
        }
    }

    private func sourceReorderGesture(for sourceID: UUID) -> some Gesture {
        DragGesture(
            minimumDistance: 12,
            coordinateSpace: .local
        )
        .onChanged { value in
            let orderedSources = model.orderedSources
            let visibleFrames = sourceRowFrames.values.sorted { $0.minY < $1.minY }
            guard visibleFrames.count == orderedSources.count else { return }
            guard let sourceOffset = orderedSources.firstIndex(where: { $0.id == sourceID })
            else { return }
            draggedSourceID = sourceID
            sourceInsertionOffset = LibrarySourceReorderLayout.destinationOffset(
                pointerY: visibleFrames[sourceOffset].minY + value.location.y,
                rowFrames: visibleFrames
            )
        }
        .onEnded { value in
            defer {
                draggedSourceID = nil
                sourceInsertionOffset = nil
            }
            let orderedSources = model.orderedSources
            guard let move = LibrarySourceReorderLayout.moveRequest(
                sourceID: sourceID,
                localPointerY: value.location.y,
                sourceIDs: orderedSources.map(\.id),
                rowFrames: Array(sourceRowFrames.values)
            ) else { return }
            model.moveSources(
                fromOffsets: IndexSet(integer: move.sourceOffset),
                toOffset: move.destinationOffset
            )
        }
    }

    private func tagGroupReorderGesture(
        groupID: UUID,
        surface: LibraryTagReorderSurface
    ) -> some Gesture {
        DragGesture(
            minimumDistance: 12,
            coordinateSpace: .local
        )
        .onChanged { value in
            let sections = model.tagGroupSections
            let frames = groupContainerFrames(for: surface)
            let visibleFrames = frames.values.sorted { $0.minY < $1.minY }
            guard visibleFrames.count == sections.count,
                  let sourceOffset = sections.firstIndex(where: { $0.group.id == groupID })
            else { return }
            draggedReorderingTagGroupID = groupID
            activeTagGroupReorderSurface = surface
            tagGroupInsertionOffset = LibrarySourceReorderLayout.destinationOffset(
                pointerY: visibleFrames[sourceOffset].minY + value.location.y,
                rowFrames: visibleFrames
            )
        }
        .onEnded { value in
            defer {
                draggedReorderingTagGroupID = nil
                activeTagGroupReorderSurface = nil
                tagGroupInsertionOffset = nil
            }
            let sections = model.tagGroupSections
            let frames = groupContainerFrames(for: surface)
            guard let move = LibrarySourceReorderLayout.moveRequest(
                sourceID: groupID,
                localPointerY: value.location.y,
                sourceIDs: sections.map(\.group.id),
                rowFrames: Array(frames.values)
            ) else { return }
            Task {
                _ = await model.moveTagGroups(
                    fromOffsets: IndexSet(integer: move.sourceOffset),
                    toOffset: move.destinationOffset
                )
            }
        }
    }

    private func tagReorderGesture(
        tagID: UUID,
        groupID: UUID,
        tagIDs: [UUID],
        surface: LibraryTagReorderSurface
    ) -> some Gesture {
        DragGesture(
            minimumDistance: 12,
            coordinateSpace: .local
        )
        .onChanged { value in
            guard let pointer = tagReorderPointer(
                tagID: tagID,
                location: value.location,
                surface: surface
            ) else {
                return
            }
            draggedTagID = tagID
            draggedTagGroupID = groupID
            activeTagReorderSurface = surface
            let containers = groupContainerFrames(for: surface)
            let frames = chipFrames(for: surface)
            if let targetGroupID = LibraryTagReorderLayout.targetGroupID(
                pointer: pointer,
                groupFrames: containers
            ) {
                tagDropTargetGroupID = targetGroupID
                if targetGroupID != groupID {
                    tagInsertionGroupID = nil
                    tagInsertionOffset = nil
                    return
                }
            }
            let visibleTagIDs = tagIDs.filter { frames[$0] != nil }
            guard visibleTagIDs.count == tagIDs.count else { return }
            tagInsertionGroupID = groupID
            tagInsertionOffset = LibraryTagReorderLayout.destinationOffset(
                pointer: pointer,
                tagIDs: tagIDs,
                frames: frames
            )
        }
        .onEnded { value in
            defer {
                draggedTagID = nil
                draggedTagGroupID = nil
                activeTagReorderSurface = nil
                tagInsertionOffset = nil
                tagInsertionGroupID = nil
                tagDropTargetGroupID = nil
            }
            guard let pointer = tagReorderPointer(
                tagID: tagID,
                location: value.location,
                surface: surface
            ) else {
                return
            }
            let containers = groupContainerFrames(for: surface)
            let frames = chipFrames(for: surface)
            if let targetGroupID = LibraryTagReorderLayout.targetGroupID(
                pointer: pointer,
                groupFrames: containers
            ), targetGroupID != groupID {
                _ = model.acceptAndEnqueueMoveTag(tagID, toGroupID: targetGroupID)
                return
            }
            guard let move = LibraryTagReorderLayout.moveRequest(
                tagID: tagID,
                pointer: pointer,
                tagIDs: tagIDs,
                frames: frames
            ) else { return }
            model.moveTags(
                in: groupID,
                fromOffsets: IndexSet(integer: move.sourceOffset),
                toOffset: move.destinationOffset
            )
        }
    }

    private func chipFrames(for surface: LibraryTagReorderSurface) -> [UUID: CGRect] {
        switch surface {
        case .sidebar: tagChipFrames
        case .inspector: inspectorTagChipFrames
        }
    }

    private func groupContainerFrames(for surface: LibraryTagReorderSurface) -> [UUID: CGRect] {
        switch surface {
        case .sidebar: tagGroupContainerFrames
        case .inspector: inspectorTagGroupContainerFrames
        }
    }

    private func tagReorderPointer(
        tagID: UUID,
        location: CGPoint,
        surface: LibraryTagReorderSurface
    ) -> CGPoint? {
        guard let sourceFrame = chipFrames(for: surface)[tagID] else { return nil }
        return CGPoint(
            x: sourceFrame.minX + location.x,
            y: sourceFrame.minY + location.y
        )
    }

    @ViewBuilder
    private func tagGroupInsertionIndicator(
        for groupID: UUID,
        sections: [LibraryTagGroupSection],
        surface: LibraryTagReorderSurface
    ) -> some View {
        if activeTagGroupReorderSurface == surface,
           let insertionOffset = tagGroupInsertionOffset,
           let groupIndex = sections.firstIndex(where: { $0.group.id == groupID })
        {
            VStack(spacing: 0) {
                if insertionOffset == groupIndex {
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(height: 3)
                }
                Spacer(minLength: 0)
                if groupIndex == sections.count - 1,
                   insertionOffset == sections.count
                {
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(height: 3)
                }
            }
            .padding(.horizontal, 4)
            .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private func tagInsertionIndicator(
        for tagID: UUID,
        in section: LibraryTagGroupSection,
        surface: LibraryTagReorderSurface
    ) -> some View {
        if activeTagReorderSurface == surface,
           draggedTagGroupID == section.group.id,
           tagInsertionGroupID == section.group.id,
           let insertionOffset = tagInsertionOffset,
           let tagIndex = section.tags.firstIndex(where: { $0.id == tagID })
        {
            if insertionOffset == tagIndex {
                HStack(spacing: 0) {
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: 3)
                    Spacer(minLength: 0)
                }
                .allowsHitTesting(false)
            } else if tagIndex == section.tags.count - 1,
                      insertionOffset == section.tags.count
            {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: 3)
                }
                .allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder
    private func sourceInsertionIndicator(
        for sourceID: UUID,
        orderedSources: [LibrarySourceSummary]
    ) -> some View {
        if let sourceIndex = orderedSources.firstIndex(where: { $0.id == sourceID }) {
            if sourceInsertionOffset == sourceIndex {
                VStack(spacing: 0) {
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(height: 3)
                    Spacer(minLength: 0)
                }
                .allowsHitTesting(false)
            } else if sourceIndex == orderedSources.count - 1,
                      sourceInsertionOffset == orderedSources.count
            {
                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(height: 3)
                }
                .allowsHitTesting(false)
            }
        }
    }

    private func tagRow(_ tag: TagListItem) -> some View {
        let isIncluded = model.isTagFilterIncluded(tag.id)
        let isExcluded = model.isTagFilterExcluded(tag.id)
        let usesIntersection = isIncluded && model.tagMatchMode == .all

        return HStack(spacing: 2) {
            HStack(spacing: 5) {
                Label {
                    Text(tag.displayName)
                        .lineLimit(1)
                } icon: {
                    Image(systemName: isExcluded ? "tag.slash" : "tag")
                }
                if isIncluded {
                    if usesIntersection {
                        Text("∩")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                    } else {
                        Image(systemName: "checkmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                } else if isExcluded {
                    Image(systemName: "minus.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .frame(maxWidth: 180, alignment: .leading)
            .fixedSize(horizontal: true, vertical: false)
            .contentShape(Rectangle())
            .background {
                if isIncluded {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(
                            usesIntersection
                                ? Color.orange.opacity(0.18)
                                : Color.accentColor.opacity(0.18)
                        )
                } else if isExcluded {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.red.opacity(0.12))
                } else {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color(nsColor: .controlBackgroundColor).opacity(0.75))
                }
            }
            .foregroundStyle(isExcluded ? Color.red : Color.primary)
            .onTapGesture {
                let flags = NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask)
                Task {
                    if flags.contains(.command), flags.contains(.option) {
                        await model.toggleExcludedTagFilter(tag.id)
                    } else if flags.contains(.command) {
                        await model.toggleIncludedTagFilter(tag.id, matchMode: .all)
                    } else {
                        await model.toggleIncludedTagFilter(tag.id, matchMode: .any)
                    }
                }
            }
            .background {
                LibraryRightClickCatcher(enabled: true) {
                    Task { await model.toggleExcludedTagFilter(tag.id) }
                }
            }
            .persistentHelp(
                isExcluded
                    ? "非筛选；右键取消排除；拖拽可调整顺序"
                    : isIncluded
                        ? (usesIntersection
                            ? "且筛选；左键切换“或”；右键改为“非”；拖拽可调整顺序"
                            : "或筛选；⌘左键改为“且”；右键改为“非”；拖拽可调整顺序")
                        : "左键加入“或”；⌘左键加入“且”；右键加入“非”；拖拽可调整顺序"
            )
            .accessibilityLabel(tag.displayName)
            .accessibilityValue(
                isExcluded
                    ? "非筛选"
                    : isIncluded
                        ? (usesIntersection ? "且筛选" : "或筛选")
                        : "未筛选"
            )
            .accessibilityHint("左键切换包含筛选，右键切换非筛选。")

            Menu {
                TimeStoryCreationButton(tag: tag) { selectedTag in
                    openStoryWorkspace(selectedTag)
                }

                Divider()

                Button("仅筛选此标签") {
                    Task { await model.filterToSingleIncludedTag(tag.id) }
                }
                .persistentHelp("清除其他标签条件，只显示符合“\(tag.displayName)”的照片。")
                Button(isExcluded ? "取消排除此标签" : "排除此标签") {
                    Task { await model.toggleExcludedTagFilter(tag.id) }
                }
                .persistentHelp("切换是否在当前筛选中排除带有“\(tag.displayName)”的照片。")
                Button("重命名…") {
                    renamedTagName = tag.displayName
                    tagPendingRename = tag
                }
                .persistentHelp("打开重命名窗口，修改这个标签的显示名称。")

                Divider()

                Button("归档标签", role: .destructive) {
                    tagPendingArchive = tag
                }
                .persistentHelp("打开归档确认；标签会隐藏，但人工决定和历史会保留。")
            } label: {
                Image(systemName: "ellipsis")
                    .font(.caption.weight(.semibold))
                    .frame(width: 20, height: 28)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel("管理标签“\(tag.displayName)”")
            .persistentHelp("打开“\(tag.displayName)”的筛选、重命名和归档操作。")
        }
    }

    private func sourceRow(_ source: LibrarySourceSummary) -> some View {
        HStack(spacing: 8) {
            Label(
                source.isPhoneImport ? "\(source.displayName) · 已导入 Mac" : source.displayName,
                systemImage: source.isPhoneImport ? "iphone.gen3" : (source.kind == .photos ? "photo.on.rectangle" : sourceIcon(source.state))
            )
                .lineLimit(1)
            Spacer(minLength: 4)
            if let status = source.kind == .photos && source.state == .unavailable
                ? "历史"
                : sourceStatusText(source.state)
            {
                Text(status)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("librarySource-\(source.id.uuidString)")
        .persistentHelp(source.isPhoneImport
            ? "浏览已导入 Mac 的照片、视频和相簿，无需连接手机；原件只读。"
            : sourceHelpText(source.state) + "；拖拽可调整来源顺序")
        .contextMenu {
            if source.kind == .folder {
                Button(source.isPhoneImport ? "从此 iPhone 继续导入…" : "添加媒体…") {
                    mediaImportSource = source
                }
                .disabled(model.isBusy || source.state != .active)
            }
            Button("在图库中查看") {
                selection = .source(source.id)
            }
            .persistentHelp("切换图库，只显示“\(source.displayName)”来源中的照片。")
            if !source.isPhoneImport {
            Button(source.kind == .photos ? "立即同步" : "立即重扫") {
                selection = .source(source.id)
                Task {
                    await model.selectSource(source.id)
                    if source.kind == .photos {
                        await model.syncPhotosLibrary(sourceID: source.id)
                    } else {
                        await model.rescan()
                    }
                }
            }
            .disabled(model.isBusy || source.state != .active)
            .persistentHelp(
                source.kind == .photos
                    ? "同步“\(source.displayName)”的最新 Apple Photos 变化。"
                    : "重新扫描“\(source.displayName)”并更新照片索引。"
            )

            }

            Button("预热缩略图缓存") {
                model.prewarmSourceThumbnails(sourceID: source.id)
            }
            .disabled(
                model.isPrewarmingSourceThumbnails
                    || source.state == .disabled
                    || source.state == .authorizationRequired
            )
            .persistentHelp("检查并补齐这个来源的网格缩略图；已有缓存直接复用，不可处理项目会跳过。")

            Button("专门用于原比例的缓存") {
                model.prewarmSourceOriginalAspectThumbnails(sourceID: source.id)
            }
            .disabled(
                model.isPrewarmingSourceThumbnails
                    || source.state == .disabled
                    || source.state == .authorizationRequired
            )
            .persistentHelp(
                "检查并补齐这个来源的原比例网格缓存；已有缓存直接复用，不可处理项目会跳过。"
            )

            if source.kind == .photos && source.state == .active {
                Button("完整修复扫描…") {
                    photosSourcePendingFullRepair = source
                }
                .disabled(model.isBusy)
                .persistentHelp("打开确认窗口，重新扫描整个 Apple Photos 图库并修复缺失状态。")

                Button("请求照片写入权限…") {
                    Task { await model.requestPhotosLibraryWriteAuthorization(for: source.id) }
                }
                .disabled(model.isBusy)
                .persistentHelp(
                    "仅在移入回收站提示需要照片写入权限或未能移入「最近删除」时使用；会请求系统照片库读写授权。"
                )
            }

            if source.kind == .photos && source.state == .unavailable {
                Button("连接当前系统图库…") {
                    photosSourcePendingRebind = source
                }
                .disabled(model.isBusy)
                .persistentHelp("保留旧图库历史，并把当前系统照片图库连接为新来源。")
            } else if !source.isPhoneImport {
                Button(source.kind == .photos && source.state == .disabled ? "重新启用…" : "重新授权…") {
                    if source.kind == .photos && source.state == .disabled {
                        photosSourcePendingReactivation = source
                    } else {
                        Task { await model.reauthorizeSource(source.id) }
                    }
                }
                .disabled(
                    model.isBusy ||
                    (source.kind == .folder && source.state != .unavailable && source.state != .authorizationRequired) ||
                    (source.kind == .photos && source.state != .authorizationRequired && source.state != .disabled)
                )
                .persistentHelp(
                    source.kind == .photos && source.state == .disabled
                        ? "打开确认窗口；只有确认后才会重新启用这个 Apple Photos 来源并恢复同步。"
                        : source.kind == .photos
                        ? "重新请求 Apple Photos 权限并恢复同步。"
                        : "重新选择文件夹，恢复这个来源的访问授权。"
                )
            }

            if source.kind == .folder && source.state == .active && !source.isPhoneImport {
                Button("更新回收权限…") {
                    Task { await model.refreshFolderMutationAuthorization(source.id) }
                }
                .disabled(model.isBusy)
                .persistentHelp(
                    "仅在删除或恢复提示已有来源权限不可用时使用；由您明确选择原文件夹更新权限。"
                )
            }

            Divider()

            if source.kind == .photos && source.state == .active {
                Button("停用来源…", role: .destructive) {
                    sourcePendingDisable = source
                }
                .disabled(model.isBusy)
                .persistentHelp("停止自动同步并保留 ImageAll 中的索引、标签与缓存；不会修改 Apple Photos 原图。")
            }

            Button("删除来源…", role: .destructive) {
                sourcePendingDeletion = source
            }
            .disabled(model.isBusy || source.isPhoneImport)
            .persistentHelp("从 ImageAll 删除来源及其照片记录、预览和原图缓存；不会修改或删除原照片。")
        }
    }

    private func sourceNavigationRow(
        _ source: LibrarySourceSummary,
        orderedSources: [LibrarySourceSummary]
    ) -> some View {
        sourceRow(source)
            .frame(
                maxWidth: .infinity,
                minHeight: Self.sourceDropRowHeight,
                maxHeight: Self.sourceDropRowHeight,
                alignment: .leading
            )
            .contentShape(Rectangle())
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: LibrarySourceRowFramePreferenceKey.self,
                        value: [
                            source.id: proxy.frame(in: .named(Self.sourceReorderCoordinateSpace)),
                        ]
                    )
                }
            }
            .overlay {
                sourceInsertionIndicator(for: source.id, orderedSources: orderedSources)
            }
            .opacity(draggedSourceID == source.id ? 0.55 : 1)
            .simultaneousGesture(sourceReorderGesture(for: source.id))
    }

    private func sourceExpansionBinding(for sourceID: UUID) -> Binding<Bool> {
        Binding(
            get: { expandedSourceIDs.contains(sourceID) },
            set: { isExpanded in
                if isExpanded {
                    expandedSourceIDs.insert(sourceID)
                    Task {
                        await model.loadSourceFolderChildren(
                            sourceID: sourceID,
                            parentRelativePath: nil
                        )
                    }
                } else {
                    expandedSourceIDs.remove(sourceID)
                }
            }
        )
    }

    private func expandFolderAncestors(_ scope: AssetFolderScope) {
        expandedSourceIDs.insert(scope.sourceID)
        var components = scope.relativePath.split(separator: "/").map(String.init)
        while components.count > 1 {
            components.removeLast()
            expandedFolderScopes.insert(
                AssetFolderScope(
                    sourceID: scope.sourceID,
                    relativePath: components.joined(separator: "/")
                )
            )
        }
        Task { await loadFolderAncestorBranches(scope) }
    }

    private func loadFolderAncestorBranches(_ scope: AssetFolderScope) async {
        await model.loadSourceFolderChildren(
            sourceID: scope.sourceID,
            parentRelativePath: nil
        )
        let components = scope.relativePath.split(separator: "/").map(String.init)
        guard components.count > 1 else { return }
        var parentComponents: [String] = []
        for component in components.dropLast() {
            parentComponents.append(component)
            await model.loadSourceFolderChildren(
                sourceID: scope.sourceID,
                parentRelativePath: parentComponents.joined(separator: "/")
            )
        }
    }

    private func openStoryWorkspace(_ tag: TagListItem) {
        if storyWorkspaces[tag.id] == nil {
            storyWorkspaces[tag.id] = model.makeTimeStoryWorkspaceModel(for: tag)
        }
        timeStoryTag = tag
        selection = .timeStory
    }

    private var storyWorkspaceContent: some View {
        VStack(spacing: 0) {
            HStack {
                Label("时光故事", systemImage: "film.stack").font(.headline)
                if timeStoryTag != nil {
                    Button("返回首页", systemImage: "square.grid.2x2") { timeStoryTag = nil }
                        .accessibilityIdentifier("timeStoryHomeButton")
                }
                Button { showStorySubjectPicker.toggle() } label: {
                    HStack(spacing: 6) {
                        Text(timeStoryTag?.displayName ?? "选择故事主体")
                        Image(systemName: "chevron.down").font(.caption2)
                    }
                }
                .accessibilityIdentifier("timeStorySubjectPicker")
                .popover(isPresented: $showStorySubjectPicker, arrowEdge: .bottom) {
                    StorySubjectPicker(
                        sections: model.tagGroupSections,
                        selectedID: timeStoryTag?.id,
                        isCollapsed: model.isTagGroupCollapsed,
                        toggleCollapsed: model.toggleTagGroupCollapsed,
                        onSelect: { tag in
                            showStorySubjectPicker = false
                            if pendingStoryHomeTemplate != nil, storyWorkspaces[tag.id]?.isInputLocked == true {
                                storyHomeError = "这个主体仍有任务进行中，暂不能套用模板。请稍后重试。"
                                return
                            }
                            openStoryWorkspace(tag)
                            if let template = pendingStoryHomeTemplate {
                                storyWorkspaces[tag.id]?.selectHomeStyle(template)
                                pendingStoryHomeTemplate = nil
                            }
                        }
                    )
                }
                Spacer()
                Text("草稿在切换模块时保留 · 保存后可再次打开")
                    .font(.caption).foregroundStyle(.secondary)
            }.padding(12)
            Divider()
            if let tag = timeStoryTag, let story = storyWorkspaces[tag.id] {
                TimeStoryWorkspaceView(model: story).id(tag.id)
            } else {
                TimeStoryHomeView(
                    projects: storyHomeProjects, templates: storyHomeTemplates,
                    drafts: storyWorkspaces.values.compactMap { $0.project },
                    isLoading: storyHomeLoading, error: storyHomeError,
                    pendingTemplate: pendingStoryHomeTemplate,
                    onCreate: { pendingStoryHomeTemplate = nil; showStorySubjectPicker = true },
                    onOpen: { saved in Task { await openStoryHomeProject(saved) } },
                    onResume: { draft in
                        timeStoryTag = TagListItem(id: draft.subjectTagID, displayName: draft.subjectTagDisplayName, state: .active)
                    },
                    onTemplate: { template in pendingStoryHomeTemplate = template; showStorySubjectPicker = true },
                    onRefresh: { Task { await refreshStoryHome() } }
                )
                .task { await refreshStoryHome() }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func refreshStoryHome() async {
        storyHomeLoading = true
        defer { storyHomeLoading = false }
        do {
            (storyHomeProjects, storyHomeTemplates) = try await model.loadTimeStoryHome()
            storyHomeError = nil
        } catch { storyHomeError = error.localizedDescription }
    }

    private func openStoryHomeProject(_ saved: TimeStoryProjectSummary) async {
        guard !storyHomeLoading else { return }
        storyHomeLoading = true
        defer { storyHomeLoading = false }
        let tag = TagListItem(id: saved.subjectTagID, displayName: saved.subjectTagDisplayName, state: .active)
        guard let workspace = storyWorkspaces[tag.id] ?? model.makeTimeStoryWorkspaceModel(for: tag) else {
            storyHomeError = "故事工作区暂不可用。"; return
        }
        if workspace.project?.id != saved.id {
            guard !workspace.isInputLocked else {
                storyHomeError = "这个主体仍有任务进行中，请从当前草稿入口继续。"; return
            }
            await workspace.openSavedProject(saved.id)
        }
        guard workspace.project?.id == saved.id else { storyHomeError = workspace.message; return }
        storyWorkspaces[tag.id] = workspace
        timeStoryTag = tag
    }

    @ViewBuilder
    private var libraryContent: some View {
        VStack(spacing: 0) {
            if let scope = model.worldMapGalleryScope {
                worldMapGalleryBanner(scope)
            } else {
                mediaKindTabs
            }
            if selection == .untagged {
                untaggedSourceScopeBar
            }
            if !model.folderBreadcrumb.isEmpty {
                Divider()
                folderBreadcrumbBar
            }
            Divider()
            libraryContentBody
        }
    }

    private var folderBreadcrumbBar: some View {
        let breadcrumbs = model.folderBreadcrumb
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(breadcrumbs.enumerated()), id: \.element.id) { index, item in
                    if index > 0 {
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Button(item.title) {
                        if let relativePath = item.relativePath {
                            let scope = AssetFolderScope(
                                sourceID: item.sourceID,
                                relativePath: relativePath
                            )
                            selection = .folder(scope)
                            expandFolderAncestors(scope)
                        } else {
                            selection = .source(item.sourceID)
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.callout.weight(index == breadcrumbs.count - 1 ? .semibold : .regular))
                    .foregroundStyle(index == breadcrumbs.count - 1 ? .primary : Color.accentColor)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("当前文件夹路径")
        .accessibilityIdentifier("libraryFolderBreadcrumb")
    }

    private func worldMapGalleryBanner(_ scope: WorldMapGalleryScope) -> some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(Color(red: 0.576, green: 0.749, blue: 0.816).opacity(0.22))
                Image(systemName: "mappin.and.ellipse")
                    .foregroundStyle(Color(red: 0.365, green: 0.530, blue: 0.580))
            }
            .frame(width: 34, height: 34)

            VStack(alignment: .leading, spacing: 2) {
                Text(scope.displayName)
                    .font(.callout.weight(.semibold))
                Text("地图精确地点范围 · \(model.worldMapGalleryScope?.selectionQuery.effectiveMediaScope.title ?? scope.selectionQuery.effectiveMediaScope.title)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 16)
            Button("返回地图") {
                selection = .worldMap
            }
            .buttonStyle(.borderedProminent)
            .tint(Color(red: 0.590, green: 0.690, blue: 0.625))
            .persistentHelp("回到原来的地图镜头和媒体范围。")
            Button("离开地点范围") {
                worldMapGalleryScope = nil
                selection = .all
            }
            .buttonStyle(.bordered)
            .persistentHelp("清除地点范围，恢复当前媒体图库。")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(red: 0.957, green: 0.945, blue: 0.922))
        .accessibilityIdentifier("worldMapGalleryScopeBanner")
    }

    @ViewBuilder
    private var mediaKindTabs: some View {
        if model.worldMapGalleryScope?.selectionQuery.effectiveMediaScope == .all {
            HStack {
                Label("照片与视频", systemImage: "photo.stack")
                Button("仅照片") { Task { await model.setMediaKind(.image) } }
                Button("仅视频") { Task { await model.setMediaKind(.video) } }
            }
        } else {
        MediaKindWorkspaceTabs(
            selection: model.selectedMediaKind,
            accessibilityIdentifier: "libraryMediaKindTabs",
            help: "在当前入口内切换照片和视频；两个页面的数据和选择严格隔离。"
        ) { mediaKind in
            Task { await model.setMediaKind(mediaKind) }
        }
        }
    }

    private var untaggedSourceScopeBar: some View {
        HStack(spacing: 10) {
            Label("无标签范围", systemImage: "externaldrive")
                .font(.callout.weight(.medium))
            Picker(
                "来源",
                selection: Binding<UUID?>(
                    get: { model.selectedBrowsingSourceID },
                    set: { sourceID in
                        Task { await model.selectSource(sourceID) }
                    }
                )
            ) {
                Label("全部来源", systemImage: "square.stack.3d.up")
                    .tag(Optional<UUID>.none)
                Divider()
                ForEach(model.orderedSources) { source in
                    Label(
                        source.displayName,
                        systemImage: source.kind == .photos ? "photo.stack" : "folder"
                    )
                    .tag(Optional(source.id))
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .disabled(model.sources.isEmpty)
            .accessibilityIdentifier("untaggedSourcePicker")
            .accessibilityLabel("无标签\(model.selectedMediaKind.displayName)来源")
            .accessibilityValue(model.selectedBrowsingSourceTitle)
            .persistentHelp("选择只查看某个来源中的无标签项目，或恢复查看全部来源。")

            Text("只显示所选来源中尚未确认任何标签的\(model.selectedMediaKind.displayName)。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 8)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
    }

    private var sourceOnboarding: GallerySourceOnboardingView {
        let onOpenPhoneImport = selectPhoneImportSettings.map { selectTab in
            { () -> Void in
                selectTab()
                openSettings()
            }
        }
        return GallerySourceOnboardingView(
            model: model,
            onConnectPhotos: { showPhotosConnectionExplanation = true },
            onOpenPhoneImport: onOpenPhoneImport
        )
    }

    private var showsSourceOnboarding: Bool {
        (selection == .all || selection == nil) && model.showsSourceOnboardingInGrid
            // The search field changes before the model's debounced query does.
            && TagNameNormalizer.trimUnicodeWhiteSpace(searchText).isEmpty
    }

    @ViewBuilder
    private var libraryContentBody: some View {
        switch model.phase {
        case .loading:
            ProgressView("正在打开图库…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .scanning:
            ProgressView("正在扫描照片…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .empty:
            if showsSourceOnboarding {
                sourceOnboarding
            } else {
                ContentUnavailableView("当前范围没有媒体", systemImage: "photo.stack")
            }
        case .content:
            if case .overview = model.reviewMode {
                ReviewOverviewView(
                    model: model,
                    onOpenQueue: { tagID, name in
                        Task { await model.enterReviewQueue(tagID: tagID, displayName: name) }
                    },
                    onBack: {
                        selection = .all
                    }
                )
            } else if case let .tagQueue(tagID, displayName) = model.reviewMode {
                if model.isSinglePhotoPresented,
                   let assetID = model.primarySelectedAssetID,
                   let item = model.reviewQueueItems.first(where: {
                       if let selectedReviewItemID = model.selectedReviewItemID {
                           return $0.id == selectedReviewItemID
                       }
                       return $0.assetID == assetID
                   })
                {
                    SinglePhotoReviewView(
                        item: item,
                        model: model,
                        onDelete: { showSelectedAssetDeleteConfirmation = true }
                    )
                        .onAppear { contentFocused = true }
                } else {
                    ReviewQueueContentView(
                        model: model,
                        tagID: tagID,
                        displayName: displayName,
                        contentFocused: $contentFocused
                    )
                }
            } else if model.items.isEmpty, let scope = model.worldMapGalleryScope {
                ContentUnavailableView {
                    Label("这座照片塔暂时没有可浏览照片", systemImage: "photo.on.rectangle.angled")
                } description: {
                    Text("“\(scope.displayName)”的索引可能刚刚变化；返回地图可重新选择照片塔。")
                } actions: {
                    Button("返回照片世界") {
                        selection = .worldMap
                    }
                    .buttonStyle(.borderedProminent)
                    Button("查看全部照片") {
                        worldMapGalleryScope = nil
                        selection = .all
                    }
                    .buttonStyle(.bordered)
                }
            } else if model.items.isEmpty {
                if showsSourceOnboarding {
                    sourceOnboarding
                } else if selection == .untagged {
                    ContentUnavailableView {
                        Label(
                            "当前范围没有无标签\(model.selectedMediaKind.displayName)",
                            systemImage: "tag.slash"
                        )
                    } description: {
                        Text("当前范围：\(model.selectedBrowsingSourceTitle)。可在上方切换来源。")
                    } actions: {
                        if model.selectedBrowsingSourceID != nil {
                            Button("查看全部来源") {
                                Task { await model.selectSource(nil) }
                            }
                            .buttonStyle(.borderedProminent)
                            .persistentHelp("保留无标签条件，恢复查看全部来源。")
                        }
                    }
                } else if model.hasAssetPropertyFilters {
                    ContentUnavailableView {
                            Label(
                                "没有符合筛选的\(model.selectedMediaKind.displayName)",
                                systemImage: "line.3.horizontal.decrease.circle"
                            )
                    } description: {
                        Text("请调整可用状态或文件格式筛选。")
                    } actions: {
                        Button("清除状态和格式筛选") {
                            Task { await model.clearAssetPropertyFilters() }
                        }
                        .persistentHelp("清除可用状态和文件格式条件，恢复显示当前范围内的全部照片。")
                    }
                } else if model.sources.isEmpty {
                    ContentUnavailableView("当前范围没有媒体", systemImage: "photo.stack")
                } else {
                    if model.selectedSourceIsPhotos {
                        if let unavailableSource = model.selectedUnavailablePhotosSource {
                            ContentUnavailableView {
                                Label("系统照片图库已更换", systemImage: "photo.badge.exclamationmark")
                            } description: {
                                Text("旧来源的索引、人工标签和历史仍保留。确认后可为当前系统照片图库创建一个新的来源。")
                            } actions: {
                                Button("保留历史并连接当前图库…") {
                                    photosSourcePendingRebind = unavailableSource
                                }
                                .persistentHelp("保留旧图库的索引与标签，并连接当前系统照片图库为新来源。")
                            }
                        } else if model.selectedPhotosSourceNeedsAuthorization || model.notice == .photosAuthorizationRequired {
                            ContentUnavailableView {
                                Label("需要照片访问权限", systemImage: "lock.trianglebadge.exclamationmark")
                            } description: {
                                Text("请允许 ImageAll 访问照片。Debug App 重新构建后，macOS 可能要求再次授权。")
                            }                             actions: {
                                Button("重新检查并同步") {
                                    Task {
                                        if let photosSource = model.sources.first(where: { $0.kind == .photos }) {
                                            await model.reauthorizeSource(photosSource.id)
                                        } else {
                                            await model.connectPhotos()
                                        }
                                    }
                                }
                                .persistentHelp("重新请求或检查照片权限，并同步当前系统照片图库。")
                                Button("打开照片权限设置…") {
                                    openPhotosPrivacySettings()
                                }
                                .persistentHelp("打开 macOS 的照片隐私设置，以便调整 ImageAll 的访问权限。")
                            }
                        } else {
                            ContentUnavailableView {
                                Label("系统照片图库中没有可访问的照片", systemImage: "photo.on.rectangle")
                            } description: {
                                Text("ImageAll 只能读取 Mac 的系统照片图库。如果 Photos 当前打开的是另一个图库，请先在 Photos > 设置 > 通用中确认系统照片图库。更改系统图库可能影响 iCloud Photos。")
                            }                             actions: {
                                Button("立即同步") {
                                    Task {
                                        if let photosSource = model.sources.first(where: {
                                            $0.kind == .photos && $0.state == .active
                                        }) {
                                            await model.syncPhotosLibrary(sourceID: photosSource.id)
                                        } else {
                                            await model.connectPhotos()
                                        }
                                    }
                                }
                                .persistentHelp("立即同步当前系统照片图库，更新照片索引和可用状态。")
                            }
                        }
                    } else {
                        ContentUnavailableView {
                            Label(
                                "没有支持的\(model.selectedMediaKind.displayName)",
                                systemImage: model.selectedMediaKind.systemImage
                            )
                        } description: {
                            if model.selectedMediaKind == .image {
                                Text("支持常用静态图片、RAW、SVG，以及 PDF 兼容 AI 图像；PDF 文档不会进入图库。")
                            } else {
                                Text("支持系统可读取的 MOV、MP4、M4V 等视频；视频以代表缩略图显示。")
                            }
                        } actions: {
                            Button("立即重扫") {
                                Task { await model.rescan() }
                            }
                            .persistentHelp("重新扫描当前文件夹来源，寻找支持的媒体并更新索引。")
                        }
                    }
                }
            } else {
                if model.isSinglePhotoPresented,
                   let assetID = model.primarySelectedAssetID,
                   let item = model.items.first(where: { $0.assetID == assetID })
                {
                    SinglePhotoView(
                        item: item,
                        model: model,
                        onDelete: { showSelectedAssetDeleteConfirmation = true }
                    )
                        .onAppear { contentFocused = true }
                } else {
                    VStack(spacing: 0) {
                        if model.hasActiveTagFilters, let summary = model.tagFilterSummaryText() {
                            tagFilterSummaryBar(summary)
                        }
                        assetGrid
                    }
                }
            }
        case let .failed(error):
            if error == .connectionFailed && showsSourceOnboarding {
                sourceOnboarding
            } else {
                ContentUnavailableView {
                    Label(errorTitle(error), systemImage: "exclamationmark.triangle")
                } description: {
                    Text("原照片没有被修改。请检查来源是否仍可用、授权是否有效，然后重试。")
                } actions: {
                    Button("重试") {
                        Task { await model.rescan() }
                    }
                    .disabled(model.sources.isEmpty)
                    .persistentHelp("重新访问当前来源并再次扫描；不会修改原照片。")
                }
            }
        }
    }

    private var assetGrid: some View {
        GeometryReader { proxy in
            let layoutWidth = LibraryGridLayout.layoutWidth(containerWidth: proxy.size.width)
            ScrollViewReader { scrollProxy in
                ScrollView {
                    LibraryGridMarqueeContainer(
                        cellFrames: gridCellFrames,
                        isMarqueeSelecting: $isMarqueeSelecting,
                        viewportHeight: proxy.size.height,
                        contentWidth: layoutWidth,
                        currentSelection: model.selectedAssetIDs,
                        onSelectionChange: { assetIDs, isFinal in
                            contentFocused = true
                            Task {
                                await model.selectAssets(
                                    assetIDs,
                                    shouldRefreshInspector: isFinal
                                )
                            }
                        }
                    ) {
                        LazyVGrid(
                            columns: LibraryGridLayout.gridItems(
                                containerWidth: proxy.size.width,
                                density: model.gridDensity
                            ),
                            spacing: LibraryGridLayout.spacing
                        ) {
                            ForEach(model.items, id: \.assetID) { item in
                                let hoverPlayback = model.videoHoverPlayback?.assetID
                                    == item.assetID ? model.videoHoverPlayback : nil
                                let usesDownloadedCloudPreview: Bool = if case let .downloaded(
                                    assetID,
                                    _
                                ) = model.cloudPreviewState {
                                    assetID == item.assetID
                                } else {
                                    false
                                }
                                AssetThumbnailView(
                                    state: AssetThumbnailPresentationState(
                                        item: item,
                                        isSelected: model.selectedAssetIDs.contains(item.assetID),
                                        favoriteState: model.favoriteState(for: item.assetID),
                                        aspectMode: model.thumbnailAspectMode,
                                        usesDownloadedCloudPreview: usesDownloadedCloudPreview,
                                        cacheVersion: model.thumbnailCacheVersion(for: item.assetID),
                                        originalAspectGeneration: model.thumbnailAspectMode == .original
                                            ? model.originalAspectThumbnailCacheGeneration
                                            : 0,
                                        recoveryGeneration: model.thumbnailRecoveryGeneration,
                                        hoverPlaybackIdentity: hoverPlayback.map(ObjectIdentifier.init)
                                    ),
                                    model: model,
                                    hoverPlayback: hoverPlayback,
                                    onSelect: {
                                        guard !isMarqueeSelecting else { return }
                                        contentFocused = true
                                        let flags = NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask)
                                        Task {
                                            await model.selectAsset(
                                                item.assetID,
                                                additive: flags.contains(.command),
                                                extendRange: flags.contains(.shift)
                                            )
                                        }
                                    },
                                    onOpen: {
                                        contentFocused = true
                                        Task {
                                            await model.openSinglePhotoView(assetID: item.assetID)
                                        }
                                    }
                                )
                                    .equatable()
                                    .libraryGridCellFrameReporter(assetID: item.assetID)
                                    .id(item.assetID)
                                    .task {
                                        await model.loadMoreIfNeeded(
                                            currentAssetID: item.assetID,
                                            visibleItemCount: gridPageItemCount
                                        )
                                    }
                            }
                        }
                        .id(model.assetGridRevision)
                        .padding(LibraryGridLayout.horizontalPadding)
                    }
                }
                .scrollDisabled(isMarqueeSelecting)
                .libraryGridPageKeyHandling(
                    isEnabled: gridPageKeyHandlingEnabled,
                    onPageKey: handleGridPageNavigation
                )
                .background(Color(nsColor: .windowBackgroundColor))
                .overlay(alignment: .top) {
                    if model.isRecoveringThumbnails {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("正在恢复缩略图…")
                                .font(.callout.weight(.medium))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(.regularMaterial, in: Capsule())
                        .shadow(radius: 4, y: 1)
                        .padding(.top, 12)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("正在恢复缩略图")
                        .allowsHitTesting(false)
                    }
                }
                .accessibilityLabel(model.worldMapGalleryScope?.selectionQuery.effectiveMediaScope == .all
                    ? "照片与视频网格" : "\(model.selectedMediaKind.displayName)网格")
                .onAppear {
                    updateGridMetrics(containerSize: proxy.size)
                    contentFocused = true
                    gridScrollTargetID = model.primarySelectedAssetID
                }
                .onChange(of: proxy.size) { _, size in
                    updateGridMetrics(containerSize: size)
                }
                .onChange(of: model.gridDensity) { _, _ in
                    updateGridMetrics(containerSize: proxy.size)
                }
                .onChange(of: model.thumbnailAspectMode) { _, _ in
                    updateGridMetrics(containerSize: proxy.size)
                }
                .onChange(of: gridScrollTargetID) { _, assetID in
                    guard let assetID else { return }
                    scrollProxy.scrollTo(assetID, anchor: .center)
                    gridScrollTargetID = nil
                }
            }
        }
    }

    private func updateGridMetrics(containerSize: CGSize) {
        gridColumnCount = LibraryGridLayout.columnCount(
            containerWidth: containerSize.width,
            density: model.gridDensity
        )
        gridPageItemCount = LibraryGridLayout.pageItemCount(
            containerWidth: containerSize.width,
            containerHeight: containerSize.height,
            density: model.gridDensity
        )
    }

    private var inspector: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                if model.selectedAssetIDs.isEmpty {
                    ContentUnavailableView(
                        "未选择媒体",
                        systemImage: "sidebar.right",
                        description: Text("选择一项或多项媒体后，可左键打上标签、右键取消标签。")
                    )
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                } else {
                    Text(model.selectionSummaryTitle)
                        .font(.headline)

                    HStack(spacing: 8) {
                        Button("加入红心", systemImage: "heart.fill") {
                            Task {
                                await model.setFavorite(
                                    assetIDs: Array(model.selectedAssetIDs),
                                    isFavorite: true
                                )
                            }
                        }
                        .tint(.red)
                        Button("取消红心", systemImage: "heart.slash") {
                            Task {
                                await model.setFavorite(
                                    assetIDs: Array(model.selectedAssetIDs),
                                    isFavorite: false
                                )
                            }
                        }
                        Button("删除", systemImage: "trash", role: .destructive) {
                            showSelectedAssetDeleteConfirmation = true
                        }
                        .disabled(!model.canDeleteSelectedAssetsImmediately)
                        .tint(.red)
                        .persistentHelp(
                            model.selectedAssetDeleteDisabledReason
                                ?? "Backspace / Delete：打开删除确认；文件夹原始媒体将永久删除，Apple Photos 资产将由系统移入“最近删除”。"
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    if let detail = model.inspectorDetail {
                        InspectorPreview(assetID: detail.assetID, model: model)
                        if model.reviewMode == nil {
                            InspectorLocalModelSuggestionSection(model: model)
                            InspectorSuggestionSection(model: model)
                        }
                    }

                    if case let .tagQueue(tagID, displayName) = model.reviewMode {
                        reviewInspectorActions(tagID: tagID, displayName: displayName)
                    }

                    if let detail = model.inspectorDetail {
                        Divider()
                        metadata(detail)
                    } else if !model.assetPendingSuggestions.isEmpty {
                        InspectorSuggestionSection(model: model)
                    }
                }

                Divider()
                tagEditor
            }
            .padding(16)
        }
        .scrollIndicators(.visible, axes: .vertical)
        .navigationTitle("检查器")
    }

    private var tagEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("人工标签")
                .font(.headline)

            Text("左键接受，右键清除。红叉表示已明确拒绝。拖拽可调整分组与顺序。")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 6) {
                TextField("新标签名称", text: $newTagName)
                    .focused($newTagFieldFocused)
                    .onSubmit { createTag() }
                Button {
                    createTag()
                } label: {
                    Image(systemName: "plus")
                }
                .persistentHelp("创建新标签，并立即将它确认为所选媒体所属的标签。")
                .disabled(
                    model.selectedAssetIDs.isEmpty ||
                    TagNameNormalizer.trimUnicodeWhiteSpace(newTagName).isEmpty
                )
            }

            if model.tags.isEmpty {
                Text("尚无标签。可在上方创建并应用。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                let decisions = Dictionary(model.inspectorTags.map { ($0.id, $0.decision) }, uniquingKeysWith: { first, _ in first })
                ForEach(model.tagGroupSections) { section in
                    inspectorTagGroupSection(section, decisions: decisions)
                }
            }
        }
        .coordinateSpace(name: Self.inspectorTagReorderCoordinateSpace)
        .onPreferenceChange(LibraryInspectorTagChipFramePreferenceKey.self) { frames in
            inspectorTagChipFrames = frames
        }
        .onPreferenceChange(LibraryInspectorTagGroupContainerFramePreferenceKey.self) { frames in
            inspectorTagGroupContainerFrames = frames
        }
    }

    private func inspectorTagGroupSection(
        _ section: LibraryTagGroupSection,
        decisions: [UUID: LibraryInspectorTagDecisionState]
    ) -> some View {
        let isCollapsed = model.isTagGroupCollapsed(section.group.id)
        return VStack(alignment: .leading, spacing: 6) {
            tagGroupHeader(section, surface: .inspector)

            if !isCollapsed {
                let tagIDs = section.tags.map(\.id)
                LibraryTagFlowLayout {
                    ForEach(section.tags, id: \.id) { tag in
                        inspectorTagChip(tag, decision: decisions[tag.id] ?? .unknown)
                            .background {
                                GeometryReader { proxy in
                                    Color.clear.preference(
                                        key: LibraryInspectorTagChipFramePreferenceKey.self,
                                        value: [
                                            tag.id: proxy.frame(
                                                in: .named(Self.inspectorTagReorderCoordinateSpace)
                                            ),
                                        ]
                                    )
                                }
                            }
                            .overlay {
                                tagInsertionIndicator(
                                    for: tag.id,
                                    in: section,
                                    surface: .inspector
                                )
                            }
                            .opacity(
                                draggedTagID == tag.id &&
                                    activeTagReorderSurface == .inspector
                                    ? 0.55
                                    : 1
                            )
                            .simultaneousGesture(
                                tagReorderGesture(
                                    tagID: tag.id,
                                    groupID: section.group.id,
                                    tagIDs: tagIDs,
                                    surface: .inspector
                                )
                            )
                    }
                }
            }
        }
        .padding(.vertical, 3)
        .padding(4)
        .background {
            GeometryReader { proxy in
                Color.clear
                    .preference(
                        key: LibraryInspectorTagGroupContainerFramePreferenceKey.self,
                        value: [
                            section.group.id: proxy.frame(
                                in: .named(Self.inspectorTagReorderCoordinateSpace)
                            ),
                        ]
                    )
                    .overlay {
                        if tagDropTargetGroupID == section.group.id,
                           activeTagReorderSurface == .inspector
                        {
                            RoundedRectangle(cornerRadius: 8)
                                .fill(Color.accentColor.opacity(0.12))
                        }
                    }
            }
        }
        .overlay {
            tagGroupInsertionIndicator(
                for: section.group.id,
                sections: model.tagGroupSections,
                surface: .inspector
            )
        }
        .opacity(
            draggedReorderingTagGroupID == section.group.id &&
                activeTagGroupReorderSurface == .inspector
                ? 0.65
                : 1
        )
    }

    private func inspectorTagChip(_ tag: TagListItem, decision: LibraryInspectorTagDecisionState) -> some View {
        let labelingEnabled = !model.selectedAssetIDs.isEmpty
        return HStack(spacing: 3) {
            LibraryInspectorTagDecisionChip(
                tag: tag,
                decision: decision,
                isEnabled: labelingEnabled,
                supportsReordering: true,
                onAccept: {
                    Task { await model.requestTagDecision(tagID: tag.id, action: .accept) }
                },
                onClear: {
                    Task { await model.requestTagDecision(tagID: tag.id, action: .clear) }
                }
            )
            if decision == .accepted, model.selectedAssetIDs.count == 1,
               let assetID = model.selectedAssetIDs.first {
                Button("不属于") {
                    Task {
                        guard model.selectedAssetIDs == [assetID] else { return }
                        await model.requestTagDecision(tagID: tag.id, action: .reject)
                    }
                }
                .controlSize(.small)
                .accessibilityLabel("标记为不属于“\(tag.displayName)”")
                .persistentHelp("拒绝此标签，作为个人分类的反例。右键清除标签则不作判断。")
            }
        }
    }

    private func metadata(_ detail: AssetInspectorDetail) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("信息")
                .font(.headline)
            LabeledContent("文件名", value: detail.fileName ?? "—")
            LabeledContent("来源", value: detail.sourceDisplayName)
            LabeledContent("相对位置", value: detail.relativePath ?? "—")
            LabeledContent("媒体", value: detail.mediaKind.displayName)
            LabeledContent("格式", value: detail.mediaType)
            if let width = detail.width, let height = detail.height {
                LabeledContent("尺寸", value: "\(width) × \(height)")
            }
            if let durationMs = detail.durationMs {
                LabeledContent(
                    "时长",
                    value: VideoDurationText.format(milliseconds: durationMs)
                )
            }
            if detail.mediaKind == .video {
                LabeledContent("视频编码", value: detail.videoTechnicalMetadata?.codec ?? "未知／尚未读取")
                LabeledContent("标称帧率", value: detail.videoTechnicalMetadata?.nominalFrameRate.map {
                    String(format: "%.2f fps（非恒定帧率保证）", $0)
                } ?? "未知／尚未读取")
                LabeledContent("轨道估算码率", value: detail.videoTechnicalMetadata?.estimatedDataRate.map {
                    String(format: "%.0f kb/s", $0 / 1000)
                } ?? "未知／尚未读取")
                LabeledContent("音轨", value: detail.videoTechnicalMetadata?.audioTrackCount.map {
                    $0 == 0 ? "未发现音轨" : "\($0) 条（不代表音频内容已分析）"
                } ?? "未知／尚未读取")
            }
            if let bytes = detail.fingerprintSizeBytes {
                LabeledContent(
                    "文件大小",
                    value: ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
                )
            }
            LabeledContent("GPS（纬度，经度）", value: detail.gpsCoordinate.map {
                String(format: "%.6f, %.6f", $0.latitude, $0.longitude)
            } ?? "未提供／尚未读取")
            LabeledContent(
                "媒体时间（\(TimeZone.current.identifier)）",
                value: detail.mediaCreatedAtMs.map {
                    Date(timeIntervalSince1970: TimeInterval($0) / 1_000)
                        .formatted(date: .abbreviated, time: .shortened)
                } ?? "未提供／尚未读取"
            )
            if let fileModifiedAt = detail.fileModifiedAtMs {
                LabeledContent(
                    "文件修改时间",
                    value: Date(timeIntervalSince1970: TimeInterval(fileModifiedAt) / 1_000)
                        .formatted(date: .abbreviated, time: .shortened)
                )
            } else if let modifiedAt = detail.mediaModifiedAtMs {
                LabeledContent(
                    "媒体修改时间",
                    value: Date(timeIntervalSince1970: TimeInterval(modifiedAt) / 1_000)
                        .formatted(date: .abbreviated, time: .shortened)
                )
            }
            LabeledContent("状态", value: availabilityText(detail.availability))

            Button {
                Task { await model.openSelectedOriginal() }
            } label: {
                Label(
                    model.isOpeningOriginal
                        ? "正在打开…"
                        : (
                            detail.mediaKind == .video
                                ? "使用系统播放器打开"
                                : "用“预览”打开原图"
                        ),
                    systemImage: detail.mediaKind == .video
                        ? "play.rectangle"
                        : "arrow.up.forward.app"
                )
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(
                detail.availability != .available ||
                    model.selectedAssetIDs.count != 1 ||
                    model.isOpeningOriginal
            )
            .persistentHelp(
                detail.mediaKind == .video
                    ? "以只读方式定位原始视频，并交给系统默认播放器；不会修改视频。"
                    : "以只读方式定位原始照片，并交给 macOS“预览”显示；不会修改原图。"
            )
            .padding(.top, 5)
        }
        .font(.caption)
    }

    @ViewBuilder
    private var libraryToolbarLayoutItems: some View {
        Button {
            layoutState.toggleSidebar()
        } label: {
            LibraryToolbarLabel(
                title: layoutState.isSidebarPresented ? "隐藏侧栏" : "显示侧栏",
                systemImage: "sidebar.left",
                displayMode: toolbarDisplayModeSettings.displayMode
            )
        }
        .libraryToolbarHelp(
            layoutState.isSidebarPresented ? "隐藏侧栏" : "显示侧栏",
            detail: "显示或隐藏左侧边栏，包含来源、标签分组与导航。"
        )

        if selection != .galleryOverview, selection != .worldMap,
           !isPhoneSourceSelected {
            Button {
                layoutState.toggleInspector()
            } label: {
                LibraryToolbarLabel(
                    title: layoutState.isInspectorPresented ? "隐藏检查器" : "显示检查器",
                    systemImage: "sidebar.right",
                    displayMode: toolbarDisplayModeSettings.displayMode
                )
            }
            .libraryToolbarHelp(
                layoutState.isInspectorPresented ? "隐藏检查器" : "显示检查器",
                detail: selection == .librarySlimming
                    ? "按需显示或隐藏图库瘦身的任务、来源与技术详情。"
                    : selection == .contextualTagFeed
                    ? "显示或隐藏智能推流标签范围；可按分组直接选择一个或多个标签。"
                    : "显示或隐藏右侧检查器，查看选中照片的详情、标签与操作。"
            )
        }

        if model.isCatalogScanProgressVisible, selection != .librarySlimming {
            HStack(spacing: 6) {
                if let progress = model.catalogReconcileProgress,
                   let total = progress.total,
                   total > 0
                {
                    ProgressView(value: Double(progress.completed), total: Double(total))
                        .frame(width: 42)
                        .controlSize(.small)
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
                Text(catalogProgressTitle(model.catalogReconcileProgress))
                    .font(.caption)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(catalogProgressTitle(model.catalogReconcileProgress))
        }

        if let progress = model.sourceThumbnailPrewarmProgress {
            HStack(spacing: 6) {
                if progress.total > 0 {
                    ProgressView(
                        value: Double(progress.completed),
                        total: Double(progress.total)
                    )
                    .frame(width: 42)
                    .controlSize(.small)
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
                Text(sourceThumbnailPrewarmTitle(progress))
                    .font(.caption)
                    .lineLimit(1)
                Button("取消") {
                    model.cancelSourceThumbnailPrewarm()
                }
                .controlSize(.small)
                .persistentHelp("停止当前缩略图预热；已经生成的缓存会保留。")
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("sourceThumbnailPrewarmProgress")
            .accessibilityLabel(sourceThumbnailPrewarmTitle(progress))
        }
    }

    @ViewBuilder
    private var libraryGridPresentationToolbarItems: some View {
        LibraryGridDensityPicker(
            selection: Binding(
                get: { model.gridDensity },
                set: { model.setGridDensity($0) }
            ),
            displayMode: toolbarDisplayModeSettings.displayMode
        )
        LibraryThumbnailAspectModeButton(
            selection: Binding(
                get: { model.thumbnailAspectMode },
                set: { model.setThumbnailAspectMode($0) }
            ),
            displayMode: toolbarDisplayModeSettings.displayMode
        )
    }

    @ViewBuilder
    private var libraryToolbarPersonalizationItems: some View {
        if model.supportsPersonalModelRebuild {
            Button {
                Task { await model.rebuildPersonalModel() }
            } label: {
                if model.isRebuildingPersonalModel {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    LibraryToolbarLabel(
                        title: "重建样本匹配模型",
                        systemImage: "brain.head.profile",
                        displayMode: toolbarDisplayModeSettings.displayMode
                    )
                }
            }
            .disabled(
                model.isRebuildingPersonalModel
                    || model.isRebuildingPersonalAdamWModel
                    || model.isGeneratingPersonalLibrarySuggestions
            )
            .libraryToolbarHelp(
                "重建样本匹配模型",
                detail: "先在左侧选择要训练的标签；有多选时只使用选中照片上这些标签的确认样本，无多选时使用全库这些标签的全部确认样本。会自动为本批样本补齐本地 embedding（仅用本机预览）。"
            )
        }

        if model.supportsPersonalAdamWModelRebuild {
            Button {
                Task { await model.rebuildPersonalAdamWModel() }
            } label: {
                if model.isRebuildingPersonalAdamWModel {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    LibraryToolbarLabel(
                        title: "训练学习识别模型",
                        systemImage: "brain.head.profile.fill",
                        displayMode: toolbarDisplayModeSettings.displayMode
                    )
                }
            }
            .disabled(
                model.isRebuildingPersonalModel
                    || model.isRebuildingPersonalAdamWModel
                    || model.isGeneratingPersonalLibrarySuggestions
            )
            .libraryToolbarHelp(
                "训练学习识别模型",
                detail: "先在左侧选择要训练的标签；根据已确认照片训练分类模型；不要求拒绝样本。与样本匹配模型并存、互不覆盖。多选只限样本照片。"
            )
        }

        if model.supportsAppPersonalSampleSuggestions, model.reviewMode != .overview {
            Button {
                Task { await model.generateAppPersonalSampleSuggestions() }
            } label: {
                if model.isGeneratingAppPersonalSampleSuggestions {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    LibraryToolbarLabel(
                        title: "扫描全部并生成建议",
                        systemImage: "wand.and.stars",
                        displayMode: toolbarDisplayModeSettings.displayMode
                    )
                }
            }
            .disabled(!model.canGenerateAppPersonalSampleSuggestions)
            .libraryToolbarHelp(
                "生成建议",
                detail: "有多选时：对全部选中照片生成建议；"
                    + "无多选时：扫描当前可用来源中的全部照片。"
                    + "写入待审核队列后可用 P 接受 / X 拒绝。"
            )
        }

        if model.supportsSelectedAssetEmbeddingCache {
            Button {
                Task { await model.cacheSelectedAssetEmbedding() }
            } label: {
                if model.isCachingSelectedAssetEmbedding {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    LibraryToolbarLabel(
                        title: "准备选中照片特征",
                        systemImage: "sparkles",
                        displayMode: toolbarDisplayModeSettings.displayMode
                    )
                }
            }
            .disabled(!model.canCacheSelectedAssetEmbedding)
            .libraryToolbarHelp(
                "准备选中照片特征",
                detail: "为当前选中的照片生成或命中跳过本地模型缓存；重建样本匹配模型会按选中/历史样本范围自行准备所需特征。"
            )
        }

        if model.supportsLibrarySlimming {
            Button {
                Task { await model.findLibrarySlimmingFromSelection() }
            } label: {
                LibraryToolbarLabel(
                    title: "在图库瘦身中查找",
                    systemImage: "square.stack.3d.up",
                    displayMode: toolbarDisplayModeSettings.displayMode
                )
            }
            .disabled(!model.canFindLibrarySlimmingFromSelection)
            .libraryToolbarHelp(
                "在图库瘦身中查找",
                detail: "以当前多选为种子，在图库（或当前筛选）中查找相同与相似照片。"
            )
        }
    }

    @ViewBuilder
    private var libraryToolbarBrowseAndActionItems: some View {
        filterMenu
        sortMenu

        if model.reviewMode == nil,
           !model.items.isEmpty || selection == .librarySlimming
        {
            LibraryGridDensityPicker(
                selection: Binding(
                    get: { model.gridDensity },
                    set: { model.setGridDensity($0) }
                ),
                displayMode: toolbarDisplayModeSettings.displayMode
            )
            LibraryThumbnailAspectModeButton(
                selection: Binding(
                    get: { model.thumbnailAspectMode },
                    set: { model.setThumbnailAspectMode($0) }
                ),
                displayMode: toolbarDisplayModeSettings.displayMode
            )
        }

        if model.favoritePendingSyncCount > 0 || model.favoriteFailedSyncCount > 0 {
            Button {
                Task { await model.retryPendingFavoriteSync() }
            } label: {
                LibraryToolbarLabel(
                    title: "重试红心同步",
                    systemImage: model.favoriteFailedSyncCount > 0
                        ? "heart.slash.fill"
                        : "heart.circle",
                    displayMode: toolbarDisplayModeSettings.displayMode
                )
            }
            .libraryToolbarHelp(
                "重试红心同步",
                detail: "待同步 \(model.favoritePendingSyncCount) 项，失败 \(model.favoriteFailedSyncCount) 项。不会在后台弹出权限框；需要时请检查照片权限。"
            )
        }

        Button {
            Task { await model.undoLastTagMutation() }
        } label: {
            LibraryToolbarLabel(
                title: "撤销标签操作",
                systemImage: "arrow.uturn.backward",
                displayMode: toolbarDisplayModeSettings.displayMode
            )
        }
        .disabled(!model.canUndoTagMutation)
        .libraryToolbarHelp(
            "撤销标签操作",
            detail: "撤销最近一次对标签的创建、确认、拒绝或清除操作。"
        )

        if model.canUndoReviewMutation {
            Button {
                Task { await model.undoLastReviewMutation() }
            } label: {
                LibraryToolbarLabel(
                    title: "撤销审核操作",
                    systemImage: "arrow.uturn.backward.circle",
                    displayMode: toolbarDisplayModeSettings.displayMode
                )
            }
            .libraryToolbarHelp(
                "撤销审核操作",
                detail: "撤销最近一次在审核队列中的接受或拒绝操作。"
            )
        }

        if let source = model.selectedMediaImportSource, source.kind == .folder {
            Button { mediaImportSource = source } label: {
                LibraryToolbarLabel(title: "添加媒体", systemImage: "plus.rectangle.on.folder", displayMode: toolbarDisplayModeSettings.displayMode)
            }
            .disabled(model.isBusy || source.state != .active)
            .libraryToolbarHelp("添加媒体", detail: source.isPhoneImport ? "从手机继续导入到此来源，并查看连接与任务状态。" : "选择文件或文件夹，复制到当前来源后自动更新索引。")
        }

        Button {
            Task { await model.connectFolder() }
        } label: {
            LibraryToolbarLabel(
                title: "连接文件夹",
                systemImage: "folder.badge.plus",
                displayMode: toolbarDisplayModeSettings.displayMode
            )
        }
        .disabled(model.isBusy)
        .libraryToolbarHelp(
            "连接文件夹",
            detail: "选择本地文件夹作为新的照片来源；ImageAll 会索引其中的照片，不会修改原文件。"
        )

        Button {
            Task { await model.exportPortableUserData() }
        } label: {
            LibraryToolbarLabel(
                title: "导出用户数据",
                systemImage: "square.and.arrow.up",
                displayMode: toolbarDisplayModeSettings.displayMode
            )
        }
        .disabled(model.isBusy || model.isExportingPortableData)
        .libraryToolbarHelp(
            "导出用户数据",
            detail: "导出标签、审核记录与自训练模型等用户数据，便于备份或迁移。"
        )

        Button {
            showPreviewCachePanel = true
            Task { await model.refreshPreviewCacheUsage() }
        } label: {
            LibraryToolbarLabel(
                title: "预览缓存",
                systemImage: "internaldrive",
                displayMode: toolbarDisplayModeSettings.displayMode
            )
        }
        .popover(isPresented: $showPreviewCachePanel) {
            previewCachePanel
        }
        .libraryToolbarHelp(
            "预览缓存",
            detail: "查看预览缓存占用空间，并可清理不再需要的缓存文件。"
        )

        Button {
            commandPresenter.toggle()
        } label: {
            LibraryToolbarLabel(
                title: "命令",
                systemImage: "command",
                displayMode: toolbarDisplayModeSettings.displayMode
            )
        }
        .keyboardShortcut("k", modifiers: .command)
        .libraryToolbarHelp("命令", detail: "打开命令面板，快速执行导航与操作（⌘K）。")

        Button {
            showJobActivityPanel = true
            Task { await model.refreshJobActivity() }
        } label: {
            LibraryToolbarLabel(
                title: "活动",
                systemImage: "clock.arrow.circlepath",
                displayMode: toolbarDisplayModeSettings.displayMode
            )
        }
        .popover(isPresented: $showJobActivityPanel) {
            jobActivityPanel
        }
        .libraryToolbarHelp(
            "活动",
            detail: "查看后台任务进度，例如扫描、建议生成与模型训练。"
        )

        Button {
            Task { await model.rescan() }
        } label: {
            LibraryToolbarLabel(
                title: model.rescanToolbarTitle,
                systemImage: "arrow.clockwise",
                displayMode: toolbarDisplayModeSettings.displayMode
            )
        }
        .disabled(model.isBusy || !model.canRescan)
        .libraryToolbarHelp(
            model.rescanToolbarTitle,
            detail: "重新扫描当前来源或同步 Apple Photos，更新索引与可用状态。"
        )

        if !model.selectedAssetIDs.isEmpty {
            Button {
                Task {
                    await model.setFavorite(
                        assetIDs: Array(model.selectedAssetIDs),
                        isFavorite: true
                    )
                }
            } label: {
                LibraryToolbarLabel(
                    title: "加入红心",
                    systemImage: "heart.fill",
                    displayMode: toolbarDisplayModeSettings.displayMode
                )
            }
            .tint(.red)
            .libraryToolbarHelp("加入红心", detail: "把当前所选照片或视频加入全 App 共享的红心收藏。")

            Button {
                Task {
                    await model.setFavorite(
                        assetIDs: Array(model.selectedAssetIDs),
                        isFavorite: false
                    )
                }
            } label: {
                LibraryToolbarLabel(
                    title: "取消红心",
                    systemImage: "heart.slash",
                    displayMode: toolbarDisplayModeSettings.displayMode
                )
            }
            .libraryToolbarHelp("取消红心", detail: "从全 App 共享的红心收藏中移除当前所选项目。")
        }
    }

    private var filterMenu: some View {
        LibraryDeferredToolbarMenu(
            title: toolbarDisplayModeSettings.displayMode == .iconAndTitle ? filterMenuTitle : "筛选",
            symbol: activeFilterCount == 0 ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill",
            displayMode: toolbarDisplayModeSettings.displayMode,
            overflow: toolbarMenuOverflow,
            entries: { filterMenuEntries }
        )
        .libraryToolbarHelp(
            "筛选",
            detail: "按标签、状态、格式筛选媒体；视频还可筛选时长和画面方向。"
        )
    }

    private var filterMenuEntries: [LibraryToolbarMenuEntry] {
        var entries: [LibraryToolbarMenuEntry] = []
        if model.selectedMediaKind == .video {
            entries += [
                .submenu("视频时长", entries: VideoDurationFilter.allCases.map { value in
                    .action(value.title, selected: model.videoDurationFilter == value) {
                        Task { await model.setVideoDurationFilter(value) }
                    }
                }),
                .submenu("画面方向", entries: VideoOrientationFilter.allCases.map { value in
                    .action(value.title, selected: model.videoOrientationFilter == value) {
                        Task { await model.setVideoOrientationFilter(value) }
                    }
                }),
                .divider,
            ]
        }
        entries += [
            .action(
                model.selectedMediaKind == .video ? "全部视频" : "全部照片",
                selected: model.tagPresence == .any,
                help: "取消“无标签”条件，显示当前范围内有标签和无标签的媒体。"
            ) {
                Task { await model.setTagPresence(.any) }
            },
            .action(
                "无标签", selected: model.tagPresence == .untagged,
                help: "只显示尚未设置任何人工标签决定的媒体。"
            ) {
                Task { await model.setTagPresence(.untagged) }
            },
        ]
        if !model.tags.isEmpty {
            entries.append(.divider)
            entries += model.tags.map { tag in
                .submenu(tag.displayName, entries: [
                    tagFilterEntry(tag: tag, decision: .accepted, title: "已确认"),
                    tagFilterEntry(tag: tag, decision: .rejected, title: "已拒绝"),
                    .action("不筛选此标签", help: "移除“\(tag.displayName)”的确认或拒绝筛选条件。") {
                        Task { await model.setTagDecisionFilter(tagID: tag.id, decision: nil) }
                    },
                ])
            }
        }
        if !model.selectedTagFilterIDs.isEmpty {
            entries += [
                .divider,
                .action(
                    "全部标签（ALL）", selected: model.tagMatchMode == .all,
                    help: "媒体必须同时符合全部已选标签条件才会显示。"
                ) {
                    Task { await model.setTagMatchMode(.all) }
                },
                .action(
                    "任一标签（ANY）", selected: model.tagMatchMode == .any,
                    help: "媒体符合任意一个已选标签条件就会显示。"
                ) {
                    Task { await model.setTagMatchMode(.any) }
                },
            ]
        }
        if model.hasActiveTagFilters {
            entries += [
                .divider,
                .action("清除标签筛选", help: "清除全部标签条件，但保留状态和文件格式筛选。") {
                    Task { await model.clearTagFilters() }
                },
            ]
        }
        entries += [
            .divider,
            .submenu("可用状态", entries: [
                .action(
                    "默认（隐藏缺失）", selected: model.selectedAvailabilities.isEmpty,
                    help: "清除媒体可用状态条件；普通浏览隐藏已确认缺失的文件。"
                ) {
                    Task { await model.clearAvailabilityFilters() }
                },
                .divider,
                availabilityFilterEntry(.available, title: "可用"),
                availabilityFilterEntry(.missing, title: "文件缺失"),
                availabilityFilterEntry(.unreadable, title: "不可读取"),
                availabilityFilterEntry(.unsupported, title: "格式不支持"),
            ]),
        ]
        if model.selectedMediaKind == .image {
            let formats = Self.mediaFormatFilterOptions.map { option in
                LibraryToolbarMenuEntry.action(
                    option.title, selected: model.isMediaTypeFilterGroupSelected(option.mediaTypes),
                    help: "切换“\(option.title)”格式组是否包含在当前筛选中。"
                ) {
                    Task { await model.toggleMediaTypeFilterGroup(option.mediaTypes) }
                }
            }
            entries.append(.submenu("文件格式", entries: [
                .action(
                    "全部格式", selected: model.selectedMediaTypes.isEmpty,
                    help: "清除文件格式条件，显示所有支持格式。"
                ) {
                    Task { await model.clearMediaTypeFilters() }
                },
                .divider,
            ] + formats))
        }
        return entries
    }

    private var filterMenuTitle: String {
        if let summary = model.tagFilterSummaryText() {
            return summary
        }
        return activeFilterCount == 0 ? "筛选" : "筛选 \(activeFilterCount)"
    }

    private func tagFilterSummaryBar(_ summary: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .foregroundStyle(.secondary)
            Text(summary)
                .font(.callout)
                .lineLimit(2)
            Spacer(minLength: 8)
            if model.selectedTagFilterIDs.count >= 1 {
                Picker("标签关系", selection: Binding(
                    get: { model.tagMatchMode },
                    set: { newMode in Task { await model.setTagMatchMode(newMode) } }
                )) {
                    Text("或").tag(TagMatchMode.any)
                    Text("且").tag(TagMatchMode.all)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 120)
                .persistentHelp("选择标签条件是满足任意一个“或”，还是必须全部满足“且”。")
            }
            Button("清除筛选") {
                Task { await model.clearTagFilters() }
            }
            .buttonStyle(.borderless)
            .persistentHelp("清除当前全部标签筛选条件，恢复显示当前来源范围内的媒体。")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }

    private var sortMenu: some View {
        LibraryDeferredToolbarMenu(
            title: toolbarDisplayModeSettings.displayMode == .iconAndTitle ? sortTitle(model.sort) : "排序",
            symbol: "arrow.up.arrow.down",
            displayMode: toolbarDisplayModeSettings.displayMode,
            overflow: toolbarMenuOverflow,
            entries: { sortMenuEntries }
        )
        .libraryToolbarHelp(
            "排序",
            detail: "按时间、文件名或大小排序，视频还可按时长排序；未知值位于末尾。"
        )
    }

    private var sortMenuEntries: [LibraryToolbarMenuEntry] {
        var entries: [LibraryToolbarMenuEntry] = [
            sortEntry(.newest, title: "最新优先"),
            sortEntry(.oldest, title: "最早优先"),
            .divider,
            sortEntry(.embeddedTimeNewest, title: "媒体内嵌时间：新到旧"),
            sortEntry(.embeddedTimeOldest, title: "媒体内嵌时间：旧到新"),
            sortEntry(.fileModifiedNewest, title: "文件修改时间：新到旧"),
            sortEntry(.fileModifiedOldest, title: "文件修改时间：旧到新"),
            .divider,
            sortEntry(.fileNameAscending, title: "文件名升序"),
            .divider,
            sortEntry(.fileSizeLargest, title: "文件大小：大到小"),
            sortEntry(.fileSizeSmallest, title: "文件大小：小到大"),
        ]
        if model.selectedMediaKind == .video {
            entries += [
                sortEntry(.durationLongest, title: "视频时长：长到短"),
                sortEntry(.durationShortest, title: "视频时长：短到长"),
            ]
        }
        return entries
    }

    private func sortEntry(_ sort: AssetPageSort, title: String) -> LibraryToolbarMenuEntry {
        .action(title, selected: model.sort == sort, help: "按“\(title)”重新排列当前媒体列表。") {
            Task { await model.setSort(sort) }
        }
    }

    private func sortTitle(_ sort: AssetPageSort) -> String {
        switch sort {
        case .newest: "最新优先"
        case .oldest: "最早优先"
        case .embeddedTimeNewest: "媒体时间↓"
        case .embeddedTimeOldest: "媒体时间↑"
        case .fileModifiedNewest: "文件时间↓"
        case .fileModifiedOldest: "文件时间↑"
        case .fileNameAscending: "文件名升序"
        case .durationShortest: "时长↑"
        case .durationLongest: "时长↓"
        case .fileSizeSmallest: "大小↑"
        case .fileSizeLargest: "大小↓"
        }
    }

    private func catalogProgressTitle(_ progress: CatalogReconcileProgress?) -> String {
        guard let progress else { return "正在准备扫描" }
        let source = progress.sourceDisplayName
            ?? (progress.sourceKind == .photos ? "Apple Photos" : "文件夹")
        if let total = progress.total, total > 0 {
            return "\(source) \(progress.completed.formatted()) / \(total.formatted())"
        }
        if progress.completed > 0 {
            return "\(source) 已检查 \(progress.completed.formatted()) 张"
        }
        return "正在扫描 \(source)"
    }

    private func sourceThumbnailPrewarmTitle(_ progress: SourceThumbnailPrewarmProgress) -> String {
        let prefix = progress.kind == .square ? "预热" : "原比例缓存"
        let sourcePosition = progress.isBatch
            ? "（来源 \(progress.completedSourceCount + 1)/\(progress.totalSourceCount)）"
            : ""
        if progress.total > 0 {
            var details = "\(prefix) \(progress.sourceDisplayName) \(progress.completed.formatted()) / \(progress.total.formatted())"
            if progress.reused > 0 {
                details += " · 复用 \(progress.reused.formatted())"
            }
            if progress.ineligible > 0 {
                details += " · 不可处理跳过 \(progress.ineligible.formatted())"
            }
            return details + sourcePosition
        }
        if progress.reused > 0 || progress.ineligible > 0 {
            var details = "\(prefix) \(progress.sourceDisplayName) 无需生成"
            if progress.reused > 0 {
                details += " · 复用 \(progress.reused.formatted())"
            }
            if progress.ineligible > 0 {
                details += " · 不可处理跳过 \(progress.ineligible.formatted())"
            }
            return details + sourcePosition
        }
        return "正在列出 \(progress.sourceDisplayName) 的\(prefix)…\(sourcePosition)"
    }

    private func availabilityFilterEntry(_ availability: AssetAvailability, title: String) -> LibraryToolbarMenuEntry {
        .action(
            title, selected: model.selectedAvailabilities.contains(availability),
            help: "切换“\(title)”可用状态是否包含在当前筛选中。"
        ) {
            Task { await model.toggleAvailabilityFilter(availability) }
        }
    }

    private func tagFilterEntry(
        tag: TagListItem, decision: PersistableTagDecision, title: String
    ) -> LibraryToolbarMenuEntry {
        .action(
            title, selected: model.tagFilterDecision(for: tag.id) == decision,
            help: "只显示“\(tag.displayName)”标签被标记为“\(title)”的照片。"
        ) {
            Task { await model.setTagDecisionFilter(tagID: tag.id, decision: decision) }
        }
    }

    private var activeFilterCount: Int {
        model.selectedTagFilterIDs.count +
        model.excludedTagFilterIDs.count +
        (model.tagPresence == .any ? 0 : 1) +
        model.selectedAvailabilities.count +
        (model.videoDurationFilter == .any ? 0 : 1) +
        (model.videoOrientationFilter == .any ? 0 : 1) +
        Self.mediaFormatFilterOptions.filter {
            model.isMediaTypeFilterGroupSelected($0.mediaTypes)
        }.count
    }

    private func createTag() {
        let candidate = newTagName
        guard !TagNameNormalizer.trimUnicodeWhiteSpace(candidate).isEmpty else { return }
        Task {
            await model.requestCreateAndAcceptTag(named: candidate)
            if model.notice == nil {
                newTagName = ""
            }
        }
    }

    private func noticeBar(_ notice: LibraryWorkspaceNotice) -> some View {
        HStack(spacing: 10) {
            Image(systemName: noticeIcon(notice))
            if case let .tagBatchMutationApplied(count, tagName, action) = notice {
                Text(Self.tagBatchMutationNoticeText(count: count, tagName: tagName, action: action))
                    .font(.caption)
                Spacer()
                if model.canUndoTagMutation {
                    Button("撤销") {
                        Task { await model.undoLastTagMutation() }
                    }
                    .buttonStyle(.plain)
                    .persistentHelp("撤销刚刚完成的这次标签操作。")
                }
                Button("关闭") { model.dismissNotice() }
                    .buttonStyle(.plain)
                    .persistentHelp("关闭这条状态提示。")
            } else if case let .sourceDeletionBlockedByRecycle(
                sourceID,
                _,
                _
            ) = notice {
                Text(Self.noticeText(notice))
                    .font(.caption)
                Spacer()
                Button("前往回收站") {
                    model.openLibrarySlimmingRecycleBin(for: sourceID)
                }
                .buttonStyle(.plain)
                .persistentHelp("打开图库瘦身回收站，并查看该来源当前的回收和待处理项目。")
                Button("关闭") { model.dismissNotice() }
                    .buttonStyle(.plain)
                    .persistentHelp("关闭这条状态提示；删除不会在后台继续。")
            } else {
                Text(Self.noticeText(notice))
                    .font(.caption)
                Spacer()
                Button("关闭") { model.dismissNotice() }
                    .buttonStyle(.plain)
                    .persistentHelp("关闭这条状态提示。")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private func noticeIcon(_ notice: LibraryWorkspaceNotice) -> String {
        switch notice {
        case .selectionHiddenByFilter:
            "line.3.horizontal.decrease.circle"
        case .presetTagsInstalled, .presetTagsAlreadyAvailable,
             .portableExportCompleted, .previewCacheCleared,
             .photosOriginalStorageCleared,
             .sourceThumbnailPrewarmCompleted,
             .sourceThumbnailPrewarmCancelled,
             .sourceOriginalAspectThumbnailPrewarmCompleted,
             .sourceOriginalAspectThumbnailPrewarmCancelled,
             .allSourceThumbnailPrewarmCompleted,
             .allSourceOriginalAspectThumbnailPrewarmCompleted,
             .allSourcesRefreshQueued,
             .sourceAccessAuthorizationBatchCompleted,
             .sourceMutationAuthorizationBatchCompleted,
             .appStorageLocationRequiresRestart,
             .personalModelRebuildCompleted, .personalAdamWRebuildCompleted,
             .selectedAssetEmbeddingCached,
             .selectedAssetEmbeddingBatchCompleted,
             .personalSampleSuggestionsCompleted,
             .featureKnnSuggestionsCompleted,
             .personalTagLibrarySuggestionsCompleted,
             .personalAdamWTagLibrarySuggestionsCompleted,
             .suggestionThresholdPruned,
             .tagBatchMutationApplied, .photosAlreadyConnected,
             .photosSyncQueued, .photosFullRepairQueued,
             .assetAbsolutePathsCopied,
             .sourceDisabled, .sourceDeleted:
            "checkmark.circle"
        default:
            "exclamationmark.triangle"
        }
    }

    static func noticeText(_ notice: LibraryWorkspaceNotice) -> String {
        switch notice {
        case .selectionHiddenByFilter: "当前选择已被筛选条件隐藏，因此已清除。"
        case let .presetTagsInstalled(createdCount): "已添加 " + String(createdCount) + " 个常用标签；未给照片应用标签。"
        case .presetTagsAlreadyAvailable: "常用标签已经齐全；未修改照片或人工标签。"
        case .invalidTagName: "标签名称无效。"
        case .duplicateTag: "已有同名标签。"
        case .invalidTagGroupName: "分组名称无效。"
        case .duplicateTagGroup: "已有同名分组。"
        case .systemTagGroupProtected: "系统默认分组不可删除。"
        case .tagMutationFailed: "标签操作未保存，请重试。"
        case .tagUndoConflict: "相关标签决定已经变化，已保留当前决定；没有撤销任何一项。"
        case .tagSelectionRefreshFailed: "标签已保存，但当前选择刷新失败；请重新选择照片后继续。"
        case .sourceActionFailed: "来源操作未完成。原照片没有被修改，请重试。"
        case let .assetAbsolutePathsCopied(copiedCount, unavailableCount):
            unavailableCount > 0
                ? "已复制 \(copiedCount) 条文件夹媒体绝对路径；另有 \(unavailableCount) 项没有可公开使用的绝对路径。"
                : "已复制 \(copiedCount) 条媒体绝对路径。"
        case let .assetAbsolutePathsUnavailable(selectedCount):
            "所选 \(selectedCount) 项没有可复制的绝对路径。Apple Photos 不提供稳定的原文件绝对路径；文件夹来源请先恢复访问授权。"
        case .assetAbsolutePathCopyFailed:
            "绝对路径复制失败；原照片没有被修改。请重试或检查文件夹来源授权。"
        case let .sourceDeletionBlockedByRecycle(_, displayName, blockers):
            sourceDeletionBlockedNoticeText(
                displayName: displayName,
                blockers: blockers
            )
        case let .sourceDisabled(displayName):
            "已停用“\(displayName)”；后台同步已停止，ImageAll 索引、标签和缓存仍保留。"
        case let .sourceDeleted(displayName, assetCount):
            "已从 ImageAll 删除“\(displayName)”及其 \(assetCount) 个照片记录；磁盘原文件或 Apple Photos 中的照片未被修改。"
        case .backgroundScanFailed: "后台扫描未完成，已索引的照片仍可继续浏览。"
        case .photosAuthorizationRequired: "ImageAll 当前没有照片访问权限。授权后请重新检查并同步。"
        case .reviewActionFailed: "建议任务操作未完成，请重试。"
        case .reviewJobConflict: "该标签已有进行中的建议任务。"
        case let .insufficientSuggestionSamples(positive, negative):
            "正反样本对比还需确认 \(positive) 张、拒绝 \(negative) 张。样本匹配与模型识别不要求拒绝样本。"
        case let .reviewMutationApplied(count, tagName):
            "已处理 \(count) 项“\(tagName)”媒体"
        case let .tagBatchMutationApplied(count, tagName, action):
            tagBatchMutationNoticeText(count: count, tagName: tagName, action: action)
        case .photosAlreadyConnected:
            "Apple Photos 已连接。"
        case .photosSyncQueued:
            "已开始增量同步 Apple Photos。"
        case .photosFullRepairQueued:
            "完整修复扫描已在后台开始；扫描期间仍可浏览已有索引。"
        case let .portableExportCompleted(bundleName, recordCount):
            "已导出 \(recordCount) 条记录到“\(bundleName)”。"
        case .portableExportDestinationOverlapsSource:
            "导出位置不能与已添加的文件夹来源重叠，请选择其他文件夹。"
        case .portableExportIsolationIndeterminate:
            "无法确认导出位置与来源隔离，尚未开始导出。请重新授权来源或选择其他位置；仍失败时请停止导出。"
        case .portableExportFailed:
            "用户数据导出未完成，现有资料没有被修改。请重试。"
        case let .previewCacheCleared(removedEntries, partialReclaim):
            partialReclaim
                ? "已使 \(removedEntries) 个预览缓存条目失效，部分磁盘空间待后续回收。"
                : "已清理 \(removedEntries) 个预览缓存条目。"
        case .previewCacheActionFailed:
            "预览缓存操作未完成。原照片、人工标签和个性化数据没有被修改。"
        case let .photosOriginalStorageCleared(removedEntries, partialReclaim):
            partialReclaim
                ? "已清理 \(removedEntries) 个长期原图副本，部分磁盘空间待后续重试。"
                : "已清理 \(removedEntries) 个长期原图副本。"
        case .photosOriginalStorageActionFailed:
            "长期原图清理未完成。Apple Photos、人工标签和已计算的相同检测结果没有被修改。"
        case let .sourceThumbnailPrewarmCompleted(
            sourceDisplayName,
            warmed,
            reused,
            ineligible,
            failed,
            total
        ):
            sourcePrewarmNoticeText(
                cacheName: "缩略图",
                sourceDisplayName: sourceDisplayName,
                warmed: warmed,
                reused: reused,
                ineligible: ineligible,
                failed: failed,
                total: total
            )
        case let .sourceThumbnailPrewarmCancelled(sourceDisplayName, completed, total):
            "已取消“\(sourceDisplayName)”缩略图预热（\(completed)/\(total)）。已写入磁盘的条目仍会保留。"
        case .sourceThumbnailPrewarmFailed:
            "来源缩略图预热未能开始。浏览和已有缓存不受影响，请稍后重试。"
        case let .sourceOriginalAspectThumbnailPrewarmCompleted(
            sourceDisplayName,
            warmed,
            reused,
            ineligible,
            failed,
            total
        ):
            originalAspectPrewarmNoticeText(
                sourceDisplayName: sourceDisplayName,
                warmed: warmed,
                reused: reused,
                ineligible: ineligible,
                failed: failed,
                total: total
            )
        case let .sourceOriginalAspectThumbnailPrewarmCancelled(
            sourceDisplayName,
            completed,
            total
        ):
            "已取消“\(sourceDisplayName)”原比例缓存（\(completed)/\(total)）。已经生成的缓存仍会保留。"
        case .sourceOriginalAspectThumbnailPrewarmFailed:
            "原比例缓存未能开始。图库继续使用正方形缩略图，请稍后重试。"
        case let .allSourceThumbnailPrewarmCompleted(
            sourceCount,
            warmed,
            reused,
            ineligible,
            failed,
            total,
            failedSourceCount
        ):
            allSourcePrewarmNoticeText(
                cacheName: "缩略图",
                sourceCount: sourceCount,
                warmed: warmed,
                reused: reused,
                ineligible: ineligible,
                failed: failed,
                total: total,
                failedSourceCount: failedSourceCount
            )
        case let .allSourceOriginalAspectThumbnailPrewarmCompleted(
            sourceCount,
            warmed,
            reused,
            ineligible,
            failed,
            total,
            failedSourceCount
        ):
            allSourcePrewarmNoticeText(
                cacheName: "原比例缩略图",
                sourceCount: sourceCount,
                warmed: warmed,
                reused: reused,
                ineligible: ineligible,
                failed: failed,
                total: total,
                failedSourceCount: failedSourceCount
            )
        case let .allSourceThumbnailPrewarmCancelled(completedSourceCount, totalSourceCount):
            "已取消全部来源缓存任务；已完成 \(completedSourceCount)/\(totalSourceCount) 个来源，已生成的缓存仍会保留。"
        case let .allSourcesRefreshQueued(sourceCount):
            "已为全部 \(sourceCount) 个活跃来源排队更新。扫描期间仍可浏览已有索引。"
        case let .sourceAccessAuthorizationBatchCompleted(sourceCount):
            "已依次完成 \(sourceCount) 个来源的访问授权。"
        case let .sourceAccessAuthorizationBatchCancelled(completed, total):
            "已停止批量访问授权；完成 \(completed)/\(total) 个来源，之前完成的授权仍然有效。"
        case let .sourceMutationAuthorizationBatchCompleted(sourceCount):
            "已依次更新 \(sourceCount) 个文件夹来源的回收权限；没有立即修改任何照片。"
        case let .sourceMutationAuthorizationBatchCancelled(completed, total):
            "已停止批量回收权限更新；完成 \(completed)/\(total) 个来源，没有立即修改任何照片。"
        case .appStorageLocationRequiresRestart:
            "外置应用存储位置已保存；重新启动 ImageAll 后会迁移现有资料与全部缓存。"
        case .appStorageLocationActionFailed:
            "外置应用存储位置未更改。请确认所选目录可写且不是软链接或文件包。"
        case .jobActivityActionFailed:
            "任务操作未完成，已重新读取当前状态。请重试。"
        case let .personalModelRebuildCompleted(tagCount, sampleCount):
            "样本匹配模型已从 \(tagCount) 个标签的 \(sampleCount) 张人工样本重建并确认生效。"
        case .personalModelRebuildTagSelectionRequired:
            "请先在左侧选择要训练的标签；不会训练未选中的标签（例如地点类标签可不选）。"
        case .personalModelRebuildNotReady:
            "所选标签中尚无可训练项；每个标签至少需要 2 张确认样本（有多选时只计选中照片上的确认样本）。"
        case .personalModelRebuildPreviewUnavailable:
            "训练样本中有照片尚未在本机可用；未下载云端原图，也未替换现有样本匹配模型。"
        case .personalModelRebuildCacheUnavailable:
            "训练样本的本地 embedding 未能准备完成；现有样本匹配模型未替换。可确认本机预览可用后重试重建。"
        case .personalModelRebuildServiceUnavailable:
            "样本匹配模型服务当前不可用；现有模型和标准建议不受影响。"
        case .personalModelRebuildFailed:
            "样本匹配模型重建未完成；现有模型保持不变，请核对样本后重试。"
        case let .personalAdamWRebuildCompleted(tagCount, sampleCount):
            "学习识别模型（AdamW）已从 \(tagCount) 个标签的 \(sampleCount) 张人工样本训练并确认生效。"
        case .personalAdamWRebuildTagSelectionRequired:
            "请先在左侧选择要训练的标签；学习识别模型不会训练未选中的标签。"
        case .personalAdamWRebuildNotReady:
            "所选标签中尚无可训练项；学习识别模型同样要求每个标签至少 2 张确认样本。"
        case .personalAdamWRebuildFailed:
            "学习识别模型训练未完成；现有学习识别模型保持不变，请核对样本后重试。"
        case .selectedAssetEmbeddingCached:
            "已为当前照片生成身份匹配的本地模型缓存。"
        case let .selectedAssetEmbeddingBatchCompleted(prepared, skipped, cloudOnly, failed):
            selectedAssetEmbeddingBatchNoticeText(
                prepared: prepared,
                skipped: skipped,
                cloudOnly: cloudOnly,
                failed: failed
            )
        case .selectedAssetEmbeddingModelUnavailable:
            "App 内模型尚未启用或当前不可用；没有读取照片，浏览和人工标签不受影响。"
        case .selectedAssetEmbeddingPreviewUnavailable:
            "当前照片尚未在本机可用；未自动下载云端原图，浏览和人工标签不受影响。"
        case .selectedAssetEmbeddingFailed:
            "当前照片的本地模型缓存未生成；浏览和人工标签不受影响。"
        case let .personalSampleSuggestionsCompleted(checked, suggested, skipped):
            if suggested > 0 {
                "已扫描 \(checked) 张照片：写入 \(suggested) 条待审核建议，跳过 \(skipped) 张。请打开「待审核建议」按 P 接受 / X 拒绝。"
            } else {
                "已扫描 \(checked) 张照片：没有新的待审核建议（命中照片此前已审核过），跳过 \(skipped) 张。"
            }
        case .personalSampleSuggestionsNotReady:
            "当前没有可用的样本匹配模型，或扫描范围为空；请先重建样本匹配模型后再试。"
        case .personalSampleSuggestionsModelUnavailable:
            "App 内模型尚未启用或当前不可用；没有写入建议，浏览和人工标签不受影响。"
        case .personalSampleSuggestionsFailed:
            "建议扫描未完成；现有审核队列保持不变，请稍后重试。"
        case let .featureKnnSuggestionsCompleted(
            tagName,
            candidates,
            aboveThreshold,
            reviewable,
            skipped
        ):
            "特征向量“\(tagName)”生成完成：高于阈值 \(aboveThreshold) 条 / 候选 \(candidates) 条，当前待审核 \(reviewable) 条，跳过 \(skipped) 条。"
        case let .personalTagLibrarySuggestionsCompleted(
            tagName,
            candidates,
            aboveThreshold,
            inserted,
            skipped
        ):
            "样本匹配模型“\(tagName)”生成完成：高于阈值 \(aboveThreshold) 条 / 候选 \(candidates) 条，实际写入 \(inserted) 条，跳过 \(skipped) 条。"
        case .personalTagLibrarySuggestionsNotReady:
            "当前没有可用的样本匹配模型；请先点“重建样本匹配模型”按钮重建后再试。"
        case .personalTagLibrarySuggestionsTagNotInModel:
            "当前样本匹配模型不含该标签；请先用该标签的确认样本重建样本匹配模型。"
        case .personalTagLibrarySuggestionsModelUnavailable:
            "App 内模型尚未启用或当前不可用；没有写入建议，浏览和人工标签不受影响。"
        case .personalTagLibrarySuggestionsFailed:
            "样本匹配模型全库建议未完成；现有审核队列保持不变，请稍后重试。"
        case let .personalAdamWTagLibrarySuggestionsCompleted(
            tagName,
            candidates,
            aboveThreshold,
            inserted,
            skipped
        ):
            "学习识别模型“\(tagName)”生成完成：高于阈值 \(aboveThreshold) 条 / 候选 \(candidates) 条，实际写入 \(inserted) 条，跳过 \(skipped) 条。"
        case .personalAdamWTagLibrarySuggestionsNotReady:
            "当前没有可用的学习识别模型；请先点“训练学习识别模型”按钮训练后再试。"
        case .personalAdamWTagLibrarySuggestionsTagNotInModel:
            "当前学习识别模型不包含该标签；请先用学习识别模型把该标签纳入训练后再试。"
        case .personalAdamWTagLibrarySuggestionsFailed:
            "学习识别模型建议未完成；现有审核队列保持不变，请稍后重试。"
        case let .suggestionThresholdPruned(tagName, methodName, deletedCount):
            "已按当前“\(methodName)”门槛刷新“\(tagName)”待审队列，删除 \(deletedCount) 条。"
        case .suggestionThresholdUpdateFailed:
            "建议阈值未能保存，请重试。"
        case .originalOpenFailed:
            "无法用“预览”打开原图。请确认来源仍可用、授权有效且照片已可从本机读取。"
        }
    }

    private static func sourceDeletionBlockedNoticeText(
        displayName: String,
        blockers: LibrarySourceDeletionBlockers
    ) -> String {
        var parts: [String] = []
        if blockers.recycledItemCount > 0 {
            parts.append("\(blockers.recycledItemCount) 个待恢复或永久清理")
        }
        if blockers.discardableAuthorizationFailureCount > 0 {
            parts.append(
                "\(blockers.discardableAuthorizationFailureCount) 个未执行的授权失败待撤销"
            )
        }
        if blockers.inspectionRequiredCount > 0 {
            parts.append("\(blockers.inspectionRequiredCount) 个位置待检查")
        }
        return "“\(displayName)”尚未删除，且没有在后台继续。回收站中还有"
            + parts.joined(separator: "、")
            + "；请处理后重试。原照片没有被修改。"
    }

    private static func originalAspectPrewarmNoticeText(
        sourceDisplayName: String,
        warmed: Int,
        reused: Int,
        ineligible: Int,
        failed: Int,
        total: Int
    ) -> String {
        sourcePrewarmNoticeText(
            cacheName: "原比例缩略图",
            sourceDisplayName: sourceDisplayName,
            warmed: warmed,
            reused: reused,
            ineligible: ineligible,
            failed: failed,
            total: total
        )
    }

    private static func sourcePrewarmNoticeText(
        cacheName: String,
        sourceDisplayName: String,
        warmed: Int,
        reused: Int,
        ineligible: Int,
        failed: Int,
        total: Int
    ) -> String {
        if total > 0, reused == total {
            return "“\(sourceDisplayName)”已有 \(total) 个\(cacheName)，已全部复用，无需重新生成。"
        }
        var details: [String] = []
        if warmed > 0 { details.append("新生成 \(warmed) 个") }
        if reused > 0 { details.append("复用已有缓存 \(reused) 个") }
        if ineligible > 0 { details.append("不可处理跳过 \(ineligible) 个") }
        if failed > 0 { details.append("失败 \(failed) 个") }
        if details.isEmpty { details.append("无需生成") }
        return "“\(sourceDisplayName)”\(cacheName)处理完成：\(details.joined(separator: "，"))，共列出 \(total) 个项目。"
    }

    private static func allSourcePrewarmNoticeText(
        cacheName: String,
        sourceCount: Int,
        warmed: Int,
        reused: Int,
        ineligible: Int,
        failed: Int,
        total: Int,
        failedSourceCount: Int
    ) -> String {
        var details = "新生成 \(warmed) 个"
        if reused > 0 { details += "，复用已有缓存 \(reused) 个" }
        if ineligible > 0 { details += "，不可处理跳过 \(ineligible) 个" }
        if failed > 0 { details += "，失败 \(failed) 个" }
        if failedSourceCount > 0 { details += "，另有 \(failedSourceCount) 个来源未能列出" }
        return "全部来源的\(cacheName)处理完成：\(sourceCount) 个来源，\(details)，已列出 \(total) 个项目。"
    }

    private static func selectedAssetEmbeddingBatchNoticeText(
        prepared: Int,
        skipped: Int,
        cloudOnly: Int,
        failed: Int
    ) -> String {
        var parts: [String] = []
        if prepared > 0 { parts.append("新准备 \(prepared) 张") }
        if skipped > 0 { parts.append("命中跳过 \(skipped) 张") }
        if cloudOnly > 0 { parts.append("仅云端跳过 \(cloudOnly) 张") }
        if failed > 0 { parts.append("失败 \(failed) 张") }
        if parts.isEmpty {
            return "选中照片特征未准备；浏览和人工标签不受影响。"
        }
        return "选中照片特征已处理：\(parts.joined(separator: "，"))。"
    }

    private func reviewInspectorActions(tagID: UUID, displayName: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("AI 建议")
                .font(.headline)
            Text("当前标签：\(displayName)")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Button("确认属于 (P)") {
                    Task { await model.applyReviewDecision(action: .accept) }
                }
                .persistentHelp("确认所选媒体属于当前审核标签，并进入下一项；快捷键 P。")
                Button("不属于 (X)") {
                    Task { await model.applyReviewDecision(action: .reject) }
                }
                .persistentHelp("确认所选媒体不属于当前审核标签，并进入下一项；快捷键 X。")
                Button("跳过 (U)") {
                    Task { await model.deferReviewSelection() }
                }
                .persistentHelp("跳过所选媒体，不记录标签决定；快捷键 U。")
            }
            .disabled(model.selectedAssetIDs.isEmpty)
        }
    }

    private func availabilityText(_ availability: AssetAvailability) -> String {
        switch availability {
        case .available: "可用"
        case .missing: "文件缺失"
        case .unreadable: "不可读取"
        case .unsupported: "格式不支持"
        case .recycled: "回收站"
        }
    }

    private func sourceIcon(_ state: SourceState) -> String {
        switch state {
        case .active: return "folder"
        case .unavailable: return "externaldrive.badge.exclamationmark"
        case .authorizationRequired: return "lock.trianglebadge.exclamationmark"
        case .disabled: return "pause.circle"
        }
    }

    private func sourceStatusText(_ state: SourceState) -> String? {
        switch state {
        case .active: return nil
        case .unavailable: return "离线"
        case .authorizationRequired: return "需授权"
        case .disabled: return "已停用"
        }
    }

    private func sourceHelpText(_ state: SourceState) -> String {
        switch state {
        case .active: return "来源可用"
        case .unavailable: return "来源当前离线"
        case .authorizationRequired: return "需要重新授权此来源"
        case .disabled: return "来源已停用，已索引照片和人工标签仍保留"
        }
    }

    static func tagBatchMutationNoticeText(
        count: Int,
        tagName: String,
        action: LibraryTagMutationFeedbackKind
    ) -> String {
        let verb: String = switch action {
        case .accepted: "确认"
        case .rejected: "拒绝"
        case .cleared: "清除"
        case .createdAndApplied: "创建并应用"
        }
        return "已为 \(count) 项媒体\(verb)“\(tagName)”"
    }

    private func errorTitle(_ error: LibraryWorkspaceSafeError) -> String {
        switch error {
        case .connectionFailed: return "无法连接照片来源"
        case .scanFailed: return "扫描未完成"
        case .catalogFailed: return "无法读取图库"
        }
    }

    private func openPhotosPrivacySettings() {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos"
        ) else { return }
        NSWorkspace.shared.open(url)
    }
}

struct MediaFavoriteButton: View {
    var motion = InteractionMotion()
    let state: MediaFavoriteState
    let isVisible: Bool
    let action: () -> Void

    var body: some View {
        if state.isFavorite || isVisible {
            Button(action: action) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: state.isFavorite ? "heart.fill" : "heart")
                        .contentTransition(.opacity)
                        .animation(motion.feedback, value: state.isFavorite)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(state.isFavorite ? Color.red : Color.white)
                        .shadow(color: .black.opacity(0.45), radius: 2)
                        .frame(width: 28, height: 28)
                        .background(.black.opacity(0.28), in: Circle())
                    if state.syncStatus == .pending {
                        Image(systemName: "clock.fill")
                            .font(.system(size: 8))
                            .foregroundStyle(.orange)
                            .background(.black, in: Circle())
                    } else if state.syncStatus == .failed {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(.yellow)
                            .background(.black, in: Circle())
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(state.isFavorite ? "取消红心" : "加入红心")
            .accessibilityValue(syncAccessibilityValue)
            .persistentHelp(helpText)
        }
    }

    private var syncAccessibilityValue: String {
        switch state.syncStatus {
        case .localOnly: "仅保存在 ImageAll"
        case .synced: "已与 Apple Photos 同步"
        case .pending: "等待与 Apple Photos 同步"
        case .failed: "Apple Photos 同步失败"
        }
    }

    private var helpText: String {
        let actionText = state.isFavorite ? "取消红心" : "加入红心"
        return "\(actionText)；\(syncAccessibilityValue)。"
    }
}

struct AssetThumbnailPresentationState: Equatable {
    let item: AssetGridItemProjection
    let isSelected: Bool
    let favoriteState: MediaFavoriteState
    let aspectMode: LibraryThumbnailAspectMode
    let usesDownloadedCloudPreview: Bool
    let cacheVersion: Int
    let originalAspectGeneration: Int
    let recoveryGeneration: Int
    let hoverPlaybackIdentity: ObjectIdentifier?
}

@MainActor
private struct AssetThumbnailView: View, @MainActor Equatable {
    let state: AssetThumbnailPresentationState
    let model: LibraryWorkspaceModel
    let hoverPlayback: LibraryVideoHoverPlayback?
    let onSelect: () -> Void
    let onOpen: () -> Void
    @State private var image: NSImage?
    @State private var isCloudOnly = false
    @State private var isHovered = false

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color(nsColor: .controlBackgroundColor)
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: state.aspectMode.imageContentMode)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                } else {
                    Image(systemName: emptyThumbnailSymbol)
                        .font(.title)
                        .foregroundStyle(.secondary)
                }
                if let hoverPlayback
                {
                    LibraryHoverVideoPlaybackView(
                        playback: hoverPlayback,
                        aspectMode: state.aspectMode
                    )
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .overlay {
                RoundedRectangle(cornerRadius: 5)
                    .stroke(isSelected ? Color.accentColor : Color.clear, lineWidth: 3)
            }
            .overlay(alignment: .bottomTrailing) {
                let decisionCount = item.acceptedTagCount + item.rejectedTagCount
                if decisionCount > 0 {
                    Label("\(decisionCount)", systemImage: "tag.fill")
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(.regularMaterial, in: Capsule())
                        .padding(6)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if item.mediaKind == .video {
                    HStack(spacing: 4) {
                        Image(systemName: "play.fill")
                        if let durationMs = item.durationMs {
                            Text(VideoDurationText.format(milliseconds: durationMs))
                                .monospacedDigit()
                        }
                    }
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(.regularMaterial, in: Capsule())
                    .padding(6)
                }
            }
            .accessibilityLabel(item.fileName ?? item.mediaKind.displayName)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
        .aspectRatio(thumbnailFrameAspectRatio, contentMode: .fit)
        .contentShape(Rectangle())
        .gesture(TapGesture().onEnded {
            // macOS selects on the first click. The second click opens that selection.
            guard (NSApp.currentEvent?.clickCount ?? 1) < 2 else { return }
            onSelect()
        })
        .simultaneousGesture(TapGesture(count: 2).onEnded { onOpen() })
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(isSelected ? "已选择" : "未选择")
        .accessibilityHint(
            item.mediaKind == .video
                ? "悬停静音播放；单击选择；双击或选择后按空格查看视频"
                : "选择照片；双击或选择后按空格查看单张照片"
        )
        .conditionalPersistentHelp(
            item.mediaKind == .video ? nil : LibraryAssetDetailText.hoverText(item)
        )
        .accessibilityAction {
            onSelect()
        }
        .accessibilityAction(named: "打开单图预览") {
            onOpen()
        }
        .contextMenu {
            Button(
                model.absolutePathCopyMenuTitle(
                    contextAssetID: item.assetID,
                    surface: .gallery,
                    mediaKind: item.mediaKind
                )
            ) {
                Task {
                    await model.copyAbsolutePaths(
                        contextAssetID: item.assetID,
                        surface: .gallery
                    )
                }
            }
            .persistentHelp(
                model.absolutePathCopyMenuHelp(
                    contextAssetID: item.assetID,
                    surface: .gallery
                )
            )
            Divider()
            Button(state.favoriteState.isFavorite ? "取消红心" : "加入红心") {
                Task { await model.toggleFavorite(assetID: item.assetID) }
            }
        }
        .overlay(alignment: .topTrailing) {
            MediaFavoriteButton(
                state: state.favoriteState,
                isVisible: isHovered || isSelected
            ) {
                Task { await model.toggleFavorite(assetID: item.assetID) }
            }
            .padding(6)
        }
        .task(id: thumbnailLoadID) {
            await loadGridThumbnailWhileVisible()
        }
        .onHover { isInside in
            isHovered = isInside
            if isInside {
                model.beginVideoHover(assetID: item.assetID)
            } else {
                model.endVideoHover(assetID: item.assetID)
            }
        }
        .onDisappear {
            model.endVideoHover(assetID: item.assetID)
        }
    }

    private func loadGridThumbnailWhileVisible() async {
        isCloudOnly = false
        image = nil
        guard item.availability == .available else {
            return
        }

        let aspectMode = state.aspectMode
        if let cachedImage = model.cachedThumbnailImage(
            for: item.assetID,
            contentRevision: item.contentRevision,
            aspectMode: aspectMode
        ) {
            image = cachedImage
            return
        }
        if aspectMode == .square,
           let cached = model.cachedThumbnailData(for: item.assetID, contentRevision: item.contentRevision),
           let cachedImage = LibraryGridThumbnailImageFactory.image(from: cached)
        {
            model.rememberThumbnailImage(
                cachedImage,
                for: item.assetID,
                contentRevision: item.contentRevision,
                aspectMode: aspectMode
            )
            image = cachedImage
            return
        }

        var transientAttempts = 0
        while !Task.isCancelled {
            switch await model.loadThumbnailResultWithRetry(
                assetID: item.assetID,
                contentRevision: item.contentRevision,
                aspectMode: aspectMode
            ) {
            case let .loaded(data):
                guard !Task.isCancelled else { return }
                if let decoded = LibraryGridThumbnailImageFactory.image(from: data) {
                    model.rememberThumbnailImage(
                        decoded,
                        for: item.assetID,
                        contentRevision: item.contentRevision,
                        aspectMode: aspectMode
                    )
                    image = decoded
                    return
                }
                transientAttempts += 1
                if transientAttempts >= 4 {
                    return
                }
                try? await Task.sleep(nanoseconds: 80_000_000)
            case .cloudOnly:
                guard !Task.isCancelled else { return }
                isCloudOnly = true
                return
            case .unavailable:
                return
            case .cancelled:
                if Task.isCancelled {
                    return
                }
                // Remount/scroll cancellation — retry briefly while still visible.
                try? await Task.sleep(nanoseconds: 120_000_000)
                if Task.isCancelled {
                    return
                }
            case .failed:
                // Exhausted transient retries. Stop hammering the loader so
                // sidebar navigation stays responsive; scrolling away and back
                // remounts the cell task and tries again.
                transientAttempts += 1
                if transientAttempts >= 2 {
                    return
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }

    private var thumbnailLoadID: AssetThumbnailLoadID {
        return AssetThumbnailLoadID(
            assetID: item.assetID,
            contentRevision: item.contentRevision,
            availability: item.availability,
            usesDownloadedCloudPreview: state.usesDownloadedCloudPreview,
            cacheVersion: state.cacheVersion,
            aspectMode: state.aspectMode,
            originalAspectCacheGeneration: state.originalAspectGeneration,
            recoveryGeneration: state.recoveryGeneration
        )
    }

    private var thumbnailFrameAspectRatio: CGFloat {
        // Catalog dimensions alone do not prove that the manually generated
        // original-aspect cache exists. Stay square until cache bytes load.
        state.aspectMode.frameAspectRatio(imageSize: image?.size)
    }

    private var emptyThumbnailSymbol: String {
        if isCloudOnly {
            return "icloud.and.arrow.down"
        }
        return placeholderIcon
    }

    private var placeholderIcon: String {
        if item.mediaKind == .video, item.availability == .available {
            return "play.rectangle"
        }
        switch item.availability {
        case .available: return "photo"
        case .missing: return "questionmark.folder"
        case .unreadable: return "exclamationmark.triangle"
        case .unsupported: return "nosign"
        case .recycled: return "trash"
        }
    }

    private var item: AssetGridItemProjection { state.item }
    private var isSelected: Bool { state.isSelected }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.state == rhs.state
    }
}

private struct LibraryHoverVideoPlaybackView: View {
    @ObservedObject var playback: LibraryVideoHoverPlayback
    let aspectMode: LibraryThumbnailAspectMode

    @ViewBuilder
    var body: some View {
        if playback.isReady, !playback.didFail {
            LibraryHoverVideoPlayerView(
                player: playback.player,
                aspectMode: aspectMode
            )
        }
    }
}

private struct LibraryHoverVideoPlayerView: NSViewRepresentable {
    let player: AVPlayer
    let aspectMode: LibraryThumbnailAspectMode

    func makeNSView(context _: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.player = player
        view.videoGravity = videoGravity
        return view
    }

    func updateNSView(_ view: AVPlayerView, context _: Context) {
        view.player = player
        view.controlsStyle = .none
        view.videoGravity = videoGravity
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator _: ()) {
        view.player = nil
    }

    private var videoGravity: AVLayerVideoGravity {
        aspectMode == .square ? .resizeAspectFill : .resizeAspect
    }
}

enum VideoDurationText {
    static func format(milliseconds: Int64) -> String {
        let totalSeconds = max(0, milliseconds / 1_000)
        let hours = totalSeconds / 3_600
        let minutes = (totalSeconds % 3_600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%lld:%02lld:%02lld", hours, minutes, seconds)
        }
        return String(format: "%lld:%02lld", minutes, seconds)
    }
}

private struct AssetThumbnailLoadID: Hashable {
    let assetID: UUID
    let contentRevision: Int
    let availability: AssetAvailability
    let usesDownloadedCloudPreview: Bool
    let cacheVersion: Int
    let aspectMode: LibraryThumbnailAspectMode
    let originalAspectCacheGeneration: Int
    let recoveryGeneration: Int
}

enum LibraryGridThumbnailImageFactory {
    static func image(from data: Data) -> NSImage? {
        guard !data.isEmpty else { return nil }
        if let image = NSImage(data: data) {
            return image
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else {
            return nil
        }
        return NSImage(
            cgImage: cgImage,
            size: NSSize(width: cgImage.width, height: cgImage.height)
        )
    }
}

private struct InspectorPreview: View {
    let assetID: UUID
    @ObservedObject var model: LibraryWorkspaceModel
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            Color(nsColor: .controlBackgroundColor)
            if let displayedImage {
                Image(nsImage: displayedImage)
                    .resizable()
                    .scaledToFit()
            } else {
                cloudPreviewControls
            }
        }
        .frame(maxWidth: .infinity)
        .aspectRatio(4 / 3, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .task(id: assetID) {
            image = nil
            guard let data = await model.previewData(assetID: assetID) else { return }
            image = NSImage(data: data)
        }
    }

    private var displayedImage: NSImage? {
        if case let .downloaded(downloadedAssetID, data) = model.cloudPreviewState,
           downloadedAssetID == assetID
        {
            return NSImage(data: data)
        }
        return image
    }

    @ViewBuilder
    private var cloudPreviewControls: some View {
        switch model.cloudPreviewState {
        case let .available(cloudAssetID) where cloudAssetID == assetID:
            VStack(spacing: 10) {
                Image(systemName: "icloud.and.arrow.down")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text("此照片仅存储在 iCloud")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("从 iCloud 获取预览") {
                    model.downloadCloudPreview(assetID: assetID)
                }
                .buttonStyle(.borderedProminent)
                .persistentHelp("从 iCloud 下载这张照片的临时预览，供本次查看使用。")
            }
        case let .downloading(cloudAssetID, progress) where cloudAssetID == assetID:
            VStack(spacing: 10) {
                ProgressView(value: progress)
                    .frame(maxWidth: 180)
                Text("正在从 iCloud 获取预览 · \(Int(progress * 100))%")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("取消") {
                    model.cancelCloudPreviewDownload(assetID: assetID)
                }
                .persistentHelp("停止下载这张照片的 iCloud 预览。")
            }
        case let .failed(cloudAssetID) where cloudAssetID == assetID:
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.icloud")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text("无法获取 iCloud 预览")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("重试") {
                    model.retryCloudPreviewDownload(assetID: assetID)
                }
                .buttonStyle(.borderedProminent)
                .persistentHelp("重新尝试从 iCloud 获取这张照片的预览。")
            }
        default:
            Image(systemName: "photo")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
        }
    }
}
