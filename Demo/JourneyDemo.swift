#if IMAGEALL_DEMO
import SwiftUI
import AVKit
#if os(iOS)
import ImageAllRemoteClient
#endif
#if os(macOS)
import ImageIO

private actor JourneyEncoder {
    func run(in root: URL) async throws {
        let bundle = Bundle.main
        guard let dino = bundle.url(forResource: "DINOv2Small", withExtension: nil),
              let scenes = bundle.url(forResource: "TinyCLIPScenes", withExtension: nil)
        else { throw CocoaError(.fileNoSuchFile) }
        let encoder = AppCoreMLEmbeddingService(isEnabled: true, artifactDirectory: dino)
        let classifier = AppSceneSuggestionClient(directory: scenes, isEnabled: { true })
        struct Features: Codable {
            let vector: [Float]
            let scenes: [String]
        }
        var rows = [String: Features]()
        let frames = root.appending(path: "frames")
        for url in try FileManager.default.contentsOfDirectory(at: frames, includingPropertiesForKeys: nil)
            where url.pathExtension == "jpg" {
            let bytes = try Data(contentsOf: url)
            guard let src = CGImageSourceCreateWithData(bytes as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let embedding = try encoder.embedding(for: image)
            let predictions = try await classifier.suggestions(
                imageData: bytes, requestID: UUID().uuidString,
                target: .standard(StandardOntologyCatalog.tinyCLIPScenes.capability.target))
            rows[url.deletingPathExtension().lastPathComponent] = Features(
                vector: embedding.values, scenes: predictions.compactMap(\.conceptID))
        }
        try JSONEncoder().encode(rows).write(to: root.appending(path: "features.json"), options: .atomic)
    }
}
#endif

private struct JourneyPhoto: Codable, Identifiable {
    let id, source, captured, imported, country, place, format, decision, album: String
    let seconds, width, height, version: Int
    let suggested, favorite: Bool
    let labels, scenes: [String]

    var status: String {
        switch decision {
        case "yes": "人工确认 · 海边"
        case "no": "人工拒绝 · 海边"
        case "lake": "已纠正为湖景 · 排除海边"
        default: suggested ? "个人建议 · 海边" : "未标注海边"
        }
    }
    var location: String {
        source == "iPhone" ? (imported.isEmpty ? "原件在 iPhone · 仅共享预览" : "原件在 iPhone · 已导入 Mac") : "原件在 Mac · " + source
    }
    var summary: String {
        [String(captured.prefix(10)), country, place, format.uppercased(), album,
         labels.joined(separator: " "), favorite ? "收藏" : "", source, seconds > 0 ? "视频" : "照片", id].joined(separator: " ")
    }
}

private struct JourneyMetric: Codable {
    let correct, reviewed, total: Int
    var description: String { "前 \(reviewed) 条命中 \(correct) · 共建议 \(total) 条" }
}

private struct JourneySnapshot: Codable {
    let items: [JourneyPhoto]
    let ready, requested: Bool
    let before, after: JourneyMetric?
    let token, query: String?
    let refs: [String: String]?
    let selected: [String]?
    let preview, original: Bool?
}

private struct JourneyEdit: Codable {
    let op: String
    let id, field, value: String
    var base: Int
    var summary: String {
        switch field {
        case "decision": value == "yes" ? "确认海边" : value == "lake" ? "改为湖景" : "拒绝海边"
        case "favorite": value == "yes" ? "收藏" : "取消收藏"
        case "tag": "切换标签「\(value)」"
        default: "相簿「\(value)」"
        }
    }
}

private struct JourneyMedia: Decodable {
    let data: Data
}

private enum JourneyIssue: Error { case stale, unavailable }

@MainActor
private final class JourneyModel: ObservableObject {
    @Published var state: JourneySnapshot?
    @Published var queue: [JourneyEdit] = []
    @Published var online = true
    @Published var conflict = false
    @Published var connected = false
    @Published var notice = ""
    @Published var modelError = ""
    @Published var thumbnails: [String: Data] = [:]
    let env: [String: String]
    let endpoint: String
    private let session: URLSession

    init() {
        var config = ProcessInfo.processInfo.environment
        #if os(macOS)
        if let path = config["JOURNEY_ROOT"] {
            let file = URL(filePath: path).appending(path: "session.json")
            if let bytes = try? Data(contentsOf: file),
               let settings = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] {
                config["JOURNEY_SESSION"] = file.deletingLastPathComponent().lastPathComponent
                config["JOURNEY_PORT"] = (settings["port"] as? Int).map(String.init)
                config["JOURNEY_KEY"] = settings["mac"] as? String
            }
        }
        endpoint = "http://127.0.0.1"
        session = URLSession(configuration: .ephemeral)
        #else
        endpoint = "https://" + (config["JOURNEY_ADDRESS"] ?? "")
        session = RemotePinnedURLSessionFactory.makeSession(
            certificateFingerprintSHA256: config["JOURNEY_PIN"] ?? "", timeout: 5)
        #endif
        env = config
    }
    private var syncing = false
    private var cachedData: Data?
    private func save(_ data: Data, as name: String) throws {
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try data.write(to: cache.appending(path: name), options: .atomic)
    }
    var port: String { env["JOURNEY_PORT"] ?? "" }
    private var cache: URL {
        #if os(macOS)
        if let root = env["JOURNEY_ROOT"] { return URL(filePath: root).appending(path: "mac-cache") }
        #endif
        return URL.applicationSupportDirectory.appending(path: "Journey-"+(env["JOURNEY_SESSION"] ?? "offline"))
    }

    func send<T: Encodable>(_ action: String, _ payload: T) async throws -> Data {
        guard online, let url = URL(string: "\(endpoint):\(port)/\(action)"),
              let key = env["JOURNEY_KEY"] else { throw JourneyIssue.unavailable }
        var req = URLRequest(url: url, timeoutInterval: 5)
        req.httpMethod = "POST"
        req.setValue("Bearer "+key, forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONEncoder().encode(payload)
        let (data, response) = try await session.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode
        if code == 409 { throw JourneyIssue.stale }
        guard code == 200 else { throw JourneyIssue.unavailable }
        return data
    }

    func start() async {
        guard !port.isEmpty else {
            notice = "请从 scripts/demo/run.py 启动本次合成图库。"
            return
        }
        do {
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
            let file = cache.appending(path: "edits.json")
            if FileManager.default.fileExists(atPath: file.path) {
                queue = try JSONDecoder().decode([JourneyEdit].self, from: Data(contentsOf: file))
            }
            if let data = try? Data(contentsOf: cache.appending(path: "state.json")) {
                state = try JSONDecoder().decode(JourneySnapshot.self, from: data)
                for row in state?.items ?? [] {
                    thumbnails[row.id] = try? Data(contentsOf: cache.appending(path: row.id+".jpg"))
                }
            }
        } catch {
            notice = "本地记录无法读取，已停止同步。"
            return
        }
        #if os(macOS)
        if let path = env["JOURNEY_ROOT"] {
            Task {
                do { try await JourneyEncoder().run(in: URL(filePath: path)) }
                catch { modelError = "无法加载本地模型 · \(error)" }
            }
        }
        #endif
        while !Task.isCancelled {
            await sync()
            try? await Task.sleep(for: .seconds(1))
        }
    }

    @discardableResult
    private func persist(_ edits: [JourneyEdit]) -> Bool {
        do {
            try save(JSONEncoder().encode(edits), as: "edits.json")
            queue = edits
            return true
        } catch {
            notice = "修改未保存 · \(error.localizedDescription)"
            return false
        }
    }

    func edit(_ row: JourneyPhoto, _ field: String, _ value: String) {
        guard !conflict, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || field == "album" else { return }
        if field == "tag" && ["海边", "湖景"].contains(value.trimmingCharacters(in: .whitespaces)) {
            notice = "请使用海边确认或湖景纠正按钮。"
            return
        }
        let base = row.version + queue.filter { $0.id == row.id }.count
        let op = JourneyEdit(op: UUID().uuidString, id: row.id, field: field, value: value, base: base)
        if persist(queue + [op]) { Task { await sync() } }
    }

    func resolve(keep: Bool) {
        guard let first = queue.first, let current = state?.items.first(where: { $0.id == first.id }) else { return }
        var revised = queue
        if !keep { revised.removeFirst() }
        var version = current.version
        for index in revised.indices where revised[index].id == first.id {
            revised[index].base = version
            version += 1
        }
        if persist(revised) { conflict = false }
    }

    func sync() async {
        guard online, !syncing else { return }
        syncing = true
        defer { syncing = false }
        do {
            while online, !conflict, let first = queue.first {
                do {
                    _ = try await send("edit", first)
                    guard persist(Array(queue.dropFirst())) else { return }
                } catch JourneyIssue.stale { conflict = true }
            }
            let data = try await send("state", [String: String]())
            let snapshot = try JSONDecoder().decode(JourneySnapshot.self, from: data)
            state = snapshot
            connected = true
            if cachedData != data {
                do {
                    try save(data, as: "state.json")
                    cachedData = data
                } catch { notice = "离线缓存未更新 · \(error.localizedDescription)" }
            }
            #if os(iOS)
            if snapshot.requested { try await share(original: true) }
            #endif
            for row in snapshot.items where thumbnails[row.id] == nil && online {
                let data = try await send("preview", ["id": row.id])
                let bytes = try JSONDecoder().decode(JourneyMedia.self, from: data).data
                thumbnails[row.id] = bytes
                try? bytes.write(to: cache.appending(path: row.id+".jpg"), options: .atomic)
            }
        } catch {
            connected = false
        }
    }

    func command<T: Encodable>(_ action: String, _ body: T) async {
        do {
            _ = try await send(action, body)
            notice = ""
            await sync()
        } catch { notice = "操作未完成，请检查连接与授权。" }
    }

    #if os(iOS)
    func share(original: Bool) async throws {
        let file = cache.appending(path: "Bangkok.jpg")
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        if !FileManager.default.fileExists(atPath: file.path) {
            let image = UIGraphicsImageRenderer(size: CGSize(width: 960, height: 540), format: format).image { ctx in
                UIColor.systemOrange.setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 960, height: 540))
                UIColor.systemYellow.setFill()
                ctx.cgContext.fillEllipse(in: CGRect(x: 600, y: 65, width: 220, height: 220))
                UIColor.systemIndigo.setFill()
                for i in 0..<24 {
                    ctx.fill(CGRect(x: i*40, y: 190+(i*73)%180, width: 41, height: 390))
                }
                ("BANGKOK   /   iPhone" as NSString).draw(at: CGPoint(x: 60, y: 416),
                    withAttributes: [.font: UIFont.boldSystemFont(ofSize: 52), .foregroundColor: UIColor.white])
            }
            try image.jpegData(compressionQuality: 0.95)?.write(to: file, options: .atomic)
        }
        let bytes = try Data(contentsOf: file)
        let image = UIImage(data: bytes)
        let preview = UIGraphicsImageRenderer(size: CGSize(width: 400, height: 225), format: format).image { _ in
            image?.draw(in: CGRect(x: 0, y: 0, width: 400, height: 225))
        }
        let data = original ? bytes : preview.jpegData(compressionQuality: 0.8)
        guard let data else { throw JourneyIssue.unavailable }
        _ = try await send(original ? "transfer" : "share", ["data": data])
    }
    #endif
}

