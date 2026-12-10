import XCTest
@testable import OpenCircuitKit

/// SYNTHETIC-ONLY tests for Body age (#426, decision 105). Every fixture is a rounded, made-up value in
/// the past; nothing here is a real person's data.
final class BodyAgeTests: XCTestCase {

    private var cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()
    /// A fixed past day the fixtures hang off.
    private lazy var day0: Date = cal.date(from: DateComponents(year: 2025, month: 3, day: 10))!

    private func day(_ offset: Int) -> Date { cal.date(byAdding: .day, value: offset, to: day0)! }
    private func at(_ offset: Int, _ minutes: Double) -> Date { day(offset).addingTimeInterval(minutes * 60) }
    private func piece(_ dayOffset: Int, from: Double, to: Double, bpm: Int = 120) -> ExerciseMinutes.ElevatedPiece {
        .init(start: at(dayOffset, from), end: at(dayOffset, to), bpm: bpm)
    }

    /// Zones at 50/60/70/80/90% of 200: zone 2 from 120, zone 4 from 160.
    private let zones = HeartRateZones(percentOfMax: 200)

    // MARK: 1. Coefficients

    func testTheFormulaReproducesHandComputedValuesForEachSex() {
        // men, 40, RHR 52, PA 7.5: 40 + (0.155·(52−57.8) − 0.226·(7.5−3.75)) / 0.296
        let men = 40 + (0.155 * (52 - 57.8) - 0.226 * (7.5 - 3.75)) / 0.296
        XCTAssertEqual(men, 34.10, accuracy: 0.01)
        XCTAssertEqual(BodyAge.estimate(age: 40, sex: .male, rhr: 52, pa: 7.5), men, accuracy: 0.01)
        // women, 50, RHR 70, PA 1.0: 50 + (0.114·(70−61.3) − 0.198·(1.0−3.75)) / 0.247
        let women = 50 + (0.114 * (70 - 61.3) - 0.198 * (1.0 - 3.75)) / 0.247
        XCTAssertEqual(women, 56.22, accuracy: 0.01)
        XCTAssertEqual(BodyAge.estimate(age: 50, sex: .female, rhr: 70, pa: 1.0), women, accuracy: 0.01)
        // The average peer is their own age.
        XCTAssertEqual(BodyAge.estimate(age: 33, sex: .male, rhr: 57.8, pa: 3.75), 33, accuracy: 0.01)
        XCTAssertEqual(BodyAge.estimate(age: 33, sex: .female, rhr: 61.3, pa: 3.75), 33, accuracy: 0.01)
    }

    func testEachSexUsesItsOwnCoefficientSet() {
        XCTAssertEqual(BodyAge.coefficients(.male), BodyAge.men)
        XCTAssertEqual(BodyAge.coefficients(.female), BodyAge.women)
        XCTAssertEqual(BodyAge.men.ageC, 0.296)
        XCTAssertEqual(BodyAge.women.ageC, 0.247)
        XCTAssertEqual(BodyAge.men.rhrRef, 57.8)
        XCTAssertEqual(BodyAge.women.rhrRef, 61.3)
        XCTAssertNotEqual(BodyAge.estimate(age: 40, sex: .male, rhr: 52, pa: 7.5),
                          BodyAge.estimate(age: 40, sex: .female, rhr: 52, pa: 7.5))
    }

    // MARK: 2. Waist cancels

    func testTheWaistCancelsWhateverItIs() {
        for sex in BiologicalSex.allCases {
            let c = BodyAge.coefficients(sex)
            for (age, rhr, pa) in [(40.0, 52.0, 7.5), (65.0, 72.0, 0.1), (25.0, 48.0, 15.0)] {
                let closed = BodyAge.estimate(age: age, sex: sex, rhr: rhr, pa: pa)
                for waist in [60.0, 85.0, 110.0, 140.0] {
                    let user = BodyAge.vo2Peak(sex: sex, age: age, pa: pa, waistCm: waist, rhr: rhr)
                    // The age at which a peer with the same waist, RHRref and PAref has that VO2.
                    let peerAge = (c.intercept + c.paC * BodyAge.paRef - c.wcC * waist - c.rhrC * c.rhrRef - user) / c.ageC
                    XCTAssertEqual(peerAge, closed, accuracy: 1e-9, "\(sex) waist \(waist)")
                }
            }
        }
    }

    // MARK: 3. PA index

