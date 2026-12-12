# WristCards 实施记录 · 2026-12-12

0.1.1 修复首次读取媒体清单的 SQLite 错误、同页移出牌组后残留、游标越过缺失记录和旧确认卡住发送状态。当前快照使用修订索引，离线队列直接统计数据库标量。保留原始 0.1.0 交付文件，升级包单独带版本号。

- [x] 仓库与指令核查，调研源码、接口、许可证与同步协议，确定离线历史保留策略。
- [x] 实验 B/C 在 Windows 和隔离 Linux 上验证官方核心、回环同步、媒体和延迟回放限制。
- [x] 实验 D 的 Linux 部分。Swift 本地调度、固定样本差分、SQLite 事务与迁移、丢失确认和跨语言原生上游闭环。
- [x] 实现手机管理端、Watch 复习与同步源码、最小 WatchProbe、XcodeGen 和 Codemagic 两条工作流。
- [x] Bridge、OpenAPI、容器、恢复演练、1 万卡测量、主开发者复查及故障注入复测。
- [x] 实验 A 和 D 的 Apple 编译部分：Codemagic Xcode 26.4 上 25 项 Swift 测试、模拟器与设备四路构建、arm64/arm64_32 切片、WatchProbe 与未签名 IPA 全部通过。
- [ ] 实验 A 和 D 的 Apple 签名与真机部分。等待开发者证书、描述文件和实体手表。
- [ ] 解决跨日历史回放、冲突处理工具及更多调度分支差分，保持正式写入关闭。
- [ ] 群晖、HTTPS、桌面 GUI、AnkiMobile、断网一周与 Watch 实机专项验收。

[测试报告](docs/TEST_REPORT.md) 记录各项状态。[限制](docs/KNOWN_LIMITATIONS.md) 列出未满足的验收条件。
