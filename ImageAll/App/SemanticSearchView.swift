import SwiftUI

struct SemanticModelSettings: View {
    @State private var draft = SemanticProvider()
    @State private var useStory = false
    @State private var savedAddress: String?
    @State private var message = ""
    @State private var example = "帮我剪辑一个今年在泰国海边的小短片"
    @State private var busy = false
    @State private var readable = false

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
                            try SemanticProviderStore.clear()
                            draft = SemanticProvider()
                            savedAddress = nil
                            useStory = false
                            message = "已停用语义查找。时光故事配置保持不变。"
                        } catch { message = error.localizedDescription }
                    }.disabled(!readable)
                }
            }.disabled(busy)
            Section("试解析已保存的模型") {
                TextField("取材需求", text: $example).disabled(busy)
                Text("仅发送文字、当前日期和固定字段说明。明确的起止日只发送起始年月。文字中写出的地点或坐标也会发送。不会附加图库、标签列表或照片。调用可能计费。")
                    .font(.caption).foregroundStyle(.secondary)
                Button(busy ? "解析中…" : "发送并试解析") {
                    busy = true
                    message = ""
                    Task {
                        defer { busy = false }
                        do {
                            let plan = try await SemanticSearch.interpret(example, provider: SemanticProviderStore.active())
                            message = plan.summary
                        } catch { message = error.localizedDescription }
                    }
                }.disabled(busy || example.isEmpty)
            }
            if !message.isEmpty { Text(message).textSelection(.enabled) }
        }
        .formStyle(.grouped)
        .onAppear { load() }
    }

    private func load() {
        readable = false
        do {
            let provider = try SemanticProviderStore.saved()
            draft = provider ?? SemanticProvider()
            savedAddress = provider.flatMap { $0.key.isEmpty ? nil : $0.baseURL }
            draft.key = ""
            useStory = SemanticProviderStore.usesStory
            readable = true
            message = useStory ? "已选择时光故事的连接。" : provider == nil ? "尚未配置语言模型。" : "已读取配置。"
        } catch { message = error.localizedDescription }
    }

    private func save() {
        do {
            if useStory {
                try SemanticProviderStore.selectStory()
            } else {
                var provider = draft
                if provider.key.isEmpty, let existing = try SemanticProviderStore.saved(),
                   existing.baseURL == provider.baseURL {
                    provider.key = existing.key
                }
                try SemanticProviderStore.save(provider)
            }
            load()
            if readable { message = "已保存，未发送请求。" }
        } catch { message = error.localizedDescription }
    }
}
