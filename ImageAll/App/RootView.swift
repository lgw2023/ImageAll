import SwiftUI

struct RootView: View {
    let presentation: StartupPresentation
    let workspaceModel: LibraryWorkspaceModel?
    var onCancelStorageMigration: (() -> Void)?
    var onRetryBootstrap: (() -> Void)?
    var selectPhoneImportSettings: (() -> Void)?

    init(
        presentation: StartupPresentation,
        workspaceModel: LibraryWorkspaceModel? = nil,
        onCancelStorageMigration: (() -> Void)? = nil,
        onRetryBootstrap: (() -> Void)? = nil,
        selectPhoneImportSettings: (() -> Void)? = nil
    ) {
        self.presentation = presentation
        self.workspaceModel = workspaceModel
        self.onCancelStorageMigration = onCancelStorageMigration
        self.onRetryBootstrap = onRetryBootstrap
        self.selectPhoneImportSettings = selectPhoneImportSettings
    }

    var body: some View {
        switch presentation.catalogState {
        case .catalogReady:
            if let workspaceModel {
                LibraryWorkspaceView(
                    model: workspaceModel,
                    selectPhoneImportSettings: selectPhoneImportSettings
                )
            } else {
                startupStatus
            }
        case .starting, .anotherInstanceRunning, .catalogUnavailable:
            startupStatus
        }
    }

    private var startupStatus: some View {
        VStack(spacing: 12) {
            Text(presentation.productName).font(.title)
            if let migration = presentation.storageMigrationProgress,
               migration.phase != .completed
            {
                storageMigrationPanel(migration)
            } else if isStarting {
                ProgressView()
            }
            Text(startupMessage)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("catalogStateToken")
            if case .catalogUnavailable = presentation.catalogState {
                Button("重试启动") {
                    onRetryBootstrap?()
                }
                .accessibilityIdentifier("startupRetryButton")
                .persistentHelp("重新初始化目录和数据库，然后再次进入 ImageAll。")
            }
        }
        .padding(24)
        .frame(minWidth: 420, minHeight: 240)
    }

    private func storageMigrationPanel(
        _ migration: ExternalAppStorageMigrationProgress
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("应用存储迁移")
                .font(.headline)
            Text(migration.statusText)
                .foregroundStyle(.secondary)
            ProgressView(value: migration.fractionCompleted)
                .accessibilityIdentifier("storageMigrationProgress")
            Text(migrationProgressCaption(migration))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            if isStarting, migration.phase != .cancelled, migration.phase != .failed {
                Button("取消迁移") {
                    onCancelStorageMigration?()
                }
                .accessibilityIdentifier("storageMigrationCancelButton")
                .persistentHelp("停止当前存储迁移；已经安全完成的步骤会保留，原照片不会被修改。")
            }
        }
        .frame(maxWidth: 360, alignment: .leading)
    }

    private func migrationProgressCaption(
        _ migration: ExternalAppStorageMigrationProgress
    ) -> String {
        if migration.totalBytes > 0 {
            return "\(formattedBytes(migration.bytesCopied)) / \(formattedBytes(migration.totalBytes))"
                + " · \(migration.filesCopied)/\(migration.totalFiles) 个文件"
        }
        if migration.totalFiles > 0 {
            return "\(migration.filesCopied)/\(migration.totalFiles) 个文件"
        }
        return migration.statusText
    }

    private func formattedBytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    private var startupMessage: String {
        switch presentation.catalogState {
        case .starting(.paths): "正在准备图库…"
        case .starting(.lock), .starting(.catalog): "正在打开图库…"
        case .starting(.recovery): "正在恢复上次的工作…"
        case .catalogReady: "图库已就绪"
        case .anotherInstanceRunning: "这个图库已在另一个 ImageAll 窗口中打开。"
        case .catalogUnavailable(let reason):
            switch reason {
            case .insufficientSpace(let requiredBytes):
                "打开图库需要至少 \(formattedBytes(Int64(clamping: requiredBytes))) 可用空间。请释放空间后重试。"
            case .schemaUnsupported: "当前版本无法打开这个图库格式。请检查 ImageAll 版本。"
            case .pathsFailed, .lockIOFailed: "无法访问图库目录。请检查磁盘连接和目录权限。"
            case .storageMigrationCancelled: "已取消迁移。准备好后可以重试。"
            case .snapshotFailed: "无法创建图库备份。请检查磁盘空间和写入权限。"
            case .integrityFailed, .recoveryFailed: "图库未通过完整性检查，暂时无法打开。"
            case .migrationFailed, .publicationFailed: "图库更新未完成，请重试。"
            case .finalOpenFailed: "无法打开图库，请重试。"
            }
        }
    }

    private var isStarting: Bool {
        if case .starting = presentation.catalogState { return true }
        return false
    }
}

#if DEBUG
#Preview {
    RootView(
        presentation: StartupPresentation(
            productName: "ImageAll",
            foundationReady: true,
            catalogState: .catalogReady
        )
    )
}
#endif
