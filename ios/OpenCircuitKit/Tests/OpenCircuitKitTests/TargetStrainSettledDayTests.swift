import XCTest
@testable import OpenCircuitKit

// Suggested strain range, round b (#463, decision 115h). SYNTHETIC values only.
//   - Day keys and day windows are Gregorian dates in the caller's time zone, whatever calendar the phone
//     is set to: Hebrew (an Elul date), Islamic (Umm al-Qura), Persian and Buddhist (a 29 February).
//   - Today's typical day is settled once yesterday is in the history, kept for the rest of the day, and
//     before that the state waits for yesterday.
final class TargetStrainSettledDayTests: XCTestCase {

    private let iso = ISO8601DateFormatter()
    private let phoneCalendars: [Calendar.Identifier] = [.gregorian, .hebrew, .islamicUmmAlQura, .persian, .buddhist, .japanese]

    private func calendar(_ id: Calendar.Identifier, _ zone: String) -> Calendar {
        var c = Calendar(identifier: id)
        c.timeZone = TimeZone(identifier: zone)!
        return c
    }

    private func gregorianKey(_ date: Date, _ zone: String) -> String {
        let c = calendar(.gregorian, zone).dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
    }

    // MARK: Any phone calendar

    func testEveryPhoneCalendarKeysTheGregorianDateAndItsOwnDay() {
        let now = iso.date(from: "2026-12-15T09:00:00Z")!
        for id in phoneCalendars {
            let cal = calendar(id, "Europe/Madrid")
            let key = TargetStrain.dayKey(now, calendar: cal)
            XCTAssertEqual(key, "2026-12-15", "\(id)")
            XCTAssertEqual(TargetStrain.interval(of: key, calendar: cal)?.start, cal.startOfDay(for: now), "\(id)")
        }
    }

    func testEveryPhoneCalendarBackfillsTwentyNineDistinctRealDaysOnce() {
        let now = iso.date(from: "2026-12-15T09:00:00Z")!
        for id in phoneCalendars {
            let cal = calendar(id, "Europe/Madrid")
            let pending = TargetStrain.pendingDays(storedKeys: [], now: now, calendar: cal, newestReadingAt: now)
            let real = (1...29).map { cal.date(byAdding: .day, value: -$0, to: cal.startOfDay(for: now))! }.reversed()
            XCTAssertEqual(pending.map(\.window.start), Array(real), "\(id)")
            XCTAssertEqual(Set(pending.map(\.key)).count, 29, "\(id)")
            for p in pending {
                XCTAssertEqual(p.key, gregorianKey(p.window.start, "Europe/Madrid"), "\(id)")
                XCTAssertEqual(TargetStrain.interval(of: p.key, calendar: cal), p.window, "\(id) key \(p.key) must parse")
            }
            // Stored, nothing is planned again.
            XCTAssertTrue(TargetStrain.pendingDays(storedKeys: Set(pending.map(\.key)), now: now, calendar: cal,
                                                   newestReadingAt: now).isEmpty, "\(id)")
        }
    }

    func testTheWindowIsFourteenDistinctRealDaysOnEveryPhoneCalendar() {
        let now = iso.date(from: "2026-12-15T09:00:00Z")!
        for id in phoneCalendars {
            let cal = calendar(id, "Europe/Madrid")
            let pending = TargetStrain.pendingDays(storedKeys: [], now: now, calendar: cal, newestReadingAt: now)
            var h: [String: Double] = [:]
            for p in pending { h[p.key] = 10 }
            let todayKey = TargetStrain.dayKey(now, calendar: cal)
            let window = TargetStrain.keys(before: todayKey, count: 14)
            XCTAssertEqual(Set(window).count, 14, "\(id)")
            XCTAssertEqual(TargetStrain.typical(history: h, todayKey: todayKey).days, 14, "\(id)")
        }
    }

    func testABuddhistPhoneKeepsTheLeapDayInTheWindow() {
        let cal = calendar(.buddhist, "Asia/Bangkok")
        let now = iso.date(from: "2028-03-02T05:00:00Z")!                       // 2 Mar 2028, noon in Bangkok
        let todayKey = TargetStrain.dayKey(now, calendar: cal)
        let leap = TargetStrain.dayKey(iso.date(from: "2028-02-29T05:00:00Z")!, calendar: cal)
        XCTAssertEqual(todayKey, "2028-03-02")
        XCTAssertEqual(leap, "2028-02-29")
        XCTAssertEqual(TargetStrain.keys(before: todayKey, count: 3), ["2028-03-01", "2028-02-29", "2028-02-28"])
        XCTAssertEqual(TargetStrain.interval(of: leap, calendar: cal)?.duration, 24 * 3600)
    }

