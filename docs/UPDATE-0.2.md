# WristCards 0.2.0 · 升级、复习与审计

0.2.1 修正见[复查报告](REVIEW-0.2.1.md)。本次交付为源码，基于 0.1.1 的 XcodeGen 修正版。先备份并升级 Bridge，再装两端客户端。新版需要 /profile 和 /reviews/history。无需新建或删除牌组，所有端都没有这两种操作。Bridge 仍会反映原生 Anki 从外部同步来的变更。

## 每周重装

1. 退出复习，在手表点「立即同步」。确认最新同步时间、待确认 0、无冲突，且上游写入已启用。手表断网时留在 SQLite 的记录无法靠重装找回。出现失败、待确认或冲突时先保留旧应用，尤其注意跨学习日的离线记录。
2. 手机下拉刷新「逐卡复习明细」和「同步记录」，核对最后一笔卡片 ID、时间、评分和 Anki 确认状态。手机请求同步会通知手表独立上传，发送通知并不代表手表已经完成。不要单凭手机收到 Bridge 响应就删应用。
3. 重装后如果 Keychain 仍有效，打开并同步。否则重新登录同一 Bridge，配对手表。手机先读服务器偏好，手表取回配置、当前卡片、授权范围内的 WristCards 评分历史和媒体。应用不会从服务器下载密码或旧设备令牌。
4. 同一设备恢复时沿用服务端下一个序号。新身份的历史按 UUID 放入只读归档，不重新上传，不与本地评分重复计数。归档里仍待确认或冲突的卡片暂停出题。完整的原生 Anki revlog 不属于这份归档。历史按页重读，随数据量增长会增加耗时。

## 复习

- 翻面后四个评分按钮固定在底部，答案单独滚动。进度在内容末尾。触感在本地事务成功后触发。计时累计前台活跃区间，包含查看答案的时间。
- 「撤销」按相反顺序逐笔操作。只要最新一条还未尝试发送且属于当前学习范围，就能继续撤销。网络超时后对方可能已收件，因此发送过的记录保留。自动同步默认在退出复习后进行。
- 当本轮无待学时，可选择 1 至 100 张追加新卡或已到期的复习卡，不超过实际可用数量。沿用原牌组和 FSRS 事件，不改每日上限、不提前复习未来到期卡。当前轮额外数量不跨退出保留，已答评分照常持久化。
- iPhone 可选全部、单个或多个牌组。按牌组 ID 精确选择，子牌组须单独勾选。保存设置后再让手表同步。离线手表收到设置前仍可能持有旧内容。变更范围前先上传待确认记录，超出新范围的离线记录会保留为冲突。
- 音频策略默认下载全部 MP3，仍受 Wi-Fi 和容量限制。点播模式或仅文字模式不会预取。自动发音默认关闭，开启后还需 Anki 牌组允许，只播放当前面的音频。音量为应用内播放器增益。应用静音或音量为零会阻止点播和自动发音，不影响预缓存。
- 使用 [AVAudioSession ambient](https://developer.apple.com/documentation/avfaudio/avaudiosession/category-swift.struct/ambient) 交由系统管理静音，未使用私有 API。控制中心静音、耳机与手表扬声器切换须实机测试。需要确保无声时启用应用内静音。

## 只读 MCP

在 Linux 的 backend 目录、已安装依赖的环境中运行 `python -m app.audit_mcp`。工作目录、解释器与 WC_DATA 应指向同一套 Bridge。它只读 ledger.sqlite，不加载 Anki，不要求管理密码，不自动同步。容器中的本地 MCP 客户端也可通过 stdio 启动，命令为 `docker compose exec -T bridge python -m app.audit_mcp`。客户端进程需有适当的宿主机访问权限。

远程客户端可使用独立的 HTTPS 路径 `/mcp`，不带 /api/v1 前缀。默认关闭。在凭据管理器生成独立高熵令牌，将其 UTF-8 字节的 SHA-256 小写十六进制摘要放入 WC_MCP_TOKEN_SHA256。客户端通过私密配置提供 Authorization Bearer 原文。它与设备凭证分离。仅支持无浏览器 Origin 的客户端，未实现 OAuth。请勿记录请求正文、Authorization 或在对话中粘贴令牌。采用 [MCP Streamable HTTP 的 JSON 响应和 stdio](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports)。

连接好后可对 Agent 说「查看今日更新，按卡片列出评分、耗时和新到期时间，指出待确认、冲突和可疑调度，并核对最后一次手表回报」。Agent 应执行以下查询。

| 工具 | 信息 |
| --- | --- |
| daily_reviews | 当日事件数、去重卡数、总秒数、逐卡评分、前后调度、Bridge 实际写入版本的状态、时间与异常信号、最近手表回报 |
| sync_journal | 设置、手机请求、手表回报、同步前备份、Anki 同步起止和失败。用 request_id 关联一次手机请求和手表响应 |

可选参数为 day（YYYY-MM-DD）、offset_minutes（默认 480）、rollover（默认 0，可按 Anki 日界设为 4 等）、offset、limit。0.2.1 起，more 为 true 时保留第一页的 day、through、时区和日界，将 next_offset 作为下一页的 offset。整日统计不要重复相加。day 以实际复习时间归日。received_during_day 是当天收到的笔数，可能含以前离线作答。last_watch_report 可能早于查询日，请比对时间。评分 1 至 4 对应重来、困难、良好、简单，时间戳为毫秒。零耗时、超过五分钟、复习次数或到期异常等仅作为复核线索。accepted 仅表示接收，applied 表示副本已写，synced_upstream 才是已获上游确认。即使未启用上游，MCP 也可以查询已收到的记录。

## 回退

手机「同步记录」可将旧设置另存为新版本，保留后续历史，不重复执行旧清缓存命令。手机和手表先记本地日志，失败后重试同一 UUID。服务端保存配置版本、数据修订与事件。允许写入的同步会先请求 Anki 原生轮换备份，失败则中止。无变化时可能复用已有备份。WC_DATA/checkpoints 下的 .colpkg 不含媒体，也不包含独立 Bridge 账本。请继续按 [停机备份流程](SECURITY.md) 对整个数据目录做独立备份，恢复至空目录隔离核对。不要自动回滚已同步的 Anki 历史或在 full_sync_required 时自行选择覆盖方向。

## 图标和验收

[手表圆形预览](Watch-preview.png) 与 [iPhone 预览](iPhone-preview.png) 分别来自 [Watch SVG](WristCards-Watch.svg) 和 [iOS SVG](WristCards.svg)。安装 resvg-py、pypng 后可用 `python scripts/render-icon.py` 重建。两个 AppIcon 目录各含 1024 × 1024 不透明 PNG，Watch 由系统裁成圆形。

Windows 合成数据验证通过 39 项后端 pytest，包括回环 Anki 服务器、MP3、逐卡明细、MCP 两种传输、备份失败保护和重装历史。保留一条 Starlette 弃用警告。Swift 源码经过 tree-sitter 语法检查，并独立运行了 SQLite 建表、历史去重、序号恢复、待确认隔离和日额度查询。新增 Swift XCTest 尚未执行。本机没有 Swift 工具链、Xcode 或 Apple 设备。请在 Apple 构建环境运行 apple-checks 和 apple-unsigned-ipa，再验证真机评分布局、静音、音量、触感、离线重装和 WatchConnectivity。0.1.1 的 IPA 和云构建记录不能证明此版可安装。
