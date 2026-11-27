# main 构建、来源导入与内置 Web 验收

2026-11-23，macOS arm64，Xcode 26.6（17F113），ImageAll Debug 1.0（1）。起点为 `4b15c9f8`，最终验收代码为 `bb38c1fb`。构建使用当前 `ImageAll.xcodeproj` 和 `ImageAll` scheme，产物及日志存放在独立的 `MainImportWeb-20261123.mIae7H` 目录。

## Xcode 构建与 Host 回归

- 基线签名测试构建复现 `RemoteHTTPServerTests` 将未使用的 `SecIdentity` 参数传给 actor 初始化器的 Swift 6 并发错误。`22de08c7` 移除了明文测试工厂的 TLS 参数。完整回归首次运行还发现两处过时断言。`bb38c1fb` 将旧版 Web fixture 改为从 `/legacy/` 加载，并用共享的当前默认值核对样本上限响应。生产 Host 代码与项目签名设置没有变更。
- Xcode 刷新了已过期的开发签名描述文件。最终普通 Debug `build` 和 `build-for-testing` 均通过，两个 App 产物均通过 `codesign --verify --deep --strict`。对应日志为 `build-final.log` 和 `build-for-testing-final.log`。
- 使用直接 XCTest bundle 执行。完整 `RemoteHTTPServerTests` 84 项通过，包含配对、导入状态、上传交接、Web 路由与视频 Range。来源相关 9 项通过，覆盖停用和受管来源写入拦截、离线 bookmark、只读扫描及同一 iPhone 来源追加和恢复。独立文件复制检查也通过，包含中途故障的批次回滚。日志为 `DirectXCTest/host-tests-final.log`、`DirectXCTest/source-tests-final.log` 和 `folder-import-checks.log`。

## 既有外盘来源

- 项目所有者指定 `LGW_SD`。在该 USB ExFAT 卷的唯一合成测试目录，用独立签名的 App Sandbox 验收。授权前读取被拒，随后通过系统选择器分别选中目标和输入。验证 App 调用项目的书签、复制、重扫、目录查询及缩略图实现。原来源由 1 项变为 2 项并显示两张可解码缩略图，保留原 `sourceID` 和原 `assetID`。日常来源面板的原生合成操作记录见 [ADR-124](ADR-124-ADD-MEDIA-TO-SOURCE.md)。
- 成功导入后正常卸载实盘。卸载期间发起的第二次导入失败，目录数据库仍保留两项身份。重挂并重新启动验证 App 后，原书签直接恢复，不需要再选目录。旧媒体、输入媒体和新副本经 SHA-256 核对。卸载前和重挂后的 8 个测试目录文件逐字节一致，包含 ExFAT 上出现的 AppleDouble 元数据文件。此轮卸载发生在写入结束之后。证据位于 `External/import.json`、`External/offline.json`、`External/remount.json` 和 `External/fixture-online.json`。

## 内置 Web 视频

- `c736569c` 仅提交生成资源。在 `/Volumes/SSD1/ImageAll-Web-Dev` 的忽略目录中从 `4b15c9f8` 导出 `WebCompanionApp`，按锁定依赖构建。两次构建的 `asset-manifest.json` SHA-256 均为 `11a6b136e4f8c5f213c01ab67d74da3b18dec6654bb825b4645afa0fdd682ae2`。对照 Git 状态及 110 个路径的存在状态和内容摘要，独立工作树已有改动全部保留。[ADR-072](ADR-072-WEB-DEVELOPMENT-ISOLATION.md)
- TypeScript 检查、45 项单元测试、3 条构建预览浏览器回归通过。另用独立身份、配置目录和端口的 Swift Host 从签名 App 包服务资源。`/web-v2/`、`/web-v2/gallery` 和 `/web-v2/review` 返回新版入口，清单中 39 项资源在 App 包和 HTTP 响应中的摘要逐项一致。
- Chromium 在该 Host 上通过两条流程。审核媒体切到视频，进入审核队列，打开视频并从真实 Swift HTTP Range 响应播放合成 H.264。照片流程覆盖连续单图审核与提交。会话和图库查询由合成 fixture 提供，App 包资源和视频字节由 Swift Host 提供。运行证据为 `WebHost/http-audit.log` 和 `WebHost/browser-packaged.log`。

