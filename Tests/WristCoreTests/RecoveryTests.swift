import Foundation
import XCTest
import CSQLite
@testable import WristCore

private actor LostReply: BridgeTransport {
    var stored = Set<String>()
    var loseFirst = true
    var hasSynced = false
    func upload(_ events: [ReviewEvent]) async throws -> [Ack] {
        for event in events { stored.insert(event.event_id) }
        if loseFirst {
            loseFirst = false
            throw URLError(.timedOut)
        }
        return events.map { Ack(event_id: $0.event_id, status: hasSynced ? .synced_upstream : .accepted) }
    }
    func sync() async throws -> BridgeStatus {
        hasSynced = true
        return .init(version: "test", anki_version: "26.11", upstream: true,
                     write_enabled: true, counts: ["synced_upstream": Int64(stored.count)], error: nil)
    }
    func page(bootstrap: Bool, after: Int64, until: Int64?) async throws -> SyncPage {
        SyncPage(items: [], cursor: after, until: after, more: false)
    }
}

final class RecoveryTests: XCTestCase {
    private let now: Int64 = 1_780_000_000_000
    private func load(_ store: SQLiteReviewStore, count: Int) throws {
        let deck = Deck(id: "1", name: "Study", config: Config(
            version: "fixture", fsrs: true, learn: [1,10], relearn: [10], new_limit: 100, review_limit: 200
        ))
        try store.apply(page: .init(items:[.init(revision: 1, kind: .deck, id: "1", deleted: false, data: .deck(deck))],
                                    cursor: 1, until: Int64(count+1), more: true))
        for first in stride(from: 0, to: count, by: 80) {
            let end = min(first+80,count)
            let records: [Change] = (first..<end).map { index in
                let id = String(Int64(9_007_199_254_740_993) + Int64(index))
                let card = Card(id: id, note_id: id, deck_id: "1", front: "word \(index)", back: "学习",
                                state: .init(queue: 0, type: 0), config_version: "fixture")
                return .init(revision: Int64(index+2), kind: .card, id: id, deleted: false, data: .card(card))
            }
            try store.apply(page: .init(items: records, cursor: Int64(end+1), until: Int64(count+1), more: end < count))
        }
    }
    func testStalePresentationCannotRateEditedCardOrConsumeSequence() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let db = try SQLiteReviewStore(url: url, device_id: "watch")
        defer { try? db.close() }
        try load(db, count: 1)
        let shown = try XCTUnwrap(db.cards(deck_id: "1").first)
        var edited = shown
        edited.back = "revised answer"
        try db.apply(page: .init(items: [.init(revision: 3, kind: .card, id: shown.id, deleted: false, data: .card(edited))],
                                 cursor: 3, until: 3, more: false))
        XCTAssertThrowsError(try db.record(card_id: shown.id, rating: .easy, reviewed_at: now,
                                           duration_ms: 500, expectedCard: shown)) {
            XCTAssertEqual($0 as? StoreError, .cardChanged)
        }
        XCTAssertTrue(try db.pending_events().isEmpty)
        XCTAssertEqual(try db.card(id: shown.id), edited)
        let saved = try db.record(card_id: edited.id, rating: .good, reviewed_at: now,
                                  duration_ms: 1000, expectedCard: edited)
        XCTAssertEqual(saved.event.client_sequence, 1)
        XCTAssertThrowsError(try db.record(card_id: edited.id, rating: .again, reviewed_at: now,
                                           duration_ms: 1000, expectedCard: edited))
        XCTAssertEqual(try db.pending_events().count, 1)
    }

    func testRepeatedSnapshotCannotRollBackLocalResultAtAck() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let db = try SQLiteReviewStore(url: url, device_id: "watch")
        defer { try? db.close() }
        try load(db, count: 1)
        let card = try XCTUnwrap(db.cards(deck_id: "1").first)
        let review = try db.record(card_id: card.id, rating: .good, reviewed_at: now, duration_ms: 200)
        let snapshot = Change(revision: 2, kind: .card, id: card.id, deleted: false, data: .card(card))
        try db.apply(page: .init(items: [snapshot], cursor: 2, until: 2, more: false), restarting: true)
        try db.acknowledge(.init(event_id: review.event.event_id, status: .synced_upstream))
        XCTAssertEqual(try db.card(id: card.id), review.card)
        XCTAssertTrue(try db.pending_events().isEmpty)
    }

    func testHundredReviewsSevenDaysRestartAndLostResponse() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = try SQLiteReviewStore(url: url, device_id: "watch", time_zone_id: "Asia/Shanghai")
        try load(store, count: 100)
        var ids = Set<String>()
        for index in 0..<100 {
            let time = now + Int64(index / 14) * 86_400_000 + Int64(index)*1000
            let batch = try store.queue(deck_ids: ["1"], now: time, limit: 100)
            let card = try XCTUnwrap(batch.cards.first { $0.state.type == 0 })
            let review = try store.record(card_id: card.id, rating: .good, reviewed_at: time, duration_ms: 900)
            XCTAssertEqual(review.event.client_sequence, Int64(index+1))
            XCTAssertEqual(review.card.state.queue, 1)
            XCTAssertTrue(ids.insert(review.event.event_id).inserted)
        }
        XCTAssertEqual(try store.pending_events(limit: 101).count, 100)
        let server = LostReply()
        let first = SyncEngine(store: store, client: server)
        do {
            _ = try await first.synchronize(deckIDs: nil)
            XCTFail("expected lost response")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }
        try store.close()
        let reopened = try SQLiteReviewStore(url: url, device_id: "watch", time_zone_id: "Asia/Shanghai")
        defer { try? reopened.close() }
        let second = SyncEngine(store: reopened, client: server)
        let status = try await second.synchronize(deckIDs: nil)
        XCTAssertEqual(status.counts["synced_upstream"], 100)
        let received = await server.stored
        XCTAssertEqual(received, ids)
        XCTAssertEqual(try reopened.pending_events(limit: 100).count, 0)
        XCTAssertEqual(try reopened.deck_stats(now: now + 7*86_400_000).first?.synced_events, 100)
        XCTAssertEqual(try reopened.cursor(), 101)
        XCTAssertThrowsError(try reopened.undo_last_review())
    }

    func testPageRollbackAndUnsentUndo() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let db = try SQLiteReviewStore(url: url, device_id: "test")
        defer { try? db.close() }
        try load(db, count: 1)
        let card = try XCTUnwrap(db.cards(deck_id: "1").first)
        let page = SyncPage(items: [
            .init(revision: 3, kind: .card, id: card.id, deleted: true, data: nil),
            .init(revision: 4, kind: .card, id: "other", deleted: false, data: .card(card))
        ], cursor: 4, until: 4, more: false)
        XCTAssertThrowsError(try db.apply(page: page))
        XCTAssertEqual(try db.cursor(), 2)
        XCTAssertEqual(try db.card(id: card.id), card)
        _ = try db.record(card_id: card.id, rating: .again, reviewed_at: now, duration_ms: 1000)
        XCTAssertEqual(try db.undo_last_review(), card)
        let result = try db.record(card_id: card.id, rating: .easy, reviewed_at: now+100, duration_ms: 1200)
        XCTAssertEqual(result.event.client_sequence, 1)
        XCTAssertEqual(try db.pending_events().map(\.event_id), [result.event.event_id])
    }

    func testVersionOneMigrationAndIdentity() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let initial = try SQLiteReviewStore(url: url, device_id: "watch")
        try load(initial, count: 1)
        let card = try XCTUnwrap(initial.cards(deck_id: "1").first)
        let review = try initial.record(card_id: card.id, rating: .good, reviewed_at: now, duration_ms: 1300)
        try initial.close()
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &raw), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(raw, """
            DROP INDEX review_events_day_idx;
            ALTER TABLE review_events DROP COLUMN rating;
            ALTER TABLE review_events DROP COLUMN reviewed_at;
            ALTER TABLE review_events DROP COLUMN base_type;
            ALTER TABLE review_events DROP COLUMN duration_ms;
            DELETE FROM schema_migrations WHERE version>1;
            DELETE FROM meta WHERE key='device_id';
            """,nil,nil,nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_close(raw), SQLITE_OK)
        XCTAssertThrowsError(try SQLiteReviewStore(url: url, device_id: "phone"))
        let reopened = try SQLiteReviewStore(url: url, device_id: "watch")
        defer { try? reopened.close() }
        XCTAssertEqual(try reopened.deck_stats(now: now).first?.today_duration_ms, 1300)
        XCTAssertEqual(try reopened.pending_events().first?.event_id, review.event.event_id)
        XCTAssertEqual(try reopened.cursor(), 2)
    }

    func testFailedEventWriteRollsBackAndTombstoneWaitsForAck() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let db = try SQLiteReviewStore(url: url, device_id: "watch")
        defer { try? db.close() }
        try load(db, count: 1)
        let card = try XCTUnwrap(db.cards(deck_id: "1").first)
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &raw), SQLITE_OK)
        defer { sqlite3_close(raw) }
        XCTAssertEqual(sqlite3_exec(raw, "CREATE TRIGGER fault BEFORE INSERT ON review_events BEGIN SELECT RAISE(ABORT,'disk failure'); END",nil,nil,nil), SQLITE_OK)
        XCTAssertThrowsError(try db.record(card_id: card.id, rating: .again, reviewed_at: now, duration_ms: 100))
        XCTAssertEqual(try db.card(id: card.id), card)
        XCTAssertTrue(try db.pending_events().isEmpty)
        XCTAssertEqual(sqlite3_exec(raw,"DROP TRIGGER fault",nil,nil,nil), SQLITE_OK)
        let review = try db.record(card_id: card.id, rating: .good, reviewed_at: now, duration_ms: 200)
        XCTAssertEqual(review.event.client_sequence, 1)
        try db.apply(page: .init(items: [.init(revision: 3, kind: .card, id: card.id, deleted: true, data: nil)],
                                 cursor: 3, until: 3, more: false))
        for state in [AckStatus.accepted, .applied, .accepted] {
            _ = try db.mark_sent(event_ids: [review.event.event_id])
            try db.acknowledge(.init(event_id: review.event.event_id, status: state))
            XCTAssertEqual(try db.pending_events().first?.event_id, review.event.event_id)
            XCTAssertEqual(try db.card(id: card.id), review.card)
        }
        try db.acknowledge(.init(event_id: review.event.event_id, status: .synced_upstream))
        XCTAssertNil(try db.card(id: card.id))
        XCTAssertEqual(try db.deck_stats(now: now).first?.synced_events, 1)
    }

    func testUndoReleasesDeferredServerEdit() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let db = try SQLiteReviewStore(url: url, device_id: "watch")
        defer { try? db.close() }
        try load(db, count: 1)
        var remote = try XCTUnwrap(db.cards(deck_id: "1").first)
        let review = try db.record(card_id: remote.id, rating: .good, reviewed_at: now, duration_ms: 200)
        remote.front = "corrected on another device"
        try db.apply(page: .init(items: [.init(revision: 3, kind: .card, id: remote.id, deleted: false, data: .card(remote))],
                                 cursor: 3, until: 3, more: false))
        XCTAssertEqual(try db.card(id: remote.id), review.card)
        XCTAssertEqual(try db.undo_last_review(), remote)
        XCTAssertEqual(try db.card(id: remote.id), remote)
        XCTAssertTrue(try db.pending_events().isEmpty)
    }

    func testEmptyMediaStartupAndVerifiedCacheLifecycle() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let db = try SQLiteReviewStore(url: url, device_id: "watch")
        XCTAssertTrue(try db.media_manifest().isEmpty)
        let a = Media(id: String(repeating: "a", count: 64), size: 123, name: "z.mp3")
        let b = Media(id: String(repeating: "b", count: 64), size: 456, name: "A.mp3")
        try db.apply(page: .init(items: [
            .init(revision: 1, kind: .media, id: a.id, deleted: false, data: .media(a)),
            .init(revision: 2, kind: .media, id: b.id, deleted: false, data: .media(b))
        ], cursor: 2, until: 2, more: false))
        try db.set_media_local_path(id: b.id, local_path: b.id + ".mp3", verified: true)
        try db.close()
        let reopened = try SQLiteReviewStore(url: url, device_id: "watch")
        defer { try? reopened.close() }
        let refs = try reopened.media_manifest()
        XCTAssertEqual(refs.map(\.id), [b.id, a.id])
        XCTAssertTrue(refs[0].verified)
        try reopened.apply(page: .init(items: [.init(revision: 3, kind: .media, id: b.id, deleted: true, data: nil)],
                                      cursor: 3, until: 3, more: false))
        try reopened.clearMediaReferences()
        try reopened.apply(page: .init(items: [.init(revision: 4, kind: .media, id: b.id, deleted: false, data: .media(b))],
                                      cursor: 4, until: 4, more: false))
        XCTAssertTrue(try reopened.media_manifest().allSatisfy { !$0.verified && $0.local_path == nil })
        XCTAssertEqual(try reopened.cursor(), 4)
    }

    func testDailyQueueCostWithHistory() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let db = try SQLiteReviewStore(url: url, device_id: "watch", time_zone_id: "Asia/Shanghai")
        defer { try? db.close() }
        try load(db, count: 101)
        for (index, card) in try db.cards(deck_id: "1").prefix(100).enumerated() {
            _ = try db.record(card_id: card.id, rating: .good, reviewed_at: now + Int64(index)*1000, duration_ms: 800)
        }
        let start = Date()
        for _ in 0..<50 {
            let queue = try db.queue(deck_ids: ["1"], now: now+110_000, limit: 1)
            XCTAssertEqual(queue.new_remaining, 0)
            XCTAssertTrue(queue.cards.isEmpty)
        }
        print("50 queue queries", Date().timeIntervalSince(start))
        let day = try XCTUnwrap(db.daily_stats(since: now, now: now+110_000).first)
        XCTAssertEqual(day.good, 100)
        XCTAssertEqual(day.duration_ms, 80_000)
    }

    func testMultipleDeckCutoffsInOneQueue() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let db = try SQLiteReviewStore(url: url, device_id: "watch", time_zone_id: "Asia/Shanghai")
        defer { try? db.close() }
        var items = [Change]()
        for (id, hour) in [("1",4), ("2",6)] {
            let config = Config(version: "fixture", fsrs: true, learn: [1,10], new_limit: 1, rollover: hour)
            let deck = Deck(id: id, name: "Deck " + id, config: config)
            items.append(.init(revision: Int64(items.count+1), kind: .deck, id: id, deleted: false, data: .deck(deck)))
            for suffix in ["1","2"] {
                let card = Card(id: id+suffix, note_id: id+suffix, deck_id: id, front: "test", back: "word",
                                state: .init(queue: 0, type: 0), config_version: config.version)
                items.append(.init(revision: Int64(items.count+1), kind: .card, id: card.id, deleted: false, data: .card(card)))
            }
        }
        try db.apply(page: .init(items: items, cursor: 6, until: 6, more: false))
        let before = Int64(ISO8601DateFormatter().date(from: "2026-01-01T19:50:00Z")!.timeIntervalSince1970)*1000
        _ = try db.record(card_id: "11", rating: .easy, reviewed_at: before, duration_ms: 500)
        _ = try db.record(card_id: "21", rating: .easy, reviewed_at: before+1000, duration_ms: 500)
        let queue = try db.queue(deck_ids: ["1","2"], now: before + 20*60*1000)
        XCTAssertEqual(queue.cards.map(\.id), ["12"])
        XCTAssertEqual(queue.new_remaining, 1)
    }

    func testDailyLimitsAndQueuePriority() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let db = try SQLiteReviewStore(url: url, device_id: "watch", time_zone_id: "Asia/Shanghai")
        defer { try? db.close() }
        try load(db, count: 3)
        var deck = try XCTUnwrap(db.decks().first)
        deck.config.new_limit = 1
        try db.apply(page: .init(items: [.init(revision: 5, kind: .deck, id: "1", deleted: false, data: .deck(deck))],
                                 cursor: 5, until: 5, more: false))
        let first = try XCTUnwrap(db.queue(deck_ids: ["1"], now: now).cards.first)
        _ = try db.record(card_id: first.id, rating: .again, reviewed_at: now, duration_ms: 600)
        XCTAssertTrue(try db.queue(deck_ids: ["1"], now: now+1000).cards.isEmpty)
        let tomorrow = try db.queue(deck_ids: ["1"], now: now+86_400_000)
        XCTAssertEqual(tomorrow.new_remaining, 1)
        XCTAssertEqual(tomorrow.cards.map(\.state.queue), [1,0])
    }

    func testTenThousandCardQueue() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let db = try SQLiteReviewStore(url: url, device_id: "test")
        defer { try? db.close() }
        let started = Date()
        try load(db, count: 10_000)
        let indexed = Date()
        let result = try db.queue(deck_ids:["1"], now: now, limit: 10)
        print("10k fixture load", indexed.timeIntervalSince(started), "first queue", Date().timeIntervalSince(indexed))
        XCTAssertEqual(result.cards.count, 10)
        XCTAssertEqual(result.new_remaining, 100)
        XCTAssertEqual(try db.cursor(), 10_001)
        XCTAssertTrue(try db.audioIDs(deckID: "1").isEmpty)
        XCTAssertTrue(try db.unsupportedCounts(deckID: "1").isEmpty)
    }
}
