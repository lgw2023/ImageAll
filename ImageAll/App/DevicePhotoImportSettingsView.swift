import GRDB
import AppKit
import Foundation
@preconcurrency import ImageCaptureCore
import SwiftUI
import ImageAllRemoteProtocol

@MainActor
final class USBPhotoImportLink: ObservableObject {
    static let shared = USBPhotoImportLink()
    @Published private(set) var devices: [ImageAllUSBDevice] = []
    @Published var selectedDeviceID: Int?
    @Published private(set) var status = "插线并打开手机 ImageAll，将自动连接"
    @Published private(set) var isConnecting = false
    @Published private(set) var isReady = false
    private var tunnel: ImageAllUSBMacTunnel?
    private var activeDevice: ImageAllUSBDevice?
    private var monitor: Task<Void, Never>?
    private var attemptID = UUID()
    private var pausedSerial: String?
    private var nextAttemptAt: TimeInterval = 0
    private var retryDelay: TimeInterval = 2

    /// App-owned, not Settings-owned: closing Settings must not stop discovery.
    func startAutomaticConnection() {
        guard monitor == nil else { return }
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh()
                let enabled = RemoteHostProcessHolder.isEnabled()
                let running = await RemoteHostProcessHolder.isRunning()
                if !enabled || !running {
                    if self.tunnel != nil || self.isConnecting { self.stopTransport() }
                    self.status = enabled ? "正在等待 Mac 连接服务…" : "连接已关闭"
                } else if self.devices.count == 1, self.tunnel == nil, !self.isConnecting,
                          self.pausedSerial == nil, ProcessInfo.processInfo.systemUptime >= self.nextAttemptAt {
                    self.selectedDeviceID = self.devices.first?.id
                    await self.connect(automatic: true)
                }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
    }

    func refresh() async {
        do {
            let found = try await Task.detached { try ImageAllUSBMux.devices() }.value
            if devices != found { devices = found }
            if let pausedSerial, !found.contains(where: { $0.serial == pausedSerial }) {
                self.pausedSerial = nil; nextAttemptAt = 0; retryDelay = 2
            }
            if let activeDevice, !found.contains(activeDevice) {
                stopTransport(); nextAttemptAt = 0; retryDelay = 2
                status = "USB 已断开；重新插线后自动连接"
            }
            if !found.contains(where: { $0.id == selectedDeviceID }) {
                selectedDeviceID = found.count == 1 ? found.first?.id : nil
            }
            if found.count > 1 && tunnel == nil {
                status = "检测到多台设备，请选择要连接的 iPhone"
            }
        } catch { status = error.localizedDescription }
    }

    func connect(automatic: Bool = false) async {
        guard tunnel == nil, !isConnecting,
              let device = devices.first(where: { $0.id == selectedDeviceID }) else { return }
        if !automatic { pausedSerial = nil; retryDelay = 2 }
        isConnecting = true
        let generation = UUID(); attemptID = generation
        guard RemoteHostProcessHolder.isEnabled(), await RemoteHostProcessHolder.isRunning() else {
            guard attemptID == generation else { return }
            isConnecting = false; status = "请打开本页“允许连接”，再连接手机。"; return
        }
        // Reuse a still-valid offer so discovery does not invalidate a QR code
        // or an identity confirmation already displayed on the phone.
        var offer = await RemoteHostProcessHolder.currentOffer()
        if offer == nil || offer!.expiresAtMs <= Int64(Date().timeIntervalSince1970 * 1000) + 10_000 {
            offer = await RemoteHostProcessHolder.startPairingSession()
        }
        guard attemptID == generation else { return }
        guard let offer, offer.usesTLS else {
            isConnecting = false; status = "Mac 安全连接服务尚未就绪"; scheduleRetry(); return
        }
        startTunnel(device: device, offer: offer)
    }

