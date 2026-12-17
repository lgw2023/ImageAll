# 原生候选合入前验收清单

这份清单把最近的高风险变更绑定到现有的 `ImageAllTests`。它不是运行记录，也不是签名、
安装或发布许可。Linux 上只执行静态核对：

```sh
python3 scripts/verify_native_release_checklist.py
```

校验器核对仓库内链接、共享 scheme、测试目标的 Sources 清单和下面的 XCTest 方法名。
不执行任何测试方法，不启动 App、浏览器或 Host。变更方法、目标或入口时同时更新清单。

## 原生执行前先隔离

必须满足[本机测试数据安全策略](LOCAL-TEST-DATA-SAFETY.md)：

- 在没有连接真实媒体卷、没有真实 Photos 图库、没有登录 iCloud、没有生产 App 容器、配对
  凭据或书签的专用 macOS 测试环境执行。用全新私有临时目录存放构建、测试库、侧车和证据。
  仅改 `HOME`、`TMPDIR` 或端口不是隔离。无法证明隔离时记录 `NOT_RUN` 并停止。
- 只使用下列**直接 XCTest bundle** 选择器、合成数据和已有故障注入夹具。不得改用
  `xcodebuild test`、Xcode 的 Test 按钮或打开普通 `ImageAll.app`：生产宿主可能在方法执行前
  初始化系统图库。只对当前候选在独立 DerivedData 执行 `build-for-testing`，不部署、不替换
  日常应用。诊断代码缺失、依赖或签名不匹配时，记录阻塞，不改用生产应用。
- 直接 runner 以 [现有 XCTest 调用](../scripts/openmontage/release.py)为格式参考；**不要运行
  那个发布脚本作为本清单的一部分**。在独立环境，从同一次候选构建取得
  `ImageAll.app/Contents/MacOS/ImageAll.debug.dylib`、同包
  `PlugIns/ImageAllTests.xctest` 及其 Frameworks。准备隔离的 `HOME`、`TMPDIR`
  与该次构建的动态库路径后，用当前 Xcode 的 `usr/bin/xctest` 直接执行
  `-XCTest <逗号分隔的选择器> <完整测试 bundle 路径>`，以 `DYLD_INSERT_LIBRARIES`
  指向同次 Debug dylib。下列命令仅打印选择器，不负责运行 Xcode：

```sh
python3 scripts/verify_native_release_checklist.py --print-selectors
```

## 定向 XCTest

**Mac 首次接入。** [LibraryWorkspaceModelTests](../ImageAllTests/LibraryWorkspaceModelTests.swift)
使用替身服务，区分没有媒体来源、连接空来源和过滤无结果，不需要连接 Photos。

```xctest-selectors
ImageAllTests.LibraryWorkspaceModelTests/testPresetTagsDoNotHideFirstMediaSourceOnboarding
ImageAllTests.LibraryWorkspaceModelTests/testFirstMediaSourceOnboardingDoesNotAppearInFilteredGrid
ImageAllTests.LibraryWorkspaceModelTests/testFirstMediaSourceOnboardingDoesNotAppearForConnectedEmptySource
```

**设备撤销与持久回执。** [RemotePairingStoreTests](../ImageAllTests/Remote/RemotePairingStoreTests.swift)、
[RemoteIdempotencyStoreTests](../ImageAllTests/Remote/RemoteIdempotencyStoreTests.swift)和
[RemoteCatalogFacadeTests](../ImageAllTests/Remote/RemoteCatalogFacadeTests.swift) 使用独立存储及替身：
写失败时不确认撤销，重试后重启仍撤销；回执无法落盘时不进业务，损坏账本保留，同一操作
不并发执行，修复响应写入失败后也不重跑业务。此项不连接实际手机或生产 Host。

```xctest-selectors
ImageAllTests.RemotePairingStoreTests/testRevocationWriteFailureDoesNotCompleteAndRetrySurvivesRestart
ImageAllTests.RemoteIdempotencyStoreTests/testDurableReceiptDoesNotEnterCommandWhenLedgerCannotBeWritten
ImageAllTests.RemoteIdempotencyStoreTests/testDamagedLedgerRemainsUntouchedAndRefusesDurableCommand
ImageAllTests.RemoteIdempotencyStoreTests/testDurableReceiptRejectsConcurrentReplayBeforeCommandReturns
ImageAllTests.RemoteCatalogFacadeTests/testSourceMaintenanceWithUnwritableResponseDoesNotRunAgainAfterRestart
```

**恢复与回滚。** [CatalogSnapshotReplacementTests](../ImageAllTests/Database/CatalogSnapshotReplacementTests.swift)
固定到独立合成 SQLite。健康回滚恢复原件且备份仍保留；结果摘要不同、原件不可打开或存在
意外 WAL 时不得确认成功。[CatalogBootstrapFailureTests](../ImageAllTests/Startup/CatalogBootstrapFailureTests.swift)
确认回滚失败时不启动目录运行态。

