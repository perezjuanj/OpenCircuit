import XCTest
import OpenCircuitKit
@testable import OpenCircuit

/// Body age loader rules (decision 105): the habit rows never change the number (105c), a profile left at its
/// defaults gives no age or sex (105b), and trimmed samples keep the older history (105d). From the PR #433
/// review. SYNTHETIC values on fixed past days.
final class BodyAgeHabitsAndProfileGateTests: XCTestCase {

    private let cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()
    private var day0: Date { cal.date(from: DateComponents(year: 2025, month: 6, day: 30))! }
    private func day(_ n: Int) -> Date { cal.date(byAdding: .day, value: n, to: day0)! }

    private func profile(age: Int? = 40, sex: BiologicalSex? = .male) -> BodyAgeLoader.Profile {
        BodyAgeLoader.Profile(age: age, sex: sex,
                              profile: UserProfile(age: age ?? 35, weightKg: 70, heightCm: 175, sex: sex ?? .male, manualMaxHR: nil),
                              zoneSettings: .standard, goals: GoalHistory.Goals(), nextWake: nil)
    }

    /// Same shape as BodyAgeTileTests.inputs: sleep HR 54, day HR 75, 30 min at 130 every other day, 8000 steps.
    private func inputs(days: Int = 20, asleep: Int = 450, steps: Int = 8000, hrv: Double? = nil,
                        onsetJitter: Bool = false) -> BodyAgeLoader.Inputs {
        var hr: [HRSample] = []
        var stepsByDay: [Date: Int] = [:]
        var inBed: [DateInterval] = []
        var nights: [SleepNeed.Night] = []
        var nightlyHRV: [Date: Double] = [:]
        for n in (-days)...0 {
            let d = day(n)
            let bed = DateInterval(start: d.addingTimeInterval(-2 * 3600), end: d.addingTimeInterval(6 * 3600))
            inBed.append(bed)
            let onset = onsetJitter ? bed.start.addingTimeInterval(Double((n % 3) * 3600)) : bed.start
            nights.append(SleepNeed.Night(wake: bed.end, inBedStart: bed.start, sleepOnset: onset, asleepMin: asleep))
            if let hrv { nightlyHRV[d] = hrv }
            for m in stride(from: 0.0, to: 8 * 60, by: 5) {
                hr.append(HRSample(bpm: 54, start: bed.start.addingTimeInterval(m * 60), end: bed.start.addingTimeInterval(m * 60 + 300)))
            }
            for m in stride(from: 9 * 60.0, to: 21 * 60, by: 10) {
                hr.append(HRSample(bpm: 75, start: d.addingTimeInterval(m * 60), end: d.addingTimeInterval(m * 60 + 600)))
            }
            if n % 2 == 0 {
                for m in stride(from: 18 * 60.0, to: 18 * 60 + 30, by: 1) {
                    hr.append(HRSample(bpm: 130, start: d.addingTimeInterval(m * 60), end: d.addingTimeInterval(m * 60 + 60)))
                }
            }
            stepsByDay[d] = steps
        }
        return BodyAgeLoader.Inputs(hr: hr, reportedRHR: [], stepsByDay: stepsByDay, stepWindows: [], inBed: inBed,
                                    nights: nights, naps: [], nightlyHRV: nightlyHRV, activityIntervals: [], workouts: [])
    }

    // Point 4 (105c): habit-row inputs never change the number.
    func testHabitRowInputsNeverChangeTheNumber() {
        let now = day(0).addingTimeInterval(20 * 3600)
        let base = BodyAgeLoader.compute(inputs(), profile: profile(), history: [], now: now, calendar: cal).summary
        XCTAssertEqual(base.state, .normal)
        XCTAssertFalse(base.entries.isEmpty)
        let variants = [inputs(asleep: 300), inputs(steps: 2000), inputs(hrv: 15), inputs(hrv: 90),
                        inputs(asleep: 600, steps: 20000, hrv: 80, onsetJitter: true)]
        var habitSets: Set<[String]> = []
        for v in variants {
            let s = BodyAgeLoader.compute(v, profile: profile(), history: [], now: now, calendar: cal).summary
            XCTAssertEqual(s.entries, base.entries, "a habit input moved the stored number")
            XCTAssertEqual(s.shown, base.shown)
            habitSets.insert(s.habits.map { "\($0.habit.rawValue)=\($0.verdict.rawValue)" })
        }
        XCTAssertGreaterThan(habitSets.count, 1, "the rows themselves did change")
    }

    // Point 2 (105b): the app-side "Not set" predicate yields no age/sex.
    @MainActor
    func testDefaultedProfileGivesNoAgeOrSex() throws {
        let name = "body-age-probe-\(UUID().uuidString)"
        let d = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { d.removePersistentDomain(forName: name) }
        var p = BodyAgeLoader.profileFromDefaults(d)
        XCTAssertNil(p.age); XCTAssertNil(p.sex)
        d.set(52, forKey: ProfileDefaultsStatus.ageKey)
        p = BodyAgeLoader.profileFromDefaults(d)
        XCTAssertEqual(p.age, 52); XCTAssertNil(p.sex)
        d.removeObject(forKey: ProfileDefaultsStatus.ageKey)
        d.set(BiologicalSex.female.rawValue, forKey: ProfileDefaultsStatus.sexKey)
        p = BodyAgeLoader.profileFromDefaults(d)
        XCTAssertNil(p.age); XCTAssertEqual(p.sex, .female)
        d.set(52, forKey: ProfileDefaultsStatus.ageKey)
        p = BodyAgeLoader.profileFromDefaults(d)
        XCTAssertEqual(p.age, 52); XCTAssertEqual(p.sex, .female)
    }

    // Point 3 (105d): the 30-day trim can't erase the chart; the old entries survive a recompute.
    func testTrimmedSamplesKeepOlderHistory() {
        let now = day(0).addingTimeInterval(20 * 3600)
        let old = (-89...(-31)).map {
            BodyAgeHistoryEntry(date: day($0), rawEstimate: 38, shown: 38, rhr: 55, pa: 3.75, sex: .male, age: 40)
        }
        let r = BodyAgeLoader.compute(inputs(), profile: profile(), history: old, now: now, calendar: cal)
        XCTAssertEqual(Array(r.summary.entries.prefix(old.count)), old)
        XCTAssertGreaterThan(r.summary.entries.count, old.count)
        XCTAssertEqual(r.summary.chartEntries(now: now, calendar: cal).count, r.summary.entries.count)
        // Data gone entirely (all trimmed): stored history kept, nothing new, state stale.
        let empty = BodyAgeLoader.Inputs(hr: [], reportedRHR: [], stepsByDay: [:], stepWindows: [], inBed: [], nights: [],
                                         naps: [], nightlyHRV: [:], activityIntervals: [], workouts: [])
        let e = BodyAgeLoader.compute(empty, profile: profile(), history: r.summary.entries, now: now.addingTimeInterval(40 * 86400),
                                      calendar: cal)
        XCTAssertEqual(e.summary.entries, r.summary.entries)
        XCTAssertFalse(e.changed)
        XCTAssertEqual(e.summary.state, .gated(.stale))
    }
}
