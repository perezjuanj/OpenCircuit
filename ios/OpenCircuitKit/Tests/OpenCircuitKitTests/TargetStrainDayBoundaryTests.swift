import XCTest
@testable import OpenCircuitKit

// Suggested strain range, round e (#463, decision 115k): the reviewer's round-d Kit probe, ported. SYNTHETIC values.
//   - History day windows tile time, also in zones whose DST change skips or repeats midnight (the day starts
//     at 01:00): each day ends where the next begins, so no reading counts in two days.
//   - Another day's basis is never a range, and a saved tier never crosses into another day.
final class TargetStrainDayBoundaryTests: XCTestCase {

    private let iso = ISO8601DateFormatter()
    private let good = WellnessBalance.Input(sleepScore: 85, overnightStress: 33)

    private func calendar(_ id: Calendar.Identifier, _ zone: String) -> Calendar {
        var c = Calendar(identifier: id)
        c.timeZone = TimeZone(identifier: zone)!
        return c
    }

    /// `days` consecutive keys from `from`: each window ends exactly where the next one starts.
    private func assertDaysTile(_ zone: String, from: String, days: Int, phone: Calendar.Identifier = .gregorian,
                                file: StaticString = #filePath, line: UInt = #line) {
        let c = calendar(phone, zone)
        var keys = [from]
        while keys.count < days { keys.append(next(keys.last!)) }
        for (a, b) in zip(keys, keys.dropFirst()) {
            guard let ia = TargetStrain.interval(of: a, calendar: c), let ib = TargetStrain.interval(of: b, calendar: c) else {
                return XCTFail("\(zone): \(a) or \(b) has no window", file: file, line: line)
            }
            XCTAssertEqual(ia.end, ib.start, "\(zone): \(a) ends \(iso.string(from: ia.end)) but \(b) starts \(iso.string(from: ib.start))",
                           file: file, line: line)
            XCTAssertEqual(TargetStrain.dayKey(ia.start, calendar: c), a, file: file, line: line)
            XCTAssertEqual(TargetStrain.dayKey(ia.end.addingTimeInterval(-1), calendar: c), a, file: file, line: line)
        }
    }

    /// The key after `key` (date-only).
    private func next(_ key: String) -> String {
        var g = Calendar(identifier: .gregorian)
        g.timeZone = TimeZone(identifier: "UTC")!
        let f = DateFormatter()
        f.calendar = g; f.timeZone = g.timeZone; f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"
        return f.string(from: g.date(byAdding: .day, value: 1, to: f.date(from: key)!)!)
    }

    func testSantiagoSpringForwardAtMidnightTiles() { assertDaysTile("America/Santiago", from: "2026-09-04", days: 5) }
    func testSantiagoFallBackTiles() { assertDaysTile("America/Santiago", from: "2026-04-03", days: 4) }
    func testBeirutSpringForwardAtMidnightTiles() { assertDaysTile("Asia/Beirut", from: "2027-03-26", days: 4) }
    func testHavanaFallBackAtMidnightTiles() { assertDaysTile("America/Havana", from: "2027-11-05", days: 4) }
    func testMadridDSTWeekTiles() { assertDaysTile("Europe/Madrid", from: "2026-03-27", days: 4) }
    func testSantiagoOnAPersianPhoneTiles() { assertDaysTile("America/Santiago", from: "2026-09-04", days: 5, phone: .persian) }

    func testTheSantiagoSpringForwardDayIsTwentyThreeHoursFromOneAM() {
        let day = TargetStrain.interval(of: "2026-09-06", calendar: calendar(.gregorian, "America/Santiago"))
        XCTAssertEqual(day?.duration, 23 * 3600)
        XCTAssertEqual(day?.end, iso.date(from: "2026-09-07T03:00:00Z"))   // midnight on 7 Sep, -03
    }

    /// A reading at 00:30 local on 7 Sep (the night after Santiago's spring-forward day) is in one back-fill window.
    func testAReadingAfterTheSpringForwardDayIsInOneBackfillWindow() {
        let c = calendar(.gregorian, "America/Santiago")
        let now = iso.date(from: "2026-09-10T15:00:00Z")!
        let pending = TargetStrain.pendingDays(storedKeys: [], now: now, calendar: c, newestReadingAt: now)
        let reading = iso.date(from: "2026-09-07T03:30:00Z")!
        XCTAssertEqual(pending.filter { $0.window.contains(reading) }.map(\.key), ["2026-09-07"])
        for (a, b) in zip(pending, pending.dropFirst()) { XCTAssertEqual(a.window.end, b.window.start, "\(a.key) → \(b.key)") }
    }

    func testAnotherDaysBasisIsNeverARange() {
        for n in [0, 3, 6, 7, 14] {
            for day in ["2026-12-15", "2026-12-09"] {
                let b = TargetStrain.Basis.settled(.init(day: day, value: 9, days: n, tier: .excellent))
                if case .range = TargetStrain.state(basis: b, todayKey: "2026-12-16", recovery: good) {
                    XCTFail("a range from \(day), days \(n)")
                }
            }
        }
    }

    func testASavedTierNeverCrossesIntoAnotherDay() {
        let kept = TargetStrain.Basis.settled(.init(day: "2026-12-16", value: 11, days: 14, tier: .good))
        XCTAssertEqual(TargetStrain.Basis.settled(.init(day: "2026-12-17", value: 11, days: 14)).keepingTier(of: kept),
                       .settled(.init(day: "2026-12-17", value: 11, days: 14)))
    }
}
