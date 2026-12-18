import AppKit
import Foundation
import Network

/// The catalog is shared across windows. Query results and access grants belong to one sheet.
struct DiscoveryContext {
    let catalog: LibraryDiscovery
    let makeSession: @MainActor (LibraryDiscovery) -> DiscoverySession

    @MainActor
    func open(browsing: UUID?, sources: [LibrarySourceSummary]) -> DiscoverySession {
        let session = makeSession(catalog)
        let active = sources.filter { $0.state == .active }.map(\.id)
        if let browsing {
            if active.contains(browsing) { session.choose(browsing) }
        } else if active.count == 1 {
            session.choose(active[0])
        }
        return session
    }
}

@MainActor
final class DiscoverySession: ObservableObject, Identifiable {
    let catalog: LibraryDiscovery
    let media: any TimeStoryMediaLoading
    let models: SemanticProviderStore
    @Published private(set) var target: SemanticProvider.Target?
    @Published private(set) var modelIssue: String?
    @Published private(set) var source: UUID?
    @Published private(set) var result = DiscoveryResult()
    @Published private(set) var filters: SemanticFilters?
    @Published private(set) var agentQuery = false
    @Published private(set) var busy = false
    @Published var message = ""
    @Published private(set) var grant: String?
    @Published var selected = Set<UUID>() {
        didSet { permission = nil; accessRevision = UUID(); cancelExport() }
    }
    private let exporter: DiscoveryFolderExporter?
    private let pickDirectory: @MainActor (Int) -> URL?
    private var exportTask: Task<Void, Never>?
    @Published private(set) var exportedFolder: URL?
    @Published private(set) var exportProgress: Int?
    private var accessRevision = UUID()
    @Published private(set) var permission: Permission?
    enum Permission: String { case preview, delivery }
    private var listener: NWListener?
    private var generation = UUID()
    private var refs: [UUID: UUID] = [:]
    private var connections: [UUID: NWConnection] = [:]

    init(catalog: LibraryDiscovery, media: any TimeStoryMediaLoading,
         exporter: DiscoveryFolderExporter? = nil,
         pickDirectory: @escaping @MainActor (Int) -> URL? = { count in
             AppKitPortableExportDestinationPicker(
                 title: "导出所选的 \(count) 项素材",
                 message: "请选择图库来源以外的可信文件夹。照片为预览生成的 JPEG，视频为完整文件，可能含位置与声音。导出后无法撤回。",
                 canCreateDirectories: false
             ).chooseParentDirectory()
         },
         models: SemanticProviderStore = .standard) {
        self.catalog = catalog
        self.media = media
        self.exporter = exporter
        self.pickDirectory = pickDirectory
        self.models = models
    }

    func refreshModel() {
        do {
            target = try models.selected().target
            modelIssue = nil
        } catch {
            target = nil
            modelIssue = error.localizedDescription
        }
    }

    func cancelExport() {
        exportTask?.cancel()
    }

    func exportSelection() {
        guard let exporter, !busy, let source, let filters, !selected.isEmpty else { return }
        let items = result.matches.filter { selected.contains($0.id) }
        guard items.count == selected.count else { return }
        let request = generation
        let revision = accessRevision
        busy = true
        guard let parent = pickDirectory(items.count), generation == request, revision == accessRevision else {
            if generation == request { busy = false }
            return
        }
        message = ""
        exportedFolder = nil
        exportProgress = 0
        exportTask = Task { [self] in
            defer {
                if generation == request {
                    exportProgress = nil
                    exportTask = nil
                    busy = false
                }
            }
            do {
                let folder = try await exporter.export(items, to: parent, media: media,
                                                       catalog: catalog, source: source, filters: filters) { count in
                    if self.generation == request { self.exportProgress = count }
                }
                guard generation == request else { return }
                exportedFolder = folder
                message = "已导出 \(items.count) 项到「\(folder.lastPathComponent)」。"
            } catch {
                guard generation == request else { return }
                switch error {
                case PhotosLibraryError.cloudOnly:
                    message = "导出未完成。所选素材中有项目需要从 iCloud 获取，请先核对本机可用状态。"
                case PortableCatalogExportError.destinationOverlapsSource:
                    message = "请在图库来源之外选择一个独立文件夹。"
                case PortableCatalogExportError.destinationIsolationIndeterminate:
                    message = "无法核对导出目录和图库来源。请检查来源授权或换一个文件夹。"
                case PortableCatalogExportError.validationFailed:
                    message = "所选素材或标签已变化，请重新核对后再导出。"
                default:
                    message = Task.isCancelled ? "已取消导出。" : "导出未完成，请检查本机素材和目标磁盘。"
                }
            }
        }
    }

    func choose(_ id: UUID?) {
        revoke()
        source = id
        filters = nil
        result = DiscoveryResult()
        message = ""
    }

