# ImageAll 生产 standard 模型准入规格

> 状态：Evidence verifier implemented；Places365 ResNet18 **已于 2026-07-24 由项目所有者正式拒绝作生产 standard 包候选**，归档为不可升级的 `research` 证据<br>
> 日期：2026-07-20（初版）；2026-07-24（产品拒绝）<br>
> 适用范围：阶段 5 的生产 standard scene pack 准入；Places365 仅作历史研究档案

## 1. 目标与停止位置

本规格把“公开模型可下载”与“ImageAll 可以安装并发布该模型”分成两个明确状态。候选只有在来源、
许可证、权重、预处理、评测集、校准、Core ML 转换和目标 Mac 资源证据全部通过后，才能成为
`approvedSuggestedOnly` 的生产 standard pack。任一证据缺失都必须 fail closed。

本规格不授权：

- 自动下载模型、数据集或许可证不明确的图片；
- 读取 `user/`、`/Volumes/HDD2`、任何 `.photoslibrary` 或真实用户照片；
- 把候选接入 App、替换现有 `imageall-public-fixture@pack-v1`，或创建模型安装 UI；
- 启用 `autoAssigned`。首个生产包即使获批也只能进入 Review Queue；
- **继续把 Places365 ResNet18 当作可关闭的生产候选**（见 §2.4）。

## 2. 候选档案

归档候选固定为 CSAILVision Places365 ResNet18。以下字段与证据仅用于复现既有 `research` 判定，
**不得**再作为生产推进基线；不接受仅凭文件名、默认分支或第三方模型卡“补齐许可”后复活该候选：

| 字段 | 冻结值 |
|---|---|
| 上游仓库 | `https://github.com/CSAILVision/places365` |
| 上游 commit | `8a953ed56438726dc98bdef3796d042e7f1f171e` |
| 官方权重 URL | `http://places2.csail.mit.edu/models_places365/resnet18_places365.pth.tar` |
| 官方响应元数据 | `Content-Length=45506139`；`Last-Modified=2017-07-10T18:17:11Z`；`ETag="2b65e5b-553fa97795360"` |
| 官方权重 SHA-256 | `2f4759217d470da2b803f8f66cd4488a066406b555a5fb95ee9a4663f9f05588`；2026-07-20 已以 MIT 官方 URL 实际返回字节复核，文件大小 `45,506,139` bytes |
| 架构 | torchvision ResNet18，365 logits |
| 预处理 | RGB；resize `256×256`；center crop `224×224`；`ToTensor`；mean `[0.485,0.456,0.406]`；std `[0.229,0.224,0.225]` |
| provider identity（归档） | `places365-resnet18`；**永久不得**写入可安装 production manifest |
| model identity（归档） | `csailvision/places365-resnet18`；仅出现在 research 报告与证据 |
| preprocessing revision（归档） | `places365-resnet18-center-crop-v1` |

官方字节证据已由项目所有者提供并迁入只读目录
`ModelBackend/research/inputs/places365/20260720T020727Z/`。该目录中的 `curl-metadata.txt`、
`response-headers.txt`、伴随 SHA 文件与实际 checkpoint 共同证明 URL、HTTP 200、Content-Type、
Content-Length、Last-Modified、ETag、文件大小和 SHA-256；不得重新下载或用第三方镜像替换该输入。
原始 checkpoint 只属于研究输入，永不进入 Xcode resource 或 App bundle。

上游小文件也固定到同一 commit，并在获取或生成 mapping 时复核：

| 文件 | SHA-256 |
|---|---|
| `README.md` | `1de70ec4bb303cc7e8ab569bbdb7ab835112ee5c16cdbb73328acbb33895b521` |
| `LICENSE` | `d4e65e5f2171ee6cca57b0f15ef1da5f11e91a170b6f4511342574b8e2d046c2` |
| `categories_places365.txt` | `2affba635eb657e7ca95f4e6cc69bd9fac29ef4c32aeb83cafdfcd06ec6a1ea6` |
| `IO_places365.txt` | `49f8c7fbeeb70deb055c040a1807a95b234bbac92902e1b6edfffbdd8411e1f1` |
| `run_placesCNN_basic.py` | `bd9a53ec5e833017dca380fb71aed7fa3485f3ca8733eb16055048a7f72bdd8b` |

### 2.1 许可证判定

