import XCTest
@testable import OpenCircuitKit

/// #482 (decision 120): a whole night the ring measured as sleep reached the phone, and the HR gate
/// flipped its block to `.active`, so `latestNightRecords` anchored on the PREVIOUS night's clipped
/// tail at the archive floor. Two shapes: (A) the previous night is already stored fuller, so the
/// remnant collides with it and nothing new is stored; (B) the remnant is inserted as a new short
/// night. Every fixture is synthetic (rounded clock times, made-up HR) and in the past.
///
/// This file uses only APIs that exist on master, so it runs against master to show the fixtures fail
/// there (decision 120e). The exemption's rules and the breadcrumb are in `HRGateVetoRulesTests`.
final class HRGateVetoNightTests: XCTestCase {

    // MARK: Fixture

    /// Local midnight of a fixed past day, in the zone the tests run in (`isOvernightBlock` reads
    /// `Calendar.current`, so wall-clock times must too). February: no DST change nearby.
    private var day0: Date {
        Calendar.current.date(from: DateComponents(year: 2025, month: 2, day: 11))!
    }
    private func at(_ dayOffset: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        let cal = Calendar.current
        let day = cal.date(byAdding: .day, value: dayOffset, to: day0)!
        return cal.date(bySettingHour: hour, minute: minute, second: 0, of: day)!
    }

    private func record(at date: Date, hr: Int, hrv: Int, motion: [UInt8], spo2OrTag: UInt8) -> BulkRecord {
        let counter = UInt32(Int(date.timeIntervalSince1970) - Command.syncEpoch)
        var b = [UInt8](repeating: 0, count: BulkRecord.length)
        b[0] = UInt8((counter >> 24) & 0xff); b[1] = UInt8((counter >> 16) & 0xff)
        b[2] = UInt8((counter >> 8) & 0xff);  b[3] = UInt8(counter & 0xff)
        b[4] = UInt8(hr); b[5] = UInt8(hrv); b[6] = 5; b[7] = hrv > 0 ? 16 : 0; b[8] = spo2OrTag
        for k in 0 ..< 5 { b[10 + k] = motion[k] }
        if spo2OrTag == 0x12 { b[15] = 9; b[16] = 9 }   // moving: non-zero intensity tail
        return BulkRecord(b)!
    }

    /// A still night on the 150 s grid: sleep-vitals layout (SpO2 96 %), HR `hrBase ± 2` (median
    /// `hrBase`), and — when `vitals` — HRV on every second epoch, the ring's 300 s sleep-vitals cadence
    /// (PROTOCOL.md §5.3 duty cycle). Without `vitals` the epochs carry no HRV, so the strict
    /// `sleepVitalTimeline` holds none of them.
    private func night(_ from: Date, _ to: Date, hrBase: Int, vitals: Bool = true,
                       keepsHRV: (Int) -> Bool = { _ in true }) -> [BulkRecord] {
        var out: [BulkRecord] = []
        var t = from, i = 0
        while t < to {
            let hrv = vitals && i % 2 == 0 && keepsHRV(i / 2) ? 40 + i % 10 : 0
            out.append(record(at: t, hr: hrBase + i % 5 - 2, hrv: hrv, motion: [1, 1, 1, 1, 1], spo2OrTag: 96))
            t = t.addingTimeInterval(150); i += 1
        }
        return out
    }

    /// An awake day: activity epochs with bursts and lulls of motion, HR 85–89 (few distinct levels, so
    /// the floor stays the previous night's whatever the fresh night's HR).
    private func day(_ from: Date, _ to: Date) -> [BulkRecord] {
        var out: [BulkRecord] = []
        var t = from, i = 0
        while t < to {
            let m: UInt8 = i % 8 < 3 ? UInt8(30 + (i * 7) % 90) : UInt8(2 + (i * 3) % 6)
            out.append(record(at: t, hr: 85 + i % 5, hrv: 0, motion: [m, m / 2 + 1, m, 2, m], spo2OrTag: 0x12))
            t = t.addingTimeInterval(150); i += 1
        }
        return out
    }

    /// The previous night's HR level: well below the day and the fresh night, so it sets the floor.
    private let remnantHR = 50

    /// Shape A: the previous night's tail from the archive floor (stored fuller earlier), a day, the
    /// fresh night, an awake morning.
    private func shapeA(freshHR: Int, freshVitals: Bool = true) -> [BulkRecord] {
        night(at(0, 3, 30), at(0, 7, 15), hrBase: remnantHR)
            + day(at(0, 7, 15), at(0, 21, 30))
            + night(at(0, 21, 30), at(1, 6, 30), hrBase: freshHR, vitals: freshVitals)
            + day(at(1, 6, 30), at(1, 8, 30))
    }