@main
struct JourneyDemoApp: App {
    var body: some Scene {
        WindowGroup("ImageAll · 合成旅行图库") {
            JourneyLibrary()
                #if os(macOS)
                .frame(minWidth: 820, minHeight: 600)
                #endif
        }
        #if os(macOS)
        .defaultSize(width: 1120, height: 820)
        .defaultLaunchBehavior(.presented)
        .commands { CommandGroup(replacing: .newItem) {} }
        #endif
        #if os(macOS)
        Settings {
            SemanticModelSettings().frame(width: 630, height: 540)
        }
        #endif
    }
}

private struct JourneyLibrary: View {
    @StateObject private var model = JourneyModel()
    @State private var search = ""
    @State private var scope = "全部"
    #if os(macOS)
    @State private var question = ""
    @State private var interpreting = false
    @State private var interpretationError = ""
    @State private var plan: SemanticFilters?
    @State private var result: SemanticResult?
    private struct SemanticResult: Decodable {
        let confirmed, pending: [String]
        let missing: Int
    }

    private var semanticBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                TextField("用一句话找旅行素材", text: $question)
                    .textFieldStyle(.roundedBorder)
                    .disabled(interpreting)
                    .onChange(of: question) { clearSemantic() }
                Button(interpreting ? "解析中…" : "发送并语义查找") {
                    clearSemantic()
                    interpreting = true
                    Task {
                        defer { interpreting = false }
                        do {
                            let provider = try SemanticProviderStore.active()
                            let parsed = try await SemanticSearch.interpret(question, provider: provider)
                            scope = "全部"
                            search = ""
                            plan = parsed
                        } catch { interpretationError = error.localizedDescription }
                    }
                }.disabled(interpreting || question.isEmpty || !model.connected || !model.online)
                SettingsLink { Label("语言模型", systemImage: "gearshape") }
                if plan != nil { Button("清除条件") { clearSemantic() } }
            }
            Text("仅将输入文字、日期和固定字段说明发送给所选模型，可能计费。匹配在本机旅行来源内完成。")
                .font(.caption).foregroundStyle(.secondary)
            if let plan {
                Text(plan.summary).font(.callout.bold())
                if let result {
                    Text("确定匹配 \(result.confirmed.count) 项 · 模型待核实 \(result.pending.count) 项 · 信息不足 \(result.missing) 项")
                }
            }
            if !interpretationError.isEmpty { Text(interpretationError).foregroundStyle(.orange) }
        }
        .task(id: refreshID) {
            guard let plan, model.online else { return }
            do {
                let bytes = try await model.send("discover", plan)
                let response = try JSONDecoder().decode(SemanticResult.self, from: bytes)
                guard !Task.isCancelled else { return }
                result = response
                interpretationError = ""
            } catch {
                if !Task.isCancelled { interpretationError = "本地查找失败，请检查连接与条件。" }
            }
        }
    }

    private var refreshID: String {
        let revisions = model.state?.items.map { $0.id + String($0.version) }.joined(separator: ",") ?? ""
        return [plan?.summary ?? "", revisions, String(model.state?.ready ?? false), String(model.online), String(model.connected)].joined(separator: "|")
    }

    private func clearSemantic() {
        plan = nil
        result = nil
        interpretationError = ""
    }
    #endif
    @State private var picked = Set<String>()
    @State private var allowPreview = true
    @State private var allowOriginal = false
    @State private var copied = false
    private var rows: [JourneyPhoto] {
        (model.state?.items ?? []).filter { row in
            #if os(macOS)
            if plan != nil, result?.confirmed.contains(row.id) != true && result?.pending.contains(row.id) != true {
                return false
            }
            #endif
            let matches = search.split(separator: " ").allSatisfy { row.summary.localizedCaseInsensitiveContains($0) }
            guard matches else { return false }
            switch scope {
            case "待确认": return row.suggested
            case "收藏": return row.favorite
            case "视频": return row.seconds > 0
            case "iPhone": return row.source == "iPhone"
            default: return true
            }
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    #if os(macOS)
                    if let state = model.state { permissions(state) }
                    semanticBar
                    #endif
                    Picker("显示", selection: $scope) {
                        ForEach(["全部", "待确认", "收藏", "视频", "iPhone"], id: \.self) { Text($0) }
                    }.pickerStyle(.segmented)
                    TextField("组合查找，如 泰国 海边 MP4", text: $search)
                        .textFieldStyle(.roundedBorder)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 292), spacing: 18)], spacing: 20) {
                        ForEach(rows) { row in
                            VStack(alignment: .leading) {
                                #if os(macOS)
                                if result?.pending.contains(row.id) == true {
                                    Text("仅模型线索 · 待核实").foregroundStyle(.orange)
                                }
                                #endif
                                JourneyCard(model: model, row: row)
                            }
                        }
                    }
                    if rows.isEmpty { Text("没有符合条件的素材").foregroundStyle(.secondary) }
                }.padding(20)
            }
            .navigationTitle("旅行图库")
        }.task { await model.start() }
        #if os(iOS)
        .scrollDismissesKeyboard(.immediately)
        #endif
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(model.online ? (model.connected ? "已连接" : "正在重连") : "离线整理",
                      systemImage: model.online && model.connected ? "checkmark.circle.fill" : "wifi.slash")
                    .foregroundStyle(model.online && model.connected ? Color.teal : Color.orange)
                Spacer()
                Button(model.online ? "断开" : "重新连接") { model.online.toggle() }
            }
            Text("合成素材 · " + (model.queue.isEmpty ? (model.online && model.connected ? "标签已同步" : "本地无待传修改") :
                                    "待同步 \(model.queue.count) 条")).font(.subheadline)
            if model.conflict, let op = model.queue.first {
                Text("\(op.id) 已在另一端修改。本地待办 \(op.field) · \(op.value)").foregroundStyle(.orange)
                HStack {
                    Button("保留本地修改") { model.resolve(keep: true) }
                    Button("采用另一端") { model.resolve(keep: false) }
                }
            }
            if !model.notice.isEmpty { Text(model.notice).foregroundStyle(.orange) }
            if !model.modelError.isEmpty { Text(model.modelError).foregroundStyle(.red) }
            if model.state?.ready == false { Text("Mac 正在分析合成影像…") }
            #if os(iOS)
            if model.state?.items.contains(where: { $0.id == "phone" }) == false {
                Button("共享此 iPhone 的曼谷合成照预览") {
                    Task {
                        do { try await model.share(original: false) }
                        catch { model.notice = "共享失败，请检查连接。" }
                    }
                }.buttonStyle(.bordered).disabled(!model.online)
            }
            #else
            if let state = model.state, !state.items.contains(where: { $0.id == "pier" }) {
                Button("接入合成文件夹「一日游」") {
                    Task { await model.command("folder", [String: String]()) }
                }
                    .disabled(!model.connected || !model.online)
            }
            if let before = model.state?.before, let after = model.state?.after, model.state?.ready == true {
                if model.state?.items.filter({ $0.source == "旅行" && $0.decision == "yes" }).count ?? 0 < 2 {
                    Text("确认样本不足两张，已暂停个人建议。").foregroundStyle(.orange)
                }
                Text("海边 · 40 张留出图　初始 \(before.description)　当前 \(after.description)")
                    .font(.callout).foregroundStyle(.secondary)
            }
            #endif
        }
    }

    #if os(macOS)
    private struct Approval: Codable {
        let refs: [String]
        let preview, original: Bool
    }

    private func action(_ name: String) {
        copied = false
        picked.removeAll()
        Task { await model.command(name, [String: String]()) }
    }

    private func permissions(_ state: JourneySnapshot) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Agent 取材").font(.headline)
                    Spacer()
                    if let token = state.token, !token.isEmpty {
                        Button(copied ? "已复制授权" : "复制查询授权") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(model.port+":"+token, forType: .string)
                            copied = true
                        }
                        Button("撤销全部访问", role: .destructive) { action("revoke") }
                    } else {
                        Button("允许查询旅行来源") { action("grant") }
                    }
                }
                Text("仅旅行来源 · 不含私密和手机素材 · 撤销无法收回已交付副本").foregroundStyle(.secondary)
                if let query = state.query, !query.isEmpty {
                    Text("最近查询　"+query).font(.callout)
                    Text("仅列出确定匹配，建议和缺失信息单列在 Agent 结果中。").font(.caption)
                    let refs = state.refs ?? [:]
                    if refs.isEmpty { Text("无确定匹配，检查拍摄时间、地点和人工标签。") }
                    ForEach(refs.keys.sorted { (refs[$0] ?? "") < (refs[$1] ?? "") }, id: \.self) { ref in
                        if let row = state.items.first(where: { $0.id == refs[ref] }) {
                            Toggle("\(row.place)  \(row.captured.prefix(10))  \(row.id).\(row.format)", isOn: Binding(
                                get: { picked.contains(ref) },
                                set: { if $0 { picked.insert(ref) } else { picked.remove(ref) } }
                            ))
                        }
                    }
                    HStack {
                        Toggle("预览", isOn: $allowPreview)
                        Toggle("原件", isOn: $allowOriginal)
                        Button("更新所选授权") {
                            let payload = Approval(refs: Array(picked), preview: allowPreview, original: allowOriginal)
                            Task { await model.command("approve", payload) }
                        }.disabled(picked.isEmpty)
                        Text("已授权 \(state.selected?.count ?? 0) 项" +
                             (state.preview == true ? " · 预览" : "") + (state.original == true ? " · 原件" : ""))
                    }
                }
            }.padding(6)
        }.disabled(!model.connected || !model.online)
            .onChange(of: state.query) { picked.removeAll(); allowOriginal = false }
    }
    #endif
}

