import XCTest
import SwiftData
import OpenCircuitKit
@testable import OpenCircuit

// Suggested strain range, round b (#463, decision 115h), through the real loader: `StrainHistoryStore.refresh`
// over a SwiftData store, `todayBasis`, then `TodayScores.build`, as Today does. Today's range waits until
// yesterday's final value is in, then never moves for the rest of the day, whatever lands later. Also the
// loader on a phone set to a non-Gregorian calendar. Every reading is synthetic.
final class StrainHistoryLoaderTests: XCTestCase {

    private var containers: [ModelContainer] = []
    private var dirs: [URL] = []

    override func tearDown() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        containers = []
        super.tearDown()
    }

    private let profile = UserProfile(age: 35, weightKg: 70, heightCm: 175, sex: .female)
    private var cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/Madrid")!
        return c
    }()

    private func at(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ mi: Int = 0) -> Date {
        cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: mi))!
    }

    private func container() throws -> ModelContainer {
        let c = try ModelContainer(
            for: StoredSample.self, StoredCursor.self, StoredSleepSummary.self, StoredDaily.self, StoredNap.self,
            StoredPeriodEntry.self, StoredDaytimeTemp.self, StoredStepSample.self,
            StoredHeadacheEntry.self, StoredHeadacheRisk.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        containers.append(c)
        return c
    }

    private func store() -> StrainHistoryStore {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        dirs.append(d)
        return StrainHistoryStore(url: d.appendingPathComponent(StrainHistoryStore.fileName))
    }

    private func insertHR(_ ctx: ModelContext, from: Date, minutes: Int, bpm: Double, step: Int = 1) {
        for i in stride(from: 0, to: minutes, by: step) {
            let t = from.addingTimeInterval(Double(i) * 60)
            ctx.insert(StoredSample(QuantitySample(kind: .heartRate, start: t, end: t.addingTimeInterval(60), value: bpm)))
        }
    }

    /// The device's own resting HR, stamped 08:00 so it files to its own day (`RestingHR.reportedDay`).
    private func insertResting(_ ctx: ModelContext, day: Date) {
        ctx.insert(StoredSample(QuantitySample(kind: .restingHeartRate, start: day.addingTimeInterval(8 * 3600),
                                               end: day.addingTimeInterval(8 * 3600), value: 55)))
    }

    /// Last night, ending 07:00 on `now`'s day, scored 85 with stress 33: Recovery Good.
    private func night(now: Date, calendar: Calendar) -> TodayScores.Night {
        let wake = calendar.startOfDay(for: now).addingTimeInterval(7 * 3600)
        return .init(nightKey: calendar.startOfDay(for: wake), inBedStart: wake.addingTimeInterval(-8 * 3600),
                     inBedEnd: wake, sleepScore: 85, stressScore: 33, asleepMin: 440)
    }

    /// One trends load as Today does it: back-fill, today's basis, the scores model's range.
    private func load(_ s: StrainHistoryStore, _ c: ModelContainer, now: Date, calendar: Calendar? = nil) -> TargetStrain.State? {
        let calendar = calendar ?? cal
        let entries = s.refresh(container: c, profile: profile, ownership: DeviceOwnershipLog(), now: now, calendar: calendar)
        let basis = s.todayBasis(entries: entries, now: now, calendar: calendar)
        return TodayScores.build(night: night(now: now, calendar: calendar), strain: nil, trendsLoaded: true, strainBasis: basis,
                                 now: now, calendar: calendar).target
    }

    private func isRange(_ s: TargetStrain.State?) -> Bool {
        if case .range? = s { return true }
        return false
    }

    // MARK: Settled for the day

    func testTheRangeWaitsForYesterdayThenNeverMovesThroughTheLoader() throws { try waitsThenHolds(days: 14) }
    func testTheRangeWaitsForYesterdayThenNeverMovesThroughTheLoaderWithSevenDays() throws { try waitsThenHolds(days: 7) }

    private func waitsThenHolds(days: Int) throws {
        let c = try container(), ctx = ModelContext(c)
        // Past days: an hour at 10:00, harder each day back; yesterday a hard evening that ends at 21:00,
        // and nothing synced since, so yesterday isn't complete this morning.
        for n in 1...days {
            let day = cal.date(byAdding: .day, value: -n, to: at(2026, 12, 15, 0))!
            insertResting(ctx, day: day)
            insertHR(ctx, from: day.addingTimeInterval(10 * 3600), minutes: 60 + 15 * n, bpm: 100 + 6 * Double(n))
            if n == 1 { insertHR(ctx, from: day.addingTimeInterval(18 * 3600), minutes: 180, bpm: 170) }
        }
        try ctx.save()
        let s = store()
        let morning = load(s, c, now: at(2026, 12, 15, 7, 30))
        XCTAssertEqual(morning, .waitingForYesterday, "no range before yesterday is in")
        XCTAssertEqual(TodayScoresCopy.strainTarget(morning), "Waiting for yesterday's final strain")

        // Today's run syncs: yesterday is complete and gets its value; the range appears.
        insertHR(ctx, from: at(2026, 12, 15, 8), minutes: 60, bpm: 165)
        try ctx.save()
        let settled = load(s, c, now: at(2026, 12, 15, 12))
        XCTAssertTrue(isRange(settled), "\(String(describing: settled))")

        // More of today's activity, later loads: the range never moves.
        for (h, bpm) in [(13, 175.0), (18, 185)] {
            insertHR(ctx, from: at(2026, 12, 15, h), minutes: 90, bpm: bpm)
            try ctx.save()
            XCTAssertEqual(load(s, c, now: at(2026, 12, 15, h + 2)), settled, "moved at \(h):00")
        }
    }

    func testTheRangeHoldsAllDayWhenTheNightSyncedFirst() throws {
        let c = try container(), ctx = ModelContext(c)
        for n in 1...14 {
            let day = cal.date(byAdding: .day, value: -n, to: at(2026, 12, 15, 0))!
            insertResting(ctx, day: day)
            insertHR(ctx, from: day.addingTimeInterval(10 * 3600), minutes: 60, bpm: 125 + Double(n))
        }
        insertHR(ctx, from: at(2026, 12, 15, 1), minutes: 300, bpm: 58, step: 5)     // the night, synced
        try ctx.save()
        let s = store()
        let morning = load(s, c, now: at(2026, 12, 15, 7, 30))
        XCTAssertTrue(isRange(morning), "\(String(describing: morning))")
        for (h, bpm) in [(9, 150.0), (13, 175), (18, 185)] {
            insertHR(ctx, from: at(2026, 12, 15, h), minutes: 90, bpm: bpm)
            try ctx.save()
            XCTAssertEqual(load(s, c, now: at(2026, 12, 15, h + 2)), morning, "moved at \(h):00")
        }
    }

    func testTheSavedTypicalDayOutlastsAChangedHistoryAndEndsWithTheDay() throws {
        let c = try container(), ctx = ModelContext(c)
        for n in 1...14 {
            let day = cal.date(byAdding: .day, value: -n, to: at(2026, 12, 15, 0))!
            insertResting(ctx, day: day)
            insertHR(ctx, from: day.addingTimeInterval(10 * 3600), minutes: 60, bpm: 140)
        }
        insertHR(ctx, from: at(2026, 12, 15, 1), minutes: 60, bpm: 58, step: 5)
        try ctx.save()
        let s = store()
        let morning = load(s, c, now: at(2026, 12, 15, 7, 30))
        XCTAssertTrue(isRange(morning))

        // The history file changes under today (every stored day now reads 20): today keeps its range.
        try s.save(s.load().map { StrainHistoryEntry(day: $0.day, strain: $0.strain == nil ? nil : 20) })
        XCTAssertEqual(load(s, c, now: at(2026, 12, 15, 20)), morning)

        // Tomorrow is worked out afresh from the history as it is then.
        insertHR(ctx, from: at(2026, 12, 16, 1), minutes: 60, bpm: 58, step: 5)
        try ctx.save()
        let tomorrow = load(s, c, now: at(2026, 12, 16, 9))
        guard case let .range(r)? = tomorrow else { return XCTFail("\(String(describing: tomorrow))") }
        XCTAssertEqual(r.typical, 20)
    }

    // MARK: Any phone calendar

    func testAHebrewPhoneBackfillsGregorianDaysOnceAndGetsItsRange() throws {
        var hebrew = Calendar(identifier: .hebrew)
        hebrew.timeZone = TimeZone(identifier: "Asia/Jerusalem")!
        var g = Calendar(identifier: .gregorian)
        g.timeZone = hebrew.timeZone
        let now = g.date(from: DateComponents(year: 2026, month: 9, day: 1, hour: 12))!   // in Elul
        let c = try container(), ctx = ModelContext(c)
        for n in 1...29 {
            let day = g.date(byAdding: .day, value: -n, to: g.startOfDay(for: now))!
            ctx.insert(StoredSample(QuantitySample(kind: .restingHeartRate, start: day.addingTimeInterval(8 * 3600),
                                                   end: day.addingTimeInterval(8 * 3600), value: 55)))
            insertHR(ctx, from: day.addingTimeInterval(10 * 3600), minutes: 60, bpm: 140)
        }
        insertHR(ctx, from: g.startOfDay(for: now).addingTimeInterval(3600), minutes: 60, bpm: 58, step: 5)
        try ctx.save()
        let s = store()
        let target = load(s, c, now: now, calendar: hebrew)
        let entries = s.load()
        XCTAssertEqual(entries.count, 29)
        XCTAssertEqual(entries.first?.day, "2026-08-03")
        XCTAssertEqual(entries.last?.day, "2026-08-31")
        XCTAssertTrue(entries.allSatisfy { $0.strain != nil })
        XCTAssertTrue(isRange(target), "\(String(describing: target))")
        // A second load computes nothing again.
        _ = load(s, c, now: now.addingTimeInterval(3600), calendar: hebrew)
        XCTAssertEqual(s.load(), entries)
    }

    // MARK: Copy

    func testTheNewWaitingStateHasWordsEverywhere() {
        XCTAssertEqual(TodayScoresCopy.strainTarget(.waitingForYesterday), "Waiting for yesterday's final strain")
        XCTAssertEqual(TodayScoresCopy.strainTargetAccessibility(.waitingForYesterday),
                       "Suggested range is waiting for yesterday's final strain")
        let detail = StrainTargetCopy.waiting(.waitingForYesterday) ?? ""
        XCTAssertTrue(detail.contains("stays the same all day"))
        for w in [TodayScoresCopy.strainTarget(.waitingForYesterday) ?? "", detail].map({ $0.lowercased() }) {
            for banned in ["ring", "strap", "must hit", "injury", "target"] { XCTAssertFalse(w.contains(banned), w) }
        }
    }
}
