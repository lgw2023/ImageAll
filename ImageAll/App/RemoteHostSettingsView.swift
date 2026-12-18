import AppKit
import AVKit
import CoreImage.CIFilterBuiltins
import ImageIO
import ImageAllRemoteProtocol
import SwiftUI

@MainActor
final class RemoteHostSettingsModel: ObservableObject {
    struct DeviceRevocationFeedback {
        let message: String
        let isWarning: Bool
    }

    @Published var isEnabled: Bool
    @Published var publicBaseURL: String
    @Published var accountUsername = ""
    @Published var accountPassword = ""
    @Published private(set) var isRunning = false
    @Published private(set) var identityText = "—"
    @Published private(set) var fingerprintText = "—"
    @Published private(set) var offer: RemotePairingOffer?
    @Published private(set) var devices: [RemotePairedDeviceSummary] = []
    @Published private(set) var phoneProjections: [RemoteLocalLibrarySyncStore.Projection] = []
    @Published private(set) var phoneProjectionError: String?
    @Published private(set) var accessAccounts: [RemoteAccessAccountSummary] = []
    @Published private(set) var statusMessage: String?
    @Published private(set) var legacyDebugToken: String?
    @Published private(set) var isApplyingConfiguration = false
    @Published private(set) var isSavingAccount = false
    @Published private(set) var revokingDeviceID: UUID?
    @Published private(set) var deviceRevocationFeedback: DeviceRevocationFeedback?

    private let pairingStore: () async -> RemotePairingStore?
    @Published private(set) var pairingMessage: String?
    @Published private(set) var pairingBusy = false

    init() {
        pairingStore = { await RemoteHostProcessHolder.runningPairingStore() }
        isEnabled = RemoteHostProcessHolder.isEnabled()
        publicBaseURL = UserDefaults.standard.string(
            forKey: RemoteHostProcessHolder.publicBaseURLKey
        ) ?? ""
#if DEBUG
        legacyDebugToken = RemoteHostProcessHolder.currentAccessToken()
#endif
    }

    #if DEBUG
    init(isolatedPairingStore store: RemotePairingStore) {
        pairingStore = { store }
        isEnabled = true
        isRunning = true
        publicBaseURL = ""
    }
    #endif

    func refresh() async {
        pairingMessage = nil
        isEnabled = RemoteHostProcessHolder.isEnabled()
        isRunning = await RemoteHostProcessHolder.isRunning()
        if let identity = await RemoteHostProcessHolder.identitySummary() {
            identityText = identity.hostID.uuidString
            fingerprintText = identity.usesTLS
                ? identity.certificateFingerprintSHA256
                : "（无 TLS，Debug 明文）"
        } else {
            identityText = "—"
            fingerprintText = "—"
        }
        offer = await RemoteHostProcessHolder.currentOffer()
        devices = await RemoteHostProcessHolder.pairedDevices()
        await refreshPhoneProjections()
        accessAccounts = await RemoteHostProcessHolder.accessAccounts()
#if DEBUG
        legacyDebugToken = RemoteHostProcessHolder.currentAccessToken()
#endif
    }

    func refreshPhoneProjections() async {
        do {
            phoneProjections = try await RemoteHostProcessHolder.sharedPhoneProjections()
            phoneProjectionError = nil
        } catch {
            phoneProjectionError = "读取手机分享目录失败：\(error.localizedDescription)"
        }
    }

    func refreshUntilStartupSettles() async {
        await refresh()
        guard isEnabled, !isRunning else { return }

        for _ in 0 ..< 20 {
            do {
                try await Task.sleep(for: .milliseconds(100))
            } catch {
                return
            }
            await refresh()
            if isRunning || !isEnabled {
                return
            }
        }
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        isApplyingConfiguration = true
        statusMessage = enabled ? "正在启动移动 Host…" : "正在停止移动 Host…"
        Task {
            let result = await RemoteHostProcessHolder.setEnabled(enabled)
            await refresh()
            isApplyingConfiguration = false
            statusMessage = lifecycleMessage(
                result,
                running: "移动 Host 已启动，可立即开始配对。",
                stopped: "移动 Host 已停止。"
            )
        }
    }

