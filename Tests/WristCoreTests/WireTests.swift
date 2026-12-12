import Foundation
import XCTest
@testable import WristCore

final class WireTests: XCTestCase {
    private struct Payload: Encodable { let events: [ReviewEvent] }
    func testAnkiSyntheticExchange() throws {
        guard let base = ProcessInfo.processInfo.environment["WRIST_WIRE_LAB"] else {
            throw XCTSkip("Requires a fresh backend/wire_check.py prepare fixture")
        }
        let root = URL(fileURLWithPath: base, isDirectory: true)
        let data = try Data(contentsOf: root.appendingPathComponent("page.json"))
        let page = try JSONDecoder().decode(SyncPage.self, from: data)
        let time = try XCTUnwrap(Int64(String(contentsOf: root.appendingPathComponent("time.txt"), encoding: .utf8)))
        let store = try SQLiteReviewStore(url: root.appendingPathComponent("watch.sqlite"),
                                          device_id: "swift-test", time_zone_id: "Asia/Shanghai")
        defer { try? store.close() }
        try store.apply(page: page)
        let cards = try store.cards(deck_id: "1")
        XCTAssertEqual(cards.count, 4)
        for (index, rating) in Rating.allCases.enumerated() {
            let result = try store.record(card_id: cards[index].id, rating: rating,
                                          reviewed_at: time + Int64(index*1000), duration_ms: 1500)
            print("Native bridge input", rating, result.card.state)
        }
        _ = try store.record(card_id: cards[0].id, rating: .good,
                             reviewed_at: time + 65_000, duration_ms: 1100)
        let outbox = try store.pending_events()
        XCTAssertEqual(outbox.count, 5)
        try JSONEncoder().encode(Payload(events: outbox)).write(to: root.appendingPathComponent("events.json"),
                                                                options: .withoutOverwriting)
    }
}