- 仓库代码的 `LICENSE` 是 MIT；
- 固定 commit 的 README 对预训练权重只声明 Creative Commons Attribution（`CC BY`），没有给出
  版本号或完整许可证文本；因此暂记为
  `LicenseRef-Places365-Pretrained-CC-BY-Unversioned`，不得伪写成 `CC-BY-4.0`；
- 官方 Places 项目主页又把数据库和已训练 CNN 描述为供 academic research / education 使用；数据下载
  条款进一步限定为 non-commercial research / education。它们不能与未标版本的 `CC BY` 静默合并成
  产品分发许可，当前按更保守边界处理；
- 任何内部 benchmark 都必须保留上游项目页、论文和作者归属；
- 在权重许可证版本和分发义务被完整记录前，候选不得进入可再分发 App/package。第三方镜像的
  `MIT` 或自称 `CC-BY-4.0` 元数据不能扩大上游权重授权。

### 2.2 不可信 artifact 边界

上游 `.pth.tar` 是旧版 PyTorch checkpoint。研究环境只允许在隔离临时目录中以当前 PyTorch
`weights_only=True` 加载；若安全加载失败，候选直接拒绝，不得回退任意 pickle 反序列化。
产品包只能包含重新导出的、manifest 覆盖且经过 SHA-256 校验的 Core ML artifact，不包含原始
`.pth.tar`。对已产品拒绝的 Places365 候选，连上述隔离加载也**不再授权**（见 §2.4）。

### 2.3 第二候选只读资源预筛

固定 revision `94dffa8cb1179de3e03f091dbc3917e5d5a9ae84` 的
`google/siglip2-base-patch32-256` 官方 Hugging Face 仓库标记 Apache-2.0，但仓库约 1.55 GB，主
`model.safetensors` 约 1.51 GB。它远超首包 80 MiB artifact 门，因此不下载、不走直接 production
pack 路径，继续只作为 teacher/开放词表研究候选。未来若裁剪视觉塔、量化或蒸馏得到较小产物，必须
作为新的 model/conversion revision 重新走全部准入；源文件大小不能冒充最终 Core ML 实测值。

### 2.4 产品处置：正式拒绝作生产包候选（2026-07-24）

项目所有者于 2026-07-24 决定：**Places365 ResNet18 正式拒绝作为 ImageAll 生产 standard 包候选。**

处置边界：

1. **准入机状态**：离线 verifier 对 tracked 报告继续稳定输出 `research`（原因含
   `weights_license_unverified` / `dataset_unverified`）；产品拒绝不等于把报告伪造成
   `rejected` 质量门失败，也不等于补齐许可后可升到 `evaluationReady`；
2. **禁止升级**：不得为该候选补写版本化许可证、下载 Places2/Places365 验证图、加载
   `.pth.tar`、转换 Core ML、生成 standard pack，或替换 `imageall-public-fixture@pack-v1`；
3. **研究输入保留**：`ModelBackend/research/inputs/places365/` 与既有官方字节证据只读保留，
   供审计与复现，永不进入 Xcode resource / App bundle；
4. **公开验证门关闭方式**：不再等待 Places365 专用公开验证集；blocker manifest 改为记录
   “因产品拒绝而永久不适用”，不是“待补齐后即可评测”；
5. **下一生产候选**：必须另开产品决策，选择**许可版本完整、再分发义务可核验、公开评测集许可
   允许本用途**的场景模型；SigLIP2 等超体积 teacher 仍不是首包路径。

## 3. 准入状态机

候选只有以下状态：

1. `research`：允许保存来源元数据和规格；禁止下载、转换、安装或推理；
2. `evaluationReady`：官方字节 SHA-256、许可证文本/义务和评测集 manifest 已验证；允许在独立临时
   目录运行离线 benchmark，不允许 App 安装；
3. `approvedSuggestedOnly`：第 4 节全部通过；允许生成新的、不可变 standard pack，但策略只能是
   `suggested`；
4. `rejected`：安全加载、来源、许可证、质量、转换或资源任一硬门失败。

状态只允许由完整证据重新计算，不接受人工把缺字段报告标成 approved。新的上游 commit、权重 SHA、
类别顺序、预处理、ontology、mapping 或 policy 都是新候选，不能沿用旧证据。

Places365 ResNet18 的 tracked 报告当前判定为 `research`，并已另加 **产品级永久拒绝**（§2.4）：官方权重
字节 SHA-256 已 verified，但许可版本/再分发义务与公开验证集从未关闭，且项目所有者决定不再尝试关闭。
后续生产标准包必须引入**新的**候选档案，不得复活本归档候选。

