# 系统盘模拟器与 OpenMontageRuntime 迁移排期

日期：2026-10-13；2026-10-29 完成更新。状态：**两项迁移均完成，系统盘旧副本已清除，SSD1 上保留运行数据和独立恢复归档。下文早期预检与权限失败记录保留作历史证据，最终状态以文末 10 月 29 日记录为准**。

## 范围与时机

用户通过“清理旧 Codex 目录”聊天传达并在本聊天明确授权以下两项迁移。该清理聊天没有修改源目录。

| 项目 | 源位置 | 用户提供的占用 | SSD1 候选位置（切换前复核） |
| --- | --- | --- | --- |
| 模拟器设备数据 | `/Users/liguowei/Library/Developer/CoreSimulator/Devices` | 约 7.57 GiB | `/Volumes/SSD1/Xcode/CoreSimulator/Devices` |
| ImageAll 运行时 | `/Users/liguowei/Library/Containers/com.gwlee.ImageAll/Data/Library/Application Support/ImageAll/OpenMontageRuntime` | 约 7.35 GiB | `/Volumes/SSD1/ImageAll-AppData/OpenMontageRuntime` |

迁移保留全部设备、原 UDID、设备数据和可运行验收环境，不能转为删除设备或重新创建空设备。仅迁移指定运行时目录；Catalog、账号配置、钥匙串、任务目录与真实照片不属于迁移范围。

执行顺序：先完成正在进行的 USB 稳定性/冷恢复内存修复与原批次工作，保留现有断点和验证现场；原批次有明确结束状态及资源接收、封存、入库的分别核对记录后，再安排无传输、无验收、无渲染任务的维护窗口。未解决的不可访问项目必须保留和单列，不能据此误报全批完成。若需提前安排，须由负责原批次的聊天根据用户指示协调窗口，不因 App 暂时退出或设备 Shutdown 自行推定可以迁移。

本轮只做只读预检及文档记录，不复制约 15 GiB 数据以免争用现场 I/O，不启动或停止 App/服务，不操作 USB、不更改自动观察安排。

## 已核对的条件与未决项

