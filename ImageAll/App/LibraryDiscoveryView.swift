import SwiftUI

struct LibraryDiscoveryView: View {
    @ObservedObject var session: DiscoverySession
    @ObservedObject var model: LibraryWorkspaceModel
    @Environment(\.dismiss) private var dismiss
    @State private var question = ""
    @State private var viewing: DiscoveryMatch?
    @State private var confirmDelivery = false
    @State private var manual = false
    @State private var configuringModel = false
    @State private var useDays = false
    @State private var firstDay = Date()
    @State private var lastDay: Date?
    @State private var fields: [String: String] = [:]
    @State private var tagScope: TagScope?

    private struct TagScope: Identifiable {
        let id: UUID
        let period: SemanticFilters
    }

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
                            Picker("场景", selection: $fields["scene"]) {
                                Text("不限场景").tag(nil as String?)
                                ForEach(DiscoveryScene.all.filter { !$0.legacy || $0.id == fields["scene"] }) { scene in
                                    Text(scene.title).tag(Optional(scene.id))
                                }
                            }.labelsHidden().frame(width: 158)
                        }
                        HStack {
                            field("country", "国家")
                            field("place", "地点")
                            field("tag", "个人标签")
                            Button("已用标签") {
                                guard let source = session.source else { return }
                                do {
                                    tagScope = TagScope(id: source, period: try .tagPeriod(manualFields(datesOnly: true)))
                                } catch { session.message = error.localizedDescription }
                            }.disabled(session.source == nil || session.busy)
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
                            if manual {
                                let data = try JSONSerialization.data(withJSONObject: manualFields())
                                try await session.search(SemanticFilters.parse(data))
                            } else { try await session.search(question: question) }
                        } catch { session.message = error.localizedDescription }
                    }
                }.disabled(session.source == nil || session.busy || (!manual && session.target == nil))
            }
            if !manual {
                HStack {
                    Button("语言模型…") { configuringModel = true }.disabled(session.busy)
                    if let target = session.target {
                        Text("接收方 · " + target.label).lineLimit(1).help(target.label)
                    } else {
                        Text(session.modelIssue ?? "正在读取模型配置…").foregroundStyle(.secondary)
                    }
                }.font(.callout)
                .onAppear { session.refreshModel() }
            }
            Text(manual ? "按 Mac 当地拍摄日期查找，默认今年。指定日期包含首尾两天。按坐标估算的国家或附近城市（20 公里内）需确认。"
                 : "向上方服务发送文字、当前日期和字段说明，可能计费。明确的起止日只发送起始年月。默认查今年。")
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
                        .disabled(!item.facts.canAttemptLocalRead || session.busy)
                    DiscoveryThumbnail(item: item, model: model)
                    VStack(alignment: .leading) {
                        HStack {
                            Text(item.fileName ?? item.facts.format).font(.headline)
                            switch item.facts.origin {
                            case .folder: EmptyView()
                            case .applePhotos:
                                Text(item.facts.canAttemptLocalRead ? "Apple 照片 · 打开时核对本机可用性" : "Apple 照片")
                                    .foregroundStyle(.secondary)
                            case .iPhoneArchive:
                                Text("iPhone 导入 · Mac 归档副本").foregroundStyle(.secondary)
                            }
                        }
                        Text([item.facts.capturedAt, item.facts.place, item.facts.format,
                              item.facts.seconds.map { "\($0) 秒" }].compactMap { $0 }.joined(separator: " · "))
                        let confirmed = item.facts.tags + item.facts.scenes.compactMap { DiscoveryScene.lookup($0)?.title }
                        Text(confirmed.isEmpty ? "尚无已确认标签" : "已确认 · " + confirmed.joined(separator: "、"))
                            .foregroundStyle(.secondary)
                        if !item.facts.pending.isEmpty {
                            Text("待确认 · " + item.facts.pending.joined(separator: "、")).foregroundStyle(.orange)
                        }
                        if session.filters?.place == nil, let city = item.facts.nearbyCity {
                            Text("附近城市估算 · " + city).foregroundStyle(.secondary)
                        }
                    }.lineLimit(2)
                    Spacer()
                    if item.facts.canAttemptLocalRead {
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
        .task(id: session.id) { await session.followTagChanges() }
        .onChange(of: sources.map(\.id)) {
            if let id = session.source, !sources.contains(where: { $0.id == id }) { session.choose(nil) }
        }
        .onChange(of: session.source) { tagScope = nil }
        .sheet(isPresented: $configuringModel, onDismiss: { session.refreshModel() }) {
            VStack {
                SemanticModelSettings(store: session.models)
                HStack {
                    Spacer()
                    Button("返回取材") { configuringModel = false }.keyboardShortcut(.cancelAction)
                }.padding([.horizontal, .bottom])
            }.frame(width: 680, height: 620)
        }
        .sheet(item: $tagScope) { scope in
            DiscoveryTagPicker(catalog: session.catalog, source: scope.id, period: scope.period) { row in
                if session.source == scope.id {
                    if let scene = row.scene { fields["scene"] = scene }
                    else { fields["tag"] = row.name }
                }
                tagScope = nil
            }
        }
        .sheet(item: viewerPresentation) { item in
            DiscoveryViewer(item: item, model: model, session: session, onReturn: closeViewer)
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
        Text("Agent 可查询所选来源的类别、拍摄时间、标签及其计数、地名、估算的国家和附近城市及媒体信息。更换来源或关闭窗口会撤销访问，已取得的副本无法收回。")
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

    private func manualFields(datesOnly: Bool = false) -> [String: Any] {
        var body: [String: Any] = [:]
        if useDays {
            let style = Date.ISO8601FormatStyle(timeZone: .current).year().month().day()
            body["startDate"] = style.format(firstDay)
            body["endDate"] = style.format(lastDay ?? firstDay)
        }
        for (key, raw) in fields {
            let calendarField = key == "month" || key == "year"
            if (calendarField && useDays) || (!calendarField && datesOnly) { continue }
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }
            switch key {
            case "month", "year": body[key] = Int(value) ?? -1
            case "minSeconds", "maxSeconds": body[key] = Double(value) ?? -1
            case "kind": body[key] = ["照片":"photo", "视频":"video"][value] ?? value
            default: body[key] = value
            }
        }
        return body
    }
}

