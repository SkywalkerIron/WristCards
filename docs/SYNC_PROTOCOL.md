> 当前源码为 0.2.1。请先看[本版变更与验证边界](UPDATE-0.2.md)。以下保留 0.1.1 的设计和历史记录。

# WristCards Sync Protocol v1

This document describes the backend ledger contract. The wire shapes are defined in [CONTRACT.md](CONTRACT.md). The first implementation uses one serialized process and SQLite transactions; it does not merge an event by copying the client's proposed scheduler state into Anki.

## Revision feed

`Ledger.refresh(records)` accepts a complete authoritative `AnkiCore.records()` snapshot containing cards, decks, and media. Do not pass a paginated API response, selected deck, or other partial list: absence means deletion only in this complete-snapshot method. An empty snapshot is rejected when live rows exist. A caller that has explicitly established that the source collection is empty may call `refresh([], allow_empty=True)`; this emits tombstones for all existing rows in one transaction.

Each changed object creates one globally increasing revision and an immutable version row. Repeating an identical snapshot creates no revisions. Cards carry `base_revision`, equal to the revision that encloses that card. Object changes are ordered deterministically by kind (deck, media, card), then ID. Card equality excludes the ledger-owned `base_revision` field.

### Bootstrap

The first request uses `bootstrap=true`, `after=0`, and no `until`. The ledger captures the current maximum revision as `until`. Continue requesting bootstrap pages with the returned `cursor` and the same `until` until `more=false`. Each page reads the latest version of each object at or before that fixed boundary, ordered by revision. It includes the latest tombstone for deleted objects, so a client can rebuild local state without guessing from an empty list. A bootstrap can restart at `after=0` even when an incremental cursor has expired.

Versions remain available for the lifetime of the database, which keeps a bootstrap boundary stable while pages are being read. Watch commits a page and its cursor together, without truncating local tables. A partially downloaded deck can be visible. The last successful sync time advances only after the card feed completes. The next request can consume remaining revisions after a partial first bootstrap. An explicit deck selection change requests a fresh bootstrap.

### Incremental changes

The Watch checks page boundaries before filtering by deck. A snapshot may skip superseded revisions. An incremental page must cover every revision from the previous cursor plus one through the returned cursor. Both reject a cursor that advances past the last item. Moving a card outside selected decks produces a local tombstone, ordered with the other changes in that transaction. A pending review still defers this tombstone.

`sync/changes` reads immutable log rows with `revision > after AND revision <= until`. Pin the returned `until` across every page. The last page advances the cursor to `until`; subsequent polling starts after that cursor. A revision row is either a live value or an explicit tombstone with `deleted=true` and `data=null`.

`prune_changes(before_revision)` is an administrative helper that removes incremental log rows below the requested boundary and advances `change_floor`. A change request with `after < change_floor` is rejected as `cursor_expired`; the client must bootstrap again from revision zero. Bootstrap reads the retained object-version history and tombstones, not the pruned change log. Automatic pruning is not enabled.

## Review event ingestion

`submit(device_id, events)` validates v1 snake_case event fields and commits accepted or rejected outcomes before returning. Repeating the same event ID with the same device and payload returns the stored status. Reusing an event ID with a different payload returns `rejected/event_id_payload_mismatch`, records an audit attempt, and never changes the original event. A previously used client sequence cannot be reassigned to another event.

An event with a sequence gap remains `accepted` and durable, but processing waits for the missing sequence. Each device begins at sequence 1. Rejected or conflicted events at the next sequence are terminal and allow later events to proceed. Unknown IDs passed to `acks()` are omitted; the ledger does not invent acknowledgements.

Statuses exposed to clients are:

| Status | Meaning |
| --- | --- |
| `accepted` | Event payload and status are durable; core application is pending. Internal `processing` also reads as `accepted`. |
| `applied` | The local Anki replica contains the review and the core's event marker confirmed it. |
| `synced_upstream` | A successful native Anki sync was followed by a matching latest per-card event marker. |
| `conflict` | The event is retained, but the card/configuration/history cannot be safely reconciled or an expected marker is missing. |
| `rejected` | The request was invalid or the core rejected its fields. |

## Conflict checks

Before applying an event, the ledger verifies that its `base_revision` belongs to the specified card, the card still exists, the configuration version and user-visible card content match the base, and the current scheduler state equals `base_scheduler_state`. Any intervening card version must be explained by an earlier applied event from the same device with a lower client sequence. Another device's review, a content edit, a deck/config change, or a deletion becomes a conflict. No last-write-wins overwrite is performed.

The Anki core remains authoritative for scheduling. `resulting_scheduler_state` is recorded as the client's claim for validation/diagnostics; the ledger never copies it into the card record. If core replay is unsupported or cannot prove safety, the durable event remains in `conflict` with a reason code. Review history preservation and card-state reconciliation are separate outcomes.