## 4. 评测与批准门

### 4.1 数据安全和可复现性

- 准确率/校准集必须是公开、允许本用途且有固定 revision 的场景图片集；manifest 至少记录 dataset
  ID/revision、split、每个文件 SHA-256、许可文件 SHA-256、ground-truth label 和样本唯一 ID；
- 数据不提交进本仓库，不记录本机绝对路径；报告只记录 manifest SHA、聚合指标和错误码；
- calibration 与 holdout 按 manifest 中稳定 ID 预先分离，禁止看过 holdout 后改 mapping 或阈值；
- 程序生成 RGB 只用于 loader、预处理、确定性和 Core ML parity，不得计入准确率或覆盖率；
- 禁止使用受保护照片、用户目录库纠错或网络抓取后许可不明的图片。

### 4.2 质量门

provider 先在冻结的 365 类 holdout 上报告 top-1/top-5 accuracy 和混淆矩阵；这些指标只用于发现
权重、类别顺序和预处理错误，不直接成为 ImageAll 标签质量。

ImageAll mapping 必须另做 concept-level 评测：

- mapping 只引用固定 `categories_places365.txt` 的 label，且只映射到已发布 ontology concept；
- calibration split 只用于选择每个 concept 的 `suggest_at`；首包 `auto_assign_at = null`；
- holdout micro precision `>= 0.80`，每个启用 concept precision `>= 0.65`；
- holdout micro coverage `>= 0.20`，并报告每个 concept 的 support、precision、recall 和 coverage；
- 任一 concept support `< 25` 时不得进入首包；不得用 macro/micro 聚合掩盖单 concept 失败；
- score 不能显示为概率；若进行温度缩放，必须同时报告未校准/校准 ECE 和拟合 split，不能跨
  provider 或 revision 复用温度。

未达到上述门可以保留研究报告，但结果必须是 `rejected`，不得降低门槛后复用同一 holdout。

### 4.3 Core ML 与资源门

- 固定输入为 `1×3×224×224 float32`，输出为 `1×365 float32` logits；
- PyTorch 与 Core ML 在整个公开 holdout 及至少 8 张程序生成边界图上，每张 cosine `>= 0.999`、
  relative L2 `<= 0.02`，top-1 必须完全一致；
- `.mlpackage` 及编译产物都要以内容 SHA-256 进入 manifest，转换过程不得联网补取权重；
- 当前目标 Apple Silicon Mac 上：模型 artifact `<= 80 MiB`、冷加载 `<= 2 s`、单图预热后
  median `<= 50 ms`、p95 `<= 100 ms`、峰值 RSS 增量 `<= 350 MiB`；
- “冷加载”从 Python/Core ML runtime 依赖初始化完成后开始，覆盖 manifest/checksum 校验与
  `MLModel`/`CompiledMLModel` 装载；依赖初始化时长必须另列，不能并入后再静默忽略。RSS 基线同样在
  依赖初始化和程序生成输入准备后、模型装载前采集。端到端“新进程启动 → 服务 ready”是独立产品门，
  不得用本模型加载指标冒充；
- 分别记录 `CPU_ONLY` 和 `ALL`。`ALL` 通过不等于实际 ANE 调度；在独立 ANE 门关闭前不得宣称 ANE；
- 1000 次程序生成输入顺序推理必须零崩溃、零非有限输出，且不创建来源侧文件。

### 4.4 App 与 package 门

- 新 package 的 manifest、ontology、mapping、policy、license 和 Core ML artifact 通过现有严格 loader；
- capability 返回的 manifest/weights/ontology/provider/mapping/policy 完整身份与 App 内唯一批准 package
  精确一致；
- 单图和全库仍在任何安装、读图、入队和旧结果清理前完成 capability 门；POST/任务发布保留第二身份门；
- 全部结果固定 `pendingReview`/`suggested`，人工接受或拒绝继续覆盖机器结果；
- optional 模块缺失或候选被拒绝时，浏览、人工标签、Feature Print、personal 路径和现有 fixture 回归
  不受影响；
- 自动化只使用临时目录、公开 fixture 和程序生成图片，Apple Development 串行全量测试、Debug build
  与 strict codesign 必须通过。

## 5. 机器可验收证据契约