    func revoke() {
        generation = UUID()
        grant = nil
        selected = []
        exportTask = nil
        exportProgress = nil
        exportedFolder = nil
        listener?.cancel()
        listener = nil
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        busy = false
        message = "已撤销 Agent 访问。"
    }

    func search(question: String) async throws {
        guard let target else { throw configurationError("请先核对语言模型。") }
        let provider: SemanticProvider
        do { provider = try models.checked(target) }
        catch { refreshModel(); throw error }
        try await performSearch(fromAgent: false) {
            try await SemanticSearch.interpret(question, provider: provider)
        }
    }

    func search(_ plan: SemanticFilters, fromAgent: Bool = false) async throws {
        try await performSearch(fromAgent: fromAgent) { plan }
    }

    private func performSearch(fromAgent: Bool, resolve: () async throws -> SemanticFilters) async throws {
        guard let source, !busy else { throw CatalogQueryError.notFound }
        generation = UUID()
        let request = generation
        busy = true
        message = ""
        selected = []
        filters = nil
        result = DiscoveryResult()
        exportedFolder = nil
        refs = [:]
        defer { if generation == request { busy = false } }
        let conditions = try await resolve()
        guard generation == request else { throw CancellationError() }
        let found = try await Task.detached(priority: .userInitiated) { [catalog] in
            try catalog.search(conditions, source: source)
        }.value
        guard generation == request else { throw CancellationError() }
        agentQuery = fromAgent
        filters = conditions
        result = found
        for match in found.matches { refs[match.id] = UUID() }
    }

    /// Follow the current sheet's resolved query without sending the question again.
    func followTagChanges() async {
        do {
            let (commits, observation) = try await catalog.tagCommits()
            defer { observation.cancel() }
            for try await _ in commits {
                guard busy || filters != nil else { continue }
                try await Task.sleep(for: .milliseconds(250))
                while busy { try await Task.sleep(for: .milliseconds(100)) }
                guard let filters, let source else { continue }
                let request = generation
                do {
                    let updated = try await CatalogBlockingExecutor.shared.run(priority: .utility) { [catalog] in
                        try catalog.search(filters, source: source)
                    }
                    guard !Task.isCancelled, request == generation else { continue }
                    // A folder export may have started during the read. It revalidates its own snapshot.
                    while busy && request == generation { try await Task.sleep(for: .milliseconds(100)) }
                    guard !Task.isCancelled, request == generation else { continue }
                    applyTagRefresh(updated)
                } catch {
                    if !Task.isCancelled, request == generation { message = "标签已更改，自动更新失败，请点「重新核对」。" }
                }
            }
        } catch {
            if !Task.isCancelled { message = "无法自动跟踪标签变化，整理后请点「重新核对」。" }
        }
    }

    private func applyTagRefresh(_ updated: DiscoveryResult) {
        guard result.matches != updated.matches else {
            if result.missing != updated.missing || result.truncated != updated.truncated { result = updated }
            return
        }
        let previous = Dictionary(uniqueKeysWithValues: result.matches.map { ($0.id, $0) })
        var retained = Set<UUID>()
        var newRefs = [UUID: UUID]()
        for item in updated.matches {
            if previous[item.id] == item {
                newRefs[item.id] = refs[item.id]
                if selected.contains(item.id) { retained.insert(item.id) }
            } else {
                newRefs[item.id] = UUID()
            }
        }
        refs = newRefs
        result = updated
        if retained != selected {
            selected = retained
            message = "标签已更新，已取消勾选发生变化的素材。预览或交付需重新授权。"
        } else {
            message = "标签已更新，已按原条件刷新候选。"
        }
    }

    func allow(_ access: Permission) {
        guard grant != nil, !selected.isEmpty, !busy else { return }
        accessRevision = UUID()
        permission = access
    }

    func start() throws {
        guard source != nil, listener == nil else { return }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let server = try NWListener(using: parameters)
        listener = server
        server.stateUpdateHandler = { [weak self, weak server] state in
            Task { @MainActor in
                guard let self, let server, self.listener === server else { return }
                switch state {
                case .ready:
                    if let port = server.port {
                        self.grant = "\(port.rawValue).\(UUID().uuidString)\(UUID().uuidString)"
                        self.message = "已开启本机查询。授权仅交给可信的本机 Agent。"
                    }
                case .failed:
                    self.revoke()
                    self.message = "本机查询启动失败。"
                default: break
                }
            }
        }
        server.newConnectionHandler = { [weak self, weak server] connection in
            Task { @MainActor in
                guard let self, let server, self.listener === server, self.connections.count < 8 else {
                    connection.cancel()
                    return
                }
                let id = UUID()
                self.connections[id] = connection
                connection.start(queue: .global(qos: .userInitiated))
                defer { self.connections[id] = nil; connection.cancel() }
                let timeout = Task {
                    try await Task.sleep(for: .seconds(8))
                    connection.cancel()
                }
                var started = false
                do {
                    let data = try await Self.readRequest(connection)
                    timeout.cancel()
                    try await self.handle(data) { bytes in
                        started = true
                        try await Self.send(bytes, connection)
                    }
                } catch {
                    timeout.cancel()
                    guard !started else { return }
                    let reason = error as? PhotosLibraryError == .cloudOnly ? "cloud_only" : "denied_or_unavailable"
                    try? await Self.send(Data("{\"error\":\"\(reason)\"}\n".utf8), connection)
                }
            }
        }
        server.start(queue: .global(qos: .userInitiated))
    }

