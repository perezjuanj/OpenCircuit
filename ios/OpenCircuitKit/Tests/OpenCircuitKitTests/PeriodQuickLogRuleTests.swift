// PeriodQuickLogRuleTests.swift — synthetic dates only. Pins what the "Log Period" and
// "End Period" shortcuts do to the logged periods, including across a daylight-saving change.

import XCTest
@testable import OpenCircuitKit

final class PeriodQuickLogRuleTests: XCTestCase {

    private var cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/New_York")!
        return c
    }()

    /// 2026-12-16 15:30 local.
    private var now: Date { at(2026, 12, 16, hour: 15, minute: 30) }

    private func at(_ y: Int, _ m: Int, _ d: Int, hour: Int = 0, minute: Int = 0) -> Date {
        cal.date(from: DateComponents(year: y, month: m, day: d, hour: hour, minute: minute))!
    }

    private func day(_ offset: Int, from base: Date? = nil) -> Date {
        cal.date(byAdding: .day, value: offset, to: cal.startOfDay(for: base ?? now))!
    }

    private func entry(_ startOffset: Int, _ endOffset: Int? = nil) -> CyclePredictor.PeriodEntry {
        CyclePredictor.PeriodEntry(start: day(startOffset), end: endOffset.map { day($0) })
    }

    // MARK: Log Period

    func testNoHistoryStartsAnOpenPeriodToday() {
        XCTAssertEqual(PeriodQuickLogRule.logDecision(now: now, entries: [], calendar: cal),
                       .start(day: day(0)))
    }

    func testTheStartIsTheStartOfToday() {
        guard case .start(let d) = PeriodQuickLogRule.logDecision(now: now, entries: [], calendar: cal)
        else { return XCTFail() }
        XCTAssertEqual(d, cal.startOfDay(for: now))
    }

    func testAnOpenPeriodInProgressIsAlreadyLogged() {
        let e = entry(-3)
        XCTAssertEqual(PeriodQuickLogRule.logDecision(now: now, entries: [e], calendar: cal),
                       .alreadyLogged(start: e.start))
    }

    func testAPeriodStartedTodayIsAlreadyLogged() {
        let e = entry(0)
        XCTAssertEqual(PeriodQuickLogRule.logDecision(now: now, entries: [e], calendar: cal),
                       .alreadyLogged(start: e.start))
    }

    func testAClosedPeriodWhoseEndIsTodayOrLaterIsAlreadyLogged() {
        for endOffset in [0, 2] {
            let e = entry(-2, endOffset)
            XCTAssertEqual(PeriodQuickLogRule.logDecision(now: now, entries: [e], calendar: cal),
                           .alreadyLogged(start: e.start), "end offset \(endOffset)")
        }
    }

    func testAPeriodThatEndedYesterdayIsExtendedNotDuplicated() {
        let e = entry(-4, -1)
        XCTAssertEqual(PeriodQuickLogRule.logDecision(now: now, entries: [e], calendar: cal),
                       .extend(start: e.start, toDay: day(0)))
    }

    func testAPeriodThatEndedTwoDaysAgoStartsANewOne() {
        XCTAssertEqual(PeriodQuickLogRule.logDecision(now: now, entries: [entry(-5, -2)], calendar: cal),
                       .start(day: day(0)))
    }

    /// An open period's coverage stops at the auto-extension cap. The day after the cap continues
    /// it (the user is saying it is still going); any later day is a new period.
    func testAnOpenPeriodPastItsCap() {
        let cap = CyclePredictor.maxAutoExtendPeriodDays
        let lastCovered = entry(-cap)   // started cap days ago: covered day 1…cap ended yesterday
        XCTAssertEqual(PeriodQuickLogRule.logDecision(now: now, entries: [lastCovered], calendar: cal),
                       .extend(start: lastCovered.start, toDay: day(0)))

        let forgotten = entry(-(cap + 10))
        XCTAssertEqual(PeriodQuickLogRule.logDecision(now: now, entries: [forgotten], calendar: cal),
                       .start(day: day(0)))

        let stillInCap = entry(-(cap - 1))
        XCTAssertEqual(PeriodQuickLogRule.logDecision(now: now, entries: [stillInCap], calendar: cal),
                       .alreadyLogged(start: stillInCap.start))
    }

    func testOnlyTheNewestPeriodIsConsideredForExtension() {
        let older = entry(-30, -26)
        let newest = entry(-5, -1)
        XCTAssertEqual(PeriodQuickLogRule.logDecision(now: now, entries: [newest, older], calendar: cal),
                       .extend(start: newest.start, toDay: day(0)))
    }

    func testAFuturePeriodIsIgnored() {
        XCTAssertEqual(PeriodQuickLogRule.logDecision(now: now, entries: [entry(3)], calendar: cal),
                       .start(day: day(0)))
    }

    func testLateEveningAndJustAfterMidnightUseTheLocalDay() {
        let lateEvening = at(2026, 12, 16, hour: 23, minute: 59)
        let afterMidnight = at(2026, 12, 17, hour: 0, minute: 1)
        XCTAssertEqual(PeriodQuickLogRule.logDecision(now: lateEvening, entries: [], calendar: cal),
                       .start(day: at(2026, 12, 16)))
        // The period started on the 16th is still open on the 17th: already logged.
        XCTAssertEqual(PeriodQuickLogRule.logDecision(
            now: afterMidnight,
            entries: [CyclePredictor.PeriodEntry(start: at(2026, 12, 16))], calendar: cal),
            .alreadyLogged(start: at(2026, 12, 16)))
    }

    /// The spring-forward day is 23 h long; the yesterday comparison is by calendar day.
    func testExtendAcrossADaylightSavingChange() {
        let dstNow = at(2026, 3, 9, hour: 9)   // the day after spring forward (2026-03-08)
        let e = CyclePredictor.PeriodEntry(start: at(2026, 3, 5), end: at(2026, 3, 8))
        XCTAssertEqual(PeriodQuickLogRule.logDecision(now: dstNow, entries: [e], calendar: cal),
                       .extend(start: e.start, toDay: at(2026, 3, 9)))
    }

    // MARK: End Period

    func testEndsAnOpenPeriodToday() {
        let e = entry(-4)
        XCTAssertEqual(PeriodQuickLogRule.endDecision(now: now, entries: [e], calendar: cal),
                       .end(start: e.start, onDay: day(0)))
    }

    func testEndsAPeriodStartedToday() {
        let e = entry(0)
        XCTAssertEqual(PeriodQuickLogRule.endDecision(now: now, entries: [e], calendar: cal),
                       .end(start: e.start, onDay: day(0)))
    }

    func testEndsOnTheCapDayButNotAfter() {
        let cap = CyclePredictor.maxAutoExtendPeriodDays
        let onCapDay = entry(-(cap - 1))
        XCTAssertEqual(PeriodQuickLogRule.endDecision(now: now, entries: [onCapDay], calendar: cal),
                       .end(start: onCapDay.start, onDay: day(0)))
        let pastCap = entry(-cap)
        XCTAssertEqual(PeriodQuickLogRule.endDecision(now: now, entries: [pastCap], calendar: cal),
                       .openTooLong(start: pastCap.start))
    }

    func testShortensAPeriodWhoseLoggedEndIsStillAhead() {
        let e = entry(-2, 3)
        XCTAssertEqual(PeriodQuickLogRule.endDecision(now: now, entries: [e], calendar: cal),
                       .end(start: e.start, onDay: day(0)))
    }

    func testAPeriodEndingTodayIsAlreadyEnded() {
        let e = entry(-3, 0)
        XCTAssertEqual(PeriodQuickLogRule.endDecision(now: now, entries: [e], calendar: cal),
                       .alreadyEnded(start: e.start))
    }

    func testNothingToEnd() {
        XCTAssertEqual(PeriodQuickLogRule.endDecision(now: now, entries: [], calendar: cal), .nothingToEnd)
        XCTAssertEqual(PeriodQuickLogRule.endDecision(now: now, entries: [entry(-6, -2)], calendar: cal),
                       .nothingToEnd)
        XCTAssertEqual(PeriodQuickLogRule.endDecision(now: now, entries: [entry(2)], calendar: cal),
                       .nothingToEnd)
    }

    func testEndPicksTheNewestPeriod() {
        let older = entry(-30)            // forgotten, still open
        let newest = entry(-2)
        XCTAssertEqual(PeriodQuickLogRule.endDecision(now: now, entries: [older, newest], calendar: cal),
                       .end(start: newest.start, onDay: day(0)))
    }
}
