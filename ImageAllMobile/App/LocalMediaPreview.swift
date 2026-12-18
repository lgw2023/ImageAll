@preconcurrency import AVKit
import Photos
import SwiftUI

extension LocalShareItem {
    /// Resolve only currently visible user-library media. Never request permission here.
    func visiblePhotoAsset() -> PHAsset? {
        guard let localIdentifier else { return nil }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return nil }
        let options = PHFetchOptions()
        options.includeHiddenAssets = false
        options.includeAssetSourceTypes = .typeUserLibrary
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: options).firstObject,
              asset.mediaType == (isVideo ? .video : .image) else { return nil }
        return asset
    }
}

struct LocalCaptureInfo: View {
    let item: LocalShareItem
    @State private var summary: String?

    var body: some View {
        Text(summary ?? "正在读取拍摄信息…")
            .font(.footnote.monospacedDigit())
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .task(id: item.localIdentifier) {
                guard let asset = item.visiblePhotoAsset() else {
                    summary = "暂时无法读取拍摄信息"
                    return
                }
                var fields = [asset.creationDate?.formatted(date: .numeric, time: .shortened) ?? "拍摄时间未知"]
                if asset.pixelWidth > 0 && asset.pixelHeight > 0 {
                    fields.append("\(asset.pixelWidth) × \(asset.pixelHeight)")
                }
                if item.isVideo, asset.duration.isFinite, asset.duration > 0 {
                    let duration = Duration.seconds(asset.duration)
                    fields.append(duration.formatted(.time(pattern: asset.duration >= 3600 ? .hourMinuteSecond : .minuteSecond)))
                }
                summary = fields.joined(separator: " · ")
            }
    }
}

struct LocalMediaPreview: View {
    let item: LocalShareItem

    var body: some View {
        Group {
            if item.isVideo {
                LocalVideoPreview(item: item)
            } else {
                LocalPhotoThumbnail(item: item, preview: true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black)
        .navigationTitle(item.isVideo ? "视频播放" : "照片预览")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbarColorScheme(.dark, for: .navigationBar)
    }
}

private struct LocalVideoPreview: View {
    let item: LocalShareItem
    @Environment(\.scenePhase) private var phase
    @StateObject private var playback = LocalVideoPlayback()

    var body: some View {
        ZStack {
            switch playback.state {
            case .stopped:
                Button("重新播放", systemImage: "play.fill") { playback.load(item) }
            case .loading:
                ProgressView("正在准备本机视频…")
            case .playing:
                VideoPlayer(player: playback.player)
            case .unavailable(let message):
                ContentUnavailableView {
                    Label("无法播放视频", systemImage: "video.slash")
                } description: {
                    Text(message)
                } actions: {
                    Button("重试") { playback.load(item) }
                }
            }
        }
        .task(id: item.id) { if phase == .active { playback.load(item) } }
        .onChange(of: phase) { _, newPhase in
            if newPhase != .active { playback.stop() }
        }
        .onDisappear { playback.stop() }
    }
}

@MainActor
private final class LocalVideoPlayback: ObservableObject {
    enum State {
        case stopped, loading, playing, unavailable(String)
    }

    @Published private(set) var state: State = .stopped
    let player = AVPlayer()
    private var request: PHImageRequestID?
    private var generation: UUID?
    private var observation: NSKeyValueObservation?

    func load(_ item: LocalShareItem) {
        stop()
        guard item.isVideo, let asset = item.visiblePhotoAsset() else {
            state = .unavailable("请在系统照片中核对视频和访问权限。")
            return
        }
        let token = UUID()
        generation = token
        state = .loading
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = false
        options.version = .current
        request = PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) {
            @Sendable [weak self] candidate, info in
            let cloud = info?[PHImageResultIsInCloudKey] as? Bool == true
            let failed = info?[PHImageErrorKey] != nil || info?[PHImageCancelledKey] as? Bool == true
            Task { @MainActor [weak self] in
                guard let self, generation == token else { return }
                request = nil
                guard let candidate, !failed, item.visiblePhotoAsset() != nil else {
                    stop(message: cloud ? "本机没有可播放的版本，未从 iCloud 下载。" : "请在系统照片中核对视频和访问权限。")
                    return
                }
                player.allowsExternalPlayback = false
                player.replaceCurrentItem(with: candidate)
                observation = candidate.observe(\.status, options: [.initial, .new]) { @Sendable [weak self] item, _ in
                    guard item.status == .failed else { return }
                    Task { @MainActor [weak self] in
                        guard self?.generation == token else { return }
                        self?.stop(message: "本机无法解码这个视频，请在系统照片中核对。")
                    }
                }
                state = .playing
                player.play()
            }
        }
    }

    func stop(message: String? = nil) {
        generation = nil
        if let request { PHImageManager.default().cancelImageRequest(request) }
        request = nil
        observation = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        state = message.map(State.unavailable) ?? .stopped
    }
}
