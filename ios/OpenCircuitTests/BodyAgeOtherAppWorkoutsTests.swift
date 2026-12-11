import XCTest
import OpenCircuitKit
@testable import OpenCircuit

/// Body age counts every app's workouts from Apple Health, read only (decision 105k): a lift logged in
/// another app raises the activity index, one session two apps logged counts once, and the activity row
/// says how many were counted. SYNTHETIC values on fixed past days.
final class BodyAgeOtherAppWorkoutsTests: XCTestCase {

    private let cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()
    private var day0: Date { cal.date(from: DateComponents(year: 2025, month: 6, day: 30))! }
    private func day(_ n: Int) -> Date { cal.date(byAdding: .day, value: n, to: day0)! }
    private func at(_ n: Int, hour: Double) -> Date { day(n).addingTimeInterval(hour * 3600) }
    private var now: Date { day(0).addingTimeInterval(20 * 3600) }

    private func profile() -> BodyAgeLoader.Profile {
        BodyAgeLoader.Profile(age: 40, sex: .male,
                              profile: UserProfile(age: 40, weightKg: 70, heightCm: 175, sex: .male, manualMaxHR: nil),
                              zoneSettings: .standard, goals: GoalHistory.Goals(), nextWake: nil)
    }

    /// 20 days of sleep HR 54 and day HR 75 every 10 minutes, 8000 steps, never any exercise minutes. The
    /// heart rate is the same in every case; only the workout list differs, so resting HR can't move.
    private func inputs(workouts: [DateInterval], otherAppOnly: [DateInterval]) -> BodyAgeLoader.Inputs {
        var hr: [HRSample] = []
        var stepsByDay: [Date: Int] = [:]
        var inBed: [DateInterval] = []
        for n in (-20)...0 {
            let d = day(n)
            let bed = DateInterval(start: d.addingTimeInterval(-2 * 3600), end: d.addingTimeInterval(6 * 3600))
            inBed.append(bed)
            for m in stride(from: 0.0, to: 8 * 60, by: 5) {
                hr.append(HRSample(bpm: 54, start: bed.start.addingTimeInterval(m * 60), end: bed.start.addingTimeInterval(m * 60 + 300)))
            }
            for m in stride(from: 9 * 60.0, to: 21 * 60, by: 10) {
                let start = d.addingTimeInterval(m * 60)
                hr.append(HRSample(bpm: 75, start: start, end: start.addingTimeInterval(600)))
            }
            stepsByDay[d] = 8000
        }
        var i = BodyAgeLoader.Inputs(hr: hr.sorted { $0.start < $1.start }, reportedRHR: [], stepsByDay: stepsByDay,
                                     stepWindows: [], inBed: inBed, nights: [], naps: [], nightlyHRV: [:],
                                     activityIntervals: [], workouts: workouts)
        i.otherAppWorkouts = otherAppOnly
        return i
    }

    /// Four 1-hour lifts in each week, logged by another app.
    private var lifts: [DateInterval] {
        stride(from: -20, through: -1, by: 1).filter { [1, 2, 4, 5].contains((-$0) % 7) }
            .map { DateInterval(start: at($0, hour: 10), end: at($0, hour: 11)) }
    }

    func testWorkoutSetMergesOverlapsAndKeepsOnlyOtherAppOnesAsOtherApp() {
        let ours = DateInterval(start: at(-2, hour: 10), end: at(-2, hour: 11))
        let sameLiftElsewhere = DateInterval(start: at(-2, hour: 10.05), end: at(-2, hour: 10.9))
        let bevelRun = DateInterval(start: at(-3, hour: 7), end: at(-3, hour: 7.5))
        let set = BodyAgeLoader.workoutSet(own: [ours], others: [sameLiftElsewhere, bevelRun])
        XCTAssertEqual(set.merged, [bevelRun, ours], "the lift two apps logged is one workout")
        XCTAssertEqual(set.otherAppOnly, [bevelRun], "a workout OpenCircuit also has is not 'from other apps'")
        XCTAssertEqual(BodyAgeLoader.workoutSet(own: [], others: []), .init(merged: [], otherAppOnly: []))
    }