## 下一次 iPhone 实机验收与后续范围

项目所有者确认已有自然新增批次，并授权本批验收。从 Xcode 日常项目启动 `bac066e4`，确认 TLS Host 和本机 Web 监听已就绪，日常 Debug App 的内置 Web 清单与 main 相同。原 iPhone 来源在图库总览显示 3,727 项，侧栏显示离线。随后结束本次 App 运行。HDD2 尚未挂载，原 iPhone 尚未通过 USB 就绪，本批尚未发送。既有目标 `/Volumes/HDD2/2026-2` 需要项目所有者针对本批新增归档和本批暂存收尾的明确授权。[真实数据规则](LOCAL-TEST-DATA-SAFETY.md)

实机需从既有来源面板验证自动连接、持久交接后可拔线、Mac 断开手机后独立完成核验至收尾，以及新增项进入原来源且零重复。同批计时从首个资源开始上传至持久交接 ACK，交接后计至核验、入库、发布和暂存清理全部完成，后者须不超过前者。[ADR-121](ADR-121-POST-TRANSFER-TIME-BUDGET.md), [ADR-122](ADR-122-USB-AUTOMATIC-CONNECTION.md)

### 2026-11-27 实机准备

项目所有者明确授权在 `/Volumes/HDD2/2026-2` 新增本批归档，并由 App 核验后仅清理本批暂存。HDD2 已挂载，Mac 检测到一部已配对的实体 iPhone。由当前 Xcode 项目启动 `db04df6a`，从「iPhone · 已导入 Mac」打开「从此 iPhone 继续导入」，确认面板保存位置与本批授权一致。原来源的只读目录查询记录了 3,727 个项目和 3,727 个唯一媒体身份。

本批接收计时与实体 USB 观察均已启动，证据位于 `MainImportWeb-20261123.mIae7H/Phone/Live-20261127.0M7843`。面板仍在等待手机 ImageAll，设备查询确认手机已重新锁屏。需要在手机重新解锁并回到前台后观察自动连接，并由用户确认和发送新增批次。此时接收端尚未观察到本批数据，Mac App 和观察器保持运行。

手机再次解锁后，iOS 拒绝启动已安装的 ImageAll。旧开发描述文件已于 11 月 2 日过期。用 `7a067c38` 对原 iPhone 重新签名构建并原位续装，团队、Bundle ID、签名证书和签名权限均相同。新描述文件包含原 iPhone，有效至 12 月 4 日 10:22（北京时间）。设备安装成功，续装前后 `active-task.json` 的 SHA-256 一致。iPhone 的 SpringBoard 日志明确要求用户信任新描述文件。用户在手机完成系统确认后，实机启动成功，Mac 既有来源面板随即自动显示「USB 已连接」。签名、安装及启动证据位于 `MainImportWeb-20261123.mIae7H/Phone/Signing-20261127.AWFCFX`。

### 2026-11-27 自然新增批次

