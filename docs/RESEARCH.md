# 技术验证依据

2026-12-12。先核对版本和实现路径，再决定哪些事件可以安全写入。实测结果另见 [实验记录](CORE.md)、[验收](TEST_REPORT.md)。

## Anki
- [官方发布 26.11](https://github.com/ankitects/anki/releases/tag/26.11) 与 [PyPI 26.11](https://pypi.org/project/anki/26.11/) 对齐，本机实际安装 Windows cp310-abi3 wheel，源码 3bd448040c3dd432134fa2e0284dd9a703b0b726，AGPL-3.0-or-later。通过独立客户端集合调用官方绑定。
- [自建服务器说明](https://docs.ankiweb.net/sync-server.html) 警告协议会变动。[同步说明](https://docs.ankiweb.net/syncing.html) 区分单向覆盖与日常合并。[Rust sync_collection_inner](https://github.com/ankitects/anki/blob/26.11/rslib/src/backend/sync.rs#L354) 在 normal_sync 后异步启动媒体同步，FullSyncRequired 另走全量分支。必须等媒体结果，遇全量要求停下。禁止组装数据库写请求或自动选择方向。
- [schema11.sql](https://github.com/ankitects/anki/blob/26.11/rslib/src/storage/schema11.sql) 和后续 storage 升级脚本定义 notes、cards、revlog 和 graves。card.due 随 queue 具有位置、学习日和秒等不同语义。revlog 主键是毫秒，不能充当分布式幂等键。卡片和笔记 ID 保持十进制字符串。
- [Python v3](https://github.com/ankitects/anki/blob/26.11/pylib/anki/scheduler/v3.py) 的 build_answer 默认填当前时间。[Rust answer_card_inner](https://github.com/ankitects/anki/blob/26.11/rslib/src/scheduler/answering/mod.rs#L321) 将 answered_at 传给 revlog 和 last_review_time，但 [learning.rs](https://github.com/ankitects/anki/blob/26.11/rslib/src/scheduler/answering/learning.rs#L79) 用当前秒数计算日内 due。仅改时间字段不能证明历史回放正确。无法证明安全时仅保存原始事件与冲突。
- [glechic 0.5.0](https://github.com/glechic/anki-connect-server/blob/50089154b44a7fa7ccb8e458ac05d997d55f8114/src/anki_connect_server/anki_wrapper.py#L1420) 的 answer_cards 启动计时并调用 answerCard，未接收历史时间。sync 辅助函数有全量上传和下载路径。核查该提交顶层文件及 pyproject 未找到明确授权条款，仅作研究，不复制或链接其代码。

## Apple 与 FSRS
- [swift-fsrs v6.0.0](https://github.com/open-spaced-repetition/swift-fsrs/tree/74cb02977ba94dd505aa2a13149238b5f5d48a1b) 为 MIT。Package.swift 工具链 5.10，只列 macOS/iOS，未声明 watchOS 验证。FSRSAlgorithm.swift 按长度选择版本，V6 使用第 21 个权重计算 decay。Anki 的 [Cargo.lock](https://github.com/ankitects/anki/blob/26.11/Cargo.lock) 固定 Rust fsrs 6.6.2。两端还要分别处理步进、日界、限额与扰动。
- [独立应用](https://developer.apple.com/documentation/watchos-apps/creating-independent-watchos-apps)、[内容更新](https://developer.apple.com/documentation/watchos-apps/keeping-your-watchos-app-s-content-up-to-date)、[WatchConnectivity](https://developer.apple.com/documentation/watchconnectivity) 的 Apple DocC 正文已核对。系统可通过手机代理、Wi-Fi 或蜂窝联网。Watch 直接持有 URLSession 与凭证，WC 仅负责可选配置。后台唤醒和传输时机受系统控制。
- [WWDC25 334](https://developer.apple.com/videos/play/wwdc2025/334/?time=909)、[Apple 架构公告](https://developer.apple.com/news/?id=zt8rydnt) 和 [TN3117](https://developer.apple.com/documentation/technotes/tn3117-resolving-build-errors-for-apple-silicon) 支持保留标准架构。Series 8 目标 arm64_32，Series 9 及后续、Ultra 2 在 watchOS 26 上支持 arm64。32 位 Int 不用来承载毫秒或 Anki ID。实验 A/D 见 experiments/WatchProbe，检查两个 SDK 及真机二进制切片，模拟器不能替代安装。
- [Codemagic](https://docs.codemagic.io/)、[iOS 签名](https://docs.codemagic.io/yaml-code-signing/signing-ios/) 将无签名编译与带证书、描述文件的分发隔离。本地无 Apple SDK，不作真机或发布结论。
