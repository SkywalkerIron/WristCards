import CSQLite
import Foundation
import XCTest
@testable import WristCore

/// Regression tests for defects that shipped in 0.2.1. Each test fails against
/// the original code; the doc comment records the failure mode it pins down.
final class RegressionTests: XCTestCase {
    private let zone = TimeZone(identifier: "Asia/Shanghai")!

    private func config(weights: [Double], fsrs: Bool = true) -> Config {
        Config(version: "v1", fsrs: fsrs, weights: weights, retention: 0.9, max_interval: 36500,
               learn: [1, 10], relearn: [10], new_limit: 20, review_limit: 200, rollover: 4)
    }

    private func card(state: CardState, configVersion: String = "v1") -> Card {
        Card(id: "1", note_id: "1", deck_id: "1", front: "a", back: "b",
             state: state, config_version: configVersion, raw: "{}")
    }

    private var reviewState: CardState {
        CardState(queue: 2, type: 2, step: 0, due: 1_700_000_000_000, last: 1_699_000_000_000,
                  interval: 10, reps: 5, lapses: 0, difficulty: 5, stability: 12)
    }

    /// 0.2.1 rejected any weight count other than 0/19/21 inside `validate()`,
    /// which `Store.apply` calls inside the page transaction. A deck with 17
    /// weights therefore rolled back the whole page, the cursor never advanced,
    /// and sync stalled forever. Validation must accept anything representable;
    /// only `supportsOfflineStudy` may reject an unsupported scheduler.
    func testUnsupportedWeightCountIsStorableButNotStudiable() throws {
        let seventeen = config(weights: Array(repeating: 0.5, count: 17))
        XCTAssertNoThrow(try seventeen.validate(), "storing a deck must never fail on weight count")
        XCTAssertFalse(seventeen.hasSupportedWeights)
        XCTAssertFalse(seventeen.supportsOfflineStudy)
        XCTAssertThrowsError(try OfflineScheduler(config: seventeen, timeZone: zone)) { error in
            XCTAssertEqual(error as? SchedulerError, .unsupportedWeights(17))
        }

        // The supported shapes still work end to end.
        for weights in [[], Array(repeating: 0.5, count: 19), Array(repeating: 0.5, count: 21)] {
            let good = config(weights: weights)
            XCTAssertNoThrow(try good.validate())
            XCTAssertTrue(good.hasSupportedWeights)
            XCTAssertNoThrow(try OfflineScheduler(config: good, timeZone: zone))
        }
    }

    /// Non-finite weights and an out-of-range retention are genuinely
    /// unrepresentable, so those must still be rejected.
    func testUnrepresentableConfigIsStillRejected() {
        XCTAssertThrowsError(try config(weights: [.nan]).validate())
        XCTAssertThrowsError(try config(weights: [.infinity]).validate())
        var bad = config(weights: [])
        bad.retention = 1.5
        XCTAssertThrowsError(try bad.validate())
        bad.retention = 0
        XCTAssertThrowsError(try bad.validate())
    }

    /// An SM-2 deck is storable and simply not offline-studiable.
    func testSm2DeckIsStorable() throws {
        let sm2 = config(weights: [], fsrs: false)
        XCTAssertNoThrow(try sm2.validate())
        XCTAssertFalse(sm2.supportsOfflineStudy)
        XCTAssertThrowsError(try OfflineScheduler(config: sm2, timeZone: zone))
    }

    /// `release_stale_in_flight` must reclaim abandoned batches: a lost reply
    /// leaves events marked in flight, and without reclaiming them they are
    /// never re-sent and stay stuck forever.
    func testStaleInFlightReclaimsAbandonedBatches() throws {
        let store = try makeStore("stale")
        let deck = Deck(id: "1", name: "D", config: config(weights: []))
        let state = CardState(queue: 0, type: 0, step: 0, due: 0, last: nil, interval: 0,
                              reps: 0, lapses: 0, difficulty: nil, stability: nil)
        let card = card(state: state)
        try store.apply(page: SyncPage(
            items: [Change(revision: 1, kind: .deck, id: "1", deleted: false, data: .deck(deck)),
                    Change(revision: 2, kind: .card, id: "1", deleted: false, data: .card(card))],
            cursor: 2, until: 2, more: false))
        _ = try store.record(card_id: "1", rating: .good, reviewed_at: 1_700_000_000_000, duration_ms: 500)
        let events = try store.pending_events(limit: 10)
        XCTAssertEqual(events.count, 1)
        // Simulate a lost reply: the batch is marked in flight and never acked.
        _ = try store.mark_sent(event_ids: events.map(\.event_id))
        XCTAssertEqual(try store.pending_events(limit: 10).count, 0,
                       "an in-flight batch is not re-sent until it is reclaimed")
        XCTAssertEqual(try store.release_stale_in_flight(before: Int64.max), 1,
                       "the abandoned batch must be reclaimed")
        XCTAssertEqual(try store.pending_events(limit: 10).count, 1,
                       "and then re-sent")
    }