- 在同一 Mac 日常构建和续签后的 iPhone 构建上，用户从手机确认并发送。Mac 本地时间 10:46:25.917 首次观测到 294 项的持久交接，手机聚合诊断也记录本批 `received`，确认 1,758,776,920 字节。Mac 在 10:47:06.097 记录完成，既有来源面板显示「294 项 · 已完成，可以浏览」。本批暂存通过 App 核验后已清理。
- 原来源从 3,727 项增至 4,021 项。只读目录核对确认本次仅产生一条发布记录，294 项归入同一来源，媒体身份零重复，历史发布及已有资产映射的摘要一致。目录核对只读取目录数据库。
- 按 [ADR-121](ADR-121-POST-TRANSFER-TIME-BUDGET.md)，首次原件分块已提交至最后一次尚无交接回执的采样，给出传输时间下界 **151.12 秒**。从同一采样到观测到处理完成且本批暂存已清理，给出后处理上界 **40.46 秒**。同批时间预算通过。
- 用户报告手机持久交接后直接返回「导入新增内容」，未见可拔线提示。实体 USB 在 Mac 完成后才于 10:52:40.658 前断开。本批实机验证覆盖自动连接、持久交接、归档、发布、清理和同批预算。交接后立即拔线并由 Mac 独立完成的实机验收需等下一次自然新增批次，本批保留记录。

聚合证据位于 `MainImportWeb-20261123.mIae7H/Phone/Live-20261127.0M7843` 的 `batch-timing.jsonl`、`usb-continuity.jsonl`、`catalog-before.json`、`catalog-after.json` 及 `phone-import-diagnostics.json`。

### 2026-11-27 手机交接提示修正

`49fcf707` 在点开手机首页导入入口时确定目的页。收到交接回执后，「待分享」把「传输完成 · 可以拔线」固定在底部主按钮上方，列表顶部重新出现「导入新增内容」时仍可看见提示。简化合成基线未复现原版实机报告的跳回现象。

用 Xcode 26.6 构建 iOS 模拟器和设备 Debug 均成功，设备构建关闭签名。iOS 26.5 的独立模拟器用 `--import-navigation-probe` 验证打开新增预览、确认范围、发送与模拟持久交接。交接后仍在「待分享」，顶部出现新增入口时底部仍明确显示可拔线。10 组状态展示检查通过。首轮模拟器编译沿用了 Xcode 共享模拟器产物目录，正式复验在独立产物目录重建。

当前签名 Mac 测试构建使用直接 XCTest bundle 另跑 16 MiB 合成批次。交接后关闭传输服务，Mac 完成核验、发布和暂存收尾，额外手机清理请求为零。512 MiB 内存保护未触发。该测试验证 Mac 独立处理路径；下一次自然新增批次仍需在修正版手机上看到提示后立即拔线，并观察 Mac 完成。构建日志及测试证据位于 `MainImportWeb-20261123.mIae7H/Phone/ImportNavigation-20261127.M440gm`。

### 2026-11-27 原 iPhone 原位更新

项目所有者重新接入并解锁原 iPhone，授权原位安装。用 `ac433e64` 从当前 `ImageAllMobile.xcodeproj` 为该设备构建签名 Debug 1.0（1），复用已信任的开发描述文件，有效至 12 月 4 日 10:22（北京时间）。Bundle ID、签名团队、签名证书和权限核对一致。原位安装通过，已核对启动进程来自新安装包。

启动前核对 294 项已交接任务、排除清单、3 份历史任务记录及收尾队列记录，安装前后逐字节一致。启动时 App 重新编码当前任务，内容一致，其余历史记录摘要一致。最后一条手机导入诊断保持为本批原有回执，Mac 原来源保持 4,021 项且零重复。下次获得自然增量授权后再做实体拔线验收。设备构建、签名、安装和摘要证据位于 `MainImportWeb-20261123.mIae7H/Phone/HandoffNoticeInstall-20261127.Oanmbw`。

### 2026-11-27 两张照片的自然新增批次

项目所有者授权在原归档位置 `/Volumes/HDD2/2026-2` 追加本批两张照片，并由 App 核验后清理本批暂存。iPhone 使用包含 `49fcf707` 的续装版。Mac 日常 Xcode App 的既有来源面板自动显示 USB 已连接、保存位置正确。远程操作侧栏多次超时，面板由项目所有者打开，连接状态由 App 辅助功能再次确认。

