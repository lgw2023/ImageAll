# 独立网页开发

> 网页版自 2026-12-19 起暂停开发，冻结在 `21c0a121`。以下流程留待项目所有者明确恢复后使用。

在 `/Volumes/SSD1/ImageAll-Web-Dev` 的 `lgw/imageall-web-dev` 分支工作。
`/Volumes/SSD1/ImageAll` 保持 main，用于稳定集成。
日常 App 的固定副本位于 `/Volumes/SSD1/ImageAll-Daily/ImageAll.app`；复制完整性和签名
已核验，未自动启动。它保留原有日常数据身份，不能当作第二个隔离测试 Host 启动。

```sh
cd /Volumes/SSD1/ImageAll-Web-Dev/WebCompanionApp
npm ci
npm run dev
```

需要 Node >=22.12 和已安装的 Google Chrome。命令自动打开独立 Chrome 窗口，
地址为 `http://127.0.0.1:5173/web-v2/gallery`。请在这个窗口操作，编辑 `src/`
后由 Vite 热更新；不需要退出或重启日常 Mac App。关闭窗口或 Ctrl+C 停止开发环境。

使用合成照片和模拟 Host；收藏、标签等支持的操作仅影响本窗口内存，重启开发环境重置。
未覆盖的接口明确失败，不回退到真实 Host。普通浏览器直接打开 URL 不提供模拟接口。
当前主要用于已登录状态的前端交互；登录/退出等流程继续使用对应 E2E 测试。

```sh
npm run test:dev-sandbox
npm run typecheck
npm run test:run
npm run build
npm run test:e2e -- --project=chromium-desktop --workers=1
```

独立入口 smoke 使用 5174；现有构建 E2E 使用 4173。所有端口都必须空闲，不结束占用者。
构建产物在本 worktree 的 `ImageAll/Resources/WebCompanionV2`，不会复制进日常 App。

当前入口不启动 Swift Host。真实后端联调的隔离要求见
[ADR-072](../docs/ADR-072-WEB-DEVELOPMENT-ISOLATION.md)。不要将 dev server 代理到日常
8787/8788，不要运行会覆盖共享 DerivedData 或重启日常 App 的脚本。

## 合入前验证内置网页

从仓库根目录运行：

```sh
python3 scripts/verify_web_release.py
# 可选：验证另一个已存在于本地的提交
python3 scripts/verify_web_release.py --ref <commit>
```

需要 Python 3.12+、Git 和能安装锁定依赖的 Node/npm（项目要求 Node ≥22.12；
此门禁已用 Node 24.24.0、npm 11.21.3 验证）。它只读取指定提交中的网页源码和内置资源，
不读取未提交的修改。准备合入时，先在隔离网页工作区用 `npm run build` 生成资源，将源码、
锁文件（如果有变化）和资源放在同一个候选提交，再检查该提交。

门禁在临时目录安装锁定依赖，运行类型检查、Vitest 和正式构建；校验静态资源清单及离线
引用，并逐字节对比全部生成文件和提交里的内置文件。缺失、多出或内容不同都会返回失败。
不覆写当前工作树、不启动 Mac Host、不读取真实图库，也不部署。默认不启动浏览器，
不替代真实 Mac/iPhone 验收。为核对候选版本，把输出中的提交号与最终合入候选的提交号一起记录。

### 可选：浏览器验收

默认命令无需浏览器。要对同一候选提交、同一份通过一致性检查的构建产物继续跑 Chromium
验收，可在网页开发工作区先安装该提交锁定的依赖和 Playwright Chromium，再从仓库根目录
运行：

```sh
(cd WebCompanionApp && npm ci --ignore-scripts && npx playwright install chromium --only-shell)
python3 scripts/verify_web_release.py --browser-smoke
```

如果 CDN 不可用，传入已安装的 Chrome / Chromium **可执行文件**，不用另下 Playwright
浏览器。Linux 上须传入可运行的文件，不能用没有浏览器本体的系统启动脚本。

```sh
python3 scripts/verify_web_release.py --browser-smoke --browser-executable /absolute/path/to/chromium
```

验收只在临时目录启动 `127.0.0.1:4175` 上的 Vite preview，不复用已运行的服务；
若端口被占用会失败，不停止占用者。测试中图片和 Host 请求都用合成夹具，核对退出后立即
锁定、退出失败后不自动恢复旧会话、重新认证后重取图库，以及 PWA 不缓存私有内容、媒体授权
不跨标签共享。浏览器启动或测试失败会让门禁非零退出；不下载浏览器、不连接真实 Mac Host，
也不代替 Safari 或真实设备验收。三个场景均为必跑：退出隔离、PWA 离线公共壳、PWA
媒体授权。门禁按合成 spec 和稳定的 `@release-…` 标签核对，每个场景必须恰好执行一次并
实际通过。即使 Playwright 退出 0，缺项、跳过、重复或没有有效报告也会失败。浏览器模式
只适用于含此验收配置与三个场景标签的候选提交。

需要留下诊断回执时，显式指定一个**尚不存在**的目录；父目录必须已存在、不经过符号链接，
并位于源码工作区和受保护媒体卷之外。可与 `--browser-executable` 同用：

```sh
python3 scripts/verify_web_release.py --browser-smoke --browser-evidence /canonical/private/path/new-browser-run
```

只在进入合成浏览器阶段时创建该目录。即使 Playwright 失败也尽量记录
`browser-result.json`，其中只有提交号、浏览器测试命令退出码，以及两份指定合成用例的文件名、
行号和状态。`requiredCases` 区分缺项、重复和未通过；`gatePassed` 才是整个浏览器门禁的
结论，不能只看 `runnerExitCode`。用例启动前失败时可能没有逐项记录，`reportAvailable`
会说明是否收到可用报告。
退出失败仍为非零。不保留原始报告、错误栈、请求、截图、trace 或浏览器资料；详细报错请查本次
终端。未指定该参数时不写外部目录。

### 复测 10k 图库性能

这是串行合成性能测试，与上面的三项发布冒烟检查分开。在**独立网页工作区**内，从
`WebCompanionApp` 运行以下命令。默认使用项目现有的 Chrome 渠道；若用已安装的
Chromium，可为所有 A/B 轮次指定同一个绝对路径。

```sh
npm ci --ignore-scripts
npm run build
# 可选：export IMAGEALL_RELEASE_CHROMIUM_EXECUTABLE=/absolute/path/to/chromium
npm run test:e2e -- --project=chromium-desktop --workers=1 --reporter=list performance.spec.ts
```

每次运行单独启停本机 4173 上的 preview，不复用其他进程。对照基线和候选时，各自从干净
的独立工作区构建，以 A/B/A/B 交错串行至少各跑两轮，不同时运行其他浏览器测试。记录提交号、
浏览器版本、每轮退出码和整条 `[10k-performance]` JSON（含 `fixtureHash`）；失败轮不要丢弃。
`viewerP95Ms` 包含 Playwright 的定位、可点击检查和可见性断言，现有门限严格小于 250 ms。
`clickToDialogFrameMs` 从浏览器的真实 click 记录到弹窗打开后的一次帧机会，是用于归因的观察值，
不是屏幕像素首帧，也不能替代门限。每轮 8 次打开时，所报 P95 就是该轮最慢值；同时记下卡片数、
长任务及滚动锚点，不用少量通过轮次声称总体稳定改善。
