# WristCards 0.2.1 修复版 — 变更说明

基线：用户提供的 `WristCards-0.2.1-source.zip`
（SHA-256 `a17d6d173bce5dbc3634fc10202916099317881eafcdd84a08f4578898eb2d93`，112 个文件，逐文件校验一致）

修复提交：`a17068f` → `cc47b40`，分支 `fix/0.2.1-review`

## 验证结果（真实执行，非推断）

| 项目 | 命令 / 环境 | 结果 |
|---|---|---|
| Swift 编译 | `swift build --build-tests`，`swift:6.2.3-noble` + `libsqlite3-dev` | 通过，59 个编译单元 |
| Swift 测试 | `swift test`，同上 | **38 项通过，0 失败，1 跳过** |
| Codemagic `apple-checks` | Xcode 26.4，构建 `6b1d29a026b03210c8b44134` | 全部成功（测试 + 模拟器/真机构建 + 架构切片校验 + 归档） |
| Codemagic `apple-unsigned-ipa` | 构建 `6b1d2bb74d6fab3ef9b867be` | 成功，IPA 2,342,463 B |
| IPA 结构 | 解包校验 | 版本 0.2.1 (build 3)；iOS 切片 `arm64`；Watch app `arm64_32 + arm64` 双架构；Watch app 已嵌入 `Payload/WristCards.app/Watch/` |

IPA SHA-256：`f3f71f070b71181b15d21345d4f900b88b3a93416fa40d185ca570087b4ace82`

---

## 后端修复（`backend/app/ledger.py`）

### Blocker

**1. 幽灵 revision 让手表离线事件被判冲突**
`_preflight_conflict` 要求 `(base, current]` 区间内每个 revision 都能被同设备更早的事件解释。但 refresh 只要 `raw.usn` / `raw.mod` 变化就会分配新 revision，而这类 revision 没有对应设备事件，永远无法被解释 → 手表提交的 `base_revision` 事件被判 `card_revision_conflict`，同步卡死。

修复：改为用 `_content_signature` + `state` 判断 revision 是否真的改变了「可复习内容或调度状态」。仅 `raw` 变化的中间 revision 直接跳过。真实内容变更仍正确判冲突。

**2. 大写 UUID 让整批事件回滚**
`models.py` 的 `ReviewEvent.event_id` 用 `(?i)` 接受任意大小写，但 ledger 要求小写规范形式并 `raise ValueError`，异常冲出循环回滚整个 `BEGIN IMMEDIATE` 事务 → 同批合法的几十条事件既不入库也不返回 ack。

修复：规范化大小写；非法 UUID 只把自己标为 `rejected` 并 `continue`，不影响同批其他事件。同时删除 `_validate_event` 里冗余的严格字符串比较。

### Major

**3. 毒丸事件永久堵死队列**
`process` 只捕获 `ValueError`。`core.apply` 抛 `RuntimeError`（例如 `pending_review_recovery`）时，事件永远停在 `processing`，而 `_next_event` 只匹配精确的下一序号 → 该设备后续所有事件、以及所有后续设备全部永久堵死，`detail` / `stats` 无任何信号。

修复：非域异常先向上抛出（保留「停下保留现场」的既有设计，测试 `testHundredReviewsSevenDaysRestartAndLostResponse` 明确要求这个行为），在 `event_attempts` 累计到 3 次后降级为 `conflict/core_apply_failed` 并推进游标。

**4. `recover_interrupted` 让 Bridge 启动失败**
卡片缺失时 `raise RuntimeError` 直接让 `Service.__init__` 抛出 → 整个 bridge 起不来，连 `/health` 都不可用。

修复：降级为 `conflict/incomplete_review_recovery` 并推进游标，服务正常启动。

**5. `schema_migrations` 只写不读**
每次启动无条件执行全部 3 个 migration，`INSERT OR IGNORE` 只记录不控制执行。未来的非幂等 migration（`ALTER TABLE` / 回填）会在某次启动时失败并让 `Ledger.__init__` 抛出。

修复：先查已应用版本，只跑缺失的；同时处理首次启动时表还不存在的情况。

