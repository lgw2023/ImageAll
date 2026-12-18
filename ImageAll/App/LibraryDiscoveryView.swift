import SwiftUI

struct LibraryDiscoveryView: View {
    @ObservedObject var session: DiscoverySession
    @ObservedObject var model: LibraryWorkspaceModel
    @Environment(\.dismiss) private var dismiss
    @State private var question = ""
    @State private var viewing: DiscoveryMatch?
    @State private var confirmDelivery = false
    @State private var manual = false
    @State private var useDays = false
    @State private var firstDay = Date()
    @State private var lastDay: Date?
    @State private var fields: [String: String] = [:]

    private var sources: [LibrarySourceSummary] { model.sources.filter { $0.state == .active } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("查找与取材").font(.title2.bold())
                Picker("来源", selection: Binding(get: { session.source }, set: { session.choose($0) })) {
                    Text("请选择图库或文件夹").tag(nil as UUID?)
                    ForEach(sources) { Text($0.displayName).tag(Optional($0.id)) }
                }
                Button("完成") { session.revoke(); dismiss() }.keyboardShortcut(.cancelAction)
            }
            HStack {
                Picker("", selection: $manual) {
                    Text("自然语言").tag(false)
                    Text("手动").tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 145)
                if manual {
                    VStack {
                        HStack {
                            Toggle("指定日期", isOn: $useDays)
                            if useDays {
                                dayPickers
                            } else {
                                field("year", "年")
                                field("month", "月")
                            }
                        }
                        HStack {
                            field("country", "国家")
                            field("place", "地点")
                            field("tag", "标签")
                        }
                        HStack {
                            field("kind", "照片或视频")
                            field("format", "格式，如 mp4")
                            field("minSeconds", "最短秒数")
                            field("maxSeconds", "最长秒数")
                        }
                    }
                } else {
                    TextField("例如，今年在泰国海边拍的视频", text: $question)
                }
                Button(manual ? "本机查找" : "发送并查找") {
                    Task {
                        do {
                            if manual { try await session.search(manualFilters()) }
                            else { try await session.search(question: question) }
                        } catch { session.message = error.localizedDescription }
                    }
                }.disabled(session.source == nil || session.busy)
            }
            Text(manual ? "按 Mac 当地拍摄日期查找，默认今年。指定日期包含首尾两天。按坐标估算的国家或附近城市（20 公里内）需确认。"
                 : "向「设置 → 语言模型」所选服务发送文字、当前日期和字段说明，可能计费。明确的起止日只发送起始年月。默认查今年。")
                .font(.caption).foregroundStyle(.secondary)
            if session.busy && session.exportProgress == nil { ProgressView().controlSize(.small) }
            if let plan = session.filters {
                Text((session.agentQuery ? "Agent 查询 · " : "App 查询 · ") + plan.summary)
                    .font(.headline).textSelection(.enabled)
                let result = session.result
                HStack {
                    Text("确定 \(result.matches.count - result.pendingCount) · 待确认 \(result.pendingCount)")
                    Text(result.missing.keys.sorted().map { "缺少\($0)依据 \(result.missing[$0] ?? 0)" }.joined(separator: " · "))
                        .foregroundStyle(.secondary)
                    if result.truncated { Text("仅显示前 1000 项，请缩小范围").foregroundStyle(.orange) }
                    Spacer()
                    Button("重新核对") { Task {
                        do { try await session.search(plan, fromAgent: session.agentQuery) }
                        catch { session.message = error.localizedDescription }
                    } }.disabled(session.busy)
                }
            }
            List(session.result.matches) { item in
                HStack {
                    Toggle("选择", isOn: Binding(get: { session.selected.contains(item.id) }, set: {
                        if $0 { session.selected.insert(item.id) } else { session.selected.remove(item.id) }
                    })).labelsHidden()
                        .accessibilityLabel("选择 \(item.fileName ?? item.facts.format)")
                        .disabled(item.facts.availability != "available" || session.busy)
                    DiscoveryThumbnail(item: item, model: model)
                    VStack(alignment: .leading) {
                        Text(item.fileName ?? item.facts.format).font(.headline)
                        Text([item.facts.capturedAt, item.facts.place, item.facts.format,
                              item.facts.seconds.map { "\($0) 秒" }].compactMap { $0 }.joined(separator: " · "))
                        Text(item.facts.tags.isEmpty ? "尚无已确认标签" : "已确认 · " + item.facts.tags.joined(separator: "、"))
                            .foregroundStyle(.secondary)
                        if !item.facts.pending.isEmpty {
                            Text("待确认 · " + item.facts.pending.joined(separator: "、")).foregroundStyle(.orange)
                        }
                        if session.filters?.place == nil, let city = item.facts.nearbyCity {
                            Text("附近城市估算 · " + city).foregroundStyle(.secondary)
                        }
                    }.lineLimit(2)
                    Spacer()
                    if item.facts.availability == "available" {
                        Button(item.facts.kind == "video" ? "播放" : "查看") { viewing = item }
                    } else { Text("本机不可用") }
                }
            }.overlay {
                if session.result.matches.isEmpty && !session.busy {
                    Text(session.filters == nil ? "选择来源后查找，或授权本机 Agent 查询" : "没有符合全部条件的素材")
                        .foregroundStyle(.secondary)
                }
            }
            HStack {
                Text("已选 \(session.selected.count) 项")
                if let count = session.exportProgress {
                    ProgressView(value: Double(count), total: Double(session.selected.count))
                    Text("\(count) / \(session.selected.count)")
                    Button("取消导出") { session.cancelExport() }
                } else {
                    Button("导出所选副本…") { session.exportSelection() }
                        .disabled(session.selected.isEmpty || session.busy)
                    if let folder = session.exportedFolder {
                        Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
                    }
                    Text("照片为 JPEG，视频为完整副本。此操作不会向 Agent 新增授权。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Divider()
            agentControls
            Text(session.message).font(.callout).textSelection(.enabled)
        }
        .padding(20).frame(minWidth: 850, idealWidth: 920, minHeight: 610, idealHeight: 680)
        .onChange(of: sources.map(\.id)) {
            if let id = session.source, !sources.contains(where: { $0.id == id }) { session.choose(nil) }
        }
        .sheet(item: viewerPresentation) { item in
            DiscoveryViewer(item: item, model: model, onReturn: closeViewer)
        }
    }

    private var viewerPresentation: Binding<DiscoveryMatch?> {
        Binding(get: { viewing }, set: { next in
            if next == nil { closeViewer() }
        })
    }

    private func closeViewer() {
        if let viewing, viewing.facts.kind == "video" {
            model.videoViewingSession.stop(ifMatching: .init(assetID: viewing.id, revision: viewing.revision))
        }
        viewing = nil
    }

    @ViewBuilder private var agentControls: some View {
        Text("Agent 可查询所选来源的拍摄时间、标签、地名、估算的国家和附近城市及媒体信息。更换来源或关闭窗口会撤销访问，已取得的副本无法收回。")
            .font(.caption).foregroundStyle(.secondary)
        HStack {
            if let grant = session.grant {
                Button("复制查询授权") {
                    let board = NSPasteboard.general
                    board.clearContents()
                    board.setString(grant, forType: .string)
                    board.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
                }
                Button("仅允许预览") { session.allow(.preview) }.disabled(session.selected.isEmpty || session.busy)
                Button("交付所选…") { confirmDelivery = true }.disabled(session.selected.isEmpty || session.busy)
                    .alert("允许 Agent 取得所选创作副本？", isPresented: $confirmDelivery) {
                        Button("取消", role: .cancel) {}
                        Button("允许交付") { session.allow(.delivery) }
                    } message: { Text("照片为 JPEG 派生图。视频为本机完整文件，可能包含位置、声音等原始信息。") }
                Text(session.permission == .delivery ? "可交付" : session.permission == .preview ? "可预览" : "仅查询")
                Spacer()
                Button("撤销全部访问", role: .destructive) { session.revoke() }
            } else {
                Button("允许本机 Agent 查询所选来源") {
                    do { try session.start() } catch { session.message = "本机查询启动失败。" }
                }.disabled(session.source == nil || session.busy)
            }
        }
    }

    private var dayPickers: some View {
        HStack {
            DatePicker("从", selection: $firstDay, displayedComponents: .date)
                .onChange(of: firstDay) { old, new in
                    let calendar = CaptureDays.calendar(.current)
                    if let lastDay, calendar.isDate(old, inSameDayAs: lastDay) || lastDay < calendar.startOfDay(for: new) {
                        self.lastDay = nil
                    }
                }
            DatePicker("至", selection: Binding(get: { lastDay ?? firstDay }, set: { lastDay = $0 }),
                       displayedComponents: .date)
        }
        .environment(\.calendar, CaptureDays.calendar(.current))
        .datePickerStyle(.field)
    }

    private func field(_ key: String, _ title: String) -> some View {
        TextField(title, text: Binding(get: { fields[key] ?? "" }, set: { fields[key] = $0 }))
    }

    private func manualFilters() throws -> SemanticFilters {
        var body: [String: Any] = [:]
        if useDays {
            let style = Date.ISO8601FormatStyle(timeZone: .current).year().month().day()
            body["startDate"] = style.format(firstDay)
            body["endDate"] = style.format(lastDay ?? firstDay)
        }
        for (key, raw) in fields {
            if useDays && (key == "month" || key == "year") { continue }
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }
            switch key {
            case "month", "year": body[key] = Int(value) ?? -1
            case "minSeconds", "maxSeconds": body[key] = Double(value) ?? -1
            case "kind": body[key] = ["照片":"photo", "视频":"video"][value] ?? value
            default: body[key] = value
            }
        }
        return try SemanticFilters.parse(JSONSerialization.data(withJSONObject: body))
    }
}