    func savePublicBaseURL() {
        let trimmed = publicBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            UserDefaults.standard.removeObject(
                forKey: RemoteHostProcessHolder.publicBaseURLKey
            )
            publicBaseURL = ""
            applyStoredConfiguration(
                runningMessage: "已关闭公网入口；Host 已切换为局域网模式。"
            )
            return
        }
        guard let normalized = RemotePublicEndpoint.normalizedHTTPSBaseURL(trimmed) else {
            statusMessage = "公网入口必须是专用域名的根路径 HTTPS URL（标准 443 端口）。"
            return
        }
        UserDefaults.standard.set(
            normalized,
            forKey: RemoteHostProcessHolder.publicBaseURLKey
        )
        publicBaseURL = normalized
        applyStoredConfiguration(
            runningMessage: "公网入口已生效；请生成新的配对二维码。"
        )
    }

    func startPairing() async {
        guard !pairingBusy, offer == nil else { return }
        pairingBusy = true
        defer { pairingBusy = false }
        guard let store = await pairingStore() else {
            pairingMessage = "连接服务尚未就绪，请确认已打开“允许连接”。"
            return
        }
        devices = await store.listDevices()
        pairingMessage = nil
        offer = await store.issueOffer()
    }

    func cancelPairing() async {
        guard !pairingBusy, let previous = offer else { return }
        pairingBusy = true
        defer { pairingBusy = false }
        let store = await pairingStore()
        await store?.cancelOffer(ifMatching: previous.pairingToken)
        await updatePairing(previous)
    }

    func watchPairing() async {
        guard let previous = offer else { return }
        while !Task.isCancelled && offer?.pairingToken == previous.pairingToken {
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            await updatePairing(previous)
        }
    }

    private func updatePairing(_ previous: RemotePairingOffer) async {
        let store = await pairingStore()
        let current = await store?.currentOffer()
        guard current?.pairingToken != previous.pairingToken else { return }
        let pairedID = await store?.pairedDeviceID(forOfferToken: previous.pairingToken)
        let refreshed = await store?.listDevices() ?? []
        guard !Task.isCancelled, offer?.pairingToken == previous.pairingToken else { return }
        if current != nil {
            pairingMessage = nil
        } else if let device = refreshed.first(where: { $0.deviceID == pairedID }) {
            pairingMessage = "配对成功 · \(device.deviceName)"
        } else {
            pairingMessage = "配对码已失效，可重新开始配对。"
        }
        if store != nil { devices = refreshed }
        offer = current
    }

    func revoke(_ deviceID: UUID) async {
        guard revokingDeviceID == nil else { return }
        revokingDeviceID = deviceID
        deviceRevocationFeedback = nil
        defer { revokingDeviceID = nil }

        do {
            switch try await RemoteHostProcessHolder.revoke(deviceID: deviceID) {
            case .revoked:
                deviceRevocationFeedback = .init(message: "已撤销设备", isWarning: false)
            case .alreadyAbsent:
                deviceRevocationFeedback = .init(message: "未找到这台设备，未执行撤销。", isWarning: true)
            }
        } catch RemoteHostProcessHolder.DeviceRevocationError.hostUnavailable {
            deviceRevocationFeedback = .init(
                message: "连接服务未就绪，未撤销设备。设备可能仍有访问权限。", isWarning: true
            )
        } catch {
            deviceRevocationFeedback = .init(
                message: "未能保存撤销。设备可能仍有访问权限，请重试。", isWarning: true
            )
        }
        await refresh()
    }

    func saveAccessAccount() async {
        guard !isSavingAccount else { return }
        let username = accountUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        let wasExisting = accessAccounts.contains { $0.username == username }
        isSavingAccount = true
        defer { isSavingAccount = false }
        do {
            _ = try await RemoteHostProcessHolder.upsertAccessAccount(
                username: username,
                password: accountPassword
            )
            accountUsername = ""
            accountPassword = ""
            accessAccounts = await RemoteHostProcessHolder.accessAccounts()
            statusMessage = wasExisting
                ? "已更新网页账号“\(username)”的密码。"
                : "已将网页账号“\(username)”加入访问白名单。"
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func removeAccessAccount(username: String) async {
        guard !isSavingAccount else { return }
        isSavingAccount = true
        defer { isSavingAccount = false }
        do {
            try await RemoteHostProcessHolder.removeAccessAccount(username: username)
            accessAccounts = await RemoteHostProcessHolder.accessAccounts()
            statusMessage = "已从网页访问白名单移除“\(username)”。"
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func copyOfferJSON() {
        guard let offer,
              let data = try? JSONEncoder().encode(offer),
              let text = String(data: data, encoding: .utf8)
        else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        statusMessage = "配对载荷已复制到剪贴板"
    }

    var webPairingURL: URL? {
        offer.flatMap(RemoteWebCompanionSession.webPairingURL(for:))
    }

    func copyWebPairingURL() {
        guard let url = webPairingURL else {
            statusMessage = "请先保存公网入口并重新开始配对。"
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
        statusMessage = "网页版配对链接已复制；链接中的一次性令牌不会发送给 Cloudflare。"
    }

    var localWebURL: URL {
        RemoteHostProcessHolder.localWebURL
    }

    func openLocalWeb() {
        guard isRunning else {
            statusMessage = "Host 尚未运行，请先启用移动 Host。"
            return
        }
        NSWorkspace.shared.open(localWebURL)
        statusMessage = "已在浏览器打开本机网页版。"
    }

    func copyLocalWebURL() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(localWebURL.absoluteString, forType: .string)
        statusMessage = "本机网页版地址已复制。"
    }

    private func applyStoredConfiguration(runningMessage: String) {
        isApplyingConfiguration = true
        statusMessage = "正在应用 Host 设置…"
        Task {
            let result = await RemoteHostProcessHolder.reloadConfiguration()
            await refresh()
            isApplyingConfiguration = false
            statusMessage = lifecycleMessage(
                result,
                running: runningMessage,
                stopped: "设置已保存；移动 Host 当前关闭。"
            )
        }
    }

    private func lifecycleMessage(
        _ result: RemoteHostProcessHolder.LifecycleResult,
        running: String,
        stopped: String
    ) -> String {
        switch result {
        case .running:
            return running
        case .stopped:
            return stopped
        case .waitingForAttachment:
            return "设置已保存；图库服务就绪后会自动启动 Host。"
        case .superseded:
            return "Host 设置已由更新的操作接管。"
        case let .failed(message):
            return "Host 启动失败：\(message)"
        }
    }
}

struct SharedPhoneDirectoryButton: View {
    let projection: RemoteLocalLibrarySyncStore.Projection
    let deviceName: String?
    var actions = RemoteHostProcessHolder.PhoneDirectory.live
    let onDismiss: () -> Void
    @State private var showingDirectory = false

    var body: some View {
        Button("查看目录") { showingDirectory = true }
            .buttonStyle(.bordered)
            .sheet(isPresented: $showingDirectory, onDismiss: onDismiss) {
                RemotePhoneLibraryView(projection: projection, deviceName: deviceName, actions: actions)
            }
    }
}

struct RemotePhoneLibraryView: View {
    private struct CollectionChoice: Identifiable {
        let id: UUID
        let name: String
    }

    let projection: RemoteLocalLibrarySyncStore.Projection
    let deviceName: String?
    let actions: RemoteHostProcessHolder.PhoneDirectory
    @Environment(\.dismiss) private var dismiss
    @State private var applyingTag = false
    @StateObject private var archiveModel = PhoneArchiveImportModel()
    @State private var searchText = ""
    @State private var previewsOnly = false
    @State private var previewIDs = Set<UUID>()
    @State private var editedProjection: RemoteLocalLibrarySyncStore.Projection?
    @State private var syncEditError: String?
    @State private var collectionCreateAssetID: UUID?
    @State private var newCollectionName = ""
    @State private var collectionRenameChoice: CollectionChoice?
    @State private var collectionRenameProjection: RemoteLocalLibrarySyncStore.Projection?
    @State private var renamedCollectionName = ""
    @State private var sourceLinks: [UUID: PhoneArchiveSourceLink]?
    @State private var archiveLinkError: String?

    private var currentProjection: RemoteLocalLibrarySyncStore.Projection {
        editedProjection ?? projection
    }

    private var knownCollections: [CollectionChoice] {
        let byID = currentProjection.sharedCollectionFacts.reduce(into: [UUID: String]()) {
            result, fact in
            if result[fact.collectionID] == nil {
                result[fact.collectionID] = fact.collectionName
            }
        }
        return byID.map { CollectionChoice(id: $0.key, name: $0.value) }.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private var renamableCollections: [CollectionChoice] {
        knownCollections.filter { collection in
            currentProjection.sharedCollectionFacts.contains { fact in
                fact.collectionID == collection.id && currentProjection.selectedAssetIDs.contains(fact.assetID)
                    && currentProjection.assets.contains { $0.asset.id == fact.assetID
                        && $0.lastVisibleSnapshotSequence == currentProjection.snapshotSequence }
            }
        }
    }

    private var visibleAssets: [RemoteLocalLibrarySyncStore.ProjectedAsset] {
        let candidates = previewsOnly ? currentProjection.assets.filter {
            $0.lastVisibleSnapshotSequence == currentProjection.snapshotSequence && previewIDs.contains($0.id)
        } : currentProjection.assets
        let sorted = candidates.sorted {
            let left = $0.asset.createdAtMs ?? Int64.min
            let right = $1.asset.createdAtMs ?? Int64.min
            return left == right ? $0.id.uuidString < $1.id.uuidString : left > right
        }
        guard !searchText.isEmpty else { return sorted }
        return sorted.filter { projected in
            projected.asset.id.uuidString.localizedCaseInsensitiveContains(searchText)
                || currentProjection.sharedCollectionFacts.contains {
                    $0.assetID == projected.id && $0.included
                        && $0.collectionName.localizedCaseInsensitiveContains(searchText)
                }
                || currentProjection.sharedTagFacts.contains {
                    $0.assetID == projected.id
                        && $0.tagName.localizedCaseInsensitiveContains(searchText)
                }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(deviceName ?? "未配对设备的历史目录")
                        .font(.title3.weight(.semibold))
                    Text("手机分享目录 · \(currentProjection.assets.count) 项 · 快照 \(currentProjection.snapshotSequence)")
                        .foregroundStyle(.secondary)
                    Text("上次接收：\(receivedTime)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("完成") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(applyingTag)
                Button("刷新归档状态", systemImage: "arrow.clockwise") {
                    Task { await refreshArchiveLinks() }
                }
                .disabled(archiveModel.isBusy)
                if !renamableCollections.isEmpty {
                    Menu("重命名共享集合") {
                        ForEach(renamableCollections) { collection in
                            Button(collection.name) {
                                collectionRenameProjection = currentProjection
                                collectionRenameChoice = collection
                                renamedCollectionName = collection.name
                            }
                        }
                    }
                }
            }
            Text("共享标签、ImageAll 集合成员和收藏目标可在 Mac 修改，并等待 iPhone 下次同步；来源 Photos 收藏由 iPhone 另行写回。标有 Mac 已入库归档的项目有独立副本，打开时再次核查。")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if let syncEditError {
                Text(syncEditError).font(.footnote).foregroundStyle(.red)
            }
            if let archiveLinkError {
                Text(archiveLinkError).font(.footnote).foregroundStyle(.orange)
            }
            if let message = archiveModel.message {
                Text(message).font(.footnote).foregroundStyle(.orange)
            }
            let filteredAssets = visibleAssets
            HStack {
                TextField("搜索媒体 ID、集合或标签", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                Text("显示 \(filteredAssets.count) 项")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("只看有预览", isOn: $previewsOnly)
                    .task(id: "\(currentProjection.deviceID)|\(currentProjection.snapshotSequence)|\(previewsOnly)") {
                        previewIDs = []
                        guard previewsOnly else { return }
                        let loaded = await actions.previewIDs(currentProjection.deviceID, currentProjection.snapshotSequence)
                        if !Task.isCancelled { previewIDs = loaded }
                    }
            }
            if filteredAssets.isEmpty {
                ContentUnavailableView(
                    !searchText.isEmpty ? "没有匹配的项目" : (previewsOnly ? "本次目录暂无可查看的预览" : "分享目录暂无可见记录"),
                    systemImage: "photo.on.rectangle.angled"
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(filteredAssets) { projected in
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Image(systemName: projected.asset.mediaKind == .video ? "video" : "photo")
                        Text(projected.asset.id.uuidString)
                            .accessibilityIdentifier("shared-phone.asset.\(projected.id.uuidString)")
                            .font(.system(.caption, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Text(projected.lastVisibleSnapshotSequence == currentProjection.snapshotSequence
                             ? "本次可见" : "当前未观测")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(projected.lastVisibleSnapshotSequence == currentProjection.snapshotSequence
                                ? Color.green : Color.orange)
                    }
                    if projected.lastVisibleSnapshotSequence == currentProjection.snapshotSequence {
                        SharedPhonePreviewRow(device: currentProjection.deviceID,
                                              sequence: currentProjection.snapshotSequence, asset: projected.id,
                                              actions: actions)
                    }
                    if let link = sourceLinks?[projected.id] {
                        if link.matches(projected.asset) {
                            HStack {
                                Label("Mac 已入库归档 · 打开前复验", systemImage: "archivebox.fill")
                                    .font(.caption)
                                    .foregroundStyle(.green)
                                Spacer()
                                Button("打开 Mac 副本") {
                                    Task { await archiveModel.previewLinkedOriginal(link) }
                                }
                                .buttonStyle(.bordered)
                                .disabled(archiveModel.isBusy)
                            }
                        } else {
                            Text("归档身份与当前手机目录不一致，需先对账；不会自动关联。")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    } else if sourceLinks != nil {
                        Text("未找到匹配的 Mac 入库归档")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("shared-phone.unlinked")
                    }
                    if projected.lastVisibleSnapshotSequence < currentProjection.snapshotSequence {
                        Text("保留上次可见记录；可能是权限、离线或来源变化，不代表照片已删除")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let createdAtMs = projected.asset.createdAtMs {
                        Text("拍摄时间：\(Date(timeIntervalSince1970: TimeInterval(createdAtMs) / 1_000).formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    let sharedFavorite = currentProjection.sharedFavoriteFacts.first {
                        $0.assetID == projected.asset.id
                    }
                    Text("共享收藏目标：\(favoriteTarget(sharedFavorite?.target))（版本 \(sharedFavorite?.revision ?? 0)） · 上次目录观测的系统收藏：\(projected.asset.observedFavorite ? "是" : "否")")
                        .font(.caption)
                    Menu("修改共享收藏目标") {
                        Button("收藏") {
                            updateFavorite(
                                assetID: projected.asset.id, target: true,
                                expectedRevision: sharedFavorite?.revision ?? 0
                            )
                        }
                        Button("取消收藏") {
                            updateFavorite(
                                assetID: projected.asset.id, target: false,
                                expectedRevision: sharedFavorite?.revision ?? 0
                            )
                        }
                    }
                    .menuStyle(.borderlessButton)
                    if let sharedFavorite,
                       sharedFavorite.target != projected.asset.observedFavorite {
                        Text("目标与上次来源观测不同；等待 iPhone 确认来源写回与回读")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    let sharedCollections = currentProjection.sharedCollectionFacts.filter {
                        $0.assetID == projected.asset.id && $0.included
                    }
                    if !sharedCollections.isEmpty {
                        Text("共享集合：\(sharedCollections.map(\.collectionName).joined(separator: "、"))")
                            .font(.caption)
                    }
                    if !knownCollections.isEmpty {
                        Menu("修改集合成员") {
                            ForEach(knownCollections) { collection in
                                let current = currentProjection.sharedCollectionFacts.first {
                                    $0.assetID == projected.asset.id
                                        && $0.collectionID == collection.id
                                }
                                Button {
                                    updateCollection(
                                        assetID: projected.asset.id,
                                        collectionID: collection.id,
                                        included: !(current?.included ?? false),
                                        expectedRevision: current?.revision ?? 0
                                    )
                                } label: {
                                    Label(
                                        collection.name,
                                        systemImage: current?.included == true ? "checkmark.circle.fill" : "circle"
                                    )
                                }
                            }
                        }
                        .menuStyle(.borderlessButton)
                    }
                    Button("新建共享 ImageAll 集合并加入此项") {
                        newCollectionName = ""
                        collectionCreateAssetID = projected.asset.id
                    }
                    .buttonStyle(.borderless)
                    .disabled(projected.lastVisibleSnapshotSequence != currentProjection.snapshotSequence)
                    let sharedTags = currentProjection.sharedTagFacts.filter {
                        $0.assetID == projected.asset.id
                    }
                    if !sharedTags.isEmpty {
                        ForEach(sharedTags, id: \.tagID) { fact in
                            HStack {
                                Text("共享标签：\(fact.tagName)（\(decisionName(fact.decision))，版本 \(fact.revision)）")
                                    .font(.caption)
                                Spacer()
                                Group {
                                    Button("接受") { updateTag(fact, decision: .accepted) }
                                        .disabled(fact.decision == .accepted)
                                    Button("拒绝") { updateTag(fact, decision: .rejected) }
                                        .disabled(fact.decision == .rejected)
                                    Button("清除") { updateTag(fact, decision: .cleared) }
                                        .disabled(fact.decision == .cleared)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(applyingTag || deviceName == nil
                                    || projected.lastVisibleSnapshotSequence != currentProjection.snapshotSequence
                                    || !currentProjection.selectedAssetIDs.contains(projected.id))
                            }
                        }
                    }
                    if Dictionary(uniqueKeysWithValues: sharedTags.map { ($0.tagID, $0.decision) })
                        != Dictionary(uniqueKeysWithValues: projected.asset.tagDecisions.map {
                            ($0.tagID, $0.decision)
                        }) {
                        Text("手机上次目录快照与共享标签不同，等待逐项同步或冲突处理")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                .padding(.vertical, 5)
                }
            }
        }
        .padding(20)
        .frame(minWidth: 680, idealWidth: 780, minHeight: 480, idealHeight: 660)
        .interactiveDismissDisabled(applyingTag)
        .onChange(of: projection.sharedTagFacts) { _, _ in editedProjection = nil }
        .onChange(of: projection.sharedCollectionFacts) { _, _ in editedProjection = nil }
        .onChange(of: projection.sharedFavoriteFacts) { _, _ in editedProjection = nil }
        .onChange(of: projection.snapshotSequence) { _, _ in editedProjection = nil }
        .task(id: "\(projection.installID.uuidString)|\(projection.sourceEpoch.uuidString)|\(projection.snapshotSequence)") {
            await refreshArchiveLinks()
        }
        .sheet(item: $archiveModel.preview, onDismiss: { archiveModel.dismissPreview() }) { preview in
            PhoneArchivePreviewSheet(preview: preview)
        }
        .alert("新建手机共享 ImageAll 集合", isPresented: Binding(
            get: { collectionCreateAssetID != nil },
            set: { if !$0 { collectionCreateAssetID = nil } }
        )) {
            TextField("集合名称", text: $newCollectionName)
            Button("创建并加入") {
                if let assetID = collectionCreateAssetID {
                    createCollection(assetID: assetID, name: newCollectionName)
                }
                collectionCreateAssetID = nil
            }
            .disabled(newCollectionName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("取消", role: .cancel) { collectionCreateAssetID = nil }
        } message: {
            Text("会在手机 ImageAll 中建立集合及此项成员关系；手机下次手动同步后生效。不会创建 Photos 来源相册。")
        }
        .alert("重命名共享 ImageAll 集合", isPresented: Binding(
            get: { collectionRenameChoice != nil },
            set: { if !$0 { collectionRenameChoice = nil } }
        )) {
            TextField("集合新名称", text: $renamedCollectionName)
            Button("重命名") {
                if let collection = collectionRenameChoice {
                    renameCollection(collection, to: renamedCollectionName)
                }
                collectionRenameChoice = nil
            }
            .disabled(renamedCollectionName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("取消", role: .cancel) { collectionRenameChoice = nil }
        } message: {
            Text("仅修改此 Mac 创建的共享 ImageAll 集合名称；手机下次手动同步后应用，不改来源 Photos 相册。")
        }
        .onDisappear { archiveModel.dismissPreview() }
    }

    private func refreshArchiveLinks() async {
        sourceLinks = nil
        guard let importer = PhoneArchiveImportProcessHolder.importer() else {
            archiveLinkError = "图库尚未就绪，暂不能核对 Mac 归档状态。"
            return
        }
        do {
            let links = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.sourceLinks(
                    sourceInstallID: projection.installID,
                    sourceEpoch: projection.sourceEpoch
                )
            }
            if !links.isEmpty { await archiveModel.refresh() }
            guard !Task.isCancelled else { return }
            sourceLinks = links
            archiveLinkError = nil
        } catch {
            archiveLinkError = "核对 Mac 归档身份失败：\(error.localizedDescription)"
        }
    }

    private func favoriteTarget(_ target: Bool?) -> String {
        guard let target else { return "未指定" }
        return target ? "收藏" : "取消收藏"
    }

    private var receivedTime: String {
        guard let milliseconds = projection.acceptedAtMs else { return "时间未知" }
        return Date(timeIntervalSince1970: TimeInterval(milliseconds) / 1_000)
            .formatted(date: .abbreviated, time: .shortened)
    }

    private func decisionName(_ decision: RemoteLocalLibraryDecision) -> String {
        switch decision {
        case .accepted: "接受"
        case .rejected: "拒绝"
        case .cleared: "清除"
        }
    }

    private func updateTag(
        _ fact: RemoteLocalLibrarySyncStore.SharedTagFact,
        decision: RemoteLocalLibraryDecision
    ) {
        guard !applyingTag else { return }
        let scope = currentProjection
        applyingTag = true
        Task {
            defer { applyingTag = false }
            do {
                editedProjection = try await actions.setTag(scope, fact, decision)
                syncEditError = nil
            } catch {
                syncEditError = "更新共享标签失败：\(error.localizedDescription)"
            }
        }
    }

    private func updateCollection(
        assetID: UUID, collectionID: UUID,
        included: Bool, expectedRevision: Int64
    ) {
        Task {
            do {
                editedProjection = try await RemoteHostProcessHolder.setSharedPhoneCollectionMembership(
                    deviceID: currentProjection.deviceID, assetID: assetID,
                    collectionID: collectionID, included: included,
                    expectedRevision: expectedRevision
                )
                syncEditError = nil
            } catch {
                syncEditError = "更新共享集合成员失败：\(error.localizedDescription)"
            }
        }
    }

    private func createCollection(assetID: UUID, name: String) {
        let expected = currentProjection
        let collectionID = UUID()
        Task {
            do {
                editedProjection = try await RemoteHostProcessHolder.createSharedPhoneCollection(
                    deviceID: expected.deviceID, assetID: assetID,
                    collectionID: collectionID,
                    collectionName: name.trimmingCharacters(in: .whitespacesAndNewlines),
                    expectedInstallID: expected.installID,
                    expectedSourceEpoch: expected.sourceEpoch,
                    expectedScopeRevision: expected.scopeRevision,
                    expectedSnapshotSequence: expected.snapshotSequence
                )
                syncEditError = nil
            } catch {
                syncEditError = "新建共享集合失败：\(error.localizedDescription)"
            }
        }
    }

    private func renameCollection(_ collection: CollectionChoice, to name: String) {
        guard let expected = collectionRenameProjection else { return }
        Task {
            do {
                editedProjection = try await RemoteHostProcessHolder.renameSharedPhoneCollection(
                    deviceID: expected.deviceID,
                    collectionID: collection.id,
                    expectedName: collection.name,
                    newName: name.trimmingCharacters(in: .whitespacesAndNewlines),
                    expectedSourceEpoch: expected.sourceEpoch,
                    expectedScopeRevision: expected.scopeRevision,
                    expectedSnapshotSequence: expected.snapshotSequence,
                    expectedChangeCursor: expected.collectionChangeCursor
                )
                syncEditError = nil
            } catch {
                syncEditError = "重命名共享集合失败：\(error.localizedDescription)"
            }
        }
    }

    private func updateFavorite(
        assetID: UUID, target: Bool, expectedRevision: Int64
    ) {
        Task {
            do {
                editedProjection = try await RemoteHostProcessHolder.setSharedPhoneFavoriteTarget(
                    deviceID: currentProjection.deviceID, assetID: assetID,
                    target: target, expectedRevision: expectedRevision
                )
                syncEditError = nil
            } catch {
                syncEditError = "更新共享收藏目标失败：\(error.localizedDescription)"
            }
        }
    }
}

struct RemoteHostSettingsView: View {
    var motion = InteractionMotion()
    @StateObject private var model = RemoteHostSettingsModel()

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                settingsCard {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack {
                            Label("从 iPhone 导入", systemImage: "iphone.and.arrow.forward")
                                .font(.title3.weight(.semibold))
                            Spacer()
                            Toggle("允许连接", isOn: Binding(
                                get: { model.isEnabled }, set: { model.setEnabled($0) }
                            ))
                            .toggleStyle(.switch)
                            .disabled(model.isApplyingConfiguration)
                        }
                        DevicePhotoConnectionCard()
                        Divider()
                        PhoneArchiveImportCard()
                        VStack(alignment: .leading, spacing: 0) {
                            if let statusMessage = model.statusMessage {
                                Text(statusMessage).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .animation(motion.feedback, value: model.statusMessage)
                    }
                }
                settingsCard {
                    DisclosureGroup("iPhone 分享目录与预览") { phoneSharesCard }
                }
                settingsCard { RemotePairingCard(model: model) }
                pairedDevicesCard
                publicEndpointCard
                accessAccountsCard
                localEndpointCard
                settingsCard {
                    DisclosureGroup("连接服务诊断") { hostOverviewCard }
                }
            }
            .frame(maxWidth: 680)
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .task { await model.refreshUntilStartupSettles() }
    }

    private var hostOverviewCard: some View {
        settingsCard {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.accentColor.opacity(0.13))
                        Image(systemName: "iphone.and.arrow.forward")
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                    }
                    .frame(width: 46, height: 46)

                    VStack(alignment: .leading, spacing: 3) {
                        Text("移动 Host")
                            .font(.title3.weight(.semibold))
                        Text("让 iPhone 和网页端安全访问这台 Mac 上的 ImageAll")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 12)

                    statusPill

                    Toggle(
                        "启用移动 Host",
                        isOn: Binding(
                            get: { model.isEnabled },
                            set: { model.setEnabled($0) }
                        )
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .disabled(model.isApplyingConfiguration)
                    .accessibilityLabel("启用移动 Host")
                }

                Divider()

                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 10) {
                        technicalDetail("Host ID", value: model.identityText)
                        technicalDetail("证书指纹", value: model.fingerprintText)
#if DEBUG
                        if let token = model.legacyDebugToken {
                            technicalDetail("Debug Token", value: token)
                        }
#endif
                    }
                    .padding(.top, 10)
                } label: {
                    Label("Host 身份与证书", systemImage: "checkmark.shield")
                        .font(.callout.weight(.medium))
                }
            }
        }
    }

    private var publicEndpointCard: some View {
        settingsCard {
            VStack(alignment: .leading, spacing: 14) {
                sectionHeading(
                    "公网访问",
                    subtitle: "通过专用 HTTPS 域名，在蜂窝网络或外网连接",
                    systemImage: "globe"
                )

                HStack(spacing: 10) {
                    Image(systemName: "lock.fill")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)

                    TextField(
                        "https://imageall.example.com",
                        text: $model.publicBaseURL
                    )
                    .textFieldStyle(.plain)

                    Button("保存") {
                        model.savePublicBaseURL()
                    }
                    .buttonStyle(.bordered)
                    .disabled(model.isApplyingConfiguration)
                    .persistentHelp("保存公网入口并重新加载移动 Host。")
                }
                .padding(.leading, 11)
                .padding(.trailing, 6)
                .padding(.vertical, 6)
                .background(.background, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .stroke(.separator, lineWidth: 1)
                }

                if let activeURL = model.offer?.publicBaseURL {
                    Label {
                        Text("当前生效：\(activeURL)")
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    } icon: {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Text("使用 Cloudflare 等出站 Tunnel 时填写专用 HTTPS 根域名。留空则仅允许局域网连接。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if model.isRunning,
                   model.offer?.publicBaseURL == nil,
                   model.publicBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                {
                    Label(
                        "局域网连接超时时，请在系统防火墙中允许 ImageAll 接收入站连接。",
                        systemImage: "exclamationmark.shield"
                    )
                    .font(.footnote)
                    .foregroundStyle(.orange)
                }
            }
        }
    }

    private var localEndpointCard: some View {
        settingsCard {
            VStack(alignment: .leading, spacing: 14) {
                sectionHeading(
                    "本机调试",
                    subtitle: "绕过公网链路，直接在这台 Mac 的浏览器访问",
                    systemImage: "desktopcomputer"
                )

                HStack(spacing: 10) {
                    Image(systemName: "network")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)

                    Text(model.localWebURL.absoluteString)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)

                    Spacer()

                    Button {
                        model.copyLocalWebURL()
                    } label: {
                        Label("复制", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.bordered)

                    Button {
                        model.openLocalWeb()
                    } label: {
                        Label("打开", systemImage: "safari")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.isRunning)
                }
                .padding(12)
                .background(
                    .secondary.opacity(0.055),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )

                Text("该 HTTP 端口只绑定 127.0.0.1，局域网和公网设备无法访问；登录账号与公网网页版共用同一份白名单。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var accessAccountsCard: some View {
        settingsCard {
            VStack(alignment: .leading, spacing: 16) {
                sectionHeading(
                    "网页访问白名单",
                    subtitle: "账号密码可直接登录网页版，无需配对码或设备 token",
                    systemImage: "person.badge.key"
                )

                VStack(spacing: 10) {
                    TextField("账号名（3–64 个字符）", text: $model.accountUsername)
                        .textContentType(.username)
                        .textFieldStyle(.roundedBorder)

                    SecureField("账号密码（至少 8 个字符）", text: $model.accountPassword)
                        .textContentType(.newPassword)
                        .textFieldStyle(.roundedBorder)

                    HStack {
                        Text("输入已有账号名可随时更新密码。密码只保存为加盐派生值。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            Task { await model.saveAccessAccount() }
                        } label: {
                            if model.isSavingAccount {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Label("添加或更新", systemImage: "plus")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(
                            model.isSavingAccount
                                || model.accountUsername
                                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                || model.accountPassword.isEmpty
                        )
                    }
                }
                .padding(14)
                .background(
                    .secondary.opacity(0.055),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )

                if model.accessAccounts.isEmpty {
                    Label(
                        "尚未添加网页账号；当前仍可使用一次性配对码。",
                        systemImage: "person.crop.circle.badge.questionmark"
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(model.accessAccounts.enumerated()), id: \.element.id) {
                        index,
                        account in
                        if index > 0 {
                            Divider()
                        }
                        HStack(spacing: 12) {
                            Image(systemName: "person.crop.circle.fill")
                                .font(.title3)
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 28)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(account.username)
                                    .font(.callout.weight(.medium))
                                Text("可使用账号密码直接访问")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            Spacer()

                            Button("移除", role: .destructive) {
                                Task {
                                    await model.removeAccessAccount(
                                        username: account.username
                                    )
                                }
                            }
                            .buttonStyle(.bordered)
                            .disabled(model.isSavingAccount)
                            .persistentHelp("立即停止此账号访问网页版。")
                        }
                    }
                }
            }
        }
    }

    private var pairedDevicesCard: some View {
        settingsCard {
            VStack(alignment: .leading, spacing: 14) {
                sectionHeading(
                    "已配对设备",
                    subtitle: model.devices.isEmpty ? "还没有设备获得访问权限" : "管理可以访问此 Host 的设备",
                    systemImage: "iphone.gen3"
                )

                if let feedback = model.deviceRevocationFeedback {
                    Text(feedback.message)
                        .font(.footnote)
                        .foregroundStyle(feedback.isWarning ? Color.orange : Color.secondary)
                        .accessibilityIdentifier("pairedDeviceRevocationStatus")
                }

                if model.devices.isEmpty {
                    Text("新设备完成扫码配对后会显示在这里。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(model.devices.enumerated()), id: \.element.id) { index, device in
                        if index > 0 {
                            Divider()
                        }

                        HStack(spacing: 12) {
                            Image(systemName: "iphone")
                                .font(.title3)
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 28)

                            VStack(alignment: .leading, spacing: 3) {
                                Text(device.deviceName)
                                    .font(.callout.weight(.medium))
                                Text(device.deviceID.uuidString)
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .textSelection(.enabled)
                            }

                            Spacer()

                            Button(model.revokingDeviceID == device.id ? "正在撤销…" : "撤销", role: .destructive) {
                                Task { await model.revoke(device.id) }
                            }
                            .buttonStyle(.bordered)
                            .disabled(model.revokingDeviceID != nil || model.isApplyingConfiguration)
                            .persistentHelp("在连接服务运行时保存撤销；成功后这台设备需要重新配对。")
                        }
                    }
                }
            }
        }
    }

    private var phoneSharesCard: some View {
        settingsCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    sectionHeading(
                        "来自 iPhone 的分享目录",
                        subtitle: "显示上次手动提交的目录与整理信息；原件仍保留在手机",
                        systemImage: "photo.on.rectangle.angled"
                    )
                    Spacer()
                    Button("刷新") { Task { await model.refreshPhoneProjections() } }
                        .buttonStyle(.bordered)
                }

                if let error = model.phoneProjectionError {
                    Text(error).font(.footnote).foregroundStyle(.red)
                } else if model.phoneProjections.isEmpty {
                    Text("尚未收到手机分享目录。iPhone 需先选择资产并手动提交。")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    ForEach(model.phoneProjections) { projection in
                        HStack(spacing: 12) {
                            Image(systemName: "iphone.gen3")
                                .foregroundStyle(Color.accentColor)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(model.devices.first(where: {
                                    $0.deviceID == projection.deviceID
                                })?.deviceName ?? "已撤销或离线的 iPhone")
                                    .font(.callout.weight(.medium))
                                Text("保留目录 \(projection.assets.count) 项 · 已选择 \(projection.selectedAssetIDs.count) 项 · 上次提交 \(projectionTime(projection.acceptedAtMs))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            SharedPhoneDirectoryButton(
                                projection: projection,
                                deviceName: model.devices.first { $0.deviceID == projection.deviceID }?.deviceName
                            ) { Task { await model.refreshPhoneProjections() } }
                        }
                        .padding(.vertical, 5)
                    }
                }
            }
        }
    }

    private func projectionTime(_ milliseconds: Int64?) -> String {
        guard let milliseconds else { return "时间未知" }
        return Date(timeIntervalSince1970: TimeInterval(milliseconds) / 1_000)
            .formatted(date: .abbreviated, time: .shortened)
    }

    @ViewBuilder
    private var statusPill: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(model.isRunning ? Color.green : Color.secondary.opacity(0.65))
                .frame(width: 7, height: 7)
            Text(model.isApplyingConfiguration ? "正在更新" : (model.isRunning ? "运行中" : "已停止"))
                .font(.caption.weight(.medium))
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.secondary.opacity(0.08), in: Capsule())
    }

    private func statusBanner(_ message: String) -> some View {
        Label(message, systemImage: model.isApplyingConfiguration ? "arrow.triangle.2.circlepath" : "info.circle.fill")
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color.accentColor.opacity(0.12), lineWidth: 1)
            }
    }

    private func settingsCard<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(.separator.opacity(0.75), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.035), radius: 10, y: 3)
    }

    private func technicalDetail(_ label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(.caption, design: .monospaced))
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
    }
}

private func sectionHeading(
    _ title: String,
    subtitle: String,
    systemImage: String
) -> some View {
    HStack(alignment: .top, spacing: 10) {
        Image(systemName: systemImage)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(Color.accentColor)
            .frame(width: 22, height: 22)

        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.headline)
            Text(subtitle)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct RemotePairingCard: View {
    @ObservedObject var model: RemoteHostSettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                sectionHeading(
                    "连接新设备",
                    subtitle: model.offer == nil
                        ? "生成约 5 分钟有效的一次性二维码"
                        : "二维码已就绪，使用 ImageAll 移动端扫描",
                    systemImage: "qrcode.viewfinder"
                )

                Spacer()

                if model.offer == nil {
                    Button {
                        Task { await model.startPairing() }
                    } label: {
                        Label("开始配对", systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.isRunning || model.pairingBusy)
                    .persistentHelp("生成一次性配对信息，供移动端安全连接这台 Mac。")
                } else {
                    Button("取消配对", role: .destructive) {
                        Task { await model.cancelPairing() }
                    }
                    .buttonStyle(.bordered)
                    .disabled(model.pairingBusy)
                    .persistentHelp("作废当前尚未完成的配对信息。")
                }
            }

            if let message = model.pairingMessage {
                Text(message).font(.callout).accessibilityIdentifier("pairing-result")
            }
            if let offer = model.offer {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 22) {
                        pairingQRCode(offer)
                        pairingDetails(offer)
                    }

                    VStack(alignment: .leading, spacing: 18) {
                        pairingQRCode(offer)
                        pairingDetails(offer)
                    }
                }
            } else if model.pairingMessage == nil {
                HStack(spacing: 12) {
                    Image(systemName: model.isRunning ? "iphone.gen3" : "power")
                        .font(.title2)
                        .foregroundStyle(.tertiary)
                        .frame(width: 34)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.isRunning ? "尚未开始配对" : "移动 Host 当前未运行")
                            .font(.callout.weight(.medium))
                        Text(model.isRunning ? "在 iPhone 打开“Mac 图库”，选择“改用网络连接”，再扫描配对二维码。" : "请先在页面顶部打开“允许连接”。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .task(id: model.offer?.pairingToken) { await model.watchPairing() }
    }

    private func pairingQRCode(_ offer: RemotePairingOffer) -> some View {
        Group {
            if let image = qrImage(for: offer) {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.none)
                    .frame(width: 176, height: 176)
                    .padding(12)
                    .background(.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(.separator, lineWidth: 1)
                    }
                    .accessibilityLabel("移动 Host 配对二维码")
            }
        }
    }

    private func pairingDetails(_ offer: RemotePairingOffer) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("等待设备扫描", systemImage: "dot.radiowaves.left.and.right")
                .font(.callout.weight(.medium))
                .foregroundStyle(Color.accentColor)

            pairingValue("配对码", value: offer.pairingToken)

            HStack(spacing: 22) {
                compactValue("端口", value: String(offer.listenPort))
                compactValue("TLS", value: offer.usesTLS ? "已启用" : "未启用")
            }

            if let publicBaseURL = offer.publicBaseURL {
                pairingValue("公网入口", value: publicBaseURL)
            }

            HStack(spacing: 8) {
                Button {
                    model.copyOfferJSON()
                } label: {
                    Label("复制配对信息", systemImage: "doc.on.doc")
                }
                .buttonStyle(.bordered)
                .persistentHelp("把当前配对信息复制到剪贴板，便于手动传给移动端。")

                Button {
                    model.copyWebPairingURL()
                } label: {
                    Label("复制网页链接", systemImage: "link")
                }
                .buttonStyle(.bordered)
                .disabled(model.webPairingURL == nil)
                .persistentHelp("复制可在 Safari 中打开的一次性配对链接。")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func pairingValue(_ label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(.caption, design: .monospaced))
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
    }

    private func compactValue(_ label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.callout.weight(.medium))
        }
    }

    private func qrImage(for offer: RemotePairingOffer) -> NSImage? {
        guard let data = try? JSONEncoder().encode(offer),
              let filter = CIFilter(name: "CIQRCodeGenerator")
        else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let rep = NSCIImageRep(ciImage: scaled)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}