    func testAHebrewPhoneInElulGetsItsRangeFromAFullHistory() {
        let cal = calendar(.hebrew, "Asia/Jerusalem")
        let now = iso.date(from: "2026-09-01T09:00:00Z")!                       // 19 Elul 5786
        let month = DateFormatter()
        month.calendar = cal
        month.timeZone = cal.timeZone
        month.locale = Locale(identifier: "en_US_POSIX")
        month.dateFormat = "MMMM"
        XCTAssertEqual(month.string(from: now), "Elul")
        let pending = TargetStrain.pendingDays(storedKeys: [], now: now, calendar: cal, newestReadingAt: now)
        XCTAssertEqual(pending.count, 29)
        var h: [String: Double] = [:]
        for p in pending { h[p.key] = 10 }
        let todayKey = TargetStrain.dayKey(now, calendar: cal)
        XCTAssertEqual(todayKey, "2026-09-01")
        let state = TargetStrain.state(history: h, todayKey: todayKey, recovery: .init(sleepScore: 85, overnightStress: 33))
        XCTAssertEqual(state, .range(.init(low: 9, high: 11, typical: 10, tier: .good, days: 14)))
    }

    // MARK: Settled for the day

    private let good = WellnessBalance.Input(sleepScore: 85, overnightStress: 33)

    private func scored(_ n: Int, value: Double = 10, before today: String = "2026-12-15", skippingYesterday: Bool = false) -> [String: Double] {
        var h: [String: Double] = [:]
        for (i, k) in TargetStrain.keys(before: today, count: n).enumerated() where !(skippingYesterday && i == 0) {
            h[k] = value
        }
        return h
    }

    func testTodayWaitsUntilYesterdayIsInTheHistory() {
        let h = scored(14, skippingYesterday: true)                          // 13 days, yesterday not yet
        let basis = TargetStrain.basis(scored: h, storedKeys: Set(h.keys), todayKey: "2026-12-15", saved: nil)
        XCTAssertEqual(basis, .waitingForYesterday(have: 13))
        XCTAssertEqual(TargetStrain.state(basis: basis, recovery: good), .waitingForYesterday)
        // Six days and no yesterday could become seven: wait, never a "6 of 7" that turns into a range.
        let six = scored(7, skippingYesterday: true)
        XCTAssertEqual(TargetStrain.state(basis: TargetStrain.basis(scored: six, storedKeys: Set(six.keys),
                                                                    todayKey: "2026-12-15", saved: nil), recovery: good),
                       .waitingForYesterday)
        // Three days can't reach seven even with yesterday: say how many it has.
        let three = scored(4, skippingYesterday: true)
        XCTAssertEqual(TargetStrain.state(basis: TargetStrain.basis(scored: three, storedKeys: Set(three.keys),
                                                                    todayKey: "2026-12-15", saved: nil), recovery: good),
                       .needsDays(have: 3, need: 7))
    }

    func testAnUnscoredYesterdayCountsAsIn() {
        let h = scored(14, skippingYesterday: true)
        let stored = Set(h.keys).union(["2026-12-14"])                       // stored with no strain
        let basis = TargetStrain.basis(scored: h, storedKeys: stored, todayKey: "2026-12-15", saved: nil)
        XCTAssertEqual(basis, .settled(.init(day: "2026-12-15", value: 10, days: 13)))
        XCTAssertEqual(TargetStrain.state(basis: basis, recovery: good),
                       .range(.init(low: 9, high: 11, typical: 10, tier: .good, days: 13)))
    }

    func testTheSavedTypicalDayIsKeptAllDay() {
        let saved = TargetStrain.Typical(day: "2026-12-15", value: 9, days: 12)
        // The history has since changed (any reason): today keeps what it settled on.
        let h = scored(14, value: 15)
        XCTAssertEqual(TargetStrain.basis(scored: h, storedKeys: Set(h.keys), todayKey: "2026-12-15", saved: saved),
                       .settled(saved))
        // A saved day that isn't today is not reused.
        XCTAssertEqual(TargetStrain.basis(scored: h, storedKeys: Set(h.keys), todayKey: "2026-12-16", saved: saved),
                       .waitingForYesterday(have: 13))
    }

    func testASettledBasisFollowsTheRule() {
        XCTAssertEqual(TargetStrain.state(basis: .settled(.init(day: "2026-12-15", value: 10, days: 6)), recovery: good),
                       .needsDays(have: 6, need: 7))
        XCTAssertEqual(TargetStrain.state(basis: .settled(.init(day: "2026-12-15", value: nil, days: 0)), recovery: good),
                       .needsDays(have: 0, need: 7))
        XCTAssertEqual(TargetStrain.state(basis: .settled(.init(day: "2026-12-15", value: 10, days: 7)), recovery: nil),
                       .waitingForRecovery)
        XCTAssertEqual(TargetStrain.state(basis: .settled(.init(day: "2026-12-15", value: 10, days: 7)),
                                          recovery: .init(sleepScore: 80, activityScore: 100)),
                       .range(.init(low: 9, high: 11, typical: 10, tier: .good, days: 7)))
    }
}
