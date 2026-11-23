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

等自然新增批次和该批明确授权。实机需从既有来源面板验证自动连接、持久交接后可拔线、Mac 断开手机后独立完成核验至收尾，以及新增项进入原来源且零重复。同批计时从首个资源开始上传至持久交接 ACK，交接后计至核验、入库、发布和暂存清理全部完成，后者须不超过前者。[ADR-121](ADR-121-POST-TRANSFER-TIME-BUDGET.md), [ADR-122](ADR-122-USB-AUTOMATIC-CONNECTION.md)

Companion 后续按明确的用户流程逐项取用。来源信息恢复若扩展，先复核原件归档身份并只读重新授权。Mac 视频和 SSD1 迁移按实际回归或发布需求复验。自动化使用独立合成数据，日常生产 App、受保护图库、既有导入数据和历史记录未被打开或修改。[ADR-123](ADR-123-IPHONE-SOURCE-INFORMATION-BACKUP.md)
