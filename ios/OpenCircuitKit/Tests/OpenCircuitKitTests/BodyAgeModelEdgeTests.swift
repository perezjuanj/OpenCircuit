import XCTest
@testable import OpenCircuitKit

/// Body age model edges (decision 105): hand-computed cases per sex, gates that cannot be bypassed, the bounded
/// smoothing step and the clamps, and the session rule. From the PR #433 review. SYNTHETIC values only.
final class BodyAgeModelEdgeTests: XCTestCase {

    private var cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()
    private lazy var day0: Date = cal.date(from: DateComponents(year: 2025, month: 3, day: 10))!
    private func day(_ offset: Int) -> Date { cal.date(byAdding: .day, value: offset, to: day0)! }
    private func at(_ offset: Int, _ minutes: Double) -> Date { day(offset).addingTimeInterval(minutes * 60) }
    private let zones = HeartRateZones(percentOfMax: 200)

    // Point 1: hand-computed (python, independent of the app) from the decision's coefficients.
    func testHandComputedThreeCasesPerSex() {
        let cases: [(BiologicalSex, Double, Double, Double, Double)] = [
            (.male, 30, 65, 1.0, 35.8699), (.male, 55, 48, 15, 41.2787), (.male, 45, 57.8, 0, 47.8632),
            (.female, 30, 75, 0.1, 39.2490), (.female, 60, 55, 7.5, 54.0862), (.female, 25, 61.3, 3.75, 25.0),
        ]
        for (sex, age, rhr, pa, expected) in cases {
            XCTAssertEqual(BodyAge.estimate(age: age, sex: sex, rhr: rhr, pa: pa), expected, accuracy: 0.001,
                           "\(sex) \(age) \(rhr) \(pa)")
        }
        XCTAssertEqual(BodyAge.paRef, 3.75)
        XCTAssertEqual(BodyAge.men.rhrRef, 57.8)
        XCTAssertEqual(BodyAge.women.rhrRef, 61.3)
        XCTAssertEqual(BodyAge.men.intercept, 100.27)
        XCTAssertEqual(BodyAge.women.intercept, 74.736)
        XCTAssertEqual(BodyAge.men.wcC, 0.369)
        XCTAssertEqual(BodyAge.women.wcC, 0.259)
    }

    // Point 2: gates.
    private func inputs(rhrDays: [Int], activity: [Int], age: Int? = 40, sex: BiologicalSex? = .female) -> BodyAge.DayInputs {
        BodyAge.DayInputs(day: day(0), age: age, sex: sex,
                          restingHR: rhrDays.map { .init(day: day($0), bpm: 60) },
                          activityDays: Set(activity.map(day)), pa: 3.75)
    }

    func testGatesCannotBeBypassed() {
        // 13 RHR days spread over 30, with a full activity week.
        let thirteen = [0, -2, -4, -6, -8, -10, -12, -14, -16, -18, -20, -22, -24]
        XCTAssertEqual(BodyAge.evaluate(inputs(rhrDays: thirteen, activity: Array(-7...(-1))), calendar: cal),
                       .gated(.restingHRDays(13)))
        // Duplicate RHR entries for one day do not count twice.
        let dup = thirteen + [0, 0, -2]
        XCTAssertEqual(BodyAge.evaluate(inputs(rhrDays: dup, activity: Array(-7...(-1))), calendar: cal),
                       .gated(.restingHRDays(13)))
        // A future-dated RHR value does not count.
        XCTAssertEqual(BodyAge.evaluate(inputs(rhrDays: thirteen + [1], activity: Array(-7...(-1))), calendar: cal),
                       .gated(.restingHRDays(13)))
        // 6 activity days with a gap in the middle, plus two today stamps at different times.
        var i = inputs(rhrDays: Array(-20...0), activity: [-7, -6, -5, -3, -2, -1])
        i.activityDays.insert(day(0).addingTimeInterval(3600))
        i.activityDays.insert(day(-1).addingTimeInterval(7200))   // same day as -1, different time
        XCTAssertEqual(BodyAge.evaluate(i, calendar: cal), .gated(.activityDays(6)))
        XCTAssertEqual(BodyAge.evaluate(inputs(rhrDays: Array(-20...0), activity: Array(-7...(-1)), age: nil), calendar: cal),
                       .gated(.ageNotSet))
        XCTAssertEqual(BodyAge.evaluate(inputs(rhrDays: Array(-20...0), activity: Array(-7...(-1)), sex: nil), calendar: cal),
                       .gated(.sexNotSet))
    }

    // Point 2: the EMA can't jump, clamps hold, through a long noisy chain.
    func testEMAStepIsBoundedAndClampsHold() {
        var shown: Double? = nil
        var x: UInt64 = 0x9E3779B97F4A7C15
        for _ in 0..<500 {
            x = x &* 6364136223846793005 &+ 1442695040888963407
            let raw = Double(x >> 40) / Double(1 << 24) * 140 - 20   // −20 … 120
            let next = BodyAge.smoothed(previous: shown, raw: raw, age: 30)
            XCTAssertTrue((20...80).contains(next))
            XCTAssertTrue((15...45).contains(next))
            if let prev = shown { XCTAssertLessThanOrEqual(abs(next - prev), 0.12 * abs(raw - prev) + 1e-9) }
            shown = next
        }
    }

    // Point 1: session rule word for word.
    func testSessionRuleEdges() {
        // Ten one-minute pieces with 5-minute gaps: 10 exercise minutes, a session.
        let tenWithGaps = (0..<10).map { k -> ExerciseMinutes.ElevatedPiece in
            .init(start: at(-1, 600 + Double(k) * 6), end: at(-1, 601 + Double(k) * 6), bpm: 130)
        }
        XCTAssertEqual(BodyAge.sessions(pieces: tenWithGaps, workouts: [], hr: [], zones: zones).count, 1)
        // Exercise minutes partly inside a workout: the inside part never counts again.
        let w = DateInterval(start: at(-1, 600), end: at(-1, 630))
        let piece = ExerciseMinutes.ElevatedPiece(start: at(-1, 590), end: at(-1, 650), bpm: 130)
        let s = BodyAge.sessions(pieces: [piece], workouts: [w], hr: [], zones: zones)
        let total = s.reduce(0) { $0 + $1.minutes }
        XCTAssertEqual(total, 30 + 10 + 20, accuracy: 1e-9, "workout 30 + 10 before + 20 after, each counted once")
        XCTAssertEqual(s.count, 3)
        XCTAssertEqual(s.filter(\.isWorkout).count, 1)
    }
}
