# ImageAll 首版 Demo · 旅行图库

## 启动

在本项目根目录运行 `scripts/demo/start.sh`。等待 Mac 和 iPhone 模拟器都显示「已连接」和「个人建议 · 海边」。首次构建及 50 张图的本地分析需要一些时间。脚本依赖本机 Xcode、iOS 模拟器、uv、OpenSSL、FFmpeg 和项目已有的 LibRaw、Core ML 资源。它在 `.build/demo` 下创建专用目录和 Python 3.13 环境。Pillow 版本与 ModelBackend 锁文件一致。

启动脚本使用两个现有 Xcode 工程的 Debug 配置，打开独立标识的合成演示窗口。保持终端运行。用 ⌘Q 退出 Mac 演示会结束本次服务。再次执行默认会新建一批合成素材。需要继续上一次整理时，用终端打印的目录末段执行 `scripts/demo/start.sh --resume journey-abcdefgh`，把示例名换成自己的目录名。恢复后重新授权，旧凭据失效。已构建且源码未变时可直接用 `.build/demo/venv/bin/python scripts/demo/run.py` 启动。

## 一次完整演示

1. 在 iPhone 上查看 Mac 的普吉岛海滩和清迈湖景。点「断开」，对 beach.jpg 点「确认海边」，对 lake.jpg 点「改为湖景」。观察待同步数变为 2，点「重新连接」。Mac 上的人工决定会更新。视频卡片点播放，展开「信息与整理」可查拍摄与导入日期、分辨率、时长和通用场景建议。
2. 在手机上共享曼谷合成照预览，Mac 切换到「iPhone」。先看「原件在 iPhone · 仅共享预览」，再从 Mac 拒绝海边标签。手机也能看到这个决定。需要本地副本时点「按需导入这张原件」，保持手机应用在前台。只有这一步传输手机原件。
3. Mac 接入「一日游」文件夹，搜索「一日游」。收藏 pier.jpg，展开信息，输入「片头」添加标签，再输入「周末」设为相簿。用「清迈 片头 照片 JPG 周末」组合查找，可再加拍摄年份。演示只接入预置的合成图库和合成文件夹。
4. Mac 点「允许查询旅行来源」和「复制查询授权」。在另一个本地终端进入项目目录，执行下方命令。也可以在带有该环境变量的本地 Agent 会话中说「帮我剪辑一个今年在泰国海边的小短片」。Agent 负责理解语言并调用相同的只读 CLI。不要把授权值发到聊天中。

```bash
export IMAGEALL_GRANT="$(pbpaste)"
python3 scripts/demo/agent.py query --country 泰国 --tag 海边
```

5. `trips` 是推测的行程，`matches` 给出依据和不含路径的引用。`pending` 待确认，`missing` 仅列出缺失字段。查询默认按本机当前拍摄年份，可附加 `--year`、`--place`、`--format mp4`、`--kind video`、`--minSeconds 2`、`--maxSeconds 5`。更改查询或修改标签后请重新核对授权。
6. 在 Mac 的 Agent 区勾选候选，先只允许预览并点「更新所选授权」。在终端运行 `python3 scripts/demo/agent.py preview`。调整选择，勾选原件并更新授权。以下命令按拍摄顺序交付当前选片并生成无声粗剪。保留程序打印的文件路径，单次授权下同名交付文件不会被覆盖。

```bash
python3 scripts/demo/agent.py selection
python3 scripts/demo/agent.py original | python3 scripts/demo/cut.py -
```

7. 点「撤销全部访问」，重复查询应返回 403。执行 `unset IMAGEALL_GRANT`。已交付的本地副本仍可打开。

## 本轮验收记录

- macOS 26.5.1、Xcode 26.6、iPhone 17 Pro 模拟器与 iOS 26.5。两个原生目标构建和运行通过。已按用户决定使用模拟器验收，物理 iPhone 尚未验证。默认连接只用本机回环，手机连接使用固定证书指纹。
- 手机离线两项决定在退出进程前已写入队列。重新启动后队列从 2 降到 0，Mac 两张图的版本各从 0 升到 1。反向拒绝、手机预览和单张导入已在界面核对。关闭整套程序后用 `--resume` 复查，标签、收藏、相簿与已接入的来源均保留，授权关闭。
- DINOv2 样本匹配与 TinyCLIP 场景建议跑在 Mac。40 张独立合成留出图含海滩、湖景各 20 张。反馈前、后前 20 条均命中 20 条，总建议数由 40 降到 20。本次减少了错误建议，排名前 20 的命中率没有提升。留出图与训练图采用同一绘制方法，不能据此推断真实照片的准确率。
- Codex 把自然语言要求转成按当年、泰国、海边求交。两次推测行程分别为二月普吉岛和八月甲米，各一张照片和一段视频。四项确定结果包含刚确认的海滩，排除了湖景、跨年素材、印尼海滩和私密来源。另有一张待确认，一张缺失国家和拍摄时间。未调用 Claude Code 或付费模型。
- 未授权、仅预览时取原件、越过选片范围与撤销后取材均被拒绝。FFmpeg 读取四个原件，输出 960 × 540、24 fps、240 帧、10 秒的 H.264 视频，全片解码通过。脚本使用 [FFmpeg concat 滤镜](https://ffmpeg.org/ffmpeg-filters.html#concat)。
- 回归命令为 `.build/demo/venv/bin/python scripts/demo/test_demo.py`。如要复用本次原生模型输出，给该命令设置 `DEMO_FEATURES="$PWD/.build/demo/实际目录名/features.json"`。两种方式均已通过。覆盖授权隔离、行程明细、时长筛选、缺失信息、重试去重、陈旧版本冲突、样本不足和来源整理。
- 开发中遇到一次 CoreSimulator 服务异常，恢复后重新完成离线落盘和重启验证。合成服务与日常数据库相互独立，未测试真实图库、真机局域网、后台传输或正式发布包。网页保持冻结。

架构和适用边界见 [ADR-128](ADR-128-SYNTHETIC-DEMO.md)。