## Crash recovery and idempotency

The ledger stores `processing` before invoking the core. The core must write an exact event-ID marker in the same native transaction as the review. The worker checks that marker before preflight or apply, applies one event at a time, refreshes the changed card, then commits `applied`. An unexpected process failure leaves the event in `processing`; on restart, a present marker completes the ledger transition without applying a second review, while an absent marker goes through preflight and may be retried.

The implementation prefers `AnkiCore.record("card", card_id)` after each event to update one card, then falls back to `AnkiCore.card_record(card_id)` if that is unavailable, and only then uses a full `records()` refresh. The complete snapshot is also refreshed when processing begins and after native sync.

Reason codes with the `rejected:` prefix become `rejected`. Core `unsupported:` and `conflict:` reasons become durable conflicts. Other core `ValueError` reasons fail closed as conflicts. Unexpected exceptions leave the row recoverable as `processing` and are not acknowledged as applied.

## Native sync confirmation

After successful native sync, `mark_synced(core)` refreshes the replica and checks each card's latest applied marker and final state. It also checks each individual revlog row against its card, timestamp and rating. Missing evidence is recorded as `upstream_marker_missing`. Normal sync success with these checks is the strongest receipt available to the service. Testing a separate client provides additional independent evidence.

## Operational limits

- Calls must be serialized in one process; this implementation is not a multi-worker queue.
- The bridge must not call native sync against production without the separate verified-replica and write-enable gates.
- A full Anki sync requirement or unsafe replay must remain an explicit error; it must not trigger an automatic full upload/download.
- Media bytes are served by the core's verified media path. The ledger stores only the manifest records and revisions.
- `detail(device_id)` returns up to 100 recent conflict/rejection acknowledgements for diagnostics; callers must not expose event payloads or credentials in logs.
- Tests use synthetic collections, a disposable loopback Anki server and test doubles for injected failures. Passing Windows/Linux tests does not establish watchOS or production behavior.

## 设备行为与故障决策

以 [OpenAPI](openapi.json) 为准。HTTPS 根路径追加 /api/v1。客户端发送 X-WristCards-Version 1，不兼容版本返回 400。除登录、短码领取和健康探针外均使用设备 Bearer。登录与配对等有副作用的请求不自动重试。读请求和携原 UUID 的评分批次对超时、连接中断、无法连接及 502/503/504 最多额外重试两次，等待 0.6 和 1.2 秒。429 读取服务端 Retry-After 后重试（上限 10 秒）；401 一律停止并提示「授权无效或已过期，请重新配对」，因此登录密码错误也会得到重新配对提示。409 游标异常只触发只读快照重取，原生 full_sync_required 必须停下。两种重取不可混用。

| 场景 | 处理 |
| --- | --- |
| 多端复习同卡 | 对照卡片版本和中间修订所属的设备序列，独立更新返回 card_revision_conflict。已包含在新基线的旧事件不再阻止复习 |
| 其他端编辑、移动、删除 | 内容、牌组或配置变化时记录原因。删除返回 card_deleted。未确认本地评分存在时将服务器新值或 tombstone 写入 deferred_changes |
| 配置或调度引擎变化 | config_changed、unsupported_scheduler_version 或 unsupported，保留负载和设备序号，不擅自切换调度器 |
| 同设备连续复习 | 必须能解释每一笔中间修订。仅同设备连贯结果允许按核心保存精度比较。缺号先等待，乱序按序号执行 |
| 请求或响应丢失 | 重新释放在途标记并以原始事件重投，校验全部确认 ID 和数量。重复确认不使状态倒退 |
| 写入核心后退出 | 先恢复 processing，再允许原生同步。验证精确历史和自定义标记，必要时补齐日内 due。状态不符且恢复无法完成时中止同步 |
| 原生同步完成但确认丢失 | 重开后保留 applied，下一次正常同步后重查 revlog、末次标记、状态，再返回确认 |
| 撤销 | 可连续撤销尾部尚未尝试发送的操作，恢复卡片并回退序号。若已无本地未确认历史，同时释放暂存的远端改动 |
| 时钟回拨、超前或历史跨日 | 同卡逆序、毫秒主键冲突、超前逾 60 秒或跨学习日均停止回放。历史在账本和设备上保留 |
| 需全量同步 | 常规服务返回 409 并停止。原始记录仍可查，服务不选择覆盖方向 |
| 媒体损坏或下载中断 | 不提交损坏文件，下一次校验失败时按原哈希重新下载。卡片同步成功不代表音频已下载完成 |

Watch 仅在 synced_upstream 后释放正常待确认状态。conflict 与 rejected 进入本机诊断列表，服务端 GET /reviews/conflicts 返回当前设备最新 100 个问题。处理冲突前应停机备份账本、集合与媒体，核对原事件和远端真实历史。当前版本未开放自动改写冲突、跳过缺失序号或删除历史的接口。