struct PhoneArchivePreview: Identifiable {
    let id: UUID
    let title: String
    let url: URL
    let isVideo: Bool
    let resources: [PhoneArchivePreviewResource]
    let preferredResourceID: UUID
    let sourceMetadata: ImageAllMigrationSourceMetadata?
    let facts: PhoneArchiveImportedFacts
}

@MainActor
final class PhoneArchiveImportModel: ObservableObject {
    @Published private(set) var batches: [PhoneArchiveImportedBatch] = []
    @Published private(set) var items: [PhoneArchiveImportedItem] = []
    @Published private(set) var selectedBatchID: UUID?
    @Published private(set) var latestValidationRecord: PhoneArchiveValidationRecord?
    @Published private(set) var latestCompletionReceipt: PhoneArchiveCompletionReceipt?
    @Published private(set) var latestIndependentBackup: PhoneArchiveIndependentBackup?
    @Published private(set) var backupIsCurrent = false
    @Published private(set) var sourceCleanupPreflight: PhoneArchiveSourceCleanupPreflight?
    @Published private(set) var completionReceiptIsCurrent = false
    @Published private(set) var isBusy = false
    @Published private(set) var isRefreshing = false
    @Published private(set) var message: String?
    @Published var transferMaximumGiB = RemoteHostProcessHolder.migrationTransferMaximumGiB()
    @Published var receiveDirectoryError: String?
    @Published var importError: String?
    @Published private(set) var isImporting = false
    @Published private(set) var savedTransferMaximumGiB = RemoteHostProcessHolder.migrationTransferMaximumGiB()
    @Published private(set) var transferTargetPath: String? =
        RemoteHostProcessHolder.migrationTransferTargetURL()?.path
    @Published private(set) var hostJobs: [ImageAllMigrationHostJob] = []
    @Published private(set) var legacyReceiveError: String?
    @Published private(set) var sealedTransfers: [ImageAllMigrationTransferSealedArchive] = []
    @Published private(set) var galleryOriginalURLs: [UUID: URL] = [:]
    @Published var preview: PhoneArchivePreview?
    private var previewScopedParent: URL?
    private var galleryScopedParent: URL?
    private var galleryLoadGeneration = UUID()

    var selectedBatch: PhoneArchiveImportedBatch? {
        batches.first { $0.id == selectedBatchID }
    }