private struct DiscoveryThumbnail: View {
    let item: DiscoveryMatch
    let model: LibraryWorkspaceModel
    @State private var image: NSImage?
    var body: some View {
        Group {
            if let image { Image(nsImage: image).resizable().scaledToFit() }
            else { Image(systemName: item.facts.kind == "video" ? "film" : "photo") }
        }.frame(width: 84, height: 66)
            .task(id: item) {
                image = nil
                if let bytes = await model.thumbnailData(assetID: item.id, contentRevision: item.revision),
                   !Task.isCancelled { image = NSImage(data: bytes) }
            }
    }
}

private struct DiscoveryViewer: View {
    let item: DiscoveryMatch
    let model: LibraryWorkspaceModel
    let onReturn: () -> Void
    @State private var image: NSImage?
    @State private var loading = true

    var body: some View {
        VStack {
            HStack {
                Text(item.fileName ?? item.facts.kind)
                Spacer()
                Button("返回候选", action: onReturn).keyboardShortcut(.cancelAction)
            }
            if item.facts.kind == "video" {
                LibraryVideoViewer(assetID: item.id, contentRevision: item.revision, model: model)
            } else if let image {
                Image(nsImage: image).resizable().scaledToFit()
                    .accessibilityLabel("照片预览")
            } else if loading { ProgressView() }
            else { Text("预览不可用，请检查来源或原件状态。") }
        }.padding().frame(width: 780, height: 550)
            .task {
                guard item.facts.kind == "photo" else { return }
                defer { loading = false }
                if let data = await model.previewData(assetID: item.id, contentRevision: item.revision) {
                    image = NSImage(data: data)
                }
            }
    }
}