    func testOtherAppLiftsRaiseTheActivityIndexAndLowerBodyAge() {
        let none = BodyAgeLoader.compute(inputs(workouts: [], otherAppOnly: []), profile: profile(), history: [],
                                         now: now, calendar: cal).summary
        let set = BodyAgeLoader.workoutSet(own: [], others: lifts)
        let with = BodyAgeLoader.compute(inputs(workouts: set.merged, otherAppOnly: set.otherAppOnly), profile: profile(),
                                         history: [], now: now, calendar: cal).summary
        XCTAssertEqual(none.state, .normal)
        XCTAssertEqual(with.state, .normal)
        XCTAssertEqual(none.activity?.value ?? -1, 0, accuracy: 1e-9)
        XCTAssertEqual(with.activity?.sessionDays, 4)
        // 4 days → 2.5; no zone data inside the workouts → intensity 1; 60-minute median → 0.75.
        XCTAssertEqual(with.activity?.value ?? 0, 2.5 * 1 * 0.75, accuracy: 1e-9)
        XCTAssertLessThan(with.shown ?? 99, none.shown ?? 0)
        XCTAssertEqual(with.workoutsCounted, 4)
        XCTAssertEqual(with.otherAppWorkoutsCounted, 4)
        XCTAssertEqual(none.workoutsCounted, 0)
    }

    func testALiftTwoAppsLoggedCountsOnce() {
        let once = BodyAgeLoader.workoutSet(own: lifts, others: [])
        let twice = BodyAgeLoader.workoutSet(own: lifts, others: lifts.map {
            DateInterval(start: $0.start.addingTimeInterval(120), end: $0.end.addingTimeInterval(-60))
        })
        XCTAssertEqual(once.merged, twice.merged)
        let a = BodyAgeLoader.compute(inputs(workouts: once.merged, otherAppOnly: once.otherAppOnly), profile: profile(),
                                      history: [], now: now, calendar: cal).summary
        let b = BodyAgeLoader.compute(inputs(workouts: twice.merged, otherAppOnly: twice.otherAppOnly), profile: profile(),
                                      history: [], now: now, calendar: cal).summary
        XCTAssertEqual(a.entries, b.entries)
        XCTAssertEqual(b.workoutsCounted, 4)
        XCTAssertEqual(b.otherAppWorkoutsCounted, 0)
    }

    func testTheLoaderReadsEveryAppsWorkoutsNotOnlyItsOwn() throws {
        // `load` must take its workouts from the all-source read; the own-only reader is the fallback alone.
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../OpenCircuit/BodyAge/BodyAgeLoader.swift").standardized
        let code = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        XCTAssertTrue(code.contains("let workouts = await healthWorkouts("))
        XCTAssertTrue(code.contains("StrapDetectedWorkouts.healthHistory(span)"))
        XCTAssertEqual(code.components(separatedBy: "WorkoutHistoryReader()").count - 1, 1,
                       "the own-only reader is used once, as the fallback")
    }

    @MainActor
    func testTheActivityRowSaysHowManyWorkoutsCounted() throws {
        try XCTSkipUnless(Locale.preferredLanguages.first?.hasPrefix("en") ?? true)
        XCTAssertEqual(BodyAgeCopy.workoutsNote(counted: 3, otherApps: 0), "Workouts counted in the last 7 days: 3")
        XCTAssertEqual(BodyAgeCopy.workoutsNote(counted: 5, otherApps: 4),
                       "Workouts counted in the last 7 days: 5, from other apps: 4")
        XCTAssertTrue(BodyAgeCopy.workoutsNote(counted: 0, otherApps: 0).contains("read Workouts in the Health app"))
        XCTAssertTrue(BodyAgeCopy.methodLines.contains(BodyAgeCopy.workoutsMethod))
        XCTAssertTrue(BodyAgeCopy.workoutsMethod.contains("never written back"))
        XCTAssertFalse(BodyAgeCopy.sourcesMethod.contains("recorded workouts"))
    }
}