`1699138` 已实现离线 verifier，不下载或运行模型。输入报告必须显式提供：候选 identity、全部
来源/许可证/权重 SHA、dataset manifest SHA、样本计数、provider 指标、逐 concept 指标、Core ML
parity、资源指标和 pack validation 结果。verifier 必须：

- 严格拒绝未知字段、缺字段、非法或 uppercase SHA-256、非有限数值和重复 concept；
- 根据第 3～4 节计算状态，不能相信输入中的 `approved` 布尔值；
- 任一已经 measured 的硬门失败应立即得到 `rejected`；其他门尚未 measured 不能把已知失败降级为
  `evaluationReady`；
- 输出不含路径的稳定 JSON decision 和逐门 reason code；
- `approvedSuggestedOnly` 返回退出码 0；证据完整但未过门返回 2；畸形报告返回 3；
- 当前 Places365 候选 fixture 虽已复核官方权重 SHA，但因许可证版本/产品分发义务和公开数据 manifest
  未 verified，必须稳定得到 `research`，且不生成 standard pack；2026-07-24 起另记产品永久拒绝，
  禁止任何“补许可后继续评测”的实施切片。
- `ModelBackend/research/manifests/places365-public-validation-20260720.json` 现为产品拒绝后的
  permanent blocker：它固定记录 Places365 公开验证门**永久不适用**，`items` 必须为空。该文件不是
  dataset manifest、评测结果或 `evaluationReady` 证据。

CLI 为 `imageall-verify-standard-admission --report <json>`；批准返回 0，研究/待评测/拒绝返回 2，畸形
报告返回 3。仓库内 `places365-resnet18-research-v1.json` 固定当前候选证据并稳定返回 `research`。

验收为 verifier 定向 `21 passed`、Backend 全量 `141 passed, 2 skipped`；compileall、sdist 和 wheel
build 通过。测试和 fixture 不含图片、模型权重或本机路径，未下载模型/数据集，未读取受保护数据。

后续生产标准包只能针对**新候选**由显式、已审核的许可与公开数据输入推进。Places365 官方许可表述
相互不充分，且已产品拒绝；因此不得加载其 checkpoint、转换或产品接入。新候选若获准进入
`evaluationReady`，runner 也只能在隔离临时目录以 `torch.load(..., weights_only=True)` 使用已批准
只读输入，禁止任意 pickle 回退。

## 6. 主要来源

- CSAILVision Places365 固定仓库：
  `https://github.com/CSAILVision/places365/tree/8a953ed56438726dc98bdef3796d042e7f1f171e`
- 固定 README（模型来源、预处理示例、权重许可声明）：
  `https://raw.githubusercontent.com/CSAILVision/places365/8a953ed56438726dc98bdef3796d042e7f1f171e/README.md`
- 固定代码许可证：
  `https://raw.githubusercontent.com/CSAILVision/places365/8a953ed56438726dc98bdef3796d042e7f1f171e/LICENSE`
- Places 项目主页和数据条款：`https://places2.csail.mit.edu/`、
  `https://places2.csail.mit.edu/download-private.html`
- SigLIP2 固定 revision：
  `https://huggingface.co/google/siglip2-base-patch32-256/tree/94dffa8cb1179de3e03f091dbc3917e5d5a9ae84`
- Places365 论文：`https://arxiv.org/abs/1610.02055`

## 2026-11-30 首包候选复核

首包拟使用已有概念「户外」和「水域」，面向出游与水边照片的人工审核。首选 TinyCLIP 的 224 像素视觉编码器加冻结的 365 类文本向量；后者需要在查看留出集前固定提示词、类序和映射。两项概念分别适用 §4.2 的支持数和精度门槛。当前停在公开评测数据门。

