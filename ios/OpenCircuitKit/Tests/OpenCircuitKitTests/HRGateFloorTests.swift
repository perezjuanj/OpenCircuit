import XCTest
@testable import OpenCircuitKit

/// #482 decision 120i(1): the HR gate's resting floor (`ActivityPeriod.sleepHRFloor`) is never below
/// master's distinct-level estimate, for any input. Dropping rare HIGH levels (a workout ramp visits
/// each level once) would shrink the distinct-level count and move the p10 index down into the
/// sleeping levels; that flipped nights master kept and brought #482's remnant back. Master's rule is
/// kept here as a private reference, never in Sources. Every fixture is synthetic and in the past.
final class HRGateFloorTests: XCTestCase {

    /// Master's floor: p10 over the distinct levels, `nil` under three readings.
    private func masterFloor(_ hr: [HeartRateSample]) -> Int? {
        guard hr.count >= 3 else { return nil }
        let levels = Array(Set(hr.map(\.bpm))).sorted()
        return levels[Int((Double(levels.count - 1) * 0.10).rounded())]
    }

    /// p10 over the distinct levels seen at least three times (the sustained levels alone).
    private func sustainedOnlyFloor(_ hr: [HeartRateSample]) -> Int? {
        var counts: [Int: Int] = [:]
        for s in hr { counts[s.bpm, default: 0] += 1 }
        let levels = counts.filter { $0.value >= 3 }.keys.sorted()
        guard !levels.isEmpty else { return nil }
        return levels[Int((Double(levels.count - 1) * 0.10).rounded())]
    }

    private let start = Date(timeIntervalSince1970: 1_739_250_000)   // a fixed instant in 2025

    private func series(_ bpms: [Int], from t0: Date) -> [HeartRateSample] {
        bpms.enumerated().map { HeartRateSample(time: t0.addingTimeInterval(Double($0.offset) * 150), bpm: $0.element) }
    }

    /// Sleep levels 50…62, each held 12 times.
    private var sleepLevels: [Int] { (50 ... 62).flatMap { Array(repeating: $0, count: 12) } }

    /// A deterministic linear congruential generator, so every run sees the same unions.
    private struct LCG {
        var state: UInt32
        mutating func next() -> UInt32 { state = state &* 1_103_515_245 &+ 12_345; return state >> 8 }
        mutating func int(_ range: ClosedRange<Int>) -> Int {
            range.lowerBound + Int(next() % UInt32(range.count))
        }
        mutating func unit() -> Double { Double(next() & 0xffff) / 65536 }
    }

    // MARK: the review's rare-high-level unions (BLOCKER 1, rows 1-3)

    /// A day of 400 readings spread around 88 bpm (sd 18): its upper levels are each seen once or
    /// twice. The floor is master's.
    func testASpreadOutDayDoesNotLowerTheFloor() {
        var rng = LCG(state: 12_345)
        let day: [Int] = (0 ..< 400).map { _ in
            let g = sqrt(-2 * log(max(rng.unit(), 1e-6))) * cos(2 * .pi * rng.unit())
            return min(180, max(63, Int((88 + 18 * g).rounded())))
        }
        let hr = series(sleepLevels, from: start) + series(day, from: start.addingTimeInterval(9 * 3600))
        XCTAssertEqual(ActivityPeriod.sleepHRFloor(hr), masterFloor(hr))
    }

    /// Every day level 63…160 seen exactly once: the floor is master's, not one dragged into the
    /// sleeping levels by dropping 98 rare high levels.
    func testEveryDayLevelSeenOnceDoesNotLowerTheFloor() {
        let hr = series(sleepLevels, from: start) + series(Array(63 ... 160), from: start.addingTimeInterval(9 * 3600))
        XCTAssertEqual(ActivityPeriod.sleepHRFloor(hr), masterFloor(hr))
    }

    // MARK: the review's workout-ramp union, through the whole pipeline (row 3)

    private var day0: Date { Calendar.current.date(from: DateComponents(year: 2025, month: 2, day: 11))! }
    private func at(_ dayOffset: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        let cal = Calendar.current
        return cal.date(bySettingHour: hour, minute: minute, second: 0,
                        of: cal.date(byAdding: .day, value: dayOffset, to: day0)!)!
    }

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
    /// Still sleep-vitals epochs at `hr ± spread/2`; HRV on the epochs `hrvOn` picks.
    private func still(_ from: Date, _ to: Date, hr: Int, spread: Int, hrvOn: (Int) -> Bool) -> [BulkRecord] {
        (0 ..< Int(to.timeIntervalSince(from) / 150)).map { i in
            record(at: from.addingTimeInterval(Double(i) * 150), hr: hr + i % spread - spread / 2,
                   hrv: hrvOn(i) ? 40 + i % 9 : 0, motion: [1, 1, 1, 1, 1], tag: 96)
        }
    }
    private func awake(_ from: Date, _ to: Date) -> [BulkRecord] {
        (0 ..< Int(to.timeIntervalSince(from) / 150)).map { i in
            let m: UInt8 = i % 8 < 3 ? UInt8(30 + (i * 7) % 90) : UInt8(2 + (i * 3) % 6)
            return record(at: from.addingTimeInterval(Double(i) * 150), hr: 84 + i % 7, hrv: 0,
                          motion: [m, m / 2 + 1, m, 2, m], tag: 0x12)
        }
    }