    func recoverSource(sourceID: UUID, install: UUID, epoch: UUID, path: String) async throws {
        func unavailable() -> RemoteAPIError {
            .init(code: .conflict, message: "请只接入原 iPhone，并核对此来源的已完成批次和保存位置。")
        }
        guard let target = RemoteHostProcessHolder.migrationTransferTargetURL(), target.path == path,
              let importer = PhoneArchiveImportProcessHolder.importer(),
              let phone = devices.first, devices.count == 1, activeDevice == phone, isReady else {
            throw unavailable()
        }
        let generation = attemptID
        let access = target.startAccessingSecurityScopedResource()
        defer { if access { target.stopAccessingSecurityScopedResource() } }
        let receiver = try PhoneHostImportReceivers.shared.receiver(at: target)
        let jobs = try await receiver.hostJobs().filter { $0.sourceInstallID == install && $0.sourceEpoch == epoch }
        guard !jobs.isEmpty, jobs.allSatisfy({ $0.phase == .complete }) else { throw unavailable() }
        let deviceIDs = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
            try importer.database.pool.read { db in
                var matches = Set<UUID>()
                for job in jobs {
                    let digest = try String.fetchOne(db, sql: """
                        SELECT p.manifest_sha256 FROM phone_library_publication p
                        JOIN phone_library_source s USING(source_id)
                        WHERE s.source_id=? AND s.install_id=? AND s.epoch=? AND s.parent_path=? AND p.migration_id=?
                        """, arguments: [sourceID.uuidString.lowercased(), install.uuidString.lowercased(),
                                         epoch.uuidString.lowercased(), path, job.id.uuidString.lowercased()])
                    if digest == job.receipt.manifestSHA256 { matches.insert(job.deviceID) }
                }
                return matches
            }
        }
        guard deviceIDs.count == 1, let original = deviceIDs.first else { throw unavailable() }
        let offer = try await RemoteHostProcessHolder.sourceRecoveryOffer(deviceID: original, install: install, epoch: epoch)
        let attached = try? await Task.detached { try ImageAllUSBMux.devices() }.value
        guard attached == [phone], generation == attemptID, activeDevice == phone, isReady,
              RemoteHostProcessHolder.migrationTransferTargetURL()?.path == path else {
            await RemoteHostProcessHolder.cancelSourceRecovery(offer.pairingToken)
            throw unavailable()
        }
        stopTransport()
        isConnecting = true
        startTunnel(device: phone, offer: offer, remainingRecoveryRetries: 3)
    }

    private func startTunnel(device: ImageAllUSBDevice, offer: RemotePairingOffer, remainingRecoveryRetries: Int = 0) {
        do {
            let session = try ImageAllUSBMacTunnel(device: device, offer: offer)
            tunnel = session; activeDevice = device
            status = "正在连接 iPhone；首次连接请在手机确认 Mac 身份"
            Task { [weak self] in
                do {
                    try await Task.detached {
                        try session.run { [weak self] in
                            Task { @MainActor in
                                guard let self, self.tunnel === session else { return }
                                self.isReady = true; self.isConnecting = false; self.retryDelay = 2
                                self.status = "USB 通道已连接 · 请在手机开始导入"
                            }
                        }
                    }.value
                } catch {
                    // The phone may still be releasing the previous control socket.
                    if let self, self.tunnel === session, remainingRecoveryRetries > 0, !self.isReady {
                        try? await Task.sleep(for: .milliseconds(350))
                        let attached = try? await Task.detached { try ImageAllUSBMux.devices() }.value
                        if self.tunnel === session, attached == [device] {
                            self.startTunnel(device: device, offer: offer,
                                             remainingRecoveryRetries: remainingRecoveryRetries - 1)
                            return
                        }
                    }
                    if self?.tunnel === session { self?.status = "等待手机 ImageAll；打开后将自动重连" }
                }
                if offer.restoresUSBSource == true { await RemoteHostProcessHolder.cancelSourceRecovery(offer.pairingToken) }
                guard let self, self.tunnel === session else { return }
                self.tunnel = nil; self.activeDevice = nil; self.isReady = false; self.isConnecting = false
                self.scheduleRetry()
            }
        } catch {
            if offer.restoresUSBSource == true {
                Task { await RemoteHostProcessHolder.cancelSourceRecovery(offer.pairingToken) }
            }
            isConnecting = false; status = error.localizedDescription; scheduleRetry()
        }
    }
    private func scheduleRetry() {
        nextAttemptAt = ProcessInfo.processInfo.systemUptime + retryDelay
        retryDelay = min(15, retryDelay * 2)
    }
    private func stopTransport() {
        attemptID = UUID()
        let previous = tunnel; tunnel = nil; activeDevice = nil
        isReady = false; isConnecting = false; previous?.stop()
    }
    func disconnect() {
        pausedSerial = activeDevice?.serial ?? devices.first(where: { $0.id == selectedDeviceID })?.serial
        stopTransport()
        status = "自动连接已暂停；点“连接 iPhone”或重新插线可恢复"
    }
}

