import Foundation
import XCTest
@testable import WristCore

final class DifferentialTests: XCTestCase {
    struct Input: Decodable { let state: CardState; let reviewed_at: Int64; let raw: String }
    struct Result: Decodable { let resulting_state: CardState; let native_scheduled_secs: Int64? }
    struct Trial: Decodable {
        let name: String
        let input: Input
        let config: Config
        let expected_by_rating: [String: Result]
    }
    struct Fixture: Decodable { let cases: [Trial] }
    let zone = TimeZone(identifier: "Asia/Shanghai")!

    func testAnki2611() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("fixtures/anki-26.11-fsrs6.json"))
        let fixture = try JSONDecoder().decode(Fixture.self, from: data)
        XCTAssertEqual(fixture.cases.count, 3)
        for trial in fixture.cases {
            let scheduler = try OfflineScheduler(config: trial.config, timeZone: zone)
            let card = Card(id: "1", note_id: "1", deck_id: "1", front: "a", back: "b",
                            state: trial.input.state, config_version: trial.config.version, raw: trial.input.raw)
            for rating in Rating.allCases {
                let label = "\(trial.name) \(rating)"
                let answer = try XCTUnwrap(trial.expected_by_rating[String(rating.rawValue)])
                let a = try scheduler.schedule(card: card, rating: rating, reviewed_at: trial.input.reviewed_at).state
                let b = answer.resulting_state
                XCTAssertEqual([a.type,a.queue,a.step,a.reps,a.lapses], [b.type,b.queue,b.step,b.reps,b.lapses], label)
                XCTAssertEqual(a.last, b.last, label)
                XCTAssertEqual(try XCTUnwrap(a.difficulty), try XCTUnwrap(b.difficulty), accuracy: 0.00051, label)
                XCTAssertEqual(try XCTUnwrap(a.stability), try XCTUnwrap(b.stability), accuracy: 0.000051, label)
                XCTAssertEqual(a.interval, b.interval, label)
                XCTAssertEqual(a.due, b.due, label)
                if let seconds = answer.native_scheduled_secs {
                    XCTAssertEqual(a.due - trial.input.reviewed_at, seconds * 1000, label)
                }
            }
        }
    }

    func testWeightsRetentionAndMaximum() throws {
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("fixtures/anki-26.11-fsrs6.json")
        let data = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: path))
        var config = try XCTUnwrap(data.cases.first?.config)
        config.weights[3] = 12
        let card = Card(id: "1", note_id: "1", deck_id: "1", front: "a", back: "b",
                        state: .init(queue: 0, type: 0), config_version: config.version)
        func easy(_ config: Config) throws -> CardState {
            try OfflineScheduler(config: config, timeZone: zone)
                .schedule(card: card, rating: .easy, reviewed_at: 1_780_000_000_000).state
        }
        let standard = try easy(config)
        XCTAssertEqual(standard.stability, 12)
        config.retention = 0.97
        XCTAssertLessThan(try easy(config).interval, standard.interval)
        config.max_interval = 1
        XCTAssertEqual(try easy(config).interval, 1)
    }

    func testRolloverZonesAndUnsupportedCards() throws {
        var config = Config(version: "fixture", fsrs: true, learn: [1,10], relearn: [10])
        var card = Card(id: "1", note_id: "1", deck_id: "1", front: "a", back: "b",
                        state: .init(queue: 0, type: 0), config_version: "fixture")
        let start = Int64(ISO8601DateFormatter().date(from:"2026-01-01T19:55:00Z")!.timeIntervalSince1970) * 1000
        let local = try OfflineScheduler(config: config, timeZone: zone)
        let utc = try OfflineScheduler(config: config, timeZone: TimeZone(secondsFromGMT: 0)!)
        let a = try local.schedule(card: card, rating: .good, reviewed_at: start)
        let b = try utc.schedule(card: card, rating: .good, reviewed_at: start)
        XCTAssertEqual(a.state.queue, 3)
        XCTAssertEqual(a.state.due, start + 300_000)
        XCTAssertEqual(b.state.queue, 1)
        XCTAssertEqual(b.state.due, start + 600_000)
        card.state.queue = -1
        XCTAssertThrowsError(try local.schedule(card: card, rating: .again, reviewed_at: start))
        config.fsrs = false
        XCTAssertThrowsError(try OfflineScheduler(config: config))
    }
}