| 候选 | 固定来源与证据 | 本轮处置 |
|---|---|---|
| TinyCLIP ViT-8M/16 Text-3M，YFCC15M | [权重和作者模型卡 a2a8c6ea](https://huggingface.co/wkcn/TinyCLIP-ViT-8M-16-Text-3M-YFCC15M/tree/a2a8c6eaa2549ad66eb7c31b85022bf58273a26c)，[上游许可全文](https://github.com/microsoft/Cream/blob/4a13c4091e78f9abd2160e7e01c02e48c1cf8fb9/TinyCLIP/LICENSE) | 模型卡标 MIT，分发时随附版权与许可。已取得并复核 safetensors 原始 93,812,468 字节及 SHA-256。该文件包含图文双塔；视觉塔加类向量的编译体积仍待测。verifier 返回 research，原因 dataset_unverified。 |
| Apple MobileCLIP-S0 | [权重版本 71aa3e13 及许可证](https://huggingface.co/apple/MobileCLIP-S0/blob/71aa3e13dda93115871afbd017336535ba29886c/LICENSE) | Apple 的模型研究许可限定非商业科学研究，明确排除产品开发，衍生模型同样受限。使用这一版需要权利人另授产品用途。仅核对元数据和条款。 |
| timm MobileNetV3 Small 100 LAMB | [权重版本 76b303ec](https://huggingface.co/timm/mobilenetv3_small_100.lamb_in1k/tree/76b303ec28c466e9df37f4745dfb7aef20ab87ae) | 模型卡标 Apache-2.0，safetensors 为 10,241,912 字节，现有分类头输出 1,000 个 ImageNet 类。需要另有许可可核验的场景训练集、365 类新分类头及独立留出集。 |

[Places365-Standard](https://places2.csail.mit.edu/download.html) 有对应的场景真值，但官方将旧版获取限定为研究申请，现有证据没有覆盖本产品评测的授权。[Open Images V7](https://storage.googleapis.com/openimages/web/download_v7.html) 的人工标签采用另一套词表。对照公开类名文件（SHA-256 为 `84a4373a0efb7fd6d93fe19b0e7ceb6c1b855c233d13b9b78a9a33655c9fdce3`），把斜线与下划线转为空格并忽略大小写，仅 130/365 个场景名直接匹配。其余 235 项需要独立审核对应关系和图像级真值；词名匹配本身也不能证明场景类别。[数据发布方](https://storage.googleapis.com/openimages/web/factsfigures.html) 对标注给出 CC BY 4.0，图像列作 CC BY 2.0 并要求使用者逐张核实授权。

解除数据门需要一份可用于产品评测的冻结场景数据，含 365 类真值、每图唯一 ID、内容与许可摘要、来源与署名、预先分开的校准和留出集，并为两个拟启用概念各保留至少 25 个支持样本。此次没有取得满足这些条件的数据，权重只做文件摘要校验。未测量的质量、校准、转换一致性、实际包体积、冷加载和资源指标均保持未测。Mac 的精确能力校验仍使用原有获准身份，未安装候选或写入审核决定。

从仓库根目录可复核本次准入判断。预期退出码为 2。

```sh
PYTHONPATH=ModelBackend/src python3 -c 'from imageall_model_backend.standard_admission_cli import main; raise SystemExit(main())' --report ModelBackend/fixtures/standard-admission/tinyclip-yfcc15m-research-v1.json
```

### 自建公开场景评测集和 TinyCLIP commons-v1 准入

本轮采用 Wikimedia Commons 上许可明确的照片。每张入选照片留存作者、署名、许可原文摘要、文件页 revision、原文件标识、实测图像 SHA-256 及画面审核理由。转载照片另存原始授权证据。检索词只用于发现候选，审核以画面和可核对的来源说明确定场景。数据和逐图记录保存在仓库外。照片由同一审核方逐张判定，场景分层样本反映本评测集，不能估计日常图库的场景分布。

在运行模型前冻结提示词、类序、映射、分组和阈值选择规则。749 张入选照片中，校准集 266 张，留出集 483 张、365 类。按稳定 Commons ID 分配，剔除重复照片，64 位感知哈希距离不大于 10 的留存照片对为零。公开清单摘要为 `9f347e31a2937725c8e6f15914f4ece2ff7ea863f1b8ec643224a3078a7d79e7`。设备上复验使用研究目录的 freeze_commons_scenes.py，参数为本轮逐图审核目录和冻结输出目录。

首包采用「户外」和「水域」直接建议。校准集选择阈值后封存，留出集 micro precision 82.53%，至少收到一条建议的照片占 76.19%。两个概念的留出支持数分别为 305 和 78。编译后的视觉塔在目标 Mac 的 CPU_ONLY 和 ALL 下均通过 491 项一致性核对和 1,000 次顺序推理。离线 verifier 对 tinyclip-yfcc15m-commons-v1.json 返回 approvedSuggestedOnly。模型只生成审核建议，人工决定沿用原有事务。完整输入摘要和逐项数值见该报告。