/// USB discovery is a connection hint only. Media and organization facts are
/// obtained together through the existing authorized iPhone App workflow.
@MainActor
final class ConnectedPhotoDeviceDiscovery: NSObject, ObservableObject, @preconcurrency ICDeviceBrowserDelegate {
    struct Device: Identifiable, Equatable {
        let id: UUID
        let name: String
    }
    @Published private(set) var devices: [Device] = []
    private let browser = ICDeviceBrowser()
    private var identities: [ObjectIdentifier: UUID] = [:]
    func start() {
        guard !browser.isBrowsing else { return }
        browser.delegate = self
        browser.browsedDeviceTypeMask = ICDeviceTypeMask(rawValue: 0x101)!
        browser.start()
    }
    func stop() { browser.stop(); identities = [:]; devices = [] }
    func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        guard device is ICCameraDevice, device.transportType == ICDeviceTransport.transportTypeUSB.rawValue else { return }
        let key = ObjectIdentifier(device)
        guard identities[key] == nil else { return }
        let id = UUID(); identities[key] = id
        devices.append(.init(id: id, name: device.name ?? "USB 照片设备"))
    }
    func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        guard let id = identities.removeValue(forKey: ObjectIdentifier(device)) else { return }
        devices.removeAll { $0.id == id }
    }
}

struct DevicePhotoImportSettingsView: View {
    var body: some View { RemoteHostSettingsView() }
}

struct DevicePhotoConnectionCard: View {
    @ObservedObject private var usb = USBPhotoImportLink.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if !usb.devices.isEmpty {
                    Picker("手机", selection: $usb.selectedDeviceID) {
                        Text("请选择设备").tag(Optional<Int>.none)
                        ForEach(usb.devices) { device in
                            Text(device.displayName).tag(Optional(device.id))
                        }
                    }.disabled(usb.isReady || usb.isConnecting)
                } else {
                    Label("连接并解锁 iPhone", systemImage: "cable.connector")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("刷新") { Task { await usb.refresh() } }
                if usb.isReady || usb.isConnecting {
                    Button("断开") { usb.disconnect() }
                } else {
                    Button("连接 iPhone") { Task { await usb.connect() } }
                        .disabled(usb.selectedDeviceID == nil)
                }
            }
            Text(usb.isReady ? "USB 已连接 · 请在手机开始导入" : usb.status)
                .font(.footnote).foregroundStyle(.secondary)
            if !usb.isReady && !usb.isConnecting {
                Text("打开手机 ImageAll 即可自动连接；首次使用在手机确认 Mac 身份。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .task { usb.startAutomaticConnection(); await usb.refresh() }
        .accessibilityIdentifier("connectedPhotoDevicesCard")
    }
}


struct SourceMediaImportSheet: View {
    let source: LibrarySourceSummary
    @ObservedObject var model: LibraryWorkspaceModel
    @Environment(\.dismiss) private var dismiss
    @State private var inputs: [URL] = []
    @State private var running = false
    @State private var message: String?
    @State private var completed = false

    @State private var interrupted: [InterruptedFolderImport] = []
    @State private var cleaning = false
    @State private var pendingCleanup: InterruptedFolderImport?
    @State private var recoveryError: String?