- 手机诊断确认收到 2 项、958,604 字节的交接回执。Mac 完成本批暂存清理，既有来源面板显示「2 项 · 已完成，可以浏览」。只读目录核对显示原来源从 4,021 到 4,023 项，本批只产生一条发布，媒体身份零重复，历史发布及既有资产映射摘要一致，包含原来的 294 项。
- Mac 在 11:48:29.403 记录完成，实体 USB 在 11:48:57.197 至 11:48:57.226 之间断开，约晚 27.8 秒。本次观察到交接后实体拔线，并确认拔线后完成状态仍可见。验证 Mac 在断开后独立收尾仍需在一个拔线先于完成的自然批次执行。
- 接收端从首个已提交原件分块到观察到交接约 0.376 秒，观察到交接至核验、发布和清理全完成约 0.773 秒。传输下界 0.352 秒、后处理上界 0.797 秒，未能验证本批满足 ADR-121。手机的 0.162 秒是活跃上传，4.223 秒包含前置准备。现有数据无法精确恢复从首个资源开始上传到手机收到 ACK 的用时。

实体 USB、目录只读对账、手机交接以及 Mac 阶段的证据位于 `MainImportWeb-20261123.mIae7H/Phone/TwoPhotos-20261127.xymTrw`。

### 2026-11-27 短批次计时补充

基于 `5e328f71` 的两张图验收，手机在现有聚合诊断中增加 `resourceUploadToHandoffSeconds`。新批次用单调时钟记录首个原件分块请求交给传输层的时刻，到验证持久交接回执为止。首个分块获得 ACK 后，手机把本地记下的上传起点交给诊断，发送前无需写诊断文件。已知续传、封存子集、仅取回旧回执和未完成任务均不写完整批次用时。下一次实机可用该值对照 Mac 接收侧的后处理界限。[ADR-121](ADR-121-POST-TRANSFER-TIME-BUDGET.md)

用同一 Mac 导入工作器和独立 SSD1 合成数据再验两项、1,114,112 字节。停止测试传输服务后，Mac 完成发布和暂存清理。该测试的传输和断开后测得区间分别为 0.161 秒和 0.106 秒，512 MiB 保护未触发。`ImageAllRemoteClient` 87 项测试和 iOS 设备 Debug 构建通过，设备构建关闭签名，新计时尚待实机部署后测量。Mac 签名 Debug `build` 和 `build-for-testing` 通过，直接 XCTest bundle 的 9 项来源回归和 84 项 Host 回归全部通过。证据位于 `MainImportWeb-20261123.mIae7H/Phone/ShortTransferTiming-20261127.s2gc57ed`。

原 iPhone 拔线后，Xcode 拒绝在通用设备构建中把已受信任的自动描述文件指定为手动签名。将 `07c07903` 的 Xcode 设备构建复制到独立目录，使用之前已实机验证的描述文件、证书和签名权限对该副本签名。App 和调试二进制通过签名核验，描述文件确认包含原 iPhone，有效至 12 月 4 日 10:22（北京时间）。包内确认含新计时字段。此副本已备好，待原设备接入并获授权后原位安装。签名准备记录为 `MainImportWeb-20261123.mIae7H/Phone/SignedShortTransfer-20261127.38655jso/staged-device-verification.json`。

Companion 后续按明确的用户流程逐项取用。来源信息恢复若扩展，先复核原件归档身份并只读重新授权。Mac 视频和 SSD1 迁移按实际回归或发布需求复验。自动化测试使用独立合成数据。11 月 23 日的实机准备只观察了日常界面的来源状态和聚合数量，当时 HDD2 未挂载。[ADR-123](ADR-123-IPHONE-SOURCE-INFORMATION-BACKUP.md)

## 2026-11-27 main 构建复验