    func testFrequencyBucketEdges() {
        XCTAssertEqual(BodyAge.frequencyScore(sessionDays: 0), 0)
        XCTAssertEqual(BodyAge.frequencyScore(sessionDays: 1), 1)
        XCTAssertEqual(BodyAge.frequencyScore(sessionDays: 2), 2.5)
        XCTAssertEqual(BodyAge.frequencyScore(sessionDays: 4), 2.5)
        XCTAssertEqual(BodyAge.frequencyScore(sessionDays: 5), 5)
        XCTAssertEqual(BodyAge.frequencyScore(sessionDays: 7), 5)
    }

    func testIntensityAtExactlyHalf() {
        XCTAssertEqual(BodyAge.intensityScore(highShare: 0.5, moderateShare: 0.5), 3)
        XCTAssertEqual(BodyAge.intensityScore(highShare: 0.49, moderateShare: 0.5), 2)
        XCTAssertEqual(BodyAge.intensityScore(highShare: 0.49, moderateShare: 0.49), 1)
    }

    func testIntensityFromTheSessionMinutesZones() {
        // 20 min: 10 in zone 4 (160 bpm), 10 in zone 1 (100 bpm) → exactly half high → 3.
        let half = [piece(-1, from: 600, to: 610, bpm: 160), piece(-1, from: 610, to: 620, bpm: 100)]
        let s = BodyAge.sessions(pieces: half, workouts: [], hr: [], zones: zones)
        XCTAssertEqual(s.count, 1)
        let window = DateInterval(start: day(-7), end: day(0))
        XCTAssertEqual(BodyAge.activityIndex(sessions: s, window: window, calendar: cal).intensity, 3)
        // 9 high + 11 easy: not half → zones 2–5 share is 9/20 too → 1.
        let less = [piece(-1, from: 600, to: 609, bpm: 160), piece(-1, from: 609, to: 620, bpm: 100)]
        let s2 = BodyAge.sessions(pieces: less, workouts: [], hr: [], zones: zones)
        XCTAssertEqual(BodyAge.activityIndex(sessions: s2, window: window, calendar: cal).intensity, 1)
        // 10 in zone 2 + 10 in zone 1 → 2.
        let mod = [piece(-1, from: 600, to: 610, bpm: 125), piece(-1, from: 610, to: 620, bpm: 100)]
        let s3 = BodyAge.sessions(pieces: mod, workouts: [], hr: [], zones: zones)
        XCTAssertEqual(BodyAge.activityIndex(sessions: s3, window: window, calendar: cal).intensity, 2)
    }

    func testDurationBucketEdges() {
        XCTAssertEqual(BodyAge.durationScore(medianMinutes: 14), 0.1)
        XCTAssertEqual(BodyAge.durationScore(medianMinutes: 15), 0.38)
        XCTAssertEqual(BodyAge.durationScore(medianMinutes: 29), 0.38)
        XCTAssertEqual(BodyAge.durationScore(medianMinutes: 30), 0.75)
        XCTAssertEqual(BodyAge.durationScore(medianMinutes: 60), 0.75)
        XCTAssertEqual(BodyAge.durationScore(medianMinutes: 61), 1.0)
    }

    func testANineMinuteRunIsNotASession() {
        XCTAssertTrue(BodyAge.sessions(pieces: [piece(-1, from: 600, to: 609)], workouts: [], hr: [], zones: zones).isEmpty)
        XCTAssertEqual(BodyAge.sessions(pieces: [piece(-1, from: 600, to: 610)], workouts: [], hr: [], zones: zones).count, 1)
    }

    func testAFiveMinuteGapJoinsAndASixMinuteGapSplits() {
        let joined = BodyAge.sessions(pieces: [piece(-1, from: 600, to: 606), piece(-1, from: 611, to: 617)],
                                      workouts: [], hr: [], zones: zones)
        XCTAssertEqual(joined.count, 1)
        XCTAssertEqual(joined.first?.minutes ?? 0, 12, accuracy: 1e-9)
        let split = BodyAge.sessions(pieces: [piece(-1, from: 600, to: 606), piece(-1, from: 612, to: 618)],
                                     workouts: [], hr: [], zones: zones)
        XCTAssertTrue(split.isEmpty, "two 6-minute runs are neither a session")
    }

