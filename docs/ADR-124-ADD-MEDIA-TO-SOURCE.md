# ADR-124：向既有来源添加媒体

2026-10-29。用户授权实现来源内入口。普通文件夹来源过去只有连接与重扫，没有文件复制导入；iPhone 追加已存在但入口分散。

来源右键菜单和选中来源的工具栏提供添加入口。普通文件夹来源使用系统选择器多选文件/目录，再明确确认复制。目标始终为当前来源根目录下的新 UUID 批次目录；不在本轮增加子目录目标、移动、覆盖或内容去重。保留输入目录层级，各顶层输入使用序号区分重名。重复提交属于另一个批次，成功后禁用当前选择的再次提交。

读取输入与目标分别保持授权；目标必须是 active 普通来源，排除受管 iPhone 归档，独立写书签与读取书签必须指向同一目录。跳过隐藏文件、包、链接和不支持的扩展名；显式选中的链接、包及来源重叠拒绝。分块复制和 SHA-256 校验，整批在同卷隐藏目录完成后发布，再排队扫描原 sourceID。失败回收本批暂存；进程被强制退出可能留下隐藏暂存，不自动清理其他批次。已发布但排队失败时明确提示只需重扫，不能提示重新复制。

iPhone 入口打开来源内的连接与任务界面，按 install/epoch 过滤当前保存目录的任务。接收目录与来源 parent_path 不同时显示警告并提供设置入口，不在此弹窗改动保存位置；范围选择与发送仍由手机确认。此入口不新增远程发起协议，不改变来源身份匹配或归档契约。Apple Photos 不提供文件写入入口。

自动验证只使用独立合成目录。真实受保护目录没有获得本轮写入或测试授权。日常 Xcode 构建验收与实际媒体导入验收分开记录。

## 本轮验证

- 当前 Xcode 项目 Debug/macOS arm64 构建成功，产物签名验证成功。
- 独立可执行检查通过：分块复制与摘要、目录层级、重叠选择合并、同名文件保留、既有文件不变；来源重叠、链接、图库包、无媒体、缺失输入与中途非普通文件失败；失败后本批暂存清理。
- 实际 `SourceMediaImportSheet` 使用合成模型独立渲染，检查标题、说明、文件选择、初始禁用提交和关闭按钮，无截断。没有将此渲染当作日常 App 的完整导入验收。
- 本轮未启动生产 Photos 测试宿主、未操作受保护目录、未发起手机真实传输。真实外盘授权弹窗、断卷和双端新增批次尚未在本轮验收。
- 证据：`/Volumes/SSD1/.codex-builds/SourceMediaImport-20261029/Evidence/`。

复现合成检查（仓库根目录执行）：

```sh
swiftc ImageAll/Infrastructure/Media/ApprovedSourceMediaTypes.swift ImageAll/Infrastructure/Import/FolderMediaImport.swift scripts/source-import/FolderMediaImportChecks.swift -o /tmp/imageall-import-checks
/tmp/imageall-import-checks
```

下一门：用户在 Xcode 当前 App 中，以可丢弃来源完成“选择输入 → 复制 → 当前来源网格可见”的人工闭环，再在下一次自然新增手机导入中复核来源内状态。中断恢复、跨批次内容去重和精确字节进度延后，不扩展真实数据授权。强制退出或磁盘断开时可能留有未发布的隐藏暂存；本轮不自动清理历史暂存。

## 2026-10-29 原生操作闭环补验

用户授权继续完成上一节的可丢弃来源验收。通过独立 XCTest 原生宿主打开实际 `LibraryWorkspaceView`、实际添加媒体弹窗及系统文件选择器；在原来源选择合成 Input 文件夹，确认复制两张 PNG，关闭弹窗后原来源同时显示旧蓝图、新绿图和新红图。嵌套输入路径保留，成功按钮禁用，未再次提交。

直接测试最终通过 2/2：
- `testInteractiveSourceImportWhenRequested`：数据库和当前网格均为 3 项，全部为原 sourceID，旧 assetID 与旧文件字节保持，3 张实际派生缩略图均可解码；CUA 截图确认网格显示三种合成色块。
- `testSourceImportRejectsDisabledAndManagedSources`：停用来源和受管手机归档拒绝普通复制，目标目录保持。

为避免生产 Photos 宿主，测试使用真实复制授权校验服务、扫描 Handler、事务队列、查询与派生图服务，外围工作区依赖为既有测试替身。目标 security-scoped bookmark 由夹具适配器限定到唯一合成目录；不把这次结果当作沙盒授权、外盘拔插或真实 iPhone 传输验收。生产服务仅抽取出可注入书签端口的 `FolderSourceMediaImportService`，业务规则保持。

初次界面测试因夹具缓存路径没有遵循 `Caches/ImageAll` 契约而失败，修正夹具并加入打开窗口前的缩略图预检后重跑通过；未放宽缓存安全检查。完整 `build-for-testing` 受到既有 `RemoteHTTPServerTests.swift:3096` 的 `secIdentity` Swift 并发编译错误阻塞；改用 Swift 6 直接编译所需 XCTest bundle，未修改该无关测试。

隔离 App 构建、签名验证、定向测试及可重复命令见 `/Volumes/SSD1/.codex-builds/SourceMediaImportUI-20261029/REPORT.md`，最终运行是 `Run5`，失败记录保留用于审计。验收窗口已正常结束；没有启动日常生产 App、连接手机或访问真实 Photos。

上一节“可丢弃来源网格可见”门禁已关闭。下一步建议在自然新增手机批次中验收来源内 iPhone 面板：保存位置一致、仅显示该来源的任务、完成后新增项仍在原来源；真实外盘授权/断卷另行验收，不为界面验证重复导入已有媒体。

收尾：当前日常 Xcode Debug 产物已重新构建并通过严格签名验证；未启动生产 App。对应 `daily-build.log` 保存在本轮证据目录。