    /// Shape B: the same, with a lie-in and the sync right after the walk.
    private func shapeB(freshHR: Int, freshVitals: Bool = true) -> [BulkRecord] {
        night(at(0, 3, 30), at(0, 7, 30), hrBase: remnantHR)
            + day(at(0, 7, 30), at(0, 21, 0))
            + night(at(0, 21, 0), at(1, 9, 30), hrBase: freshHR, vitals: freshVitals)
            + day(at(1, 9, 30), at(1, 9, 45))
    }

    /// The staged night (the overnight `inBed` envelope `RingSession.overnightStagedSegments` keys on)
    /// after night scoping, or nil when nothing stages.
    private func staged(_ union: [BulkRecord], temperatures: [TemperatureSample] = []) -> DateInterval? {
        let slice = BulkSleep.latestNightRecords(from: union, temperatures: temperatures)
        let segs = SleepStaging.classifyRingNight(from: slice, wearTemperatures: temperatures, baseline: nil)
        let inBeds = segs.filter { $0.stage == .inBed }
        guard let lo = inBeds.map(\.start).min(), let hi = inBeds.map(\.end).max() else { return nil }
        return DateInterval(start: lo, end: hi)
    }

    private func floor(_ union: [BulkRecord]) -> Int {
        ActivityPeriod.sleepHRFloor(BulkSleep.heartRateTimeline(from: union))!
    }

    /// The HR gate's verdict on the fresh night as master computes it: median over floor + margin.
    private func gateWouldFlip(freshHR: Int, _ union: [BulkRecord]) -> Bool {
        freshHR > floor(union) + ActivityPeriod.awakeHRMarginBPM
    }

    private func assertStagesFreshNight(_ window: DateInterval?, freshStart: Date, freshEnd: Date,
                                        _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let window else { return XCTFail("nothing staged: \(message)", file: file, line: line) }
        XCTAssertGreaterThan(window.start, at(0, 12), "the previous night's remnant is not staged: \(message)",
                             file: file, line: line)
        XCTAssertLessThanOrEqual(abs(window.start.timeIntervalSince(freshStart)), 3600,
                                 "staged from the fresh night's onset: \(message)", file: file, line: line)
        XCTAssertLessThanOrEqual(abs(window.end.timeIntervalSince(freshEnd)), 3600,
                                 "staged to the fresh night's wake: \(message)", file: file, line: line)
        XCTAssertEqual(SleepNightKey.night(inBedStart: window.start, inBedEnd: window.end),
                       SleepNightKey.night(inBedStart: freshStart, inBedEnd: freshEnd),
                       "filed under the fresh night's key: \(message)", file: file, line: line)
    }

    // MARK: 120e(1) the two reconstructed shapes

    /// Shape A: the fresh night's median HR sits over the floor + margin, but the ring kept its
    /// sleep-vitals cadence all night. It must stage (master staged the stored night's remnant, whose
    /// key collides with the fuller stored row, so nothing was stored).
    func testFreshNightWithSleepVitalsStagesWhenAFullerPreviousNightIsStored() {
        let union = shapeA(freshHR: 80)
        XCTAssertTrue(gateWouldFlip(freshHR: 80, union), "fixture: the HR gate's own rule flips the fresh night")
        assertStagesFreshNight(staged(union), freshStart: at(0, 21, 30), freshEnd: at(1, 6, 30), "shape A")
    }

    /// Shape B: the same flip with a lie-in. The fresh night must stage, and the previous night's tail
    /// at the archive floor must NOT be staged as a new short night.
    func testFreshNightWithSleepVitalsStagesAndTheArchiveFloorRemnantDoesNot() {
        let union = shapeB(freshHR: 80)
        XCTAssertTrue(gateWouldFlip(freshHR: 80, union), "fixture: the HR gate's own rule flips the fresh night")
        assertStagesFreshNight(staged(union), freshStart: at(0, 21), freshEnd: at(1, 9, 30), "shape B")
    }