- 当前 `main` 有大量混合已修改及未跟踪文件；保留 USB、OpenMontage 和其他在途工作，不覆盖、重置或整体提交。
- 本机 Xcode 26.6（17F113）；12 个模拟器均为 Shutdown 且 available。保留重点验收设备 `26C5316F-D642-409A-ADF3-6C0F135B9BE7`（ImageAll-USB-Click-Acceptance）。Xcode、CoreSimulator 服务仍运行。进程快照未见 ImageAll，**这不证明原 USB 批次完成或现场可释放**。
- SSD1 为可写 APFS，预检约 324 GiB 可用，`Owners: Disabled`。复制前需验证有效权限、ACL、扩展属性、可执行位及链接语义；不能把卷上显示的 uid/gid 当成权限完整性的充分证明，也不能擅自改变全卷所有权设置。
- 本机 `xcrun simctl help` 明确支持 `--set <path>`。这是 CLI 选择 device set 的依据，不能据此声称 Xcode 默认设备列表会自动使用外盘目录。尚未确认当前 Xcode GUI 的受支持持久配置方式；切换前需验证 Xcode 识别、目标选择与 Run 全链路。当前未选定符号链接或隐藏偏好项方案。
- Apple 官方站点的论坛搜索未提供足以确认当前 Xcode GUI 迁移支持的正式文档；历史外盘迁移失败讨论只作风险线索，不作为实施依据：[Apple Developer Forums](https://developer.apple.com/forums/thread/664398)。
- `ImageAll/App/OpenMontageIntegrationSettings.swift` 的启动器目前固定从 Application Support 的 `ImageAll/OpenMontageRuntime` 派生路径，随后将路径写入请求并交给 helper；`scripts/openmontage/Launcher.swift` 在该位置安装/校验/运行版本。App 启用 sandbox。实际切换需实现并验证持久的新运行时路径与访问授权，不能仅搬目录后假定能读，也不能把任务目录 bookmark 当成运行时的访问授权。相关源码已有其他改动，本轮不改。

## 实施及验收门禁

1. **冻结现场**：重新确认原批次状态、Xcode/模拟器/构建与运行时进程、打开文件、目标挂载与可用空间。记录源规范路径、卷 UUID、权限、版本、12 个设备清单；拒绝覆盖现有目标。无在途任务后再退出相关使用者；不强杀当前导入。
2. **可恢复复制**：在 SSD1 唯一 staging 目录复制，保留文件内容、可执行位、ACL、扩展属性、符号链接及必要硬链接关系。先审计链接，不能沿链接扩大到照片或其他未授权数据。源保留完整，任何失败都停在复制阶段。
3. **独立内容校验**：由独立于复制命令的校验器生成并比较源/目标相对路径、文件类型、大小、逐文件 SHA-256、链接目标和元数据；检查源在复制中未变化。零差异或每项已解释的系统元数据差异后才允许提升目标。清单私有保存在证据目录，不进入 Git，不输出账号/凭据内容。
4. **模拟器可运行验收**：先以 `simctl --set` 检查完整副本的设备/UDID/运行时对应关系；维护窗口中一次只启动一个设备。优先在原 USB 验收设备上完成合成 ImageAllMobile 安装、启动与最小交互，核实持久数据保留，再核实日常 Xcode 能发现、选择并 Run 到新位置。其余设备保留全部数据并验证可识别；不执行 erase/delete。GUI 路径支持未解决则源副本继续保留。
5. **OpenMontage 可运行验收**：记录路径选择方案/ADR，覆盖新路径、失效挂载和权限失败；SSD1 不可用时不得静默在系统盘重新安装大运行时。检查 Python/动态库/可执行文件是否含旧绝对路径。合成任务验证 helper 握手、版本/哈希校验、本地制作与结果恢复，不调用付费模型。再在当前 Xcode 项目的运行结果中验证持久配置确实指向 SSD1。如涉及 App 打包或手工替换，遵循 `docs/OPENMONTAGE-RELEASE.md`，不能用普通构建代替发布验收。
6. **切换与回滚**：切换前保存旧路径配置及可恢复源快照；以可撤销方式启用已验证目标。失败时停止新位置使用者、恢复旧配置与源目录，再验证原入口；防止新旧同时写入。模拟器启动后的新数据不得用旧备份盲目覆盖。
7. **源清理与证据**：两项分别通过内容、权限、运行及重启后路径复验，确认无进程引用旧位置后，才清理对应系统盘副本。清理前在 SSD1 保留独立、已校验的迁移前备份/归档，记录准确恢复命令及路径；限制清理到已授权且身份匹配的源目录，不清父目录。按实际文件系统空间统计释放量，不能把用户提供的约 14.92 GiB 当成已释放空间。

## 证据与后续接手

本轮证据：`/Volumes/SSD1/.codex-builds/StorageMigration-20261013/preflight-01/`，含 Git 状态、进程快照、源根目录元数据、simctl 帮助、设备清单、Xcode 版本、SSD1 信息和阶段状态。尚无内容哈希或运行验收结果。

后续执行须新建带时间戳证据目录，保存源/目标/恢复路径映射、校验结果、实际配置、运行证据和清理记录。计划完成的定义是两处均运行于 SSD1、原系统盘副本已按门禁清除且恢复材料齐全；当前仅完成预检与排期。

USB 当前范围以 `docs/USB-IMPORT-NEXT-PHASE.md` 顶部最新决议为准；旧排期中的已退出范围项目不再作为迁移阻塞。2026-10-28 用户要求在本会话全权处理，不再转接。

## 2026-10-28 执行决定

当前没有运行中的 ImageAll、Xcode 或 OpenMontage 执行器，12 个模拟器全部 Shutdown。不操作手机或真实照片，不恢复旧批次。只处理两个已授权目录。

采用保留原入口的目录符号链接：实际数据位于上述 SSD1 目标路径，原目录在完整复制、校验后更名保留，再创建链接；验收失败可撤销链接并恢复原目录。此方式不是 Apple 文档承诺的设备集迁移 API，必须通过当前版本默认 simctl/Xcode 设备发现及原验收设备启动验证，不用 CLI 自定义 device set 的可用性代替日常默认入口验收。

OpenMontage App 只将运行时入口传给独立 helper，helper 执行安装、完整性检查与 Python 启动。保留该入口可避免修改配置、账号、任务目录与 App 包。以今天已构建并通过严格签名检查的当前项目 App 的原 helper，沿原路径运行独立合成任务验证；不使用共享 DerivedData 中签名不完整的旧产物。

复制工具为系统 ditto（保留资源分叉、扩展属性、ACL）。独立 Python 校验器对普通文件逐一计算 SHA-256，并比较类型、路径、大小、权限、ACL、扩展属性、符号链接、硬链接关系及时间戳。ditto 未保留的符号链接时间戳和四处 staging 目录 sticky bit 在目标上按源清单恢复。

SSD1 已有的 `Owners: Disabled` 保持不变：源模拟器有 108 项 gid=501，在目标有效显示为 staff(20)，即使 chown 后也如此。该已识别的卷级所有权语义差异单列，不宣称 uid/gid 完全一致；uid、访问模式、ACL、内容仍须匹配。迁移前的源归档保留原 gid 和权限供恢复；不更改全卷设置影响其他项目。运行验收额外核对实际读写能力。

执行证据及工具保存在 `/Volumes/SSD1/.codex-builds/StorageMigration-20261028/`。系统盘旧副本清除前须具有完整独立校验的 SSD1 迁移前归档和恢复说明。

### 实际验证发现

- 模拟器复制校验 81,646 项，普通文件 8,110,221,819 字节；迁移前 pax 归档逐文件内容及原权限复验通过。切换后 CoreSimulator 的可移动卷访问被 macOS TCC 拒绝（EPERM），默认设备集与显式 `--set` 均未能加载设备，故已恢复系统盘原目录，12 个设备重新可见。没有清理系统盘模拟器。需系统隐私授权后再重新验证外盘运行；完整磁盘访问比本次目录迁移权限更广，已请求用户决定，不修改 TCC 数据库或绕开系统权限。
- OpenMontage 复制校验 241,757 项，普通文件 8,261,383,751 字节，内容、元数据和链接无差异；迁移前归档逐文件内容及原权限复验通过。Launch Services URL 入口已成功启动 SSD1 执行器并完成合成制作，加载的动态库也来自 SSD1。
- 重复启动的实测 RED 暴露了 helper 路径比较问题：`proc_pidpath` 返回物理路径，而 installed 仍含旧符号链接入口，导致同一版本被误判为需升级。修复为对进程路径与 installed 同时解析符号链接后按目录边界比较，保留版本、完整性和正常排空规则。仅修改 helper 源码，通过当前 Xcode 工程普通构建验证，不手工修补安装缓存或 App 包。
- 模拟外盘不可用的独立 fixture 中，helper 拒绝启动，原符号链接保持，不在系统盘静默创建替代运行时。

### 2026-10-28 本轮交付结果

**OpenMontage 完成**：当前 Xcode 项目普通 Debug 构建与 `codesign --verify --deep --strict` 通过，产物为 `/Volumes/SSD1/Xcode/DerivedData/Build/Products/Debug/ImageAll.app`。未手工覆盖 App 或修补安装缓存。修复后的真实 helper 经 Launch Services 运行，合成成片、模板交换、同 PID 重复启动及执行器离线后的成片复验全部 GREEN；直接 XCTest 三项通过，不启动生产 Photos 测试宿主、不读取账号或调用付费模型。Python 可执行文件解析后的路径与已加载动态库均位于 SSD1。

系统盘旧运行时副本已在归档复验、运行验收和打开文件检查后清除；清理对象删除前占用 **8,854,056,960 字节（约 8.25 GiB）**，这是对象的原分配空间，不把全盘可用空间变化当成独占收益。保留原路径符号链接指向 `/Volumes/SSD1/ImageAll-AppData/OpenMontageRuntime`。删除旧副本后的再次冷启动通过，合成执行器已正常停止。Catalog、账号配置、钥匙串、任务目录和真实照片没有迁移或清理。

**模拟器未完成切换**：系统盘 `Devices` 已恢复为真实目录，12 个原设备均可识别；未删除设备或源副本。SSD1 的完整副本与恢复归档保留，等待用户通过系统隐私设置解决 CoreSimulator 服务访问外盘的权限，再复验默认 Xcode 发现与运行。不能把复制成功当成可运行迁移完成。

主要证据：

- `simulators-copy-result.json`、`runtime-copy-result.json`：独立复制复验。
- `*-backup-result.json`、`*-before.tar`：归档哈希、逐文件内容及权限核对；归档含 macOS AppleDouble 扩展属性记录。
- `simulators-rollback.json`、`devices-restored.json`、`sim-service.log`、`tcc.log`：权限失败及恢复。
- `runtime-gate-retry.log`：旧 helper 的重复启动 RED；`runtime-gate-green.log` 与 `RuntimeAcceptance-Green/*/acceptance.json`：修复后 GREEN。
- `mac-build.log`、`codesign.log`、`runtime-worker-files.txt`：构建签名及实际外盘依赖。
- `UnavailableVolumeFixture-Green/acceptance.json`：缺盘拒绝且无回退安装。
- `runtime-cleanup.json`、`postcleanup-acceptance.json`：源清理及清理后冷启动。
- `RECOVERY.md`：恢复步骤；`STATUS.json`：两项分别记录最终阶段。

以上路径均相对 `/Volumes/SSD1/.codex-builds/StorageMigration-20261028/`。两个迁移前归档保留在 SSD1，不应当作普通构建缓存随意清除；恢复先解压到新暂存目录并复验，不能直接覆盖正在使用的数据。

## 2026-10-29：系统授权后完成模拟器迁移

用户完成系统隐私授权后，实际 `simctl --set /Volumes/SSD1/Xcode/CoreSimulator/Devices list devices --json` 成功识别全部 12 个原设备，未再出现 EPERM。本次不修改 TCC 数据库或其他权限设置。

切换前重新计算源与 SSD1 副本全部文件哈希并核对元数据：81,646 项的内容和链接关系保持，只有 CoreSimulator 重新发现设备产生的 26 处时间戳变化，以及前述 SSD1 忽略所有权导致的有效组显示差异。目标时间戳按当前源清单恢复；与原归档基线比较没有内容、权限、ACL、扩展属性或链接变化。恢复归档 SHA-256 再次复验通过，当前时间戳清单保存在本轮 `source.json`，不重建重复的大归档。

原 `~/Library/Developer/CoreSimulator/Devices` 现在是指向 `/Volumes/SSD1/Xcode/CoreSimulator/Devices` 的符号链接。实际验证使用默认 device set，未依赖 `--set` 覆盖：

- 默认 simctl 识别全部 12 个原 UDID；Xcode 26.6 的当前 ImageAllMobile scheme 目标列表识别原验收设备。
- 原 `ImageAll-USB-Click-Acceptance` 设备与已有 ImageAllMobile 成功启动，未删除、重建设备或覆盖安装 App。
- 显式 `--adr102-local-probe` 隔离模式创建新 UUID 合成资料库；seed 三项通过。随后模拟器完整关机/启动，verify 八项通过，覆盖身份与事实、冻结交付、操作 ID、隐藏选择保留、可见性恢复、备份字节及独立恢复。界面明确显示“verify 通过：8 项检查。仅合成资料库”。没有连接真实 Mac、访问系统照片或恢复真实 USB 导入。
- 原 App 数据容器解析后的实际位置位于 SSD1。源目录更名前保留 inode/device 身份；归档与运行验收通过、无进程打开旧副本后，仅清除 `Devices.migration-backup-20261029`。其清理前分配空间为 **8,124,997,632 字节，约 7.57 GiB**。
- 清理后的再次冷启动与八项持久性检查通过。结束时全部 12 个原设备为 Shutdown，UDID 集合与迁移前完全一致。

两项清除的系统盘旧副本原分配空间合计 **16,979,054,592 字节，约 15.81 GiB**；这是已清除对象的分配空间口径，不保证受系统快照及其他活动影响的全盘空闲量恰好增加同值。OpenMontage 的 10 月 28 日验收与清理结果继续有效。

本轮证据：`/Volumes/SSD1/.codex-builds/StorageMigration-20261029/`，含 `recheck.log`、源/目标清单、`archive-recheck.json`、`cutover.json`、`xcode-destinations.log`、seed/verify 报告、`simulator-verified.png`、`cleanup.json`、`postcleanup-report.json`、`final-devices.json` 和 `STATUS.json`。10 月 28 日证据目录的 STATUS 同步指向本轮完成结果；失败和回滚日志仍保留。

恢复归档仍为 10 月 28 日目录内的 `simulators-before.tar` 与 `runtime-before.tar`，恢复步骤见同目录 `RECOVERY.md`；两个系统盘旧目录均已清除，后续恢复应先在新目录解压并验证归档，不能再使用历史的旧目录重命名步骤，也不能覆盖迁移后产生的新数据。

## 2026-10-29 维护优化

用户授权继续处理迁移后的维护问题。限定为三项：恢复材料移出构建缓存、运行时访问失败的明确提示、按需轻量健康检查。不卸载 SSD1，不改变系统隐私/全卷权限，不增加常驻监控，不操作真实图库或 USB 任务。

恢复证据的物理位置统一为 `/Volumes/SSD1/ImageAll-Backups/StorageMigration/`：原 10 月 28、29 日目录分别整体同卷移动到 `20261028/`、`20261029/`，旧路径保留兼容符号链接。历史记录保留原文字，新位置以此节及备份目录 README 为准。搬移保留目录 inode，两个归档 SHA-256 与原验收值一致；`relocation.json`、`archive-relocation-verification.json` 记录搬移及校验。归档仍与运行数据同盘，属于回滚材料，不代表异盘灾备。未获指定第二块备份盘，本轮不扩展到其他磁盘。

启动器在运行时入口为符号链接时先检查目标可访问性，目标失效时保留链接且拒绝本地替代安装。帮助信息区分磁盘/目录缺失、访问权限不足、运行时文件缺失和内容校验失败；错误通过现有 helper JSON 传到设置界面，不改变任务提交或授权流程。首次正常安装到未迁移目录保持原行为。

按需执行 `python3 scripts/storage/check_migration.py`：核对 SSD1 卷 UUID/挂载位置/可写状态、两个链接及目标的有效访问权限、当前 Xcode App 对应版本的 Python 可执行文件、默认设备集中的原设备存在性与可用性。任一挂载/入口异常即停止设备查询，避免错误入口触发空设备集初始化。输出 JSON，退出码 0/1 表示通过/异常；不自动修复、不读取照片、不启动或停止设备、不启动制作、不扫描全量文件。`simctl list` 可能唤起 CoreSimulator 服务。该轻量检查不替代内容校验或运行验收。

本机基线存放在专用备份目录 `health-baseline.json`，机器身份不写入仓库。可用 `--baseline <文件>` 指定其他明确建立的基线；升级后新增设备不报错，原设备缺失/不可用报错；新 App 对应运行时尚未安装时提示异常，正常启动组件完成安装后复查。

验收标准：恢复归档搬移后 SHA-256 不变；合成的目标缺失/权限不足/内容损坏均被真实 helper 拒绝并产生对应可操作提示；当前项目构建及正常合成制作回归通过；健康检查合成测试和本机检查通过。验收结果见本节后续完成记录及备份目录 `maintenance-20261029/`。

### 维护优化完成记录

- 当前项目普通 Debug 构建成功，`codesign --verify --deep --strict` 通过；未打包发布或手工替换安装 App，未启动生产 Photos 宿主。
- `scripts/openmontage/check_launcher_storage.py` 通过实际 Launch Services 调用当前构建 helper：合成断链、权限拒绝、内容损坏三项全部通过；断链保留且没有替代安装，失败时没有启动执行器。该脚本不卸载实际磁盘。
- 当前构建的正常合成制作、模板交换、同 PID 重复启动复用及离线结果复验通过；直接 XCTest 三项通过，执行器解析路径仍位于 SSD1，验收后已正常停止。
- 健康检查四项合成测试通过：正常路径、错误卷身份、断链拒绝查询且不补目录、原设备缺失报告。本机检查通过：卷身份、两处链接、当前构建对应运行时及全部 12 个原设备均正常。
- 完整记录位于 `/Volumes/SSD1/ImageAll-Backups/StorageMigration/maintenance-20261029/`；`mac-build.log`、`storage-errors.log`、`runtime-gate.log`、`health-tests.log`、`health.json` 分别记录上述证据。旧路径兼容链接可用，归档摘要未变。

本项维护已闭合。后续在 Xcode/macOS 升级或出现运行异常时按需执行健康检查；正常情况下不增加定时扫描或重复完整验收。若要增加异盘灾备，应另选明确的备份位置。