    private static func readRequest(_ connection: NWConnection) async throws -> Data {
        var data = Data()
        while data.count < 8192 {
            let part: Data = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { bytes, _, _, error in
                    if let bytes, !bytes.isEmpty, error == nil { continuation.resume(returning: bytes) }
                    else { continuation.resume(throwing: CancellationError()) }
                }
            }
            data.append(part)
            if data.last == 10, data.count <= 8192 { return data }
        }
        throw CancellationError()
    }

    private static func send(_ data: Data, _ connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    func handle(_ data: Data, send: (Data) async throws -> Void) async throws {
        let denied = CatalogQueryError.notFound
        guard let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let grant, body["grant"] as? String == grant, let source,
              let action = body["action"] as? String else { throw denied }
        if action == "tags" {
            guard let fields = body["filters"] as? [String: Any] else { throw denied }
            let period = try SemanticFilters.tagPeriod(fields)
            let tags = try await catalog.tagUsage(source: source, period: period)
            guard self.grant == grant, self.source == source else { throw denied }
            struct Summary: Encodable {
                let period: String
                let tags: [LibraryDiscovery.TagUsage]
            }
            try await send(JSONEncoder().encode(Summary(period: period.summary, tags: tags)) + Data([10]))
            return
        }
        if action == "query" {
            guard let object = body["filters"] as? [String: Any] else { throw denied }
            let plan = try SemanticFilters.parse(JSONSerialization.data(withJSONObject: object))
            guard plan.latitude == nil else { throw denied }
            try await search(plan, fromAgent: true)
            guard self.grant == grant else { throw denied }
            struct Entry: Encodable { let ref: UUID; let facts: DiscoveryMatch.Facts }
            struct Response: Encodable {
                let matches: [Entry]
                let missing: [String: Int]
                let truncated: Bool
            }
            let entries = result.matches.compactMap { match in
                refs[match.id].map { Entry(ref: $0, facts: match.facts) }
            }
            try await send(JSONEncoder().encode(Response(matches: entries, missing: result.missing,
                                                         truncated: result.truncated)) + Data([10]))
            return
        }
        guard let permission, let filters else { throw denied }
        if action == "selection" {
            let ids = result.matches.filter { selected.contains($0.id) }.compactMap { refs[$0.id]?.uuidString }
            try await send(JSONSerialization.data(withJSONObject: ["refs": ids, "access": permission.rawValue]) + Data([10]))
            return
        }
        guard action == permission.rawValue, let raw = body["ref"] as? String, let ref = UUID(uuidString: raw),
              let item = result.matches.first(where: { refs[$0.id] == ref }), selected.contains(item.id),
              item.facts.canAttemptLocalRead else { throw denied }
        let request = generation
        let approval = accessRevision
        func check() throws {
            guard self.grant == grant, self.permission == permission, selected.contains(item.id),
                  request == generation, accessRevision == approval else { throw denied }
        }
        func validate() async throws {
            let current = try await catalog.currentMatch(item.id, filters: filters, source: source)
            try check()
            guard current == item else { throw denied }
        }
        try await validate()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("asset")
        let ext: String
        if permission == .delivery {
            ext = try await media.writeDiscoveryCopy(item, to: url)
        } else {
            let bytes: Data
            if let thumb = try? await media.loadStoryThumbnail(assetID: item.id) {
                bytes = thumb
            } else {
                try check()
                bytes = try await media.loadStoryImage(assetID: item.id)
            }
            try check()
            try await Task.detached {
                try StoryRenderPackageExporter.writeNormalizedJPEG(bytes, to: url, maximumPixelSize: 640)
            }.value
            ext = "jpg"
        }
        try await validate()
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = try file.seekToEnd()
        try file.seek(toOffset: 0)
        try await send(JSONSerialization.data(withJSONObject: ["bytes": size, "extension": ext]) + Data([10]))
        while let chunk = try file.read(upToCount: 256 * 1024), !chunk.isEmpty {
            try check()
            try await send(chunk)
        }
    }
}
