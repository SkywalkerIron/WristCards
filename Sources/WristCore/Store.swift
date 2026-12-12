import CSQLite
import Foundation

public enum StoreError: Error, Equatable, Sendable {
    case sqlite(code: Int32, message: String)
    case missingCard(String)
    case cardChanged
    case missingDeck(String)
    case invalidArgument(String)
    case invalidCursor
    case invalidChange(String)
    case eventUnavailable(String)
    case localReviewPending(String)
    case undoNotAllowed
    case corruptData(String)
}

/// Durable, synchronous SQLite storage for an offline review client.
/// Every public operation is serialized. No method performs network I/O.
public final class SQLiteReviewStore: @unchecked Sendable {
    public let device_id: String
    public let time_zone: TimeZone

    private var database: OpaquePointer?
    private let lock = NSRecursiveLock()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    public init(url: URL, device_id: String, time_zone_id: String? = nil) throws {
        guard !device_id.isEmpty else { throw StoreError.invalidArgument("device_id must not be empty") }
        self.device_id = device_id
        if let time_zone_id {
            guard let zone = TimeZone(identifier: time_zone_id) else {
                throw StoreError.invalidArgument("unknown time zone: \(time_zone_id)")
            }
            self.time_zone = zone
        } else {
            self.time_zone = .current
        }

        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            throw StoreError.invalidArgument("cannot create database directory: \(error.localizedDescription)")
        }
        var handle: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        guard result == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 failed"
            if let handle { sqlite3_close(handle) }
            throw StoreError.sqlite(code: result, message: message)
        }
        self.database = handle
        do {
            sqlite3_busy_timeout(handle, 5_000)
            try execute("PRAGMA foreign_keys=ON")
            try execute("PRAGMA journal_mode=WAL")
            try execute("PRAGMA synchronous=FULL")
            try transaction { try migrate() }
        } catch {
            sqlite3_close(handle)
            self.database = nil
            throw error
        }
    }

    deinit {
        if let database { sqlite3_close(database) }
    }

    public func close() throws {
        try synchronized {
            guard let handle = database else { return }
            let result = sqlite3_close(handle)
            guard result == SQLITE_OK else { throw sqliteError(result) }
            database = nil
        }
    }

    public func decks() throws -> [Deck] {
        try synchronized {
            try query("SELECT deck_json FROM decks WHERE deleted=0 ORDER BY name COLLATE NOCASE, id") { statement in
                try self.decode(Deck.self, from: self.requiredText(statement, 0))
            }
        }
    }

    public func card(id: String) throws -> Card? {
        try synchronized {
            try queryOne("SELECT card_json FROM cards WHERE id=? AND deleted=0", bind: { try self.bind(id, at: 1, to: $0) }) { statement in
                try self.decode(Card.self, from: self.requiredText(statement, 0))
            }
        }
    }

    public func cards(deck_id: String) throws -> [Card] {
        try synchronized {
            try query("SELECT card_json FROM cards WHERE deck_id=? AND deleted=0 ORDER BY id", bind: { try self.bind(deck_id, at: 1, to: $0) }) { statement in
                try self.decode(Card.self, from: self.requiredText(statement, 0))
            }
        }
    }

    public func cursor() throws -> Int64 {
        try synchronized { try metaInt64("cursor", default: 0) }
    }

    /// Applies a complete page and advances the durable cursor in one transaction.
    /// A card/deck change that would overwrite an unresolved local review is
    /// retained in `deferred_changes` until that event is synced upstream.
    public func apply(page: SyncPage, restarting: Bool = false) throws {
        try synchronized {
            try transaction {
                let oldCursor = try metaInt64("cursor", default: 0)
                guard (restarting || page.cursor >= oldCursor), page.cursor <= page.until else { throw StoreError.invalidCursor }
                for change in page.items {
                    guard change.revision <= page.cursor else { throw StoreError.invalidChange("item revision is ahead of page cursor") }
                    try apply(change, deferIfPending: true)
                }
                try setMeta("cursor", value: String(page.cursor))
            }
        }
    }

    public func queue(deck_ids: [String], now: Int64, limit: Int = 100,
                      extra: ExtraStudy? = nil) throws -> ReviewQueue {
        guard now >= 0, limit >= 0 else { throw StoreError.invalidArgument("now and limit must be non-negative") }
        return try synchronized {
            guard !deck_ids.isEmpty, limit > 0 else { return ReviewQueue(cards: [], new_remaining: 0, review_remaining: 0, learning_due: 0) }
            let requested = Set(deck_ids)
            let decks = try self.decks()
            let selectedDecks = decks.filter {
                requested.contains($0.id) && $0.config.supportsOfflineStudy
            }
            if selectedDecks.isEmpty { return ReviewQueue(cards: [], new_remaining: 0, review_remaining: 0, learning_due: 0) }
            // Bound both the number of bound parameters and the SQLite expression depth.
            let batchSize = 128
            if selectedDecks.count <= batchSize {
                return try batchQueue(selectedDecks, now: now, limit: limit, extra: extra)
            }
            var result = ReviewQueue(cards: [], new_remaining: 0, review_remaining: 0, learning_due: 0)
            for start in stride(from: 0, to: selectedDecks.count, by: batchSize) {
                let batch = Array(selectedDecks[start...].prefix(batchSize))
                let part = try batchQueue(batch, now: now, limit: limit, extra: extra)
                result.cards += part.cards
                result.new_remaining += part.new_remaining
                result.review_remaining += part.review_remaining
                result.learning_due += part.learning_due
            }
            result.cards = Array(result.cards.sorted(by: queueOrder).prefix(limit))
            return result
        }
    }

    private func batchQueue(_ selectedDecks: [Deck], now: Int64, limit: Int, extra: ExtraStudy?) throws -> ReviewQueue {
        let dayStarts = Dictionary(uniqueKeysWithValues: selectedDecks.compactMap { deck in
            self.dayStart(now, rollover: deck.config.rollover, timeZone: self.time_zone).map { (deck.id, $0) }
        })
        // Extra study bypasses only the daily cap, never the due date or FSRS checks.
        if let extra {
            let queue = extra == .newCards ? 0 : 2
            let cutoffs = extra == .newCards ? nil : dayStarts
            let cards = try self.cards(queue: queue, decks: selectedDecks, cutoffs: cutoffs, limit: limit)
            let count = try dueCounts(queue: queue, decks: selectedDecks, cutoffs: cutoffs).values.reduce(0, +)
            return ReviewQueue(cards: cards, new_remaining: queue == 0 ? count : 0,
                               review_remaining: queue == 2 ? count : 0, learning_due: 0)
        }
        // Keep JSON history off the queue hot path. Each deck has its own cutoff.
        let requestedRows = Array(repeating: "(?,?)", count: selectedDecks.count).joined(separator: ",")
        // `e.reviewed_at >= d.cutoff` cannot use an index because cutoff differs
        // per deck, which forced a scan of the whole history view. This extra
        // lower bound is the minimum of all cutoffs, so it is a superset of
        // every per-deck cutoff: it never drops a row, and it is sargable.
        guard let earliest = dayStarts.values.min() else {
            return ReviewQueue(cards: [], new_remaining: 0, review_remaining: 0, learning_due: 0)
        }
        let counts = try self.query("""
            WITH selected(deck_id,cutoff) AS (VALUES \(requestedRows))
            SELECT c.deck_id, SUM(e.base_type=0), SUM(e.base_type=2)
            FROM selected d JOIN review_history e ON e.reviewed_at>=d.cutoff AND e.reviewed_at<=?
            JOIN cards c ON c.id=e.card_id AND c.deck_id=d.deck_id
            WHERE e.reviewed_at>=? AND e.base_type IN (0,2)
              AND (e.status IS NULL OR e.status NOT IN ('conflict','rejected')) GROUP BY c.deck_id
            """, bind: { statement in
            for (offset, deck) in selectedDecks.enumerated() {
                guard let start = dayStarts[deck.id] else { throw SchedulerError.invalidTimestamp }
                try self.bind(deck.id, at: Int32(2*offset + 1), to: statement)
                try self.bind(start, at: Int32(2*offset + 2), to: statement)
            }
            try self.bind(now, at: Int32(2*selectedDecks.count + 1), to: statement)
            try self.bind(earliest, at: Int32(2*selectedDecks.count + 2), to: statement)
        }) { statement in
            (try self.requiredText(statement, 0),
             (Int(sqlite3_column_int(statement, 1)), Int(sqlite3_column_int(statement, 2))))
        }
        let used = Dictionary(uniqueKeysWithValues: counts)
        var newBudget: [String: Int] = [:]
        var reviewBudget: [String: Int] = [:]
        for deck in selectedDecks {
            let (newCount, reviewCount) = used[deck.id] ?? (0,0)
            newBudget[deck.id] = max(0, deck.config.new_limit - newCount)
            reviewBudget[deck.id] = max(0, deck.config.review_limit - reviewCount)
        }
        let idPlaceholders = Array(repeating: "?", count: selectedDecks.count).joined(separator: ",")
        let dueLearningShort = try self.query(
            "SELECT card_json FROM eligible_cards WHERE deleted=0 AND (unsupported IS NULL OR unsupported='') AND queue=1 AND due<=? AND deck_id IN (\(idPlaceholders)) ORDER BY due,id LIMIT ?",
            bind: { statement in
                try self.bind(now, at: 1, to: statement)
                for (offset, deck) in selectedDecks.enumerated() { try self.bind(deck.id, at: Int32(offset + 2), to: statement) }
                try self.bind(Int64(limit), at: Int32(selectedDecks.count + 2), to: statement)
            }
        ) { try self.decode(Card.self, from: self.requiredText($0, 0)) }
        let dueLearningDay = try self.cards(queue: 3, decks: selectedDecks, cutoffs: dayStarts, limit: limit)
        let dueLearning = dueLearningShort + dueLearningDay
        let dueReview = try self.budgetedCards(queue: 2, decks: selectedDecks, budgets: reviewBudget, cutoffs: dayStarts, limit: limit)
        let dueNew = try self.budgetedCards(queue: 0, decks: selectedDecks, budgets: newBudget, cutoffs: nil, limit: limit)
        let dueLearningCount = try self.countDueLearning(decks: selectedDecks, cutoffs: dayStarts, now: now)
        let dueReviewByDeck = try self.dueCounts(queue: 2, decks: selectedDecks, cutoffs: dayStarts)
        let dueNewByDeck = try self.dueCounts(queue: 0, decks: selectedDecks, cutoffs: nil)
        let reviewRemaining = selectedDecks.reduce(0) { $0 + min(reviewBudget[$1.id, default: 0], dueReviewByDeck[$1.id, default: 0]) }
        let newRemaining = selectedDecks.reduce(0) { $0 + min(newBudget[$1.id, default: 0], dueNewByDeck[$1.id, default: 0]) }
        let eligible = (dueLearning + dueReview + dueNew).sorted(by: queueOrder)
        return ReviewQueue(
            cards: Array(eligible.prefix(limit)),
            new_remaining: newRemaining,
            review_remaining: reviewRemaining,
            learning_due: dueLearningCount
        )
    }

    /// Minute steps are still pending even when no card is due right now.
    public func nextLearningTime(deckIDs: [String]) throws -> Int64? {
        try synchronized {
            guard !deckIDs.isEmpty else { return nil }
            let ids = try encode(deckIDs)
            return try queryOne("""
                SELECT due FROM eligible_cards WHERE deleted=0 AND queue=1
                    AND (unsupported IS NULL OR unsupported='')
                    AND deck_id IN (SELECT value FROM json_each(?))
                ORDER BY due,id LIMIT 1
                """, bind: { try self.bind(ids, at: 1, to: $0) }) { sqlite3_column_int64($0, 0) }
        }
    }

    /// Never infer a safe reinstall from the currently visible decks.
    public func unresolvedCount() throws -> Int {
        try synchronized {
            // Counting through `review_history` materialises the whole UNION and
            // cannot use a partial index on either side. Two scalar subqueries
            // against the base tables are served entirely from partial indexes,
            // which keeps this cheap enough to call on every UI refresh.
            try queryOne("""
                SELECT (SELECT COUNT(*) FROM review_events WHERE status IS NULL OR status!='synced_upstream')
                     + (SELECT COUNT(*) FROM archive WHERE status IS NULL OR status!='synced_upstream')
                """) { Int(sqlite3_column_int64($0, 0)) } ?? 0
        }
    }

    /// Computes the result and commits card state, review history and outbox
    /// row atomically. The device sequence is allocated in the same transaction.
    public func record(card_id: String, rating: Rating, reviewed_at: Int64, duration_ms: Int64,
                       expectedCard: Card? = nil) throws -> RecordedReview {
        guard (0...253_402_300_799_999).contains(reviewed_at), (0...86_400_000).contains(duration_ms) else { throw StoreError.invalidArgument("review time or duration outside wire limits") }
        return try synchronized {
            try transaction {
                guard let cardRow = try queryOne("SELECT card_json, revision, deleted FROM cards WHERE id=?", bind: { try self.bind(card_id, at: 1, to: $0) }, map: { (try self.requiredText($0, 0), sqlite3_column_int64($0, 1), sqlite3_column_int($0, 2)) }), cardRow.2 == 0 else {
                    throw StoreError.missingCard(card_id)
                }
                guard try queryOne("SELECT 1 FROM eligible_cards WHERE id=? AND deleted=0",
                                   bind: { try self.bind(card_id, at: 1, to: $0) },
                                   map: { _ in true }) == true else { throw StoreError.cardChanged }
                let oldCard = try decode(Card.self, from: cardRow.0)
                if let expectedCard, expectedCard != oldCard { throw StoreError.cardChanged }
                guard let deckRow = try queryOne("SELECT deck_json FROM decks WHERE id=? AND deleted=0", bind: { try self.bind(oldCard.deck_id, at: 1, to: $0) }, map: { try self.decode(Deck.self, from: self.requiredText($0, 0)) }) else {
                    throw StoreError.missingDeck(oldCard.deck_id)
                }
                guard deckRow.config.supportsOfflineStudy, oldCard.config_version == deckRow.config.version else {
                    throw StoreError.localReviewPending("card configuration changed; download the current card before reviewing")
                }
                let scheduler = try OfflineScheduler(config: deckRow.config, timeZone: time_zone)
                let outcome = try scheduler.schedule(card: oldCard, rating: rating, reviewed_at: reviewed_at)
                var updated = oldCard
                updated.state = outcome.state

                let sequence = try nextSequence()
                let event = ReviewEvent(
                    event_id: UUID().uuidString.lowercased(),
                    device_id: device_id,
                    client_sequence: sequence,
                    card_id: oldCard.id,
                    rating: rating.rawValue,
                    reviewed_at: reviewed_at,
                    duration_ms: duration_ms,
                    base_revision: cardRow.1,
                    base_scheduler_state: oldCard.state,
                    scheduler_version: outcome.scheduler_version,
                    config_version: oldCard.config_version,
                    resulting_scheduler_state: outcome.state
                )
                try updateCard(updated, revision: cardRow.1, deleted: false)
                try insert(event: event, previousState: oldCard.state)
                return RecordedReview(card: updated, event: event, outcome: outcome)
            }
        }
    }

    /// An event may already have been received even if its acknowledgement was lost.
    public func undoCandidate() throws -> ReviewEvent? {
        try synchronized {
            try queryOne("""
                SELECT event_json FROM review_events
                WHERE rowid=(SELECT MAX(rowid) FROM review_events)
                AND sent_at IS NULL AND status IS NULL
                """) { try self.decode(ReviewEvent.self, from: self.requiredText($0, 0)) }
        }
    }

    public func undo_last_review(card_id: String? = nil, event_id: String? = nil) throws -> Card {
        try synchronized {
            try transaction {
                guard let row = try queryOne(
                    "SELECT rowid, event_json, previous_state_json, sent_at, status FROM review_events ORDER BY rowid DESC LIMIT 1",
                    map: { statement in
                        (sqlite3_column_int64(statement, 0), try decode(ReviewEvent.self, from: requiredText(statement, 1)), try decode(CardState.self, from: requiredText(statement, 2)), sqlite3_column_type(statement, 3) != SQLITE_NULL, optionalText(statement, 4))
                    }
                ) else { throw StoreError.undoNotAllowed }
                let (rowID, event, previousState, sent, status) = row
                guard !sent, status == nil, event.device_id == device_id,
                      event_id == nil || event.event_id == event_id,
                      card_id == nil || event.card_id == card_id else {
                    throw StoreError.undoNotAllowed
                }
                guard let card = try self.card(id: event.card_id) else { throw StoreError.missingCard(event.card_id) }
                var restored = card
                restored.state = previousState
                try updateCard(restored, revision: event.base_revision, deleted: false)
                try executePrepared("DELETE FROM review_events WHERE rowid=?") { try self.bind(rowID, at: 1, to: $0) }
                try executePrepared("UPDATE device_sequence SET next_sequence=? WHERE device_id=? AND next_sequence=?") { statement in
                    try self.bind(event.client_sequence, at: 1, to: statement)
                    try self.bind(self.device_id, at: 2, to: statement)
                    try self.bind(event.client_sequence + 1, at: 3, to: statement)
                }
                let changed = sqlite3_changes(try db())
                guard changed == 1 else { throw StoreError.undoNotAllowed }
                try applyDeferredIfSafe(for: event.card_id)
                return try self.card(id: event.card_id) ?? restored
            }
        }
    }

    /// Remote history is never inserted into the outbox or used as scheduler state.
    public func restore(_ page: HistoryPage) throws {
        try synchronized {
            try transaction {
                guard page.next_sequence > 0 else { throw BridgeError.unsafePage }
                try executePrepared("""
                    INSERT INTO device_sequence VALUES(?,?) ON CONFLICT(device_id)
                    DO UPDATE SET next_sequence=MAX(next_sequence,excluded.next_sequence)
                    """) { stmt in
                    try self.bind(device_id, at: 1, to: stmt)
                    try self.bind(page.next_sequence, at: 2, to: stmt)
                }
                for row in page.items {
                    let e = row.event
                    try executePrepared("""
                        INSERT INTO archive SELECT ?,?,?,?,?,?,?,?,?,?
                        WHERE NOT EXISTS(SELECT 1 FROM review_events WHERE event_id=?)
                        ON CONFLICT(event_id) DO UPDATE SET status=excluded.status,reason=excluded.reason
                        """) { stmt in
                        try self.bind(e.event_id, at: 1, to: stmt)
                        try self.bind(e.card_id, at: 2, to: stmt)
                        try self.bind(e.client_sequence, at: 3, to: stmt)
                        try self.bind(e.reviewed_at, at: 4, to: stmt)
                        try self.bind(e.rating, at: 5, to: stmt)
                        try self.bind(e.duration_ms, at: 6, to: stmt)
                        try self.bind(e.base_scheduler_state.type, at: 7, to: stmt)
                        try self.bind(try self.encode(e), at: 8, to: stmt)
                        try self.bind(row.status.rawValue, at: 9, to: stmt)
                        try self.bind(row.reason, at: 10, to: stmt)
                        try self.bind(e.event_id, at: 11, to: stmt)
                    }
                }
            }
        }
    }

    public func pending_events(limit: Int = 100, after: Int64 = 0) throws -> [ReviewEvent] {
        guard limit >= 0, after >= 0 else { throw StoreError.invalidArgument("limit and after must be non-negative") }
        return try synchronized {
            try query(
                "SELECT event_json FROM review_events WHERE device_id=? AND client_sequence>? AND in_flight=0 AND (status IS NULL OR status IN ('accepted','applied')) ORDER BY client_sequence LIMIT ?",
                bind: { statement in try self.bind(self.device_id, at: 1, to: statement); try self.bind(after, at: 2, to: statement); try self.bind(Int64(limit), at: 3, to: statement) }
            ) { try decode(ReviewEvent.self, from: requiredText($0, 0)) }
        }
    }

    /// Marks events in-flight just before transport sends them and returns the
    /// exact event values to serialize. A lost response is recovered by the
    /// stale marker timeout and idempotent event IDs.
    public func mark_sent(event_ids: [String], at timestamp: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)) throws -> [ReviewEvent] {
        guard timestamp >= 0 else { throw StoreError.invalidArgument("timestamp must be non-negative") }
        return try synchronized {
            try transaction {
                var events: [ReviewEvent] = []
                for eventID in event_ids {
                    guard let row = try queryOne(
                        "SELECT event_json, status, in_flight FROM review_events WHERE event_id=? AND device_id=?",
                        bind: { try self.bind(eventID, at: 1, to: $0); try self.bind(self.device_id, at: 2, to: $0) },
                        map: { (try self.decode(ReviewEvent.self, from: self.requiredText($0, 0)), self.optionalText($0, 1), sqlite3_column_int($0, 2)) }
                    ), row.2 == 0, row.1 == nil || row.1 == AckStatus.accepted.rawValue || row.1 == AckStatus.applied.rawValue else {
                        throw StoreError.eventUnavailable(eventID)
                    }
                    try executePrepared("UPDATE review_events SET in_flight=1, sent_at=?, send_attempts=send_attempts+1 WHERE event_id=?") { statement in
                        try self.bind(timestamp, at: 1, to: statement)
                        try self.bind(eventID, at: 2, to: statement)
                    }
                    events.append(row.0)
                }
                return events
            }
        }
    }

    public func acknowledge(_ ack: Ack) throws { try acknowledge([ack]) }

    public func acknowledge(_ acks: [Ack]) throws {
        try synchronized {
            try transaction {
                for ack in acks {
                    guard let eventRow = try queryOne("SELECT event_json, status FROM review_events WHERE event_id=?", bind: { try self.bind(ack.event_id, at: 1, to: $0) }, map: { (try self.requiredText($0, 0), self.optionalText($0, 1)) }) else {
                        throw StoreError.eventUnavailable(ack.event_id)
                    }
                    let event = try decode(ReviewEvent.self, from: eventRow.0)
                    let current = eventRow.1.flatMap(AckStatus.init(rawValue:))
                    if let current, !Self.canAdvance(from: current, to: ack.status) {
                        // An older receipt releases this attempt without rolling back progress.
                        try executePrepared("UPDATE review_events SET in_flight=0 WHERE event_id=?") {
                            try self.bind(ack.event_id, at: 1, to: $0)
                        }
                        continue
                    }
                    try executePrepared("UPDATE review_events SET status=?, reason=?, in_flight=0 WHERE event_id=?") { statement in
                        try self.bind(ack.status.rawValue, at: 1, to: statement)
                        try self.bind(ack.reason, at: 2, to: statement)
                        try self.bind(ack.event_id, at: 3, to: statement)
                    }
                    if ack.status == .synced_upstream {
                        try applyDeferredIfSafe(for: event.card_id)
                    }
                }
            }
        }
    }

    public func release_stale_in_flight(before timestamp: Int64) throws -> Int {
        guard timestamp >= 0 else { throw StoreError.invalidArgument("timestamp must be non-negative") }
        return try synchronized {
            try executePrepared("UPDATE review_events SET in_flight=0 WHERE in_flight=1 AND sent_at<=?") { try self.bind(timestamp, at: 1, to: $0) }
            return Int(sqlite3_changes(try db()))
        }
    }

    public func conflicts() throws -> [ReviewConflict] {
        try synchronized {
            try query("SELECT event_json, status, reason FROM review_history WHERE status IN ('conflict','rejected') ORDER BY client_sequence") { statement in
                guard let status = optionalText(statement, 1).flatMap(AckStatus.init(rawValue:)) else {
                    throw StoreError.corruptData("invalid conflict status")
                }
                return ReviewConflict(event: try decode(ReviewEvent.self, from: requiredText(statement, 0)), status: status, reason: optionalText(statement, 2))
            }
        }
    }

    public func audioIDs(deckID: String) throws -> Set<String> {
        try synchronized {
            let rows = try query("""
                SELECT DISTINCT j.value FROM cards c JOIN json_each(c.card_json,'$.audio') j
                WHERE c.deck_id=? AND c.deleted=0 AND j.type='text'
                """, bind: { try self.bind(deckID, at: 1, to: $0) }) { try self.requiredText($0, 0) }
            return Set(rows)
        }
    }

    public func unsupportedCounts(deckID: String) throws -> [String: Int] {
        try synchronized {
            let rows = try query("""
                SELECT unsupported, COUNT(*) FROM cards WHERE deleted=0 AND deck_id=?
                AND unsupported IS NOT NULL AND unsupported!='' GROUP BY unsupported
                """, bind: { try self.bind(deckID, at: 1, to: $0) }) {
                    (try self.requiredText($0, 0), Int(sqlite3_column_int($0, 1)))
                }
            return Dictionary(uniqueKeysWithValues: rows)
        }
    }

    public func media_manifest() throws -> [MediaReference] {
        try synchronized {
            try query("SELECT media_json, local_path, verified FROM media WHERE deleted=0 ORDER BY json_extract(media_json,'$.name') COLLATE NOCASE, id") { statement in
                MediaReference(media: try self.decode(Media.self, from: self.requiredText(statement, 0)), local_path: self.optionalText(statement, 1), verified: sqlite3_column_int(statement, 2) != 0)
            }
        }
    }

    /// A card may enter the selection without its unchanged MP3 getting a new revision.
    /// Restore only references authorized by the current manifest. Never advance the feed.
    public func fillMissingMedia(_ items: [Media], needed: Set<String>) throws {
        try synchronized {
            try transaction {
                for item in items where needed.contains(item.id) {
                    try executePrepared("""
                        INSERT INTO media(id,media_json,revision,deleted) VALUES(?,?,0,0)
                        ON CONFLICT(id) DO UPDATE SET media_json=excluded.media_json,
                        deleted=0,local_path=NULL,verified=0 WHERE media.deleted=1
                        """) { statement in
                        try self.bind(item.id, at: 1, to: statement)
                        try self.bind(try self.encode(item), at: 2, to: statement)
                    }
                }
            }
        }
    }

    public func set_media_local_path(id: String, local_path: String?, verified: Bool) throws {
        try synchronized {
            try executePrepared("UPDATE media SET local_path=?, verified=? WHERE id=? AND deleted=0") { statement in
                try self.bind(local_path, at: 1, to: statement)
                try self.bind(verified ? 1 : 0, at: 2, to: statement)
                try self.bind(id, at: 3, to: statement)
            }
            guard sqlite3_changes(try db()) == 1 else { throw StoreError.invalidArgument("unknown media id: \(id)") }
        }
    }

    public func clearMediaReferences() throws {
        try synchronized {
            try execute("UPDATE media SET local_path=NULL, verified=0 WHERE local_path IS NOT NULL OR verified!=0")
        }
    }

    public func deck_stats(now: Int64, timeZone: TimeZone? = nil) throws -> [DeckStats] {
        guard now >= 0 else { throw StoreError.invalidArgument("now must be non-negative") }
        return try synchronized {
            let selectedZone = timeZone ?? self.time_zone
            let allDecks = try decks()
            return try allDecks.map { try self.stats(for: $0, now: now, timeZone: selectedZone) }
        }
    }

    public func daily_stats(since: Int64, now: Int64, timeZone: TimeZone? = nil) throws -> [DailyStats] {
        guard since >= 0, now >= since else { throw StoreError.invalidArgument("invalid stats time range") }
        return try synchronized {
            let zone = timeZone ?? self.time_zone
            let decksByID = Dictionary(uniqueKeysWithValues: try decks().map { ($0.id, $0) })
            let query = "SELECT e.event_json,c.deck_id FROM review_history e JOIN cards c ON c.id=e.card_id WHERE e.reviewed_at>=? AND e.reviewed_at<=? ORDER BY e.reviewed_at,e.client_sequence"
            let events = try self.query(query, bind: { statement in
                try self.bind(since, at: 1, to: statement)
                try self.bind(now, at: 2, to: statement)
            }) { (try self.decode(ReviewEvent.self, from: self.requiredText($0, 0)), try self.requiredText($0, 1)) }
            var grouped: [String: [StoredEvent]] = [:]
            for (event, deckID) in events {
                let rollover = decksByID[deckID]?.config.rollover ?? 4
                grouped[self.dayKey(event.reviewed_at, rollover: rollover, timeZone: zone), default: []].append(
                    StoredEvent(event: event, baseState: event.base_scheduler_state, status: nil, reason: nil, inFlight: false, sentAt: nil, rowID: 0)
                )
            }
            return grouped.keys.sorted().map { key in
                let dayEvents = grouped[key, default: []]
                return DailyStats(
                    day: key,
                    count: dayEvents.count,
                    again: dayEvents.filter { $0.event.rating == Rating.again.rawValue }.count,
                    hard: dayEvents.filter { $0.event.rating == Rating.hard.rawValue }.count,
                    good: dayEvents.filter { $0.event.rating == Rating.good.rawValue }.count,
                    easy: dayEvents.filter { $0.event.rating == Rating.easy.rawValue }.count,
                    duration_ms: dayEvents.reduce(0) { $0 + $1.event.duration_ms }
                )
            }
        }
    }

    private func stats(for deck: Deck, now: Int64, timeZone: TimeZone) throws -> DeckStats {
        let start = self.dayStart(now, rollover: deck.config.rollover, timeZone: timeZone) ?? now
        let events = try self.queryOne(
            "SELECT COUNT(*),SUM(CASE WHEN rating=1 THEN 1 ELSE 0 END),SUM(CASE WHEN rating=2 THEN 1 ELSE 0 END),SUM(CASE WHEN rating=3 THEN 1 ELSE 0 END),SUM(CASE WHEN rating=4 THEN 1 ELSE 0 END),SUM(duration_ms),SUM(CASE WHEN base_type=0 AND (e.status IS NULL OR e.status NOT IN ('conflict','rejected')) THEN 1 ELSE 0 END),SUM(CASE WHEN base_type=2 AND (e.status IS NULL OR e.status NOT IN ('conflict','rejected')) THEN 1 ELSE 0 END) FROM review_history e JOIN cards c ON c.id=e.card_id WHERE c.deck_id=? AND e.reviewed_at>=? AND e.reviewed_at<=?",
            bind: { statement in
                try self.bind(deck.id, at: 1, to: statement)
                try self.bind(start, at: 2, to: statement)
                try self.bind(now, at: 3, to: statement)
            }
        ) { statement in
            (Int(sqlite3_column_int(statement, 0)), Int(sqlite3_column_int(statement, 1)), Int(sqlite3_column_int(statement, 2)), Int(sqlite3_column_int(statement, 3)), Int(sqlite3_column_int(statement, 4)), sqlite3_column_int64(statement, 5), Int(sqlite3_column_int(statement, 6)), Int(sqlite3_column_int(statement, 7)))
        } ?? (0, 0, 0, 0, 0, 0, 0, 0)
        // Same reason as unresolvedCount: counting through the view scans all
        // history. Split by table so each side can use an index on deck_id.
        let syncCounts = try self.queryOne(
            """
            SELECT (SELECT COUNT(*) FROM review_events e JOIN cards c ON c.id=e.card_id
                        WHERE c.deck_id=?1 AND (e.status IS NULL OR e.status!='synced_upstream'))
                 + (SELECT COUNT(*) FROM archive e JOIN cards c ON c.id=e.card_id
                        WHERE c.deck_id=?1 AND (e.status IS NULL OR e.status!='synced_upstream')),
                   (SELECT COUNT(*) FROM review_events e JOIN cards c ON c.id=e.card_id
                        WHERE c.deck_id=?1 AND e.status='synced_upstream')
                 + (SELECT COUNT(*) FROM archive e JOIN cards c ON c.id=e.card_id
                        WHERE c.deck_id=?1 AND e.status='synced_upstream')
            """,
            bind: { try self.bind(deck.id, at: 1, to: $0) }
        ) { (Int(sqlite3_column_int($0, 0)), Int(sqlite3_column_int($0, 1))) } ?? (0, 0)
        let schedulable = deck.config.supportsOfflineStudy
        let cardCounts = try self.queryOne(
            "SELECT COUNT(*),SUM(CASE WHEN queue=0 THEN 1 ELSE 0 END),SUM(CASE WHEN queue=1 AND due<=? THEN 1 ELSE 0 END),SUM(CASE WHEN queue=3 AND due<=? THEN 1 ELSE 0 END),SUM(CASE WHEN queue=2 AND due<=? THEN 1 ELSE 0 END) FROM eligible_cards WHERE deck_id=? AND deleted=0 AND (unsupported IS NULL OR unsupported='')",
            bind: { statement in
                try self.bind(now, at: 1, to: statement)
                try self.bind(start, at: 2, to: statement)
                try self.bind(start, at: 3, to: statement)
                try self.bind(deck.id, at: 4, to: statement)
            }
        ) { (Int(sqlite3_column_int($0, 0)), Int(sqlite3_column_int($0, 1)), Int(sqlite3_column_int($0, 2)), Int(sqlite3_column_int($0, 3)), Int(sqlite3_column_int($0, 4))) } ?? (0, 0, 0, 0, 0)
        let totalCardCount = try self.queryOne("SELECT COUNT(*) FROM cards WHERE deck_id=? AND deleted=0", bind: { try self.bind(deck.id, at: 1, to: $0) }) { Int(sqlite3_column_int($0, 0)) } ?? 0
        return DeckStats(
            deck_id: deck.id,
            deck_name: deck.name,
            today_count: events.0,
            today_again: events.1,
            today_hard: events.2,
            today_good: events.3,
            today_easy: events.4,
            today_duration_ms: events.5,
            queued_events: syncCounts.0,
            synced_events: syncCounts.1,
            due_new: schedulable ? min(cardCounts.1, max(0, deck.config.new_limit - events.6)) : 0,
            due_learning: schedulable ? cardCounts.2 + cardCounts.3 : 0,
            due_review: schedulable ? min(cardCounts.4, max(0, deck.config.review_limit - events.7)) : 0,
            card_count: totalCardCount
        )
    }

    private func cards(queue: Int, decks: [Deck], cutoffs: [String: Int64]?, limit: Int) throws -> [Card] {
        guard !decks.isEmpty, limit > 0 else { return [] }
        let filter: String
        if let cutoffs {
            let eligible = decks.filter { cutoffs[$0.id] != nil }
            guard !eligible.isEmpty else { return [] }
            filter = eligible.map { _ in "(deck_id=? AND due<=?)" }.joined(separator: " OR ")
            return try self.query(
                "SELECT card_json FROM eligible_cards WHERE deleted=0 AND (unsupported IS NULL OR unsupported='') AND queue=? AND (\(filter)) ORDER BY due,id LIMIT ?",
                bind: { statement in
                    try self.bind(queue, at: 1, to: statement)
                    var index: Int32 = 2
                    for deck in eligible {
                        try self.bind(deck.id, at: index, to: statement)
                        try self.bind(cutoffs[deck.id]!, at: index + 1, to: statement)
                        index += 2
                    }
                    try self.bind(Int64(limit), at: index, to: statement)
                }
            ) { try self.decode(Card.self, from: self.requiredText($0, 0)) }
        }

        let ids = decks.map(\.id)
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
        return try self.query(
            "SELECT card_json FROM eligible_cards WHERE deleted=0 AND (unsupported IS NULL OR unsupported='') AND queue=? AND deck_id IN (\(placeholders)) ORDER BY due,id LIMIT ?",
            bind: { statement in
                try self.bind(queue, at: 1, to: statement)
                for (offset, id) in ids.enumerated() { try self.bind(id, at: Int32(offset + 2), to: statement) }
                try self.bind(Int64(limit), at: Int32(ids.count + 2), to: statement)
            }
        ) { try self.decode(Card.self, from: self.requiredText($0, 0)) }
    }

    private func budgetedCards(queue: Int, decks: [Deck], budgets: [String: Int], cutoffs: [String: Int64]?, limit: Int) throws -> [Card] {
        guard limit > 0 else { return [] }
        let eligible = decks.filter { budgets[$0.id, default: 0] > 0 && (cutoffs == nil || cutoffs?[$0.id] != nil) }
        guard !eligible.isEmpty else { return [] }
        // Avoid ranking every new card for a single-deck session. The due
        // index can stop as soon as we have enough rows for the next screen.
        if eligible.count == 1, let deck = eligible.first {
            return try cards(queue: queue, decks: eligible, cutoffs: cutoffs,
                             limit: min(limit, budgets[deck.id, default: 0]))
        }
        let filter: String
        if cutoffs != nil {
            filter = eligible.map { _ in "(deck_id=? AND due<=?)" }.joined(separator: " OR ")
        } else {
            filter = "deck_id IN (\(Array(repeating: "?", count: eligible.count).joined(separator: ",")))"
        }
        let ranking = eligible.map { _ in "WHEN ? THEN ?" }.joined(separator: " ")
        let sql = """
            WITH candidates AS (
                SELECT card_json,deck_id,due,id,
                       ROW_NUMBER() OVER(PARTITION BY deck_id ORDER BY due,id) AS deck_rank
                FROM eligible_cards WHERE deleted=0 AND (unsupported IS NULL OR unsupported='') AND queue=? AND (\(filter))
            )
            SELECT card_json FROM candidates
            WHERE deck_rank<=CASE deck_id \(ranking) ELSE 0 END
            ORDER BY due,id LIMIT ?
            """
        return try self.query(sql, bind: { statement in
            try self.bind(queue, at: 1, to: statement)
            var index: Int32 = 2
            if let cutoffs {
                for deck in eligible {
                    try self.bind(deck.id, at: index, to: statement)
                    try self.bind(cutoffs[deck.id]!, at: index + 1, to: statement)
                    index += 2
                }
            } else {
                for deck in eligible {
                    try self.bind(deck.id, at: index, to: statement)
                    index += 1
                }
            }
            for deck in eligible {
                try self.bind(deck.id, at: index, to: statement)
                try self.bind(budgets[deck.id, default: 0], at: index + 1, to: statement)
                index += 2
            }
            try self.bind(Int64(limit), at: index, to: statement)
        }) { try self.decode(Card.self, from: self.requiredText($0, 0)) }
    }

    private func countDueLearning(decks: [Deck], cutoffs: [String: Int64], now: Int64) throws -> Int {
        guard !decks.isEmpty else { return 0 }
        let ids = decks.map(\.id)
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
        let shortCount = try self.queryOne(
            "SELECT COUNT(*) FROM eligible_cards WHERE deleted=0 AND (unsupported IS NULL OR unsupported='') AND queue=1 AND due<=? AND deck_id IN (\(placeholders))",
            bind: { statement in
                try self.bind(now, at: 1, to: statement)
                for (offset, id) in ids.enumerated() { try self.bind(id, at: Int32(offset + 2), to: statement) }
            }
        ) { Int(sqlite3_column_int($0, 0)) } ?? 0
        let eligible = decks.filter { cutoffs[$0.id] != nil }
        guard !eligible.isEmpty else { return shortCount }
        let condition = eligible.map { _ in "(deck_id=? AND due<=?)" }.joined(separator: " OR ")
        let dayCount = try self.queryOne(
            "SELECT COUNT(*) FROM eligible_cards WHERE deleted=0 AND (unsupported IS NULL OR unsupported='') AND queue=3 AND (\(condition))",
            bind: { statement in
                var index: Int32 = 1
                for deck in eligible {
                    try self.bind(deck.id, at: index, to: statement)
                    try self.bind(cutoffs[deck.id]!, at: index + 1, to: statement)
                    index += 2
                }
            }
        ) { Int(sqlite3_column_int($0, 0)) } ?? 0
        return shortCount + dayCount
    }

    private func dueCounts(queue: Int, decks: [Deck], cutoffs: [String: Int64]?) throws -> [String: Int] {
        guard !decks.isEmpty else { return [:] }
        let condition: String
        let eligible: [Deck]
        if let cutoffs {
            eligible = decks.filter { cutoffs[$0.id] != nil }
            guard !eligible.isEmpty else { return [:] }
            condition = eligible.map { _ in "(deck_id=? AND due<=?)" }.joined(separator: " OR ")
        } else {
            eligible = decks
            condition = "deck_id IN (\(Array(repeating: "?", count: eligible.count).joined(separator: ",")))"
        }
        let sql = "SELECT deck_id,COUNT(*) FROM eligible_cards WHERE deleted=0 AND (unsupported IS NULL OR unsupported='') AND queue=? AND (\(condition)) GROUP BY deck_id"
        return try self.query(sql, bind: { statement in
            try self.bind(queue, at: 1, to: statement)
            var index: Int32 = 2
            if let cutoffs {
                for deck in eligible {
                    try self.bind(deck.id, at: index, to: statement)
                    try self.bind(cutoffs[deck.id]!, at: index + 1, to: statement)
                    index += 2
                }
            } else {
                for deck in eligible {
                    try self.bind(deck.id, at: index, to: statement)
                    index += 1
                }
            }
        }) { (try self.requiredText($0, 0), Int(sqlite3_column_int($0, 1))) }
        .reduce(into: [:]) { $0[$1.0] = $1.1 }
    }

    // MARK: SQLite internals

    private func migrate() throws {
        try execute("CREATE TABLE IF NOT EXISTS schema_migrations(version INTEGER PRIMARY KEY, applied_at INTEGER NOT NULL)")
        try execute("""
            CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS decks(id TEXT PRIMARY KEY, name TEXT NOT NULL, config_json TEXT NOT NULL, deck_json TEXT NOT NULL, revision INTEGER NOT NULL, deleted INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE IF NOT EXISTS cards(id TEXT PRIMARY KEY, deck_id TEXT NOT NULL, queue INTEGER NOT NULL, type INTEGER NOT NULL, due INTEGER NOT NULL, unsupported TEXT, card_json TEXT NOT NULL, config_version TEXT NOT NULL DEFAULT '', revision INTEGER NOT NULL, deleted INTEGER NOT NULL DEFAULT 0);
            CREATE INDEX IF NOT EXISTS cards_queue_idx ON cards(deck_id, deleted, queue, due, id);
            CREATE TABLE IF NOT EXISTS media(id TEXT PRIMARY KEY, media_json TEXT NOT NULL, local_path TEXT, verified INTEGER NOT NULL DEFAULT 0, revision INTEGER NOT NULL, deleted INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE IF NOT EXISTS review_events(event_id TEXT PRIMARY KEY, device_id TEXT NOT NULL, client_sequence INTEGER NOT NULL, card_id TEXT NOT NULL, event_json TEXT NOT NULL, previous_state_json TEXT NOT NULL, rating INTEGER NOT NULL, reviewed_at INTEGER NOT NULL, duration_ms INTEGER NOT NULL, base_type INTEGER NOT NULL, status TEXT, reason TEXT, in_flight INTEGER NOT NULL DEFAULT 0, sent_at INTEGER, send_attempts INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL);
            CREATE UNIQUE INDEX IF NOT EXISTS review_events_device_sequence_idx ON review_events(device_id, client_sequence);
            CREATE INDEX IF NOT EXISTS review_events_card_idx ON review_events(card_id, client_sequence);
            CREATE INDEX IF NOT EXISTS review_events_pending_idx ON review_events(device_id, status, in_flight, client_sequence);
            CREATE TABLE IF NOT EXISTS device_sequence(device_id TEXT PRIMARY KEY, next_sequence INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS deferred_changes(revision INTEGER NOT NULL, kind TEXT NOT NULL, id TEXT NOT NULL, change_json TEXT NOT NULL, PRIMARY KEY(kind,id));
            """)
        let cardColumns = try query("PRAGMA table_info(cards)") { try requiredText($0, 1) }
        if !cardColumns.contains("unsupported") { try execute("ALTER TABLE cards ADD COLUMN unsupported TEXT") }
        if !cardColumns.contains("config_version") {
            try execute("ALTER TABLE cards ADD COLUMN config_version TEXT NOT NULL DEFAULT ''")
            // json_extract returns NULL for missing paths and raises for
            // malformed JSON, and a NULL here would violate NOT NULL and make
            // the whole database unopenable. COALESCE plus json_valid keeps the
            // backfill total.
            try execute("""
                UPDATE cards SET config_version=COALESCE(
                    CASE WHEN json_valid(card_json) THEN json_extract(card_json,'$.config_version') END, '')
                """)
        }
        let eventColumns = try query("PRAGMA table_info(review_events)") { try requiredText($0, 1) }
        for (column, path) in [("rating","rating"), ("reviewed_at","reviewed_at"),
                               ("duration_ms","duration_ms"), ("base_type","base_scheduler_state.type")]
            where !eventColumns.contains(column) {
            try execute("ALTER TABLE review_events ADD COLUMN \(column) INTEGER NOT NULL DEFAULT 0")
            try execute("""
                UPDATE review_events SET \(column)=COALESCE(
                    CASE WHEN json_valid(event_json) THEN json_extract(event_json,'$.\(path)') END, 0)
                """)
        }
        try execute("""
            CREATE TABLE IF NOT EXISTS archive(
                event_id TEXT PRIMARY KEY, card_id TEXT NOT NULL, client_sequence INTEGER NOT NULL,
                reviewed_at INTEGER NOT NULL, rating INTEGER NOT NULL, duration_ms INTEGER NOT NULL,
                base_type INTEGER NOT NULL, event_json TEXT NOT NULL, status TEXT NOT NULL, reason TEXT);
            CREATE INDEX IF NOT EXISTS archive_day ON archive(reviewed_at,card_id);
            CREATE INDEX IF NOT EXISTS archive_pending ON archive(card_id) WHERE status!='synced_upstream';
            CREATE VIEW IF NOT EXISTS review_history AS
                SELECT event_id,card_id,client_sequence,reviewed_at,rating,duration_ms,base_type,event_json,status,reason
                FROM review_events UNION ALL SELECT * FROM archive;
            CREATE INDEX IF NOT EXISTS blocked_local ON review_events(card_id) WHERE status IN ('conflict','rejected');
            CREATE VIEW IF NOT EXISTS eligible_cards AS SELECT * FROM cards c
                WHERE NOT EXISTS (SELECT 1 FROM archive a WHERE a.card_id=c.id AND a.status!='synced_upstream')
                AND NOT EXISTS (SELECT 1 FROM review_events e WHERE e.card_id=c.id AND e.status IN ('conflict','rejected'))
                AND (c.deck_id,c.config_version) IN (
                    SELECT id,json_extract(config_json,'$.version') FROM decks WHERE deleted=0);
            CREATE INDEX IF NOT EXISTS review_events_day_idx ON review_events(reviewed_at,card_id);
            -- Partial indexes so the unresolved-outbox counters never scan the
            -- full history: nearly every row is already 'synced_upstream'.
            CREATE INDEX IF NOT EXISTS review_events_open ON review_events(event_id)
                WHERE status IS NULL OR status!='synced_upstream';
            CREATE INDEX IF NOT EXISTS archive_open ON archive(event_id)
                WHERE status IS NULL OR status!='synced_upstream';
            CREATE VIEW IF NOT EXISTS notes AS SELECT DISTINCT json_extract(card_json,'$.note_id') AS id FROM cards WHERE deleted=0;
            CREATE VIEW IF NOT EXISTS deck_configs AS SELECT id AS deck_id,config_json FROM decks WHERE deleted=0;
            CREATE VIEW IF NOT EXISTS sync_outbox AS SELECT * FROM review_events WHERE status IS NULL OR status IN ('accepted','applied');
            CREATE VIEW IF NOT EXISTS sync_state AS SELECT * FROM meta WHERE key='cursor';
            CREATE VIEW IF NOT EXISTS device_config AS SELECT * FROM meta WHERE key IN ('device_id','time_zone_id');
            """)
        let owners = try query("SELECT value FROM meta WHERE key='device_id' UNION SELECT device_id FROM device_sequence UNION SELECT DISTINCT device_id FROM review_events") { try requiredText($0, 0) }
        guard owners.allSatisfy({ $0 == device_id }) else { throw StoreError.invalidArgument("device identity mismatch") }
        try setMeta("device_id", value: device_id)
        try setMeta("time_zone_id", value: time_zone.identifier)
        try execute("CREATE INDEX IF NOT EXISTS cards_queue_supported_idx ON cards(deck_id,deleted,unsupported,queue,due,id)")
        try executePrepared("INSERT OR IGNORE INTO schema_migrations(version, applied_at) VALUES(1, ?)") { try self.bind(Int64(Date().timeIntervalSince1970 * 1_000), at: 1, to: $0) }
        try executePrepared("INSERT OR IGNORE INTO schema_migrations(version, applied_at) VALUES(2, ?)") { try self.bind(Int64(Date().timeIntervalSince1970 * 1_000), at: 1, to: $0) }
        try executePrepared("INSERT OR IGNORE INTO schema_migrations(version, applied_at) VALUES(3, ?)") { try self.bind(Int64(Date().timeIntervalSince1970 * 1_000), at: 1, to: $0) }
        try execute("INSERT OR IGNORE INTO schema_migrations VALUES(4,CAST(strftime('%s','now') AS INTEGER)*1000)")
        try execute("INSERT OR IGNORE INTO schema_migrations VALUES(5,CAST(strftime('%s','now') AS INTEGER)*1000)")
        try setMeta("cursor", value: String(try metaInt64("cursor", default: 0)))
    }

    private func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let value = try body()
            try execute("COMMIT")
            return value
        } catch {
            // If ROLLBACK itself fails the connection stays inside an open
            // transaction, and every later BEGIN would fail with "cannot start
            // a transaction within a transaction" for the rest of the process
            // lifetime. Retry the rollback and, if it still fails, report it
            // instead of silently swallowing it.
            var rollbackError: Error?
            for _ in 0..<2 {
                do {
                    try execute("ROLLBACK")
                    rollbackError = nil
                    break
                } catch {
                    rollbackError = error
                }
            }
            if let rollbackError {
                throw StoreError.invalidArgument(
                    "rollback failed after \(error); store may need reopening: \(rollbackError)")
            }
            throw error
        }
    }

    private func apply(_ change: Change, deferIfPending: Bool) throws {
        guard change.isConsistent else { throw StoreError.invalidChange(change.id) }
        if deferIfPending {
            let unresolved: Bool
            switch change.kind {
            case .card:
                unresolved = try hasUnresolvedReview(card_id: change.id)
            case .deck:
                unresolved = try hasUnresolvedReview(deck_id: change.id)
            case .media:
                unresolved = false
            }
            if unresolved {
                try executePrepared("INSERT INTO deferred_changes(revision,kind,id,change_json) VALUES(?,?,?,?) ON CONFLICT(kind,id) DO UPDATE SET revision=excluded.revision,change_json=excluded.change_json WHERE excluded.revision >= deferred_changes.revision") { statement in
                    try self.bind(change.revision, at: 1, to: statement)
                    try self.bind(change.kind.rawValue, at: 2, to: statement)
                    try self.bind(change.id, at: 3, to: statement)
                    try self.bind(try encode(change), at: 4, to: statement)
                }
                return
            }
        }
        switch change.kind {
        case .deck:
            if change.deleted {
                try executePrepared("UPDATE decks SET revision=?, deleted=1 WHERE id=? AND revision<=?") { statement in try self.bind(change.revision, at: 1, to: statement); try self.bind(change.id, at: 2, to: statement); try self.bind(change.revision, at: 3, to: statement) }
            } else {
                guard case .deck(let deck)? = change.data, deck.id == change.id else { throw StoreError.invalidChange("deck ID does not match change") }
                try deck.config.validate()
                let encoded = try encode(deck)
                try executePrepared("INSERT INTO decks(id,name,config_json,deck_json,revision,deleted) VALUES(?,?,?,?,?,0) ON CONFLICT(id) DO UPDATE SET name=excluded.name,config_json=excluded.config_json,deck_json=excluded.deck_json,revision=excluded.revision,deleted=0 WHERE excluded.revision>=decks.revision") { statement in
                    try self.bind(deck.id, at: 1, to: statement); try self.bind(deck.name, at: 2, to: statement); try self.bind(try encode(deck.config), at: 3, to: statement); try self.bind(encoded, at: 4, to: statement); try self.bind(change.revision, at: 5, to: statement)
                }
            }
        case .card:
            if change.deleted {
                try executePrepared("UPDATE cards SET revision=?,deleted=1 WHERE id=? AND revision<=?") { statement in try self.bind(change.revision, at: 1, to: statement); try self.bind(change.id, at: 2, to: statement); try self.bind(change.revision, at: 3, to: statement) }
            } else {
                guard case .card(let card)? = change.data, card.id == change.id else { throw StoreError.invalidChange("card ID does not match change") }
                try upsert(card, revision: change.revision)
            }
        case .media:
            if change.deleted {
                try executePrepared("UPDATE media SET revision=?,deleted=1 WHERE id=? AND revision<=?") { statement in try self.bind(change.revision, at: 1, to: statement); try self.bind(change.id, at: 2, to: statement); try self.bind(change.revision, at: 3, to: statement) }
            } else {
                guard case .media(let media)? = change.data, media.id == change.id else { throw StoreError.invalidChange("media ID does not match change") }
                try executePrepared("INSERT INTO media(id,media_json,revision,deleted) VALUES(?,?,?,0) ON CONFLICT(id) DO UPDATE SET media_json=excluded.media_json,revision=excluded.revision,deleted=0 WHERE excluded.revision>=media.revision") { statement in
                    try self.bind(media.id, at: 1, to: statement); try self.bind(try encode(media), at: 2, to: statement); try self.bind(change.revision, at: 3, to: statement)
                }
            }
        }
    }

    private func upsert(_ card: Card, revision: Int64) throws {
        try executePrepared("INSERT INTO cards(id,deck_id,queue,type,due,unsupported,card_json,revision,config_version,deleted) VALUES(?,?,?,?,?,?,?,?,?,0) ON CONFLICT(id) DO UPDATE SET deck_id=excluded.deck_id,queue=excluded.queue,type=excluded.type,due=excluded.due,unsupported=excluded.unsupported,card_json=excluded.card_json,config_version=excluded.config_version,revision=excluded.revision,deleted=0 WHERE excluded.revision>=cards.revision") { statement in
            try self.bind(card.id, at: 1, to: statement)
            try self.bind(card.deck_id, at: 2, to: statement)
            try self.bind(card.state.queue, at: 3, to: statement)
            try self.bind(card.state.type, at: 4, to: statement)
            try self.bind(card.state.due, at: 5, to: statement)
            try self.bind(card.unsupported, at: 6, to: statement)
            try self.bind(try encode(card), at: 7, to: statement)
            try self.bind(revision, at: 8, to: statement)
            try self.bind(card.config_version, at: 9, to: statement)
        }
    }

    private func updateCard(_ card: Card, revision: Int64, deleted: Bool) throws {
        try executePrepared("UPDATE cards SET deck_id=?,queue=?,type=?,due=?,unsupported=?,card_json=?,revision=?,deleted=? WHERE id=?") { statement in
            try self.bind(card.deck_id, at: 1, to: statement)
            try self.bind(card.state.queue, at: 2, to: statement)
            try self.bind(card.state.type, at: 3, to: statement)
            try self.bind(card.state.due, at: 4, to: statement)
            try self.bind(card.unsupported, at: 5, to: statement)
            try self.bind(try encode(card), at: 6, to: statement)
            try self.bind(revision, at: 7, to: statement)
            try self.bind(deleted ? 1 : 0, at: 8, to: statement)
            try self.bind(card.id, at: 9, to: statement)
        }
        guard sqlite3_changes(try db()) == 1 else { throw StoreError.missingCard(card.id) }
    }

    private func insert(event: ReviewEvent, previousState: CardState) throws {
        try executePrepared("INSERT INTO review_events(event_id,device_id,client_sequence,card_id,event_json,previous_state_json,rating,reviewed_at,duration_ms,base_type,created_at) VALUES(?,?,?,?,?,?,?,?,?,?,?)") { statement in
            try self.bind(event.event_id, at: 1, to: statement)
            try self.bind(event.device_id, at: 2, to: statement)
            try self.bind(event.client_sequence, at: 3, to: statement)
            try self.bind(event.card_id, at: 4, to: statement)
            try self.bind(try encode(event), at: 5, to: statement)
            try self.bind(try encode(previousState), at: 6, to: statement)
            try self.bind(event.rating, at: 7, to: statement)
            try self.bind(event.reviewed_at, at: 8, to: statement)
            try self.bind(event.duration_ms, at: 9, to: statement)
            try self.bind(previousState.type, at: 10, to: statement)
            try self.bind(Int64(Date().timeIntervalSince1970 * 1_000), at: 11, to: statement)
        }
    }

    private func nextSequence() throws -> Int64 {
        try executePrepared("INSERT OR IGNORE INTO device_sequence(device_id,next_sequence) VALUES(?,1)") { try self.bind(self.device_id, at: 1, to: $0) }
        guard let current = try queryOne("SELECT next_sequence FROM device_sequence WHERE device_id=?", bind: { try self.bind(self.device_id, at: 1, to: $0) }, map: { sqlite3_column_int64($0, 0) }), current > 0, current < Int64.max else {
            throw StoreError.corruptData("invalid client sequence")
        }
        try executePrepared("UPDATE device_sequence SET next_sequence=? WHERE device_id=?") { statement in try self.bind(current + 1, at: 1, to: statement); try self.bind(self.device_id, at: 2, to: statement) }
        return current
    }

    private func hasUnresolvedReview(card_id: String) throws -> Bool {
        try queryOne("SELECT 1 FROM review_events WHERE card_id=? AND (status IS NULL OR status!='synced_upstream') LIMIT 1", bind: { try self.bind(card_id, at: 1, to: $0) }) { _ in true } ?? false
    }

    private func hasUnresolvedReview(deck_id: String) throws -> Bool {
        try queryOne("SELECT 1 FROM review_events e JOIN cards c ON c.id=e.card_id WHERE c.deck_id=? AND (e.status IS NULL OR e.status!='synced_upstream') LIMIT 1", bind: { try self.bind(deck_id, at: 1, to: $0) }) { _ in true } ?? false
    }

    private func applyDeferredIfSafe(for cardID: String) throws {
        guard try !self.hasUnresolvedReview(card_id: cardID) else { return }
        let previousDeck = try self.card(id: cardID)?.deck_id
        let rows = try self.query("SELECT kind,id,change_json FROM deferred_changes WHERE kind='card' AND id=? ORDER BY revision", bind: { try self.bind(cardID, at: 1, to: $0) }) { statement in
            try (self.requiredText(statement, 1), self.decode(Change.self, from: self.requiredText(statement, 2)))
        }
        for (id, change) in rows {
            // A snapshot may repeat the pre-review base. An ack does not turn it
            // into a newer version. Selection tombstones must still be honored.
            let revision = try queryOne("SELECT revision FROM cards WHERE id=?", bind: {
                try self.bind(id, at: 1, to: $0)
            }) { sqlite3_column_int64($0, 0) }
            if change.deleted || change.revision > (revision ?? -1) {
                try self.apply(change, deferIfPending: false)
            }
            try self.executePrepared("DELETE FROM deferred_changes WHERE kind='card' AND id=?") { try self.bind(id, at: 1, to: $0) }
        }
        let affectedDecks = Set([previousDeck, try self.card(id: cardID)?.deck_id].compactMap { $0 })
        for deckID in affectedDecks where try !self.hasUnresolvedReview(deck_id: deckID) {
            let deckRows = try self.query("SELECT id,change_json FROM deferred_changes WHERE kind='deck' AND id=?", bind: { try self.bind(deckID, at: 1, to: $0) }) { try (self.requiredText($0, 0), self.decode(Change.self, from: self.requiredText($0, 1))) }
            for (id, change) in deckRows {
                try self.apply(change, deferIfPending: false)
                try self.executePrepared("DELETE FROM deferred_changes WHERE kind='deck' AND id=?") { try self.bind(id, at: 1, to: $0) }
            }
        }
    }

    private func storedEvents() throws -> [StoredEvent] {
        try query("SELECT event_json,previous_state_json,status,reason,in_flight,sent_at,rowid FROM review_events ORDER BY rowid") { statement in
            StoredEvent(
                event: try decode(ReviewEvent.self, from: requiredText(statement, 0)),
                baseState: try decode(CardState.self, from: requiredText(statement, 1)),
                status: optionalText(statement, 2).flatMap(AckStatus.init(rawValue:)),
                reason: optionalText(statement, 3),
                inFlight: sqlite3_column_int(statement, 4) != 0,
                sentAt: sqlite3_column_type(statement, 5) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 5),
                rowID: sqlite3_column_int64(statement, 6)
            )
        }
    }

    private func metaInt64(_ key: String, default fallback: Int64) throws -> Int64 {
        guard let value = try self.queryOne("SELECT value FROM meta WHERE key=?", bind: { try self.bind(key, at: 1, to: $0) }, map: { try self.requiredText($0, 0) }) else { return fallback }
        guard let parsed = Int64(value) else { throw StoreError.corruptData("invalid meta value for \(key)") }
        return parsed
    }

    private func setMeta(_ key: String, value: String) throws {
        try executePrepared("INSERT INTO meta(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value") { statement in
            try self.bind(key, at: 1, to: statement); try self.bind(value, at: 2, to: statement)
        }
    }

    private func dayKey(_ timestamp: Int64, rollover: Int, timeZone: TimeZone) -> String {
        guard let start = dayStart(timestamp, rollover: rollover, timeZone: timeZone) else { return "invalid" }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let components = calendar.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: Double(start) / 1_000))
        return String(format: "%04d-%02d-%02d", components.year ?? 1970, components.month ?? 1, components.day ?? 1)
    }

    private func dayStart(_ timestamp: Int64, rollover: Int, timeZone: TimeZone) -> Int64? {
        let date = Date(timeIntervalSince1970: Double(timestamp) / 1_000)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard let midnight = calendar.dateInterval(of: .day, for: date)?.start else { return nil }
        var components = calendar.dateComponents([.year, .month, .day], from: midnight)
        components.hour = rollover
        components.minute = 0
        components.second = 0
        guard var boundary = calendar.date(from: components) else { return nil }
        if date < boundary, let previous = calendar.date(byAdding: .day, value: -1, to: boundary) { boundary = previous }
        return Int64((boundary.timeIntervalSince1970 * 1_000).rounded())
    }

    private func encode<T: Encodable>(_ value: T) throws -> String {
        do { return String(decoding: try encoder.encode(value), as: UTF8.self) }
        catch { throw StoreError.corruptData("JSON encode failed: \(error.localizedDescription)") }
    }

    private func decode<T: Decodable>(_ type: T.Type, from string: String) throws -> T {
        do { return try decoder.decode(type, from: Data(string.utf8)) }
        catch { throw StoreError.corruptData("JSON decode failed: \(error.localizedDescription)") }
    }

    private func execute(_ sql: String) throws {
        guard let handle = database else { throw StoreError.sqlite(code: SQLITE_MISUSE, message: "database is closed") }
        var errorPointer: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(handle, sql, nil, nil, &errorPointer)
        guard result == SQLITE_OK else {
            let message = errorPointer.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(handle))
            sqlite3_free(errorPointer)
            throw StoreError.sqlite(code: result, message: message)
        }
    }

    private func executePrepared(_ sql: String, bindValues: (OpaquePointer) throws -> Void) throws {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        try bindValues(statement)
        let result = sqlite3_step(statement)
        guard result == SQLITE_DONE else { throw sqliteError(result) }
    }

    private func query<T>(_ sql: String, bind: ((OpaquePointer) throws -> Void)? = nil, map: (OpaquePointer) throws -> T) throws -> [T] {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        try bind?(statement)
        var values: [T] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return values }
            guard result == SQLITE_ROW else { throw sqliteError(result) }
            values.append(try map(statement))
        }
    }

    private func queryOne<T>(_ sql: String, bind: ((OpaquePointer) throws -> Void)? = nil, map: (OpaquePointer) throws -> T) throws -> T? {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        try bind?(statement)
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW else { throw sqliteError(result) }
        return try map(statement)
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        guard let handle = database else { throw StoreError.sqlite(code: SQLITE_MISUSE, message: "database is closed") }
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard result == SQLITE_OK, let statement else { throw sqliteError(result) }
        return statement
    }

    private func bind(_ value: String?, at index: Int32, to statement: OpaquePointer) throws {
        let result: Int32
        if let value {
            result = value.withCString { sqlite3_bind_text(statement, index, $0, -1, Self.transient) }
        } else {
            result = sqlite3_bind_null(statement, index)
        }
        guard result == SQLITE_OK else { throw sqliteError(result) }
    }

    private func bind(_ value: Int, at index: Int32, to statement: OpaquePointer) throws {
        try self.bind(Int64(value), at: index, to: statement)
    }

    private func bind(_ value: Int64, at index: Int32, to statement: OpaquePointer) throws {
        let result = sqlite3_bind_int64(statement, index, value)
        guard result == SQLITE_OK else { throw sqliteError(result) }
    }

    private func requiredText(_ statement: OpaquePointer, _ column: Int32) throws -> String {
        guard let value = optionalText(statement, column) else { throw StoreError.corruptData("unexpected NULL in column \(column)") }
        return value
    }

    private func optionalText(_ statement: OpaquePointer, _ column: Int32) -> String? {
        guard let pointer = sqlite3_column_text(statement, column) else { return nil }
        return String(cString: pointer)
    }

    private func db() throws -> OpaquePointer {
        guard let database else { throw StoreError.sqlite(code: SQLITE_MISUSE, message: "database is closed") }
        return database
    }

    private func sqliteError(_ code: Int32) -> StoreError {
        let message = database.map { String(cString: sqlite3_errmsg($0)) } ?? "database is closed"
        return .sqlite(code: code, message: message)
    }

    private func synchronized<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private static func queuePriority(_ queue: Int) -> Int {
        switch queue { case 1, 3: return 0; case 2: return 1; case 0: return 2; default: return 3 }
    }

    private static func canAdvance(from current: AckStatus, to next: AckStatus) -> Bool {
        if current == next { return true }
        if current == .conflict || current == .rejected || current == .synced_upstream { return false }
        if next == .conflict || next == .rejected { return true }
        let rank: [AckStatus: Int] = [.accepted: 1, .applied: 2, .synced_upstream: 3, .conflict: 4, .rejected: 4]
        return rank[next, default: 0] > rank[current, default: 0]
    }

    private func queueOrder(_ lhs: Card, _ rhs: Card) -> Bool {
        let left = Self.queuePriority(lhs.state.queue)
        let right = Self.queuePriority(rhs.state.queue)
        if left != right { return left < right }
        if lhs.state.due != rhs.state.due { return lhs.state.due < rhs.state.due }
        return lhs.id < rhs.id
    }

    private struct StoredEvent {
        var event: ReviewEvent
        var baseState: CardState
        var status: AckStatus?
        var reason: String?
        var inFlight: Bool
        var sentAt: Int64?
        var rowID: Int64
    }
}

private extension String {
    func cardDeck(in cards: [Card]) -> String? { cards.first(where: { $0.id == self })?.deck_id }
}