private struct DiscoveryTagPicker: View {
    let catalog: LibraryDiscovery
    let source: UUID
    let period: SemanticFilters
    let select: (LibraryDiscovery.TagUsage) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [LibraryDiscovery.TagUsage]?
    @State private var failed = false
    @State private var search = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("已用标签 · \(period.summary)").font(.headline)
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("仅按所选来源和拍摄日期统计已接受的标签。选标签后可继续调整其他条件。")
                .foregroundStyle(.secondary)
            if let rows {
                let filtered = rows.filter { search.isEmpty || $0.name.localizedStandardContains(search) }
                TextField("搜索标签", text: $search)
                List(filtered) { row in
                    Button {
                        select(row)
                    } label: {
                        HStack {
                            Text(row.id.label).lineLimit(2)
                            Spacer()
                            Text("照片 \(row.photo) · 视频 \(row.video)").foregroundStyle(.secondary)
                                .monospacedDigit().fixedSize()
                        }.padding(.vertical, 4).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel("填入标签「\(row.id.label)」")
                        .accessibilityValue("照片 \(row.photo)，视频 \(row.video)")
                }.overlay {
                    if filtered.isEmpty {
                        Text(rows.isEmpty ? "这段时间没有已接受的标签" : "没有匹配的标签").foregroundStyle(.secondary)
                    }
                }
            } else if failed {
                Text("无法读取已用标签。请核对来源后重试。")
            } else { ProgressView("正在统计标签…") }
            Spacer(minLength: 0)
        }
        .padding(20).frame(width: 490, height: 400)
        .task {
            do { rows = try await catalog.tagUsage(source: source, period: period) }
            catch { failed = true }
        }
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
    @ObservedObject var session: DiscoverySession
    let onReturn: () -> Void
    @State private var image: NSImage?
    @State private var loading = true
    @State private var cloudOnly = false

