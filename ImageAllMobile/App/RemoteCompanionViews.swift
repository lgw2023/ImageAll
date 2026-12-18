import ImageAllRemoteClient
import ImageAllRemoteProtocol
import SwiftUI
import UIKit
import Vision
import VisionKit

struct RemoteCompanionRootView: View {
    @ObservedObject var model: RemoteCompanionModel
    @State private var isScannerPresented = false
    @State private var scannerMessage: String?
    @State private var isForgetPairingConfirmationPresented = false
    @State private var selectedTab: RemoteCompanionTab = .library

    var body: some View {
        Group {
            if model.isConnected {
                connectedTabs
            } else {
                NavigationStack {
                    connectionView
                        .navigationTitle("ImageAll Mobile")
                }
            }
        }
        .sheet(isPresented: $isScannerPresented) {
            NavigationStack {
                ZStack(alignment: .bottom) {
                    PairingQRCodeScannerView(
                        onPayload: acceptScan,
                        onError: { message in
                            scannerMessage = message
                        }
                    )
                    if let scannerMessage {
                        Text(scannerMessage)
                            .font(.footnote)
                            .foregroundStyle(.white)
                            .padding(12)
                            .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 12))
                            .padding()
                    } else {
                        Text("将 Mac 设置中的 ImageAll 配对二维码放入取景框")
                            .font(.footnote)
                            .foregroundStyle(.white)
                            .padding(12)
                            .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 12))
                            .padding()
                    }
                }
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle("扫描配对二维码")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { isScannerPresented = false }
                    }
                }
            }
        }
        .task {
            await model.restoreStoredSessionIfAvailable()
        }
        .confirmationDialog(
            "清除此 iPhone 的配对？",
            isPresented: $isForgetPairingConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button("清除本机配对凭据", role: .destructive) {
                model.forgetStoredPairing()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("之后可通过 USB 确认 Mac 身份或重新扫码。不会清除手机已选照片和本地整理信息；Mac 的旧设备记录需在 Mac 设置中另行移除。")
        }
    }

    private var connectedTabs: some View {
        VStack(spacing: 0) {
            RemoteConnectionHealthBanner(health: model.connectionHealth)
            if model.usbSelected {
                USBPhoneConnectionSection(model: model).padding(.horizontal)
            }

            Picker("Mac 图库页面", selection: $selectedTab) {
                Text("图库").tag(RemoteCompanionTab.library)
                Text("审核").tag(RemoteCompanionTab.review)
                Text("标签").tag(RemoteCompanionTab.tags)
                Text("任务").tag(RemoteCompanionTab.jobs)
                Text("Host").tag(RemoteCompanionTab.host)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)

            NavigationStack {
                switch selectedTab {
                case .library:
                    RemoteLibraryView(model: model)
                        .navigationTitle("图库")
                        .toolbar { disconnectToolbar }
                case .review:
                    RemoteReviewQueueView(model: model)
                        .navigationTitle("审核")
                        .toolbar { disconnectToolbar }
                case .tags:
                    RemoteTagLibraryView(model: model)
                        .navigationTitle("标签")
                        .toolbar { disconnectToolbar }
                case .jobs:
                    RemoteJobsView(model: model)
                        .navigationTitle("任务")
                        .toolbar { disconnectToolbar }
                case .host:
                    RemoteHostDashboardView(
                        model: model,
                        openSource: { sourceID in
                            model.librarySourceID = sourceID
                            selectedTab = .library
                            Task { await model.reloadAssets(reset: true) }
                        },
                        requestForgetPairing: {
                            isForgetPairingConfirmationPresented = true
                        }
                    )
                    .navigationTitle("Host")
                }
            }
            .id(selectedTab)
        }
    }

    @ToolbarContentBuilder
    private var disconnectToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button("暂时断开") { model.disconnect() }
        }
    }

    private var connectionView: some View {
        Form {
            Section("USB 有线连接") { USBPhoneConnectionSection(model: model) }
            if model.usbSelected {
                Text("要通过局域网发现 Mac、扫码或粘贴配对信息，请点“改用网络连接”。")
                    .font(.footnote).foregroundStyle(.secondary)
            } else if let publicBaseURL = model.publicBaseURL {
                Section("公网 Host") {
                    LabeledContent("入口", value: publicBaseURL)
                    Text("当前会话使用公网 HTTPS，不要求 iPhone 与 Mac 位于同一局域网。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                Section("局域网 Host") {
                    if model.discoveredHosts.isEmpty {
                        Text(model.isBrowsing ? "正在搜索…" : "未开始搜索")
                            .foregroundStyle(.secondary)
                        Text("若持续搜索不到，请在下方输入 Mac 的局域网地址后再扫码；127.0.0.1 只代表当前 iPhone。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(model.discoveredHosts) { discovered in
                            Button {
                                model.selectDiscoveredHost(discovered)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(discovered.name)
                                        Text("\(discovered.host):\(discovered.port)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if discovered.host == model.host, String(discovered.port) == model.port {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(.tint)
                                    }
                                }
                            }
                        }
                    }
                }
            }

            if model.hasStoredPairing {
                Section("已配对设备") {
                    Button {
                        Task { await model.reconnectStoredSession() }
                    } label: {
                        if model.isBusy {
                            ProgressView()
                        } else {
                            Label("重新连接已配对 Host", systemImage: "arrow.clockwise")
                        }
                    }
                    .disabled(model.isBusy)

                    Text("临时断开不会删除配对。重新连接无需刷新或扫描一次性二维码。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)

                    Button("清除此 iPhone 的配对", role: .destructive) {
                        isForgetPairingConfirmationPresented = true
                    }
                    .disabled(model.isBusy)
                }
            }

            if !model.usbSelected { networkPairingSections }

            if let statusMessage = model.statusMessage {
                Section("状态") {
                    Text(statusMessage)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .buttonStyle(.bordered)
        .onAppear { model.startBrowsing() }
        .onDisappear {
            if !model.isConnected {
                model.stopBrowsing()
            }
        }
    }

    private func acceptScan(_ payload: String) {
        isScannerPresented = false
        Task { await model.pairUsingScannedPayload(payload) }
    }

    private var canScan: Bool {
        #if DEBUG && targetEnvironment(simulator)
        if model.simulatedCameraPayload != nil { return true }
        #endif
        return DataScannerViewController.isSupported && DataScannerViewController.isAvailable
    }

    @ViewBuilder
    private var networkPairingSections: some View {
        Section("安全配对") {
            Button {
                scannerMessage = nil
                #if DEBUG && targetEnvironment(simulator)
                if let payload = model.simulatedCameraPayload {
                    model.simulatedCameraPayload = nil
                    acceptScan(payload)
                    return
                }
                #endif
                isScannerPresented = true
            } label: {
                Label("扫描 Mac 配对二维码", systemImage: "qrcode.viewfinder")
            }
            .disabled(!canScan)

            if !canScan {
                Text("当前设备不能使用相机扫码，可粘贴配对 JSON。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            DisclosureGroup("手动配对 JSON") {
                PairingJSONTextEditor(text: $model.pairingOfferJSON)
                    .frame(minHeight: 88)
                    .overlay {
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(.quaternary)
                    }
                    .accessibilityLabel("配对 JSON")
                Text("建议优先扫码或从剪贴板读取；输入框不会自动大写或替换引号。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("从剪贴板读取") {
                    model.loadPairingOfferFromPasteboard()
                }
                Button("清空", role: .destructive) {
                    model.pairingOfferJSON = ""
                }
                .disabled(model.pairingOfferJSON.isEmpty)
                Button("使用配对 JSON") {
                    Task { await model.pairUsingOfferJSON() }
                }
                .disabled(
                    model.isBusy
                        || model.pairingOfferJSON
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                            .isEmpty
                )
            }
        }

        Section("手动 Host / 调试连接") {
            TextField("主机", text: $model.host)
                .textInputAutapitalizationNever()
                .keyboardType(.URL)
                .onChange(of: model.host) { _, _ in
                    model.rememberEndpointHint()
                }
            TextField("端口", text: $model.port)
                .keyboardType(.numberPad)
                .onChange(of: model.port) { _, _ in
                    model.rememberEndpointHint()
                }
            SecureField("Access Token", text: $model.accessToken)
                .textInputAutapitalizationNever()
            Button {
                Task { await model.connect() }
            } label: {
                if model.isBusy {
                    ProgressView()
                } else {
                    Text("使用 Token 连接")
                }
            }
            .disabled(model.isBusy)
        }
    }
}

private struct RemoteConnectionHealthBanner: View {
    let health: RemoteEventConnectionHealth

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
            Text(message)
                .font(.footnote.weight(.medium))
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(color.opacity(0.12))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("连接状态：\(message)")
    }

    private var icon: String {
        switch health {
        case .connected:
            "checkmark.circle.fill"
        case .reconnecting:
            "arrow.trianglehead.2.clockwise.rotate.90"
        case .hostOffline:
            "wifi.exclamationmark"
        case .stopped:
            "pause.circle"
        }
    }

    private var color: Color {
        switch health {
        case .connected:
            .green
        case .reconnecting:
            .orange
        case .hostOffline, .stopped:
            .red
        }
    }

    private var message: String {
        switch health {
        case .connected:
            "已连接 · 内容会随 Mac Host 实时更新"
        case let .reconnecting(attempt):
            "正在重连（第 \(attempt) 次）· 当前内容可能已过期"
        case .hostOffline:
            "Host 离线 · 当前显示上次同步内容，将自动重试"
        case .stopped:
            "事件通道已停止 · 当前内容不是实时状态"
        }
    }
}

private struct RemoteTagSuggestionsView: View {
    @ObservedObject var model: RemoteCompanionModel
    @State private var mediaKind: RemoteAssetMediaKind = .image
    @State private var method: RemoteTagLibrarySuggestionMethod = .personalCentroid
    @State private var setup: RemoteTrainingSetupSnapshot?
    @State private var snapshot: RemoteTagLibrarySuggestionSnapshot?
    @State private var tagID: UUID?
    @State private var sourceIDs: Set<UUID> = []
    @State private var pendingRequest: RemoteTagLibrarySuggestionRequest?
    @State private var sending = false
    @State private var message: String?
    @State private var loadError: String?
    @State private var reloadID = 0
    @State private var commandTask: Task<Void, Never>?
    @State private var showsReview = false

    private var eligibleTags: [RemoteTrainingTagOption] {
        guard setup?.mediaKind == mediaKind, snapshot?.mediaKind == mediaKind else { return [] }
        let eligible = Set((snapshot?.tags ?? []).filter(\.personalEligible).map(\.tagID))
        return (setup?.tags ?? []).filter { eligible.contains($0.id) }
    }

    private var methodAvailable: Bool {
        guard snapshot?.mediaKind == mediaKind else { return false }
        return method == .personalCentroid ? snapshot?.personalCentroidAvailable == true : snapshot?.personalAdamWAvailable == true
    }

    private var canSubmit: Bool {
        model.canSendCommands && !sending && methodAvailable
            && eligibleTags.contains(where: { $0.id == tagID }) && !sourceIDs.isEmpty
            && sourceIDs.isSubset(of: Set((setup?.sources ?? []).map(\.id)))
    }

    var body: some View {
        Form {
            Section("建议范围") {
                Picker("媒体", selection: $mediaKind) {
                    Text("照片").tag(RemoteAssetMediaKind.image)
                    Text("视频").tag(RemoteAssetMediaKind.video)
                }
                .disabled(sending)
                Picker("模型", selection: $method) {
                    Text("个人质心模型").tag(RemoteTagLibrarySuggestionMethod.personalCentroid)
                    Text("个人 AdamW 模型").tag(RemoteTagLibrarySuggestionMethod.personalAdamW)
                }
                .disabled(sending)
                if !methodAvailable { Text("Host 未提供此方法，或正在加载能力。").foregroundStyle(.secondary) }
                Text("使用已发布的对应媒体模型分析所选来源；建议进入审核，不会自动接受标签。缺少模型时请先训练。")
                    .font(.caption).foregroundStyle(.secondary)
                NavigationLink("训练模型") { RemoteTrainingView(model: model) }
            }
            Section("选择一个标签") {
                if eligibleTags.isEmpty { Text("暂无满足样本条件的标签").foregroundStyle(.secondary) }
                ForEach(eligibleTags) { tag in
                    Button {
                        if tagID != tag.id { tagID = tag.id; pendingRequest = nil }
                    } label: {
                        HStack {
                            Text(tag.displayName)
                            Spacer()
                            if tagID == tag.id { Image(systemName: "checkmark") }
                        }
                    }
                    .disabled(sending)
                }
                if let option = snapshot?.tags.first(where: { $0.tagID == tagID }) {
                    Text("最低建议分数：\(method == .personalCentroid ? option.personalCentroidMinScore : option.personalAdamWMinScore, format: .number.precision(.fractionLength(2)))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("来源") {
                ForEach(setup?.sources ?? []) { source in
                    Toggle(source.displayName, isOn: Binding(get: { sourceIDs.contains(source.id) }, set: { selected in
                        if selected { sourceIDs.insert(source.id) } else { sourceIDs.remove(source.id) }
                        pendingRequest = nil
                    }))
                    .disabled(sending)
                }
            }
            Section {
                Button(sending ? "正在提交…" : pendingRequest == nil ? "生成待审核建议" : "重试同一建议请求") { submit() }
                    .disabled(!canSubmit)
                if let message { Text(message).font(.caption) }
                if pendingRequest != nil && !sending {
                    Text("Host 可能已接受请求。保持选择不变重试会复用原请求；改变选择前请先检查活动。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("此媒体类型的建议活动") {
                if snapshot?.activities.isEmpty == true { Text("暂无活动").foregroundStyle(.secondary) }
                ForEach(snapshot?.activities ?? []) { activity in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(setup?.tags.first(where: { $0.id == activity.tagID })?.displayName ?? "标签已不可用")
                            .font(.headline)
                        Text(activity.method == .personalCentroid ? "个人质心模型" : "个人 AdamW 模型").font(.caption)
                        Text("\(phaseTitle(activity.phase)) · \(activity.completedUnitCount)/\(activity.totalUnitCount)")
                        Text("达到阈值 \(activity.aboveThresholdCount) · 入队 \(activity.insertedCount) · 跳过 \(activity.skippedCount)")
                            .font(.caption)
                        if let error = activity.errorCode { Text(error).font(.caption).foregroundStyle(.red) }
                        if activity.availableActions.contains(.cancel) {
                            Button("取消此建议任务", role: .destructive) { cancel(activity) }
                                .disabled(sending || !model.canSendCommands)
                        }
                        Button("审核此标签") {
                            model.prepareReviewQueue(mediaKind: activity.mediaKind, tagID: activity.tagID)
                            showsReview = true
                        }
                    }
                }
            }
            if let loadError {
                Section {
                    Text(loadError).foregroundStyle(.red)
                    Button("重新加载") { reloadID += 1 }.disabled(sending)
                }
            }
            Section {
                Text("离开页面仅停止刷新，Mac 上任务继续。取消不会撤回已进入审核的建议。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.bordered)
        .navigationTitle("按标签建议")
        .navigationDestination(isPresented: $showsReview) { RemoteReviewQueueView(model: model).navigationTitle("审核") }
        .onChange(of: mediaKind) { _, _ in tagID = nil; sourceIDs = []; pendingRequest = nil; message = nil }
        .onChange(of: method) { _, _ in pendingRequest = nil; message = nil }
        .task(id: "\(mediaKind.rawValue)-\(reloadID)") {
            let scope = mediaKind
            setup = nil; snapshot = nil; loadError = nil
            do {
                let loaded = try await model.trainingSetup(mediaKind: scope)
                try Task.checkCancellation()
                setup = loaded
                while !Task.isCancelled {
                    let current = try await model.tagLibrarySuggestions(mediaKind: scope)
                    try Task.checkCancellation()
                    snapshot = current
                    try await Task.sleep(for: .seconds(2))
                }
            } catch is CancellationError { }
            catch { if !Task.isCancelled { loadError = error.localizedDescription } }
        }
        .onDisappear { commandTask?.cancel(); commandTask = nil; sending = false }
    }

    private func submit() {
        guard let tagID else { return }
        let request = pendingRequest ?? RemoteTagLibrarySuggestionRequest(operationID: UUID(), mediaKind: mediaKind,
            method: method, tagID: tagID, sourceIDs: sourceIDs.sorted { $0.uuidString < $1.uuidString })
        pendingRequest = request
        sending = true
        commandTask = Task {
            defer { if !Task.isCancelled { sending = false } }
            do {
                let receipt = try await model.submitTagLibrarySuggestions(request)
                try Task.checkCancellation()
                message = receipt.replayed ? "已复用 Host 接受的请求" : "Host 已接受建议请求"
                pendingRequest = nil
                reloadID += 1
            } catch is CancellationError { }
            catch { if !Task.isCancelled { message = error.localizedDescription } }
        }
    }

    private func cancel(_ activity: RemoteTagLibrarySuggestionActivity) {
        sending = true
        commandTask = Task {
            defer { if !Task.isCancelled { sending = false } }
            do {
                try await model.cancelTagLibrarySuggestions(activity: activity)
                try Task.checkCancellation()
                message = "已提交取消请求"
                reloadID += 1
            } catch is CancellationError { }
            catch { if !Task.isCancelled { message = error.localizedDescription } }
        }
    }

    private func phaseTitle(_ phase: RemoteTagLibrarySuggestionPhase) -> String {
        switch phase {
        case .preparingCandidates: "准备候选"
        case .scoring: "计算建议分数"
        case .publishing: "写入审核队列"
        case .completed: "已完成"
        case .failed: "失败"
        case .cancelled: "已取消"
        }
    }
}

private struct RemoteTrainingView: View {
    @ObservedObject var model: RemoteCompanionModel
    @State private var mediaKind: RemoteAssetMediaKind = .image
    @State private var method: RemoteTrainingRunMethod = .personalCentroid
    @State private var setup: RemoteTrainingSetupSnapshot?
    @State private var tagIDs: Set<UUID> = []
    @State private var sourceIDs: Set<UUID> = []
    @State private var activities: [RemoteTrainingActivity] = []
    @State private var message: String?
    @State private var loadError: String?
    @State private var reloadID = 0
    @State private var pendingRequest: RemoteTrainingLaunchRequest?
    @State private var sending = false
    @State private var commandTask: Task<Void, Never>?

    private var eligibleTags: [RemoteTrainingTagOption] {
        guard setup?.mediaKind == mediaKind else { return [] }
        return (setup?.tags ?? []).filter { method == .featureKnn ? $0.featureMode != nil : $0.personalEligible }
    }

    private var canLaunch: Bool {
        model.canSendCommands && !sending && setup?.mediaKind == mediaKind
            && setup?.methods.contains(where: { $0.method == method && $0.isAvailable }) == true
            && !tagIDs.isEmpty && tagIDs.isSubset(of: Set(eligibleTags.map(\.id)))
            && (method != .featureKnn || (tagIDs.count == 1 && !sourceIDs.isEmpty))
    }

    var body: some View {
        Form {
            Section("训练范围") {
                Picker("媒体", selection: $mediaKind) {
                    Text("照片").tag(RemoteAssetMediaKind.image)
                    Text("视频").tag(RemoteAssetMediaKind.video)
                }
                .disabled(sending)
                Picker("方法", selection: $method) {
                    ForEach(RemoteTrainingRunMethod.allCases, id: \.rawValue) { item in
                        Text(methodTitle(item)).tag(item)
                    }
                }
                .disabled(sending)
                if setup?.methods.contains(where: { $0.method == method && $0.isAvailable }) != true {
                    Text("Host 尚未提供此方法，或正在加载能力。")
                        .foregroundStyle(.secondary)
                }
                Text(method == .featureKnn
                    ? "选择一个标签和来源，为该范围生成或更新特征建议。"
                    : "使用 Mac 上此媒体类型的已审核正负样本训练所选标签；照片与视频分别训练。")
                    .font(.caption)
            }
            Section("符合样本条件的标签") {
                if eligibleTags.isEmpty {
                    Text("暂无符合条件的标签。请先在审核中补充接受／拒绝样本。")
                        .foregroundStyle(.secondary)
                }
                ForEach(eligibleTags) { tag in
                    Toggle(isOn: Binding(get: { tagIDs.contains(tag.id) }, set: { selected in
                        if selected {
                            if method == .featureKnn { tagIDs = [tag.id] } else { tagIDs.insert(tag.id) }
                        } else { tagIDs.remove(tag.id) }
                        pendingRequest = nil
                    })) {
                        VStack(alignment: .leading) {
                            Text(tag.displayName)
                            Text("接受 \(tag.acceptedSampleCount) · 拒绝 \(tag.rejectedSampleCount)")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .disabled(sending)
                }
            }
            if method == .featureKnn {
                Section("生成建议的来源") {
                    ForEach(setup?.sources ?? []) { source in
                        Toggle(source.displayName, isOn: Binding(get: { sourceIDs.contains(source.id) }, set: { selected in
                            if selected { sourceIDs.insert(source.id) } else { sourceIDs.remove(source.id) }
                            pendingRequest = nil
                        }))
                        .disabled(sending)
                    }
                }
            }
            Section {
                Button(sending ? "正在提交…" : pendingRequest == nil ? "启动训练" : "重试同一训练请求") {
                    submit()
                }
                .disabled(!canLaunch)
                if let message { Text(message).font(.caption).textSelection(.enabled) }
                if pendingRequest != nil && !sending {
                    Text("网络失败时，Host 可能已接受任务。保持选择不变重试会复用同一请求；修改选择前请检查下面的活动。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("此媒体类型的训练活动") {
                if activities.isEmpty { Text("暂无个人模型训练活动").foregroundStyle(.secondary) }
                ForEach(activities) { activity in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(methodTitle(activity.method)).font(.headline)
                        Text("\(phaseTitle(activity.phase)) · \(activity.completedUnitCount)/\(activity.totalUnitCount)")
                        ForEach(activity.tagActivities) { tag in
                            Text("\(tag.displayName) · \(tagPhaseTitle(tag.phase))").font(.caption)
                        }
                        if let code = activity.errorCode { Text(code).font(.caption).foregroundStyle(.red) }
                        if activity.availableActions.contains(.cancel) {
                            Button("取消此训练", role: .destructive) { cancel(activity) }
                                .disabled(sending || !model.canSendCommands)
                        }
                    }
                }
                NavigationLink("查看特征建议及其他后台任务") { RemoteJobsView(model: model).navigationTitle("任务") }
            }
            if let loadError {
                Section {
                    Text(loadError).foregroundStyle(.red)
                    Button("重新加载") { reloadID += 1 }.disabled(sending)
                }
            }
            Section {
                Text("离开页面只停止刷新，Mac 上已提交的任务继续运行；取消需点击对应活动按钮。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.bordered)
        .navigationTitle("训练")
        .onChange(of: mediaKind) { _, _ in
            tagIDs = []; sourceIDs = []; pendingRequest = nil; message = nil
        }
        .onChange(of: method) { _, _ in tagIDs = []; pendingRequest = nil; message = nil }
        .task(id: "\(mediaKind.rawValue)-\(reloadID)") {
            let scope = mediaKind
            setup = nil; activities = []; loadError = nil
            do {
                let loaded = try await model.trainingSetup(mediaKind: scope)
                try Task.checkCancellation()
                setup = loaded
                while !Task.isCancelled {
                    let current = try await model.trainingActivities(mediaKind: scope)
                    try Task.checkCancellation()
                    activities = current
                    try await Task.sleep(for: .seconds(2))
                }
            } catch is CancellationError { }
            catch { if !Task.isCancelled { loadError = error.localizedDescription } }
        }
        .onDisappear { commandTask?.cancel(); commandTask = nil; sending = false }
    }

    private func submit() {
        let request = pendingRequest ?? RemoteTrainingLaunchRequest(operationID: UUID(), mediaKind: mediaKind,
            method: method, tagIDs: tagIDs.sorted { $0.uuidString < $1.uuidString },
            sourceIDs: method == .featureKnn ? sourceIDs.sorted { $0.uuidString < $1.uuidString } : [])
        pendingRequest = request
        sending = true
        commandTask = Task {
            defer { if !Task.isCancelled { sending = false } }
            do {
                let receipt = try await model.launchTraining(request)
                try Task.checkCancellation()
                message = "Host 已接受 \(receipt.scheduledTagCount) 个标签" + (receipt.replayed ? "（重复请求已复用）" : "")
                if let jobID = receipt.jobID { message = "特征建议任务已提交，可在任务页查看：\(jobID.uuidString)" }
                pendingRequest = nil
                reloadID += 1
            } catch is CancellationError { }
            catch { if !Task.isCancelled { message = error.localizedDescription } }
        }
    }

    private func cancel(_ activity: RemoteTrainingActivity) {
        sending = true
        commandTask = Task {
            defer { if !Task.isCancelled { sending = false } }
            do {
                try await model.cancelTraining(operationID: activity.operationID, mediaKind: activity.mediaKind)
                try Task.checkCancellation()
                message = "已提交取消请求"
                reloadID += 1
            } catch is CancellationError { }
            catch { if !Task.isCancelled { message = error.localizedDescription } }
        }
    }

    private func methodTitle(_ method: RemoteTrainingRunMethod) -> String {
        switch method {
        case .featureKnn: "特征近邻"
        case .personalCentroid: "个人质心模型"
        case .personalAdamW: "个人 AdamW 模型"
        }
    }

    private func tagPhaseTitle(_ phase: RemoteTrainingTagActivityPhase) -> String {
        switch phase {
        case .pending: "等待中"
        case .preparingSamples: "准备样本"
        case .preparingEmbeddings: "准备特征"
        case .trainingAndPublishing: "训练并发布"
        case .succeeded: "已完成"
        case .skipped: "已跳过"
        case .failed: "失败"
        case .cancelled: "已取消"
        }
    }

    private func phaseTitle(_ phase: RemoteTrainingActivityPhase) -> String {
        switch phase {
        case .preparingSamples: "准备样本"
        case .preparingEmbeddings: "准备特征"
        case .trainingAndPublishing: "训练并发布"
        case .completed: "已完成"
        case .failed: "失败"
        case .cancelled: "已取消"
        }
    }
}

private struct RemoteHostDashboardView: View {
    @ObservedObject var model: RemoteCompanionModel
    let openSource: (UUID) -> Void
    let requestForgetPairing: () -> Void
    @State private var showsCapabilities = false

    var body: some View {
        List {
            Section("Mac Host") {
                if let capabilities = model.capabilities {
                    LabeledContent("版本", value: capabilities.hostAppVersion)
                    LabeledContent("协议", value: "R\(capabilities.protocolVersion)")
                }
                LabeledContent("连接") {
                    Label(transportTitle, systemImage: transportSystemImage)
                        .foregroundStyle(.secondary)
                }
                LabeledContent("入口") {
                    Text(endpointTitle)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                        .textSelection(.enabled)
                }
                if let refreshedAt = model.lastHostStatusRefreshAt {
                    LabeledContent(
                        "Host 状态更新",
                        value: refreshedAt.formatted(date: .omitted, time: .standard)
                    )
                }
                Button {
                    Task { await model.reloadHostStatus() }
                } label: {
                    if model.isRefreshingHostStatus {
                        HStack {
                            ProgressView()
                            Text("正在刷新 Host 状态…")
                        }
                    } else {
                        Label("刷新 Host 状态", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(model.isRefreshingHostStatus)
            }

            if model.capabilities?.capabilities.contains(.trainingActivities) == true {
                Section("模型与建议") {
                    NavigationLink("训练照片／视频模型") {
                        RemoteTrainingView(model: model)
                    }
                    NavigationLink("按标签生成照片／视频建议") {
                        RemoteTagSuggestionsView(model: model)
                    }
                }
            }

            Section("内容来源") {
                if model.sources.isEmpty {
                    ContentUnavailableView(
                        "没有可用来源",
                        systemImage: "externaldrive.badge.questionmark",
                        description: Text("请在 Mac ImageAll 中连接文件夹或授权 Photos。")
                    )
                    .listRowBackground(Color.clear)
                } else {
                    ForEach(model.sources) { source in
                        Button {
                            openSource(source.id)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: sourceSystemImage(source.kind))
                                    .font(.title3)
                                    .frame(width: 28)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(source.displayName)
                                        .foregroundStyle(.primary)
                                    Text(sourceKindTitle(source.kind))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(sourceStateTitle(source.state))
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(sourceStateColor(source.state))
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .accessibilityHint("在图库中只显示这个来源")
                    }
                }
            }

            Section {
                DisclosureGroup(
                    "远程能力（\(model.capabilities?.capabilities.count ?? 0)）",
                    isExpanded: $showsCapabilities
                ) {
                    ForEach(
                        (model.capabilities?.capabilities ?? [])
                            .sorted { $0.rawValue < $1.rawValue },
                        id: \.rawValue
                    ) { capability in
                        Label(remoteCapabilityTitle(capability), systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                }
            } footer: {
                Text("这里仅展示当前 Host 已声明的窄远程能力；来源连接、Photos 授权和存储维护仍在 Mac 完成。")
            }

            Section("会话") {
                Button("暂时断开", systemImage: "pause.circle") {
                    model.disconnect()
                }
                Button("清除此 iPhone 的配对", systemImage: "trash", role: .destructive) {
                    requestForgetPairing()
                }
            }
        }
        .buttonStyle(.bordered)
        .refreshable { await model.reloadHostStatus() }
        .task { await model.reloadHostStatus() }
        .safeAreaInset(edge: .bottom) {
            RemoteStatusBanner(message: model.statusMessage)
        }
    }

    private var endpointTitle: String {
        model.publicBaseURL ?? "\(model.host):\(model.port)"
    }

    private var transportTitle: String {
        if model.publicBaseURL != nil { return "公网 HTTPS" }
        return model.capabilities?.usesTLS == true ? "局域网 TLS" : "局域网"
    }

    private var transportSystemImage: String {
        model.publicBaseURL != nil ? "lock.shield" : "wifi"
    }
}

private struct RemoteFrozenSampleSelection: Identifiable {
    let id = UUID()
    let assets: [RemoteAssetSummary]
}

private struct RemoteSelectedSuggestionsView: View {
    @ObservedObject var model: RemoteCompanionModel
    let selection: RemoteFrozenSampleSelection
    @Environment(\.dismiss) private var dismiss
    @State private var mediaKind: RemoteAssetMediaKind = .video
    @State private var snapshot: RemoteSampleSuggestionSnapshot?
    @State private var operationID: UUID?
    @State private var activity: RemoteSampleSuggestionActivity?
    @State private var running = false
    @State private var cancelling = false
    @State private var message: String?
    @State private var reloadID = 0
    @State private var commandTask: Task<Void, Never>?
    @State private var cancelTask: Task<Void, Never>?

    init(model: RemoteCompanionModel, selection: RemoteFrozenSampleSelection) {
        self.model = model
        self.selection = selection
        _mediaKind = State(initialValue: selection.assets.contains { $0.resolvedMediaKind == .video } ? .video : .image)
    }

    private var assetIDs: [UUID] {
        selection.assets.filter { $0.resolvedMediaKind == mediaKind }.map(\.id)
    }
    private var terminal: Bool {
        activity.map { $0.phase != .running } ?? false
    }
    private var canSubmit: Bool {
        model.canSendCommands && !running && !terminal && snapshot?.mediaKind == mediaKind
            && snapshot?.isAvailable == true && !assetIDs.isEmpty
            && assetIDs.count <= (snapshot?.maximumSampleCount ?? 0)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("固定的选择范围") {
                    Text("已固定 \(selection.assets.count) 项。混合选择按媒体类型分别提交。")
                    Picker("本次分析", selection: $mediaKind) {
                        Text("照片（\(selection.assets.filter { $0.resolvedMediaKind == .image }.count)）")
                            .tag(RemoteAssetMediaKind.image)
                        Text("视频（\(selection.assets.filter { $0.resolvedMediaKind == .video }.count)）")
                            .tag(RemoteAssetMediaKind.video)
                    }
                    .disabled(running || cancelling)
                    let unknown = selection.assets.filter { $0.resolvedMediaKind == nil }.count
                    if unknown > 0 { Text("\(unknown) 项媒体类型无法识别，不会提交；请更新 Host 或重新载入详情。").foregroundStyle(.orange) }
                    if let snapshot {
                        Text("本次 \(assetIDs.count) 项 · Host 单次上限 \(snapshot.maximumSampleCount) 项")
                        if !snapshot.isAvailable { Text("Host 尚未提供个人样本建议。").foregroundStyle(.secondary) }
                        if assetIDs.count > snapshot.maximumSampleCount {
                            Text("选择超过上限，请返回减少选择；不会自动截断或拆分任务。").foregroundStyle(.orange)
                        }
                    }
                    Text("使用该媒体类型的已发布个人模型，结果进入审核；不会自动训练、确认标签或获取云端原件。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    Button(running ? "正在分析…" : operationID == nil ? "分析本次所选项目" : "重试同一请求") { submit() }
                        .disabled(!canSubmit || cancelling)
                    if let activity {
                        Text(phaseTitle(activity.phase))
                        Text("已处理 \(activity.completedUnitCount)/\(activity.totalUnitCount) · 建议 \(activity.suggestedCount) · 跳过 \(activity.skippedCount)")
                            .font(.caption)
                        if let code = activity.errorCode {
                            Text(code == "modelUnavailable" || code == "personalUnavailable"
                                ? "缺少可用的个人模型，请到 Host 页训练对应媒体的模型。" : "任务失败：\(code)")
                                .foregroundStyle(.red)
                        }
                        if activity.availableActions.contains(.cancel), let operationID {
                            Button(cancelling ? "正在取消…" : "取消 Host 任务", role: .destructive) {
                                cancel(operationID)
                            }
                            .disabled(cancelling || !model.canSendCommands)
                        }
                    }
                    if let message { Text(message).font(.caption) }
                    if !running {
                        Button("刷新能力") { reloadID += 1 }.disabled(cancelling)
                    }
                }
                Section {
                    Text("关闭仅停止等待，Host 上已提交的任务继续。网络失败时保持范围不变重试，可复用同一请求；更改范围前请检查 Host 任务。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.bordered)
            .navigationTitle("所选项目建议")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("关闭") { dismiss() } } }
        }
        .onChange(of: mediaKind) { _, _ in operationID = nil; activity = nil; message = nil }
        .task(id: "\(mediaKind.rawValue)-\(reloadID)") {
            snapshot = nil
            do {
                let loaded = try await model.sampleSuggestionSetup(mediaKind: mediaKind)
                try Task.checkCancellation()
                snapshot = loaded
            } catch is CancellationError { }
            catch { if !Task.isCancelled { message = error.localizedDescription } }
        }
        .onDisappear { commandTask?.cancel(); cancelTask?.cancel(); commandTask = nil; cancelTask = nil; running = false }
    }

    private func submit() {
        let operation = operationID ?? UUID(), ids = assetIDs, scope = mediaKind
        operationID = operation
        running = true
        message = nil
        commandTask = Task {
            defer { if !Task.isCancelled { running = false } }
            do {
                let result = try await model.generatePersonalSampleSuggestions(assetIDs: ids,
                    mediaKind: scope, operationID: operation, progress: { value in
                        if !Task.isCancelled { activity = value }
                    })
                try Task.checkCancellation()
                activity = result
                if result.phase == .completed { message = "已完成，请在审核页选择对应媒体查看建议。" }
            } catch is CancellationError { }
            catch { if !Task.isCancelled { message = error.localizedDescription } }
        }
    }

    private func cancel(_ operation: UUID) {
        cancelling = true
        let scope = mediaKind
        cancelTask = Task {
            defer { cancelling = false }
            do {
                try await model.cancelPersonalSampleSuggestions(operationID: operation)
                let current = try await model.sampleSuggestionSetup(mediaKind: scope)
                try Task.checkCancellation()
                if operationID == operation { activity = current.activities.first { $0.operationID == operation } }
            } catch is CancellationError { }
            catch { if !Task.isCancelled { message = error.localizedDescription } }
        }
    }

    private func phaseTitle(_ phase: RemoteSampleSuggestionPhase) -> String {
        switch phase {
        case .running: "正在分析"
        case .completed: "已完成"
        case .failed: "失败"
        case .cancelled: "已取消"
        }
    }
}

/// Filter names can be wider than the screen, particularly at accessibility sizes.
private struct RemoteFilterBar<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8, content: content)
                .buttonStyle(.bordered)
                .font(.subheadline)
                .padding(.horizontal)
                .padding(.vertical, 6)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(.bar)
    }
}

private struct RemoteLibraryView: View {
    @ObservedObject var model: RemoteCompanionModel
    @AppStorage("imageall.mobile.library.gridDensity")
    private var gridDensityRawValue = RemoteLibraryGridDensity.standard.rawValue
    @State private var previewTarget: RemotePreviewTarget?
    @State private var isFilterPresented = false
    @State private var isBatchTagWorkbenchPresented = false
    @State private var sampleSelection: RemoteFrozenSampleSelection?

    var body: some View {
        VStack(spacing: 0) {
            libraryToolbar

            if model.assets.isEmpty, model.isBusy {
                Spacer()
                ProgressView("正在载入图库…")
                Spacer()
            } else if model.assets.isEmpty {
                ContentUnavailableView(
                    "没有可浏览的项目",
                    systemImage: "photo.on.rectangle",
                    description: Text("选择其他来源，或在 Mac Host 中添加照片。")
                )
            } else {
                ScrollView {
                    LazyVGrid(
                        columns: [
                            GridItem(
                                .adaptive(
                                    minimum: gridDensity.minimumCellWidth,
                                    maximum: gridDensity.maximumCellWidth
                                ),
                                spacing: 8
                            ),
                        ],
                        spacing: 12
                    ) {
                        ForEach(model.assets) { asset in
                            libraryCell(asset)
                                .onAppear {
                                    Task {
                                        await model.loadThumbnailIfNeeded(for: asset)
                                        await model.loadMoreIfNeeded(current: asset)
                                    }
                                }
                        }
                    }
                    .padding(8)
                }
                .simultaneousGesture(
                    MagnificationGesture()
                        .onEnded { scale in
                            if scale > 1.16, let lessDense = gridDensity.lessDense {
                                setGridDensity(lessDense)
                            } else if scale < 0.84, let denser = gridDensity.denser {
                                setGridDensity(denser)
                            }
                        }
                )
                .refreshable { await model.reloadAssets(reset: true) }
            }

            RemoteStatusBanner(
                message: model.statusMessage,
                undo: model.latestUndoID == nil
                    ? nil
                    : { Task { await model.undoLatestTagDecision() } }
            )
            if model.isLibrarySelectionMode {
                librarySelectionBar
            }
        }
        .searchable(text: $model.librarySearchText, prompt: "搜索文件名")
        .task(id: model.librarySearchText) {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await model.reloadAssets(reset: true)
        }
        .sheet(item: $previewTarget) { target in
            RemoteAssetPreviewView(target: target, model: model)
        }
        .sheet(isPresented: $isFilterPresented) {
            RemoteLibraryFilterSheet(model: model)
        }
        .sheet(isPresented: $isBatchTagWorkbenchPresented) {
            RemoteBatchTagWorkbench(model: model)
        }
        .sheet(item: $sampleSelection) { selection in
            RemoteSelectedSuggestionsView(model: model, selection: selection)
        }
    }

    private var libraryToolbar: some View {
        RemoteFilterBar {
            Menu {
                Button("全部来源") {
                    model.librarySourceID = nil
                    Task { await model.reloadAssets(reset: true) }
                }
                ForEach(model.sources) { source in
                    Button(source.displayName) {
                        model.librarySourceID = source.id
                        Task { await model.reloadAssets(reset: true) }
                    }
                }
            } label: {
                Label(librarySourceTitle, systemImage: "externaldrive")
                    .lineLimit(1)
            }

            Menu {
                Button("文件名") { setLibrarySort(.fileNameAscending) }
                Button("最新优先") { setLibrarySort(.newest) }
                Button("最早优先") { setLibrarySort(.oldest) }
                if model.supportsVideoQueries {
                    Button("时长最短") { setLibrarySort(.durationShortest) }
                    Button("时长最长") { setLibrarySort(.durationLongest) }
                    Button("文件最小") { setLibrarySort(.fileSizeSmallest) }
                    Button("文件最大") { setLibrarySort(.fileSizeLargest) }
                }
            } label: {
                Label(librarySortTitle(model.librarySort), systemImage: "arrow.up.arrow.down")
                    .lineLimit(1)
            }

            Button {
                isFilterPresented = true
            } label: {
                Label(
                    model.activeLibraryFilterCount == 0
                        ? "筛选"
                        : "筛选 \(model.activeLibraryFilterCount)",
                    systemImage: model.activeLibraryFilterCount == 0
                        ? "line.3.horizontal.decrease.circle"
                        : "line.3.horizontal.decrease.circle.fill"
                )
            }

            Menu {
                ForEach(RemoteLibraryGridDensity.allCases) { density in
                    Button {
                        setGridDensity(density)
                    } label: {
                        Label(
                            density.title,
                            systemImage: density == gridDensity
                                ? "checkmark"
                                : density.systemImage
                        )
                    }
                }
            } label: {
                Image(systemName: gridDensity.systemImage)
            }
            .accessibilityLabel("图库密度：\(gridDensity.title)")

            Button(model.isLibrarySelectionMode ? "完成" : "选择") {
                if model.isLibrarySelectionMode {
                    model.finishLibrarySelection()
                } else {
                    model.beginLibrarySelection()
                }
            }
        }
    }

    private var librarySelectionBar: some View {
        VStack(spacing: 8) {
            HStack {
                Text("已选 \(model.selectedAssetIDs.count) 项")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button("全选已载入") { model.selectAllLoadedAssets() }
                Button("反选") { model.invertLoadedAssetSelection() }
                    .accessibilityIdentifier("library-invert-selection")
                Button("清除") { model.clearLibrarySelection() }
                    .disabled(model.selectedAssetIDs.isEmpty)
            }

            HStack(spacing: 10) {
                Menu {
                    ForEach(model.tags) { tag in
                        Button {
                            model.libraryActionTagID = tag.id
                        } label: {
                            let aggregate = model.tagSelectionAggregates[tag.id]
                            let counts = aggregate.map {
                                "接受 \($0.acceptedCount) · 拒绝 \($0.rejectedCount) · 未定 \($0.unknownCount)"
                            }
                            Label(
                                counts.map { "\(tag.displayName)（\($0)）" } ?? tag.displayName,
                                systemImage: model.libraryActionTagID == tag.id ? "checkmark" : "tag"
                            )
                        }
                    }
                } label: {
                    Label(libraryActionTagTitle, systemImage: "tag")
                        .lineLimit(1)
                }
                .buttonStyle(.bordered)
                .disabled(model.tags.isEmpty)

                Button {
                    isBatchTagWorkbenchPresented = true
                } label: {
                    Label("全部标签", systemImage: "square.grid.2x2")
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.selectedAssetIDs.isEmpty)
                .accessibilityIdentifier("library-batch-tag-workbench-button")
            }

            Button("为所选项目生成个人建议", systemImage: "sparkles") {
                let selected = model.assets.filter { model.selectedAssetIDs.contains($0.id) }
                guard selected.count == model.selectedAssetIDs.count else {
                    model.statusMessage = "部分选择已不在当前列表，请重新选择后再试"
                    return
                }
                sampleSelection = RemoteFrozenSampleSelection(assets: selected)
            }
            .disabled(!model.canSendCommands || model.selectedAssetIDs.isEmpty)

            RemoteDecisionBar(
                isDisabled: !model.canSendCommands
                    || model.selectedAssetIDs.isEmpty
                    || model.libraryActionTagID == nil,
                accept: { Task { await model.applyTagDecision(.accept) } },
                reject: { Task { await model.applyTagDecision(.reject) } },
                clear: { Task { await model.applyTagDecision(.clear) } }
            )
            .padding(.horizontal, -16)
            .padding(.vertical, -10)
        }
        .buttonStyle(.bordered)
        .padding(.horizontal)
        .padding(.top, 8)
        .background(.bar)
    }

    private func libraryCell(_ asset: RemoteAssetSummary) -> some View {
        let selected = model.selectedAssetIDs.contains(asset.id)
        return VStack(alignment: .leading, spacing: 5) {
            ZStack(alignment: .topTrailing) {
                Button {
                    if model.isLibrarySelectionMode {
                        model.toggleSelection(asset.id)
                    } else {
                        previewTarget = RemotePreviewTarget(
                            assetID: asset.id,
                            title: asset.fileName,
                            context: .library
                        )
                    }
                } label: {
                    RemoteThumbnailView(
                        data: model.thumbnailDataByAssetID[asset.id],
                        placeholder: asset.fileName ?? String(asset.id.uuidString.prefix(8)),
                        isSelected: selected
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(model.isLibrarySelectionMode ? (selected ? "取消选择" : "选择") : "预览") \(asset.fileName ?? String(asset.id.uuidString.prefix(8)))")
                .highPriorityGesture(
                    LongPressGesture(minimumDuration: 0.45)
                        .onEnded { _ in
                            guard !model.isLibrarySelectionMode else { return }
                            model.beginLibrarySelection()
                            if !model.selectedAssetIDs.contains(asset.id) {
                                model.toggleSelection(asset.id)
                            }
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        }
                )
                .accessibilityAction(named: "选择此项目") {
                    model.beginLibrarySelection()
                    if !model.selectedAssetIDs.contains(asset.id) {
                        model.toggleSelection(asset.id)
                    }
                }

                if model.isLibrarySelectionMode {
                    Button {
                        model.toggleSelection(asset.id)
                    } label: {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(
                                .white,
                                selected ? Color.accentColor : .black.opacity(0.45)
                            )
                            .shadow(radius: 2)
                            .padding(6)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(selected ? "取消选择" : "选择")
                }
            }

            Text(asset.fileName ?? "未命名")
                .font(.caption)
                .lineLimit(1)
        }
    }

    private var librarySourceTitle: String {
        guard let id = model.librarySourceID else { return "全部来源" }
        return model.sources.first(where: { $0.id == id })?.displayName ?? "来源"
    }

    private var libraryActionTagTitle: String {
        guard let id = model.libraryActionTagID else { return "选择标签" }
        return model.tags.first(where: { $0.id == id })?.displayName ?? "标签"
    }

    private var gridDensity: RemoteLibraryGridDensity {
        RemoteLibraryGridDensity(rawValue: gridDensityRawValue) ?? .standard
    }

    private func setGridDensity(_ density: RemoteLibraryGridDensity) {
        guard density != gridDensity else { return }
        gridDensityRawValue = density.rawValue
        UISelectionFeedbackGenerator().selectionChanged()
    }

    private func setLibrarySort(_ sort: RemoteAssetSort) {
        if sort.isDurationSort { model.libraryMediaKinds = [.video] }
        model.librarySort = sort
        Task { await model.reloadAssets(reset: true) }
    }
}

private struct RemoteBatchTagWorkbench: View {
    @ObservedObject var model: RemoteCompanionModel
    @Environment(\.dismiss) private var dismiss
    @State private var isCreateTagPresented = false
    @State private var newTagName = ""

    var body: some View {
        NavigationStack {
            Group {
                if model.selectedAssetIDs.isEmpty {
                    ContentUnavailableView {
                        Label("没有选中项目", systemImage: "checkmark.circle")
                    } description: {
                        Text("返回图库后选择要连续整理的项目。")
                    } actions: {
                        Button("返回图库") { dismiss() }
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    List {
                        selectionSection

                        if model.tags.isEmpty {
                            ContentUnavailableView(
                                "还没有标签",
                                systemImage: "tag.slash",
                                description: Text("可在这里创建标签并由 Mac Host 应用到当前选择。")
                            )
                            .listRowBackground(Color.clear)
                        } else {
                            tagSections
                        }
                    }
                }
            }
            .navigationTitle("批量标签")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) {
                RemoteStatusBanner(message: model.statusMessage)
            }
            .interactiveDismissDisabled(model.isBusy)
            .accessibilityIdentifier("batch-tag-workbench")
        }
        .alert("创建并应用标签", isPresented: $isCreateTagPresented) {
            TextField("标签名称", text: $newTagName)
            Button("取消", role: .cancel) { newTagName = "" }
            Button("创建") {
                let name = newTagName
                newTagName = ""
                Task { await model.createTagAndApply(name: name) }
            }
            .disabled(newTagName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: {
            Text("Mac Host 将原子创建标签，并接受到当前 \(model.selectedAssetIDs.count) 个项目。")
        }
    }

    private var selectionSection: some View {
        Section {
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 10) {
                    ForEach(selectedAssets) { asset in
                        Button {
                            model.toggleSelection(asset.id)
                            UISelectionFeedbackGenerator().selectionChanged()
                        } label: {
                            RemoteThumbnailView(
                                data: model.thumbnailDataByAssetID[asset.id],
                                placeholder: asset.fileName ?? String(asset.id.uuidString.prefix(8)),
                                isSelected: true
                            )
                            .frame(width: 72, height: 62)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .overlay(alignment: .topTrailing) {
                                Image(systemName: "minus.circle.fill")
                                    .symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, Color.red)
                                    .padding(4)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("移除 \(asset.fileName ?? "未命名项目")")
                    }
                }
            }
            .frame(height: 64)

            HStack {
                Button("全选已载入") { model.selectAllLoadedAssets() }
                Spacer()
                Button("反选") { model.invertLoadedAssetSelection() }
                Spacer()
                Button("清除", role: .destructive) { model.clearLibrarySelection() }
            }
            .font(.subheadline.weight(.medium))
            .buttonStyle(.bordered)

            if !model.canSendCommands {
                Label("当前不是实时连接，可查看旧聚合，但标签写入已锁定。", systemImage: "lock.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }

            HStack {
                Button {
                    isCreateTagPresented = true
                } label: {
                    Label("创建并应用标签", systemImage: "tag.badge.plus")
                }
                .disabled(!model.canSendCommands || model.isBusy)
                .accessibilityIdentifier("batch-tag-create")

                Spacer()

                Button {
                    guard model.latestUndoID != nil else { return }
                    Task {
                        let succeeded = await model.undoLatestTagDecision()
                        UINotificationFeedbackGenerator().notificationOccurred(
                            succeeded ? .success : .error
                        )
                    }
                } label: {
                    Label("撤销最近操作", systemImage: "arrow.uturn.backward")
                }
                .opacity(model.latestUndoID == nil ? 0 : 1)
                .accessibilityHidden(model.latestUndoID == nil)
                .disabled(
                    model.latestUndoID == nil
                        || !model.canSendCommands
                        || model.isBusy
                )
                .accessibilityIdentifier("batch-tag-undo")
            }
            .buttonStyle(.bordered)
        } header: {
            Text("已选 \(model.selectedAssetIDs.count) 项")
        } footer: {
            Text("轻点缩略图可移出选择；成功决定会保留其余选择，便于继续处理其他标签。")
        }
    }

    @ViewBuilder
    private var tagSections: some View {
        ForEach(model.tagGroups) { group in
            let tags = model.tags.filter { $0.groupID == group.id }
            if !tags.isEmpty {
                Section(group.displayName) {
                    ForEach(tags) { tag in
                        RemoteBatchTagRow(tag: tag, model: model)
                    }
                }
            }
        }

        let ungrouped = model.tags.filter { tag in
            !model.tagGroups.contains(where: { $0.id == tag.groupID })
        }
        if !ungrouped.isEmpty {
            Section("其他") {
                ForEach(ungrouped) { tag in
                    RemoteBatchTagRow(tag: tag, model: model)
                }
            }
        }
    }

    private var selectedAssets: [RemoteAssetSummary] {
        model.assets.filter { model.selectedAssetIDs.contains($0.id) }
    }
}

private struct RemoteBatchTagRow: View {
    let tag: RemoteTagSummary
    @ObservedObject var model: RemoteCompanionModel

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label(tag.displayName, systemImage: aggregateIcon)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(aggregateColor)
                Spacer()
                Text(aggregateHeadline)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }

            if let aggregate {
                HStack(spacing: 12) {
                    Label("接受 \(aggregate.acceptedCount)", systemImage: "checkmark.circle")
                        .foregroundStyle(.green)
                    Label("拒绝 \(aggregate.rejectedCount)", systemImage: "xmark.circle")
                        .foregroundStyle(.red)
                    Label("未定 \(aggregate.unknownCount)", systemImage: "questionmark.circle")
                        .foregroundStyle(.secondary)
                }
                .font(.caption.monospacedDigit())
            }

            HStack(spacing: 8) {
                decisionButton("接受", systemImage: "checkmark", action: .accept, tint: .green)
                decisionButton("拒绝", systemImage: "xmark", action: .reject, tint: .red)
                decisionButton("清除", systemImage: "eraser", action: .clear, tint: .secondary)
            }
        }
        .padding(.vertical, 4)
        .accessibilityIdentifier("batch-tag-row-\(tag.id.uuidString)")
    }

    private var aggregate: RemoteTagSelectionAggregate? {
        model.tagSelectionAggregates[tag.id]
    }

    private var aggregateHeadline: String {
        guard let aggregate else {
            return model.capabilities?.capabilities.contains(.tagSelection) == true
                ? "正在读取状态"
                : "Host 未提供聚合"
        }
        let selectedCount = model.selectedAssetIDs.count
        if aggregate.acceptedCount == selectedCount { return "全部已接受" }
        if aggregate.rejectedCount == selectedCount { return "全部已拒绝" }
        if aggregate.unknownCount == selectedCount { return "全部未决定" }
        return "混合状态"
    }

    private var aggregateIcon: String {
        guard let aggregate else { return "tag" }
        let selectedCount = model.selectedAssetIDs.count
        if aggregate.acceptedCount == selectedCount { return "checkmark.circle.fill" }
        if aggregate.rejectedCount == selectedCount { return "xmark.circle.fill" }
        if aggregate.unknownCount == selectedCount { return "questionmark.circle" }
        return "circle.lefthalf.filled"
    }

    private var aggregateColor: Color {
        guard let aggregate else { return .primary }
        let selectedCount = model.selectedAssetIDs.count
        if aggregate.acceptedCount == selectedCount { return .green }
        if aggregate.rejectedCount == selectedCount { return .red }
        return .primary
    }

    private func decisionButton(
        _ title: String,
        systemImage: String,
        action: RemoteTagDecisionAction,
        tint: Color
    ) -> some View {
        Button {
            Task {
                let succeeded = await model.applyTagDecisionToSelection(
                    action,
                    tagID: tag.id
                )
                UINotificationFeedbackGenerator().notificationOccurred(
                    succeeded ? .success : .error
                )
            }
        } label: {
            Label(title, systemImage: systemImage)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .tint(tint)
        .controlSize(.small)
        .disabled(
            !model.canSendCommands
                || model.isBusy
                || model.selectedAssetIDs.isEmpty
        )
        .accessibilityLabel("\(title)标签 \(tag.displayName)")
    }
}

private struct RemoteLibraryFilterSheet: View {
    @ObservedObject var model: RemoteCompanionModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("标签组合") {
                    Picker("多个条件", selection: $model.libraryTagMatchMode) {
                        Text("全部满足").tag(RemoteAssetTagMatchMode.all)
                        Text("任一满足").tag(RemoteAssetTagMatchMode.any)
                    }
                    .pickerStyle(.segmented)

                    ForEach(model.tags) { tag in
                        Picker(
                            tag.displayName,
                            selection: Binding(
                                get: { model.tagFilterMode(for: tag.id) },
                                set: { model.setTagFilterMode($0, for: tag.id) }
                            )
                        ) {
                            Text("不限").tag(RemoteLibraryTagFilterMode.none)
                            Text("已接受").tag(RemoteLibraryTagFilterMode.accepted)
                            Text("已拒绝").tag(RemoteLibraryTagFilterMode.rejected)
                            Text("排除").tag(RemoteLibraryTagFilterMode.excluded)
                        }
                    }
                }

                Section("媒体") {
                    Toggle("图片", isOn: setBinding(
                        value: .image,
                        values: $model.libraryMediaKinds
                    ))
                    Toggle("视频", isOn: setBinding(
                        value: .video,
                        values: $model.libraryMediaKinds
                    ))
                }

                if model.supportsVideoQueries {
                    Section("视频条件") {
                        Picker("时长", selection: $model.libraryVideoDuration) {
                            Text("不限").tag(RemoteVideoDurationFilter.any)
                            Text("少于 1 分钟").tag(RemoteVideoDurationFilter.underMinute)
                            Text("1 至 10 分钟").tag(RemoteVideoDurationFilter.oneToTenMinutes)
                            Text("10 分钟及以上").tag(RemoteVideoDurationFilter.tenMinutesOrMore)
                        }
                        Picker("方向", selection: $model.libraryVideoOrientation) {
                            Text("不限").tag(RemoteVideoOrientationFilter.any)
                            Text("横屏").tag(RemoteVideoOrientationFilter.landscape)
                            Text("竖屏").tag(RemoteVideoOrientationFilter.portrait)
                            Text("方形").tag(RemoteVideoOrientationFilter.square)
                        }
                    }
                }

                Section("文件状态") {
                    Toggle("可用", isOn: availabilityBinding(.available))
                    Toggle("缺失", isOn: availabilityBinding(.missing))
                    Toggle("不可读取", isOn: availabilityBinding(.unreadable))
                    Toggle("不支持", isOn: availabilityBinding(.unsupported))
                }

                Section("标签存在性") {
                    Picker("范围", selection: $model.libraryTagPresence) {
                        Text("全部").tag(RemoteAssetTagPresence.any)
                        Text("已有标签").tag(RemoteAssetTagPresence.tagged)
                        Text("没有标签").tag(RemoteAssetTagPresence.untagged)
                    }
                }

                Section {
                    Button("重置所有高级筛选", role: .destructive) {
                        model.resetLibraryFilters()
                    }
                }
            }
            .buttonStyle(.bordered)
            .navigationTitle("图库筛选")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("应用") {
                        dismiss()
                        Task { await model.reloadAssets(reset: true) }
                    }
                }
            }
        }
    }

    private func availabilityBinding(_ value: RemoteAssetAvailability) -> Binding<Bool> {
        setBinding(value: value, values: $model.libraryAvailabilities)
    }

    private func setBinding<Value: Hashable>(
        value: Value,
        values: Binding<Set<Value>>
    ) -> Binding<Bool> {
        Binding(
            get: { values.wrappedValue.contains(value) },
            set: { isEnabled in
                if isEnabled {
                    values.wrappedValue.insert(value)
                } else {
                    values.wrappedValue.remove(value)
                }
            }
        )
    }
}

private struct OfflineReviewSection: View {
    @ObservedObject var model: RemoteCompanionModel
    let edit: RemotePendingReview
    @State private var detail: RemoteAssetDetail?
    @State private var request: UUID?
    @State private var failed = false
    @State private var confirming = false

    private var tag: String {
        detail?.tags.first { $0.tagID == edit.tagID }?.displayName
            ?? model.tags.first { $0.id == edit.tagID }?.displayName ?? "标签已不可用"
    }

    private var macDecision: String {
        switch detail?.tags.first(where: { $0.tagID == edit.tagID })?.decision {
        case .accepted: "已接受"
        case .rejected: "已拒绝"
        case .unknown: "尚未决定"
        case nil: "未找到该标签"
        }
    }

    var body: some View {
        Section {
            if model.hasReviewConflict(edit.id) {
                Label("与 Mac 冲突，已停止重试", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            LabeledContent("此 iPhone 的决定", value: edit.action == .accept ? "接受（未同步）" : "拒绝（未同步）")
            if let detail {
                LabeledContent("文件", value: detail.fileName ?? "未命名")
                LabeledContent("来源", value: detail.sourceName)
                LabeledContent("Mac 核对结果", value: macDecision)
                if detail.contentRevision != edit.revision {
                    Text("Mac 上的素材已更新，和离线审核时的版本不同。").foregroundStyle(.orange)
                }
            }
            if failed { Text("无法核对这项素材，请检查来源和连接后重试。").foregroundStyle(.secondary) }
            if model.canSendCommands {
                Button(detail == nil ? "核对 Mac 记录" : "重新核对") {
                    failed = false
                    request = UUID()
                }.disabled(request != nil || model.sendingOfflineReviews)
            } else {
                Text("重新连接同一台 Mac 后可核对文件和标签。").foregroundStyle(.secondary)
            }
            Button("移除本机记录", role: .destructive) { confirming = true }
                .disabled(model.sendingOfflineReviews)
                .alert("移除这条待同步记录？", isPresented: $confirming) {
                    Button("取消", role: .cancel) {}
                    Button("确认移除", role: .destructive) { model.discardOfflineReview(edit.id) }
                } message: {
                    let name = detail?.fileName ?? String(edit.assetID.uuidString.prefix(6))
                    Text("将从此 iPhone 移除「\(name)」的「\(tag)」决定。Mac 上的标签和文件不受影响。")
                }
        } header: {
            Text("\(tag) · \(edit.assetID.uuidString.prefix(6))")
        }
        .task(id: request) {
            guard let id = request else { return }
            let result = try? await model.offlineReviewDetail(edit)
            guard request == id else { return }
            request = nil
            detail = result
            failed = result == nil
        }
        .onChange(of: model.canSendCommands) { _, connected in
            if !connected { request = nil; detail = nil; failed = false }
        }
    }
}

private struct RemoteReviewQueueView: View {
    @ObservedObject var model: RemoteCompanionModel
    @State private var previewTarget: RemotePreviewTarget?

    @State private var showsOfflineReviews = false

    private var filterID: String {
        "\(model.isReviewOverviewPresented):\(model.reviewTagID?.uuidString ?? "none"):\(model.reviewSourceID?.uuidString ?? "all"):\(model.reviewMediaKind.rawValue)"
    }

    var body: some View {
        VStack(spacing: 0) {
            RemoteReviewFilterBar(
                model: model,
                showsTagPicker: !model.isReviewOverviewPresented
            )
            .disabled(!model.canSendCommands)

            if model.canQueueReview && !model.isReviewOverviewPresented {
                Label("连接已中断。接受或拒绝将保存在此 iPhone，重连后同步。", systemImage: "wifi.slash")
                    .font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
            }
            if !model.offlineReviews.isEmpty {
                Button("离线审核 · 待同步 \(model.offlineReviews.count) 项") {
                    showsOfflineReviews = true
                }.accessibilityIdentifier("offline-reviews")
            }
            if model.capabilities?.capabilities.contains(.reviewQueue) != true {
                Spacer()
                ContentUnavailableView(
                    "Host 不支持远程审核",
                    systemImage: "exclamationmark.triangle",
                    description: Text("请更新 Mac Host 后重试。")
                )
                Spacer()
            } else if model.isReviewOverviewPresented {
                reviewOverviewContent
            } else {
                reviewQueueContent
            }

            RemoteStatusBanner(
                message: model.statusMessage,
                undo: model.latestUndoID == nil
                    ? nil
                    : { Task { await model.undoLatestTagDecision() } }
            )
            if !model.isReviewOverviewPresented {
                RemoteDecisionBar(
                    isDisabled: (!model.canSendCommands && !model.canQueueReview)
                        || model.selectedReviewAssetIDs.isEmpty,
                    clearDisabled: !model.canSendCommands,
                    accept: { Task { await model.applyReviewDecision(.accept) } },
                    reject: { Task { await model.applyReviewDecision(.reject) } },
                    clear: { Task { await model.applyReviewDecision(.clear) } }
                )
            }
        }
        .task(id: filterID) {
            if model.isReviewOverviewPresented {
                await model.reloadReviewOverview()
            } else {
                await model.reloadReviewQueue(reset: true)
            }
        }
        .sheet(isPresented: $showsOfflineReviews) {
            NavigationStack {
                List {
                    ForEach(model.offlineReviews) { edit in
                        OfflineReviewSection(model: model, edit: edit)
                    }
                }
                .navigationTitle("离线审核")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("完成") { showsOfflineReviews = false }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Button("重新同步") {
                            Task {
                                await model.syncOfflineReviews()
                                await model.reloadReviewQueue(reset: true)
                                await model.reloadReviewOverview()
                            }
                        }.disabled(!model.canSendCommands || model.sendingOfflineReviews ||
                            model.offlineReviews.allSatisfy { model.hasReviewConflict($0.id) })
                    }
                }
            }
            .onChange(of: model.offlineReviews.isEmpty) { _, empty in
                if empty { showsOfflineReviews = false }
            }
        }
        .sheet(item: $previewTarget) { target in
            RemoteAssetPreviewView(target: target, model: model)
        }
    }

    @ViewBuilder
    private var reviewOverviewContent: some View {
        if model.reviewOverview == nil, model.isBusy {
            Spacer()
            ProgressView("正在载入审核总览…")
            Spacer()
        } else if let overview = model.reviewOverview, !overview.tags.isEmpty {
            ScrollView {
                LazyVStack(spacing: 12) {
                    HStack {
                        Label(
                            "共 \(overview.totalPendingSuggestionCount) 条待审核建议",
                            systemImage: "sparkles"
                        )
                        .font(.headline)
                        Spacer()
                    }

                    ForEach(overview.tags) { item in
                        Button {
                            Task { await model.openReviewQueue(tagID: item.id) }
                        } label: {
                            reviewOverviewCard(item)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("review-tag-" + item.displayName)
                        .disabled(!item.canReview || item.pendingSuggestionCount == 0)
                    }
                }
                .padding()
            }
            .refreshable { await model.reloadReviewOverview() }
        } else {
            Spacer()
            ContentUnavailableView(
                "没有待审核建议",
                systemImage: "checkmark.seal",
                description: Text("Mac Host 当前没有可审核的图片或视频建议。")
            )
            Spacer()
        }
    }

    @ViewBuilder
    private var reviewQueueContent: some View {
        if model.reviewTagID == nil {
            Spacer()
            ContentUnavailableView(
                "没有可审核标签",
                systemImage: "tag",
                description: Text("返回总览选择一个有待审建议的标签。")
            )
            Spacer()
        } else if model.reviewItems.isEmpty, model.isBusy {
            Spacer()
            ProgressView("正在载入审核队列…")
            Spacer()
        } else if model.reviewItems.isEmpty {
            Spacer()
            ContentUnavailableView(
                "审核队列为空",
                systemImage: "checkmark.circle",
                description: Text("当前标签和来源没有待审核建议。")
            )
            Spacer()
        } else {
            ScrollView {
                LazyVGrid(
                    columns: [
                        GridItem(.flexible(), spacing: 10),
                        GridItem(.flexible(), spacing: 10),
                    ],
                    spacing: 14
                ) {
                    ForEach(model.reviewItems) { item in
                        reviewCell(item)
                            .onAppear {
                                Task { await model.loadMoreReviewIfNeeded(current: item) }
                            }
                    }
                }
                .padding(10)
            }
            .refreshable { await model.reloadReviewQueue(reset: true) }
        }
    }

    private func reviewOverviewCard(_ item: RemoteSuggestionTagOverview) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(item.displayName)
                    .font(.headline)
                Spacer()
                Text("\(item.pendingSuggestionCount) 条")
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(item.pendingSuggestionCount > 0 ? Color.accentColor : Color.secondary)
            }

            HStack(spacing: 14) {
                Label("接受 \(item.acceptedSampleCount)", systemImage: "checkmark.circle")
                Label("拒绝 \(item.rejectedSampleCount)", systemImage: "xmark.circle")
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            if let total = item.totalCount, total > 0 {
                ProgressView(value: Double(item.checkedCount), total: Double(total))
            }

            HStack {
                Text(suggestionTaskStatusTitle(item.taskStatus))
                    .foregroundStyle(suggestionTaskStatusColor(item.taskStatus))
                Spacer()
                if item.pendingSuggestionCounts.personalModel > 0 {
                    Text("个人 \(item.pendingSuggestionCounts.personalModel)")
                }
                if item.pendingSuggestionCounts.standardModel > 0 {
                    Text("标准 \(item.pendingSuggestionCounts.standardModel)")
                }
            }
            .font(.caption.weight(.medium))
        }
        .padding(14)
        .background(.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
        .opacity(item.canReview && item.pendingSuggestionCount > 0 ? 1 : 0.62)
    }

    private func reviewCell(_ item: RemoteReviewQueueItem) -> some View {
        let selected = model.selectedReviewAssetIDs.contains(item.assetID)
        return VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topTrailing) {
                Button {
                    previewTarget = RemotePreviewTarget(
                        assetID: item.assetID,
                        title: item.fileName,
                        context: .review
                    )
                } label: {
                    RemoteThumbnailView(
                        data: model.reviewThumbnailDataByAssetID[item.assetID],
                        placeholder: item.fileName ?? String(item.assetID.uuidString.prefix(8)),
                        isSelected: selected
                    )
                }
                .accessibilityLabel("预览 \(item.fileName ?? String(item.assetID.uuidString.prefix(8)))")
                .buttonStyle(.plain)

                Button {
                    model.toggleReviewSelection(item.assetID)
                } label: {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(selected ? .white : .white, selected ? Color.accentColor : .black.opacity(0.45))
                        .shadow(radius: 2)
                        .padding(7)
                }
                .accessibilityLabel("\(selected ? "取消选择" : "选择") \(item.fileName ?? String(item.assetID.uuidString.prefix(8)))")
                .buttonStyle(.plain)
            }

            Text(item.fileName ?? "未命名")
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
            HStack {
                Text(reviewOriginTitle(item.suggestionOrigin))
                Spacer()
                if let score = item.score {
                    Text(score.formatted(.number.precision(.fractionLength(2))))
                        .monospacedDigit()
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}

private struct RemoteTagLibraryView: View {
    @ObservedObject var model: RemoteCompanionModel
    @State private var searchText = ""
    @State private var nameOperation: RemoteTagNameOperation?
    @State private var draftName = ""
    @State private var pendingArchiveTag: RemoteTagSummary?
    @State private var pendingDeleteGroup: RemoteTagGroupSummary?

    var body: some View {
        List {
            Section {
                Button {
                    beginNameOperation(.createGroup)
                } label: {
                    Label("新建标签分组", systemImage: "folder.badge.plus")
                }
                .disabled(!model.canSendCommands)
            }

            ForEach(model.tagGroups) { group in
                Section {
                    let groupTags = filteredTags.filter { $0.groupID == group.id }
                    if groupTags.isEmpty {
                        Text(searchText.isEmpty ? "此分组暂无标签" : "没有匹配标签")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(groupTags) { tag in
                            tagRow(tag)
                        }
                    }
                } header: {
                    groupHeader(group)
                }
            }

            let ungroupedTags = filteredTags.filter { tag in
                !model.tagGroups.contains(where: { $0.id == tag.groupID })
            }
            if !ungroupedTags.isEmpty {
                Section("其他") {
                    ForEach(ungroupedTags) { tag in
                        tagRow(tag)
                    }
                }
            }

            if model.tags.isEmpty {
                ContentUnavailableView(
                    "还没有标签",
                    systemImage: "tag.slash",
                    description: Text("可在图库选择项目后创建标签，或在 Mac 上管理标签。")
                )
                .listRowBackground(Color.clear)
            }
        }
        .searchable(text: $searchText, prompt: "搜索标签")
        .refreshable { await model.reloadTagLibrary() }
        .task { await model.reloadTagLibrary() }
        .safeAreaInset(edge: .bottom) {
            RemoteStatusBanner(
                message: model.statusMessage,
                undo: model.latestUndoID == nil
                    ? nil
                    : { Task { await model.undoLatestTagDecision() } }
            )
        }
        .alert(
            nameOperation?.title ?? "编辑名称",
            isPresented: Binding(
                get: { nameOperation != nil },
                set: { if !$0 { nameOperation = nil } }
            )
        ) {
            TextField("名称", text: $draftName)
            Button("取消", role: .cancel) {
                nameOperation = nil
                draftName = ""
            }
            Button(nameOperation?.confirmTitle ?? "保存") {
                guard let operation = nameOperation else { return }
                nameOperation = nil
                submitNameOperation(operation)
            }
            .disabled(draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: {
            Text(nameOperation?.message ?? "")
        }
        .confirmationDialog(
            "归档标签？",
            isPresented: Binding(
                get: { pendingArchiveTag != nil },
                set: { if !$0 { pendingArchiveTag = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let tag = pendingArchiveTag {
                Button("归档“\(tag.displayName)”", role: .destructive) {
                    pendingArchiveTag = nil
                    Task { await model.archiveTag(tagID: tag.id) }
                }
            }
            Button("取消", role: .cancel) { pendingArchiveTag = nil }
        } message: {
            Text("归档后该标签从日常图库与审核入口隐藏，Mac 仍是权威状态。")
        }
        .confirmationDialog(
            "删除标签分组？",
            isPresented: Binding(
                get: { pendingDeleteGroup != nil },
                set: { if !$0 { pendingDeleteGroup = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let group = pendingDeleteGroup {
                Button("删除“\(group.displayName)”", role: .destructive) {
                    pendingDeleteGroup = nil
                    Task { await model.deleteTagGroup(groupID: group.id) }
                }
            }
            Button("取消", role: .cancel) { pendingDeleteGroup = nil }
        } message: {
            Text("只有空的自定义分组可以删除；系统分组不会提供此操作。")
        }
    }

    private var filteredTags: [RemoteTagSummary] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return model.tags }
        return model.tags.filter {
            $0.displayName.localizedCaseInsensitiveContains(query)
        }
    }

    private func groupHeader(_ group: RemoteTagGroupSummary) -> some View {
        HStack {
            Label(group.displayName, systemImage: group.isSystem ? "folder.fill" : "folder")
            Spacer()
            if !group.isSystem {
                Menu {
                    Button("重命名") { beginNameOperation(.renameGroup(group)) }
                    Button("删除", role: .destructive) { pendingDeleteGroup = group }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .disabled(!model.canSendCommands)
            }
        }
    }

    private func tagRow(_ tag: RemoteTagSummary) -> some View {
        HStack {
            Image(systemName: "tag.fill")
                .foregroundStyle(.tint)
            Text(tag.displayName)
            Spacer()
            Menu {
                Button("重命名") { beginNameOperation(.renameTag(tag)) }
                Menu("移动到分组") {
                    ForEach(model.tagGroups) { group in
                        Button {
                            Task { await model.moveTag(tagID: tag.id, to: group.id) }
                        } label: {
                            Label(
                                group.displayName,
                                systemImage: group.id == tag.groupID ? "checkmark" : "folder"
                            )
                        }
                        .disabled(group.id == tag.groupID)
                    }
                }
                Button("归档", role: .destructive) { pendingArchiveTag = tag }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .imageScale(.large)
            }
            .disabled(!model.canSendCommands || model.isBusy)
        }
    }

    private func beginNameOperation(_ operation: RemoteTagNameOperation) {
        draftName = operation.initialName
        nameOperation = operation
    }

    private func submitNameOperation(_ operation: RemoteTagNameOperation) {
        let name = draftName
        draftName = ""
        Task {
            switch operation {
            case .createGroup:
                await model.createTagGroup(name: name)
            case let .renameTag(tag):
                await model.renameTag(tagID: tag.id, name: name)
            case let .renameGroup(group):
                await model.renameTagGroup(groupID: group.id, name: name)
            }
        }
    }
}

private struct RemoteJobsView: View {
    @ObservedObject var model: RemoteCompanionModel
    @State private var filter: RemoteJobFilter = .all
    @State private var searchText = ""
    @State private var selectedJob: RemoteJobSummary?

    var body: some View {
        Group {
            if model.capabilities?.capabilities.contains(.jobs) != true {
                ContentUnavailableView(
                    "Host 不支持远程任务",
                    systemImage: "exclamationmark.triangle",
                    description: Text("请更新 Mac Host 后重试。")
                )
            } else if model.jobs.isEmpty {
                ContentUnavailableView(
                    "当前没有任务",
                    systemImage: "bolt.horizontal.circle",
                    description: Text("Mac Host 的分析和同步任务会显示在这里。")
                )
            } else {
                List {
                    Section {
                        RemoteJobSummaryStrip(
                            jobs: model.jobs,
                            selectedFilter: filter,
                            onSelect: { filter = $0 }
                        )
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)

                        Picker("任务筛选", selection: $filter) {
                            ForEach(RemoteJobFilter.allCases) { option in
                                Text(option.title).tag(option)
                            }
                        }
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier("jobs-filter")

                        if !model.canSendCommands {
                            Label(
                                "显示的是最近一次任务状态；恢复实时连接前不可操作。",
                                systemImage: "clock.badge.exclamationmark"
                            )
                            .font(.footnote)
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("jobs-stale-status")
                        }
                    }

                    if visibleJobs.isEmpty {
                        ContentUnavailableView(
                            searchText.isEmpty ? "此分类没有任务" : "没有匹配的任务",
                            systemImage: searchText.isEmpty ? "line.3.horizontal.decrease.circle" : "magnifyingglass",
                            description: Text(emptyDescription)
                        )
                        .listRowBackground(Color.clear)
                        .accessibilityIdentifier("jobs-filter-empty")
                    } else {
                        ForEach(visibleBuckets) { bucket in
                            let jobs = jobs(in: bucket)
                            if !jobs.isEmpty {
                                Section(bucket.title) {
                                    ForEach(jobs) { job in
                                        RemoteJobRow(
                                            model: model,
                                            job: job,
                                            onOpen: { selectedJob = job }
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
                .searchable(text: $searchText, prompt: "任务类型、状态或 ID")
                .refreshable { await model.reloadJobs() }
                .sheet(item: $selectedJob) { job in
                    NavigationStack {
                        RemoteJobDetailView(model: model, jobID: job.id)
                    }
                    .presentationDetents([.medium, .large])
                }
            }
        }
        .task { await model.reloadJobs() }
        .safeAreaInset(edge: .bottom) {
            RemoteStatusBanner(message: model.statusMessage)
        }
    }

    private var visibleBuckets: [RemoteJobBucket] {
        if let bucket = filter.bucket {
            [bucket]
        } else {
            RemoteJobBucket.allCases
        }
    }

    private var visibleJobs: [RemoteJobSummary] {
        model.jobs.filter { job in
            filter.includes(job.state) && matchesSearch(job)
        }
    }

    private var emptyDescription: String {
        if !searchText.isEmpty {
            "请调整搜索文字或任务分类。"
        } else if filter == .all {
            "Mac Host 当前没有可显示的任务。"
        } else {
            "切换到“全部”可查看其他任务。"
        }
    }

    private func jobs(in bucket: RemoteJobBucket) -> [RemoteJobSummary] {
        visibleJobs.filter { bucket.includes($0.state) }
    }

    private func matchesSearch(_ job: RemoteJobSummary) -> Bool {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        return jobKindTitle(job.kind).localizedCaseInsensitiveContains(trimmed)
            || jobStateTitle(job.state).localizedCaseInsensitiveContains(trimmed)
            || job.id.uuidString.localizedCaseInsensitiveContains(trimmed)
    }
}

private enum RemoteJobFilter: String, CaseIterable, Identifiable {
    case all
    case active
    case attention
    case history

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "全部"
        case .active: "进行中"
        case .attention: "需处理"
        case .history: "历史"
        }
    }

    var bucket: RemoteJobBucket? {
        switch self {
        case .all: nil
        case .active: .active
        case .attention: .attention
        case .history: .history
        }
    }

    func includes(_ state: RemoteJobState) -> Bool {
        bucket?.includes(state) ?? true
    }
}

private enum RemoteJobBucket: String, CaseIterable, Identifiable {
    case active
    case attention
    case history

    var id: String { rawValue }

    var title: String {
        switch self {
        case .active: "进行中"
        case .attention: "需处理"
        case .history: "历史"
        }
    }

    func includes(_ state: RemoteJobState) -> Bool {
        switch self {
        case .active:
            state == .pending || state == .running || state == .paused
        case .attention:
            state == .retryableFailed || state == .terminalFailed
        case .history:
            state == .completed || state == .cancelled
        }
    }
}

private struct RemoteJobSummaryStrip: View {
    let jobs: [RemoteJobSummary]
    let selectedFilter: RemoteJobFilter
    let onSelect: (RemoteJobFilter) -> Void

    var body: some View {
        HStack(spacing: 10) {
            summaryButton(filter: .active, icon: "play.circle.fill")
            summaryButton(filter: .attention, icon: "exclamationmark.triangle.fill")
            summaryButton(filter: .history, icon: "clock.fill")
        }
        .padding(.vertical, 4)
    }

    private func summaryButton(filter: RemoteJobFilter, icon: String) -> some View {
        Button {
            onSelect(selectedFilter == filter ? .all : filter)
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                Image(systemName: icon)
                    .foregroundStyle(summaryColor(filter))
                Text("\(count(for: filter))")
                    .font(.title2.bold().monospacedDigit())
                Text(filter.title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(
                selectedFilter == filter ? summaryColor(filter).opacity(0.14) : Color.secondary.opacity(0.08),
                in: RoundedRectangle(cornerRadius: 14)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 14)
                    .stroke(selectedFilter == filter ? summaryColor(filter) : Color.clear, lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(filter.title)任务 \(count(for: filter)) 个")
        .accessibilityIdentifier("jobs-summary-\(filter.rawValue)")
    }

    private func count(for filter: RemoteJobFilter) -> Int {
        jobs.filter { filter.includes($0.state) }.count
    }

    private func summaryColor(_ filter: RemoteJobFilter) -> Color {
        switch filter {
        case .active: .blue
        case .attention: .orange
        case .history, .all: .secondary
        }
    }
}

private struct RemoteJobRow: View {
    @ObservedObject var model: RemoteCompanionModel
    let job: RemoteJobSummary
    let onOpen: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(action: onOpen) {
                HStack(spacing: 10) {
                    Image(systemName: jobKindIcon(job.kind))
                        .foregroundStyle(.tint)
                        .frame(width: 24)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(jobKindTitle(job.kind))
                            .font(.headline)
                        Text(job.id.uuidString.prefix(8).uppercased())
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    RemoteJobStateBadge(state: job.state)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            RemoteJobProgressView(job: job)

            if !job.availableActions.isEmpty {
                RemoteJobActionButtons(model: model, job: job)
            }
        }
        .padding(.vertical, 5)
        .accessibilityIdentifier("job-row-\(job.id.uuidString)")
    }
}

private struct RemoteJobDetailView: View {
    @ObservedObject var model: RemoteCompanionModel
    let jobID: UUID
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if let job = model.jobs.first(where: { $0.id == jobID }) {
                Form {
                    Section("任务") {
                        LabeledContent("类型", value: jobKindTitle(job.kind))
                        LabeledContent("状态") {
                            RemoteJobStateBadge(state: job.state)
                        }
                        LabeledContent("任务 ID") {
                            Text(job.id.uuidString.uppercased())
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                                .multilineTextAlignment(.trailing)
                        }
                    }

                    Section("进度") {
                        RemoteJobProgressView(job: job)
                    }

                    Section("Host 允许的操作") {
                        if job.availableActions.isEmpty {
                            Text("当前状态没有可用操作。")
                                .foregroundStyle(.secondary)
                        } else {
                            RemoteJobActionButtons(model: model, job: job)
                        }

                        if !model.canSendCommands {
                            Label("当前不是实时连接，操作已锁定。", systemImage: "lock.fill")
                                .font(.footnote)
                                .foregroundStyle(.orange)
                        }
                    }
                }
                .accessibilityIdentifier("job-detail-\(job.id.uuidString)")
            } else {
                ContentUnavailableView(
                    "任务已不在 Host 列表",
                    systemImage: "arrow.clockwise.circle",
                    description: Text("关闭详情后刷新任务列表。")
                )
            }
        }
        .navigationTitle("任务详情")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") { dismiss() }
            }
        }
        .safeAreaInset(edge: .bottom) {
            RemoteStatusBanner(message: model.statusMessage)
        }
    }
}

private struct RemoteJobProgressView: View {
    let job: RemoteJobSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let total = job.progress.totalUnitCount, total > 0 {
                ProgressView(value: boundedCompleted, total: Double(total))
                HStack {
                    Text("\(job.progress.completedUnitCount) / \(total)")
                    Spacer()
                    Text("\(completionPercent)%")
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            } else {
                if job.state == .running {
                    ProgressView()
                }
                Text("已处理 \(job.progress.completedUnitCount)；总量由 Host 动态确定")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("job-progress-\(job.id.uuidString)")
    }

    private var boundedCompleted: Double {
        guard let total = job.progress.totalUnitCount else { return 0 }
        return Double(min(max(job.progress.completedUnitCount, 0), total))
    }

    private var completionPercent: Int {
        guard let total = job.progress.totalUnitCount, total > 0 else { return 0 }
        return Int((boundedCompleted / Double(total) * 100).rounded())
    }
}

private struct RemoteJobStateBadge: View {
    let state: RemoteJobState

    var body: some View {
        Text(jobStateTitle(state))
            .font(.caption.weight(.semibold))
            .foregroundStyle(jobStateColor(state))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(jobStateColor(state).opacity(0.12), in: Capsule())
    }
}

private struct RemoteJobActionButtons: View {
    @ObservedObject var model: RemoteCompanionModel
    let job: RemoteJobSummary
    @State private var isCancelConfirmationPresented = false

    var body: some View {
        HStack(spacing: 10) {
            ForEach(job.availableActions, id: \.rawValue) { action in
                Button(jobActionTitle(action), role: action == .cancel ? .destructive : nil) {
                    if action == .cancel {
                        isCancelConfirmationPresented = true
                    } else {
                        Task { await model.applyJobAction(action, to: job.id) }
                    }
                }
                .buttonStyle(.bordered)
                .disabled(isDisabled)
                .accessibilityIdentifier("job-action-\(action.rawValue)-\(job.id.uuidString)")
            }

            if model.jobActionInFlightIDs.contains(job.id) {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("正在提交任务操作")
            }
        }
        .confirmationDialog(
            "取消“\(jobKindTitle(job.kind))”？",
            isPresented: $isCancelConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button("确认取消任务", role: .destructive) {
                Task { await model.applyJobAction(.cancel, to: job.id) }
            }
            .accessibilityIdentifier("job-confirm-cancel-\(job.id.uuidString)")
            Button("返回", role: .cancel) {}
        } message: {
            Text("Host 将停止这项任务；已经产生的数据不会因此删除。")
        }
    }

    private var isDisabled: Bool {
        !model.canSendCommands || model.jobActionInFlightIDs.contains(job.id)
    }
}

private struct RemoteReviewFilterBar: View {
    @ObservedObject var model: RemoteCompanionModel
    let showsTagPicker: Bool

    var body: some View {
        RemoteFilterBar {
            Menu {
                Button("全部来源") {
                    model.reviewSourceID = nil
                    reloadForCurrentMode()
                }
                ForEach(model.sources) { source in
                    Button(source.displayName) {
                        model.reviewSourceID = source.id
                        reloadForCurrentMode()
                    }
                }
            } label: {
                Label(selectedSourceTitle, systemImage: "externaldrive")
                    .lineLimit(1)
            }

            if showsTagPicker {
                Button {
                    Task { await model.showReviewOverview() }
                } label: {
                    Label("总览", systemImage: "chevron.left")
                }

                Menu {
                    ForEach(model.tags) { tag in
                        Button(tag.displayName) {
                            model.reviewTagID = tag.id
                            Task { await model.reloadReviewQueue(reset: true) }
                        }
                    }
                } label: {
                    Label(selectedTagTitle, systemImage: "tag")
                        .lineLimit(1)
                }
                .disabled(model.tags.isEmpty)
            }

            Menu {
                Button("图片") {
                    model.reviewMediaKind = .image
                    reloadForCurrentMode()
                }
                Button("视频") {
                    model.reviewMediaKind = .video
                    reloadForCurrentMode()
                }
            } label: {
                Label(
                    model.reviewMediaKind == .image ? "图片" : "视频",
                    systemImage: model.reviewMediaKind == .image ? "photo" : "video"
                )
            }
        }
    }

    private var selectedSourceTitle: String {
        guard let id = model.reviewSourceID else { return "全部来源" }
        return model.sources.first(where: { $0.id == id })?.displayName ?? "来源"
    }

    private var selectedTagTitle: String {
        guard let id = model.reviewTagID else { return "选择标签" }
        return model.tags.first(where: { $0.id == id })?.displayName ?? "标签"
    }

    private func reloadForCurrentMode() {
        Task {
            if model.isReviewOverviewPresented {
                await model.reloadReviewOverview()
            } else {
                await model.reloadReviewQueue(reset: true)
            }
        }
    }
}

private struct RemoteAssetPreviewView: View {
    private var motion = InteractionMotion()
    let target: RemotePreviewTarget
    @ObservedObject var model: RemoteCompanionModel
    @Environment(\.dismiss) private var dismiss
    @State private var currentAssetID: UUID
    @State private var isPreviewZoomed = false
    @State private var reviewDragOffset: CGFloat = 0
    @State private var reviewDragAction: RemoteReviewDecisionAction?
    @State private var reviewActionGeneration: UInt64 = 0
    @State private var isReviewActionInFlight = false
    @State private var lastReviewDecision: RemoteReviewDecisionRecord?
    @State private var reviewCompleted = false
    @State private var personalSupported = false
    @State private var personalOperation: UUID?
    @State private var personalTask: Task<Void, Never>?
    @State private var personalPending = false
    @State private var personalMessage = ""
    @State private var standardSupported = false
    @State private var standardResponse: RemoteAssetLocalSuggestionResponse?
    @State private var standardMessage = ""
    @State private var standardOperation: UUID?
    @State private var standardTask: Task<Void, Never>?

    init(target: RemotePreviewTarget, model: RemoteCompanionModel) {
        self.target = target
        self.model = model
        _currentAssetID = State(initialValue: target.assetID)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if reviewCompleted {
                        reviewCompletionCard
                    } else {
                        preview
                        if target.context == .library, previewAssetIDs.count > 1 {
                            libraryPreviewFilmstrip
                        }
                    }

                    if !reviewCompleted, let detail = model.previewDetail {
                        previewMetadata(detail)
                        if personalSupported { personalSuggestions(detail) }
                        if standardSupported {
                            standardSuggestions(detail)
                        }

                        if !detail.tags.isEmpty {
                            GroupBox {
                                VStack(spacing: 0) {
                                    ForEach(Array(detail.tags.enumerated()), id: \.element.id) { index, tag in
                                        Menu {
                                            Button("接受") { applyTag(.accept, tagID: tag.tagID) }
                                            Button("拒绝") { applyTag(.reject, tagID: tag.tagID) }
                                            Button("清除决定") { applyTag(.clear, tagID: tag.tagID) }
                                        } label: {
                                            HStack {
                                                Image(systemName: inspectorTagIcon(tag.decision))
                                                    .foregroundStyle(inspectorTagColor(tag.decision))
                                                Text(tag.displayName)
                                                Spacer()
                                                Text(inspectorTagTitle(tag.decision))
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                                Image(systemName: "chevron.up.chevron.down")
                                                    .font(.caption2)
                                                    .foregroundStyle(.tertiary)
                                            }
                                            .contentShape(Rectangle())
                                            .padding(.vertical, 9)
                                        }
                                        .accessibilityLabel("\(tag.displayName)，\(inspectorTagTitle(tag.decision))")
                                        .disabled(!model.canSendCommands || model.isBusy)

                                        if index < detail.tags.count - 1 {
                                            Divider()
                                        }
                                    }
                                }
                            } label: {
                                Label("全部标签状态", systemImage: "tag")
                            }
                            .accessibilityIdentifier("preview-all-tags")
                        }
                    }
                }
                .padding()
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 0) {
                    if target.context == .review {
                        reviewSessionControls
                    } else if previewAssetIDs.count > 1 {
                        HStack {
                            Button {
                                navigate(by: -1)
                            } label: {
                                Label("上一个", systemImage: "chevron.left")
                            }
                            .disabled(isPreviewZoomed || currentIndex == 0)
                            Spacer()
                            Text("\((currentIndex ?? 0) + 1) / \(previewAssetIDs.count)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                navigate(by: 1)
                            } label: {
                                Label("下一个", systemImage: "chevron.right")
                                    .labelStyle(.titleAndIcon)
                            }
                            .disabled(
                                isPreviewZoomed || currentIndex == previewAssetIDs.count - 1
                            )
                        }
                        .padding(.horizontal)
                        .padding(.top, 8)
                    }

                    if target.context == .library {
                        libraryTagControls
                    }
                }
                .background(.bar)
            }
            .buttonStyle(.bordered)
            .navigationTitle(currentTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .task(id: currentAssetID) {
                personalTask?.cancel()
                personalTask = nil
                personalOperation = nil
                personalPending = false
                personalMessage = ""
                personalSupported = false
                standardTask?.cancel()
                standardTask = nil
                standardOperation = nil
                standardResponse = nil
                standardMessage = ""
                standardSupported = false
                guard !reviewCompleted else { return }
                await model.loadPreview(assetID: currentAssetID, mediaKindHint: currentPreviewMediaKind)
                guard !Task.isCancelled else { return }
                if let kind = model.previewDetail?.resolvedMediaKind {
                    let supported = await model.supportsStandardSuggestions(mediaKind: kind)
                    guard !Task.isCancelled else { return }
                    standardSupported = supported
                    let personal = await model.supportsPersonalSampleSuggestions(mediaKind: kind)
                    guard !Task.isCancelled else { return }
                    personalSupported = personal
                }
                if target.context == .library,
                   let currentAsset = model.assets.first(where: { $0.id == currentAssetID })
                {
                    await model.loadMoreIfNeeded(current: currentAsset)
                }
                guard !Task.isCancelled else { return }
                await model.prefetchPreviews(assetIDs: adjacentPreviewAssetIDs)
            }
            .onChange(of: reviewAssetIDs) { _, nextIDs in
                reconcileReviewQueue(nextIDs)
            }
            .onDisappear {
                personalTask?.cancel()
                personalOperation = nil
                standardTask?.cancel()
                standardOperation = nil
                reviewActionGeneration &+= 1
                model.resetPreview()
            }
        }
    }

    private func standardSuggestions(_ detail: RemoteAssetDetail) -> some View {
        GroupBox("标准场景建议") {
            VStack(alignment: .leading, spacing: 10) {
                Text(detail.resolvedMediaKind == .video ? "分析当前视频的代表帧，结果需人工审核。" : "分析当前照片，结果需人工审核。")
                    .font(.caption).foregroundStyle(.secondary)
                Button(standardOperation == nil ? "运行标准场景模型" : "正在分析…") {
                    let assetID = detail.assetID
                    let revision = detail.contentRevision
                    let operation = UUID()
                    standardOperation = operation
                    standardResponse = nil
                    standardMessage = ""
                    standardTask = Task { @MainActor in
                        defer { if standardOperation == operation { standardOperation = nil } }
                        do {
                            let response = try await model.analyzeStandardSuggestions(assetID: assetID, operationID: operation)
                            guard !Task.isCancelled, currentAssetID == assetID,
                                  model.previewDetail?.contentRevision == revision else { return }
                            standardResponse = response
                            switch response.state {
                            case .results: standardMessage = response.suggestions.isEmpty ? "当前模型没有给出建议。" : "建议已保存在 Mac，可在审核队列处理。"
                            case .previewUnavailable: standardMessage = "分析预览不可用，请在 Mac 检查本地资源。"
                            case .serviceUnavailable: standardMessage = "Mac 模型服务当前不可用。"
                            case .personalUnavailable: standardMessage = "模型当前不可用。"
                            case .failed: standardMessage = "结果未通过校验，请重试。"
                            }
                            if response.state == .results {
                                await model.loadPreview(assetID: assetID, mediaKindHint: detail.resolvedMediaKind)
                            }
                        } catch {
                            guard !Task.isCancelled, currentAssetID == assetID else { return }
                            standardMessage = error.localizedDescription
                        }
                    }
                }
                .disabled(standardOperation != nil || !model.canSendCommands)
                if !standardMessage.isEmpty { Text(standardMessage).font(.caption) }
                if let response = standardResponse, response.state == .results {
                    ForEach(response.suggestions) { suggestion in
                        Text(suggestion.displayName)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func personalSuggestions(_ detail: RemoteAssetDetail) -> some View {
        GroupBox("个人标签建议") {
            VStack(alignment: .leading, spacing: 10) {
                Text("使用 Mac 上当前媒体类型的个人模型，只分析当前项目。关闭详情只停止等待，不撤回 Mac 已生成的建议。")
                    .font(.caption).foregroundStyle(.secondary)
                Button(personalPending ? "正在生成…" : "生成个人建议") {
                    guard let kind = detail.resolvedMediaKind else { return }
                    let assetID = detail.assetID
                    let operation = personalOperation ?? UUID()
                    personalOperation = operation
                    personalPending = true
                    personalTask = Task { @MainActor in
                        defer { if personalOperation == operation { personalPending = false } }
                        do {
                            let activity = try await model.generatePersonalSampleSuggestions(assetID: assetID,
                                mediaKind: kind, operationID: operation) { progress in
                                if currentAssetID == assetID, personalOperation == operation {
                                    personalMessage = "已处理 \(progress.completedUnitCount) / \(progress.totalUnitCount) 项"
                                }
                            }
                            guard !Task.isCancelled, currentAssetID == assetID, personalOperation == operation else { return }
                            switch activity.phase {
                            case .completed:
                                personalMessage = "已生成 \(activity.suggestedCount) 条建议，跳过 \(activity.skippedCount) 项。请在审核页处理。"
                                await model.loadPreview(assetID: assetID, mediaKindHint: kind)
                            case .cancelled: personalMessage = "任务已取消。"
                            case .failed:
                                personalMessage = ["modelUnavailable", "personalUnavailable"].contains(activity.errorCode ?? "")
                                    ? "Mac 尚无可用的当前媒体模型，请先在 Mac 训练或启用模型。" : "个人建议生成失败，请在 Mac 检查任务后重试。"
                            case .running: break
                            }
                            if personalOperation == operation {
                                personalPending = false
                                personalOperation = nil
                            }
                        } catch {
                            guard !Task.isCancelled, currentAssetID == assetID, personalOperation == operation else { return }
                            personalMessage = error.localizedDescription
                        }
                    }
                }.disabled(personalPending || !model.canSendCommands)
                if personalPending, let operation = personalOperation {
                    Button("取消个人建议任务") {
                        Task { @MainActor in
                            do { try await model.cancelPersonalSampleSuggestions(operationID: operation) }
                            catch { if personalOperation == operation { personalMessage = error.localizedDescription } }
                        }
                    }.disabled(!model.canSendCommands)
                }
                if !personalMessage.isEmpty { Text(personalMessage).font(.caption) }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var libraryPreviewFilmstrip: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("连续浏览", systemImage: "rectangle.stack")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if let currentIndex {
                    Text("第 \(currentIndex + 1) / 已载入 \(previewAssetIDs.count) 项")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if model.nextCursor != nil {
                    Label("还有更多", systemImage: "ellipsis")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 9) {
                        ForEach(model.assets) { asset in
                            Button {
                                selectLibraryAsset(asset.id)
                            } label: {
                                RemoteThumbnailView(
                                    data: model.thumbnailDataByAssetID[asset.id],
                                    placeholder: asset.fileName ?? String(asset.id.uuidString.prefix(8)),
                                    isSelected: asset.id == currentAssetID
                                )
                                .frame(width: 68, height: 58)
                                .clipShape(RoundedRectangle(cornerRadius: 9))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 9)
                                        .stroke(
                                            asset.id == currentAssetID
                                                ? Color.accentColor
                                                : Color.clear,
                                            lineWidth: 3
                                        )
                                }
                            }
                            .buttonStyle(.plain)
                            .id(asset.id)
                            .accessibilityLabel(asset.fileName ?? "未命名项目")
                            .accessibilityValue(asset.id == currentAssetID ? "当前项目" : "")
                            .onAppear {
                                Task { await model.loadThumbnailIfNeeded(for: asset) }
                            }
                        }
                    }
                }
                .onAppear {
                    proxy.scrollTo(currentAssetID, anchor: .center)
                }
                .onChange(of: currentAssetID) { _, nextID in
                    withAnimation(motion.presentation) {
                        proxy.scrollTo(nextID, anchor: .center)
                    }
                }
            }
            .frame(height: 60)
        }
        .padding(12)
        .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
        .accessibilityIdentifier("library-preview-filmstrip")
    }

    private func previewMetadata(_ detail: RemoteAssetDetail) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 9) {
                if let fileName = detail.fileName, !fileName.isEmpty {
                    LabeledContent("文件名", value: fileName)
                }
                LabeledContent("来源", value: detail.sourceName)
                if let relativePath = detail.relativePath, !relativePath.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("相对路径")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(relativePath)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
                LabeledContent("媒体类型", value: detail.mediaType)
                if detail.resolvedMediaKind == .video {
                    LabeledContent("视频编码", value: detail.videoTechnicalMetadata?.codec ?? "未知／尚未读取")
                    LabeledContent("标称帧率", value: detail.videoTechnicalMetadata?.nominalFrameRate.map {
                        String(format: "%.2f fps", $0)
                    } ?? "未知／尚未读取")
                    LabeledContent("音轨", value: detail.videoTechnicalMetadata?.audioTrackCount.map {
                        $0 == 0 ? "未发现音轨" : "\($0) 条"
                    } ?? "未知／尚未读取")
                }
                LabeledContent("文件状态", value: availabilityTitle(detail.availability))
                if let width = detail.width, let height = detail.height {
                    LabeledContent("像素尺寸", value: "\(width) × \(height)")
                }
                if let createdAt = detail.mediaCreatedAtMs {
                    LabeledContent("拍摄时间", value: remoteAssetDateTitle(createdAt))
                }
                if let modifiedAt = detail.mediaModifiedAtMs {
                    LabeledContent("修改时间", value: remoteAssetDateTitle(modifiedAt))
                }
                LabeledContent("内容修订", value: String(detail.contentRevision))
                LabeledContent(
                    "标签决定",
                    value: "接受 \(detail.acceptedTagCount) · 拒绝 \(detail.rejectedTagCount)"
                )
            }
            .font(.subheadline)
        } label: {
            Label("详细信息", systemImage: "info.circle")
        }
        .accessibilityIdentifier("preview-metadata")
    }

    private var libraryTagControls: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Menu {
                    ForEach(model.tags) { tag in
                        Button {
                            model.libraryActionTagID = tag.id
                            UISelectionFeedbackGenerator().selectionChanged()
                        } label: {
                            Label(
                                tag.displayName,
                                systemImage: tag.id == model.libraryActionTagID
                                    ? "checkmark"
                                    : "tag"
                            )
                        }
                    }
                } label: {
                    Label(selectedPreviewTagTitle, systemImage: "tag")
                        .lineLimit(1)
                }
                .disabled(model.tags.isEmpty)
                .accessibilityIdentifier("preview-tag-picker")

                Spacer()

                if let decision = selectedPreviewTagDecision {
                    Label(
                        inspectorTagTitle(decision),
                        systemImage: inspectorTagIcon(decision)
                    )
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(inspectorTagColor(decision))
                } else {
                    Text(model.previewDetail == nil ? "正在读取状态" : "未决定")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if model.latestUndoID != nil {
                    Button {
                        Task { await model.undoLatestTagDecision() }
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                    }
                    .disabled(!model.canSendCommands || model.isBusy)
                    .accessibilityLabel("撤销最近标签操作")
                    .accessibilityIdentifier("preview-tag-undo")
                }
            }
            .padding(.horizontal)
            .padding(.top, 8)

            if !model.canSendCommands {
                Label("当前不是实时连接，标签操作已锁定。", systemImage: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
            }

            if let message = model.statusMessage, !message.isEmpty {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .lineLimit(2)
                    .padding(.horizontal)
            }

            RemoteDecisionBar(
                isDisabled: !model.canSendCommands
                    || model.isBusy
                    || model.libraryActionTagID == nil,
                accept: { applySelectedTag(.accept) },
                reject: { applySelectedTag(.reject) },
                clear: { applySelectedTag(.clear) }
            )
            .padding(.top, -6)
        }
        .accessibilityIdentifier("library-preview-tag-controls")
    }

    private var currentPreviewMediaKind: RemoteAssetMediaKind? {
        if let detail = model.previewDetail, detail.assetID == currentAssetID { return detail.resolvedMediaKind }
        return model.assets.first(where: { $0.id == currentAssetID })?.resolvedMediaKind
            ?? (target.context == .review ? model.reviewMediaKind : nil)
    }

    @ViewBuilder
    private var preview: some View {
        if currentPreviewMediaKind == .video {
            RemoteVideoPreviewView(playback: model.videoPlayback, message: model.videoPreviewMessage) {
                Task { await model.loadPreview(assetID: currentAssetID, mediaKindHint: currentPreviewMediaKind) }
            }
            .frame(minHeight: 280, maxHeight: 520)
        } else if model.previewDetail?.assetID == currentAssetID,
                  model.previewDetail?.resolvedMediaKind == nil {
            ContentUnavailableView("无法识别媒体类型", systemImage: "questionmark.video",
                                   description: Text("请刷新目录或升级 Mac Host 后重试。"))
        } else if model.isLoadingPreview {
            RoundedRectangle(cornerRadius: 16)
                .fill(.secondary.opacity(0.12))
                .aspectRatio(4 / 3, contentMode: .fit)
                .overlay { ProgressView("正在载入预览…") }
        } else if let data = model.previewData, let image = UIImage(data: data) {
            RemoteZoomableImageView(
                image: image,
                assetID: currentAssetID,
                isZoomed: $isPreviewZoomed,
                horizontalSwipeEnabled: target.context == .library
                    ? !isPreviewZoomed
                    : !reviewControlsDisabled,
                onHorizontalDragChanged: handleNativeHorizontalDragChanged,
                onHorizontalDragEnded: handleNativeHorizontalDragEnded
            )
                .aspectRatio(
                    max(0.58, min(1.85, image.size.width / max(image.size.height, 1))),
                    contentMode: .fit
                )
                .frame(minHeight: 280, maxHeight: 520)
                .background(.black, in: RoundedRectangle(cornerRadius: 16))
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .overlay(alignment: .topTrailing) {
                    Label(
                        isPreviewZoomed ? "已放大 · 双击还原" : "双击或捏合缩放",
                        systemImage: isPreviewZoomed
                            ? "arrow.down.right.and.arrow.up.left"
                            : "plus.magnifyingglass"
                    )
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.58), in: Capsule())
                    .padding(8)
                    .allowsHitTesting(false)
                }
                .overlay {
                    if let reviewDragAction {
                        Label(
                            reviewDragAction == .accept ? "接受" : "拒绝",
                            systemImage: reviewDragAction == .accept
                                ? "checkmark.circle.fill"
                                : "xmark.circle.fill"
                        )
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(
                            reviewDragAction == .accept
                                ? Color.green.opacity(0.88)
                                : Color.red.opacity(0.88),
                            in: Capsule()
                        )
                        .frame(
                            maxWidth: .infinity,
                            maxHeight: .infinity,
                            alignment: reviewDragAction == .accept ? .topLeading : .topTrailing
                        )
                        .padding(16)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                }
                .offset(x: target.context == .review ? reviewDragOffset : 0)
                .rotationEffect(
                    .degrees(target.context == .review ? Double(reviewDragOffset / 36) : 0)
                )
                .accessibilityIdentifier(
                    target.context == .review ? "review-session-preview" : "library-preview"
                )
        } else {
            ContentUnavailableView(
                "无法载入预览",
                systemImage: "photo.badge.exclamationmark",
                description: Text(model.statusMessage ?? "请确认 Mac Host 可访问此项目。")
            )
            .frame(minHeight: 260)
        }
    }

    private var reviewCompletionCard: some View {
        ContentUnavailableView {
            Label("当前队列已处理完", systemImage: "checkmark.seal.fill")
        } description: {
            Text("审核结果已由 Mac Host 确认。可以撤销上一步，或完成后返回审核总览。")
        } actions: {
            Button("返回审核队列") { dismiss() }
                .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, minHeight: 420)
        .accessibilityIdentifier("review-session-complete")
    }

    private var reviewSessionControls: some View {
        VStack(spacing: 9) {
            HStack(spacing: 10) {
                Label("连续审核", systemImage: "rectangle.stack.badge.play")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if reviewCompleted {
                    Text("已完成")
                } else if let currentIndex {
                    Text("第 \(currentIndex + 1) / \(reviewAssetIDs.count) 项")
                } else {
                    Text("同步队列中")
                }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("review-session-progress")

            if isReviewActionInFlight {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在等待 Mac Host 确认…")
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            } else if !reviewCompleted {
                Text("右滑接受 · 左滑拒绝 · 放大时手势自动锁定")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let message = model.statusMessage, !message.isEmpty {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .lineLimit(2)
            }

            HStack(spacing: 10) {
                Button {
                    submitReview(.reject)
                } label: {
                    Label("拒绝", systemImage: "xmark")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .accessibilityIdentifier("review-session-reject")

                Button {
                    skipReviewItem()
                } label: {
                    Label("跳过", systemImage: "forward.end")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("review-session-skip")

                Button {
                    submitReview(.accept)
                } label: {
                    Label("接受", systemImage: "checkmark")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .accessibilityIdentifier("review-session-accept")
            }
            .disabled(reviewControlsDisabled)

            HStack {
                Button {
                    submitReview(.clear)
                } label: {
                    Label("清除当前决定", systemImage: "eraser")
                }
                .disabled(reviewControlsDisabled || !model.canSendCommands)

                Spacer()

                Button {
                    undoLastReviewDecision()
                } label: {
                    Label("撤销上一步", systemImage: "arrow.uturn.backward")
                }
                .disabled(
                    isReviewActionInFlight
                        || !model.canSendCommands
                        || lastReviewDecision == nil
                )
                .accessibilityIdentifier("review-session-undo")
            }
            .font(.footnote.weight(.semibold))
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
    }

    private var reviewControlsDisabled: Bool {
        reviewCompleted
            || isPreviewZoomed
            || isReviewActionInFlight
            || model.isBusy
            || (!model.canSendCommands && !model.canQueueReview)
    }

    private var reviewAssetIDs: [UUID] {
        model.reviewItems.map(\.assetID)
    }

    private var previewAssetIDs: [UUID] {
        switch target.context {
        case .library:
            model.assets.map(\.id)
        case .review:
            model.reviewItems.map(\.assetID)
        }
    }

    private var adjacentPreviewAssetIDs: [UUID] {
        guard let currentIndex else { return [] }
        var ids: [UUID] = []
        if previewAssetIDs.indices.contains(currentIndex - 1) {
            ids.append(previewAssetIDs[currentIndex - 1])
        }
        if previewAssetIDs.indices.contains(currentIndex + 1) {
            ids.append(previewAssetIDs[currentIndex + 1])
        }
        return ids
    }

    private var selectedPreviewTagTitle: String {
        guard let tagID = model.libraryActionTagID else { return "选择操作标签" }
        return model.tags.first(where: { $0.id == tagID })?.displayName ?? "选择操作标签"
    }

    private var selectedPreviewTagDecision: RemoteInspectorTagDecision? {
        guard let tagID = model.libraryActionTagID else { return nil }
        return model.previewDetail?.tags.first(where: { $0.tagID == tagID })?.decision
    }

    private var currentIndex: Int? {
        previewAssetIDs.firstIndex(of: currentAssetID)
    }

    private var currentTitle: String {
        if let detail = model.previewDetail, detail.assetID == currentAssetID {
            return detail.fileName ?? "预览"
        }
        switch target.context {
        case .library:
            return model.assets.first(where: { $0.id == currentAssetID })?.fileName ?? "预览"
        case .review:
            return model.reviewItems.first(where: { $0.assetID == currentAssetID })?.fileName ?? "预览"
        }
    }

    private func navigate(by offset: Int) {
        guard !isPreviewZoomed else { return }
        guard let currentIndex else { return }
        let nextIndex = currentIndex + offset
        guard previewAssetIDs.indices.contains(nextIndex) else { return }
        selectLibraryAsset(previewAssetIDs[nextIndex])
    }

    private func selectLibraryAsset(_ assetID: UUID) {
        guard !isPreviewZoomed, assetID != currentAssetID else { return }
        currentAssetID = assetID
        UISelectionFeedbackGenerator().selectionChanged()
    }

    private func handleNativeHorizontalDragChanged(_ width: CGFloat) {
        guard target.context == .review else { return }
        guard !reviewControlsDisabled else { return }
        reviewDragOffset = min(190, max(-190, width))
        let nextAction = reviewAction(for: width)
        if nextAction != reviewDragAction {
            reviewDragAction = nextAction
            if nextAction != nil {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
        }
    }

    private func reviewAction(for width: CGFloat) -> RemoteReviewDecisionAction? {
        if width >= 88 { return .accept }
        if width <= -88 { return .reject }
        return nil
    }

    private func handleNativeHorizontalDragEnded(_ width: CGFloat) {
        if target.context == .library {
            if width < -60 {
                navigate(by: 1)
            } else if width > 60 {
                navigate(by: -1)
            }
            return
        }

        let action = reviewAction(for: width)
        withAnimation(motion.presentation) {
            reviewDragOffset = 0
            reviewDragAction = nil
        }
        if let action, !reviewControlsDisabled {
            submitReview(action)
        }
    }

    private func submitReview(_ action: RemoteReviewDecisionAction) {
        guard !reviewControlsDisabled else { return }
        let decidedAssetID = currentAssetID
        let preferredNextAssetID = nextReviewAssetID(after: decidedAssetID)
        reviewActionGeneration &+= 1
        let generation = reviewActionGeneration
        isReviewActionInFlight = true

        Task {
            let succeeded = await model.applyReviewDecision(
                action,
                assetIDs: [decidedAssetID]
            )
            guard generation == reviewActionGeneration,
                  decidedAssetID == currentAssetID
            else { return }
            isReviewActionInFlight = false
            if succeeded {
                if let undoID = model.latestUndoID {
                    lastReviewDecision = RemoteReviewDecisionRecord(
                        assetID: decidedAssetID,
                        undoID: undoID
                    )
                } else {
                    lastReviewDecision = nil
                }
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                advanceAfterReviewMutation(preferredNextAssetID: preferredNextAssetID)
            } else {
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                reconcileReviewQueue(reviewAssetIDs)
            }
        }
    }

    private func skipReviewItem() {
        guard !reviewControlsDisabled else { return }
        guard let index = reviewAssetIDs.firstIndex(of: currentAssetID) else {
            reconcileReviewQueue(reviewAssetIDs)
            return
        }
        if reviewAssetIDs.indices.contains(index + 1) {
            moveToReviewAsset(reviewAssetIDs[index + 1])
            UISelectionFeedbackGenerator().selectionChanged()
            return
        }

        guard let item = model.reviewItems.first(where: { $0.assetID == currentAssetID }),
              model.reviewNextCursor != nil
        else {
            if let first = reviewAssetIDs.first, first != currentAssetID {
                moveToReviewAsset(first)
                UISelectionFeedbackGenerator().selectionChanged()
            } else {
                model.statusMessage = "当前没有更多待审核项目"
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
            }
            return
        }

        reviewActionGeneration &+= 1
        let generation = reviewActionGeneration
        isReviewActionInFlight = true
        Task {
            await model.loadMoreReviewIfNeeded(current: item)
            guard generation == reviewActionGeneration,
                  currentAssetID == item.assetID
            else { return }
            isReviewActionInFlight = false
            if let next = nextReviewAssetID(after: item.assetID) {
                moveToReviewAsset(next)
                UISelectionFeedbackGenerator().selectionChanged()
            } else {
                model.statusMessage = "Host 没有返回更多待审核项目"
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
            }
        }
    }

    private func undoLastReviewDecision() {
        guard !isReviewActionInFlight,
              model.canSendCommands,
              let decision = lastReviewDecision
        else { return }
        reviewActionGeneration &+= 1
        let generation = reviewActionGeneration
        isReviewActionInFlight = true
        Task {
            let succeeded = await model.undoLatestTagDecision(
                expectedUndoID: decision.undoID
            )
            guard generation == reviewActionGeneration else { return }
            isReviewActionInFlight = false
            if succeeded {
                lastReviewDecision = nil
                reviewCompleted = false
                let restoredAssetID: UUID?
                if reviewAssetIDs.contains(decision.assetID) {
                    restoredAssetID = decision.assetID
                } else if let first = reviewAssetIDs.first {
                    restoredAssetID = first
                } else {
                    restoredAssetID = nil
                }
                if let restoredAssetID {
                    currentAssetID = restoredAssetID
                    await model.loadPreview(assetID: restoredAssetID)
                }
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            } else {
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            }
        }
    }

    private func nextReviewAssetID(after assetID: UUID) -> UUID? {
        guard let index = reviewAssetIDs.firstIndex(of: assetID),
              reviewAssetIDs.indices.contains(index + 1)
        else { return nil }
        return reviewAssetIDs[index + 1]
    }

    private func advanceAfterReviewMutation(preferredNextAssetID: UUID?) {
        if let preferredNextAssetID, reviewAssetIDs.contains(preferredNextAssetID) {
            moveToReviewAsset(preferredNextAssetID)
        } else if let first = reviewAssetIDs.first {
            moveToReviewAsset(first)
        } else {
            reviewActionGeneration &+= 1
            reviewCompleted = true
            model.resetPreview()
        }
    }

    private func moveToReviewAsset(_ assetID: UUID) {
        reviewActionGeneration &+= 1
        reviewCompleted = false
        reviewDragOffset = 0
        reviewDragAction = nil
        currentAssetID = assetID
    }

    private func reconcileReviewQueue(_ nextIDs: [UUID]) {
        guard target.context == .review, !isReviewActionInFlight else { return }
        if nextIDs.isEmpty {
            reviewActionGeneration &+= 1
            reviewCompleted = true
            model.resetPreview()
        } else if reviewCompleted || !nextIDs.contains(currentAssetID) {
            moveToReviewAsset(nextIDs[0])
        }
    }

    private func applyTag(_ action: RemoteTagDecisionAction, tagID: UUID) {
        Task {
            let succeeded = await model.applyTagDecision(
                action,
                tagID: tagID,
                assetIDs: [currentAssetID]
            )
            UINotificationFeedbackGenerator().notificationOccurred(
                succeeded ? .success : .error
            )
        }
    }

    private func applySelectedTag(_ action: RemoteTagDecisionAction) {
        guard let tagID = model.libraryActionTagID else {
            model.statusMessage = "请先选择标签"
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            return
        }
        applyTag(action, tagID: tagID)
    }

}

private struct RemoteZoomableImageView: UIViewRepresentable {
    let image: UIImage
    let assetID: UUID
    @Binding var isZoomed: Bool
    let horizontalSwipeEnabled: Bool
    let onHorizontalDragChanged: (CGFloat) -> Void
    let onHorizontalDragEnded: (CGFloat) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UIScrollView {
        let scrollView = UIScrollView()
        scrollView.backgroundColor = .black
        scrollView.minimumZoomScale = 1
        scrollView.maximumZoomScale = 5
        scrollView.zoomScale = 1
        scrollView.bouncesZoom = true
        scrollView.decelerationRate = .fast
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.delegate = context.coordinator

        let imageView = context.coordinator.imageView
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.contentMode = .scaleAspectFit
        imageView.clipsToBounds = true
        imageView.image = image
        scrollView.addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            imageView.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),
            imageView.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor),
        ])

        let doubleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleDoubleTap(_:))
        )
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)
        context.coordinator.installHorizontalPan(on: scrollView)
        context.coordinator.representedAssetID = assetID
        return scrollView
    }

    func updateUIView(_ scrollView: UIScrollView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.setHorizontalPanEnabled(horizontalSwipeEnabled)
        context.coordinator.imageView.image = image
        guard context.coordinator.representedAssetID != assetID else { return }
        context.coordinator.representedAssetID = assetID
        scrollView.setZoomScale(scrollView.minimumZoomScale, animated: false)
        context.coordinator.reportZoomState(false)
    }

    @MainActor
    final class Coordinator: NSObject, UIScrollViewDelegate, UIGestureRecognizerDelegate {
        var parent: RemoteZoomableImageView
        let imageView = UIImageView()
        var representedAssetID: UUID?
        private var lastReportedZoomState = false
        private weak var horizontalPan: UIPanGestureRecognizer?

        init(parent: RemoteZoomableImageView) {
            self.parent = parent
        }

        func viewForZooming(in _: UIScrollView) -> UIView? {
            imageView
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            centerContent(in: scrollView)
            reportZoomState(scrollView.zoomScale > scrollView.minimumZoomScale + 0.01)
        }

        func installHorizontalPan(on scrollView: UIScrollView) {
            let recognizer = UIPanGestureRecognizer(
                target: self,
                action: #selector(handleHorizontalPan(_:))
            )
            recognizer.cancelsTouchesInView = false
            recognizer.delegate = self
            recognizer.isEnabled = parent.horizontalSwipeEnabled
            scrollView.addGestureRecognizer(recognizer)
            horizontalPan = recognizer
        }

        func setHorizontalPanEnabled(_ enabled: Bool) {
            horizontalPan?.isEnabled = enabled
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            gestureRecognizer === horizontalPan || otherGestureRecognizer === horizontalPan
        }

        @objc
        func handleHorizontalPan(_ recognizer: UIPanGestureRecognizer) {
            if recognizer.state == .cancelled || recognizer.state == .failed {
                parent.onHorizontalDragEnded(0)
                return
            }
            guard let scrollView = recognizer.view as? UIScrollView else { return }
            if !parent.horizontalSwipeEnabled || scrollView.zoomScale > scrollView.minimumZoomScale + 0.01 {
                if recognizer.state == .ended { parent.onHorizontalDragEnded(0) }
                return
            }
            let translation = recognizer.translation(in: scrollView)
            guard abs(translation.x) > abs(translation.y) * 1.15 else {
                if recognizer.state == .ended
                    || recognizer.state == .cancelled
                    || recognizer.state == .failed
                {
                    parent.onHorizontalDragEnded(0)
                }
                return
            }
            let width = translation.x
            switch recognizer.state {
            case .began, .changed:
                parent.onHorizontalDragChanged(width)
            case .ended:
                parent.onHorizontalDragEnded(width)
            case .cancelled, .failed:
                break
            case .possible:
                break
            @unknown default:
                parent.onHorizontalDragEnded(0)
            }
        }

        @objc
        func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
            guard let scrollView = recognizer.view as? UIScrollView else { return }
            if scrollView.zoomScale > scrollView.minimumZoomScale + 0.01 {
                scrollView.setZoomScale(scrollView.minimumZoomScale, animated: !UIAccessibility.isReduceMotionEnabled)
                return
            }

            let targetScale = min(2.5, scrollView.maximumZoomScale)
            let point = recognizer.location(in: imageView)
            let width = scrollView.bounds.width / targetScale
            let height = scrollView.bounds.height / targetScale
            scrollView.zoom(
                to: CGRect(
                    x: point.x - width / 2,
                    y: point.y - height / 2,
                    width: width,
                    height: height
                ),
                animated: !UIAccessibility.isReduceMotionEnabled
            )
        }

        func reportZoomState(_ zoomed: Bool) {
            guard lastReportedZoomState != zoomed else { return }
            lastReportedZoomState = zoomed
            DispatchQueue.main.async { [weak self] in
                self?.parent.isZoomed = zoomed
            }
        }

        private func centerContent(in scrollView: UIScrollView) {
            let horizontalInset = max(0, (scrollView.bounds.width - scrollView.contentSize.width) / 2)
            let verticalInset = max(0, (scrollView.bounds.height - scrollView.contentSize.height) / 2)
            scrollView.contentInset = UIEdgeInsets(
                top: verticalInset,
                left: horizontalInset,
                bottom: verticalInset,
                right: horizontalInset
            )
        }
    }
}

private struct RemoteDecisionBar: View {
    let isDisabled: Bool
    var clearDisabled = false
    let accept: () -> Void
    let reject: () -> Void
    let clear: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button(action: accept) {
                Label("接受", systemImage: "checkmark")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.green)

            Button(action: reject) {
                Label("拒绝", systemImage: "xmark")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)

            Button(action: clear) {
                Label("清除", systemImage: "arrow.uturn.backward")
                    .frame(maxWidth: .infinity)
            }
            .disabled(clearDisabled)
            .buttonStyle(.bordered)
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .disabled(isDisabled)
    }
}

private struct RemoteThumbnailView: View {
    let data: Data?
    let placeholder: String
    let isSelected: Bool

    var body: some View {
        Color.secondary.opacity(0.14)
        .aspectRatio(1, contentMode: .fit)
        .overlay {
            if let data, let image = UIImage(data: data) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Text(placeholder)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .padding(6)
            }
        }
        .clipped()
        .contentShape(Rectangle())
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .stroke(isSelected ? Color.accentColor : Color.clear, lineWidth: 3)
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

private struct RemoteStatusBanner: View {
    let message: String?
    let undo: (() -> Void)?

    init(message: String?, undo: (() -> Void)? = nil) {
        self.message = message
        self.undo = undo
    }

    var body: some View {
        if let message, !message.isEmpty {
            HStack(spacing: 10) {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let undo {
                    Button("撤销", action: undo)
                        .font(.footnote.weight(.semibold))
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 6)
            .background(.bar)
        }
    }
}

private enum RemoteTagNameOperation {
    case createGroup
    case renameTag(RemoteTagSummary)
    case renameGroup(RemoteTagGroupSummary)

    var title: String {
        switch self {
        case .createGroup: "新建标签分组"
        case .renameTag: "重命名标签"
        case .renameGroup: "重命名标签分组"
        }
    }

    var message: String {
        switch self {
        case .createGroup: "分组将在 Mac Host 的权威标签库中创建。"
        case .renameTag: "新名称会同步用于图库筛选和审核。"
        case .renameGroup: "新名称会同步到所有 Companion。"
        }
    }

    var confirmTitle: String {
        switch self {
        case .createGroup: "创建"
        case .renameTag, .renameGroup: "保存"
        }
    }

    var initialName: String {
        switch self {
        case .createGroup: ""
        case let .renameTag(tag): tag.displayName
        case let .renameGroup(group): group.displayName
        }
    }
}

private struct RemoteReviewDecisionRecord {
    let assetID: UUID
    let undoID: UUID
}

private struct RemotePreviewTarget: Identifiable {
    enum Context {
        case library
        case review
    }

    let assetID: UUID
    let title: String?
    let context: Context
    var id: UUID { assetID }
}

@MainActor
private struct PairingQRCodeScannerView: UIViewControllerRepresentable {
    let onPayload: (String) -> Void
    let onError: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPayload: onPayload, onError: onError)
    }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false,
            isPinchToZoomEnabled: true,
            isGuidanceEnabled: true,
            isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        do {
            try scanner.startScanning()
        } catch {
            onError(error.localizedDescription)
        }
        return scanner
    }

    func updateUIViewController(_ uiViewController: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(
        _ uiViewController: DataScannerViewController,
        coordinator: Coordinator
    ) {
        uiViewController.stopScanning()
    }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private let onPayload: (String) -> Void
        private let onError: (String) -> Void
        private var didFinish = false

        init(onPayload: @escaping (String) -> Void, onError: @escaping (String) -> Void) {
            self.onPayload = onPayload
            self.onError = onError
        }

        func dataScanner(
            _ dataScanner: DataScannerViewController,
            didAdd addedItems: [RecognizedItem],
            allItems: [RecognizedItem]
        ) {
            guard !didFinish else { return }
            for item in addedItems {
                guard case let .barcode(barcode) = item,
                      let payload = barcode.payloadStringValue,
                      !payload.isEmpty
                else { continue }
                didFinish = true
                dataScanner.stopScanning()
                onPayload(payload)
                return
            }
        }

        func dataScanner(
            _ dataScanner: DataScannerViewController,
            becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable
        ) {
            onError(String(describing: error))
        }
    }
}

private struct PairingJSONTextEditor: UIViewRepresentable {
    @Binding var text: String

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    func makeUIView(context: Context) -> UITextView {
        let textView = UITextView()
        textView.delegate = context.coordinator
        textView.font = .monospacedSystemFont(ofSize: UIFont.preferredFont(
            forTextStyle: .footnote
        ).pointSize, weight: .regular)
        textView.adjustsFontForContentSizeCategory = true
        textView.backgroundColor = .clear
        textView.keyboardType = .asciiCapable
        textView.autocapitalizationType = .none
        textView.autocorrectionType = .no
        textView.spellCheckingType = .no
        textView.smartQuotesType = .no
        textView.smartDashesType = .no
        textView.smartInsertDeleteType = .no
        textView.keyboardDismissMode = .interactive
        textView.textContainerInset = UIEdgeInsets(top: 8, left: 4, bottom: 8, right: 4)
        return textView
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        if textView.text != text {
            textView.text = text
        }
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        private let text: Binding<String>

        init(text: Binding<String>) {
            self.text = text
        }

        func textViewDidChange(_ textView: UITextView) {
            text.wrappedValue = textView.text
        }
    }
}

private extension View {
    func textInputAutapitalizationNever() -> some View {
        textInputAutocapitalization(.never)
            .autocorrectionDisabled()
    }
}

private enum RemoteCompanionTab: Hashable {
    case library
    case review
    case tags
    case jobs
    case host
}

private enum RemoteLibraryGridDensity: String, CaseIterable, Identifiable {
    case comfortable
    case standard
    case compact

    var id: String { rawValue }

    var title: String {
        switch self {
        case .comfortable: "大图"
        case .standard: "标准"
        case .compact: "紧凑"
        }
    }

    var systemImage: String {
        switch self {
        case .comfortable: "square.grid.2x2"
        case .standard: "square.grid.3x3"
        case .compact: "square.grid.4x3.fill"
        }
    }

    var minimumCellWidth: CGFloat {
        switch self {
        case .comfortable: 154
        case .standard: 108
        case .compact: 78
        }
    }

    var maximumCellWidth: CGFloat {
        switch self {
        case .comfortable: 240
        case .standard: 180
        case .compact: 132
        }
    }

    var denser: Self? {
        switch self {
        case .comfortable: .standard
        case .standard: .compact
        case .compact: nil
        }
    }

    var lessDense: Self? {
        switch self {
        case .comfortable: nil
        case .standard: .comfortable
        case .compact: .standard
        }
    }
}

private func librarySortTitle(_ sort: RemoteAssetSort) -> String {
    switch sort {
    case .fileNameAscending: "文件名"
    case .newest: "最新"
    case .oldest: "最早"
    case .embeddedTimeNewest: "拍摄时间最新"
    case .embeddedTimeOldest: "拍摄时间最早"
    case .fileModifiedNewest: "文件修改最新"
    case .fileModifiedOldest: "文件修改最早"
    case .durationShortest: "时长最短"
    case .durationLongest: "时长最长"
    case .fileSizeSmallest: "文件最小"
    case .fileSizeLargest: "文件最大"
    }
}

private func sourceKindTitle(_ kind: RemoteSourceKind) -> String {
    switch kind {
    case .folder: "文件夹"
    case .photos: "Apple Photos"
    }
}

private func sourceSystemImage(_ kind: RemoteSourceKind) -> String {
    switch kind {
    case .folder: "folder"
    case .photos: "photo.stack"
    }
}

private func sourceStateTitle(_ state: RemoteSourceState) -> String {
    switch state {
    case .active: "可用"
    case .disabled: "已停用"
    case .unavailable: "不可用"
    case .authorizationRequired: "需要授权"
    }
}

private func sourceStateColor(_ state: RemoteSourceState) -> Color {
    switch state {
    case .active: .green
    case .disabled: .secondary
    case .unavailable: .red
    case .authorizationRequired: .orange
    }
}

private func remoteCapabilityTitle(_ capability: RemoteCapability) -> String {
    switch capability {
    case .sources: "来源状态"
    case .tags: "标签库"
    case .assetPages: "图库分页"
    case .folderHierarchy: "文件夹层级"
    case .assetDetail: "资产详情"
    case .assetLocalSuggestions: "本机资产建议"
    case .cloudPreviewLifecycle: "云端预览恢复"
    case .thumbnails: "缩略图"
    case .previews: "高清预览"
    case .favorites: "收藏"
    case .tagDecisions: "标签决定"
    case .tagSelection: "选择集标签统计"
    case .reviewQueue: "审核队列"
    case .reviewDecisions: "审核决定"
    case .librarySuggestions: "图库建议"
    case .trainingActivities: "训练活动"
    case .librarySlimming: "图库瘦身"
    case .sourceManagement: "来源管理"
    case .generalSettings: "通用设置"
    case .workspaceNotices: "工作区通知"
    case .jobs: "后台任务"
    case .pairing: "安全配对"
    case .events: "实时事件"
    case .localLibrarySnapshot: "本机图库目录同步"
    case .localLibraryTagOperations: "本机图库标签提交"
    case .localLibraryTagChanges: "共享标签变化回传"
    case .localLibraryCollectionRename: "共享集合改名"
    case .localLibraryCollectionMembership: "本机图库集合成员提交"
    case .localLibraryCollectionChanges: "共享集合成员变化回传"
    case .localLibraryFavoriteTarget: "本机图库收藏目标提交"
    case .localLibraryFavoriteChanges: "共享收藏目标变化回传"
    case .migrationTransfer: "分片归档接收"
    case .migrationResourceVerification: "归档资源独立校验"
    }
}

private func reviewOriginTitle(_ origin: RemoteReviewSuggestionOrigin) -> String {
    switch origin {
    case .featurePrint: "相似特征"
    case .standardModel: "标准模型"
    case .personalModel: "个人模型"
    case .personalAdamW: "增强个人模型"
    }
}

private func suggestionTaskStatusTitle(_ status: RemoteSuggestionTaskStatus) -> String {
    switch status {
    case .notReady: "样本不足"
    case .ready: "可生成"
    case .waiting: "等待中"
    case .running: "生成中"
    case .paused: "已暂停"
    case .retryableFailure: "可重试"
    case .completed: "已完成"
    case .terminalFailure: "失败"
    case .cancelled: "已取消"
    }
}

private func suggestionTaskStatusColor(_ status: RemoteSuggestionTaskStatus) -> Color {
    switch status {
    case .running: .blue
    case .completed: .green
    case .retryableFailure, .terminalFailure: .red
    case .paused, .ready: .orange
    case .notReady, .waiting, .cancelled: .secondary
    }
}

private func jobKindTitle(_ kind: RemoteJobKind) -> String {
    switch kind {
    case .folderReconcile: "文件夹同步"
    case .photosReconcile: "Photos 同步"
    case .personalizationSuggestions: "个人建议"
    case .standardSuggestions: "标准建议"
    case .librarySlimmingAnalysis: "图库瘦身分析"
    case .librarySlimmingSourceIndex: "相似索引"
    case .background: "后台任务"
    case .other: "任务"
    }
}

private func jobKindIcon(_ kind: RemoteJobKind) -> String {
    switch kind {
    case .folderReconcile: "folder.badge.gearshape"
    case .photosReconcile: "photo.stack"
    case .personalizationSuggestions: "person.crop.circle.badge.checkmark"
    case .standardSuggestions: "sparkles"
    case .librarySlimmingAnalysis: "square.stack.3d.down.right"
    case .librarySlimmingSourceIndex: "point.3.connected.trianglepath.dotted"
    case .background: "gearshape.2"
    case .other: "bolt.horizontal.circle"
    }
}

private func jobStateTitle(_ state: RemoteJobState) -> String {
    switch state {
    case .pending: "等待中"
    case .running: "运行中"
    case .paused: "已暂停"
    case .retryableFailed: "可重试"
    case .completed: "已完成"
    case .terminalFailed: "失败"
    case .cancelled: "已取消"
    }
}

private func jobStateColor(_ state: RemoteJobState) -> Color {
    switch state {
    case .running: .blue
    case .completed: .green
    case .retryableFailed, .terminalFailed: .red
    case .paused: .orange
    case .pending, .cancelled: .secondary
    }
}

private func jobActionTitle(_ action: RemoteJobAction) -> String {
    switch action {
    case .pause: "暂停"
    case .resume: "继续"
    case .cancel: "取消"
    }
}

private func availabilityTitle(_ availability: RemoteAssetAvailability) -> String {
    switch availability {
    case .available: "可用"
    case .missing: "缺失"
    case .unreadable: "不可读取"
    case .unsupported: "不支持"
    }
}

private func remoteAssetDateTitle(_ milliseconds: Int64) -> String {
    Date(timeIntervalSince1970: Double(milliseconds) / 1_000)
        .formatted(date: .abbreviated, time: .shortened)
}

private func inspectorTagTitle(_ decision: RemoteInspectorTagDecision) -> String {
    switch decision {
    case .unknown: "未决定"
    case .accepted: "已接受"
    case .rejected: "已拒绝"
    }
}

private func inspectorTagIcon(_ decision: RemoteInspectorTagDecision) -> String {
    switch decision {
    case .unknown: "circle"
    case .accepted: "checkmark.circle.fill"
    case .rejected: "xmark.circle.fill"
    }
}

private func inspectorTagColor(_ decision: RemoteInspectorTagDecision) -> Color {
    switch decision {
    case .unknown: .secondary
    case .accepted: .green
    case .rejected: .red
    }
}

struct USBPhoneConnectionSection: View {
    @ObservedObject var model: RemoteCompanionModel
    @State private var replacementConsent: ImageAllUSBPairingConsent?
    @State private var isReplacementPresented = false
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(model.usbStatus, systemImage: "cable.connector").font(.footnote)
            if let offer = model.usbReauthorization?.offer ?? model.usbPendingOffer {
                Text("请求连接：\(offer.hostDisplayName)")
                Text("Mac ID：\(offer.hostID.uuidString)").font(.caption).textSelection(.enabled)
                Text("证书指纹：\(offer.certificateFingerprintSHA256)")
                    .font(.caption).textSelection(.enabled)
                Text("请在 \(Date(timeIntervalSince1970: Double(offer.expiresAtMs) / 1000).formatted(date: .omitted, time: .standard)) 前确认；过期后在 Mac 重新发起连接。")
                    .font(.caption).foregroundStyle(.secondary)
                if let consent = model.usbReauthorization {
                    Text("这台 Mac 拒绝了旧凭据。请与 Mac“设置 → 设备与导入”中的身份核对，再确认重新配对。")
                        .font(.caption).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 8) {
                        Button("重新配对这台 Mac", systemImage: "checkmark.shield") { Task { await model.reauthorizeUSB(confirming: consent) } }
                            .buttonStyle(.borderedProminent)
                        Button("取消") { model.dismissUSBReauthorization() }
                    }
                    .disabled(model.isBusy)
                } else {
                    if model.usbPairingConflict != nil {
                        Text("旧配对 Mac ID：\(model.savedPairingHostID)")
                            .font(.caption).textSelection(.enabled)
                        Text("旧配对指纹：\(model.savedPairingFingerprint)")
                            .font(.caption).textSelection(.enabled)
                        Text("请与 Mac“设置 → 设备与导入”中的身份核对。重新配对保留已选照片及本地整理信息，旧 Mac 需另行配对才能连接。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        if model.usbPairingConflict != nil {
                            Button("重新配对此 Mac…", systemImage: "arrow.triangle.2.circlepath") {
                                replacementConsent = .init(offer: offer, transportID: model.transportGeneration)
                                isReplacementPresented = true
                            }
                        } else {
                            Button("确认通过 USB 连接此 Mac", systemImage: "checkmark.shield") { model.approveUSB() }
                                .buttonStyle(.borderedProminent)
                        }
                        Button("拒绝") { model.rejectUSB() }
                    }
                }
            } else if !model.usbSelected {
                Button("开启 USB 有线连接", systemImage: "cable.connector") { model.enableUSB() }
                    .buttonStyle(.borderedProminent)
            } else {
                if model.isConnected {
                    Button("暂停 USB 自动连接", systemImage: "pause.circle") { model.rejectUSB() }
                } else {
                    Button("恢复自动连接", systemImage: "arrow.clockwise") { model.enableUSB() }
                        .buttonStyle(.borderedProminent)
                }
                Button("改用网络连接", systemImage: "wifi") { model.useNetworkConnection() }
            }
            Text("插线并打开双端 ImageAll，已配对 Mac 自动连接。首次连接需确认身份；连接后仍由你开始导入。")
                .font(.caption).foregroundStyle(.secondary)
        }
        // A Form row can activate every automatic-style button in the row.
        // Each action here must respond only to its own hit target.
        .buttonStyle(.bordered)
        .controlSize(.large)
        .alert("清除旧配对并连接此 Mac？", isPresented: $isReplacementPresented, presenting: replacementConsent) { consent in
            Button("清除旧配对并连接") {
                model.replaceUSBPairing(confirming: consent)
            }
            Button("取消", role: .cancel) {}
        } message: { consent in
            Text("将与 \(consent.offer.hostDisplayName) 建立新配对。请先核对 Mac ID 和证书指纹。此操作只清除本机旧连接凭据，保留已选照片和本地整理信息。")
        }
    }
}

#if DEBUG && targetEnvironment(simulator)
import ImageAllLocalLibrary
/// Runs the normal review UI against the loopback XCTest host on a fresh simulator.
struct PairedReviewProbeView: View {
    @State private var session: (RemoteCompanionModel, LocalLibraryModel)?
    @State private var step = "启动"

    var body: some View {
        Group {
            if let session {
                ImageAllMobileRootView(model: session.0, localModel: session.1)
            } else { Text(step) }
        }
        .task { await run() }
    }

    private func readCode(_ url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        try FileManager.default.removeItem(at: url)
        // Core Image can decode this still on a simulator without a Vision inference device.
        let context = CIContext(options: [.useSoftwareRenderer: true])
        guard let image = CIImage(data: data),
              let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: context,
                                        options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]),
              let codes = detector.features(in: image) as? [CIQRCodeFeature], codes.count == 1,
              let payload = codes.first?.messageString else {
            throw LocalLibraryError.database("未在 Mac 配对窗口识别到唯一的二维码")
        }
        return payload
    }

    private func verifyPinRejection(_ offer: RemotePairingOffer) async throws {
        let wrongPin = String(repeating: "0", count: 64)
        let session = RemotePinnedURLSessionFactory.makeSession(certificateFingerprintSHA256: wrongPin, timeout: 3)
        defer { session.invalidateAndCancel() }
        guard let url = URL(string: "https://127.0.0.1:\(offer.listenPort)/") else { throw CancellationError() }
        do {
            _ = try await session.data(from: url)
            throw LocalLibraryError.database("错误指纹获得了 HTTP 响应")
        } catch let error as URLError where [.cancelled, .userCancelledAuthentication, .serverCertificateUntrusted,
                                              .secureConnectionFailed].contains(error.code) {
            return
        }
    }

    @MainActor
    private func run() async {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "--paired-review-probe"), index + 2 < args.count,
              let id = UUID(uuidString: args[index + 1]) else { return }
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "ImageAll-Review-" + id.uuidString
        else { return }
        let phase = args[index + 2]
        let suite = "imageall.review-pair." + id.uuidString
        let root = URL.documentsDirectory.appendingPathComponent(id.uuidString)
        guard let defaults = UserDefaults(suiteName: suite) else { return }
        defaults.set(false, forKey: "imageall.mobile.usbMode")
        let model = RemoteCompanionModel(defaults: defaults, credentialVault: .init(service: suite, account: "synthetic"))
        let local = LocalLibraryModel()
        model.isBrowsing = true // Supply only the loopback discovery result on this disposable simulator.
        func signal(_ name: String) throws { try Data().write(to: root.appendingPathComponent(name), options: .atomic) }
        func waitFor(_ label: String, attempts: Int = 320, _ condition: () -> Bool) async throws {
            step = label
            for _ in 0..<attempts {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw CancellationError()
        }
        do {
            if phase == "pair" {
                step = "配对"
                let frame = root.appendingPathComponent("camera.png")
                let secure = FileManager.default.fileExists(atPath: frame.path)
                step = secure ? "识别配对二维码" : "读取一次性 JSON"
                let payload = try secure ? readCode(frame) : String(
                    contentsOf: root.appendingPathComponent("offer.json"), encoding: .utf8)
                let offer = try RemotePairingPayloadDecoder.decode(payload)
                guard offer.hostID == id, offer.publicBaseURL == nil, offer.usesTLS == secure,
                      (19000...29000).contains(offer.listenPort) else { throw CancellationError() }
                model.discoveredHosts = [.init(name: offer.hostDisplayName, domain: "local.", host: "127.0.0.1",
                    port: offer.listenPort, protocolVersion: offer.protocolVersion, hostID: id)]
                if secure {
                    step = "验证 TLS 指纹"
                    try await verifyPinRejection(offer)
                    try signal("wrong-pin-rejected")
                    model.simulatedCameraPayload = payload
                } else {
                    model.pairingOfferJSON = payload
                }
                defaults.set(offer.certificateFingerprintSHA256, forKey: "expectedPin")
                session = (model, local)
                try signal("home")
                try await waitFor("加载建议") {
                    model.canSendCommands && model.reviewOverview?.tags.contains {
                        $0.displayName == "海边" && $0.canReview && $0.pendingSuggestionCount == 1
                    } == true
                }
                guard local.authorization == .notDetermined, model.capabilities?.usesTLS == secure,
                      model.savedPairingFingerprint == offer.certificateFingerprintSHA256,
                      let tag = model.tags.first(where: { $0.displayName == "海边" }),
                      model.hasStoredPairing, model.capabilities?.hostID == id else { throw CancellationError() }
                try signal("paired")
                try await waitFor("审核列表") {
                    model.reviewTagID == tag.id && model.reviewItems.count == 1 && !model.isBusy
                }
                let item = model.reviewItems[0]
                try await waitFor("打开预览") { model.previewDetail?.assetID == item.assetID && model.previewData != nil }
                guard item.fileName == "000-candidate.jpg", model.previewDetail?.assetID == item.assetID,
                      model.previewData.flatMap({ UIImage(data: $0) }) != nil else { throw CancellationError() }
                defaults.set(item.assetID.uuidString, forKey: "reviewCandidate")
                try signal("preview")
                try await waitFor("勾选") { model.selectedReviewAssetIDs == [item.assetID] && model.previewDetail == nil }
                try signal("loaded")
                try await waitFor("等待断线") { model.canQueueReview }
                step = "核对离线审核范围"
                model.reviewMediaKind = .video
                guard !model.canQueueReview else { throw CancellationError() }
                model.reviewMediaKind = .image
                try signal("disconnected")
                try await waitFor("界面暂存审核") {
                    model.offlineReviews.count == 1 && model.offlineReviews.first?.action == .accept
                        && model.reviewItems.isEmpty
                }
                try signal("queued")
            } else if phase == "restart" || phase == "conflict" {
                step = "重启并恢复配对"
                guard model.host == "127.0.0.1", model.hasStoredPairing else { throw CancellationError() }
                session = (model, local)
                try signal("reopened")
                if phase == "conflict" {
                    try await waitFor("Mac 决定冲突") {
                        model.canSendCommands && !model.sendingOfflineReviews && model.offlineReviews.count == 1
                            && model.offlineReviews.contains(where: { model.hasReviewConflict($0.id) })
                    }
                    let edit = model.offlineReviews[0]
                    guard edit.assetID.uuidString == defaults.string(forKey: "reviewCandidate"),
                          edit.hostID == id, edit.action == .accept else { throw CancellationError() }
                    try signal("conflict")
                    try await waitFor("移除冲突记录") { model.offlineReviews.isEmpty }
                    let store = RemoteReviewOutbox(directory: URL.applicationSupportDirectory
                        .appendingPathComponent("ImageAll/RemoteReview", isDirectory: true))
                    guard try store.load(host: id, device: edit.deviceID).isEmpty,
                          !model.hasReviewConflict(edit.id) else { throw CancellationError() }
                    try signal("discarded")
                    return
                }
                try await waitFor("恢复后自动同步") {
                    model.canSendCommands && model.offlineReviews.isEmpty && !model.sendingOfflineReviews
                }
                guard model.capabilities?.hostID == id,
                      let pin = defaults.string(forKey: "expectedPin"),
                      model.capabilities?.usesTLS == !pin.isEmpty, model.savedPairingFingerprint == pin,
                      let asset = model.assets.first(where: { $0.id.uuidString == defaults.string(forKey: "reviewCandidate") })
                else { throw CancellationError() }
                try signal("restored")
                try await waitFor("打开已确认照片") {
                    model.previewDetail?.assetID == asset.id && model.previewData != nil
                        && model.previewDetail?.tags.contains { $0.displayName == "海边" && $0.decision == .accepted } == true
                }
                let visibleImage = model.previewData
                try signal("applied")
                try await waitFor("当前详情接收 Mac 标签变化") {
                    model.previewDetail?.assetID == asset.id
                        && model.previewDetail?.tags.contains { $0.displayName == "海边" && $0.decision == .rejected } == true
                }
                guard model.previewData == visibleImage else { throw CancellationError() }
                try signal("received")

                step = "手机目录与预览"
                try await waitFor("本机照片载入") { local.authorization == .authorized && !local.assets.isEmpty }
                let photoID = try local.simulatorAssetID(run: id, video: false)
                let videoID = try local.simulatorAssetID(run: id, video: true)
                try Data(videoID.uuidString.utf8).write(to: root.appendingPathComponent("video"), options: .atomic)
                try Data(photoID.uuidString.utf8).write(to: root.appendingPathComponent("tile"), options: .atomic)
                try await waitFor("界面选片", attempts: 600) { local.sharedSelections.count == 2 }
                try await local.checkSimulatorDecision(assetID: photoID, videoID: videoID, expected: .accepted)
                try signal("selection")
                try await waitFor("手机标签回传", attempts: 750) {
                    FileManager.default.fileExists(atPath: root.appendingPathComponent("corrected").path)
                }
                try await local.checkSimulatorDecision(assetID: photoID, videoID: videoID, expected: .rejected)
                try signal("pulled")
            }
        } catch {
            let detail: String
            if case LocalLibraryError.database(let diagnosis) = error { detail = diagnosis }
            else { detail = error.localizedDescription }
            let reason = step + " · " + (model.statusMessage ?? "") + " · " + detail
                + " · HTTP \(model.isConnected) events \(model.canSendCommands) pending \(model.reviewOverview?.totalPendingSuggestionCount ?? -1)"
            try? Data(reason.utf8).write(to: root.appendingPathComponent("failure"), options: .atomic)
        }
    }
}
#endif