从 `442d4a56` 以 Xcode 26.6 对 Mac 日常项目复跑签名 Debug `build` 和 `build-for-testing`，两次产物均通过严格签名校验。直接运行测试 bundle，来源相关 9 项、Host 84 项全部通过。当前 App 包的 Web 清单及 39 项清单资产与 `main` 和已通过浏览器验收的独立 Web 构建逐字节相同。独立工作树的 Git 状态及构建前记录的 110 个路径再次核对一致。结果见 `MainImportWeb-20261123.mIae7H/CurrentMain-20261127.yiTloe`。

另从正在运行的日常 Xcode App 的本机监听请求 `/web-v2/`、`/web-v2/gallery`、`/web-v2/review` 及清单中的全部 39 项静态资源，均返回 200，响应与 App 包内和 `main` 中的资源逐字节一致。此轮只请求静态网页，视频与照片的交互验收使用前述隔离数据。结果见同目录下的 `daily-app-web-http.json`。

## 2026-11-27 三张照片的实机准备与配对故障

用户授权原位安装 `07c07903`，并授权下一批三张自然新增。原 iPhone 已原位安装并启动。安装后、启动前，上一批两项任务、排除清单、4 份归档历史任务和收尾记录逐字节一致。启动后，历史记录摘要一致，当前任务重新编码但内容一致。Mac 原来源基线为 4,023 项。

手机切回 USB 有线后，既有来源面板显示已连接并指向 `/Volumes/HDD2/2026-2`。手机随后明确报告配对授权被拒。手机已存的 Mac ID 和 TLS 指纹与当前 Mac 一致，Mac 的设备目录中仍有原设备。旧凭据未被清除，接收观察器未收到本批或旧批次上传。设备、配对诊断和基线记录位于 `MainImportWeb-20261123.mIae7H/Phone/ThreePhotos-20261127.ceyvcjnc`。后续按用户要求先修复续期。[ADR-122](ADR-122-USB-AUTOMATIC-CONNECTION.md)

## 2026-11-27 双端配对续期恢复

修复提交 `017d7ffd`。用户配对的刷新凭据没有按时间自动过期。旧版在回执确认前替换 Mac 保存的凭据，遇到回执丢失或手机保存失败时，两端可能持有不同凭据。新版本由手机先安全保存续期请求，再由 Mac 持久化更新，同一次续期可跨进程重启重试。保留设备撤销和旧凭据拒绝规则。本次实机旧凭据被拒的历史触发时刻无法确认。

macOS 普通 Debug 和 `build-for-testing` 成功，签名校验通过。原 iPhone 的签名构建成功，沿用之前的证书、授权和包含该设备的描述文件，描述文件有效至 2026-12-04 10:22（北京时间）。使用独立合成数据，客户端 SwiftPM 89 项、协议 SwiftPM 146 项、直接 XCTest 配对 12 项、HTTP Host 84 项、来源导入 9 项通过。协议包另有两项迁移测试按其设计跳过，由独立进程故障测试入口运行。覆盖 Mac 提交后回执丢失、Mac 重启、手机恢复待确认请求、Keychain 提交失败、Mac 写入失败、单独旧凭据和撤销后重试被拒。日志位于 `MainImportWeb-20261123.mIae7H/Phone/PairingRefreshRecovery-20261127.K2TGpY`。

记录时双端新版待启用。已经在旧版判为无效的凭据仍需同一台 Mac 的显式配对确认。三张新增待发送，待同批验证交接提示后拔线、Mac 独立完成、原来源零重复追加及后处理时间预算。旧批次保持既有归档和历史。

补充合成 HTTP 验收为 `testPairingRefreshRecoversLostHTTPResponseAcrossHostRestart`。使用 Companion 的真实客户端和内存凭据库，主动丢弃 Mac Host 成功提交后的 HTTP 响应。重新创建 Host 和配对存储后，同一设备仅凭旧值的刷新返回 `401 invalidRefreshToken`，提交手机已保存的完整请求可恢复同一配对，并以新访问令牌读取 Host 能力。签名 `build-for-testing` 和完整 HTTP Host 84 项通过。验收日志位于 `MainImportWeb-20261123.mIae7H/Phone/PairingHTTPRecovery-20261127.SuWlkbLf`。日常 Xcode 界面复查看到 HDD2 原保存位置、USB 通道和三条既有批次的完成记录。实机续期、发送和拔线尚待双端启用新版及用户确认配对。

