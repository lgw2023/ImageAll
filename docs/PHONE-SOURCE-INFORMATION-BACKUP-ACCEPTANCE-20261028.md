# iPhone 来源信息备份与隔离恢复验收

日期：2026-10-28。范围：ADR-123 的最小闭环。

## 工作区与交付

开工为 `/Volumes/SSD1/ImageAll`、`main`、干净工作区。核对了 AGENTS、安全策略、USB 当前范围、
ADR-114 和 2026-10-27 两份实机报告；未重复实现侧栏或媒体浏览能力。

实现 `PhoneSourceInformationBackup`，复用原 `CatalogSnapshotCreator`；在“导入记录与维护”新增
“备份来源信息…”和“恢复到新目录…”。显示备份位置、成功/失败和不含原件的边界，无浏览侧栏变化。

## 包内容与恢复

用户选择父目录后，每次发布一个新 UUID 目录：

```text
<UUID>/
  information-backup.json
  snapshot/<UUID>/ImageAll.sqlite
  snapshot/<UUID>/manifest.json
  RemoteHost/local-library-projections.json
```

数据库是完整当前 catalog，包含其他已登记来源的目录记录，并非只抽取 iPhone 表。
子 manifest 保留 appVersion、migration 前缀、快照版本及数据库摘要。
外层 v1 manifest 包含 Host UUID、固定载荷清单、大小/SHA-256、投影设备/安装身份/epoch/媒体 ID，
以及从库派生的来源、发布、资产、相簿/成员清单和原件归档引用。关联清单只用于核验。
不复制照片、视频、缩略图、上传暂存、TLS/配对凭证，或原件归档内的原始 manifest/事实 sidecar。
后者须随原件归档另行保存；已有迁移独立备份功能仍承担其原范围的原件备份。

投影 actor 捕获期间不挂起；同一 SQLite 观察连接的 data_version 捕获前后必须相同，
磁盘投影必须与 actor 最近持久化字节相同。不同步即拒绝发布。
通过载荷摘要、原快照校验、quick_check、foreign_key_check 和跨表/投影身份检查后才原子发布目录。

恢复仅在新目录生成 `Catalog/ImageAll.sqlite`、原投影与离线 `host-identity.json`，保留原备份载荷。
候选数据库复制后再次核验大小、摘要和关联；目的存在即拒绝，不调用生产替换器、不重放 phone facts。
Host UUID 仅供隔离读取，不写 UserDefaults/Keychain。已有目录、异预期 Host、来源错绑及损坏均失败。
原件按 migrationID、安装身份、epoch、manifest/facts SHA-256 完整核验识别，不按显示名或目录名认领。

## 构建和运行证据

统一证据根：`/Volumes/SSD1/.codex-builds/PhoneSourceBackup-20261028/Evidence`。

- `app-build.log`：当前 Xcode 工程普通 Debug `build` 成功，无测试排除参数。
- `codesign.log`：普通 App `codesign --verify --deep --strict` 通过，App 不含 XCTest PlugIns。
- `build-for-testing-accepted.log`：测试编译成功。仅该构建通过命令行
  `EXCLUDED_SOURCE_FILE_NAMES=RemoteHTTPServerTests.swift` 排除现有 `SecIdentity` 并发错误文件。
  未修改其源码或降低 Swift 并发检查；完整测试目标的现有编译错误仍未解决。
- `direct-tests.log`：6/6 通过。两项新测试覆盖备份恢复与必要失败路径；四项回归覆盖快照创建、
  快照恢复、原生来源重启保留本地编辑、同手机多批次归入同源。
- `cold-process-tests.log`：前一测试进程退出后，再启动直接 XCTest 进程，1/1 冷读通过。
- `acceptance.json`：载荷 3/3 大小与 SHA-256 匹配；恢复库 quick_check=ok，外键违规 0；
  1 来源、1 发布/批次、1 资产、2 成员（相簿与集合）、1 收藏记录、1 标签决策。
- `synthetic-backup/` 与 `synthetic-restored/`：保留本轮合成包及恢复结果；其原件路径指向已清理的
  唯一合成 fixture，不能当作真实原件存储。归档识别已在 fixture 存活期间另行完整验证。

失败覆盖：缺投影、损坏投影/数据库/快照 manifest、错误安装身份（更新外层摘要仍拒绝）、
错误关联清单、异预期 Host、既有目的目录、数据库提交、投影外部替换，以及错误原件归档身份。
既有目的 sentinel 保持，无成功恢复目录发布。初轮发现的目录大小写冲突已修正；
相簿与集合共用成员表的测试预期已更正，失败日志保留，最终结果见上述通过日志。

## 数据边界及后续

自动化只使用独立合成 fixture、临时数据库及直接 XCTest；未启动生产 Photos 测试宿主，
未访问 HDD2 受保护内容，未读写真实照片，未重新导入、清理或替换日常数据库。
仅构建当前工程，未重启日常 App；新增维护入口的日常界面点击验收未执行。

未覆盖：生产恢复接管、跨 Mac TLS/配对恢复、原件丢失恢复、原件路径/书签重定位、
传输 staging 续传恢复、拔盘/断电故障矩阵。校验摘要不提供对恶意重签整个包的认证。
当前最小闭环已完成。按最新 USB 路线图保持既有导入主线；若继续恢复方向，建议下一项限定为
用户选定原件归档后的身份核验及只读重新授权，门禁是错归档拒绝、Mac 整理信息不重放、
不接管日常数据库。生产替换必须另行授权。
