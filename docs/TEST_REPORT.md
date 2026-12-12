> 当前源码为 0.2.0。请先看[本版变更与验证边界](UPDATE-0.2.md)。以下保留 0.1.1 的设计和历史记录。

# 验收报告 · 0.1.1 · 2026-12-12

本次由主开发者自行复查、修复并重跑。所有数据库均为合成数据。Ubuntu 仅在获准的测试目录和隔离容器中运行，容器使用 `--network none`，临时 Anki 服务仅监听回环。没有连接正式账号，没有向原有服务器写入或部署常驻服务。

## Apple 交互更新复测 · 2026-12-12

同一隔离环境复测通过。Swift 核心 25 项（3.951 秒），Linux Python 后端 34 项（17.49 秒），独立回环 Anki 联调 1 项（4.87 秒）。保留了 Starlette 的弃用警告。此次未更改或重新构建 Bridge 镜像。

新增的 6 项 Swift 用例覆盖了左滑方向和阈值、翻卡与评分失效条件、手动同步反馈、无效变更拒绝、评分时卡片已被更新、上游确认时旧快照重放。评分会在 SQLite 事务中核对屏幕上看到的卡片，拒绝过期评分时不消耗事件序号。

另在断网容器中用临时替身代替 Apple 平台服务和属性包装器，编译两端的模型逻辑，使用实际 WristCore、SQLite 和调度器运行两张合成卡。已核对重复翻卡、隐藏后评分、重复评分与撤销、完成提示、静音开关和剩余事件条数。此检查不计入上述 25 项。SwiftUI 视图仅通过语法解析。尚无 Apple SDK 构建、触屏滚动、实际音频路由或触感硬件验收结果。

## Apple 云端真机架构构建 · 2026-12-12

在 Codemagic（应用 WristCards，`6b1cde97efbc9d702a6a208c`，mac_mini_m2，Xcode 26.4）上首次真实执行 Apple 构建。全部为未签名构建，无 Apple 开发者凭据参与。

| 项目 | 结果 | 证据 |
| --- | --- | --- |
| Swift 核心测试 | 25 通过 | `swift test --parallel`，macOS arm64，构建日志 `checks.log` 第 1–72 行 |
| iOS Simulator 构建 | 成功 | `ios-simulator.log` |
| watchOS Simulator 构建 | 成功 | `watch-simulator.log` |
| iOS 设备构建 | 成功，arm64 | `ios-device.log`，`lipo -verify_arch arm64` 通过 |
| watchOS 设备构建 | 成功，arm64_32 + arm64 | `watch-device.log`，双架构校验通过 |
| WatchProbe 探针 | 成功，arm64_32 + arm64 | `checks.log` 第 9356 行 |
| 归档 | 成功，24 MB `.xcarchive`，内含 `WristCards.app` 与 `Watch/WristCards Watch App.app` | `device-archive.log` |
| 未签名侧载包 | `WristCards-unsigned.ipa`，1 641 530 B，SHA-256 `fd4bcd7f34259416de76e6c77e8c0d10bf89712fa5a40739211177b12513bd30` | 工作流 `apple-unsigned-ipa` |

首次真机构建暴露并修复了三个只在 macOS 上才会出现的缺陷，Linux 静态检查与 `bash -n` 无法发现：

1. XcodeGen 2.49.1 配 Xcode 26.4 生成的两个 target 没有落到正确 SDK，`xcodebuild` 只列出 macOS destination。已在 `project.yml` 显式写入 `SDKROOT` 与 `SUPPORTED_PLATFORMS`，并用 `-showBuildSettings` 核对 `PLATFORM_NAME = iphoneos/watchos`。
2. `scripts/apple-build-matrix.sh`、`experiments/WatchProbe/check.sh` 和签名工作流里的 `lipo -verify_arch` 参数顺序写反，Xcode 26.4 直接报 `unknown architecture specification flag`。已改为 `lipo <file> -verify_arch ...`。
3. `experiments/WatchProbe/project.yml` 缺 `PRODUCT_NAME`，产物名退化为 `.app`，Xcode 报重复输出。已补齐。

另外补上 `UILaunchScreen_Generation` 与方向声明，避免新 iPhone 以兼容分辨率运行。