```xctest-selectors
ImageAllTests.CatalogSnapshotReplacementTests/testPostReplaceValidationFailureRollsBackAndQuarantinesCandidate
ImageAllTests.CatalogSnapshotReplacementTests/testRollbackThatRestoresDifferentBytesRequiresManualInterventionAndKeepsOriginal
ImageAllTests.CatalogSnapshotReplacementTests/testRollbackThatMatchesAnUnreadableBackupStillRequiresManualIntervention
ImageAllTests.CatalogSnapshotReplacementTests/testRecoveryLeavesUnexpectedSidecarAndOriginalBackupUntouched
ImageAllTests.CatalogBootstrapFailureTests/testRollbackFailureDoesNotBecomeReady
```

**标签撤销冲突。** [TagCatalogTransactionTests](../ImageAllTests/Catalog/TagCatalogTransactionTests.swift)
使用合成目录库：新决定和明确的再次清除均不得被旧撤销覆盖；有冲突时整批不写；无关编辑
不妨碍还原原决定。

```xctest-selectors
ImageAllTests.TagCatalogTransactionTests/testVersionedUndoPreservesNewDecisionAcrossWritersAndRefusesEntireBatch
ImageAllTests.TagCatalogTransactionTests/testVersionedUndoTreatsExplicitClearOfAlreadyUnknownAsNewerDecision
ImageAllTests.TagCatalogTransactionTests/testVersionedUndoAllowsUnrelatedEditsAndRestoresOriginalDecision
```

## 仍需单独验收的界面和设备场景

| 场景 | 只在合成环境中验什么 |
| --- | --- |
| Mac 瘦身防误删 | [源码接线检查](../scripts/test_native_library_slimming_delete_safety.py)不能证明焦点。参考[原生合成窗口准备](VIDEO-MAC-ACCEPTANCE.md)，只用可丢弃素材确认默认动作是可恢复回收；永久删除确认的初始焦点、Return、数字键盘 Enter 和 Escape 都不应直接删除；回收可以恢复，失败不降级成永久删除。 |
| iPhone 持久交接 | [合成导入入口](../scripts/mobile/run_import_task_e2e.py)与[历史导入证据](MAIN-IMPORT-WEB-ACCEPTANCE-20261123.md)可帮助准备。分开记录模拟演练和实体 USB；只用隔离 Mac 与专用测试手机或模拟器、捏造媒体与会话。覆盖暂时断线、Mac 确认接手、手机可离开、Mac 独立完成，观察无重复发布、零未授权清理。不得使用日常连接手机或现有目录当 fixture，也不要调用需要实际设备配置的入口来替代隔离。 |

### 收尾验收：同一候选的两条原生门槛

1. **合成图库导入 → Web 浏览、打标、撤销。** 在上述隔离环境中，参考[合成导入入口](../scripts/mobile/run_import_task_e2e.py)的无设备模式和[内置 Web 历史验收](MAIN-IMPORT-WEB-ACCEPTANCE-20261123.md)。把捏造媒体导入独立目录库，由同一候选的 Swift 测试 Host 与内置 `/web-v2/gallery` 浏览同一批已发布资产：能打开预览，打标后重新读取确实生效，撤销并刷新后恢复原决定。用 Host 的权威读回核对变更前、打标后、撤销后三个状态，同时核对发布数量、身份无重复及合成来源无意外写入。单独通过导入和替身浏览器用例不等于这条闭环通过。
2. **Swift Host 写入成功、HTTP 回执丢失 → 同 ID 重试。** 只在隔离测试 Host 中，于业务已写入且成功结果已落盘后丢弃首次 HTTP 响应；以同一合成目录库和回执账本新建 Host、store 和 facade，重发同一 `operationID` 和同一逻辑请求。应重放已持久化结果，核对响应标识、`replayed`（接口提供时）及写入次数或版本无二次变化。另测只保留了操作登记、结果无法确认的分支：必须明确告知未确认并引导刷新核对，不重写，不把旧撤销凭证过期解释为已执行。标签决定与撤销的旧路径并非写入和回执的单一事务，不能假定回执未落盘仍可跨重启防重。[账本测试](../ImageAllTests/Remote/RemoteIdempotencyStoreTests.swift)和上面的来源维护故障 XCTest 只是分层参考，不能替代实际 Host 与客户端链路。

两条各自记录结论。没有能安全跑完该链路的入口或没有实际运行时，记 `NOT_RUN`，不得改用普通 App 或生产 Host，也不得用同一个 facade 的重放、替身浏览器或历史记录代替。

## 记录

逐项记录候选提交、Mac/Xcode 版本、测试产物摘要、执行的选择器及实际运行数、通过/失败/跳过、
合成 fixture 根与安全边界确认。缺项写 `NOT_RUN`，跳过不能算通过。云端的 Web、源码解析或
SQLite 探针不能替代原生 GRDB、Foundation 文件替换、SwiftUI 焦点或 iPhone 实机结果。
收尾两项另记执行入口、合成批次和请求标识、HTTP 回执状态、目录读回摘要、写入或版本差量以及对应证据；未运行注明阻塞。
不把真实照片、文件名、书签、凭据或逐项真实路径写进证据。
