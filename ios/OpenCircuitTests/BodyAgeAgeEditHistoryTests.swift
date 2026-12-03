import XCTest
import OpenCircuitKit
@testable import OpenCircuit

/// Decision 105g on a real stored history: after a birthday or an age edit, the next load back-fills the
/// retained days with the new age. Those stored days keep their entries (only rhr/pa/sex decide a
/// recompute), so the shown number still moves at most 12% of the gap. SYNTHETIC values.
final class BodyAgeAgeEditHistoryTests: XCTestCase {

    private let cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()
    private var day0: Date { cal.date(from: DateComponents(year: 2025, month: 6, day: 30))! }
    private func day(_ n: Int) -> Date { cal.date(byAdding: .day, value: n, to: day0)! }

    private func entry(_ n: Int, raw: Double, shown: Double, age: Int) -> BodyAgeHistoryEntry {
        BodyAgeHistoryEntry(date: day(n), rawEstimate: raw, shown: shown, rhr: 55, pa: 3.75, sex: .male, age: age)
    }
    private func computed(_ n: Int, raw: Double, age: Int) -> BodyAgeComputedDay {
        BodyAgeComputedDay(date: day(n), result: .init(rawEstimate: raw, rhr: 55, pa: 3.75), sex: .male, age: age)
    }

    /// 90 stored days at age 40 with the number settled at 38; the next load computes the 30 retained days
    /// (today included, which is new) at `newAge`, whose raw estimate is shifted by exactly the age change.
    private func afterAgeChange(to newAge: Int) -> (merged: [BodyAgeHistoryEntry], gap: Double) {
        let stored = (-90...(-1)).map { entry($0, raw: 38, shown: 38, age: 40) }
        let newRaw = 38.0 + Double(newAge - 40)
        let merged = BodyAgeHistory.merging(stored, computed: (-29...0).map { computed($0, raw: newRaw, age: newAge) })
        return (merged, newRaw - 38)
    }

    func testABirthdayMovesTheNumberAtMostTwelvePercentOfTheGapInOneLoad() {
        let r = afterAgeChange(to: 41)
        XCTAssertLessThanOrEqual(abs(r.merged.last!.shown - 38), 0.12 * abs(r.gap) + 1e-9)
    }

    func testAnAgeEditMovesTheNumberAtMostTwelvePercentOfTheGapInOneLoad() {
        let r = afterAgeChange(to: 45)
        XCTAssertLessThanOrEqual(abs(r.merged.last!.shown - 38), 0.12 * abs(r.gap) + 1e-9)
    }

    func testAnAgeChangeAloneDoesNotRewriteTheStoredDays() {
        let r = afterAgeChange(to: 45)
        XCTAssertEqual(r.merged.filter { $0.age == 45 }.count, 1, "only the new day carries the new age")
        XCTAssertTrue(r.merged.dropLast().allSatisfy { $0.shown == 38 }, "the chart's past is not redrawn")
    }
}
