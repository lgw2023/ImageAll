import AppKit
import SwiftUI

struct LibraryImageTaskID: Hashable {
    let assetID: UUID
    let contentRevision: Int
    var availability: AssetAvailability? = nil
}

struct SinglePhotoReviewView: View {
    let item: ReviewQueueItemProjection
    @ObservedObject var model: LibraryWorkspaceModel
    let onDelete: () -> Void
    @State private var image: NSImage?

    var body: some View {
        VStack(spacing: 0) {
            SinglePhotoNavigationBar(model: model, onDelete: onDelete)
            Divider()
            ReviewDecisionBar(model: model, displayName: {
                if case let .tagQueue(_, name) = model.reviewMode { return name }
                return "当前标签"
            }())
            .accessibilityIdentifier("singlePhotoReviewActions")
            Divider()
            ZStack {
                Color(nsColor: .windowBackgroundColor)
                if model.selectedMediaKind == .video {
                    LibraryVideoViewer(assetID: item.assetID, contentRevision: item.contentRevision, model: model)
                        .padding(12)
                } else if let image {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                        .padding(24)
                } else {
                    Image(systemName: "photo")
                        .font(.system(size: 48))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("singlePhotoView")
        .accessibilityLabel(item.fileName ?? model.selectedMediaKind.displayName)
        .task(id: LibraryImageTaskID(
            assetID: item.assetID,
            contentRevision: item.contentRevision,
            availability: item.availability
        )) {
            image = nil
            guard model.selectedMediaKind == .image, item.availability == .available,
                  let data = await model.previewData(assetID: item.assetID, contentRevision: item.contentRevision)
            else { return }
            guard !Task.isCancelled else { return }
            image = NSImage(data: data)
        }
    }
}

struct SinglePhotoView: View {
    let item: AssetGridItemProjection
    @ObservedObject var model: LibraryWorkspaceModel
    let onDelete: () -> Void
    @State private var image: NSImage?

    var body: some View {
        VStack(spacing: 0) {
            SinglePhotoNavigationBar(model: model, onDelete: onDelete)
            Divider()
            ZStack {
                Color(nsColor: .windowBackgroundColor)
                if item.mediaKind == .video {
                    LibraryVideoViewer(assetID: item.assetID, contentRevision: item.contentRevision, model: model)
                        .padding(12)
                } else if let image {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                        .padding(24)
                } else {
                    Image(systemName: emptySymbol)
                        .font(.system(size: 48))
                        .foregroundStyle(.secondary)
                }

            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("singlePhotoView")
        .accessibilityLabel(item.fileName ?? item.mediaKind.displayName)
        .task(id: LibraryImageTaskID(
            assetID: item.assetID,
            contentRevision: item.contentRevision,
            availability: item.availability
        )) {
            image = nil
            guard item.mediaKind == .image, item.availability == .available,
                  let data = await model.previewData(assetID: item.assetID, contentRevision: item.contentRevision)
            else {
                return
            }
            guard !Task.isCancelled else { return }
            image = NSImage(data: data)
        }
    }

    private var emptySymbol: String {
        if case let .available(assetID) = model.cloudPreviewState, assetID == item.assetID {
            return "icloud.and.arrow.down"
        }
        if case let .downloading(assetID, _) = model.cloudPreviewState, assetID == item.assetID {
            return "icloud.and.arrow.down"
        }
        if case let .failed(assetID) = model.cloudPreviewState, assetID == item.assetID {
            return "exclamationmark.icloud"
        }
        return placeholderIcon
    }

    private var placeholderIcon: String {
        switch item.availability {
        case .available: return "photo"
        case .missing: return "questionmark.folder"
        case .unreadable: return "exclamationmark.triangle"
        case .unsupported: return "nosign"
        case .recycled: return "trash"
        }
    }
}

private struct SinglePhotoNavigationBar: View {
    @ObservedObject var model: LibraryWorkspaceModel
    let onDelete: () -> Void

    var body: some View {
        if let navigation = model.singlePhotoNavigation {
            HStack(spacing: 12) {
                Button("返回网格", systemImage: "square.grid.2x2") {
                    model.closeSinglePhotoView()
                }
                .persistentHelp("关闭查看并返回当前媒体网格；也可按 Esc。")

                Spacer()

                VStack(spacing: 2) {
                    Text(navigation.fileName)
                        .font(.headline)
                        .lineLimit(1)
                        .persistentHelp("当前\(model.selectedMediaKind.displayName)文件名：\(navigation.fileName)")
                    Text("\(navigation.position) / \(navigation.loadedCount)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(
                            "第 \(navigation.position) 项，已载入 \(navigation.loadedCount) \(model.selectedMediaKind.countingNoun)"
                        )
                }

                Spacer()

                if let assetID = model.primarySelectedAssetID {
                    MediaFavoriteButton(
                        state: model.favoriteState(for: assetID),
                        isVisible: true
                    ) {
                        Task { await model.toggleFavorite(assetID: assetID) }
                    }
                }

                Button(
                    model.selectedMediaKind == .video ? "删除当前视频" : "删除当前照片",
                    systemImage: "trash",
                    role: .destructive
                ) {
                    onDelete()
                }
                .disabled(!model.canDeleteSelectedAssetsImmediately)
                .tint(.red)
                .accessibilityIdentifier("singlePhotoDeleteButton")
                .persistentHelp(
                    model.selectedAssetDeleteDisabledReason
                        ?? "打开删除确认；文件夹原始媒体将永久删除，Apple Photos 资产将由系统移入“最近删除”。也可按 Delete。"
                )

                Button(model.selectedMediaKind == .video ? "上一个视频" : "上一张", systemImage: "chevron.left") {
                    Task { await model.moveSinglePhotoSelection(by: -1) }
                }
                .disabled(!navigation.canMovePrevious)
                .persistentHelp("显示当前列表中的上一项。")

                Button(model.selectedMediaKind == .video ? "下一个视频" : "下一张", systemImage: "chevron.right") {
                    Task { await model.moveSinglePhotoSelection(by: 1) }
                }
                .disabled(!navigation.canMoveNext)
                .persistentHelp("显示当前列表中的下一项。")
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .accessibilityIdentifier("singlePhotoNavigationBar")
        }
    }
}
