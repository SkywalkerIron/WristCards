# 手表调度与实验 D

`Sources/WristCore/Scheduler.swift` 通过 FSRSAdapter 调用 [Swift-FSRS v6.0.0](https://github.com/open-spaced-repetition/swift-fsrs/tree/v6.0.0)，保留上游代码。Swift Package 精确指定版本，WatchProbe 指定提交。Linux 编译与测试已运行。上游清单未声明 watchOS 支持，Apple SDK 构建待验。

## 调度路径

1. Bridge 读取牌组 FSRS 开关、权重、目标保持率、最大间隔、学习及重学分钟序列、日限和 rollover，配置摘要进入每笔事件。同步链只接收 FSRS-6。SM-2、暂停、埋藏、过滤牌组和自定义调度标记为跳过，绝不修改源牌组设置。Swift 依赖能识别部分旧权重，但队列不启用 FSRS-5。
2. 根据时区和牌组日界把实际复习日与上次复习日投影到 UTC 正午，FSRS 按日差计算记忆参数。日内短步按真实秒数排期，跨日步进使用 queue 3 和新学习日开始时刻。日间隔按日历加天数，Bridge 跨日不补写。主机与 Watch 时区应一致。
3. 按 [Anki 学习步骤](https://github.com/ankitects/anki/blob/26.11/rslib/src/scheduler/states/steps.rs) 在首步 Hard 用秒平均，1 与 10 分钟得到 330 秒。按 [学习毕业规则](https://github.com/ankitects/anki/blob/26.11/rslib/src/scheduler/states/learning.rs) 学习卡 Easy 至少为两天，仍受 max_interval 限制。当前只实现此最小值，未完整复刻所有 Good 与 Easy 联动约束。
4. 记忆状态按 Anki 保存精度将难度、稳定性分别舍入至三、四位小数并转换为 Float。复习预览和评分均计算真实结果，评分时重读卡片、按实际时间计算，跨日或时间改变可能与预览不同。
5. 先到期学习卡、再复习卡、再新卡。各类按到期和 ID 排序，按牌组计算本机当日新卡和复习额度。学习步不重复占复习额度。不合并父牌组配额和其他设备当日消耗，不承诺完全还原桌面队列顺序。

## 扰动与差分

Swift-FSRS 对长期间隔启用扰动。新卡 Easy 使用独立计算的稳定性、retention 和 decay 还原基础间隔，按 [Anki 分段区间](https://github.com/ankitects/anki/blob/26.11/rslib/src/scheduler/states/fuzz.rs) 核对原生抽样。仅当原生样本在允许范围内才复用。例行测试对稳定性 8.2956 和 0.9 保持率逐个尝试 1 至 14 天，只有 6 至 10 天有效。短步采用未扰动时长。Bridge 只接受原生基准至小于额外 25% 且至多额外 300 秒的短步窗口，最后按事件原始时间校正至秒。

`DifferentialTests` 对固定时间、历史和配置的新卡、学习第一步、同日提前复习卡逐一对照四个评分。逐项检查队列、类型、步骤、次数、遗忘、最后复习时间、间隔和到期，难度误差最多 0.00051、稳定性 0.000051。`native_observed_due` 记录官方实际带扰动的 due，日内 `resulting_state.due` 用官方建议秒数归一化，长期比较固定样本实际日期。其余历史和任意随机种子的全面一致性尚未建立。日间隔不一致会保留冲突，不能把本地期限强写进 Anki。

## 明确边界

仅支持正整数分钟步进。兄弟卡自动隐藏、难记卡自动处置、按周负载均衡、完整提前复习和动态步进、自定义脚本、特殊牌组及夏令时转换尚未完整支持。上游已有埋藏或暂停不会进入本机队列。详见 [已知限制](KNOWN_LIMITATIONS.md)。
