import XCTest
@testable import OpenCircuitKit

/// #482 (decision 120): the sleep-vitals exemption's density rule (120a), the stale-remnant backstop's
/// report (120c), and the `sleep-veto` breadcrumb (120d). Synthetic, in the past.
final class HRGateVetoRulesTests: XCTestCase {

    private let base = Date(timeIntervalSince1970: 1_739_250_000)   // a fixed instant in 2025

    private func minute(_ m: Double) -> Date { base.addingTimeInterval(m * 60) }

    /// `perWindow` sleep-vitals epochs in each of the listed 30-min windows of a block starting at `base`.
    private func vitals(perWindow: Int, inWindows windows: [Int]) -> [Date] {
        windows.flatMap { w in (0 ..< perWindow).map { minute(Double(w * 30) + 2 + Double($0) * 5) } }
    }

    // MARK: 120a density rule

    func testDensityNeedsTheMinimumInEnoughWindows() {
        let start = minute(0), end = minute(120)   // four 30-min windows
        let need = ActivityPeriod.hrGateVitalsMinPerWindow
        XCTAssertTrue(ActivityPeriod.sleepVitalsAreDense(from: start, to: end, vitals(perWindow: need, inWindows: [0, 1, 2, 3])),
                      "the minimum in every window is dense")
        XCTAssertFalse(ActivityPeriod.sleepVitalsAreDense(from: start, to: end, vitals(perWindow: need - 1, inWindows: [0, 1, 2, 3])),
                       "one fewer per window is not")
        XCTAssertTrue(ActivityPeriod.sleepVitalsAreDense(from: start, to: end, vitals(perWindow: need, inWindows: [0, 1, 3])),
                      "three of four windows (75 %) is dense")
        XCTAssertFalse(ActivityPeriod.sleepVitalsAreDense(from: start, to: end, vitals(perWindow: need, inWindows: [0, 3])),
                       "two of four windows is not")
        XCTAssertFalse(ActivityPeriod.sleepVitalsAreDense(from: start, to: end, [minute(60)]),
                       "one sleep-vitals epoch never exempts a block")
        XCTAssertFalse(ActivityPeriod.sleepVitalsAreDense(from: start, to: end, []), "no sleep vitals")
    }

    /// The exemption's knobs are its own: the ring's 300 s cadence in a 30-min window, at half the
    /// cadence, over 75 % of windows. Changing the sleep-vitals rescue's knobs must not move them.
    func testExemptionConstantsAreTheirOwn() {
        XCTAssertEqual(ActivityPeriod.hrGateVitalsWindow, 30 * 60)
        XCTAssertEqual(ActivityPeriod.hrGateVitalsMinPerWindow, 3)
        XCTAssertEqual(ActivityPeriod.hrGateVitalsCoverage, 0.75)
        XCTAssertEqual(ActivityPeriod.hrFloorMinLevelRepeats, 3)
    }

    /// An elevated-HR still block (two blocks split by a hole, the higher one judged against the lower
    /// one's floor), with `blockVitals` inside the elevated block.
    private func gated(blockVitals: [Date]) -> (periods: [ActivityPeriod], vetoes: [SleepVeto]) {
        func every5(_ a: Int, _ b: Int) -> [Date] { stride(from: a, to: b, by: 5).map { minute(Double($0)) } }
        let motion = (every5(0, 125) + every5(185, 485)).map { MotionSample(time: $0, movement: 1) }
        let hr = every5(0, 125).map { HeartRateSample(time: $0, bpm: 95) }
            + every5(185, 485).map { HeartRateSample(time: $0, bpm: 60) }
        return ActivityPeriod.detectFromMotionReportingVetoes(motion, temperatureSamples: [], heartRateSamples: hr,
                                                               sleepVitalTimes: blockVitals)
    }
    private func isSleep(_ m: Double, _ periods: [ActivityPeriod]) -> Bool {
        periods.contains { $0.activity == .sleep && $0.start <= minute(m) && $0.end >= minute(m) }
    }