边界：以上只证明可编译、可链接、架构切片正确、Watch app 正确嵌入。签名、真机安装、触屏滚动、触感、音频路由、后台任务与低电量行为仍未验证；`apple-development-ipa` 签名工作流未执行。

## 0.1.1 基线结果

| 环境与范围 | 结果 | 证据与边界 |
| --- | --- | --- |
| Windows AMD64，Python 3.11.6，Anki 26.11 | 34 通过，9.39 秒 | `cd backend` 后 `python -m pytest -q tests`，pip check 通过 |
| Ubuntu 宿主，Linux x86_64 容器，Python 3.12.16，Anki 26.11 | 34 通过，15.31 秒 | 同一套后端测试，含官方临时同步服务器 |
| Linux Swift 6.2.3，SQLite 3.50.4，Swift-FSRS 6.0.0 | 19 通过，3.893 秒 | debug，含 WRIST_WIRE_LAB。此前另跑过上游库自身 105 项测试 |
| Swift JSON → Bridge → 官方回环服务器 → 独立客户端 | 独立集成测试 1 通过，6.67 秒 | `tests/verify_wire.py` 由 `wire_check.py verify` 单独调用，不重复计入 34 项 |
| Docker Engine 构建与启动 | 已构建验证 | Linux amd64 镜像 2b59730f5633，UID 10001、只读根、移除所有 Linux capabilities、无外部网络。两次启动均通过 /ready 和登录，均返回 101 张卡、revision 102，上游关闭 |
| XcodeGen、Codemagic、Compose | 部分静态检查 | 四份 YAML 可解析，六个 Shell 脚本通过 bash -n，两个 Bundle ID、独立标记和签名工作流 ID 已静态核对。Apple 源文件通过 Swift 前端语法解析，未进行 Apple SDK 类型检查、链接或签名。未执行 Compose CLI |
| watchOS / iOS | 尚未构建验证、尚未真机验证 | 未生成 Apple 二进制、IPA 或安装结果 |

Python 测试有一项 Starlette 对 AnyIO BlockingPortal 旧别名的弃用警告。未屏蔽警告。Swift 单独执行 `swift test` 时若没有准备临时交换目录，WireTests 会明确跳过。组合复现用安装完成的 Python 测试环境、Swift 6.2 和带 JSON 支持的 SQLite 开发库，项目根运行 `bash scripts/test-wire.sh`。脚本执行完整 Swift 套件与跨语言检查。本次 Linux 使用相同的 prepare、swift test、verify 命令，并将依赖指向已固定版本的离线镜像。

## 关键验证

- 四种评分加第一张卡第二次学习，Swift 生成 5 个 UUID。复用相同事件后本地 revlog 恰为 5 行。独立原生上游测试在第二次原生同步完成、mark_synced 前抛异常，再开服务重传，五项均回到 synced_upstream。第二客户端对照全部原始时间、卡片、评价、时长及各卡最后状态。最后一次合成时间为 1797050199123、1797050200123、1797050201123、1797050202123、1797050264123 毫秒，对应评分 1、2、3、4、3。跨语言测试通过文件传递 JSON，REST 另用 FastAPI TestClient 测试，尚未验证实体手表 HTTPS 传输。
- 0.1.1 回归中，修复前同页移出所选牌组、跳过丢失修订的测试均失败，空媒体表查询也复现了 no such column: name。修复后覆盖空库启动、媒体排序、缓存状态跨重启与清理、同页移出、快照与增量边界、旧确认释放发送状态、不同牌组日界、账本升级保留待发事件和空闲同步只调用一次原生接口。iPhone 清理时从全部下载改为点播，以及同步中暂存最新设置的交互仍待真机验证。
- 原生 HTTP 闭环测试在第二个客户端修改笔记，Bridge changes 返回更新。真实合成 MP3 经上游媒体同步和受认证的媒体接口下载，比对内容和 SHA-256。另测截断文件拒绝、越界路径、过期游标、请求体限制、认证失效、配对码重放及设备撤销。没有在手表扬声器或耳机实际播放。
- 桥接进程在官方答题提交后立即 os._exit(73)，重开后修复学习到期、只有一条原始复习。另测重复事件不同负载、缺号、乱序、相同毫秒、远端编辑或删除、参数变化、并发设备冲突、全量请求拒绝及停机备份恢复。服务端确认前异常属于故障注入，真实硬件断电未测。
- Swift 100 张卡按模拟时钟分批复习，首尾跨 7 天，重启保留 100 个唯一事件。使用丢首响应的测试传输验证重试，**此项没有将 7 天历史写入 Anki**。另测 SQLite 触发器强制写失败、游标事务回滚、撤销、迁移旧表、设备身份隔离、撤销后应用远端更新、延迟 tombstone、队列日限、时区与日界。手表进程强杀待验。
- 固定三类状态共 12 个评分分支通过。初测发现学习首步 Easy 相差一天，已按官方毕业下界修正。Hard 改为秒精度。另测自定义权重、目标保持率、最大间隔及新卡 Easy 的抽样范围。范围详见 [调度说明](SCHEDULER.md)，没有证明所有历史或任意牌组都与官方一致。