**6. 批内重复 `event_id` 产生两条 ack 但只落一条记录**
调用方校验 `len(acks)` 和 id 集合，多出来的 ack 会让「没落库」看起来像「已落库」。

修复：加 `seen_event_ids`，重复 id 返回 `rejected/duplicate_event_id_in_batch`。

**7. `_clean_reason` 丢弃诊断信息**
`unsupported_note_type:Basic (and reversed card)` 因为含空格和括号不匹配 `_CODE_RE`，被整条替换成通用的 `core_apply_failed`。

修复：保留原值（引号替换为下划线、截断 100 字符），只对完全非字符串的情况回退。

---

## Swift 修复

### Blocker

**8. 17 权重牌组导致整页回滚、同步永久卡死**（`Models.swift`, `Scheduler.swift`）
`Config.validate()` 只允许 0/19/21 权重，而 `Store.apply` 在页事务里调用它 → 17 权重牌组抛 `invalidConfig`，整页回滚，游标不前进，下一次同步请求同一个确定位置，永久卡死。

修复：`validate()` 只拒绝真正不可表示的值（NaN/Inf、retention 越界）。新增 `hasSupportedWeights` 承接 0/19/21 判断，权重数量检查移到 `OfflineScheduler.init`（抛新 case `SchedulerError.unsupportedWeights(Int)`）。结果：存牌组永不失败，不支持的牌组仍能显示，只是不能离线学。

顺带修复 `supportsOfflineStudy` 硬编码 `count == 21` 导致 19 权重（FSRS-5）被误判为不可学。

### Major

**9. 上传失败让下载永不执行**（`SyncEngine.swift`）
`transmit` 一抛异常整个 `synchronize` 就退出 → `StudyModel` 拿不到 `dbReady = true`，学习功能完全不可用；而且一条服务端持续拒绝的事件会永久阻止新卡到达。

修复：上传错误先捕获、继续完成下载和 `readHistory`、最后再抛出。两个目标同时满足：新卡能到，调用方仍能看到失败。

**10. `sync/anki` 45 秒超时**（`BridgeClient.swift`）
`/sync` 会驱动上游 Anki 同步，可能耗时数分钟。45 秒请求超时会把健康的慢同步掐断，手表看起来永久离线。

修复：`send` / `post` 增加 `timeout` 参数，`sync()` 用 170 秒（在 180 秒 resource 上限内）。

**11. 401 一律提示「请重新配对」**（`BridgeClient.swift`）
登录密码错、配对码错也提示重新配对，误导用户。

修复：有 token 时才是 `expired`（凭据失效，需重新配对）；无 token 时返回 `server(401, 服务端 detail)`（密码错误）。

**12. 429 不读 `Retry-After`**（`BridgeClient.swift`）
`docs/SYNC_PROTOCOL.md` 明确要求等待服务端给的窗口，代码完全忽略。

修复：读取 `Retry-After`（上限 10 秒，下限 0.2 秒）后重试。

**13. `transaction()` 吞掉 ROLLBACK 失败**（`Store.swift`）
`try? execute("ROLLBACK")` 失败时连接永久卡在打开的事务里，之后每个 `BEGIN` 都报 "cannot start a transaction within a transaction"，进程余生全部失败。

修复：重试两次，仍失败则抛出带诊断的 `StoreError`。

**14. 坏 JSON 让整库打不开**（`Store.swift`）
`config_version` / `rating` / `reviewed_at` 等列的 backfill 用 `json_extract` 直写 `NOT NULL` 列。路径缺失给 NULL、JSON 损坏直接抛错，两种情况都在迁移期炸掉，数据库永久无法打开。

修复：改为 `COALESCE(CASE WHEN json_valid(...) THEN json_extract(...) END, 默认值)`，cards 和 review_events 两处。

### 性能

**15. `unresolvedCount()` 全表扫描**（`Store.swift`）
经 `review_history` 视图计数会物化整个 UNION，两侧都无法用索引。

修复：改为两个标量子查询直查基表 + 新增两个 partial index。实测 5k + 50k 行：**12.4ms → 0.14ms**，查询计划确认两侧都是 `SCAN ... USING INDEX`。