    func informationBackup(restore: Bool) async {
        guard !isBusy, let importer = PhoneArchiveImportProcessHolder.importer() else { return }
        var backup: URL?
        if restore {
            backup = await chooseDirectory(title: "选择来源信息备份", message: "将核验备份并恢复到新目录，不替换当前图库。原件需另行保存。")
            guard let backup, !isProtectedPhotoVolume(backup) else { return }
        }
        guard let parent = await chooseDirectory(title: restore ? "选择隔离恢复位置" : "选择信息备份位置",
            message: "创建一个新目录，保存图库与来源整理信息；不复制照片原件，不改动当前图库。"),
              !isProtectedPhotoVolume(parent) else { return }
        let parentAccess = parent.startAccessingSecurityScopedResource()
        let backupAccess = backup?.startAccessingSecurityScopedResource() ?? false
        isBusy = true
        defer {
            isBusy = false
            if parentAccess { parent.stopAccessingSecurityScopedResource() }
            if backupAccess { backup?.stopAccessingSecurityScopedResource() }
        }
        do {
            if let backup {
                let destination = parent.appendingPathComponent("ImageAll-Restored-\(UUID().uuidString.lowercased())")
                _ = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                    try PhoneSourceInformationBackup.restore(from: backup, to: destination)
                }
                message = "来源信息已核验并恢复到 \(destination.path)。当前图库未切换；照片原件不在信息备份中，需保留对应归档。"
            } else {
                let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1"
                let destination = try await RemoteHostProcessHolder.createInformationBackup(
                    database: importer.database, parent: parent, appVersion: version)
                message = "来源信息备份已完成并通过完整性核验：\(destination.path)。包含图库与整理信息，不含照片原件，请另行保留原件归档。"
            }
        } catch { message = "来源信息操作未完成：\(error.localizedDescription)" }
    }

    func refresh(includeLegacy: Bool = true) async {
        guard !isBusy, !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        await refreshSealedTransfers(includeLegacy: includeLegacy)
        guard let importer = PhoneArchiveImportProcessHolder.importer() else {
            message = "图库尚未就绪，请稍后重试。"
            return
        }
        do {
            let loaded = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.importedBatches()
            }
            if message == "图库尚未就绪，请稍后重试。" { message = nil }
            batches = loaded
            if let selectedBatchID, loaded.contains(where: { $0.id == selectedBatchID }) {
                await select(selectedBatchID)
            } else if let first = loaded.first {
                await select(first.id)
            } else {
                selectedBatchID = nil
                items = []
            }
            await refreshSealedTransfers(includeLegacy: includeLegacy)
        } catch {
            message = "读取导入记录失败：\(error.localizedDescription)"
        }
    }

    func chooseNetworkReceiveDirectory() async {
        guard !isBusy, !isRefreshing else { return }
        isBusy = true
        receiveDirectoryError = nil
        defer { isBusy = false }
        guard let target = await chooseDirectory(
            title: "选择 iPhone 照片接收目录",
            message: "USB 和网络收到的照片与信息都将保存在这里；请选择与已有来源目录分离且空间充足的目录。"
        ) else { return }
        guard let importer = PhoneArchiveImportProcessHolder.importer() else {
            message = "图库尚未就绪，请稍后重试。"
            receiveDirectoryError = message
            return
        }
        do {
            let access = target.startAccessingSecurityScopedResource()
            defer { if access { target.stopAccessingSecurityScopedResource() } }
            try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.validateTargetDirectory(target)
            }
            let result = try await RemoteHostProcessHolder.configureMigrationTransferTarget(target)
            transferTargetPath = target.path
            switch result {
            case .running:
                message = "照片接收已启用；手机连接此 Mac 后可导入照片与信息。"
            case .failed(let detail):
                message = "接收目录已保存，但接收服务启动失败：\(detail)"
                receiveDirectoryError = message
            case .stopped, .waitingForAttachment, .superseded:
                message = "接收目录已保存；Host 尚未运行，请先启动 Mac 远程服务。"
            }
            await refreshSealedTransfers()
        } catch {
            message = "照片接收目录未启用：\(error.localizedDescription)"
            receiveDirectoryError = message
        }
    }

    func sourceCollectionPath(_ node: ImageAllMigrationAppleCollection,
                              catalog: [ImageAllMigrationAppleCollection]) -> String {
        let byID = Dictionary(catalog.map { ($0.localIdentifier, $0) }, uniquingKeysWith: { first, _ in first })
        var titles = [node.title ?? "未命名"]
        var parent = node.parentLocalIdentifier
        while let id = parent, let folder = byID[id], titles.count <= 128 {
            titles.append(folder.title ?? "未命名文件夹")
            parent = folder.parentLocalIdentifier
        }
        return titles.reversed().joined(separator: " / ")
    }

    func applyTransferMaximum() async {
        guard !isBusy, !isRefreshing else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            let result = try await RemoteHostProcessHolder.configureMigrationTransferMaximumGiB(transferMaximumGiB)
            savedTransferMaximumGiB = RemoteHostProcessHolder.migrationTransferMaximumGiB()
            switch result {
            case .running:
                message = "批次容量上限已生效；手机可重试原批次，已接收资源保留。"
            case .failed(let detail):
                message = "容量上限已保存，但接收器更新失败：\(detail)"
            case .stopped, .waitingForAttachment, .superseded:
                message = "容量上限已保存，将在网络接收器就绪后采用。"
            }
        } catch { message = "容量上限未保存：\(error.localizedDescription)" }
    }

    func refreshSealedTransfers(includeLegacy: Bool = true) async {
        guard let target = RemoteHostProcessHolder.migrationTransferTargetURL() else {
            transferTargetPath = nil
            sealedTransfers = []
            hostJobs = []
            return
        }
        if transferTargetPath != target.path { transferTargetPath = target.path }
        let access = target.startAccessingSecurityScopedResource()
        defer { if access { target.stopAccessingSecurityScopedResource() } }
        do {
            let receiver = try PhoneHostImportReceivers.shared.receiver(at: target)
            let refreshedJobs = try await receiver.hostJobs()
            if hostJobs != refreshedJobs { hostJobs = refreshedJobs }
            if message?.hasPrefix("读取网络接收记录失败：") == true { message = nil }
            if includeLegacy {
                let managed = Set(hostJobs.map(\.id))
                do {
                    sealedTransfers = try await receiver.sealedArchives().filter { !managed.contains($0.id) }
                    legacyReceiveError = nil
                } catch {
                    sealedTransfers = []
                    legacyReceiveError = "读取旧版接收记录失败：\(error.localizedDescription)"
                }
            }
        } catch {
            sealedTransfers = []
            message = "读取网络接收记录失败：\(error.localizedDescription)"
        }
    }

    func importSealedTransfer(_ transfer: ImageAllMigrationTransferSealedArchive) async {
        guard !isBusy, !isRefreshing else { return }
        guard let importer = PhoneArchiveImportProcessHolder.importer() else {
            reportImportFailure("图库尚未就绪，请稍后重试。")
            return
        }
        guard let target = RemoteHostProcessHolder.migrationTransferTargetURL() else {
            reportImportFailure("请先选择照片接收目录，再导入已接收批次。")
            return
        }
        isBusy = true
        isImporting = true
        importError = nil
        message = "正在校验、复制并入库；请保持目标磁盘连接。"
        PhoneImportTaskActivity.set(.verifying, for: transfer.id)
        defer { isBusy = false; isImporting = false }
        let access = target.startAccessingSecurityScopedResource()
        defer { if access { target.stopAccessingSecurityScopedResource() } }
        do {
            let receipt = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.importArchive(from: transfer.packageURL, to: target)
            }
            PhoneImportTaskActivity.set(.publishing, for: transfer.id)
            _ = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try PhoneNativeLibraryPublisher(database: importer.database).publish(
                    importReceipt: receipt)
            }
            isBusy = false
            await refresh()
            await select(receipt.migrationID)
            NotificationCenter.default.post(name: .phoneNativeLibraryChanged, object: nil)
            PhoneImportTaskActivity.set(nil, for: transfer.id)
            message = "导入完成：\(receipt.itemCount) 项、\(receipt.resourceCount) 个资源已写入 Mac 独立副本，整理快照已应用。"
        } catch {
            PhoneImportTaskActivity.set(.needsAttention, for: transfer.id)
            reportImportFailure("接收包入库失败：\(error.localizedDescription)")
        }
    }

    func releaseSelectedStagingPayload() async {
        guard !isBusy, let batch = selectedBatch,
              let importer = PhoneArchiveImportProcessHolder.importer(),
              let receiver = RemoteHostProcessHolder.migrationTransferTargetURL() else { return }
        isBusy = true
        defer { isBusy = false }
        let access = receiver.startAccessingSecurityScopedResource()
        defer { if access { receiver.stopAccessingSecurityScopedResource() } }
        message = "正在完整核验 Mac 副本和来源引用，再释放接收暂存…"
        do {
            let result = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try PhoneNativeLibraryPublisher(database: importer.database)
                    .releaseStagingPayload(migrationID: batch.id, receiverRoot: receiver)
            }
            let size = ByteCountFormatter.string(fromByteCount: result.logicalBytesReleased, countStyle: .file)
            message = result.alreadyReleased ? "此批次接收暂存已收尾；Mac 来源可继续浏览。"
                : "已释放接收暂存载荷 \(size)（逻辑大小）；Mac 原件和完成记录保留。磁盘可用空间变化可能不同。"
        } catch ImageAllMigrationCleanupError.busy {
            message = "接收或读取仍在使用此目录。请停止手机连接服务并等待入库结束，再释放暂存。Mac 来源可继续浏览。"
        } catch ImageAllMigrationCleanupError.unowned {
            message = "此暂存没有本版本的所有权登记，未执行清理。Mac 来源可继续浏览。"
        } catch {
            message = "暂存收尾未完成：\(error.localizedDescription)。已发布图库保留，可在核查后重试。"
        }
    }

    private func reportImportFailure(_ detail: String) {
        message = detail
        importError = detail
    }

    func select(_ id: UUID) async {
        guard !isBusy, let importer = PhoneArchiveImportProcessHolder.importer() else { return }
        dismissGallery()
        selectedBatchID = id
        items = []
        latestValidationRecord = nil
        latestCompletionReceipt = nil
        latestIndependentBackup = nil
        sourceCleanupPreflight = nil
        backupIsCurrent = false
        completionReceiptIsCurrent = false
        await loadMore(using: importer)
        do {
            let history = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                (
                    try importer.latestValidationRecord(migrationID: id),
                    try importer.latestCompletionReceipt(migrationID: id),
                    try importer.latestIndependentBackup(migrationID: id)
                )
            }
            latestValidationRecord = history.0
            latestCompletionReceipt = history.1
            latestIndependentBackup = history.2
        } catch {
            message = "读取归档验收历史失败：\(error.localizedDescription)"
        }
    }

    func loadMore() async {
        guard let importer = PhoneArchiveImportProcessHolder.importer() else { return }
        await loadMore(using: importer)
    }

    func refreshVisibleItemsAfterBindingChange() async {
        guard !isBusy, let id = selectedBatchID,
              let importer = PhoneArchiveImportProcessHolder.importer() else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            let count = max(items.count, 100)
            let loaded = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.importedItems(migrationID: id, offset: 0, limit: count)
            }
            guard selectedBatchID == id else { return }
            items = loaded
            message = "Mac 资产身份关联已更新；两端整理信息仍独立，后续需按冲突规则收敛。"
        } catch {
            message = "关联已提交，但刷新目录失败：\(error.localizedDescription)"
        }
    }

    private func loadMore(using importer: VerifiedPhoneArchiveImporter) async {
        guard let id = selectedBatchID, !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        let offset = items.count
        do {
            let next = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.importedItems(migrationID: id, offset: offset)
            }
            guard selectedBatchID == id else { return }
            items.append(contentsOf: next)
        } catch {
            message = "读取归档目录失败：\(error.localizedDescription)"
        }
    }

    func importChosenArchive() async {
        guard !isBusy, !isRefreshing else { return }
        isBusy = true
        importError = nil
        defer { isBusy = false; isImporting = false }
        guard let source = await chooseDirectory(
            title: "选择手机导出的离线照片包",
            message: "请选择手机另行导出的完整包，而非照片接收目录。USB 导入请从手机“待分享”发起。"
        ) else { return }
        let sourceScope = source.startAccessingSecurityScopedResource()
        defer { if sourceScope { source.stopAccessingSecurityScopedResource() } }
        do {
            try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try VerifiedPhoneArchiveImporter.validateIncomingArchiveDirectory(source)
            }
        } catch {
            reportImportFailure(error.localizedDescription)
            return
        }
        guard let target = await chooseDirectory(
            title: "选择 Mac 归档存放目录",
            message: "请选择与已有来源目录分离的位置，ImageAll 会在这里保存校验后的独立副本。"
        ) else { return }
        guard let importer = PhoneArchiveImportProcessHolder.importer() else {
            reportImportFailure("图库尚未就绪，请稍后重试。")
            return
        }
        let targetScope = target.startAccessingSecurityScopedResource()
        defer { if targetScope { target.stopAccessingSecurityScopedResource() } }
        isImporting = true
        message = "正在校验、复制并入库；请保持目标磁盘连接。"
        do {
            let receipt = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                let receipt = try importer.importArchive(from: source, to: target)
                _ = try PhoneNativeLibraryPublisher(database: importer.database).publish(
                    importReceipt: receipt)
                return receipt
            }
            isBusy = false
            await refresh()
            await select(receipt.migrationID)
            NotificationCenter.default.post(name: .phoneNativeLibraryChanged, object: nil)
            message = receipt.replayed
                ? "归档已存在，副本复验通过：\(receipt.itemCount) 项、\(receipt.resourceCount) 个资源。"
                : "导入完成：\(receipt.itemCount) 项、\(receipt.resourceCount) 个资源已写入 Mac 独立副本。"
        } catch {
            reportImportFailure("归档导入失败：\(error.localizedDescription)")
        }
    }

    func openOriginal(_ item: PhoneArchiveImportedItem) async {
        guard !isBusy, let batch = selectedBatch,
              let importer = PhoneArchiveImportProcessHolder.importer() else { return }
        do {
            let parent = try targetParent(for: batch)
            let accessed = parent.startAccessingSecurityScopedResource()
            defer { if accessed { parent.stopAccessingSecurityScopedResource() } }
            let archive = parent.appendingPathComponent(
                "ImageAll-Archive-\(batch.id.uuidString.lowercased())", isDirectory: true
            )
            isBusy = true
            defer { isBusy = false }
            let url = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.verifiedOriginalURL(
                    migrationID: batch.id, mediaID: item.id, archiveRoot: archive
                )
            }
            guard NSWorkspace.shared.open(url) else {
                message = "系统未能打开原件，请确认目标磁盘可用。"
                return
            }
            message = nil
        } catch {
            message = "打开原件前复验失败：\(error.localizedDescription)"
        }
    }

    func previewOriginal(_ item: PhoneArchiveImportedItem) async {
        guard let batch = selectedBatch else { return }
        await previewOriginal(
            migrationID: batch.id, mediaID: item.id,
            title: item.sourceLocalIdentifier, isVideo: item.mediaKind == "video"
        )
    }

    func previewLinkedOriginal(_ link: PhoneArchiveSourceLink) async {
        await previewOriginal(
            migrationID: link.migrationID, mediaID: link.mediaID,
            title: link.sourceLocalIdentifier, isVideo: link.mediaKind == "video"
        )
    }

    private func previewOriginal(
        migrationID: UUID, mediaID: UUID, title: String, isVideo: Bool
    ) async {
        guard !isBusy, let batch = batches.first(where: { $0.id == migrationID }),
              let importer = PhoneArchiveImportProcessHolder.importer() else {
            message = "找不到已入库的 Mac 归档批次，请刷新后重试。"
            return
        }
        dismissPreview()
        isBusy = true
        defer { isBusy = false }
        do {
            let parent = try targetParent(for: batch)
            let accessed = parent.startAccessingSecurityScopedResource()
            do {
                let archive = parent.appendingPathComponent(
                    "ImageAll-Archive-\(batch.id.uuidString.lowercased())", isDirectory: true
                )
                let verified = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                    try importer.verifiedPreview(
                        migrationID: batch.id, mediaID: mediaID, archiveRoot: archive
                    )
                }
                previewScopedParent = accessed ? parent : nil
                preview = PhoneArchivePreview(
                    id: mediaID, title: title,
                    url: verified.originalURL, isVideo: isVideo,
                    resources: verified.resources, preferredResourceID: verified.preferredResourceID,
                    sourceMetadata: verified.sourceMetadata,
                    facts: verified.facts
                )
                message = nil
            } catch {
                if accessed { parent.stopAccessingSecurityScopedResource() }
                throw error
            }
        } catch {
            message = "归档预览前复验失败：\(error.localizedDescription)"
        }
    }

    func dismissPreview() {
        preview = nil
        previewScopedParent?.stopAccessingSecurityScopedResource()
        previewScopedParent = nil
    }

    func loadGalleryOriginals() async {
        guard !isBusy, let batch = selectedBatch,
              let importer = PhoneArchiveImportProcessHolder.importer() else { return }
        dismissGallery()
        let generation = galleryLoadGeneration
        isBusy = true
        defer { isBusy = false }
        do {
            let parent = try targetParent(for: batch)
            let accessed = parent.startAccessingSecurityScopedResource()
            do {
                let archive = parent.appendingPathComponent(
                    "ImageAll-Archive-\(batch.id.uuidString.lowercased())", isDirectory: true
                )
                let originals = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                    try importer.verifiedGalleryOriginalURLs(
                        migrationID: batch.id, archiveRoot: archive
                    )
                }
                guard selectedBatchID == batch.id,
                      galleryLoadGeneration == generation,
                      !Task.isCancelled else {
                    if accessed { parent.stopAccessingSecurityScopedResource() }
                    return
                }
                galleryScopedParent = accessed ? parent : nil
                galleryOriginalURLs = originals
                message = nil
            } catch {
                if accessed { parent.stopAccessingSecurityScopedResource() }
                throw error
            }
        } catch {
            message = "归档缩略图核查失败：\(error.localizedDescription)"
        }
    }

    func dismissGallery() {
        galleryLoadGeneration = UUID()
        galleryOriginalURLs = [:]
        galleryScopedParent?.stopAccessingSecurityScopedResource()
        galleryScopedParent = nil
    }

    func importFactSnapshot() async {
        guard !isBusy, let batch = selectedBatch,
              let importer = PhoneArchiveImportProcessHolder.importer() else { return }
        let panel = NSOpenPanel()
        panel.title = "选择 iPhone 整理信息快照"
        panel.message = "只接受与当前归档批次的来源身份、范围及资产集合一致的快照。"
        panel.prompt = "导入"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        NSApp.activate(ignoringOtherApps: true)
        let chosen: URL? = await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume(returning: panel.runModal() == .OK ? panel.url : nil)
            }
        }
        guard let chosen else { return }
        guard !isProtectedPhotoVolume(chosen) else {
            message = "受保护的 HDD2 真实照片目录不能作为此阶段的快照来源。"
            return
        }
        let accessed = chosen.startAccessingSecurityScopedResource()
        defer { if accessed { chosen.stopAccessingSecurityScopedResource() } }
        isBusy = true
        do {
            let parent = try targetParent(for: batch)
            let targetAccess = parent.startAccessingSecurityScopedResource()
            defer { if targetAccess { parent.stopAccessingSecurityScopedResource() } }
            let archive = parent.appendingPathComponent(
                "ImageAll-Archive-\(batch.id.uuidString.lowercased())", isDirectory: true
            )
            let receipt = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.reconcileFacts(
                    from: chosen, migrationID: batch.id, archiveRoot: archive
                )
            }
            isBusy = false
            await refresh()
            message = receipt.replayed
                ? "此整理信息快照已导入；\(receipt.itemCount) 项事实保持一致。"
                : "已核对 \(receipt.itemCount) 项整理信息；媒体归档完成回执仍需后续独立验收。"
        } catch {
            isBusy = false
            message = "整理信息对账失败：\(error.localizedDescription)"
        }
    }

    func showNativeLibraryStatus() {
        if let error = PhoneNativeLibraryProcess.lastError { message = error }
    }

    func browsePublishedLibrary() async {
        guard !isBusy, let batch = selectedBatch,
              let importer = PhoneArchiveImportProcessHolder.importer() else { return }
        do {
            guard let id = try await CatalogBlockingExecutor.shared.run(priority: .utility, {
                try PhoneNativeLibraryPublisher(database: importer.database).sourceID(migrationID: batch.id)
            }) else {
                message = "此批照片尚未加入图库，请等待 Mac 处理完成。"
                return
            }
            NotificationCenter.default.post(name: .phoneNativeLibraryOpen, object: id)
            NSApp.activate(ignoringOtherApps: true)
            NSApp.windows.first(where: { $0.canBecomeMain && $0.title != "设备与导入" && !$0.isSheet })?.makeKeyAndOrderFront(nil)
        } catch { message = "无法打开已导入照片：\(error.localizedDescription)" }
    }

    func openNativeLibrary() async {
        guard !isBusy, let batch = selectedBatch,
              let importer = PhoneArchiveImportProcessHolder.importer() else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            let parent = try targetParent(for: batch)
            let access = parent.startAccessingSecurityScopedResource()
            defer { if access { parent.stopAccessingSecurityScopedResource() } }
            message = "正在准备 iPhone 来源；首次加入需要核查归档。"
            let id = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try PhoneNativeLibraryPublisher(database: importer.database).publish(
                    migrationID: batch.id, archiveRoot: parent.appendingPathComponent(
                        "ImageAll-Archive-\(batch.id.uuidString.lowercased())", isDirectory: true))
            }
            NotificationCenter.default.post(name: .phoneNativeLibraryOpen, object: id)
            message = "已加入主图库的 iPhone 来源。"
            NSApp.activate(ignoringOtherApps: true)
            NSApp.windows.first(where: { $0.canBecomeMain && $0.title != "设备与导入" && !$0.isSheet })?.makeKeyAndOrderFront(nil)
        } catch { message = "加入图库失败：\(error.localizedDescription)" }
    }

    func auditSelectedBatch() async {
        guard !isBusy, let batch = selectedBatch,
              let importer = PhoneArchiveImportProcessHolder.importer() else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            let parent = try targetParent(for: batch)
            let access = parent.startAccessingSecurityScopedResource()
            defer { if access { parent.stopAccessingSecurityScopedResource() } }
            let archive = parent.appendingPathComponent(
                "ImageAll-Archive-\(batch.id.uuidString.lowercased())", isDirectory: true
            )
            let report = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.auditImportedArchive(
                    migrationID: batch.id, archiveRoot: archive
                )
            }
            let checkpoint: String
            if let snapshot = report.factSnapshot, snapshot.syncCheckpoint != nil {
                do {
                    let matches = try await RemoteHostProcessHolder.matchesMigrationCheckpoint(
                        snapshot, manifestSHA256: report.manifestSHA256
                    )
                    checkpoint = matches
                        ? "手机来源复核、归档清单与 Mac 当前分享事实及变化水位一致。"
                        : "候选检查点缺少来源复核证明，或与归档清单、Mac 当前状态不一致；请重新核对并生成检查点。"
                } catch {
                    checkpoint = "Mac 共享状态读取失败，候选检查点尚未通过：\(error.localizedDescription)"
                }
            } else {
                checkpoint = "手机尚未附带验收检查点。"
            }
            let audit = report.factSnapshot?.auditRecords.map { records in
                let local = records.filter { $0.origin == "localEdit" }.count
                let remote = records.filter { $0.origin == "remoteSync" }.count
                let resolutions = records.filter { $0.origin == "conflictResolution" }.count
                let unknown = records.count - local - remote - resolutions
                return "归档保留 \(records.count) 条所选资产操作历史：本机编辑 \(local)、同步应用 \(remote)、冲突裁决 \(resolutions)、来源未知 \(unknown)。不重放为当前命令。"
            } ?? "此版本未声明操作历史覆盖。"
            message = "Mac 归档逐资源与入库账本核对通过：\(report.itemCount) 项、\(report.resourceCount) 个资源，整理快照序号 \(report.factSnapshotSequence)。\(audit)\(checkpoint)独立恢复仍待验收。"
        } catch {
            message = "Mac 归档完整性核查未通过：\(error.localizedDescription)"
        }
    }

    func verifySelectedBatchRecovery() async {
        guard !isBusy, let batch = selectedBatch,
              let importer = PhoneArchiveImportProcessHolder.importer(),
              let destination = await chooseDirectory(
                title: "选择空的隔离恢复目录",
                message: "ImageAll 会复制完整归档并新建独立 catalog；目录需要有足够空间且保持为空。"
              ) else { return }
        guard !isProtectedPhotoVolume(destination) else {
            message = "受保护的 HDD2 真实照片目录不能作为恢复验收目标。"
            return
        }
        isBusy = true
        message = "正在从 Mac 归档恢复到独立目录并逐资源对账；请保持目标磁盘连接。"
        defer { isBusy = false }
        do {
            let parent = try targetParent(for: batch)
            let sourceAccess = parent.startAccessingSecurityScopedResource()
            let targetAccess = destination.startAccessingSecurityScopedResource()
            defer {
                if targetAccess { destination.stopAccessingSecurityScopedResource() }
                if sourceAccess { parent.stopAccessingSecurityScopedResource() }
            }
            let archive = parent.appendingPathComponent(
                "ImageAll-Archive-\(batch.id.uuidString.lowercased())", isDirectory: true
            )
            let before = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.auditImportedArchive(migrationID: batch.id, archiveRoot: archive)
            }
            let matchedBefore: Bool
            if let snapshot = before.factSnapshot {
                matchedBefore = (try? await RemoteHostProcessHolder.matchesMigrationCheckpoint(
                    snapshot, manifestSHA256: before.manifestSHA256
                )) ?? false
            } else {
                matchedBefore = false
            }
            let report = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.verifyIndependentRecovery(
                    migrationID: batch.id, archiveRoot: archive,
                    into: destination
                )
            }
            let after = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.auditImportedArchive(migrationID: batch.id, archiveRoot: archive)
            }
            let matchedAfter: Bool
            if let snapshot = after.factSnapshot {
                matchedAfter = (try? await RemoteHostProcessHolder.matchesMigrationCheckpoint(
                    snapshot, manifestSHA256: after.manifestSHA256
                )) ?? false
            } else {
                matchedAfter = false
            }
            if matchedBefore, matchedAfter, before == after {
                let bookmark = try? destination.bookmarkData(
                    options: [.withSecurityScope],
                    includingResourceValuesForKeys: nil, relativeTo: nil
                )
                do {
                    let record = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                        try importer.recordValidation(
                            migrationID: batch.id, archiveRoot: archive,
                            recovery: report, recoveryParentBookmark: bookmark
                        )
                    }
                    latestValidationRecord = record
                    completionReceiptIsCurrent = false
                    let stillMatches: Bool
                    if let snapshot = after.factSnapshot {
                        stillMatches = (try? await RemoteHostProcessHolder.matchesMigrationCheckpoint(
                            snapshot, manifestSHA256: after.manifestSHA256
                        )) ?? false
                    } else {
                        stillMatches = false
                    }
                    message = stillMatches
                        ? "独立恢复与当前同步状态均通过，已保存候选验收记录 \(record.id.uuidString)。恢复目录：\(destination.path)。记录需复核，尚非迁移完成回执或第二份备份。"
                        : "候选验收记录已保存，但 Mac 状态随后变化；请复核记录并重新同步。"
                } catch {
                    message = "独立恢复通过，但候选验收记录未保存：\(error.localizedDescription)。恢复目录保留在 \(destination.path)。"
                }
            } else {
                message = "独立恢复通过：\(report.integrity.itemCount) 项及 \(report.integrity.resourceCount) 个资源已在空 catalog 重建；手机检查点缺失或 Mac 状态已变化，未登记候选验收记录。恢复目录：\(destination.path)。"
            }
        } catch {
            message = "独立恢复核查未通过：\(error.localizedDescription)。目标目录可能留有未完成的恢复文件，请检查后另选空目录重试。"
        }
    }

    func auditLatestValidationRecord() async {
        guard !isBusy, let batch = selectedBatch,
              let record = latestValidationRecord,
              record.migrationID == batch.id,
              let importer = PhoneArchiveImportProcessHolder.importer() else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            let parent = try targetParent(for: batch)
            let sourceAccess = parent.startAccessingSecurityScopedResource()
            defer { if sourceAccess { parent.stopAccessingSecurityScopedResource() } }
            let recoveryParent: URL
            if let bookmark = record.recoveryParentBookmark {
                var stale = false
                recoveryParent = try URL(
                    resolvingBookmarkData: bookmark, options: [.withSecurityScope],
                    relativeTo: nil, bookmarkDataIsStale: &stale
                )
                guard !stale else { throw PhoneArchiveImportError.validationStale }
            } else {
                recoveryParent = URL(fileURLWithPath: record.recoveryCatalogPath)
                    .deletingLastPathComponent()
            }
            guard recoveryParent.standardizedFileURL.path ==
                    URL(fileURLWithPath: record.recoveryCatalogPath)
                        .deletingLastPathComponent().standardizedFileURL.path else {
                throw PhoneArchiveImportError.validationStale
            }
            let recoveryAccess = recoveryParent.startAccessingSecurityScopedResource()
            defer { if recoveryAccess { recoveryParent.stopAccessingSecurityScopedResource() } }
            let report = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.auditValidationRecord(record)
            }
            guard let snapshot = report.factSnapshot,
                  try await RemoteHostProcessHolder.matchesMigrationCheckpoint(
                      snapshot, manifestSHA256: report.manifestSHA256
                  ) else {
                throw PhoneArchiveImportError.validationStale
            }
            message = "候选验收记录 \(record.id.uuidString) 的两份归档、事实与 Mac 当前变化水位仍一致；实体设备与人工审核验收仍未完成。"
        } catch {
            message = "候选验收记录已失效或暂不可复核：\(error.localizedDescription)"
        }
    }

    /// A receipt is issued only after the same local proof and live Host
    /// checkpoint both pass again. The result covers this selected scope.
    func issueCompletionReceipt() async {
        guard !isBusy, let batch = selectedBatch,
              let validation = latestValidationRecord,
              validation.migrationID == batch.id,
              let importer = PhoneArchiveImportProcessHolder.importer() else { return }
        isBusy = true
        completionReceiptIsCurrent = false
        backupIsCurrent = false
        sourceCleanupPreflight = nil
        defer { isBusy = false }
        do {
            let parent = try targetParent(for: batch)
            let sourceAccess = parent.startAccessingSecurityScopedResource()
            defer { if sourceAccess { parent.stopAccessingSecurityScopedResource() } }
            let recoveryParent = try recoveryParent(for: validation)
            let recoveryAccess = recoveryParent.startAccessingSecurityScopedResource()
            defer { if recoveryAccess { recoveryParent.stopAccessingSecurityScopedResource() } }
            let before = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.auditValidationRecord(validation)
            }
            guard let beforeSnapshot = before.factSnapshot,
                  try await RemoteHostProcessHolder.matchesMigrationCheckpoint(
                      beforeSnapshot, manifestSHA256: before.manifestSHA256
                  ) else { throw PhoneArchiveImportError.validationStale }
            let receipt = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.recordCompletionReceipt(validation: validation)
            }
            latestCompletionReceipt = receipt
            let after = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.auditCompletionReceipt(receipt)
            }
            guard before == after,
                  let afterSnapshot = after.factSnapshot,
                  try await RemoteHostProcessHolder.matchesMigrationCheckpoint(
                      afterSnapshot, manifestSHA256: after.manifestSHA256
                  ) else { throw PhoneArchiveImportError.validationStale }
            completionReceiptIsCurrent = true
            message = "所选范围完成回执已保存：\(receipt.itemCount) 项、\(receipt.resourceCount) 个资源，\(receipt.verifiedBytes) 字节。仅覆盖本次所选资产；不代表整机图库或第二份备份，也不授权清理手机原件。"
        } catch {
            message = "完成回执未通过当前复核：\(error.localizedDescription)。已有历史回执如存在，需重新复核。"
        }
    }

    func auditLatestCompletionReceipt() async {
        guard !isBusy, let batch = selectedBatch,
              let receipt = latestCompletionReceipt,
              receipt.migrationID == batch.id,
              let validation = latestValidationRecord,
              validation.id == receipt.validationID,
              let importer = PhoneArchiveImportProcessHolder.importer() else { return }
        isBusy = true
        completionReceiptIsCurrent = false
        defer { isBusy = false }
        do {
            let parent = try targetParent(for: batch)
            let sourceAccess = parent.startAccessingSecurityScopedResource()
            defer { if sourceAccess { parent.stopAccessingSecurityScopedResource() } }
            let recoveryParent = try recoveryParent(for: validation)
            let recoveryAccess = recoveryParent.startAccessingSecurityScopedResource()
            defer { if recoveryAccess { recoveryParent.stopAccessingSecurityScopedResource() } }
            let report = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.auditCompletionReceipt(receipt)
            }
            guard let snapshot = report.factSnapshot,
                  try await RemoteHostProcessHolder.matchesMigrationCheckpoint(
                      snapshot, manifestSHA256: report.manifestSHA256
                  ) else { throw PhoneArchiveImportError.validationStale }
            completionReceiptIsCurrent = true
            message = "所选范围完成回执 \(receipt.id.uuidString) 当前复核通过；若来源、归档或共享事实变化，须再次复核。"
        } catch {
            message = "完成回执当前无效或暂不可复核：\(error.localizedDescription)"
        }
    }

    func verifyIndependentBackup(create: Bool, prepareCleanup: Bool = false, publishRecheck: Bool = false,
        recheckPhoneReport: Bool = false) async {
        guard !isBusy, let batch = selectedBatch, let completion = latestCompletionReceipt,
              completion.migrationID == batch.id, let validation = latestValidationRecord,
              validation.id == completion.validationID,
              let importer = PhoneArchiveImportProcessHolder.importer() else { return }
        isBusy = true
        defer { isBusy = false }
        let destination: URL
        let existingPreflight = sourceCleanupPreflight
        do {
            let sourceReport: RemotePhoneCleanupSourceReport?
            if recheckPhoneReport {
                guard !create, !publishRecheck, let existingPreflight,
                      let report = try await RemoteHostProcessHolder.phoneCleanupSourceReport(for: existingPreflight) else {
                    throw PhoneArchiveImportError.validationStale
                }
                sourceReport = report
            } else { sourceReport = nil }
            guard selectedBatchID == batch.id,
                  latestCompletionReceipt?.id == completion.id else { throw PhoneArchiveImportError.validationStale }
            if create {
                guard let selected = await chooseDirectory(title: "选择另一存储设备上的空备份目录",
                    message: "将复制完整归档并重建 catalog；来源保留。相同底层设备或无法识别的存储不会获得独立备份证明。") else { return }
                destination = selected
            } else {
                guard let record = latestIndependentBackup, let bookmark = record.parentBookmark else {
                    throw MigrationBackupError.missingRecord
                }
                var stale = false
                destination = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope],
                    relativeTo: nil, bookmarkDataIsStale: &stale)
                guard !stale, destination.standardizedFileURL == URL(fileURLWithPath: record.backupCatalogPath).deletingLastPathComponent().standardizedFileURL else {
                    throw MigrationBackupError.changed
                }
            }
            guard !isProtectedPhotoVolume(destination) else {
                message = "受保护的 HDD2 真实照片目录不能作为备份测试目标。"
                return
            }
            backupIsCurrent = false
            sourceCleanupPreflight = nil
            message = create ? "正在检查存储依赖、复制并逐项核验备份；请保持磁盘连接。" : "正在重新核验备份和当前存储依赖。"
            let parent = try targetParent(for: batch)
            let recovery = try recoveryParent(for: validation)
            let sourceAccess = parent.startAccessingSecurityScopedResource()
            let recoveryAccess = recovery.startAccessingSecurityScopedResource()
            let backupAccess = destination.startAccessingSecurityScopedResource()
            defer {
                if sourceAccess { parent.stopAccessingSecurityScopedResource() }
                if recoveryAccess { recovery.stopAccessingSecurityScopedResource() }
                if backupAccess { destination.stopAccessingSecurityScopedResource() }
            }
            let before = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.auditCompletionReceipt(completion)
            }
            guard let snapshot = before.factSnapshot,
                  try await RemoteHostProcessHolder.matchesMigrationCheckpoint(snapshot, manifestSHA256: before.manifestSHA256) else {
                throw PhoneArchiveImportError.validationStale
            }
            let record: PhoneArchiveIndependentBackup
            if create {
                let bookmark = try destination.bookmarkData(options: [.withSecurityScope],
                    includingResourceValuesForKeys: nil, relativeTo: nil)
                record = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                    try importer.createIndependentBackup(completion: completion, into: destination, parentBookmark: bookmark)
                }
                latestIndependentBackup = record
            } else {
                guard let saved = latestIndependentBackup else { throw MigrationBackupError.missingRecord }
                record = saved
            }
            let audited = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                if prepareCleanup || sourceReport != nil {
                    let preview: PhoneArchiveSourceCleanupPreflight
                    if let sourceReport { preview = try importer.recheckCopies(for: sourceReport, backup: record) }
                    else { preview = try importer.prepareSourceCleanupPreflight(backup: record) }
                    return (preview.integrity, Optional(preview))
                }
                return (try importer.auditIndependentBackup(record), Optional<PhoneArchiveSourceCleanupPreflight>.none)
            }
            let after = audited.0
            guard after == before, let current = after.factSnapshot,
                  try await RemoteHostProcessHolder.matchesMigrationCheckpoint(current, manifestSHA256: after.manifestSHA256) else {
                throw PhoneArchiveImportError.validationStale
            }
            guard selectedBatchID == batch.id, latestCompletionReceipt?.id == completion.id,
                  latestIndependentBackup?.id == record.id else { throw PhoneArchiveImportError.validationStale }
            if let sourceReport, let checked = audited.1 {
                guard try await RemoteHostProcessHolder.phoneCleanupSourceReport(for: checked) == sourceReport,
                      selectedBatchID == batch.id, latestCompletionReceipt?.id == completion.id,
                      latestIndependentBackup?.id == record.id else { throw PhoneArchiveImportError.validationStale }
            }
            backupIsCurrent = true
            sourceCleanupPreflight = audited.1
            if publishRecheck, let preview = audited.1 {
                _ = try await RemoteHostProcessHolder.publishPhoneCleanupRecheck(preview)
                message = "已为原配对手机保存来源核对请求。请在手机点击“查看 Mac 清理核对请求”；这不会执行删除。"
                return
            }
            if let sourceReport {
                message = "手机报告与 Mac 当前归档、独立备份已联合复核：\(sourceReport.verifiedItemCount) 项一致，\(sourceReport.request.favoriteProtectedCount) 项收藏保护。手机报告是历史观测；来源删除仍须在手机前台重新检查并确认。未发送删除指令。"
                return
            }
            message = "所选范围的独立备份当前复核通过：\(after.itemCount) 项、\(after.resourceCount) 个资源。仅证明本次可见存储依赖分离及数据一致，不授权删除手机来源；清理前仍须再次复核。"
        } catch {
            backupIsCurrent = false
            sourceCleanupPreflight = nil
            message = "独立备份未通过：\(error.localizedDescription)。若复制已经开始，目标中的部分文件保留，请检查后另选空目录重试。"
        }
    }

    func refreshPhoneRetirements() async {
        guard !isBusy, let batch = selectedBatch else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            let receipts = try await RemoteHostProcessHolder.phoneSourceRetirementReceipts(migrationID: batch.id)
            guard selectedBatchID == batch.id else { return }
            message = receipts.isEmpty ? "尚未收到该批次的手机清理结果。" : receipts.prefix(5).map { receipt in
                let state: String
                switch receipt.report.outcome {
                case .completed: state = "手机报告系统已确认删除"
                case .failed: state = "手机报告未确认删除"
                case .outcomeUnknown: state = "手机报告结果待核实，不视为已删除"
                case .closedUnknown: state = "手机用户已结束待核实，结果仍未知，不视为已删除"
                }
                return "\(receipt.report.binding.candidateCount) 项：\(state)。Mac 独立归档保留。"
            }.joined(separator: "\n")
        } catch { message = "读取手机清理结果失败：\(error.localizedDescription)" }
    }

    func refreshPhoneSourceReport() async {
        guard !isBusy, let preview = sourceCleanupPreflight else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            let report = try await RemoteHostProcessHolder.phoneCleanupSourceReport(for: preview)
            guard sourceCleanupPreflight?.completionReceiptID == preview.completionReceiptID,
                  sourceCleanupPreflight?.backupReceiptID == preview.backupReceiptID,
                  selectedBatchID == preview.integrity.migrationID else { throw PhoneArchiveImportError.validationStale }
            if let report {
                let time = Date(timeIntervalSince1970: Double(report.checkedAtMs) / 1_000)
                    .formatted(date: .abbreviated, time: .standard)
                message = "手机报告在 \(time) 复查了 \(report.verifiedItemCount) 项，\(report.request.favoriteProtectedCount) 项收藏保护。此时间来自手机；这是历史检查记录，执行前仍须复核当前副本并由手机前台确认。未执行删除。"
            } else {
                message = "尚未收到手机来源复查结果。请在原手机主动核对并回传。"
            }
        } catch { message = "读取手机复查结果失败：\(error.localizedDescription)" }
    }

    private func recoveryParent(for record: PhoneArchiveValidationRecord) throws -> URL {
        let expected = URL(fileURLWithPath: record.recoveryCatalogPath)
            .deletingLastPathComponent().standardizedFileURL.path
        if let bookmark = record.recoveryParentBookmark {
            var stale = false
            let parent = try URL(
                resolvingBookmarkData: bookmark, options: [.withSecurityScope],
                relativeTo: nil, bookmarkDataIsStale: &stale
            )
            guard !stale, parent.standardizedFileURL.path == expected else {
                throw PhoneArchiveImportError.validationStale
            }
            return parent
        }
        return URL(fileURLWithPath: expected, isDirectory: true)
    }

    private func targetParent(for batch: PhoneArchiveImportedBatch) throws -> URL {
        if let bookmark = batch.targetBookmark {
            var stale = false
            return try URL(
                resolvingBookmarkData: bookmark, options: [.withSecurityScope],
                relativeTo: nil, bookmarkDataIsStale: &stale
            )
        }
        return URL(fileURLWithPath: batch.targetParentPath, isDirectory: true)
    }

    private func chooseDirectory(title: String, message: String) async -> URL? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.message = message
        panel.prompt = "选择"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.treatsFilePackagesAsDirectories = false
        NSApp.activate(ignoringOtherApps: true)
        return await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume(returning: panel.runModal() == .OK ? panel.url : nil)
            }
        }
    }

    private func isProtectedPhotoVolume(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        return path == "/Volumes/HDD2" || path.hasPrefix("/Volumes/HDD2/")
    }
}