## 2026-11-27 同一台 Mac 的旧凭据恢复入口

修复提交 `51f9eb34`，包含既有的续期恢复 `017d7ffd`。同一 Mac 通过已固定证书的 USB 通道拒绝旧凭据时，iPhone 显示该 Mac ID 和证书指纹，提供「重新配对这台 Mac」。本机旧凭据保留到新会话经身份校验并成功写入 Keychain。该操作只在用户确认后开始，保留原 Mac 设备记录和既有导入任务。[ADR-122](ADR-122-USB-AUTOMATIC-CONNECTION.md)

隔离 iOS 模拟器用本机合成 TLS Host 和真实 USB 回环协议运行 Companion 连接模型。验证明确拒绝后显示同一 Mac 确认状态、取消与旧确认均保留原凭据、Mac 拒绝配对请求时保留原凭据和设备 ID、确认后写入经过核验的新配对并以新会话访问 Host。证据 `MainImportWeb-20261123.mIae7H/Phone/SameMacReauthorization-20261127.Xm2RRLNH`。Mac 签名 Debug 与 `build-for-testing` 通过，客户端 SwiftPM 89 项、直接 XCTest 的 HTTP Host 84 项及来源导入 9 项通过。原 iPhone 的签名构建保持相同 App 标识、权限和包含该设备的描述文件。签名新版待启用，三张实际新增仍待发送和验收。

### 双端实机启用 `51f9eb34`

用户确认后，将签名包原位安装到原 iPhone。从同一安装位置启动后核对 5 份归档任务、2 条收尾记录、已完成选择清单和当前任务的内容。安装完成、启动前逐字节一致。启动后仅当前空闲任务重新编码，内容一致。安装前上次两项任务已被旧版归档，完成清单增加对应两项，Mac 原来源仍为 4,023 项，发布与既有媒体映射摘要一致。

从日常 Xcode 项目构建并运行新版。旧 Xcode 调试器退出后，通过 App 退出命令关闭原进程。新进程加载配对续期实现、启动本机 Host，实际 TLS 证书与原 iPhone 保留的 Mac 身份一致。USB 通道已自动建立，待用户在 iPhone 核对并确认配对。记录目录为 `MainImportWeb-20261123.mIae7H/Phone/ThreePhotos-Live-20261127.RMSxOtW0`。配对确认和发送前，三张新增的接收观测无事件。

### 实机重配结果及三张照片的阻塞

用户在手机确认同一台 Mac，并看到「USB 有线已连接」。Mac 新增一条配对，原 5 条设备记录全部保留。用户说明新增原有 4 张，其中 1 张已在系统相册删除。待分享清单仍显示灰色占位。用户通过「移出待分享」移出该条目，并确认预览只剩 3 张。

手机仍有一份按 4 项冻结的失败任务。诊断在「读取所选目录与核对上次回执」报告 `LocalLibraryError.syncIdentityChanged`，原件为 0 字节，任务无迁移 ID 或导出暂存，Mac 接收观测无事件。隔离数据库复现相同 Mac 更换配对设备 ID 后，旧整理会话拒绝接受新设备回执，原冻结快照保留。只读核对确认当前手机安装身份及来源代次仍与 Mac 原来源相同，当前手机会话使用本轮新配对的设备 ID。Mac 原来源仍有 4,023 项，旧发布与媒体映射摘要一致。本轮未发生原件交接、物理拔线或暂存清理。

