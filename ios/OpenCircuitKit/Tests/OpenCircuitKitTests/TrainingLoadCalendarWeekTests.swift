import XCTest
@testable import OpenCircuitKit

// The calendar-week load comparison behind "Your week" (#427, decision 106b). The rolling
// `weeklyTrend` keeps its own tests, unchanged. Synthetic loads, past dates.

final class TrainingLoadCalendarWeekTests: XCTestCase {

    private let weekStart = Date(timeIntervalSince1970: 1_748_815_200)   // a past midnight
    private var week: DateInterval { DateInterval(start: weekStart, duration: 7 * 86_400) }
    private var previous: DateInterval { DateInterval(start: weekStart.addingTimeInterval(-7 * 86_400), duration: 7 * 86_400) }

    private func load(_ dayOffset: Double, _ value: Double?) -> TrainingLoad.DatedLoad {
        .init(end: weekStart.addingTimeInterval(dayOffset * 86_400), load: value)
    }

    func testSumsEachCalendarWeekSeparately() {
        let r = TrainingLoad.calendarWeekLoad([load(0.5, 100), load(3, 50), load(-2, 60), load(-6.5, 20)],
                                              week: week, previousWeek: previous)
        XCTAssertEqual(r.thisWeek, 150)
        XCTAssertEqual(r.previousWeek, 80)
        XCTAssertEqual(r.scoredPreviousWeek, 2)
        XCTAssertEqual(try XCTUnwrap(r.ratio), 150.0 / 80.0, accuracy: 1e-9)
    }

    func testWeeksAreHalfOpenAtTheBoundaryMidnight() {
        // Ending exactly at this week's start belongs to this week, not the one before; ending exactly
        // at its end belongs to neither.
        let r = TrainingLoad.calendarWeekLoad([load(0, 40), load(7, 90)], week: week, previousWeek: previous)
        XCTAssertEqual(r.thisWeek, 40)
        XCTAssertEqual(r.previousWeek, 0)
    }

    func testNotARollingWindow() {
        // Six days before this week's end is inside the rolling 7 days of `weeklyTrend` from the week's
        // end, but a workout 8 days before it is in the previous calendar week, not this one.
        let r = TrainingLoad.calendarWeekLoad([load(-1, 70)], week: week, previousWeek: previous)
        XCTAssertEqual(r.thisWeek, 0)
        XCTAssertEqual(r.previousWeek, 70)
    }

    func testUnscoredWorkoutsAreCountedNotSummed() {
        let r = TrainingLoad.calendarWeekLoad([load(1, nil), load(2, 30), load(-3, nil)], week: week, previousWeek: previous)
        XCTAssertEqual(r.thisWeek, 30)
        XCTAssertEqual(r.unscoredThisWeek, 1)
        XCTAssertEqual(r.scoredPreviousWeek, 0)
        XCTAssertNil(r.ratio, "no load the week before: no ratio")
    }
}