**16. `deck_stats` 同步计数全表扫描**（`Store.swift`）
同样经 `review_history` join，无法用 deck 索引。

修复：拆成分表子查询，两侧都走 `cards.deck_id` 索引。

**17. 队列额度查询物化整段历史**（`Store.swift`）
`e.reviewed_at >= d.cutoff` 因 cutoff 按牌组不同而无法用索引。

修复：加 `earliest = dayStarts.values.min()` 作为可索引下界。它是所有 cutoff 的下界（超集），不丢任何行。

---

## 新增测试

`Tests/WristCoreTests/RegressionTests.swift`，6 个用例：

1. `testUnsupportedWeightCountIsStorableButNotStudiable` — 17 权重可存不可学；0/19/21 正常
2. `testUnrepresentableConfigIsStillRejected` — NaN/Inf/retention 越界仍被拒
3. `testSm2DeckIsStorable` — SM-2 牌组可存
4. `testStaleInFlightReclaimsAbandonedBatches` — in-flight 批次必须被回收并重发
5. `testConfigVersionBackfillToleratesBrokenJson` — 坏 JSON / 缺字段的旧库能正常打开
6. `testDailyBudgetIsZeroOnAnEmptyDeck` — 额度查询行为不变

---

## 我在过程中犯的两个错误（已修正，记录备查）

**错误 1：给 `release_stale_in_flight` 加 5 分钟年龄阈值**
理由是「避免并发时重复发送」。构建直接推翻：丢回复后首批 40 条被标记 in_flight，重启时 5 分钟窗口拒绝回收 → 永远不再发送，`testHundredReviewsSevenDaysRestartAndLostResponse` 只同步了 60/100。而 `active` 守卫已保证同一引擎内不会并发上传，原代码用 `Int64.max` 是刻意的。已完全回退。

**错误 2：把上传失败改成写进 `BridgeStatus.error` 返回**
这吞掉了本该抛出的错误，丢回复看起来像干净的成功。已改为「先完成下载、最后再抛出」。

这两个错误都是 Codemagic 真机构建抓出来的，纯读代码不会发现。

---

## 仍未修复 / 未验证

**限流桶（未修）**
`backend/app/main.py` 的限流键是 `scope["client"][0]`，`serve.py` 为 `proxy_headers=False` → 反向代理下所有外部客户端共享同一个桶，`/auth/login` + `/devices/claim` + `/devices/pair` 合计 15 次/分钟，一个客户端可以锁死所有人。

修法需要引入可信代理 CIDR 配置，涉及部署文档和 `docker-compose.yml` 环境变量，属于配置契约变更，未擅自改动。

**`readHistory` 每次从 0 全量重下（未修）**
服务端没有增量 history 游标，改起来要动后端契约。

**同天重复复习的间隔（未定论）**
探针实测：review 卡（interval=10d）同一天内再复习，elapsed 被算成 0 天，good 给出 12 天间隔。这是 `swift-fsrs` 库本身在 `t=0` 时的行为，而 Anki 对 same-day review 有专门处理（用 `scheduledDays` 而非重算）。需要 Anki 侧真实数据才能判定是否偏差，**未标记为已确认 bug**。

**FSRS 调度器深度审查（未完成）**
负责这一项的审查子代理连续两轮卡死（第一轮 51 分钟、第二轮 28 分钟），已停止。我改为自己审，确认了 `elapsedDays` 被库正确重算（不是 bug）、间隔随 elapsed 单调增长，但未做与 Anki 官方算法的逐点差分。现有 fixture 只覆盖 3 个状态 × 4 评分 = 12 个点，且全是 FSRS-6。

**文档版本号不一致（已修）**
8 处文档头已改为 0.2.1，DEPLOYMENT 的 0.1.1 镜像标签已改，schema 版本 v3→v5、
批量语义、限流与 Retry-After/401 语义、CONTRACT 必需与可选方法均已对齐实现。

---

## 第二轮审查修复（子代理 5 路并行，2026-12-12）

### 被否定的两条「critical」

子代理报告的这两条与实际构建结果矛盾，已核实为误报：