struct PhoneArchiveImportCard: View {
    @State private var showsMigrationAcceptance = false
    @State private var showsReceiveOptions = false
    @StateObject private var model = PhoneArchiveImportModel()

    private var visibleJobs: [ImageAllMigrationHostJob] {
        let active = model.hostJobs.filter { $0.phase != .complete }
        // Never let an older completed batch hide work or errors that still need attention.
        return active.isEmpty ? Array(model.hostJobs.sorted { ($0.state?.updatedAtMs ?? 0) > ($1.state?.updatedAtMs ?? 0) }.prefix(1)) : active
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("保存到").foregroundStyle(.secondary)
                Text(model.transferTargetPath ?? "请选择照片保存位置")
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                Button(model.transferTargetPath == nil ? "选择文件夹…" : "更改…") {
                    Task { await model.chooseNetworkReceiveDirectory() }
                }.disabled(model.isBusy || model.isRefreshing)
            }
            Text("在手机 ImageAll 点“导入新增内容”，确认后开始传输。")
                .font(.callout)
            Text("手机显示“传输完成 · 可以拔线”后即可断开；Mac 会继续处理，请保持 App 和保存磁盘可用。")
                .font(.footnote).foregroundStyle(.secondary)
            ForEach(visibleJobs) { job in
                HStack(alignment: .top) {
                    Image(systemName: job.phase == .complete ? "checkmark.circle.fill" : "tray.and.arrow.down")
                        .foregroundStyle(job.phase == .complete ? Color.green : Color.accentColor)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(job.receipt.itemCount) 项 · \(hostJobTitle(job.phase))")
                            .font(.callout.weight(.medium))
                        Text(job.phase == .complete ? "最近完成 · 照片已加入原来源" : "本批已接收，手机可以拔线")
                            .font(.caption).foregroundStyle(.secondary)
                        if let error = job.state?.error {
                            Text(error).font(.caption).foregroundStyle(.red)
                        }
                    }
                    Spacer()
                    if job.phase == .needsAttention {
                        Button("重试") {
                            PhoneHostImportProcess.retry(job.id)
                            Task { await model.refreshSealedTransfers() }
                        }
                    }
                }
            }
            if model.isImporting {
                ProgressView("Mac 正在处理，请保持保存磁盘连接…")
            }
            if let message = model.message {
                Text(message).font(.footnote).foregroundStyle(.secondary)
            }
            HStack {
                if !model.batches.isEmpty {
                    Button("查看照片", systemImage: "photo.on.rectangle") {
                        Task { await model.browsePublishedLibrary() }
                    }.buttonStyle(.borderedProminent).disabled(model.isBusy)
                }
                Button("刷新状态") { Task { await model.refresh(includeLegacy: showsReceiveOptions) } }
                    .disabled(model.isBusy || model.isRefreshing)
                if model.isRefreshing { ProgressView().controlSize(.small) }
            }
            DisclosureGroup("导入记录与维护（\(model.batches.count) 批）") {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Button("备份来源信息…") { Task { await model.informationBackup(restore: false) } }
                        Button("恢复到新目录…") { Task { await model.informationBackup(restore: true) } }
                    }.disabled(model.isBusy)
                    Text("保存图库、来源关联与整理信息，不含照片原件。恢复只创建新目录，不切换当前图库。")
                        .font(.footnote).foregroundStyle(.secondary)
                    if model.batches.isEmpty {
                        Text("尚无已导入的原件归档。")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else {
                        ForEach(model.batches) { batch in
                            Button {
                                Task { await model.select(batch.id) }
                            } label: {
                                HStack {
                                    Image(systemName: model.selectedBatchID == batch.id
                                          ? "checkmark.circle.fill" : "archivebox")
                                    Text("\(batch.itemCount) 项 · \(batch.resourceCount) 个资源" +
                                         (batch.factSnapshotSequence > 0 ? " · 整理快照已导入" : " · 整理快照待对账"))
                                    Spacer()
                                    Text(Date(timeIntervalSince1970: TimeInterval(batch.importedAtMs) / 1_000)
                                        .formatted(date: .abbreviated, time: .shortened))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                            .padding(.vertical, 3)
                            .disabled(model.isBusy)
                        }
                    }
                    if let batch = model.selectedBatch {
                        Divider()
                        Text(batch.appleAlbumCoverage == .selectedAssetsOnly
                             ? "来源 Photos 相册仅记录本次所选资产的可访问成员与文件夹路径。"
                             : batch.appleAlbumCoverage == .unavailableLimitedAuthorization
                               ? "导出时照片权限有限，来源 Photos 相册不可读取。媒体可恢复，相册完整性尚未验收；0 个相册不代表手机没有相册。"
                               : "此旧归档未记录来源 Photos 相册；0 个来源相册不代表手机没有相册。")
                            .font(.caption).foregroundStyle(.secondary)
                        if let catalog = batch.appleAlbumCatalog {
                            DisclosureGroup("来源用户相册目录（\(catalog.count) 个节点）") {
                                Text("目录含空相册；成员数量是导出时观察值，未选照片没有复制。此处为独立归档，不改写系统 Photos 相册。")
                                    .font(.caption).foregroundStyle(.secondary)
                                ScrollView {
                                    LazyVStack(alignment: .leading) {
                                        ForEach(catalog) { node in
                                            Label {
                                                Text(model.sourceCollectionPath(node, catalog: catalog))
                                                if let count = node.observedAssetCount {
                                                    Text("来源可见成员 \(count)").font(.caption).foregroundStyle(.secondary)
                                                }
                                            } icon: { Image(systemName: node.kind == .folder ? "folder" : "rectangle.stack") }
                                        }
                                    }
                                }.frame(maxHeight: 220)
                            }
                        }
                        HStack {
                            Text(batch.archivePath)
                                .font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button("导入整理信息快照") { Task { await model.importFactSnapshot() } }
                                .buttonStyle(.bordered)
                                .disabled(model.isBusy)
                            Button("核查 Mac 归档") { Task { await model.auditSelectedBatch() } }
                                .buttonStyle(.bordered)
                                .disabled(model.isBusy)
                            Button("验证独立恢复") {
                                Task { await model.verifySelectedBatchRecovery() }
                            }
                            .buttonStyle(.bordered)
                            .disabled(model.isBusy)
                        }
                        DisclosureGroup("接收暂存收尾") {
                            Text("停止手机连接服务后，可完整核验 Mac 副本并释放已登记的接收暂存。Mac 原件和完成记录保留。")
                                .font(.caption).foregroundStyle(.secondary)
                            Button("释放接收暂存") { Task { await model.releaseSelectedStagingPayload() } }
                                .buttonStyle(.bordered)
                                .disabled(model.isBusy)
                        }
                        DisclosureGroup("迁移验收与独立备份", isExpanded: $showsMigrationAcceptance) {
                        if let record = model.latestValidationRecord {
                            HStack {
                                Text("候选验收记录 · \(Date(timeIntervalSince1970: TimeInterval(record.createdAtMs) / 1_000).formatted(date: .abbreviated, time: .shortened)) · 需复核")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("复核记录") {
                                    Task { await model.auditLatestValidationRecord() }
                                }
                                .buttonStyle(.bordered)
                                .disabled(model.isBusy)
                                Button("生成所选范围回执") {
                                    Task { await model.issueCompletionReceipt() }
                                }
                                .buttonStyle(.bordered)
                                .disabled(model.isBusy)
                            }
                        }
                        if let receipt = model.latestCompletionReceipt {
                            HStack {
                                Text("所选范围回执 · \(receipt.itemCount) 项 · \(model.completionReceiptIsCurrent ? "当前复核通过" : "需复核")")
                                    .font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Button("查看手机清理结果") { Task { await model.refreshPhoneRetirements() } }
                                    .disabled(model.isBusy)
                                Button("复核回执") {
                                    Task { await model.auditLatestCompletionReceipt() }
                                }
                                .buttonStyle(.bordered)
                                .disabled(model.isBusy)
                            }
                        }
                        if model.latestCompletionReceipt != nil {
                            HStack {
                                Button("创建并核验独立备份") { Task { await model.verifyIndependentBackup(create: true) } }
                                    .disabled(model.isBusy)
                                if model.latestIndependentBackup != nil {
                                    Button("复核独立备份") { Task { await model.verifyIndependentBackup(create: false) } }
                                        .disabled(model.isBusy)
                                    Button("预检手机清理范围") {
                                        Task { await model.verifyIndependentBackup(create: false, prepareCleanup: true) }
                                    }.disabled(model.isBusy)
                                    Button("请求手机核对") {
                                        Task { await model.verifyIndependentBackup(create: false, prepareCleanup: true, publishRecheck: true) }
                                    }.disabled(model.isBusy)
                                }
                            }.buttonStyle(.bordered)
                            if model.latestIndependentBackup != nil {
                                Text(model.backupIsCurrent ? "独立备份：当前复核通过" : "独立备份：历史记录，需复核")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        if let preview = model.sourceCleanupPreflight {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("手机清理预检记录").font(.headline)
                                Button("查看手机复查结果") { Task { await model.refreshPhoneSourceReport() } }
                                    .disabled(model.isBusy)
                                Button("复核手机报告与双份副本") {
                                    Task { await model.verifyIndependentBackup(create: false, recheckPhoneReport: true) }
                                }.disabled(model.isBusy)
                                Text("Mac 归档与独立备份已核验：\(preview.integrity.itemCount) 项。")
                                Text("按归档事实：\(preview.favoriteProtectedMediaIDs.count) 项收藏受保护，\(preview.candidateMediaIDs.count) 项可供手机进一步核对。")
                                Text("核验时间：\(Date(timeIntervalSince1970: Double(preview.checkedAtMs) / 1_000).formatted(date: .abbreviated, time: .standard))")
                                    .font(.caption).foregroundStyle(.secondary)
                                Text("尚未发送清理请求。手机仍须重新检查当前范围、原件版本和收藏，并在前台确认；不会自动清空最近删除。")
                                    .font(.caption).foregroundStyle(.secondary)
                            }.padding(.vertical, 6)
                        }
                        }
                        Button("重新核查并加入图库", systemImage: "photo.on.rectangle") {
                            Task { await model.openNativeLibrary() }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.isBusy)
                        Text("完成入库和核查后，照片会自动加入主界面的 iPhone 来源。相簿、红心、标签与集合随照片保留。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.padding(.top, 10)
            }
            DisclosureGroup("接收选项与离线导入", isExpanded: $showsReceiveOptions) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Picker("每批接收上限", selection: $model.transferMaximumGiB) {
                            ForEach(RemoteHostProcessHolder.migrationTransferLimitOptions, id: \.self) { value in
                                Text("\(value) GiB").tag(value)
                            }
                        }
                        .frame(maxWidth: 250)
                        .disabled(model.isBusy || model.isRefreshing)
                        Button("应用上限") { Task { await model.applyTransferMaximum() } }
                            .disabled(model.isBusy || model.isRefreshing || model.transferMaximumGiB == model.savedTransferMaximumGiB)
                    }
                    Text("上限包含资源、清单和整理信息，不是磁盘预留。请按目标卷余量选择；写入时仍至少保留 1 GiB。应用后可在手机重试受额度限制的批次；调低上限不会删除已接收数据。")
                        .font(.footnote).foregroundStyle(.secondary)

                    if let error = model.legacyReceiveError {
                        Text(error).font(.caption).foregroundStyle(.orange)
                    }
                    Button("导入离线照片包…") { Task { await model.importChosenArchive() } }
                        .disabled(model.isBusy || model.isRefreshing)
            ForEach(model.sealedTransfers) { transfer in
                HStack {
                    Text("已封存 · 入库时复验 · \(transfer.id.uuidString)")
                        .font(.caption).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("导入照片与信息") {
                        Task { await model.importSealedTransfer(transfer) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isBusy || model.isRefreshing)
                }
            }

                }.padding(.top, 10)
            }
        }
        .task {
            await model.refresh(includeLegacy: showsReceiveOptions)
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard !model.isBusy && !model.isRefreshing else { continue }
                if model.message == "图库尚未就绪，请稍后重试。" {
                    await model.refresh(includeLegacy: showsReceiveOptions)
                } else {
                    await model.refreshSealedTransfers(includeLegacy: false)
                }
            }
        }
        .onChange(of: showsReceiveOptions) { _, expanded in
            if expanded { Task { await model.refreshSealedTransfers(includeLegacy: true) } }
        }
        .onReceive(NotificationCenter.default.publisher(for: .phoneNativeLibraryChanged)) { _ in
            model.showNativeLibraryStatus()
            Task { await model.refresh(includeLegacy: showsReceiveOptions) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .phoneHostImportProgressChanged)) { _ in
            Task { await model.refreshSealedTransfers(includeLegacy: showsReceiveOptions) }
        }
        .alert("无法设置照片接收目录", isPresented: Binding(
            get: { model.receiveDirectoryError != nil },
            set: { if !$0 { model.receiveDirectoryError = nil } }
        )) {
            Button("好", role: .cancel) { model.receiveDirectoryError = nil }
        } message: {
            Text(model.receiveDirectoryError ?? "")
        }
        .alert("照片导入未完成", isPresented: Binding(
            get: { model.importError != nil },
            set: { if !$0 { model.importError = nil } }
        )) {
            Button("好", role: .cancel) { model.importError = nil }
        } message: {
            Text(model.importError ?? "")
        }
        .sheet(item: $model.preview, onDismiss: { model.dismissPreview() }) { preview in
            PhoneArchivePreviewSheet(preview: preview)
        }
    }
}

