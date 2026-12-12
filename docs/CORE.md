# 官方核心实验 B 与 C

使用 `anki==26.11` 的 Python/Rust 绑定。`app.core.AnkiCore` 仅打开独立目录，使用 Collection、decks、find_cards、get_scheduling_states、build_answer、answer_card、update_card 及 sync_collection。直接 SQL 用于读取、核对与完整性检查，不写 Anki 表。时间实验和完整服务实验使用临时合成账号。

| 实验 | 证据 |
| --- | --- |
| 创建基础与双向卡、牌组、队列、渲染、MP3 | `test_core.py`、`test_replay_clock.py`、`test_roundtrip.py` |
| 4 种评分及延迟 0、1 小时、1 天、7 天 | `test_replay_clock.py` 逐笔检查原始 revlog、实际到期和次数，见 [ADR 001](adr/001-replay.md) |
| 同日学习 due 恢复 | `test_core.py` 在 answer_card 持久化后执行 os._exit(73)，重启读取标记、修复到期并检查唯一 revlog |
| 原生双向 | `test_roundtrip.py` 启动仅绑定回环的官方服务器，两个独立客户端同步集合和真实 MP3，反向修改内容后核对增量 |
| Swift 事件与实际服务器 | `scripts/test-wire.sh` 生成 4 张卡、5 个 Swift 事件。`tests/verify_wire.py` 在上游成功后、确认前注入异常，重开服务并由第二副本逐笔读取 |
| 安全停机 | 常规同步连续两次遇 FULL_UPLOAD 都拒绝。全量上传仅在测试辅助方法中显式选择、仅回环空账号。正式接入工具只能显式下载至全新目录 |

`scripts/probe_core.py` 用种子副本的四份拷贝生成每个评分分支。固定回归输入和结果在 `fixtures/anki-26.11-fsrs6.json`。重新生成会使用新的合成 ID、主机时间和原生扰动，需审核差异，不能用生成新基线替代失败调查。