`800c5319` 为已选内容增加刷新入口，读当前 PhotoKit 可访问性并预选不可访问项，仍由用户确认移出。`c6ea293e` 为尚无原件迁移身份的失败任务增加保留原记录、按当前选择开启新任务的入口，已有迁移身份的任务只可按原规则恢复。手机资料库 53 项测试和独立进程的任务记录回归通过，iPhone 签名构建通过。证据为 `MainImportWeb-20261123.mIae7H/Phone/SelectionRefresh-20261127.0wRqfenY`。上述两个修复待实机启用。继续本批前，先核验原归档和安装身份，并在同一 Mac 上恢复原整理身份的授权。

### 原配对身份恢复的实机结果

修复版本 `af8f4679`。在项目所有者授权下只读核对原来源 5 个已发布批次的归档清单和事实文件 SHA-256、安装身份、来源代次及项目数，共 4,023 项。原件读取数为 0。原目录中可核对的已完成交接指向同一配对设备，Mac 保有其配对记录和整理回执。[ADR-122](ADR-122-USB-AUTOMATIC-CONNECTION.md)

iPhone 原位安装并启动签名 Debug 版。安装前后的失败四项任务、5 份归档任务、2 条收尾记录及含 4,046 个身份的完成清单逐字节一致。启动后当前任务重新编码，内容及全部历史核对一致。日常 Mac 从当前 Xcode 项目运行新版。来源面板自动显示已连接及原位置 `/Volumes/HDD2/2026-2`，并列出 6、2、294 项三条已完成任务。

在该面板执行一次「恢复原 iPhone 配对」。操作前手机保存的是后来生成的设备身份，操作后手机使用的设备身份与该来源已发布交接记录完全一致。6 条 Mac 配对记录的设备 ID 和创建时间全部保持，原整理记录摘要一致。恢复连接时没有接收新批次。Mac 签名 Debug 和 build-for-testing、iOS 原设备签名构建均成功。直接 XCTest 的配对 13 项、HTTP Host 84 项、来源 9 项通过，本机图库包 53 项通过。证据目录为 `MainImportWeb-20261123.mIae7H/Phone/SourcePairing-20261127.1AhErEJK`。

### 三张自然新增照片的实机验收

2026-11-27，双端运行 `af8f4679`。原 iPhone 从恢复后的既有配对交接三张照片，共 24,685,582 字节。手机交接记录的任务号、项目数和字节数与 Mac 本次发布吻合。三项与手机既有完成清单交集为零，上次四项失败记录仍完整保留。

- 原来源 `/Volumes/HDD2/2026-2` 从 4,023 项增至 4,026 项，新增一条三项发布，4,026 个媒体身份全部唯一。旧发布和资产映射摘要一致，包含此前的 294 项和 2 项。日常 Xcode App 的原来源面板显示「3 项 · 已完成，可以浏览」。
- 手机从首个原件上传到收到持久交接回执用时 2.209381 秒。Mac 于 16:07:26.493 首次观察到交接，16:07:28.382 记录完成。按最后一次尚未交接至观察到全部完成的保守区间，核验、入库、发布和收尾合计不超过 1.942269 秒，满足同批时间预算。两端各自使用单调时钟计时。[ADR-121](ADR-121-POST-TRANSFER-TIME-BUDGET.md)
- 本批暂存释放记录匹配同一归档、清单、事实文件与三项资源。逐项只读核对文件大小，三份接收暂存的媒体负载均为零，归档三份媒体合计 24,685,582 字节。原件校验由 App 在发布前完成。
- USB 采样覆盖到 Mac 完成，当时原手机仍连接。本批已验证持久交接与 Mac 自动收尾；自然批次在物理拔线后继续处理的时序仍待观察。此前独立合成批次已有实体拔线后 Mac 完成发布清理的记录。[ADR-120](ADR-120-MAC-OWNED-IMPORT-HANDOFF.md)

本批证据见 `MainImportWeb-20261123.mIae7H/Phone/SourcePairing-20261127.1AhErEJK` 中的 `acceptance-summary.json`、`verified-three-publication.json`、`phone-handoff-history.json` 和 `usb-continuity.jsonl`。