struct PhoneArchiveGalleryView: View {
    @StateObject private var model = PhoneArchiveImportModel()
    @State private var bindingItem: PhoneArchiveImportedItem?
    private let columns = [GridItem(.adaptive(minimum: 190, maximum: 260), spacing: 12)]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Mac 已入库的 iPhone 归档")
                        .font(.title2.weight(.semibold))
                    Text("这些媒体存放在 Mac 独立归档中，手机离线后仍可打开。打开前会复验资源与整理信息。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("刷新", systemImage: "arrow.clockwise") {
                    Task {
                        await model.refresh()
                        await model.loadGalleryOriginals()
                    }
                }
                .disabled(model.isBusy)
            }
            if let message = model.message {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
            if model.batches.isEmpty {
                ContentUnavailableView(
                    "尚无已入库的 iPhone 归档",
                    systemImage: "archivebox",
                    description: Text("先在移动 Host 设置中选择归档包或接收目录，完成 Mac 入库后可在这里浏览。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack {
                    Menu {
                        ForEach(model.batches) { batch in
                            Button {
                                Task {
                                    await model.select(batch.id)
                                    await model.loadGalleryOriginals()
                                }
                            } label: {
                                Text("\(batch.itemCount) 项 · \(batch.id.uuidString)")
                            }
                        }
                    } label: {
                        Label(
                            model.selectedBatch.map { "\($0.itemCount) 项 · \($0.id.uuidString)" } ?? "选择归档",
                            systemImage: "archivebox"
                        )
                    }
                    .disabled(model.isBusy)
                    Spacer()
                    if let batch = model.selectedBatch {
                        Text("\(model.items.count) / \(batch.itemCount) 项")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                ScrollView {
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                        ForEach(model.items) { item in
                            VStack(alignment: .leading, spacing: 8) {
                                Button {
                                    Task { await model.previewOriginal(item) }
                                } label: {
                                    VStack(alignment: .leading, spacing: 8) {
                                        PhoneArchiveGridThumbnail(
                                            url: model.galleryOriginalURLs[item.id],
                                            isVideo: item.mediaKind == "video"
                                        )
                                        .frame(maxWidth: .infinity, minHeight: 92)
                                        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                                        Text(item.mediaKind == "video" ? "视频" : "照片")
                                            .font(.headline)
                                        if let createdAtMs = item.createdAtMs {
                                            Text(Date(timeIntervalSince1970: TimeInterval(createdAtMs) / 1_000)
                                                .formatted(date: .abbreviated, time: .shortened))
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        Text("\(item.resourceCount) 个资源 · \(item.tagCount) 项标签 · \(item.collectionCount) 个集合")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                        if item.assetBindingCount > 0 {
                                            Label("已关联 \(item.assetBindingCount) 项 Mac 资产", systemImage: "link")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        Text(item.sourceLocalIdentifier)
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(10)
                                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                                }
                                .buttonStyle(.plain)
                                .disabled(model.isBusy)
                                .accessibilityLabel("预览归档\(item.mediaKind == "video" ? "视频" : "照片")，\(item.sourceLocalIdentifier)")
                                Button("关联现有 Mac 资产…", systemImage: "link.badge.plus") {
                                    bindingItem = item
                                }
                                .buttonStyle(.bordered)
                                .disabled(model.isBusy)
                            }
                        }
                    }
                    if let batch = model.selectedBatch, model.items.count < batch.itemCount {
                        Button("加载更多") { Task { await model.loadMore() } }
                            .buttonStyle(.bordered)
                            .disabled(model.isBusy)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 12)
                    }
                }
            }
        }
        .padding(20)
        .task {
            await model.refresh()
            await model.loadGalleryOriginals()
        }
        .onDisappear {
            model.dismissPreview()
            model.dismissGallery()
        }
        .sheet(item: $model.preview, onDismiss: { model.dismissPreview() }) { preview in
            PhoneArchivePreviewSheet(preview: preview)
        }
        .sheet(item: $bindingItem) { item in
            if let migrationID = model.selectedBatchID {
                PhoneArchiveAssetBindingSheet(migrationID: migrationID, item: item) {
                    Task { await model.refreshVisibleItemsAfterBindingChange() }
                }
            }
        }
    }
}

private struct PhoneArchiveAssetBindingSheet: View {
    let migrationID: UUID
    let item: PhoneArchiveImportedItem
    let onChanged: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var candidates: [PhoneArchiveAssetCandidate] = []
    @State private var boundAssets: [PhoneArchiveBoundAsset] = []
    @State private var selected: PhoneArchiveAssetCandidate?
    @State private var revocationTarget: PhoneArchiveBoundAsset?
    @State private var comparisonTarget: PhoneArchiveBoundAsset?
    @State private var showRevokeConfirmation = false
    @State private var message: String?
    @State private var isBusy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("关联现有 Mac 资产").font(.title2.weight(.semibold))
            Text("iPhone 归档：\(item.sourceLocalIdentifier) · \(item.id.uuidString)")
                .font(.caption).textSelection(.enabled)
            Text("按文件名、来源或资产 ID 搜索，然后核对来源和定位信息。关联只记录身份；不会移动文件或合并标签、相册与收藏。")
                .font(.footnote).foregroundStyle(.secondary)
            if !boundAssets.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("已确认的 Mac 关联").font(.subheadline.weight(.semibold))
                    ForEach(boundAssets) { asset in
                        HStack {
                            Text("\(asset.displayName) · \(asset.sourceName) · \(asset.id.uuidString)")
                                .font(.caption).textSelection(.enabled)
                            Spacer()
                            Button("对账…") { comparisonTarget = asset }
                                .disabled(isBusy)
                            Button("解除…") {
                                revocationTarget = asset
                                showRevokeConfirmation = true
                            }
                                .disabled(isBusy)
                        }
                    }
                }
            }
            HStack {
                TextField("至少输入两个字符", text: $search)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { Task { await loadCandidates() } }
                Button("搜索") { Task { await loadCandidates() } }
                    .disabled(search.trimmingCharacters(in: .whitespacesAndNewlines).count < 2 || isBusy)
            }
            if let message {
                Text(message).font(.footnote).foregroundStyle(.orange)
            }
            List(candidates) { candidate in
                Button {
                    selected = candidate
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(candidate.displayName).font(.headline)
                            Spacer()
                            if selected?.id == candidate.id {
                                Image(systemName: "checkmark.circle.fill")
                            }
                        }
                        Text("\(candidate.sourceName) · \(candidate.locatorDescription)")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        Text(candidate.id.uuidString)
                            .font(.caption2).foregroundStyle(.tertiary).textSelection(.enabled)
                        if let createdAtMs = candidate.createdAtMs {
                            Text(Date(timeIntervalSince1970: TimeInterval(createdAtMs) / 1_000)
                                .formatted(date: .abbreviated, time: .shortened))
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        if let bound = candidate.boundMediaID, bound != item.id {
                            Text("已关联其他媒体").font(.caption).foregroundStyle(.orange)
                        }
                    }
                }
                .buttonStyle(.plain)
                .disabled(candidate.boundMediaID != nil && candidate.boundMediaID != item.id)
            }
            if let selected {
                Text("待确认：\(selected.displayName)（\(selected.sourceName)）→ iPhone 归档 \(item.sourceLocalIdentifier)")
                    .font(.footnote.weight(.medium))
            }
            HStack {
                Spacer()
                Button("完成") { dismiss() }
                Button("确认关联") { Task { await confirm() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(selected == nil || isBusy)
            }
        }
        .padding(20)
        .frame(minWidth: 620, minHeight: 500)
        .task { await loadBoundAssets() }
        .confirmationDialog(
            "解除这项 Mac 资产的身份关联？",
            isPresented: $showRevokeConfirmation,
            presenting: revocationTarget
        ) { asset in
            Button("解除关联", role: .destructive) {
                Task { await revoke(asset) }
            }
        } message: { asset in
            Text("\(asset.displayName) 将不再与此 iPhone 归档视为同一媒体。文件和两端整理信息不会删除。")
        }
        .sheet(item: $comparisonTarget) { asset in
            PhoneArchiveFactComparisonSheet(
                migrationID: migrationID, mediaID: item.id, asset: asset,
                onChanged: onChanged
            )
        }
    }

    private func loadBoundAssets() async {
        guard let importer = PhoneArchiveImportProcessHolder.importer() else { return }
        do {
            boundAssets = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.boundAssets(migrationID: migrationID, mediaID: item.id)
            }
        } catch {
            message = "读取已关联资产失败：\(error.localizedDescription)"
        }
    }

    private func loadCandidates() async {
        guard !isBusy, let importer = PhoneArchiveImportProcessHolder.importer() else { return }
        let term = search
        isBusy = true
        defer { isBusy = false }
        do {
            candidates = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.assetBindingCandidates(
                    migrationID: migrationID, mediaID: item.id, search: term
                )
            }
            selected = nil
            message = candidates.isEmpty
                ? "前 500 条检索结果中没有同类型的可用 Mac 资产，请缩小关键词。" : nil
        } catch {
            selected = nil
            message = "搜索失败：\(error.localizedDescription)"
        }
    }

    private func confirm() async {
        guard !isBusy, let selected,
              let importer = PhoneArchiveImportProcessHolder.importer() else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            _ = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.confirmAssetBinding(
                    migrationID: migrationID, mediaID: item.id, candidate: selected
                )
            }
            await loadBoundAssets()
            candidates = []
            self.selected = nil
            message = "关联已记录；整理信息仍需单独对账。"
            onChanged()
        } catch {
            message = "关联失败：\(error.localizedDescription)"
        }
    }

    private func revoke(_ asset: PhoneArchiveBoundAsset) async {
        guard !isBusy, let importer = PhoneArchiveImportProcessHolder.importer() else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            _ = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.revokeAssetBinding(
                    migrationID: migrationID, mediaID: item.id, assetID: asset.id,
                    confirmationEventID: asset.confirmationEventID
                )
            }
            await loadBoundAssets()
            candidates = []
            selected = nil
            message = "关联已解除并保留审计记录。"
            onChanged()
        } catch {
            message = "解除失败：\(error.localizedDescription)"
        }
    }
}

private struct PhoneArchiveFactComparisonSheet: View {
    private struct TagSyncTarget {
        let operationID = UUID()
        let tag: PhoneArchiveTagComparison
        let fact: RemoteLocalLibrarySyncStore.SharedTagFact
    }

    private struct MacOnlyTagSyncTarget {
        let operationID = UUID()
        let tag: PhoneArchiveMacOnlyTagDecision
    }

    private struct PhoneToMacTarget {
        let operationID = UUID()
        let tag: PhoneArchiveTagComparison
        let fact: RemoteLocalLibrarySyncStore.SharedTagFact
    }

