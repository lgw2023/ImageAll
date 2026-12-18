# ADR-129 · 由用户选择的语言模型与本地取材

目前的旅行图库只接受结构化参数。「时光故事」已有兼容 Chat Completions 的连接，但配置与密钥属于 OpenMontage。把它静默改作检索会扩大已有授权。采用以下分工。

- Mac 设置提供「语言模型」。可独立保存 DeepSeek 或自定义 OpenAI 兼容服务，也可明确选用时光故事的地址、模型和密钥。独立配置与密钥一起存入钥匙串，切换地址不能沿用旧密钥。复用只读，不修改制作配置。普通搜索、启动、保存设置不触发任何模型请求。
- 仅在明确提交时向所选提供方发送用户输入、当地日期及固定字段说明。不发送照片、图库内容、实际标签清单、私有坐标或 Agent 凭据。用户输入中写出的地址、地名或坐标属于请求文字。命令行使用环境变量时仅允许调用 DeepSeek 官方端点。
- 模型将意图转换为白名单字段。时间、地名、用户给定中心点的距离、格式和时长由本地计算。将同义表达归一至标签，通用场景由本地 TinyCLIP 提供证据。人工决定优先。模型线索单列待核实，缺失和无法表达的约束不得变成空条件全库搜索。
- 首个执行端为 ADR-128 的合成旅行图库和 Agent API。Agent 始终受原查询授权、候选复核和分级交付限制。日常图库设置支持配置和试解析，本轮不变更生产目录的 SQL 查询与迁移。正常构建与合成构建的钥匙串隔离。

## 验证

- [DeepSeek 官方更新记录](https://api-docs.deepseek.com/updates/)中 V4.1 Flash 的 API 名称为 `deepseek-flash`。实测官方服务按合成问题输出拍摄年份、国家和标签，未将「剪一个短片」误作素材类型或时长约束。用有效查询授权实跑 CLI 命中普吉岛、甲米各一张照片和一段视频，另有一项待核实、一项缺少信息。验证后撤销授权。
- 在合成 Mac 界面使用本地临时兼容服务和测试密钥，依次保存、重新读取、试解析、查找、清除。校验请求头和模型名称，结果同上。未读取日常时光故事凭据，未对真实照片发起模型请求。
- 离线检查不会调用付费服务。运行以下命令验证请求边界、结构化字段、合成坐标半径、模型证据、人工纠错优先及权限隔离。

```bash
xcrun swiftc -swift-version 6 ImageAll/Application/Story/OpenMontageConfiguration.swift \
    ImageAll/Application/SemanticSearch.swift scripts/demo/verify_semantics.swift -o .build/demo/verify-semantics
.build/demo/verify-semantics
.build/demo/venv/bin/python scripts/demo/test_demo.py
```