    /// The previous night's tail at the archive floor, a day with a run whose ramp visits each level
    /// 95…170 about once, then the fresh night (median `freshHR`, HRV on one epoch in six: too sparse
    /// for the sleep-vitals exemption) and an awake morning.
    private func workoutDayUnion(freshHR: Int) -> [BulkRecord] {
        let ramp = Array(stride(from: 95, through: 170, by: 2)) + Array(stride(from: 169, through: 96, by: -2))
        let rampStart = at(0, 17)
        let run = ramp.enumerated().map {
            record(at: rampStart.addingTimeInterval(Double($0.offset) * 150), hr: $0.element, hrv: 0,
                   motion: [90, 60, 90, 2, 90], tag: 0x12)
        }
        let runEnd = rampStart.addingTimeInterval(Double(ramp.count) * 150)
        return still(at(0, 3), at(0, 7, 15), hr: 51, spread: 5, hrvOn: { $0 % 2 == 0 })
            + awake(at(0, 7, 15), at(0, 17)) + run + awake(runEnd, at(0, 22))
            + still(at(0, 22), at(1, 6, 30), hr: freshHR, spread: 3, hrvOn: { $0 % 6 == 0 })
            + awake(at(1, 6, 30), at(1, 8))
    }

    func testAWorkoutRampDoesNotLowerTheFloor() {
        for fresh in 70 ... 80 {
            let hr = BulkSleep.heartRateTimeline(from: workoutDayUnion(freshHR: fresh))
            XCTAssertEqual(ActivityPeriod.sleepHRFloor(hr), masterFloor(hr), "fresh night at median \(fresh)")
        }
    }

    /// The fresh night at median 76…80 after a workout day stages exactly as master stages it: the
    /// fresh night, not the previous night's remnant at the archive floor.
    func testFreshNightAfterAWorkoutDayStagesAsOnMaster() {
        for fresh in 76 ... 80 {
            let union = workoutDayUnion(freshHR: fresh)
            let slice = BulkSleep.latestNightRecords(from: union)
            let segs = SleepStaging.classifyRingNight(from: slice, wearTemperatures: [], baseline: nil)
            let inBeds = segs.filter { $0.stage == .inBed }
            guard let lo = inBeds.map(\.start).min(), let hi = inBeds.map(\.end).max() else {
                XCTFail("nothing staged at median \(fresh)"); continue
            }
            XCTAssertLessThanOrEqual(abs(lo.timeIntervalSince(at(0, 22))), 300, "onset at median \(fresh)")
            XCTAssertLessThanOrEqual(abs(hi.timeIntervalSince(at(1, 6, 30))), 300, "wake at median \(fresh)")
        }
    }

    // MARK: property: never below master's floor

    /// 600 seeded unions mixing sustained levels (3–15 readings) and rare levels (1–2 readings) on
    /// both tails. The floor is never below master's.
    func testTheFloorIsNeverBelowMastersOverSeededUnions() {
        var rng = LCG(state: 482)
        for trial in 0 ..< 600 {
            var bpms: [Int] = []
            var used = Set<Int>()
            for _ in 0 ..< rng.int(1 ... 25) {
                let level = rng.int(40 ... 120)
                guard used.insert(level).inserted else { continue }
                bpms += Array(repeating: level, count: rng.int(3 ... 15))
            }
            for _ in 0 ..< rng.int(0 ... 40) {
                let level = rng.int(30 ... 200)
                guard used.insert(level).inserted else { continue }
                bpms += Array(repeating: level, count: rng.int(1 ... 2))
            }
            let hr = series(bpms, from: start)
            guard let master = masterFloor(hr) else { continue }
            let head = ActivityPeriod.sleepHRFloor(hr)
            XCTAssertNotNil(head, "trial \(trial)")
            XCTAssertGreaterThanOrEqual(head ?? Int.min, master, "trial \(trial): \(bpms)")
        }
    }

    /// 500 seeded unions whose ONLY rare levels are low strays (below the sustained levels' own p10).
    /// The floor is never below master's, and it is strictly above master's whenever the strays pulled
    /// master's below the sustained p10.
    func testLowStraysOnlyRaiseTheFloorAboveMasters() {
        var rng = LCG(state: 2026)
        var pulled = 0
        for trial in 0 ..< 500 {
            var sustained: [Int] = []
            var used = Set<Int>()
            for _ in 0 ..< rng.int(3 ... 30) {
                let level = rng.int(50 ... 110)
                guard used.insert(level).inserted else { continue }
                sustained += Array(repeating: level, count: rng.int(3 ... 15))
            }
            guard let p10 = sustainedOnlyFloor(series(sustained, from: start)), p10 > 30 else { continue }
            var strays: [Int] = []
            for _ in 0 ..< rng.int(1 ... 8) {
                let level = rng.int(30 ... (p10 - 1))
                guard used.insert(level).inserted else { continue }
                strays += Array(repeating: level, count: rng.int(1 ... 2))
            }
            let hr = series(sustained + strays, from: start)
            guard let master = masterFloor(hr), let head = ActivityPeriod.sleepHRFloor(hr) else {
                XCTFail("trial \(trial): no floor"); continue
            }
            XCTAssertGreaterThanOrEqual(head, master, "trial \(trial)")
            if !strays.isEmpty && master < p10 {
                pulled += 1
                XCTAssertGreaterThan(head, master, "trial \(trial): strays \(strays) over \(sustained)")
            }
        }
        XCTAssertGreaterThan(pulled, 250, "most unions have strays that pull master's floor down")
    }
}
