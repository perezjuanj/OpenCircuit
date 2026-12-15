import XCTest
@testable import OpenCircuitKit

// Suggested strain range (#463, decision 115). SYNTHETIC values only. Pins the typical day (median of
// the 14 complete days before today, 7 needed), the tier offsets and clamp, the settled tier (today's
// activity never moves it), the zone-free day keys and the back-fill plan.
final class TargetStrainTests: XCTestCase {

    private let today = "2026-12-15"

    /// `values[i]` is the strain of the day `i + 1` days before `today`; nil leaves the day out.
    private func history(_ values: [Double?], before key: String = "2026-12-15") -> [String: Double] {
        let keys = TargetStrain.keys(before: key, count: values.count)
        var out: [String: Double] = [:]
        for (k, v) in zip(keys, values) { if let v { out[k] = v } }
        return out
    }

    // Recovery inputs whose tier is known (WellnessBalance weights 0.40 sleep / 0.25 recovery).
    private let excellent = WellnessBalance.Input(sleepScore: 95, overnightStress: 15)   // 97
    private let good = WellnessBalance.Input(sleepScore: 70, overnightStress: 50)        // 64
    private let low = WellnessBalance.Input(sleepScore: 40)                               // 40

    private func tz(_ id: String) -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: id)!
        return c
    }

    // MARK: Typical day

    func testTypicalIsTheMedianNotTheMean() {
        // One hard day must not drag the typical day up: median 8, mean 9.71.
        let h = history([8, 8, 8, 8, 8, 8, 20])
        let t = TargetStrain.typical(history: h, todayKey: today)
        XCTAssertEqual(t.value, 8)
        XCTAssertEqual(t.days, 7)
        XCTAssertEqual(TargetStrain.median([1, 3, 10, 4]), 3.5)
        XCTAssertNil(TargetStrain.median([]))
    }

    func testOnlyTheFourteenDaysBeforeTodayCount() {
        var h = history(Array(repeating: 10, count: 14))
        h[today] = 21                                         // today's own strain: never counted
        h["2026-11-30"] = 0                                   // the 15th day back: outside the window
        let t = TargetStrain.typical(history: h, todayKey: today)
        XCTAssertEqual(t.days, 14)
        XCTAssertEqual(t.value, 10)
    }

    func testTodaysOwnStrainNeverCounts() {
        // Six past days plus today would be seven: still not enough.
        var h = history([10, 10, 10, 10, 10, 10])
        h[today] = 10
        XCTAssertEqual(TargetStrain.state(history: h, todayKey: today, recovery: good),
                       .needsDays(have: 6, need: 7))
        XCTAssertFalse(TargetStrain.keys(before: today, count: 14).contains(today))
    }

    func testFewerThanSevenDaysIsNeedsDays() {
        for n in 0..<7 {
            let h = history(Array(repeating: 9, count: n))
            XCTAssertEqual(TargetStrain.state(history: h, todayKey: today, recovery: excellent),
                           .needsDays(have: n, need: 7), "\(n) days")
        }
        // Gaps don't count: 10 days in the window, 4 of them unscored.
        let gappy = history([9, nil, 9, nil, 9, nil, 9, nil, 9, 9])
        XCTAssertEqual(TargetStrain.state(history: gappy, todayKey: today, recovery: excellent),
                       .needsDays(have: 6, need: 7))
        if case .range = TargetStrain.state(history: history(Array(repeating: 9, count: 7)), todayKey: today,
                                            recovery: excellent) {} else { XCTFail("7 days give a range") }
    }

    func testNoRecoveryWaits() {
        let h = history(Array(repeating: 9, count: 10))
        XCTAssertEqual(TargetStrain.state(history: h, todayKey: today, recovery: nil), .waitingForRecovery)
        // No sleep score: Recovery has no anchor, so there is no tier either.
        XCTAssertEqual(TargetStrain.state(history: h, todayKey: today,
                                          recovery: .init(overnightStress: 20)), .waitingForRecovery)
    }

    // MARK: Range

    func testTierOffsets() {
        let h = history(Array(repeating: 11, count: 14))
        XCTAssertEqual(TargetStrain.state(history: h, todayKey: today, recovery: excellent),
                       .range(.init(low: 11, high: 13, typical: 11, tier: .excellent, days: 14)))
        XCTAssertEqual(TargetStrain.state(history: h, todayKey: today, recovery: good),
                       .range(.init(low: 10, high: 12, typical: 11, tier: .good, days: 14)))
        XCTAssertEqual(TargetStrain.state(history: h, todayKey: today, recovery: low),
                       .range(.init(low: 8, high: 10, typical: 11, tier: .needsImprovement, days: 14)))
    }

    func testClampKeepsTheScaleAndOrder() {
        let top = TargetStrain.range(typical: 20.5, tier: .excellent, days: 7)
        XCTAssertEqual(top.low, 20.5)
        XCTAssertEqual(top.high, 21)
        let bottom = TargetStrain.range(typical: 0.5, tier: .needsImprovement, days: 7)
        XCTAssertEqual(bottom.low, 0)
        XCTAssertEqual(bottom.high, 0)
        XCTAssertLessThanOrEqual(bottom.low, bottom.high)
    }

    func testPositionUsesTheShownDecimal() {
        let r = TargetStrain.range(typical: 10.5, tier: .good, days: 7)   // 9.5…11.5
        XCTAssertEqual(r.position(of: 9.46), .within)                       // shows 9.5
        XCTAssertEqual(r.position(of: 9.4), .below)
        XCTAssertEqual(r.position(of: 11.54), .within)                      // shows 11.5
        XCTAssertEqual(r.position(of: 11.56), .above)
        XCTAssertEqual(r.position(of: 11.0), .within)
    }

    // MARK: Settled for the day

    func testTodaysActivityNeverMovesTheTier() {
        // Sleep 80 alone is Good; with a full activity score the renormalised composite would be 85,
        // Excellent. The range must not follow.
        let h = history(Array(repeating: 10, count: 14))
        let morning = TargetStrain.state(history: h, todayKey: today, recovery: .init(sleepScore: 80))
        for activity in stride(from: 0, through: 100, by: 10) {
            let later = TargetStrain.state(history: h, todayKey: today,
                                           recovery: .init(sleepScore: 80, activityScore: activity))
            XCTAssertEqual(later, morning, "activity \(activity)")
        }
        XCTAssertEqual(TargetStrain.settledTier(.init(sleepScore: 80, activityScore: 100)), .good)
        XCTAssertEqual(WellnessBalance.score(.init(sleepScore: 80, activityScore: 100))?.tier, .excellent)
    }

    // MARK: Day keys

    func testDayKeyIsTheRecordedCalendarsDate() {
        let instant = Date(timeIntervalSince1970: 1_797_372_000)   // 2026-12-15 22:00 UTC
        XCTAssertEqual(TargetStrain.dayKey(instant, calendar: tz("UTC")), "2026-12-15")
        XCTAssertEqual(TargetStrain.dayKey(instant, calendar: tz("Asia/Tokyo")), "2026-12-16")
        XCTAssertEqual(TargetStrain.dayKey(instant, calendar: tz("America/Los_Angeles")), "2026-12-15")
    }

    func testKeyArithmeticCrossesMonthsYearsAndLeapDays() {
        XCTAssertEqual(TargetStrain.keys(before: "2027-01-02", count: 3), ["2027-01-01", "2026-12-31", "2026-12-30"])
        XCTAssertEqual(TargetStrain.keys(before: "2028-03-01", count: 2), ["2028-02-29", "2028-02-28"])
        XCTAssertEqual(TargetStrain.keys(before: "not-a-key", count: 3), [])
    }

    func testKeysDoNotDependOnTheZone() {
        // The same history read under any zone counts the same days.
        let h = history(Array(repeating: 12, count: 9))
        let saved = NSTimeZone.default
        defer { NSTimeZone.default = saved }
        for id in ["UTC", "Pacific/Kiritimati", "Pacific/Pago_Pago", "America/New_York", "Asia/Kolkata"] {
            NSTimeZone.default = TimeZone(identifier: id)!
            XCTAssertEqual(TargetStrain.keys(before: today, count: 14).first, "2026-12-14", id)
            XCTAssertEqual(TargetStrain.typical(history: h, todayKey: today).days, 9, id)
        }
    }

    func testDSTDayIntervals() {
        let ny = tz("America/New_York")
        XCTAssertEqual(TargetStrain.interval(of: "2026-03-08", calendar: ny)?.duration, 23 * 3600)
        XCTAssertEqual(TargetStrain.interval(of: "2026-11-01", calendar: ny)?.duration, 25 * 3600)
        XCTAssertEqual(TargetStrain.interval(of: "2026-11-02", calendar: ny)?.duration, 24 * 3600)
        let spring = TargetStrain.interval(of: "2026-03-08", calendar: ny)!
        XCTAssertEqual(TargetStrain.dayKey(spring.start, calendar: ny), "2026-03-08")
        XCTAssertEqual(TargetStrain.dayKey(spring.end, calendar: ny), "2026-03-09")
    }

    // MARK: Back-fill plan

    func testPendingDaysAreMissingAndCompleteOnly() {
        let cal = tz("Europe/Madrid")
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 15, hour: 9))!
        let yesterdayEvening = cal.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: 21))!
        // Readings stop yesterday evening: yesterday isn't complete yet.
        var pending = TargetStrain.pendingDays(storedKeys: [], now: now, calendar: cal,
                                               newestReadingAt: yesterdayEvening, backfillDays: 5)
        XCTAssertEqual(pending.map(\.key), ["2026-12-10", "2026-12-11", "2026-12-12", "2026-12-13"])
        // After a sync past midnight it is; stored days are never planned again.
        pending = TargetStrain.pendingDays(storedKeys: ["2026-12-11", "2026-12-12"], now: now, calendar: cal,
                                           newestReadingAt: now, backfillDays: 5)
        XCTAssertEqual(pending.map(\.key), ["2026-12-10", "2026-12-13", "2026-12-14"])
        XCTAssertEqual(pending.last?.window.start, cal.date(from: DateComponents(year: 2026, month: 12, day: 14)))
        XCTAssertTrue(TargetStrain.pendingDays(storedKeys: [], now: now, calendar: cal, newestReadingAt: nil).isEmpty)
        XCTAssertFalse(TargetStrain.pendingDays(storedKeys: [], now: now, calendar: cal, newestReadingAt: now)
            .contains { $0.key == "2026-12-15" })
        XCTAssertEqual(TargetStrain.pendingDays(storedKeys: [], now: now, calendar: cal, newestReadingAt: now).count, 29)
    }
}