    /// Decision 120i(2): the exemption tolerates about 40 % of the HRV-bearing epochs dropping out at
    /// random. A night keeping 70 % of them (five seeds) is still exempt and stages.
    func testNightKeepingSeventyPercentOfItsHRVIsStillExempt() {
        for seed in 1 ... 5 {
            var state = UInt32(seed * 7919)
            let keep: [Bool] = (0 ..< 400).map { _ in
                state = state &* 1_103_515_245 &+ 12_345
                return (state >> 16) % 100 < 70
            }
            let fresh = night(at(0, 21), at(1, 9, 30), hrBase: 80, keepsHRV: { keep[$0] })
            let kept = Double(BulkSleep.sleepVitalTimeline(from: fresh).count) / Double((fresh.count + 1) / 2)
            XCTAssertEqual(kept, 0.7, accuracy: 0.08, "fixture: seed \(seed) keeps about 70 %")
            let union = night(at(0, 3, 30), at(0, 7, 30), hrBase: remnantHR) + day(at(0, 7, 30), at(0, 21))
                + fresh + day(at(1, 9, 30), at(1, 9, 45))
            XCTAssertTrue(gateWouldFlip(freshHR: 80, union), "fixture: the HR gate's own rule flips it")
            assertStagesFreshNight(staged(union), freshStart: at(0, 21), freshEnd: at(1, 9, 30),
                                   "70 % HRV, seed \(seed)")
        }
    }

    // MARK: 120e(2) the gate's grounding case is still flipped

    /// The awake-but-still evening (HR ~108, no sleep-vitals cadence) is still removed from sleep, even
    /// when the real night after it carries sleep vitals; the real night stays sleep.
    func testAwakeStillEveningWithoutSleepVitalsIsStillFlipped() {
        let base = at(0, 20)
        func minutes(_ a: Int, _ b: Int) -> [Date] {
            stride(from: a, to: b, by: 5).map { base.addingTimeInterval(Double($0) * 60) }
        }
        // 60-min hole (120→180) splits the evening from the night, as in `SleepDetectionTests`.
        let motion = (minutes(0, 120) + minutes(180, 480)).map { MotionSample(time: $0, movement: 1) }
        let hr = minutes(0, 120).map { HeartRateSample(time: $0, bpm: 108) }
            + minutes(180, 480).map { HeartRateSample(time: $0, bpm: 64) }
        let vitals = minutes(180, 480)   // the night's own cadence; none in the evening

        let periods = ActivityPeriod.detectFromMotion(motion, temperatureSamples: [], heartRateSamples: hr,
                                                      sleepVitalTimes: vitals)
        func isSleep(_ minute: Int) -> Bool {
            let t = base.addingTimeInterval(Double(minute) * 60)
            return periods.contains { $0.activity == .sleep && $0.start <= t && $0.end >= t }
        }
        XCTAssertFalse(isSleep(60), "the awake-still evening without sleep vitals is still vetoed by HR")
        XCTAssertTrue(isSleep(300), "the real night stays sleep")
    }

    // MARK: 120e(3) stray low readings

    /// A night whose sustained levels run 60–80 bpm (median 70), each held for many epochs.
    private func steadyNightHR(from start: Date) -> [HeartRateSample] {
        (0 ..< 168).map { HeartRateSample(time: start.addingTimeInterval(Double($0) * 150), bpm: 60 + $0 % 21) }
    }

    func testOneOrAFewStrayLowReadingsDoNotMoveTheFloor() {
        let start = at(0, 23)
        let hr = steadyNightHR(from: start)
        let reference = ActivityPeriod.sleepHRFloor(hr)
        func with(_ strays: [Int]) -> [HeartRateSample] {
            hr + strays.enumerated().map {
                HeartRateSample(time: start.addingTimeInterval(Double($0.offset) * 3600 + 75), bpm: $0.element)
            }
        }
        XCTAssertEqual(ActivityPeriod.sleepHRFloor(with([35])), reference, "one stray low reading")
        XCTAssertEqual(ActivityPeriod.sleepHRFloor(with([35, 40, 45])), reference, "a few stray low readings")
        // Four strays: the distinct-level floor lands on the third (41), so the fourth (44) sits ABOVE
        // it and counts (decision 120i(1): only levels at or below that floor are ever dropped). The
        // floor still stays at the night's own levels, far above the distinct-level estimate.
        let four = with([35, 38, 41, 44])
        let distinctFloor = Array(Set(four.map(\.bpm))).sorted()[2]
        XCTAssertEqual(distinctFloor, 41, "fixture")
        let nightLevels = Array(Set(hr.map(\.bpm))).sorted()
        XCTAssertEqual(ActivityPeriod.sleepHRFloor(four), ([44] + nightLevels)[2],
                       "the stray above the distinct-level floor counts; the three at or below it don't")
        XCTAssertGreaterThanOrEqual(ActivityPeriod.sleepHRFloor(four) ?? 0, (reference ?? 0) - 1,
                                    "four strays move the floor by at most one level")
    }