    private func refreshInterrupted() async {
        do {
            let batches = try await model.interruptedImports(sourceID: source.id)
            try Task.checkCancellation()
            interrupted = batches
            recoveryError = nil
        } catch is CancellationError {
        } catch {
            interrupted = []
            recoveryError = "无法检查中断导入，请确认来源已连接并有写入授权。"
        }
    }

    private var recoverySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let recoveryError { Text(recoveryError) }
            if !interrupted.isEmpty {
                Text("上次导入中断").font(.headline)
                ScrollView {
                    VStack(alignment: .leading) {
                        ForEach(interrupted) { batch in
                            HStack {
                                Text("未发布批次 " + batch.id.uuidString.prefix(8))
                                Text(ByteCountFormatter.string(fromByteCount: batch.allocatedBytes, countStyle: .file))
                                Spacer()
                                Button("清理暂存…") { pendingCleanup = batch }
                            }
                        }
                    }
                }.frame(maxHeight: 100)
            }
            if recoveryError != nil || !interrupted.isEmpty {
                Button("重新检查") { Task { await refreshInterrupted() } }
            }
        }
        .disabled(running)
        .task(id: source.id) { await refreshInterrupted() }
        .alert(item: $pendingCleanup) { batch in
            Alert(title: Text("清理此未发布批次？"),
                  message: Text("将移除该批次的暂存副本，保留原输入和已导入的媒体。"),
                  primaryButton: .destructive(Text("确认清理")) {
                      cleaning = true
                      running = true
                      Task {
                          defer { running = false; cleaning = false }
                          do {
                              try await model.cleanInterruptedImport(sourceID: source.id, batchID: batch.id)
                              message = "已清理中断的导入批次。"
                          } catch { message = "清理未完成，请重新检查来源与批次状态。" }
                          await refreshInterrupted()
                      }
                  }, secondaryButton: .cancel(Text("取消")))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(source.isPhoneImport ? "从此 iPhone 继续导入" : "添加媒体到“\(source.displayName)”")
                .font(.title2.bold())
            if source.isPhoneImport {
                Text("目标来源：\(source.displayName)。请连接原 iPhone，沿用原保存位置，在手机确认新增范围并发送。")
                SourcePhoneImportStatusView(sourceID: source.id)
            } else {
                Text("选择照片、视频或文件夹。复制到此来源的新批次子文件夹，保留目录层级，原文件与既有文件不变。")
                recoverySection
                Button("选择文件或文件夹…") {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = true; panel.canChooseDirectories = true
                    panel.allowsMultipleSelection = true
                    panel.resolvesAliases = false
                    panel.message = "选择要复制到“\(source.displayName)”的内容"
                    if panel.runModal() == .OK { inputs = panel.urls; message = nil; completed = false }
                }.disabled(running)
                if !inputs.isEmpty {
                    Text("已选择 \(inputs.count) 项")
                    ScrollView { VStack(alignment: .leading) { ForEach(inputs, id: \.self) { Text($0.path).font(.caption).textSelection(.enabled) } } }.frame(maxHeight: 130)
                }
                if running { ProgressView(cleaning ? "正在清理中断的暂存…" : "正在复制并核验；完成后自动更新来源…") }
                if let message { Text(message).textSelection(.enabled) }
                Button("复制并加入此来源") {
                    running = true; message = nil
                    Task {
                        let leases = inputs.filter { $0.startAccessingSecurityScopedResource() }
                        defer { leases.forEach { $0.stopAccessingSecurityScopedResource() }; running = false }
                        do {
                            message = try await model.importMedia(sourceID: source.id, inputs: inputs)
                            completed = true
                        } catch { message = "导入失败：\(error.localizedDescription)" }
                    }
                }.buttonStyle(.borderedProminent).disabled(inputs.isEmpty || running || completed)
            }
            HStack { Spacer(); Button("关闭") { dismiss() }.disabled(running) }
        }
        .padding(24)
        .frame(width: 680, height: source.isPhoneImport ? 650 : nil)
        .interactiveDismissDisabled(running)
    }
}