    let migrationID: UUID
    let mediaID: UUID
    let asset: PhoneArchiveBoundAsset
    let onChanged: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var comparison: PhoneArchiveBoundFactComparison?
    @State private var message: String?
    @State private var aliasTarget: PhoneArchiveTagComparison?
    @State private var revokeAliasTarget: PhoneArchiveTagComparison?
    @State private var liveProjection: RemoteLocalLibrarySyncStore.Projection?
    @State private var outboundIntents: [PhoneArchiveMacTagOutboundIntent] = []
    @State private var sharedStatus: String?
    @State private var tagSyncTarget: TagSyncTarget?
    @State private var macOnlyTagSyncTarget: MacOnlyTagSyncTarget?
    @State private var phoneToMacTarget: PhoneToMacTarget?
    @State private var showAliasConfirmation = false
    @State private var showAliasRevocation = false
    @State private var showTagSyncConfirmation = false
    @State private var showPhoneToMacConfirmation = false
    @State private var isBusy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("整理信息对账 · \(asset.displayName)")
                    .font(.title2.weight(.semibold))
                Spacer()
                Button("刷新对账") { Task { await loadComparison() } }
                    .disabled(isBusy)
                Button("完成") { dismiss() }
            }
            Text("归档事实是历史快照；手机共享账本显示当前已提交的字段版本。提交 Mac 决定后，手机仍需主动同步并应用。")
                .font(.footnote).foregroundStyle(.secondary)
            Text("明确确认同名标签映射只解决身份；两端标签决定仍需按版本单独收敛。")
                .font(.footnote).foregroundStyle(.secondary)
            if let sharedStatus {
                Text(sharedStatus).font(.footnote).foregroundStyle(.secondary)
            }
            if !outboundIntents.isEmpty {
                ForEach(outboundIntents) { intent in
                    HStack {
                        Text("\(intent.phoneTagName)：\(intent.state == .prepared ? "提交待核查" : "旧提交存在冲突")")
                            .font(.footnote)
                        if intent.state == .prepared {
                            Button("核查并继续") {
                                Task { await resumeOutboundTagIntent(intent) }
                            }
                            .disabled(isBusy)
                        }
                    }
                }
            }
            if let message {
                Text(message).foregroundStyle(.orange)
            }
            if let comparison {
                Text(comparison.factSnapshotSequence == 0
                     ? "归档事实版本：初始清单"
                     : "归档事实快照序号：\(comparison.factSnapshotSequence)")
                    .font(.caption).foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("标签决定").font(.headline)
                        if comparison.tags.isEmpty {
                            Text("归档中没有标签决定").foregroundStyle(.secondary)
                        }
                        ForEach(comparison.tags) { tag in
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(tag.phoneTagName) · \(tagStateText(tag.state))")
                                    .font(.subheadline.weight(.medium))
                                Text("手机归档快照：\(tag.phoneDecision.rawValue) · Mac 当前：\(tag.macDecision ?? "未设置")")
                                    .font(.caption).foregroundStyle(.secondary)
                                if let fact = sharedTagFact(for: tag) {
                                    Text("手机共享账本：\(fact.tagName) · \(fact.decision.rawValue) · 字段版本 \(fact.revision)")
                                        .font(.caption).foregroundStyle(.secondary)
                                    if canSubmitMacDecision(tag, to: fact) {
                                        Button("把 Mac 当前决定提交到手机共享账本…") {
                                            tagSyncTarget = TagSyncTarget(tag: tag, fact: fact)
                                            showTagSyncConfirmation = true
                                        }
                                        .disabled(isBusy)
                                    }
                                    if canApplySharedDecision(tag, fact: fact) {
                                        Button("把手机共享决定应用到 Mac 资产…") {
                                            phoneToMacTarget = PhoneToMacTarget(tag: tag, fact: fact)
                                            showPhoneToMacConfirmation = true
                                        }
                                        .disabled(isBusy)
                                    }
                                } else if liveProjection != nil {
                                    Text("当前共享范围没有此标签字段，暂不能从 Mac 写入。")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                if let macTagName = tag.macTagName {
                                    Text("Mac 标签：\(macTagName)")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Text("手机 ID：\(tag.phoneTagID.uuidString) · Mac ID：\(tag.macTagID?.uuidString ?? "未建立")")
                                    .font(.caption2).foregroundStyle(.tertiary)
                                    .textSelection(.enabled)
                                if tag.state == .nameAliasRequired,
                                   tag.macTagID != nil, tag.macTagUpdatedAtMs != nil {
                                    Button("确认这两个标签为同一身份…") {
                                        aliasTarget = tag
                                        showAliasConfirmation = true
                                    }
                                    .disabled(isBusy)
                                }
                                if tag.aliasConfirmationEventID != nil {
                                    Button("解除已确认的标签映射…") {
                                        revokeAliasTarget = tag
                                        showAliasRevocation = true
                                    }
                                    .disabled(isBusy)
                                }
                            }
                            Divider()
                        }
                        if !comparison.macOnlyTags.isEmpty {
                            Text("仅 Mac 有决定的标签").font(.headline)
                            ForEach(comparison.macOnlyTags) { tag in
                                Text("\(tag.tagName)：\(tag.decision)")
                                    .font(.subheadline)
                                if canSubmitMacOnlyTag(tag) {
                                    Button("把新标签及决定提交到手机共享账本…") {
                                        macOnlyTagSyncTarget = MacOnlyTagSyncTarget(tag: tag)
                                        showTagSyncConfirmation = false
                                    }
                                    .disabled(isBusy)
                                }
                            }
                        }
                        Text("ImageAll 收藏目标").font(.headline)
                        Text("手机归档：\(favoriteText(comparison.phoneFavoriteTarget)) · Mac：\(favoriteText(comparison.macFavoriteTarget))")
                        Text("iPhone ImageAll 集合").font(.headline)
                        Text(comparison.phoneCollectionNames.isEmpty
                             ? "无已纳入成员" : comparison.phoneCollectionNames.joined(separator: "、"))
                        Text("Mac 主图库尚无对应的 ImageAll 集合成员表；此处仅展示手机归档事实。")
                            .font(.caption).foregroundStyle(.secondary)
                        Text("iPhone Photos 来源相册").font(.headline)
                        Text(comparison.phoneAppleAlbumNames.isEmpty
                             ? "无已记录成员" : comparison.phoneAppleAlbumNames.joined(separator: "、"))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if message == nil {
                ProgressView("正在读取两端整理信息…")
            }
        }
        .padding(20)
        .frame(minWidth: 680, minHeight: 540)
        .task { await loadComparison() }
        .confirmationDialog(
            "确认标签身份映射？",
            isPresented: $showAliasConfirmation,
            presenting: aliasTarget
        ) { tag in
            Button("确认映射") { Task { await confirmAlias(tag) } }
        } message: { tag in
            Text("手机“\(tag.phoneTagName)”（\(tag.phoneTagID.uuidString)）与 Mac“\(tag.macTagName ?? "")”（\(tag.macTagID?.uuidString ?? "")）将在该手机安装及来源 epoch 范围内视为同一标签身份，适用于同范围其他媒体；不会改动任一端的标签决定。")
        }
        .confirmationDialog(
            "解除标签身份映射？",
            isPresented: $showAliasRevocation,
            presenting: revokeAliasTarget
        ) { tag in
            Button("解除映射", role: .destructive) {
                Task { await revokeAlias(tag) }
            }
        } message: { tag in
            Text("手机“\(tag.phoneTagName)”与 Mac“\(tag.macTagName ?? "")”在该手机来源范围内的身份映射将解除，其他媒体的对账也会受影响；两端标签决定不变。")
        }
        .confirmationDialog(
            "把 Mac 标签决定提交到手机共享账本？",
            isPresented: $showTagSyncConfirmation,
            presenting: tagSyncTarget
        ) { target in
            Button("提交 Mac 决定") { Task { await submitMacTagDecision(target) } }
        } message: { target in
            Text("“\(target.tag.phoneTagName)”当前手机共享决定为 \(target.fact.decision.rawValue)（版本 \(target.fact.revision)），Mac 决定为 \(target.tag.macDecision ?? "清除")。提交前会复核绑定、身份和两端版本；手机需稍后主动同步。")
        }
        .confirmationDialog(
            "把 Mac 新标签提交到手机共享账本？",
            isPresented: Binding(
                get: { macOnlyTagSyncTarget != nil },
                set: { if !$0 { macOnlyTagSyncTarget = nil } }
            ),
            presenting: macOnlyTagSyncTarget
        ) { target in
            Button("提交新标签") { Task { await submitMacOnlyTagDecision(target) } }
        } message: { target in
            Text("将 Mac 标签“\(target.tag.tagName)”及其 \(target.tag.decision) 决定按 Mac 标签 ID 建立为手机共享字段。手机需主动同步；若本机已有同名不同 ID 标签，手机会暂停该变化页并保留现有整理信息。")
        }
        .confirmationDialog(
            "把手机共享标签决定应用到 Mac 资产？",
            isPresented: $showPhoneToMacConfirmation,
            presenting: phoneToMacTarget
        ) { target in
            Button("应用手机决定") { Task { await applyPhoneTagDecisionToMac(target) } }
        } message: { target in
            Text("手机共享标签“\(target.fact.tagName)”（\(target.tag.phoneTagID.uuidString)）为 \(target.fact.decision.rawValue)（版本 \(target.fact.revision)），Mac 标签“\(target.tag.macTagName ?? "")”（\(target.tag.macTagID?.uuidString ?? "")）当前为 \(target.tag.macDecision ?? "未设置")。操作只修改已关联 Mac 资产的 ImageAll 标签决定，并记录版本和审计事件。")
        }
    }

    private func loadComparison() async {
        guard let importer = PhoneArchiveImportProcessHolder.importer() else {
            message = "图库尚未就绪。"
            return
        }
        await reconcileRecordedOutboundIntents(importer)
        do {
            let (loaded, intents) = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                let comparison = try importer.compareBoundAssetFacts(
                    migrationID: migrationID, mediaID: mediaID, assetID: asset.id
                )
                let intents = try importer.outboundTagIntents(
                    migrationID: migrationID, mediaID: mediaID, assetID: asset.id
                )
                return (comparison, intents)
            }
            comparison = loaded
            outboundIntents = intents
            message = nil
            do {
                let matches = try await RemoteHostProcessHolder.sharedPhoneProjections().filter {
                    $0.installID == loaded.sourceInstallID && $0.sourceEpoch == loaded.sourceEpoch
                }
                if matches.count == 1, let matched = matches.first,
                   matched.selectedAssetIDs.contains(mediaID),
                   matched.assets.contains(where: { $0.id == mediaID }) {
                    liveProjection = matched
                    sharedStatus = "手机共享来源已匹配，范围版本 \(matched.scopeRevision)；提交需确认标签字段。"
                } else {
                    liveProjection = nil
                    sharedStatus = matches.count > 1
                        ? "同一手机来源对应多个共享范围，需先解决身份歧义。"
                        : "此归档媒体尚未出现在当前手机共享范围，暂不能提交 Mac 决定。"
                }
            } catch {
                liveProjection = nil
                sharedStatus = "读取手机共享账本失败：\(error.localizedDescription)"
            }
        } catch {
            comparison = nil
            outboundIntents = []
            liveProjection = nil
            sharedStatus = nil
            message = "对账失败：\(error.localizedDescription)"
        }
    }

    private func sharedTagFact(
        for tag: PhoneArchiveTagComparison
    ) -> RemoteLocalLibrarySyncStore.SharedTagFact? {
        liveProjection?.sharedTagFacts.first {
            $0.assetID == mediaID && $0.tagID == tag.phoneTagID
        }
    }

    private func canSubmitMacDecision(
        _ tag: PhoneArchiveTagComparison,
        to fact: RemoteLocalLibrarySyncStore.SharedTagFact
    ) -> Bool {
        (tag.state == .same || tag.state == .decisionDiffers
            || tag.state == .macDecisionMissing)
            && (tag.macDecision == RemoteLocalLibraryDecision.accepted.rawValue
                || tag.macDecision == RemoteLocalLibraryDecision.rejected.rawValue
                || tag.macDecision == nil)
            && (tag.macDecision ?? RemoteLocalLibraryDecision.cleared.rawValue)
                != fact.decision.rawValue
            && !outboundIntents.contains(where: {
                $0.state == .prepared && $0.phoneTagID == tag.phoneTagID
            })
    }

    private func canSubmitMacOnlyTag(_ tag: PhoneArchiveMacOnlyTagDecision) -> Bool {
        guard let projection = liveProjection, tag.isActive,
              tag.decision == RemoteLocalLibraryDecision.accepted.rawValue
                || tag.decision == RemoteLocalLibraryDecision.rejected.rawValue,
              !tag.tagName.isEmpty,
              tag.tagName == tag.tagName.trimmingCharacters(in: .whitespacesAndNewlines),
              tag.tagName.count <= 120, tag.tagName.utf8.count <= 512,
              !outboundIntents.contains(where: {
                  $0.state == .prepared && $0.phoneTagID == tag.tagID
              }) else { return false }
        return phoneTagIdentityAvailable(tag, in: projection)
    }

    private func phoneTagIdentityAvailable(
        _ tag: PhoneArchiveMacOnlyTagDecision,
        in projection: RemoteLocalLibrarySyncStore.Projection
    ) -> Bool {
        !projection.sharedTagFacts.contains { fact in
            (fact.assetID == mediaID && fact.tagID == tag.tagID)
                || (fact.tagID == tag.tagID && fact.tagName != tag.tagName)
                || (fact.tagID != tag.tagID
                    && RemoteLocalLibrarySyncStore.sameTagIdentityName(
                        fact.tagName, tag.tagName
                    ))
        }
    }

    private func canApplySharedDecision(
        _ tag: PhoneArchiveTagComparison,
        fact: RemoteLocalLibrarySyncStore.SharedTagFact
    ) -> Bool {
        (tag.state == .same || tag.state == .decisionDiffers
            || tag.state == .macDecisionMissing)
            && tag.macTagID != nil
            && tag.macDecision != (fact.decision == .cleared ? nil : fact.decision.rawValue)
    }

    /// Finishes only operations already proven by the durable JSON ledger.
    /// A prepared operation without that proof remains visible for explicit retry.
    private func reconcileRecordedOutboundIntents(
        _ importer: VerifiedPhoneArchiveImporter
    ) async {
        let intents: [PhoneArchiveMacTagOutboundIntent]
        do {
            intents = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.outboundTagIntents(
                    migrationID: migrationID, mediaID: mediaID, assetID: asset.id
                )
            }
        } catch { return }
        for intent in intents where intent.state == .prepared {
            guard let receipt = try? await RemoteHostProcessHolder.sharedPhoneMacTagOperation(
                deviceID: intent.phoneDeviceID, operationID: intent.id
            ) else { continue }
            _ = try? await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.finalizeOutboundMacTagDecision(
                    operationID: intent.id, receipt: receipt,
                    timestampMs: Int64(Date().timeIntervalSince1970 * 1_000)
                )
            }
        }
    }

    private func resumeOutboundTagIntent(
        _ intent: PhoneArchiveMacTagOutboundIntent
    ) async {
        guard !isBusy, intent.state == .prepared,
              let importer = PhoneArchiveImportProcessHolder.importer() else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            if let receipt = try await RemoteHostProcessHolder.sharedPhoneMacTagOperation(
                deviceID: intent.phoneDeviceID, operationID: intent.id
            ) {
                _ = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                    try importer.finalizeOutboundMacTagDecision(
                        operationID: intent.id, receipt: receipt,
                        timestampMs: Int64(Date().timeIntervalSince1970 * 1_000)
                    )
                }
                await loadComparison()
                message = "已凭共享账本中的操作回执确认此前提交；手机仍需主动同步。"
                return
            }
            let paired = await RemoteHostProcessHolder.pairedDevices().contains {
                $0.deviceID == intent.phoneDeviceID
            }
            let projection = try await RemoteHostProcessHolder.sharedPhoneProjections().first {
                $0.deviceID == intent.phoneDeviceID
            }
            let catalog = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.compareBoundAssetFacts(
                    migrationID: intent.migrationID,
                    mediaID: intent.mediaID, assetID: intent.assetID
                )
            }
            let tag = catalog.tags.first { $0.phoneTagID == intent.phoneTagID }
            let macOnlyTag = catalog.macOnlyTags.first { $0.tagID == intent.macTagID }
            let fact = projection?.sharedTagFacts.first {
                $0.assetID == intent.mediaID && $0.tagID == intent.phoneTagID
            }
            let catalogFieldMatches: Bool
            let phoneFieldMatches: Bool
            if intent.phoneExpectedRevision == 0 {
                catalogFieldMatches = macOnlyTag?.tagName == intent.phoneTagName
                    && macOnlyTag?.tagUpdatedAtMs == intent.macTagUpdatedAtMs
                    && macOnlyTag?.decisionRevision == intent.macExpectedRevision
                    && macOnlyTag?.decision == intent.macExpectedDecision.rawValue
                    && macOnlyTag?.isActive == true
                phoneFieldMatches = fact == nil && projection.map { currentProjection in
                    macOnlyTag.map { currentTag in
                        phoneTagIdentityAvailable(currentTag, in: currentProjection)
                    } ?? false
                } ?? false
            } else {
                catalogFieldMatches = tag?.macTagID == intent.macTagID
                    && tag?.macDecisionRevision == intent.macExpectedRevision
                    && (tag?.macDecision ?? RemoteLocalLibraryDecision.cleared.rawValue)
                        == intent.macExpectedDecision.rawValue
                    && (tag?.state == .same || tag?.state == .decisionDiffers
                        || tag?.state == .macDecisionMissing)
                phoneFieldMatches = fact?.revision == intent.phoneExpectedRevision
                    && fact?.decision == intent.phoneExpectedDecision
            }
            guard paired,
                  catalog.sourceInstallID == intent.sourceInstallID,
                  catalog.sourceEpoch == intent.sourceEpoch,
                  catalog.bindingConfirmationEventID == intent.bindingConfirmationEventID,
                  catalogFieldMatches,
                  projection?.installID == intent.sourceInstallID,
                  projection?.sourceEpoch == intent.sourceEpoch,
                  projection?.scopeRevision == intent.phoneScopeRevision,
                  projection?.selectedAssetIDs.contains(intent.mediaID) == true,
                  projection?.assets.contains(where: { $0.id == intent.mediaID }) == true,
                  phoneFieldMatches else {
                try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                    try importer.markOutboundMacTagConflict(
                        operationID: intent.id,
                        timestampMs: Int64(Date().timeIntervalSince1970 * 1_000)
                    )
                }
                await loadComparison()
                message = "待处理提交的身份或版本已变化，已停止重试；请重新对账后创建新操作。"
                return
            }
            _ = try await RemoteHostProcessHolder.setSharedPhoneTagDecision(
                deviceID: intent.phoneDeviceID, assetID: intent.mediaID,
                tagID: intent.phoneTagID, decision: intent.desiredDecision,
                expectedRevision: intent.phoneExpectedRevision,
                expectedInstallID: intent.sourceInstallID,
                expectedSourceEpoch: intent.sourceEpoch,
                expectedScopeRevision: intent.phoneScopeRevision,
                operationID: intent.id,
                tagNameForCreate: intent.phoneExpectedRevision == 0
                    ? intent.phoneTagName : nil
            )
            guard let receipt = try await RemoteHostProcessHolder.sharedPhoneMacTagOperation(
                deviceID: intent.phoneDeviceID, operationID: intent.id
            ) else {
                throw PhoneArchiveImportError.missingImportJournal
            }
            _ = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.finalizeOutboundMacTagDecision(
                    operationID: intent.id, receipt: receipt,
                    timestampMs: Int64(Date().timeIntervalSince1970 * 1_000)
                )
            }
            await loadComparison()
            message = "待处理提交已按原操作 ID 完成，手机仍需主动同步。"
        } catch {
            await loadComparison()
            message = "待处理提交仍需核查：\(error.localizedDescription)"
        }
    }

    private func applyPhoneTagDecisionToMac(_ target: PhoneToMacTarget) async {
        guard !isBusy, let comparison, let projection = liveProjection,
              sharedTagFact(for: target.tag) == target.fact,
              let importer = PhoneArchiveImportProcessHolder.importer() else {
            message = "对账已变化，请刷新后重试。"
            return
        }
        isBusy = true
        defer { isBusy = false }
        do {
            guard (await RemoteHostProcessHolder.pairedDevices()).contains(where: {
                $0.deviceID == projection.deviceID
            }) else {
                message = "手机已解除配对，不能应用共享决定。"
                return
            }
            let before = try await RemoteHostProcessHolder.sharedPhoneProjections().first {
                $0.deviceID == projection.deviceID
            }
            guard before?.installID == comparison.sourceInstallID,
                  before?.sourceEpoch == comparison.sourceEpoch,
                  before?.scopeRevision == projection.scopeRevision,
                  before?.selectedAssetIDs.contains(mediaID) == true,
                  before?.assets.contains(where: { $0.id == mediaID }) == true,
                  before?.sharedTagFacts.first(where: {
                      $0.assetID == mediaID && $0.tagID == target.tag.phoneTagID
                  }) == target.fact else {
                message = "手机共享范围或标签字段已变化，请刷新对账。"
                return
            }
            _ = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.applySharedPhoneTagDecisionToBoundAsset(
                    operationID: target.operationID,
                    migrationID: migrationID, mediaID: mediaID, assetID: asset.id,
                    expectedComparison: comparison, expectedTag: target.tag,
                    phoneDeviceID: projection.deviceID,
                    phoneScopeRevision: projection.scopeRevision,
                    sharedFact: target.fact,
                    timestampMs: Int64(Date().timeIntervalSince1970 * 1_000)
                )
            }
            let after = try? await RemoteHostProcessHolder.sharedPhoneProjections().first {
                $0.deviceID == projection.deviceID
            }
            let unchanged = after?.installID == comparison.sourceInstallID
                && after?.sourceEpoch == comparison.sourceEpoch
                && after?.scopeRevision == projection.scopeRevision
                && after?.sharedTagFacts.first(where: {
                    $0.assetID == mediaID && $0.tagID == target.tag.phoneTagID
                }) == target.fact
            await loadComparison()
            onChanged()
            message = unchanged
                ? "手机共享决定已应用到 Mac 资产并留审计记录；手机实际本地状态仍以其下次同步为准。"
                : "Mac 资产已修改，但手机共享字段随后变化或无法复核；请重新对账，勿视为收敛完成。"
        } catch {
            message = "应用失败：\(error.localizedDescription)"
        }
    }

    private func submitMacTagDecision(_ target: TagSyncTarget) async {
        guard !isBusy, let comparison, let projection = liveProjection,
              sharedTagFact(for: target.tag) == target.fact,
              let importer = PhoneArchiveImportProcessHolder.importer() else {
            message = "对账已变化，请刷新后重试。"
            return
        }
        isBusy = true
        defer { isBusy = false }
        var prepared = false
        do {
            let decision = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.validateBoundMacTagDecision(
                    migrationID: migrationID, mediaID: mediaID, assetID: asset.id,
                    expectedComparison: comparison, expectedTag: target.tag
                )
            }
            let current = try await RemoteHostProcessHolder.sharedPhoneProjections().first {
                $0.deviceID == projection.deviceID
            }
            guard current?.installID == comparison.sourceInstallID,
                  current?.sourceEpoch == comparison.sourceEpoch,
                  current?.scopeRevision == projection.scopeRevision,
                  current?.selectedAssetIDs.contains(mediaID) == true,
                  current?.assets.contains(where: { $0.id == mediaID }) == true,
                  current?.sharedTagFacts.first(where: {
                      $0.assetID == mediaID && $0.tagID == target.tag.phoneTagID
                  }) == target.fact else {
                message = "手机共享范围或标签字段已变化，请刷新对账。"
                return
            }
            let intent = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.prepareOutboundMacTagDecision(
                    operationID: target.operationID,
                    migrationID: migrationID, mediaID: mediaID, assetID: asset.id,
                    expectedComparison: comparison, expectedTag: target.tag,
                    phoneDeviceID: projection.deviceID,
                    phoneScopeRevision: projection.scopeRevision,
                    sharedFact: target.fact,
                    timestampMs: Int64(Date().timeIntervalSince1970 * 1_000)
                )
            }
            prepared = true
            _ = try await RemoteHostProcessHolder.setSharedPhoneTagDecision(
                deviceID: projection.deviceID, assetID: mediaID,
                tagID: target.tag.phoneTagID, decision: decision,
                expectedRevision: target.fact.revision,
                expectedInstallID: comparison.sourceInstallID,
                expectedSourceEpoch: comparison.sourceEpoch,
                expectedScopeRevision: projection.scopeRevision,
                operationID: intent.id
            )
            guard let receipt = try await RemoteHostProcessHolder.sharedPhoneMacTagOperation(
                deviceID: projection.deviceID, operationID: intent.id
            ) else {
                throw PhoneArchiveImportError.missingImportJournal
            }
            _ = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.finalizeOutboundMacTagDecision(
                    operationID: intent.id, receipt: receipt,
                    timestampMs: Int64(Date().timeIntervalSince1970 * 1_000)
                )
            }
            do {
                _ = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                    try importer.validateBoundMacTagDecision(
                        migrationID: migrationID, mediaID: mediaID, assetID: asset.id,
                        expectedComparison: comparison, expectedTag: target.tag
                    )
                }
                await loadComparison()
                message = liveProjection == nil
                    ? "Mac 决定已提交，但共享账本重新读取失败；请刷新对账确认，手机仍需主动同步。"
                    : "Mac 决定已提交到手机共享账本；手机主动同步后才会应用。"
            } catch {
                await loadComparison()
                message = "共享账本已提交，但 Mac 事实随后变化；请重新对账，勿将本次视为收敛完成。"
            }
        } catch {
            await loadComparison()
            message = prepared
                ? "提交状态待核查：\(error.localizedDescription)。请使用“核查并继续”，不要重复新建操作。"
                : "提交失败：\(error.localizedDescription)"
        }
    }

    private func submitMacOnlyTagDecision(_ target: MacOnlyTagSyncTarget) async {
        guard !isBusy, let comparison, let projection = liveProjection,
              canSubmitMacOnlyTag(target.tag),
              let decision = RemoteLocalLibraryDecision(rawValue: target.tag.decision),
              let importer = PhoneArchiveImportProcessHolder.importer() else {
            message = "对账已变化，请刷新后重试。"
            return
        }
        isBusy = true
        defer { isBusy = false }
        var prepared = false
        do {
            let current = try await RemoteHostProcessHolder.sharedPhoneProjections().first {
                $0.deviceID == projection.deviceID
            }
            guard let current,
                  current.installID == comparison.sourceInstallID,
                  current.sourceEpoch == comparison.sourceEpoch,
                  current.scopeRevision == projection.scopeRevision,
                  current.selectedAssetIDs.contains(mediaID),
                  current.assets.contains(where: { $0.id == mediaID }),
                  phoneTagIdentityAvailable(target.tag, in: current) else {
                message = "手机共享范围或标签身份已变化，请刷新对账。"
                return
            }
            let intent = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.prepareOutboundMacOnlyTagDecision(
                    operationID: target.operationID,
                    migrationID: migrationID, mediaID: mediaID, assetID: asset.id,
                    expectedComparison: comparison, expectedTag: target.tag,
                    phoneDeviceID: projection.deviceID,
                    phoneScopeRevision: projection.scopeRevision,
                    timestampMs: Int64(Date().timeIntervalSince1970 * 1_000)
                )
            }
            prepared = true
            _ = try await RemoteHostProcessHolder.setSharedPhoneTagDecision(
                deviceID: projection.deviceID, assetID: mediaID,
                tagID: target.tag.tagID, decision: decision,
                expectedRevision: 0,
                expectedInstallID: comparison.sourceInstallID,
                expectedSourceEpoch: comparison.sourceEpoch,
                expectedScopeRevision: projection.scopeRevision,
                operationID: intent.id,
                tagNameForCreate: target.tag.tagName
            )
            guard let receipt = try await RemoteHostProcessHolder.sharedPhoneMacTagOperation(
                deviceID: projection.deviceID, operationID: intent.id
            ) else {
                throw PhoneArchiveImportError.missingImportJournal
            }
            _ = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.finalizeOutboundMacTagDecision(
                    operationID: intent.id, receipt: receipt,
                    timestampMs: Int64(Date().timeIntervalSince1970 * 1_000)
                )
            }
            let latest = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.compareBoundAssetFacts(
                    migrationID: migrationID, mediaID: mediaID, assetID: asset.id
                )
            }
            await loadComparison()
            message = latest.bindingConfirmationEventID == comparison.bindingConfirmationEventID
                && latest.macOnlyTags.contains(target.tag)
                ? "Mac 新标签已写入手机共享账本；手机主动同步后才会应用。"
                : "共享账本已写入，但 Mac 标签随后变化；请重新对账。"
        } catch {
            await loadComparison()
            message = prepared
                ? "新标签提交状态待核查：\(error.localizedDescription)。请使用“核查并继续”。"
                : "新标签提交失败：\(error.localizedDescription)"
        }
    }

    private func confirmAlias(_ tag: PhoneArchiveTagComparison) async {
        guard !isBusy, let comparison,
              let macTagID = tag.macTagID,
              let macTagUpdatedAtMs = tag.macTagUpdatedAtMs,
              let importer = PhoneArchiveImportProcessHolder.importer() else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            _ = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.confirmTagAlias(
                    migrationID: migrationID, mediaID: mediaID, assetID: asset.id,
                    phoneTagID: tag.phoneTagID, phoneTagName: tag.phoneTagName,
                    macTagID: macTagID, macTagUpdatedAtMs: macTagUpdatedAtMs,
                    expectedFactSnapshotSequence: comparison.factSnapshotSequence
                )
            }
            await loadComparison()
            message = "标签身份映射已记录；决定仍待版本化收敛。"
        } catch {
            message = "标签映射失败：\(error.localizedDescription)"
        }
    }

    private func revokeAlias(_ tag: PhoneArchiveTagComparison) async {
        guard !isBusy, let macTagID = tag.macTagID,
              let confirmationEventID = tag.aliasConfirmationEventID,
              let importer = PhoneArchiveImportProcessHolder.importer() else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            _ = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                try importer.revokeTagAlias(
                    migrationID: migrationID, mediaID: mediaID, assetID: asset.id,
                    phoneTagID: tag.phoneTagID, macTagID: macTagID,
                    confirmationEventID: confirmationEventID
                )
            }
            await loadComparison()
            message = "标签身份映射已解除并保留审计记录。"
        } catch {
            message = "解除映射失败：\(error.localizedDescription)"
        }
    }

    private func tagStateText(_ state: PhoneArchiveTagComparisonState) -> String {
        switch state {
        case .same: "一致"
        case .decisionDiffers: "决定不同"
        case .macDecisionMissing: "Mac 未设置决定"
        case .macTagMissing: "Mac 缺少标签身份"
        case .nameAliasRequired: "同名不同 ID，需确认映射"
        case .identityConflict: "标签身份冲突"
        case .macTagArchived: "Mac 标签已归档"
        case .nameDiffers: "已映射，但两端名称不同"
        }
    }

    private func favoriteText(_ value: Bool?) -> String {
        switch value {
        case true: "收藏"
        case false: "不收藏"
        case nil: "未设置"
        }
    }
}

