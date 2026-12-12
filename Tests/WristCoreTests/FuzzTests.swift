import XCTest
@testable import WristCore

final class FuzzTests: XCTestCase {
    func testOfficialNewEasyRangeRequiresAnIndependentMemoryState() throws {
        let config = Config(version: "test", fsrs: true)
        for day in 1...14 {
            let raw = "{\"native_new_easy_days\":\(day)}"
            XCTAssertEqual(NewCardFuzz.days(raw: raw, stability: 8.2956, config: config),
                           (6...10).contains(day) ? day : nil)
            XCTAssertNil(NewCardFuzz.days(raw: raw, stability: .nan, config: config))
        }
        XCTAssertNil(NewCardFuzz.days(raw: "{}", stability: 8.2956, config: config))
    }
}