private struct JourneyCard: View {
    @ObservedObject var model: JourneyModel
    let row: JourneyPhoto
    @State private var entry = ""
    @State private var expanded = false
    @State private var player: AVPlayer?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                Color.secondary.opacity(0.1)
                if let player {
                    VideoPlayer(player: player)
                } else if let data = model.thumbnails[row.id] {
                    #if os(macOS)
                    if let image = NSImage(data: data) { Image(nsImage: image).resizable().scaledToFit() }
                    #else
                    if let image = UIImage(data: data) { Image(uiImage: image).resizable().scaledToFit() }
                    #endif
                } else { Text("预览暂不可用") }
                if row.seconds > 0 && player == nil {
                    Button { Task { await play() } } label: {
                        Image(systemName: "play.circle.fill").font(.largeTitle).foregroundStyle(.white).shadow(radius: 3)
                    }.buttonStyle(.plain).accessibilityLabel("播放视频")
                }
            }.aspectRatio(16/9, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 12))
            HStack {
                Text(row.place.isEmpty ? "地点未知" : row.country+" · "+row.place).font(.headline)
                Spacer()
                Text(row.captured.isEmpty ? "拍摄日期未知" : String(row.captured.prefix(10))).font(.caption)
                Button { model.edit(row, "favorite", row.favorite ? "no" : "yes") } label: {
                    Image(systemName: row.favorite ? "heart.fill" : "heart")
                }.buttonStyle(.plain).accessibilityLabel("收藏")
            }
            Text(row.location).font(.caption).foregroundStyle(.secondary)
            Text(row.status).font(.subheadline.bold()).foregroundStyle(row.suggested ? Color.orange : Color.teal)
            ForEach(model.queue.filter { $0.id == row.id }, id: \.op) { op in
                Text("待同步 · \(op.summary)").font(.caption).foregroundStyle(.orange)
            }
            HStack {
                Button("确认海边") { model.edit(row, "decision", "yes") }
                Button("拒绝") { model.edit(row, "decision", "no") }
                Button("改为湖景") { model.edit(row, "decision", "lake") }
            }.buttonStyle(.bordered).controlSize(.small).disabled(model.conflict)
            DisclosureGroup("信息与整理 · "+row.id+"."+row.format, isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("\(row.width) × \(row.height)" + (row.seconds > 0 ? " · \(row.seconds) 秒" : ""))
                    Text("拍摄 " + (row.captured.isEmpty ? "未知" : row.captured))
                    if !row.imported.isEmpty { Text("导入 "+row.imported) }
                    Text("人工标签 " + row.labels.joined(separator: "、") + "　相簿 " + row.album)
                    if !row.scenes.isEmpty {
                        Text("通用建议 " + row.scenes.map { $0 == "scene.water" ? "水域" : "户外" }.joined(separator: "、"))
                    }
                    TextField("标签或相簿名", text: $entry).textFieldStyle(.roundedBorder)
                    HStack {
                        Button("添加或移除标签") { model.edit(row, "tag", entry); entry = "" }
                        Button("设为相簿") { model.edit(row, "album", entry); entry = "" }
                    }.disabled(entry.isEmpty || entry.count > 40)
                }.font(.caption)
            }.font(.caption)
            #if os(macOS)
            if row.source == "iPhone", row.imported.isEmpty {
                Button(model.state?.requested == true ? "等待 iPhone" : "按需导入这张原件") {
                    Task { await model.command("import", ["id": row.id]) }
                }
            }
            #endif
        }.onDisappear { player?.pause() }
    }

    private func play() async {
        do {
            let bytes = try await model.send("play", ["id": row.id])
            let data = try JSONDecoder().decode(JourneyMedia.self, from: bytes).data
            let file = URL.temporaryDirectory.appending(path: UUID().uuidString+".mp4")
            try data.write(to: file, options: .atomic)
            player = AVPlayer(url: file)
            player?.play()
        } catch { model.notice = "视频暂不可用。" }
    }
}
#endif