    var body: some View {
        VStack {
            HStack {
                Text(item.fileName ?? item.facts.kind)
                Spacer()
                Button("返回候选", action: onReturn).keyboardShortcut(.cancelAction)
            }
            if item.facts.kind == "video" {
                LibraryVideoViewer(assetID: item.id, contentRevision: item.revision, model: model,
                    evidenceSource: .discovery(session.pendingSuggestions(for: item).first(where: \.isPersonal)))
            } else if let image {
                Image(nsImage: image).resizable().scaledToFit()
                    .accessibilityLabel("照片预览")
            } else if loading { ProgressView() }
            else if cloudOnly {
                ContentUnavailableView("本机没有可用的照片预览", systemImage: "icloud",
                    description: Text("需要从 iCloud 获取。查找与取材不会自动下载照片。"))
                    .accessibilityIdentifier("discovery.cloudOnly")
            } else { Text("预览不可用，请检查来源或原件状态。") }
            if !item.suggestions.isEmpty {
                DiscoveryReview(item: item, model: model, session: session,
                                playback: model.videoViewingSession, photoReady: image != nil)
            }
        }.padding().frame(width: 780, height: 550)
            .task {
                guard item.facts.kind == "photo" else { return }
                defer { loading = false }
                do {
                    let payload = try await model.localPreviewPayload(assetID: item.id, contentRevision: item.revision)
                    image = NSImage(data: payload.data)
                } catch PhotosLibraryError.cloudOnly {
                    cloudOnly = true
                } catch { image = nil }
            }
    }
}

private extension DiscoverySession {
    func pendingSuggestions(for item: DiscoveryMatch) -> [DiscoveryMatch.Suggestion] {
        guard let current = result.matches.first(where: { $0.id == item.id }),
              current.revision == item.revision else { return [] }
        return item.suggestions.filter { $0.sourceID == source && current.suggestions.contains($0) }
    }
}

private struct DiscoveryReview: View {
    let item: DiscoveryMatch
    let model: LibraryWorkspaceModel
    @ObservedObject var session: DiscoverySession
    @ObservedObject var playback: LibraryVideoViewingSession
    let photoReady: Bool
    @State private var saving = false
    @State private var feedback = ""

    private var mediaReady: Bool {
        if item.facts.kind == "photo" { return photoReady }
        return playback.identity == .init(assetID: item.id, revision: item.revision) && playback.state == .ready
    }

    private var pending: [DiscoveryMatch.Suggestion] {
        session.pendingSuggestions(for: item)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            if saving {
                Text("正在保存标签决定…")
            } else if !feedback.isEmpty {
                Text(feedback)
            } else if pending.isEmpty {
                Text("候选已更新，请返回核对。")
            }
            ForEach(pending) { suggestion in
                HStack {
                    Text("模型建议").foregroundStyle(.secondary)
                    Text(suggestion.label).lineLimit(2).help(suggestion.label)
                    Spacer()
                    Button("接受") { decide(.accepted, suggestion) }
                        .accessibilityLabel("接受建议「\(suggestion.label)」")
                    Button("拒绝") { decide(.rejected, suggestion) }
                        .accessibilityLabel("拒绝建议「\(suggestion.label)」")
                }
            }
        }
        .disabled(!mediaReady || saving || session.busy)
    }

    private func decide(_ decision: PersistableTagDecision, _ suggestion: DiscoveryMatch.Suggestion) {
        guard mediaReady, !saving, !session.busy, pending.contains(suggestion) else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await model.reviewDiscoverySuggestion(suggestion, on: item, decision: decision)
                feedback = (decision == .accepted ? "已接受" : "已拒绝") + "「\(suggestion.label)」。"
            } catch CatalogQueryError.tagUndoConflict {
                feedback = "素材或标签已变化，未保存。请返回候选重新核对。"
            } catch {
                feedback = "标签决定未保存，请稍后重试。"
            }
        }
    }
}
