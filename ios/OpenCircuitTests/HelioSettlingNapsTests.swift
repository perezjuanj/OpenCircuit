import XCTest
import OpenCircuitKit
import ZeppKit
@testable import OpenCircuit

// Decision 129: the settling naps' pure rules (`HelioSettlingNaps`). The path through a strap sync is in `StrapNapHeartRateTests`. Every time here is synthetic.

final class HelioSettlingNapsTests: XCTestCase {
    private typealias Rule = HelioSettlingNaps
    private let now = Date(timeIntervalSince1970: 1_790_000_000)
    private func ago(_ from: Double, _ to: Double) -> DateInterval {
        DateInterval(start: now.addingTimeInterval(-from * 60), end: now.addingTimeInterval(-to * 60))
    }

    func testTheWindowsSurviveARoundTripAndRubbishReadsAsNone() {
        XCTAssertEqual(Rule.decode(Rule.encode([ago(90, 30), ago(20, 5)])), [ago(90, 30), ago(20, 5)])
        XCTAssertEqual(Rule.decode(Data()), [])
        XCTAssertEqual(Rule.decode(Data("nonsense".utf8)), [])
        XCTAssertEqual(Rule.decode(Data("[[5],[9,3],[1,2,3]]".utf8)), [])
    }

    func testAScreenShowsLiveWindowsNoSavedNapOverlapsLatestFirst() {
        let data = Rule.encode([ago(200, 120), ago(90, 30), ago(600, 361)])
        XCTAssertEqual(Rule.shown(data, stored: [], now: now), [ago(90, 30), ago(200, 120)], "over 6 h old: not shown")
        XCTAssertEqual(Rule.shown(data, stored: [ago(35, 25)], now: now), [ago(200, 120)], "saved: never twice")
        XCTAssertEqual(Rule.shown(data, stored: [ago(30, 10)], now: now).count, 2, "only touching")
        XCTAssertEqual(Rule.shown(data, stored: [], now: now.addingTimeInterval(-86_400)), [], "a clock set back")
    }

    func testASyncDropsWhatItCouldJudgeAndKeepsWhatItCouldNot() {
        func minutes(_ span: DateInterval) -> Set<Date> {
            Set(stride(from: 0, to: span.duration, by: 60).map { span.start.addingTimeInterval($0) })
        }
        let old = ago(120, 40)
        XCTAssertEqual(Rule.merged(kept: [old], found: [], read: minutes(ago(300, 0)), now: now), [], "read whole, not found: gone")
        XCTAssertEqual(Rule.merged(kept: [old], found: [], read: [], now: now), [old], "nothing read")
        XCTAssertEqual(Rule.merged(kept: [old], found: [], read: minutes(ago(300, 60)), now: now), [old], "read up to its middle")
        XCTAssertEqual(Rule.merged(kept: [old], found: [], read: minutes(ago(100, 0)), now: now), [old], "read from its middle")
        XCTAssertEqual(Rule.merged(kept: [old], found: [], read: minutes(ago(300, 90)).union(minutes(ago(70, 0))), now: now), [old],
                       "a round in its middle failed")
        XCTAssertEqual(Rule.merged(kept: [old], found: [ago(120, 30)], read: [], now: now), [ago(120, 30)], "grew")
        XCTAssertEqual(Rule.merged(kept: [ago(700, 361)], found: [], read: [], now: now), [], "expired")
    }

    /// The reset keeps it: it is what a sync found, not a gate on when one runs.
    @MainActor
    func testTheResetKeepsTheSettlingNaps() {
        XCTAssertFalse(SyncStateReset.clearedKeys.contains(Rule.key))
        XCTAssertFalse(SyncStateReset.staleOnlyKeys.contains(Rule.key))
    }
}