    func testAWorkoutOverlappingExerciseMinutesCountsOnce() {
        // A 40-minute workout with exercise minutes all through it and 5 minutes either side.
        let workout = DateInterval(start: at(-2, 600), end: at(-2, 640))
        let pieces = [piece(-2, from: 595, to: 645, bpm: 130)]
        let hr = stride(from: 600.0, to: 640.0, by: 1).map { HRSample(bpm: 130, start: at(-2, $0), end: at(-2, $0 + 1)) }
        let s = BodyAge.sessions(pieces: pieces, workouts: [workout], hr: hr, zones: zones)
        XCTAssertEqual(s.count, 1, "the 5-minute edges are under 10 minutes each: only the workout")
        XCTAssertTrue(s[0].isWorkout)
        XCTAssertEqual(s[0].minutes, 40, accuracy: 1e-9)
        let total = s.reduce(0) { $0 + $1.minutes }
        XCTAssertEqual(total, 40, accuracy: 1e-9, "never workout + exercise minutes")
        let index = BodyAge.activityIndex(sessions: s, window: DateInterval(start: day(-7), end: day(0)), calendar: cal)
        XCTAssertEqual(index.sessionDays, 1)
        XCTAssertEqual(index.medianSessionMinutes ?? 0, 40, accuracy: 1e-9)
        XCTAssertEqual(index.intensity, 2)
    }

    func testOverlappingWorkoutsFromTwoAppsMergeIntoOneSession() {
        // The same 50-minute lift logged by a watch (10:00–10:50) and by another app (10:02–10:45), and
        // a separate run that starts exactly when the lift ends, plus a zero-length entry.
        let watch = DateInterval(start: at(-2, 600), end: at(-2, 650))
        let app = DateInterval(start: at(-2, 602), end: at(-2, 645))
        let run = DateInterval(start: at(-2, 650), end: at(-2, 680))
        let empty = DateInterval(start: at(-3, 600), duration: 0)
        let merged = BodyAge.mergedWorkouts([run, app, empty, watch])
        XCTAssertEqual(merged, [watch, run], "overlap merges, touching end to start stays apart, empty is dropped")
        // A partial overlap extends the first interval to the later end.
        let late = DateInterval(start: at(-2, 640), end: at(-2, 655))
        XCTAssertEqual(BodyAge.mergedWorkouts([watch, late]), [DateInterval(start: at(-2, 600), end: at(-2, 655))])
        XCTAssertEqual(BodyAge.mergedWorkouts([]), [])

        // Unmerged, the double-logged lift would be two sessions and drag the median down.
        let s = BodyAge.sessions(pieces: [], workouts: BodyAge.mergedWorkouts([watch, app]), hr: [], zones: zones)
        XCTAssertEqual(s.count, 1)
        XCTAssertEqual(s[0].minutes, 50, accuracy: 1e-9)
    }

    func testFourLiftsAndARunLoggedElsewhereLiftTheIndexOffItsFloor() {
        // A lifter whose heart rate rarely trips exercise minutes: only 8-minute bursts (no session) on
        // 5 days. Counted as workouts, four 60-minute lifts and a 40-minute run are 5 session days.
        let bursts = [-1, -2, -3, -5, -6].map { piece($0, from: 900, to: 908, bpm: 125) }
        let window = BodyAge.activityWindow(before: day(0), calendar: cal)
        let without = BodyAge.activityIndex(sessions: BodyAge.sessions(pieces: bursts, workouts: [], hr: [], zones: zones),
                                            window: window, calendar: cal)
        XCTAssertEqual(without.value, 0)
        let lifts = [-1, -3, -5, -6].map { DateInterval(start: at($0, 600), end: at($0, 660)) }
        let run = DateInterval(start: at(-2, 420), end: at(-2, 460))
        let hr = (lifts + [run]).flatMap { w in
            stride(from: w.start.timeIntervalSince1970, to: w.end.timeIntervalSince1970, by: 60).map {
                HRSample(bpm: 130, start: Date(timeIntervalSince1970: $0), end: Date(timeIntervalSince1970: $0 + 60))
            }
        }
        let with = BodyAge.activityIndex(
            sessions: BodyAge.sessions(pieces: bursts, workouts: BodyAge.mergedWorkouts(lifts + [run]), hr: hr, zones: zones),
            window: window, calendar: cal)
        XCTAssertEqual(with.sessionDays, 5)
        XCTAssertEqual(with.medianSessionMinutes ?? 0, 60, accuracy: 1e-9)
        XCTAssertEqual(with.value, 5 * 2 * 0.75, accuracy: 1e-9)
    }