    /// The `config_version` backfill used `json_extract` directly into a
    /// NOT NULL column. Malformed JSON raised and a missing key produced NULL,
    /// and either one made the whole database unopenable on upgrade.
    func testConfigVersionBackfillToleratesBrokenJson() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("wristcards-backfill-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("db.sqlite")

        // Build a pre-0.2.1 shaped database by hand, then let the store migrate.
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path.path, &handle), SQLITE_OK)
        let ddl = """
            CREATE TABLE cards(id TEXT PRIMARY KEY, note_id TEXT, deck_id TEXT, queue INTEGER,
                type INTEGER, step INTEGER, due INTEGER, last INTEGER, interval INTEGER,
                reps INTEGER, lapses INTEGER, difficulty REAL, stability REAL,
                front TEXT, back TEXT, audio TEXT, deleted INTEGER NOT NULL DEFAULT 0,
                card_json TEXT NOT NULL, unsupported TEXT);
            INSERT INTO cards(id,card_json,front,back,audio,queue,type,step,due,interval,reps,lapses)
                VALUES('ok','{"config_version":"v9"}','a','b','[]',0,0,0,0,0,0,0);
            INSERT INTO cards(id,card_json,front,back,audio,queue,type,step,due,interval,reps,lapses)
                VALUES('broken','{not json','a','b','[]',0,0,0,0,0,0,0);
            INSERT INTO cards(id,card_json,front,back,audio,queue,type,step,due,interval,reps,lapses)
                VALUES('missing','{"other":1}','a','b','[]',0,0,0,0,0,0,0);
            """
        XCTAssertEqual(sqlite3_exec(handle, ddl, nil, nil, nil), SQLITE_OK)
        sqlite3_close(handle)
        handle = nil

        // Opening must succeed and every row must end up with a usable value.
        XCTAssertNoThrow(try SQLiteReviewStore(url: path, device_id: "test", time_zone_id: "Asia/Shanghai"))

        var check: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path.path, &check), SQLITE_OK)
        defer { sqlite3_close(check) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(check, "SELECT id,config_version FROM cards ORDER BY id",
                                           -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        var seen: [String: String] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            seen[String(cString: sqlite3_column_text(statement, 0))] =
                String(cString: sqlite3_column_text(statement, 1))
        }
        XCTAssertEqual(seen["ok"], "v9")
        XCTAssertEqual(seen["broken"], "")
        XCTAssertEqual(seen["missing"], "")
    }

    /// The queue-budget query joined `review_history` on a per-deck cutoff,
    /// which cannot use an index, so every card cost a full history scan.
    /// Behaviour must be unchanged by the added sargable lower bound.
    func testDailyBudgetIsZeroOnAnEmptyDeck() throws {
        let store = try makeStore("budget")
        let deck = Deck(id: "1", name: "D", config: config(weights: []))
        let page = SyncPage(items: [Change(revision: 1, kind: .deck, id: "1", deleted: false,
                                           data: .deck(deck))],
                            cursor: 1, until: 1, more: false)
        try store.apply(page: page)
        let queue = try store.queue(deck_ids: ["1"], now: 1_700_000_000_000, limit: 10)
        XCTAssertEqual(queue.new_remaining, 0)
        XCTAssertEqual(queue.review_remaining, 0)
        XCTAssertTrue(queue.cards.isEmpty)
    }

    private func makeStore(_ label: String) throws -> SQLiteReviewStore {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("wristcards-\(label)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return try SQLiteReviewStore(url: dir.appendingPathComponent("db.sqlite"),
                                     device_id: "test", time_zone_id: "Asia/Shanghai")
    }
}