private struct SourcePhoneImportStatusView: View {
    let sourceID: UUID
    @StateObject private var imports = PhoneArchiveImportModel()
    @StateObject private var host = RemoteHostSettingsModel()
    @ObservedObject private var usb = USBPhotoImportLink.shared
    @State private var recovering = false
    @State private var scope: (install: UUID, epoch: UUID, path: String)?
    @State private var error: String?
    private func phaseTitle(_ phase: ImageAllMigrationHostJob.Phase) -> String {
        switch phase {
        case .received: "已接收，等待处理"
        case .verifying: "正在核验"
        case .publishing: "正在加入来源"
        case .cleanup: "正在收尾"
        case .complete: "已完成，可以浏览"
        case .needsAttention: "需要处理"
        }
    }
    private var matchesTarget: Bool { scope?.path == imports.transferTargetPath && scope != nil }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Toggle("允许连接", isOn: Binding(get: { host.isEnabled }, set: { host.setEnabled($0) }))
                    .disabled(host.isApplyingConfiguration)
                DevicePhotoConnectionCard()
                if let scope {
                    Text("此来源保存位置：\(scope.path)").textSelection(.enabled)
                    if matchesTarget {
                        Text("在原 iPhone 点“导入新增内容”，预览并确认后发送。手机显示“可以拔线”后，Mac 会自动完成。")
                        if usb.isReady && usb.devices.count == 1 {
                            Button("恢复原 iPhone 配对") {
                                recovering = true
                                error = nil
                                Task {
                                    defer { recovering = false }
                                    do {
                                        try await usb.recoverSource(sourceID: sourceID, install: scope.install,
                                                                    epoch: scope.epoch, path: scope.path)
                                    } catch { self.error = error.localizedDescription }
                                }
                            }
                            .help("将此来源的原配对恢复到当前唯一接入的 iPhone。")
                            .disabled(recovering)
                        }
                        ForEach(imports.hostJobs.filter { $0.sourceInstallID == scope.install && $0.sourceEpoch == scope.epoch }) { job in
                            VStack(alignment: .leading) {
                                Text("\(job.receipt.itemCount) 项 · \(phaseTitle(job.phase))")
                                if let failure = job.state?.error { Text(failure).foregroundStyle(.red) }
                                if job.phase == .needsAttention {
                                    Button("重试处理") { PhoneHostImportProcess.retry(job.id) }
                                }
                            }
                        }
                    } else {
                        Text("当前接收位置与此来源不同。请先在设备与导入设置中将保存位置设为上方目录，再从手机发送。")
                            .foregroundStyle(.orange)
                        SettingsLink { Text("打开设置…") }
                    }
                }
                if let error { Text(error).foregroundStyle(.red) }
                if let message = imports.message { Text(message) }
                Button("刷新状态") { Task { await imports.refreshSealedTransfers(includeLegacy: false) } }
                Text("完成后关闭此窗口，即可在当前来源浏览新增内容。")
            }
        }
        .task {
            do {
                guard let importer = PhoneArchiveImportProcessHolder.importer() else { throw FolderMediaImportError.invalidInput }
                scope = try await CatalogBlockingExecutor.shared.run(priority: .utility) {
                    try importer.database.pool.read { db in
                        guard let row = try Row.fetchOne(db, sql: "SELECT install_id, epoch, parent_path FROM phone_library_source WHERE source_id = ?", arguments: [sourceID.uuidString.lowercased()]),
                              let install = UUID(uuidString: row["install_id"]), let epoch = UUID(uuidString: row["epoch"]) else { throw FolderMediaImportError.invalidInput }
                        return (install, epoch, row["parent_path"] as String)
                    }
                }
                while !Task.isCancelled {
                    await imports.refreshSealedTransfers(includeLegacy: false)
                    try await Task.sleep(for: .seconds(2))
                }
            } catch is CancellationError { } catch { self.error = error.localizedDescription }
        }
    }
}