    func testDenseSleepVitalsKeepAnHRFlaggedBlockAndSparseOnesDoNot() {
        let need = ActivityPeriod.hrGateVitalsMinPerWindow
        let kept = gated(blockVitals: vitals(perWindow: need, inWindows: [0, 1, 2, 3]))
        XCTAssertTrue(isSleep(60, kept.periods), "dense sleep vitals: the ring measured sleep, the gate keeps it")
        XCTAssertEqual(kept.vetoes.map(\.kept), [true])
        XCTAssertEqual(kept.vetoes.first?.gate, .hr)
        XCTAssertEqual(kept.vetoes.first?.vitals, need * 4)

        let flipped = gated(blockVitals: vitals(perWindow: need - 1, inWindows: [0, 1, 2, 3]))
        XCTAssertFalse(isSleep(60, flipped.periods), "below the density bound the gate still flips")
        XCTAssertEqual(flipped.vetoes.map(\.kept), [false])

        let none = gated(blockVitals: [])
        XCTAssertFalse(isSleep(60, none.periods), "no sleep vitals: the gate as before")
        XCTAssertTrue(isSleep(300, none.periods), "the low-HR block is never judged")
        XCTAssertEqual(ActivityPeriod.detectFromMotion(
            (stride(from: 0, to: 125, by: 5).map { minute(Double($0)) }
                + stride(from: 185, to: 485, by: 5).map { minute(Double($0)) }).map { MotionSample(time: $0, movement: 1) },
            temperatureSamples: [],
            heartRateSamples: stride(from: 0, to: 125, by: 5).map { HeartRateSample(time: minute(Double($0)), bpm: 95) }
                + stride(from: 185, to: 485, by: 5).map { HeartRateSample(time: minute(Double($0)), bpm: 60) }),
                       none.periods, "the reporting path returns detectFromMotion's periods")
    }

    // MARK: 120c laterSleepVitalsNight

    func testLaterSleepVitalsNightNeedsAnOvernightDenseRun() {
        let cal = Calendar.current
        let day = cal.date(from: DateComponents(year: 2025, month: 2, day: 11))!
        let evening = cal.date(bySettingHour: 22, minute: 0, second: 0, of: day)!
        let cadence = (0 ..< 96).map { evening.addingTimeInterval(Double($0) * 300) }   // 8 h at 300 s
        XCTAssertNotNil(BulkSleep.laterSleepVitalsNight(after: day, in: cadence), "an overnight cadence run")
        XCTAssertNil(BulkSleep.laterSleepVitalsNight(after: evening.addingTimeInterval(9 * 3600), in: cadence),
                     "nothing after `after`")
        let sparse = (0 ..< 16).map { evening.addingTimeInterval(Double($0) * 1800) }   // one per 30 min
        XCTAssertNil(BulkSleep.laterSleepVitalsNight(after: day, in: sparse), "a sparse run is not dense")
        let noon = cal.date(bySettingHour: 11, minute: 0, second: 0, of: day)!
        let daytime = (0 ..< 36).map { noon.addingTimeInterval(Double($0) * 300) }       // 3 h midday
        XCTAssertNil(BulkSleep.laterSleepVitalsNight(after: day, in: daytime), "a daytime run is not a night")
    }

    // MARK: 120d breadcrumb

    private func veto(_ gate: SleepVeto.Gate, _ start: Date, _ end: Date, vitals: Int = 84, kept: Bool) -> SleepVeto {
        SleepVeto(gate: gate, start: start, end: end, vitals: vitals, kept: kept)
    }
    private let utc = TimeZone(identifier: "UTC")!
    private func utcTime(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utc
        return cal.date(from: DateComponents(year: 2025, month: 2, day: day, hour: hour, minute: minute))!
    }

    func testBreadcrumbLinesCarryCountsAndClockTimesOnly() {
        let scope = BulkSleep.NightScope(records: [], vetoes: [
            veto(.hr, utcTime(10, 19), utcTime(10, 20, 30), vitals: 0, kept: false),   // evening only: no line
            veto(.hr, utcTime(10, 23), utcTime(11, 6, 30), kept: true),
        ], declinedRemnantStart: utcTime(10, 3, 30))
        let lines = SleepVetoBreadcrumb.lines(for: scope, timeZone: utc)
        XCTAssertEqual(lines.map(\.detail), ["gate=hr block=23:00-06:30 vitals=84 kept=yes",
                                             "remnant declined start=03:30"])

        let wear = BulkSleep.NightScope(records: [], vetoes: [veto(.wear, utcTime(11, 1), utcTime(11, 5), vitals: 40, kept: false)],
                                        declinedRemnantStart: nil)
        XCTAssertEqual(SleepVetoBreadcrumb.lines(for: wear, timeZone: utc).map(\.detail),
                       ["gate=wear block=01:00-05:00 vitals=40 kept=no"])
        XCTAssertTrue(SleepVetoBreadcrumb.lines(for: BulkSleep.NightScope(records: [], vetoes: [], declinedRemnantStart: nil),
                                                timeZone: utc).isEmpty, "nothing judged: no line")
    }