    func testTheIndexMultipliesTheThreeAndCountsDaysInTheWindowOnly() {
        // 30-minute zone-2 sessions on 3 days of the window, one more before it.
        let pieces = [-1, -3, -5, -9].map { piece($0, from: 600, to: 630, bpm: 125) }
        let s = BodyAge.sessions(pieces: pieces, workouts: [], hr: [], zones: zones)
        let index = BodyAge.activityIndex(sessions: s, window: BodyAge.activityWindow(before: day(0), calendar: cal),
                                          calendar: cal)
        XCTAssertEqual(index.sessionDays, 3)
        XCTAssertEqual(index.value, 2.5 * 2 * 0.75, accuracy: 1e-9)
        let none = BodyAge.activityIndex(sessions: [], window: BodyAge.activityWindow(before: day(0), calendar: cal),
                                         calendar: cal)
        XCTAssertEqual(none.value, 0)
    }

    // MARK: 4. Gates

    private func rhr(days: [Int], bpm: Double = 55) -> [RestingHR.DailyValue] {
        days.map { RestingHR.DailyValue(day: day($0), bpm: bpm) }
    }

    private func inputs(rhrDays: [Int] = Array(-13...0), activity: [Int] = Array(-7...(-1)),
                        age: Int? = 40, sex: BiologicalSex? = .male, pa: Double = 3.75) -> BodyAge.DayInputs {
        BodyAge.DayInputs(day: day(0), age: age, sex: sex, restingHR: rhr(days: rhrDays),
                          activityDays: Set(activity.map(day)), pa: pa)
    }

    func testThirteenRestingHRDaysAreGatedAndFourteenPass() {
        XCTAssertEqual(BodyAge.evaluate(inputs(rhrDays: Array(-12...0)), calendar: cal), .gated(.restingHRDays(13)))
        guard case .estimate = BodyAge.evaluate(inputs(rhrDays: Array(-13...0)), calendar: cal) else {
            return XCTFail("14 days pass")
        }
        // Days older than 30 don't count.
        XCTAssertEqual(BodyAge.evaluate(inputs(rhrDays: Array(-12...0) + [-30, -31]), calendar: cal),
                       .gated(.restingHRDays(13)))
        XCTAssertEqual(BodyAge.evaluate(inputs(rhrDays: Array(-12...0) + [-29]), calendar: cal),
                       .estimate(.init(rawEstimate: BodyAge.estimate(age: 40, sex: .male, rhr: 55, pa: 3.75),
                                       rhr: 55, pa: 3.75)))
    }

    func testSixActivityDaysAreGatedAndSevenPass() {
        XCTAssertEqual(BodyAge.evaluate(inputs(activity: Array(-6...(-1))), calendar: cal), .gated(.activityDays(6)))
        XCTAssertEqual(BodyAge.evaluate(inputs(activity: Array(-6...0)), calendar: cal), .gated(.activityDays(6)),
                       "today is not a complete day")
        guard case .estimate = BodyAge.evaluate(inputs(activity: Array(-7...(-1))), calendar: cal) else {
            return XCTFail("7 days pass")
        }
    }

    func testUnsetAgeOrSexGivesNoNumberWithItsReason() {
        XCTAssertEqual(BodyAge.evaluate(inputs(age: nil), calendar: cal), .gated(.ageNotSet))
        XCTAssertEqual(BodyAge.evaluate(inputs(sex: nil), calendar: cal), .gated(.sexNotSet))
        XCTAssertEqual(BodyAge.evaluate(inputs(age: nil, sex: nil), calendar: cal), .gated(.ageNotSet))
    }

    func testNoDataInSevenDaysIsStale() {
        XCTAssertEqual(BodyAge.evaluate(inputs(rhrDays: Array(-29...(-8))), calendar: cal), .gated(.stale))
        XCTAssertEqual(BodyAge.evaluate(inputs(activity: []), calendar: cal), .gated(.stale))
    }

    func testRestingHRIsTheMedianOfTheLastSevenDailyValues() {
        // Days −6…0: 50, 52, 54, 56, 58, 60, 90 (newest). The median is 56, not the newest 90.
        var values = [50.0, 52, 54, 56, 58, 60, 90].enumerated().map {
            RestingHR.DailyValue(day: day($0.offset - 6), bpm: $0.element)
        }
        values += (-20...(-7)).map { RestingHR.DailyValue(day: day($0), bpm: 40) }
        XCTAssertEqual(BodyAge.restingHRInput(values, day: day(0), calendar: cal), 56)
        var i = inputs()
        i.restingHR = values
        guard case .estimate(let r) = BodyAge.evaluate(i, calendar: cal) else { return XCTFail() }
        XCTAssertEqual(r.rhr, 56)
    }