    /// The same strays must not flip the still night they sit in (no sleep vitals passed, so only the
    /// floor can save it).
    func testStrayLowReadingsDoNotFlipAStillNight() {
        let start = at(0, 23)
        let hr = steadyNightHR(from: start) + [35, 38, 41, 44].enumerated().map {
            HeartRateSample(time: start.addingTimeInterval(Double($0.offset) * 3600 + 75), bpm: $0.element)
        }
        let motion = (0 ..< 168).map { MotionSample(time: start.addingTimeInterval(Double($0) * 150), movement: 1) }
        let periods = ActivityPeriod.detectFromMotion(motion, temperatureSamples: [], heartRateSamples: hr)
        XCTAssertEqual(periods.filter { $0.activity == .sleep }.count, 1, "the still night stays one sleep block")
        XCTAssertTrue(periods.allSatisfy { $0.activity == .sleep }, "nothing flipped to active")
    }

    // MARK: 120e(4) the stale-remnant backstop, via the wear gate

    /// Skin temperatures every 10 min across `[from, to)`.
    private func temps(_ from: Date, _ to: Date, celsius: Double) -> [TemperatureSample] {
        stride(from: 0, to: to.timeIntervalSince(from), by: 600).map {
            TemperatureSample(time: from.addingTimeInterval($0), celsius: celsius)
        }
    }

    /// The later night is vetoed by the WEAR gate (which the sleep-vitals exemption does not touch), so
    /// the only overnight block left is the previous night's tail at the archive floor. It must not be
    /// staged as a night while a later overnight run of sleep vitals sits in the union.
    func testArchiveFloorRemnantIsNotStagedWhenTheWearGateVetoesTheLaterNight() {
        let union = shapeB(freshHR: 52)
        let worn = temps(at(0, 3, 30), at(0, 7, 30), celsius: 34)
        let offFinger = temps(at(0, 21), at(1, 9, 30), celsius: 22)
        let window = staged(union, temperatures: worn + offFinger)
        XCTAssertFalse(window.map { $0.start < at(0, 12) } ?? false,
                       "the archive-floor remnant is never staged as a new night")
    }

    /// Guards for the backstop: without the veto the later night stages, and with no later sleep-vitals
    /// night (a first sync, a wiped archive) a block at the archive floor still stages as before.
    func testArchiveFloorBlockStillStagesWhenNothingLaterQualifies() {
        let worn = temps(at(0, 3, 30), at(1, 9, 45), celsius: 34)
        assertStagesFreshNight(staged(shapeB(freshHR: 52), temperatures: worn),
                               freshStart: at(0, 21), freshEnd: at(1, 9, 30), "no veto")

        let alone = night(at(0, 3, 30), at(0, 7, 30), hrBase: remnantHR) + day(at(0, 7, 30), at(0, 10))
        let window = staged(alone)
        XCTAssertNotNil(window, "a night at the archive floor with nothing after it still stages")
        XCTAssertLessThan(window.map { abs($0.start.timeIntervalSince(at(0, 3, 30))) } ?? .infinity, 3600)
    }

    // MARK: 120e(5) the sweep

    /// The fresh night's median HR from floor + 10 to floor + 45 bpm in 5 bpm steps. With its sleep-vitals
    /// cadence every step stages the fresh night. Without it the result is master's at every step: the
    /// fresh night stages up to floor + margin, and above it the gate flips it and the archive-floor
    /// remnant is what stages (the backstop needs a later sleep-vitals night, and there is none).
    func testSweepOfFreshNightHRAboveTheFloorWithAndWithoutSleepVitals() {
        let f = floor(shapeB(freshHR: 70))
        for offset in stride(from: 10, through: 45, by: 5) {
            let hr = f + offset
            let withVitals = shapeB(freshHR: hr)
            XCTAssertEqual(floor(withVitals), f, "fixture: the floor is the previous night's at +\(offset)")
            assertStagesFreshNight(staged(withVitals), freshStart: at(0, 21), freshEnd: at(1, 9, 30),
                                   "with sleep vitals at floor+\(offset)")

            let without = shapeB(freshHR: hr, freshVitals: false)
            XCTAssertEqual(floor(without), f, "fixture: the floor is the previous night's at +\(offset)")
            if offset <= ActivityPeriod.awakeHRMarginBPM {
                assertStagesFreshNight(staged(without), freshStart: at(0, 21), freshEnd: at(1, 9, 30),
                                       "without sleep vitals at floor+\(offset) (master stages it)")
            } else {
                let window = staged(without)
                XCTAssertNotNil(window, "without sleep vitals at floor+\(offset): master stages the remnant")
                XCTAssertLessThan(window.map { abs($0.start.timeIntervalSince(at(0, 3, 30))) } ?? .infinity, 3600,
                                  "without sleep vitals at floor+\(offset): master stages the remnant")
            }
        }
    }
}