- **`scripts/apple-build-matrix.sh` 是 CRLF 导致 `set -euo pipefail` 失败**：`.gitattributes` 含 `* text=auto eol=lf`，git 内存储是 LF，Codemagic checkout 得到 LF。子代理只看了工作区的 CRLF。
- **`codemagic.yaml` 的 `find -perm +111` 在 BSD find 上非法**：`apple-unsigned-ipa` 构建实际成功。写法仍不严谨，已改为 `-perm -111`。

### 后端

| 问题 | 修复 |
|---|---|
| 反代后所有外部客户端共享一个限流桶，单个客户端可锁死 `/auth/login` | `Guard` 按 `WC_TRUSTED_PROXIES` 判断对端是否可信，可信才采信 `CF-Connecting-IP`/`X-Real-IP`/XFF 最右项；直接调用方伪造头无效。**默认可信网段含 Docker 网关**（`172.16.0.0/12` 等）——容器内 `scope["client"]` 是 `172.17.0.1` 而非 `127.0.0.1`，只信回环会让修复静默失效 |
| `WC_ANKI_SECRET_FILE` 无条件注入但从不挂载，配了 `WC_ANKI_URL` 就 `FileNotFoundError` 启动崩溃 | 默认空值 + 指名错误信息；`onboard.py` 同步 |
| `.env.example` 缺 `WC_ANKI_SECRET_FILE` / `WC_TRUSTED_PROXIES` | 补齐 |

新增 `backend/tests/test_ratelimit.py` 5 项回归测试。

### Swift UI（watchOS / iOS）

| 问题 | 修复 |
|---|---|
| `CancellationError` 落入 catch，把正常取消当成失败写进 `lastError` 并持久化 | 独立 `catch is CancellationError` 分支，只 `refresh()` |
| `install()` 内部清掉的 `watchSettingsChanged` 被外层写回旧值，手表永久单向覆盖 iPhone 设置 | 只在合并确实未完成时保留标志 |
| 同步失败路径不清 `restoring`，`dbReady` 永久卡死 | 失败路径清除 |
| 启动无条件恢复陈旧 `lastError`，从未成功同步的设备每次手动同步都误报失败并震动 | 仅在已有 `lastSync` 时恢复 |
| `begin()` 缺 `!reviewing`，三个 `onChange` 在同步抖动时重入，已答数归零 | 加入 `!reviewing` 前置 |
| `send(summary)` 同时走 `transferUserInfo` 与 `updateApplicationContext`，同一回报投递两次；`deferred` 单槽会覆盖带配对码的 setup | setup 走 `transferUserInfo` 队列，summary 只走 `updateApplicationContext` |

### 构建配置

- `ios_signing` 补上 `org.wristcards.WristCards.watchkitapp`，签名工作流不再因缺 profile 失败。
- `find -perm +111` → `-perm -111`。

### 验证

- 后端 `pytest`：**49 项通过**（44 + 5 新增限流测试）。
- Swift 核心（Linux Docker `swift:6.2.3-noble`）：**38 项通过 / 0 失败 / 1 跳过**。
- Codemagic `apple-checks` 构建 `6b1d2f9cd6b76e00861acafb`：全部步骤 success，macOS 上 38 项 Swift 测试通过，6 个 `BUILD SUCCEEDED`（含 watchOS/iOS 编译，覆盖 `apps/` 改动）。
- Codemagic `apple-unsigned-ipa` 构建 `6b1d3131489584baca50b0aa`：成功。
- IPA：2,345,884 B，SHA-256 `a91272dbabb365eb55c0cd4cc67ed153d8c3051050cfb2ebffcd7075612b18ea`，版本 0.2.1 (build 3)，iOS `arm64`，watch `arm64_32 + arm64`，watch app 已嵌入。

### 仍未做

- 未在 Apple 真机安装验证（需开发者证书签名）。
- 未做与 Anki 官方 FSRS 的逐点差分；fixture 只有 12 个 FSRS-6 采样点，FSRS-5（19 权重）无差分基线。
- `readHistory` 每次从 0 全量重下，属协议设计，改需动后端契约。
- 同天重复复习给 12 天间隔是否为缺陷仍未定论（需 Anki 真实数据）。