    // MARK: 5. Smoothing and clamps

    func testTheFirstValueIsTheFirstEstimate() {
        XCTAssertEqual(BodyAge.smoothed(previous: nil, raw: 37.5, age: 40), 37.5)
    }

    func testTheShownValueNeverMovesMoreThanTwelvePercentOfTheGap() {
        var shown: Double? = nil
        let raws = [40.0, 30, 30, 50, 52, 28, 45, 45, 44, 31]
        for raw in raws {
            let next = BodyAge.smoothed(previous: shown, raw: raw, age: 40)
            if let prev = shown {
                XCTAssertLessThanOrEqual(abs(next - prev), 0.12 * abs(raw - prev) + 1e-9)
                XCTAssertEqual(next, prev + 0.12 * (raw - prev), accuracy: 1e-9)
            }
            shown = next
        }
    }

    func testTheShownValueIsClampedToTwentyToEightyAndFifteenYears() {
        XCTAssertEqual(BodyAge.clamp(10, age: 40), 25)
        XCTAssertEqual(BodyAge.clamp(70, age: 40), 55)
        XCTAssertEqual(BodyAge.clamp(10, age: 22), 20)
        XCTAssertEqual(BodyAge.clamp(95, age: 75), 80)
        XCTAssertEqual(BodyAge.clamp(41.5, age: 40), 41.5)
        XCTAssertEqual(BodyAge.smoothed(previous: nil, raw: 10, age: 40), 25)
    }

    // MARK: Habit rows

    func testHabitRowsAreBetterTypicalOrWorse() {
        XCTAssertEqual(BodyAge.sleepRow(asleepMinutes: [480, 480, 480], needMin: 470)?.verdict, .better)
        XCTAssertEqual(BodyAge.sleepRow(asleepMinutes: [450, 450, 450], needMin: 470)?.verdict, .typical)
        XCTAssertEqual(BodyAge.sleepRow(asleepMinutes: [400, 400, 400], needMin: 470)?.verdict, .worse)
        XCTAssertNil(BodyAge.sleepRow(asleepMinutes: [480, 480], needMin: 470))
        XCTAssertEqual(BodyAge.stepsRow(dailySteps: [9000, 9000, 9000], goal: 8000)?.verdict, .better)
        XCTAssertEqual(BodyAge.stepsRow(dailySteps: [6000, 6000, 6000], goal: 8000)?.verdict, .typical)
        XCTAssertEqual(BodyAge.stepsRow(dailySteps: [3000, 3000, 3000], goal: 8000)?.verdict, .worse)
        XCTAssertEqual(BodyAge.hrvNorm(age: 40), 40)
        XCTAssertEqual(BodyAge.hrvNorm(age: 80), 20)
        XCTAssertEqual(BodyAge.hrvRow(nightlyRMSSD: [50, 50, 50], age: 40)?.verdict, .better)
        XCTAssertEqual(BodyAge.hrvRow(nightlyRMSSD: [40, 40, 40], age: 40)?.verdict, .typical)
        XCTAssertEqual(BodyAge.hrvRow(nightlyRMSSD: [30, 30, 30], age: 40)?.verdict, .worse)
        XCTAssertEqual(BodyAge.activityRow(pa: 5).verdict, .better)
        XCTAssertEqual(BodyAge.activityRow(pa: 3.75).verdict, .typical)
        XCTAssertEqual(BodyAge.activityRow(pa: 0.75).verdict, .worse)
    }

    func testBedtimeSpreadBandsAndTheMidnightWrap() {
        // 23:30, 00:00, 00:30: a 30-minute spread across midnight, not 12 hours.
        let wrap = BodyAge.circularSDMinutes([1410, 0, 30])!
        XCTAssertEqual(wrap, 24.5, accuracy: 1)
        XCTAssertEqual(BodyAge.bedtimeRow(onsetMinutes: [1410, 0, 30])?.verdict, .better)
        XCTAssertEqual(BodyAge.bedtimeRow(onsetMinutes: [1350, 0, 90])?.verdict, .typical)
        XCTAssertEqual(BodyAge.bedtimeRow(onsetMinutes: [1260, 60, 240, 1320])?.verdict, .worse)
    }
}
