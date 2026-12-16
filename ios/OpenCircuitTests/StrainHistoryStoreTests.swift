import XCTest
import OpenCircuitKit
@testable import OpenCircuit

// Strain history (#463, decision 115e): each complete day's final strain, keyed by its `yyyy-MM-dd` date
// in the calendar it was recorded in, back-filled once from stored heart rate. Pins: a time-zone change
// in either direction never splits, merges or shifts a stored day; a DST day is one day; each day is
// computed once; a day whose raw readings were trimmed keeps its value; the file round-trips.
// Every reading is synthetic.
final class StrainHistoryStoreTests: XCTestCase {

    private let profile = UserProfile(age: 35, weightKg: 70, heightCm: 175, sex: .female)

    private func calendar(_ id: String) -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: id)!
        return c
    }

    private func at(_ cal: Calendar, _ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ min: Int = 0) -> Date {
        cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }

    /// An hour of one-minute readings at `bpm` from `start`.
    private func workoutHour(from start: Date, bpm: Double) -> [QuantitySample] {
        (0..<60).map { i in
            let t = start.addingTimeInterval(Double(i) * 60)
            return QuantitySample(kind: .heartRate, start: t, end: t.addingTimeInterval(60), value: bpm)
        }
    }

    /// Heart rate for every local day in `days` (an hour at 10:00, bpm rising by day) in `cal`, and a
    /// reading at `newest` so every day before it is complete. The resting-HR record is stamped 08:00:
    /// from noon on, a device-reported record belongs to the next day (`RestingHR.reportedDay`).
    private func heartRate(days: [Date], cal: Calendar, newest: Date) -> StrainHistory.HeartRate {
        var hr: [QuantitySample] = []
        var resting: [QuantitySample] = []
        for (i, day) in days.enumerated() {
            hr += workoutHour(from: day.addingTimeInterval(10 * 3600), bpm: 130 + Double(i % 20))
            resting.append(QuantitySample(kind: .restingHeartRate, start: day.addingTimeInterval(8 * 3600), value: 55))
        }
        hr.append(QuantitySample(kind: .heartRate, start: newest, end: newest, value: 70))
        return StrainHistory.HeartRate(hr: hr, restingReported: resting)
    }

    private func pastDays(before now: Date, count: Int, cal: Calendar) -> [Date] {
        let today = cal.startOfDay(for: now)
        return (1...count).map { cal.date(byAdding: .day, value: -$0, to: today)! }.reversed()
    }

    /// Runs `body` with the process's own zone set to `id`, so `Calendar.current` disagrees with the
    /// calendar under test (a key worked out with `Calendar.current` would land on another date).
    private func withProcessZone(_ id: String, _ body: () throws -> Void) rethrows {
        let saved = NSTimeZone.default
        NSTimeZone.default = TimeZone(identifier: id)!
        defer { NSTimeZone.default = saved }
        try body()
    }

    // MARK: Back-fill

    func testBackfillComputesEachDayOnce() {
        let cal = calendar("Europe/Madrid")
        let now = at(cal, 2026, 12, 15, 9)
        let data = heartRate(days: pastDays(before: now, count: 29, cal: cal), cal: cal, newest: now)
        var fetches = 0
        let first = StrainHistory.backfill(stored: [], now: now, calendar: cal, profile: profile) { _ in
            fetches += 1; return data
        }
        XCTAssertEqual(fetches, 1)
        XCTAssertEqual(first.computed.count, 29)
        XCTAssertEqual(Set(first.computed).count, 29)
        XCTAssertEqual(first.entries.first?.day, "2026-11-16")
        XCTAssertEqual(first.entries.last?.day, "2026-12-14")
        XCTAssertTrue(first.entries.allSatisfy { $0.strain != nil })

        let second = StrainHistory.backfill(stored: first.entries, now: now.addingTimeInterval(3600),
                                            calendar: cal, profile: profile) { _ in fetches += 1; return data }
        XCTAssertEqual(second.computed, [])
        XCTAssertEqual(second.entries, first.entries)
        XCTAssertEqual(fetches, 1, "nothing missing: no fetch at all")
    }

    func testAnIncompleteDayWaitsForItsSync() {
        let cal = calendar("Europe/Madrid")
        let now = at(cal, 2026, 12, 15, 7)
        // Readings stop yesterday at 21:00: yesterday is not frozen yet.
        let lastEvening = at(cal, 2026, 12, 14, 21)
        let days = pastDays(before: now, count: 5, cal: cal)
        let early = StrainHistory.backfill(stored: [], now: now, calendar: cal, profile: profile) { _ in
            self.heartRate(days: Array(days.dropLast()), cal: cal, newest: lastEvening)
        }
        XCTAssertFalse(early.entries.contains { $0.day == "2026-12-14" })
        // After the sync lands past midnight, yesterday is computed with its evening hour included.
        var data = heartRate(days: Array(days.dropLast()), cal: cal, newest: now)
        data.hr += workoutHour(from: at(cal, 2026, 12, 14, 19), bpm: 160)
        data.restingReported.append(QuantitySample(kind: .restingHeartRate, start: at(cal, 2026, 12, 14, 8), value: 55))
        let later = StrainHistory.backfill(stored: early.entries, now: now, calendar: cal, profile: profile) { _ in data }
        XCTAssertEqual(later.computed, ["2026-12-14"])
        XCTAssertNotNil(later.entries.first { $0.day == "2026-12-14" }?.strain)
    }

    func testAPrunedDayKeepsItsSavedValue() {
        let cal = calendar("Europe/Madrid")
        let now = at(cal, 2026, 12, 15, 9)
        let data = heartRate(days: pastDays(before: now, count: 29, cal: cal), cal: cal, newest: now)
        let first = StrainHistory.backfill(stored: [], now: now, calendar: cal, profile: profile) { _ in data }
        let oldest = first.entries.first!

        // Ten days on, the raw readings of the first days are trimmed: only the last few days remain.
        let later = at(cal, 2026, 12, 25, 9)
        let recent = heartRate(days: pastDays(before: later, count: 10, cal: cal), cal: cal, newest: later)
        let second = StrainHistory.backfill(stored: first.entries, now: later, calendar: cal, profile: profile) { _ in recent }
        XCTAssertEqual(second.entries.first { $0.day == oldest.day }, oldest)
        XCTAssertEqual(Set(second.computed), Set(TargetStrain.keys(before: "2026-12-25", count: 10)))
        for e in first.entries {
            XCTAssertEqual(second.entries.first { $0.day == e.day }, e, "\(e.day) must keep its stored value")
        }
    }

    // MARK: Time zones

    func testAZoneChangeEastNeverSplitsMergesOrShiftsADay() throws {
        try withProcessZone("Pacific/Pago_Pago") {
            let madrid = calendar("Europe/Madrid"), tokyo = calendar("Asia/Tokyo")
            let now = at(madrid, 2026, 12, 15, 20)                         // = 2026-12-16 04:00 in Tokyo
            // Readings every day, today in Madrid included (10:00 there is 18:00 in Tokyo, the same date).
            let days = pastDays(before: now, count: 29, cal: madrid) + [madrid.startOfDay(for: now)]
            let data = heartRate(days: days, cal: madrid, newest: now)
            let before = StrainHistory.backfill(stored: [], now: now, calendar: madrid, profile: profile) { _ in data }
            XCTAssertEqual(before.entries.map(\.day), Array(TargetStrain.keys(before: "2026-12-15", count: 29).reversed()))

            let after = StrainHistory.backfill(stored: before.entries, now: now.addingTimeInterval(600),
                                               calendar: tokyo, profile: profile) { _ in data }
            // Every stored day is as it was; only the day that was "today" in Madrid is new, once.
            for e in before.entries { XCTAssertEqual(after.entries.first { $0.day == e.day }, e) }
            XCTAssertEqual(after.computed, ["2026-12-15"])
            XCTAssertEqual(after.entries.count, Set(after.entries.map(\.day)).count)
            let h = StrainHistory.scored(after.entries)
            XCTAssertEqual(TargetStrain.typical(history: h, todayKey: TargetStrain.dayKey(now, calendar: tokyo)).days, 14)
        }
    }

    func testAZoneChangeWestNeverSplitsMergesOrShiftsADay() throws {
        try withProcessZone("Pacific/Kiritimati") {
            let madrid = calendar("Europe/Madrid"), honolulu = calendar("Pacific/Honolulu")
            let now = at(madrid, 2026, 12, 15, 9)                          // = 2026-12-14 22:00 in Honolulu
            let data = heartRate(days: pastDays(before: now, count: 29, cal: madrid), cal: madrid, newest: now)
            let before = StrainHistory.backfill(stored: [], now: now, calendar: madrid, profile: profile) { _ in data }
            XCTAssertEqual(before.entries.last?.day, "2026-12-14")

            let after = StrainHistory.backfill(stored: before.entries, now: now.addingTimeInterval(600),
                                               calendar: honolulu, profile: profile) { _ in data }
            // Nothing stored moves; the only new day is the one that entered the 29-day window at its far end.
            for e in before.entries { XCTAssertEqual(after.entries.first { $0.day == e.day }, e) }
            XCTAssertEqual(after.computed, ["2026-11-15"])
            XCTAssertEqual(after.entries.count, Set(after.entries.map(\.day)).count)
            // In Honolulu it is still the 14th: that day is today there and is left out of the typical day.
            let todayKey = TargetStrain.dayKey(now, calendar: honolulu)
            XCTAssertEqual(todayKey, "2026-12-14")
            let h = StrainHistory.scored(after.entries)
            XCTAssertEqual(TargetStrain.typical(history: h, todayKey: todayKey).days, 14)
            XCTAssertFalse(TargetStrain.keys(before: todayKey, count: 14).contains("2026-12-14"))
        }
    }

    func testADSTDayIsOneDayOfItsOwnLength() throws {
        try withProcessZone("Asia/Kolkata") {
            let ny = calendar("America/New_York")
            let now = at(ny, 2026, 3, 10, 9)
            // An hour of hard work late on the 23-hour spring-forward day, and nothing on the 9th.
            var hr = workoutHour(from: at(ny, 2026, 3, 8, 22, 55), bpm: 165).filter {
                $0.start < at(ny, 2026, 3, 9)
            }
            hr.append(QuantitySample(kind: .heartRate, start: now, end: now, value: 70))
            let resting = [QuantitySample(kind: .restingHeartRate, start: at(ny, 2026, 3, 8, 8), value: 55)]
            let r = StrainHistory.backfill(stored: [], now: now, calendar: ny, profile: profile) { _ in
                StrainHistory.HeartRate(hr: hr, restingReported: resting)
            }
            XCTAssertEqual(r.entries.filter { $0.day == "2026-03-08" }.count, 1)
            XCTAssertEqual(r.entries.filter { $0.day == "2026-03-09" }.count, 1)
            XCTAssertNotNil(r.entries.first { $0.day == "2026-03-08" }?.strain, "the late hour is the 8th's")
            XCTAssertNil(r.entries.first { $0.day == "2026-03-09" }?.strain)
            XCTAssertEqual(TargetStrain.interval(of: "2026-03-08", calendar: ny)?.duration, 23 * 3600)
        }
    }

    // MARK: File

    func testFileRoundTripsAndACorruptFileReadsEmpty() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = StrainHistoryStore(url: dir.appendingPathComponent(StrainHistoryStore.fileName))
        XCTAssertEqual(store.load(), [])
        let entries = [StrainHistoryEntry(day: "2026-12-02", strain: nil),
                       StrainHistoryEntry(day: "2026-12-01", strain: 9.25)]
        try store.save(entries)
        XCTAssertEqual(store.load(), entries.sorted { $0.day < $1.day })
        XCTAssertEqual(StrainHistory.scored(store.load()), ["2026-12-01": 9.25])
        try Data("{not json".utf8).write(to: store.url)
        XCTAssertEqual(store.load(), [])
    }

    func testMergeKeepsStoredDaysAndCaps() {
        let stored = [StrainHistoryEntry(day: "2026-12-01", strain: 7)]
        let merged = StrainHistory.merging(stored, computed: [StrainHistoryEntry(day: "2026-12-01", strain: 15),
                                                              StrainHistoryEntry(day: "2026-12-02", strain: 3)])
        XCTAssertEqual(merged, [StrainHistoryEntry(day: "2026-12-01", strain: 7), StrainHistoryEntry(day: "2026-12-02", strain: 3)])
        let many = (0..<(StrainHistory.cap + 5)).map { StrainHistoryEntry(day: String(format: "k%05d", $0), strain: 1) }
        XCTAssertEqual(StrainHistory.merging([], computed: many).count, StrainHistory.cap)
    }
}
