# 架构与数据边界

```mermaid
flowchart LR
    Phone[iOS 管理] -->|HTTPS 管理授权| API[FastAPI]
    Phone <-->|偏好、短码和汇总| Watch[watchOS SwiftUI]
    Watch <--> Store[(本机 SQLite)]
    Watch --> Scheduler[Swift FSRS 和日界逻辑]
    Watch <--> Audio[本机 MP3]
    Watch <-->|HTTPS 事件、分页、音频| API
    API --> Worker[单线程 Service]
    Worker <--> Ledger[(持久事件和变更日志)]
    Worker <--> Replica[官方 Anki 26.11 独立副本]
    Replica <-->|原生集合和媒体同步| Server[原有 Anki 同步服务器]
    Server <--> Other[桌面 Anki 和 AnkiMobile]
```

## 设备端

- `apps/watchOS` 管理学习会话、牌组、统计、配对和音频。`StudyModel.rate` 在主线程确认展示的卡片仍与数据库一致，等事务成功再更新进度并触发触感。离线读取和调度都没有网络前置条件。
- `Sources/WristCore` 通过系统 SQLite C 接口工作。每个设备 UUID 有独立目录，WAL、FULL 同步、串行锁和 BEGIN IMMEDIATE 保护写入。初始化事务内按 `schema_migrations` 逐版本升级 schema 至 v5，回填旧历史索引列，核对设备身份。`decks`、`cards`、`review_events`、`media`、`deferred_changes` 为实体表，`notes` 为笔记 ID 视图，`deck_configs`、`sync_state`、`sync_outbox`、`device_config` 为逻辑视图。没有笔记编辑器或原始笔记字段库。令牌只在 Keychain。
- 评分分配 client_sequence，写入前一状态、完整事件及卡片新状态。待发视图由历史表生成，避免双写分叉。发送前设置 in_flight，进程重启后释放并携原 UUID 重试。已发送记录不允许本机撤销。媒体独立于历史，清理音频不改变游标。
- `SyncEngine` 串行化一次同步，每批上传 40 条事件，调用 Bridge 同步，再查询确认并按每页 80 条下载修订。接收端过滤牌组。启动、前台、网络恢复、结束学习和系统允许的刷新可触发同步。后台只尝试事件和数据同步，不承诺实时更新。URLSession 为 ephemeral 前台会话。
- `apps/iOS` 管理 HTTPS 登录、绑定、授权撤销、配置和统计汇总。`apps/Common/Link.swift` 仅交换设置、一次性配对码及汇总。关闭 iPhone 后的实际网络和播放能力待验。

## Linux 端

FastAPI 入口只运行一个 worker。单线程 executor 串行访问账号库、账本和 Anki。并发同步请求共享一个进行中的任务，客户端取消不会取消正在进行的原生操作。不同 SQLite 数据库之间没有跨库事务，恢复依赖事件 UUID、已提交状态、revlog 和卡片标记，详见 [协议](SYNC_PROTOCOL.md)。

Anki 渲染后提取纯文本、换行、粗斜体片段和 sound 引用。SwiftUI 显示文字和受限样式，不执行 HTML 或 JavaScript。MP3 按哈希去重，Watch 校验大小、SHA-256 和预算后原子写入，失败后重试完整文件。卡片按页持久化，音频索引通过 SQLite json_each 读取。Bridge 每次同步仍扫描完整副本，内存随集合规模增长。

## 运行不变量

仅支持单账号、单实例、单副本。任何全量方向都不由常规服务选择。服务器端密码不经过手机或手表。设备不可见的牌组仍属于同一账号，选择下载不构成权限隔离。断网历史留在 Watch，未得到上游确认的状态不由增量下载覆盖。
