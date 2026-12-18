import SwiftUI

struct SemanticModelSettings: View {
    var store: SemanticProviderStore = .standard
    @State private var target: SemanticProvider.Target?
    @State private var savedDraft = SemanticProvider()
    @State private var savedStory = false
    @State private var draft = SemanticProvider()
    @State private var useStory = false
    @State private var savedAddress: String?
    @State private var message = ""
    @State private var example = "帮我剪辑一个今年在泰国海边的小短片"
    @State private var busy = false
    @State private var readable = false

    private var needsSave: Bool {
        savedStory != useStory || (!useStory && draft != savedDraft)
    }

    var body: some View {
        Form {
            Section("取材与语义查找") {
                #if !IMAGEALL_DEMO
                Toggle("复用时光故事的模型连接", isOn: $useStory)
                #endif
                if useStory {
                    Text("使用 OpenMontage 已保存的接口、模型和密钥。制作参数保持独立。")
                } else {
                    HStack {
                        Button("DeepSeek V4.1 Flash") { draft = SemanticProvider() }
                        Button("本机示例") {
                            draft = SemanticProvider(baseURL: "http://127.0.0.1:11434/v1", model: "")
                        }
                    }
                    TextField("兼容接口地址", text: $draft.baseURL)
                        .onChange(of: draft.baseURL) { draft.key = "" }
                    TextField("模型名称", text: $draft.model)
                    SecureField(savedAddress == draft.baseURL ? "已保存，留空沿用原密钥" : "API Key", text: $draft.key)
                    Text("支持 OpenAI Chat Completions 和 JSON 输出。远程接口要求 HTTPS。本机 HTTP 可不填密钥。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button("保存配置") { save() }.disabled(!readable)
                    Button("重新读取") { load() }
                    Button("移除独立配置并停用", role: .destructive) {
                        do {
                            try store.clear()
                            load()
                            message = "已停用语义查找。时光故事配置保持不变。"
                        } catch { message = error.localizedDescription }
                    }.disabled(!readable)
                }
            }.disabled(busy)
            Section("试解析已保存的模型") {
                if needsSave {
                    Text("配置有改动。请先保存，或重新读取已保存的配置。")
                } else if let target {
                    Text("接收方 · " + target.label).textSelection(.enabled)
                }
                TextField("取材需求", text: $example).disabled(busy)
                Text("仅发送文字、当前日期和固定字段说明。明确的起止日只发送起始年月。文字中写出的地点或坐标也会发送。不会附加图库、标签列表或照片。调用可能计费。")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button(busy ? "解析中…" : "发送并试解析") { tryExample() }
                        .disabled(busy || example.isEmpty || needsSave || target == nil)
                    Text(message).textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { load() }
        .onChange(of: needsSave) { if needsSave { message = "" } }
    }

    private func tryExample() {
        guard !needsSave, let target, !busy else { return }
        do {
            let provider = try store.checked(target)
            busy = true
            message = ""
            Task {
                defer { busy = false }
                do {
                    let plan = try await SemanticSearch.interpret(example, provider: provider)
                    message = plan.summary
                } catch { message = error.localizedDescription }
            }
        } catch {
            load()
            message = error.localizedDescription
        }
    }

    private func load() {
        readable = false
        target = nil
        do {
            let provider = try store.saved()
            draft = provider ?? SemanticProvider()
            savedAddress = provider.flatMap { $0.key.isEmpty ? nil : $0.baseURL }
            draft.key = ""
            savedDraft = draft
            useStory = store.usesStory()
            savedStory = useStory
            readable = true
            target = useStory ? try store.story().target : try provider?.target
            message = useStory ? "已选择时光故事的连接。" : provider == nil ? "尚未配置语言模型。" : "已读取配置。"
        } catch { message = error.localizedDescription }
    }

    private func save() {
        do {
            if useStory {
                try store.selectStory()
            } else {
                var provider = draft
                if provider.key.isEmpty, let existing = try store.saved(),
                   existing.baseURL == provider.baseURL {
                    provider.key = existing.key
                }
                try store.save(provider)
            }
            load()
            if target != nil { message = "已保存，未发送请求。" }
        } catch { message = error.localizedDescription }
    }
}
