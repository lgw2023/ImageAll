# ImageAll

ImageAll 是一款本地优先的 AI 个人相册。我们的目标是让相册从你的标注中学会你整理照片和视频的方式，让你在 Mac 和 iPhone 上互看图库、同步标签，也能让你授权的 AI Agent 按时间、地点和主题找到一段经历的素材。

通用 Agent 检索和完整双向互看仍是产品目标。现有能力和「今年在泰国海边」取材示例见[产品定位与验收场景](docs/ADR-127-PERSONAL-AI-LIBRARY.md)。

## 从这里开始

当前以 Mac 为中心。连接文件夹是原地索引。从 iPhone 导入会把选中的照片、视频及整理信息复制到 Mac，在所选磁盘上创建副本，**不会删除手机原件**。

- **接入图库**：在 Mac 的空图库总览选择连接文件夹或 Apple Photos。请区分原地连接来源和复制媒体到来源。
- **从 iPhone 导入**：在 Mac 的「设置 → 设备与导入」确认保存位置，按 [USB 导入指南](docs/USB-IMPORT-USER-GUIDE.md) 从手机选择并发送。
- **备份和恢复**：先看 [归档、备份与恢复指南](docs/ARCHIVE-RECOVERY-GUIDE.md)。手机显示「本批传输完成 · 可以拔线」只表示 Mac 已接管；「已导入 Mac · 可浏览」只表示该批已发布。两者都不等于已做独立备份，也不是删除手机原件的依据。

第一次练习备份或恢复时，请使用可丢弃的合成媒体和新的空目录，不要覆盖日常图库。真实数据的操作边界见 [资料保护说明](docs/LOCAL-TEST-DATA-SAFETY.md)。

## 项目入口

- [Mac 主程序](ImageAll/) · [Xcode 工作区](ImageAll.xcworkspace/contents.xcworkspacedata)
- [iPhone 伴侣](ImageAllMobile/) · [Web 伴侣](WebCompanionApp/)