private struct PhoneArchiveGridThumbnail: View {
    let url: URL?
    let isVideo: Bool
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(maxWidth: .infinity, maxHeight: 92)
                    .clipped()
            } else {
                Image(systemName: isVideo ? "play.rectangle" : "photo")
                    .font(.system(size: 38, weight: .light))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(height: 92)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .task(id: url) {
            image = nil
            guard let url else { return }
            let video = isVideo
            let data = await Task.detached(priority: .utility) {
                PhoneArchiveImagePreview.thumbnailData(
                    at: url, maxPixelSize: 320, isVideo: video
                )
            }.value
            guard !Task.isCancelled else { return }
            image = data.flatMap(NSImage.init(data:))
        }
    }
}

private struct PhoneArchivePreviewSheet: View {
    let preview: PhoneArchivePreview
    @State private var image: NSImage?
    @State private var player: AVPlayer?
    @State private var didLoadImage = false
    @State private var selectedResourceID: UUID?

    private var selectedResource: PhoneArchivePreviewResource? {
        preview.resources.first { $0.id == (selectedResourceID ?? preview.preferredResourceID) }
    }
    private var activeURL: URL { selectedResource?.url ?? preview.url }
    private var isVideo: Bool { selectedResource?.isVideo ?? preview.isVideo }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(preview.title).font(.headline).lineLimit(1)
                    Text("Mac 独立归档 · 手机无需连接")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("使用系统打开") { NSWorkspace.shared.open(activeURL) }
                    .buttonStyle(.bordered)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            Picker("归档版本", selection: Binding(
                get: { selectedResourceID ?? preview.preferredResourceID },
                set: { selectedResourceID = $0 }
            )) {
                ForEach(preview.resources) { resource in
                    Text(resource.label).tag(resource.id)
                }
            }
            .padding(.horizontal, 16)
            Text("仅查看归档中已保存的资源；调整数据不等于可重建全部编辑效果。")
                .font(.caption).foregroundStyle(.secondary)
            Group {
                if isVideo {
                    if let player {
                        VideoPlayer(player: player)
                    } else {
                        ProgressView("正在准备视频…")
                    }
                } else if let image {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                } else if !didLoadImage {
                    ProgressView("正在准备图片…")
                } else {
                    ContentUnavailableView(
                        "无法在 App 中预览此格式",
                        systemImage: "photo",
                        description: Text("可使用系统打开已校验的所选归档版本。")
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.black.opacity(0.94))
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if let metadata = preview.sourceMetadata {
                        Text("来源元数据").font(.subheadline.weight(.semibold))
                        Text("尺寸：\(metadata.pixelWidth.map(String.init) ?? "未知") × \(metadata.pixelHeight.map(String.init) ?? "未知")")
                        if let duration = metadata.durationSeconds {
                            Text("时长：\(duration, specifier: "%.3f") 秒")
                        }
                        if let modified = metadata.modifiedAtMs {
                            Text("来源修改时间（本机时区）：\(Date(timeIntervalSince1970: Double(modified) / 1_000).formatted())")
                        }
                        Text(metadata.location == nil ? "位置：来源未提供有效值" : "位置：已随归档保存，未发送地图服务")
                    } else {
                        Text("此归档未声明来源尺寸、时长、修改时间和位置覆盖。")
                    }
                    Text("整理信息").font(.subheadline.weight(.semibold))
                    Text("标签决定：\(tagSummary)")
                    Text("ImageAll 集合：\(collectionSummary)")
                    Text("来源 Photos 相册：\(albumSummary)")
                    Text("来源收藏：\(preview.facts.observedFavorite ? "是" : "否") · ImageAll 收藏目标：\(favoriteSummary)")
                }
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
            }
            .frame(maxHeight: 115)
        }
        .frame(minWidth: 720, minHeight: 540)
        .task(id: activeURL) {
            player?.pause()
            player = nil
            image = nil
            didLoadImage = false
            if isVideo {
                let playback = AVPlayer(url: activeURL)
                player = playback
                playback.play()
            } else {
                let url = activeURL
                let data = await Task.detached(priority: .utility) {
                    PhoneArchiveImagePreview.thumbnailData(
                        at: url, maxPixelSize: 2_048, isVideo: false
                    )
                }.value
                guard !Task.isCancelled else { return }
                image = data.flatMap(NSImage.init(data:))
                didLoadImage = true
            }
        }
        .onDisappear {
            player?.pause()
            player = nil
            image = nil
            didLoadImage = false
        }
    }

    private var tagSummary: String {
        let tags = preview.facts.tagDecisions.map { tag in
            let decision: String
            switch tag.decision {
            case .accepted: decision = "接受"
            case .rejected: decision = "拒绝"
            case .cleared: decision = "清除"
            }
            return "\(tag.tagName)（\(decision)）"
        }
        return tags.isEmpty ? "无" : tags.joined(separator: "、")
    }

    private var collectionSummary: String {
        let names = preview.facts.collections.map(\.collectionName)
        return names.isEmpty ? "无已纳入成员" : names.joined(separator: "、")
    }

    private var albumSummary: String {
        let names = preview.facts.appleAlbums.map { album in
            (album.folderPath.compactMap(\.title) + [album.albumTitle ?? "未命名相册"])
                .joined(separator: "/")
        }
        return names.isEmpty ? "未记录或无可访问成员" : names.joined(separator: "、")
    }

    private var favoriteSummary: String {
        switch preview.facts.favoriteTarget {
        case true: "是"
        case false: "否"
        case nil: "未设置"
        }
    }

}

enum PhoneArchiveImagePreview {
    nonisolated static func thumbnailData(
        at url: URL, maxPixelSize: Int, isVideo: Bool
    ) -> Data? {
        let thumbnail: CGImage
        if isVideo {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
            guard let frame = try? generator.copyCGImage(
                at: CMTime(seconds: 0.5, preferredTimescale: 600), actualTime: nil
            ) else { return nil }
            thumbnail = frame
        } else {
            guard let source = CGImageSourceCreateWithURL(
                url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary
            ), let frame = CGImageSourceCreateThumbnailAtIndex(
                source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                    kCGImageSourceShouldCache: false,
                ] as CFDictionary
            ) else { return nil }
            thumbnail = frame
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, "public.jpeg" as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, thumbnail, [
            kCGImageDestinationLossyCompressionQuality: 0.86,
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

private func hostJobTitle(_ phase: ImageAllMigrationHostJob.Phase) -> String {
    switch phase {
    case .received: "Mac 已接管，等待处理"
    case .verifying: "Mac 正在核验与入库"
    case .publishing: "正在加入图库"
    case .cleanup: "已可浏览，正在释放接收暂存"
    case .complete: "已可浏览，收尾完成"
    case .needsAttention: "需要在 Mac 处理"
    }
}

private struct SharedPhonePreviewRow: View {
    let device: UUID
    let sequence: Int64
    let asset: UUID
    let actions: RemoteHostProcessHolder.PhoneDirectory
    @State private var image: NSImage?
    @State private var expanded = false

    var body: some View {
        HStack {
            if let image {
                Button {
                    expanded.toggle()
                } label: {
                    Image(nsImage: image).resizable().scaledToFit().frame(height: expanded ? 370 : 100)
                }.buttonStyle(.plain)
                .accessibilityLabel(expanded ? "缩小手机预览" : "放大手机预览")
                Text("手机共享预览 · 原件在 iPhone").font(.caption)
            } else {
                Text("未收到预览 · 原件在 iPhone").font(.caption)
                Button("刷新预览") { Task { await refresh() } }
            }
        }.task(id: sequence) { await refresh() }
    }

    private func refresh() async {
        let bytes = await actions.preview(device, sequence, asset)
        guard !Task.isCancelled else { return }
        image = bytes.flatMap(NSImage.init(data:))
    }
}
