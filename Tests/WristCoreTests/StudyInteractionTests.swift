import Foundation
import XCTest
@testable import WristCore

final class StudyInteractionTests: XCTestCase {
    func testSwipeIgnoresScrollingBackAndShortDrags() {
        XCTAssertTrue(StudyInteraction.isRevealSwipe(x: -45, y: -8))
        XCTAssertFalse(StudyInteraction.isRevealSwipe(x: 90, y: 0))
        XCTAssertFalse(StudyInteraction.isRevealSwipe(x: -43, y: 0))
        XCTAssertFalse(StudyInteraction.isRevealSwipe(x: -80, y: 40))
        XCTAssertFalse(StudyInteraction.isRevealSwipe(x: -70, y: -120))
    }

    func testOnlyCurrentRevealedPresentationCanRate() {
        var session = StudyInteraction()
        let token = session.presentation
        let outcome = ReviewOutcome(state: .init(queue: 1, type: 1), interval_minutes: 1,
                                    interval_days: 0, scheduler_version: "test")
        let choices = Dictionary(uniqueKeysWithValues: Rating.allCases.map { ($0, outcome) })
        XCTAssertFalse(session.canRate(.easy, for: token))
        XCTAssertFalse(session.reveal([.again: outcome], for: token))
        XCTAssertTrue(session.reveal(choices, for: token))
        XCTAssertFalse(session.reveal(choices, for: token))
        XCTAssertTrue(session.canRate(.easy, for: token))
        session.reset()
        XCTAssertFalse(session.showingAnswer)
        XCTAssertFalse(session.reveal(choices, for: token))
        let next = session.presentation
        XCTAssertTrue(session.reveal(choices, for: next))
        XCTAssertFalse(session.canRate(.easy, for: token))
        XCTAssertTrue(session.canRate(.good, for: next))
    }

    func testOnlyManualConfirmedSyncSignalsSuccess() {
        func signal(_ manual: Bool = true, failed: Bool = false, upstream: Bool = true,
                    pending: Int = 0, conflicts: Int = 0) -> SyncFeedback {
            .result(manual: manual, failed: failed, upstream: upstream, pending: pending, conflicts: conflicts)
        }
        XCTAssertEqual(signal(false), .silent)
        XCTAssertEqual(signal(false, failed: true), .silent)
        XCTAssertEqual(signal(failed: true), .failure)
        XCTAssertEqual(signal(conflicts: 1), .failure)
        XCTAssertEqual(signal(upstream: false), .pending)
        XCTAssertEqual(signal(pending: 2), .pending)
        XCTAssertEqual(signal(), .success)
    }

    func testInvalidPayloadRejectedBeforeFiltering() throws {
        let value = Media(id: "one", size: 12, name: "sample.mp3")
        for item in [
            Change(revision: 1, kind: .media, id: "other", deleted: false, data: .media(value)),
            Change(revision: 1, kind: .media, id: "one", deleted: true, data: .media(value))
        ] {
            let page = SyncPage(items: [item], cursor: 1, until: 1, more: false)
            XCTAssertThrowsError(try BridgeClient.check(page, after: 0, until: 1))
            XCTAssertThrowsError(try JSONDecoder().decode(Change.self, from: JSONEncoder().encode(item)))
        }
    }
}