    func testSmallHoursOverlap() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utc
        XCTAssertTrue(SleepVetoBreadcrumb.overlapsSmallHours(start: utcTime(10, 22), end: utcTime(11, 0, 30), calendar: cal))
        XCTAssertTrue(SleepVetoBreadcrumb.overlapsSmallHours(start: utcTime(11, 5), end: utcTime(11, 9), calendar: cal))
        XCTAssertFalse(SleepVetoBreadcrumb.overlapsSmallHours(start: utcTime(10, 19), end: utcTime(10, 23, 59), calendar: cal))
        XCTAssertFalse(SleepVetoBreadcrumb.overlapsSmallHours(start: utcTime(11, 6), end: utcTime(11, 12), calendar: cal))
    }

    func testBudgetRecordsANightOnceAndCapsTheWindow() {
        var budget = SleepVetoBreadcrumb.Budget()
        let t0 = utcTime(11, 7)
        func line(_ start: Date, _ end: Date, kept: Bool = false) -> SleepVetoBreadcrumb.Line {
            SleepVetoBreadcrumb.lines(for: BulkSleep.NightScope(records: [], vetoes: [veto(.hr, start, end, kept: kept)],
                                                                declinedRemnantStart: nil), timeZone: utc)[0]
        }
        XCTAssertTrue(budget.admit(line(utcTime(10, 23), utcTime(11, 6)), now: t0))
        XCTAssertFalse(budget.admit(line(utcTime(10, 23), utcTime(11, 7)), now: t0.addingTimeInterval(900)),
                       "the same night re-staged as it grows: no new line")
        XCTAssertTrue(budget.admit(line(utcTime(10, 23), utcTime(11, 7), kept: true), now: t0.addingTimeInterval(1800)),
                      "the verdict changed: a new line")
        // Alternate keys so dedupe never blocks: only the window cap can.
        var admitted = 2
        for k in 0 ..< 20 where budget.admit(line(utcTime(10, 23, k + 1), utcTime(11, 7)), now: t0.addingTimeInterval(3600)) {
            admitted += 1
        }
        XCTAssertEqual(admitted, SleepVetoBreadcrumb.Budget.linesPerWindow, "at most the window's budget")
        XCTAssertTrue(budget.admit(line(utcTime(11, 23), utcTime(12, 6)), now: t0.addingTimeInterval(SleepVetoBreadcrumb.Budget.window + 1)),
                      "a new window starts a new budget")
    }

    // MARK: 120c/120d through latestNight

    private func record(at date: Date, hr: Int, hrv: Int, motion: [UInt8], tag: UInt8) -> BulkRecord {
        let counter = UInt32(Int(date.timeIntervalSince1970) - Command.syncEpoch)
        var b = [UInt8](repeating: 0, count: BulkRecord.length)
        b[0] = UInt8((counter >> 24) & 0xff); b[1] = UInt8((counter >> 16) & 0xff)
        b[2] = UInt8((counter >> 8) & 0xff);  b[3] = UInt8(counter & 0xff)
        b[4] = UInt8(hr); b[5] = UInt8(hrv); b[6] = 5; b[7] = hrv > 0 ? 16 : 0; b[8] = tag
        for k in 0 ..< 5 { b[10 + k] = motion[k] }
        if tag == 0x12 { b[15] = 9; b[16] = 9 }
        return BulkRecord(b)!
    }
    private func local(_ dayOffset: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        let cal = Calendar.current
        let d = cal.date(byAdding: .day, value: dayOffset, to: cal.date(from: DateComponents(year: 2025, month: 2, day: 11))!)!
        return cal.date(bySettingHour: hour, minute: minute, second: 0, of: d)!
    }
    private func night(_ from: Date, _ to: Date, hr: Int) -> [BulkRecord] {
        stride(from: 0, to: to.timeIntervalSince(from), by: 150).enumerated().map { i, s in
            record(at: from.addingTimeInterval(s), hr: hr + i % 5 - 2, hrv: i % 2 == 0 ? 40 + i % 10 : 0,
                   motion: [1, 1, 1, 1, 1], tag: 96)
        }
    }
    private func day(_ from: Date, _ to: Date) -> [BulkRecord] {
        stride(from: 0, to: to.timeIntervalSince(from), by: 150).enumerated().map { i, s in
            let m: UInt8 = i % 8 < 3 ? UInt8(30 + (i * 7) % 90) : UInt8(2 + (i * 3) % 6)
            return record(at: from.addingTimeInterval(s), hr: 85 + i % 5, hrv: 0, motion: [m, m / 2 + 1, m, 2, m], tag: 0x12)
        }
    }
    private func union(freshHR: Int) -> [BulkRecord] {
        night(local(0, 3, 30), local(0, 7, 30), hr: 50) + day(local(0, 7, 30), local(0, 21))
            + night(local(0, 21), local(1, 9, 30), hr: freshHR) + day(local(1, 9, 30), local(1, 9, 45))
    }

    func testLatestNightReportsTheKeptHRVeto() {
        let scope = BulkSleep.latestNight(from: union(freshHR: 80))
        XCTAssertNil(scope.declinedRemnantStart)
        XCTAssertEqual(scope.records, BulkSleep.latestNightRecords(from: union(freshHR: 80)))
        let lines = SleepVetoBreadcrumb.lines(for: scope, timeZone: .current)
        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(lines.first?.detail.hasPrefix("gate=hr block=") ?? false, lines.first?.detail ?? "no line")
        XCTAssertTrue(lines.first?.detail.hasSuffix("kept=yes") ?? false, lines.first?.detail ?? "no line")
    }

    func testLatestNightReportsTheDeclinedRemnantAndTheWearVeto() {
        func temps(_ from: Date, _ to: Date, _ c: Double) -> [TemperatureSample] {
            stride(from: 0, to: to.timeIntervalSince(from), by: 600).map { TemperatureSample(time: from.addingTimeInterval($0), celsius: c) }
        }
        let scope = BulkSleep.latestNight(from: union(freshHR: 52),
                                          temperatures: temps(local(0, 3, 30), local(0, 7, 30), 34)
                                              + temps(local(0, 21), local(1, 9, 30), 22))
        XCTAssertTrue(scope.records.isEmpty, "a declined remnant stages nothing")
        XCTAssertEqual(scope.declinedRemnantStart, local(0, 3, 30))
        let details = SleepVetoBreadcrumb.lines(for: scope, timeZone: .current).map(\.detail)
        XCTAssertEqual(details.count, 2, "\(details)")
        XCTAssertTrue(details.first?.hasPrefix("gate=wear block=") ?? false, "\(details)")
        XCTAssertTrue(details.first?.hasSuffix("kept=no") ?? false, "\(details)")
        XCTAssertEqual(details.last, "remnant declined start=03:30")
    }

    /// Decision 120i(4): with the backstop switched off (the sleep-edit recompute), the same union
    /// scopes to the remnant exactly as master did, instead of to nothing.
    func testSwitchingTheBackstopOffScopesAsBeforeIt() {
        func temps(_ from: Date, _ to: Date, _ c: Double) -> [TemperatureSample] {
            stride(from: 0, to: to.timeIntervalSince(from), by: 600).map { TemperatureSample(time: from.addingTimeInterval($0), celsius: c) }
        }
        let u = union(freshHR: 52)
        let t = temps(local(0, 3, 30), local(0, 7, 30), 34) + temps(local(0, 21), local(1, 9, 30), 22)
        XCTAssertTrue(BulkSleep.latestNightRecords(from: u, temperatures: t).isEmpty, "the backstop declines")
        let off = BulkSleep.latestNight(from: u, temperatures: t, declinesStaleRemnant: false)
        XCTAssertNil(off.declinedRemnantStart)
        let times = off.records.map { $0.date() }
        XCTAssertFalse(times.isEmpty, "switched off, the remnant is scoped as before")
        XCTAssertLessThanOrEqual(times.min() ?? .distantFuture, local(0, 3, 30))
        XCTAssertLessThanOrEqual(times.max() ?? .distantFuture, local(0, 8, 30), "the remnant's night only")
    }
}
