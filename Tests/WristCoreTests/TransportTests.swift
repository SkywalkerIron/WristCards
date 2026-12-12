import XCTest
import Foundation
@testable import WristCore

private struct MovementFeed: BridgeTransport {
    let pageValue: SyncPage
    func upload(_ events: [ReviewEvent]) async throws -> [Ack] { throw BridgeError.badResponse }
    func sync() async throws -> BridgeStatus {
        .init(version: "test", anki_version: "26.11", upstream: false,
              write_enabled: false, counts: [:], error: nil)
    }
    func page(bootstrap: Bool, after: Int64, until: Int64?) async throws -> SyncPage { pageValue }
}

final class TransportTests: XCTestCase {
    func testMoveOutOfSelectedDeckInOnePage() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let db = try SQLiteReviewStore(url: file, device_id: "watch")
        defer { try? db.close() }
        let deck = Deck(id: "1", name: "Chosen", config: .init(version: "test", fsrs: true))
        try db.apply(page: .init(items: [.init(revision: 1, kind: .deck, id: "1", deleted: false, data: .deck(deck))],
                                 cursor: 1, until: 1, more: false))
        let card = Card(id: "42", note_id: "43", deck_id: "1", front: "q", back: "a",
                        state: .init(queue: 0, type: 0), config_version: "test")
        var moved = card
        moved.deck_id = "2"
        let feed = MovementFeed(pageValue: .init(items: [
            .init(revision: 2, kind: .card, id: "42", deleted: false, data: .card(card)),
            .init(revision: 3, kind: .card, id: "42", deleted: false, data: .card(moved))
        ], cursor: 3, until: 3, more: false))
        _ = try await SyncEngine(store: db, client: feed).synchronize(deckIDs: ["1"])
        XCTAssertNil(try db.card(id: "42"))
        XCTAssertEqual(try db.cursor(), 3)
    }

    func testNoUnexplainedRevisionGapsOnWire() {
        XCTAssertThrowsError(try BridgeClient.check(.init(items: [], cursor: 11, until: 11, more: false),
                                                    after: 10, until: 11))
        let last = Change(revision: 12, kind: .card, id: "42", deleted: true, data: nil)
        let sparse = SyncPage(items: [last], cursor: 12, until: 12, more: false)
        XCTAssertThrowsError(try BridgeClient.check(sparse, after: 10, until: 12))
        XCTAssertNoThrow(try BridgeClient.check(sparse, after: 10, until: 12, bootstrap: true))
        XCTAssertThrowsError(try BridgeClient.check(.init(items: [last], cursor: 12, until: 13, more: false),
                                                    after: 10, until: 13))
    }
    func testRejectsUnsafeOrigins() {
        for value in ["http://example.org","https://user@example.org","https://example.org/?x=1","bad"] {
            XCTAssertThrowsError(try BridgeClient(server: value))
        }
        XCTAssertNoThrow(try BridgeClient(server: "https://example.org/wrist/"))
    }

    func testSnapshotBoundaryAndProgress() throws {
        try BridgeClient.check(.init(items: [], cursor: 10, until: 10, more: false), after: 10, until: 10)
        XCTAssertThrowsError(try BridgeClient.check(.init(items: [], cursor: 11, until: 12, more: true), after: 11, until: 12))
        XCTAssertThrowsError(try BridgeClient.check(.init(items: [], cursor: 11, until: 11, more: false), after: 10, until: 10))
        let change = Change(revision: 5, kind: .card, id: "42", deleted: true, data: nil)
        XCTAssertThrowsError(try BridgeClient.check(.init(items: [change,change], cursor: 5, until: 5, more: false), after: 1, until: 5))
    }
}