## 性能样本

`python benchmark.py --count 10000`。1 万张合成文字卡，80 条一页，共 126 页。单次计时，非均值。RSS 每 20 ms 采样，CPU 统计进程时间，目录字节为关闭数据库后文件长度之和。启动包含建立索引，分页测账本读取，不包含 HTTPS、Watch 传输、媒体或原生上游耗时。

| 环境 | 生成 s | 启动索引 s | 分页读取 s | 无变化扫描 s | CPU s | RSS 峰值 B | 文件 B |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Windows AMD64，0.1.0 本轮基线 | 0.434 | 3.726 | 5.109 | 5.547 | 13.828 | 114622464 | 34652200 |
| Windows AMD64，0.1.1 | 0.647 | 4.905 | 0.172 | 4.852 | 10.172 | 115068928 | 34770984 |
| Linux x86_64，1.5 CPU，1200 MiB 上限，0.1.1 | 1.571 | 13.648 | 0.434 | 13.124 | 28.111 | 119222272 | 34770983 |

Linux Swift debug 容器 2 CPU、2600 MiB 上限，1 万卡分批写入 1.840 秒，首次查询 10 张卡约 11 ms，日限后新卡剩余 100。已有 100 条当日记录时，50 次队列查询总耗时从 0.808 秒降至 0.078 秒。当前快照分页收益明显，Windows 首次建索引耗时在这组单次测量中增加了 1.179 秒，目录增加 118784 B。旧版本快照依然走历史查询，全量扫描耗时仍较长。实际 S8 延迟、耗电、内存和离线一周稳定性待测。

## 逐项验收

| 目标 | 当前状态 |
| --- | --- |
| 独立运行、手机关机、飞行模式 100 张、离线 MP3 | 已实现源码，真机尚未验证 |
| 跨日调度、重启和持久待发、联网重试 | 已自动化测试，模拟时钟与传输。跨日原生回放为已知限制 |
| 原始评分时间、重复上传、上游确认 | 已集成测试，同日匹配分支 |
| Windows Anki、AnkiMobile 读取与手机新增修改回传 | 独立官方核心副本已测，桌面 GUI 和移动端尚未验证 |
| 冲突保留、FSRS 差分 | 已自动化测试，范围限上述用例 |
| Docker 重复构建和重启 | 已构建验证，群晖尚未验证 |
| Codemagic、S8 和新款 Watch | 尚未构建及真机验证，缺 macOS 运行环境、签名和实机 |
| 未授权的生产修改 | 本轮未访问或修改生产服务 |

## 上线前实机清单

先用合成账号与 TLS 测试域名。验证 Codemagic 两个工作流、两种 Watch 真机架构和嵌入关系。安装到已注册的 S8 及较新设备，预下载带音频牌组后关闭手机，飞行模式连续完成 100 张，在提交后强杀并重启，核对事件数、离线播放和日期边界。恢复网络，在确认前断连再重试，核对 Windows Anki 和 AnkiMobile 的原始记录、到期、统计与音频。验证其他端新增、编辑、删除和同卡冲突。最后独立演练正式集合备份恢复。任一项未满足都不能把该项标记为已验收。

## 交付镜像

Linux amd64 镜像已导出并取回，文件大小 63,776,433 B。两端 SHA-256 均为 b1ae64b52996166a77e6880a47ab4b8b14b3146fd6ec8d1f791090a1f0d640fd。逐层读取归档并比对 /srv/app 和 /srv/migrations 的 13 个文件，内容与本地源码一致。未在群晖重新加载。
