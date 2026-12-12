> 当前源码为 0.2.1。请先看[本版变更与验证边界](UPDATE-0.2.md)。以下保留 0.1.1 的设计和历史记录。

# WristCore package and store API

This file records the integration surface for the iOS/Watch clients and the
sync client. All API identifiers below are Swift names; the public model
properties and JSON keys use the v1 snake_case contract. Timestamps and
cursors are signed 64-bit integers. Times are Unix epoch milliseconds.

## Models

- `Deck(id:name:config:)`, `Config(version:fsrs:weights:retention:max_interval:learn:relearn:new_limit:review_limit:rollover:)`
- `Card(id:note_id:deck_id:front:back:audio:state:config_version:raw:unsupported:)` uses the enclosing change revision.
- `CardState(queue:type:step:due:last:interval:reps:lapses:difficulty:stability:)`
- `Media(id:size:name:)`
- `Change(revision:kind:id:deleted:data:)`, where `data` is `ChangeData.card`, `.deck`, or `.media`; tombstones have nil data.
- `ReviewEvent(event_id:device_id:client_sequence:card_id:rating:reviewed_at:duration_ms:base_revision:base_scheduler_state:scheduler_version:config_version:resulting_scheduler_state:)`
- `Ack(event_id:status:reason:)`, with `AckStatus` cases `accepted`, `applied`, `synced_upstream`, `conflict`, and `rejected`.
- `SyncPage(items:cursor:until:more:)`.

## Scheduling

```swift
let scheduler = try OfflineScheduler(config: deck.config, timeZone: timeZone)
let options = try scheduler.preview(card: card, reviewed_at: now_ms)
let outcome = try scheduler.schedule(card: card, rating: .good, reviewed_at: now_ms)
// outcome.state is the state to commit; outcome.event fields are returned by Store.
```

Preview uses the same deterministic input and scheduler implementation as
`schedule`; it does not persist changes. Review ratings are `again=1`,
`hard=2`, `good=3`, and `easy=4`. A scheduler error is fail-closed: callers
must not display a fabricated interval or commit a partial result.

## SQLiteReviewStore

```swift
let store = try SQLiteReviewStore(url: databaseURL, device_id: watchDeviceID,
                                  time_zone_id: "Asia/Shanghai")
let decks = try store.decks()
let pageCursor = try store.cursor()
try store.apply(page: page) // records, tombstones, and cursor commit together
let review = try store.record(card_id: cardID, rating: .good,
                              reviewed_at: now_ms, duration_ms: 1_900)
let queue = try store.queue(deck_ids: selectedDeckIDs, now: now_ms, limit: 100)
```

`record` selects the card's current deck configuration and time zone, computes
the next state, and atomically writes the card, review event, and outbox row.
The per-device `client_sequence` is allocated in that same transaction.
`queue` only returns cards in the supplied deck IDs, excludes suspended cards,
and applies the selected decks' daily limits and learning/review due ordering.

`pending_events(limit:)` returns unsynced events which are not currently in
flight. The transport should call `mark_sent(event_ids:)` immediately before
starting the HTTP request. `acknowledge(_:)` persists each explicit server ack
and releases its in-flight marker. Accepted/applied events remain retryable
until `synced_upstream`; conflict and rejected records remain inspectable and
are never deleted automatically. `release_stale_in_flight(before:)` recovers
after process termination or lost responses. `undo_last_review(card_id:)`
only succeeds for the newest event that has never been marked sent; it restores
the old state and reuses the final client sequence in one transaction.

Other store reads: `card(id:)`, `cards(deck_id:)`, `conflicts()`,
`media_manifest()`, `set_media_local_path(id:local_path:verified:)`,
`deck_stats(now:timeZone:)`, and `daily_stats(since:now:timeZone:)`.
All read and write APIs are synchronous and serialized by the store lock; no
network work is performed by the store.

Incoming card updates are deferred while an unsynced local event exists for
that card. They remain durable as deferred changes; applying a page never
overwrites an unresolved local result. Applying a later `synced_upstream` ack
releases and applies the deferred update transactionally. A `conflict` or
`rejected` ack leaves both local state and the deferred change available for
inspection/resolution.
