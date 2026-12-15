import XCTest
import OpenCircuitKit
@testable import OpenCircuit

// Suggested strain range on Today and the Strain detail (#463, decision 115): the scores model carries
// the range from the stored history and Recovery's own inputs, every waiting state has words, the range
// is settled for the day, and the copy says "Suggested" with no device name and no injury wording.
// Every value is synthetic and every date is in the past.
final class TargetStrainTodayTests: XCTestCase {

    private var cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()
    /// 2026-05-28 14:13 UTC.
    private let now = Date(timeIntervalSince1970: 1_780_000_000)
    private var thisMorning: Date { cal.startOfDay(for: now).addingTimeInterval(6.75 * 3600) }

    private func night(score: Int, stress: Int) -> TodayScores.Night {
        .init(nightKey: cal.startOfDay(for: thisMorning), inBedStart: thisMorning.addingTimeInterval(-477 * 60),
              inBedEnd: thisMorning, sleepScore: score, stressScore: stress, asleepMin: 437)
    }

    private func strain(_ value: Double?, seconds: Int) -> DailyStrain.Reading {
        DailyStrain.Reading(strain: value, coveredSeconds: seconds, latestSampleAt: seconds > 0 ? now : nil,
                            maxHR: 185, restingHR: 54)
    }

    /// `n` past days of strain `value` before today (2026-05-28).
    private func history(_ n: Int, value: Double = 11) -> [String: Double] {
        Dictionary(uniqueKeysWithValues: TargetStrain.keys(before: "2026-05-28", count: n).map { ($0, value) })
    }

    private func build(_ n: TodayScores.Night?, strain s: DailyStrain.Reading? = nil,
                       history h: [String: Double]?, loaded: Bool = true,
                       vitalsPending: Bool = false) -> TodayScores {
        TodayScores.build(night: n, strain: s, trendsLoaded: loaded, vitalsPending: vitalsPending,
                          strainHistory: h, now: now, calendar: cal)
    }

    // MARK: Model

    func testAScoredMorningGivesTheTiersRange() {
        // Sleep 85, stress 33: Recovery 82, Good → typical 11 ± 1.
        let s = build(night(score: 85, stress: 33), strain: strain(4.2, seconds: 3_600), history: history(14))
        XCTAssertEqual(s.recovery.result?.tier, .good)
        XCTAssertEqual(s.target, .range(.init(low: 10, high: 12, typical: 11, tier: .good, days: 14)))
        XCTAssertEqual(TodayScoresCopy.strainTarget(s.target), "Suggested 10.0–12.0")
    }

    func testTheRangeIsSettledForTheDay() {
        // More strain later today never moves the range: the history excludes today and the tier comes
        // from Recovery's inputs only.
        let h = history(10)
        let n = night(score: 85, stress: 33)
        let morning = build(n, strain: strain(1.0, seconds: 900), history: h).target
        for (value, seconds) in [(6.0, 7_200), (14.5, 20_000), (21.0, 40_000)] {
            XCTAssertEqual(build(n, strain: strain(value, seconds: seconds), history: h).target, morning)
        }
        var withToday = h
        withToday["2026-05-28"] = 21
        XCTAssertEqual(build(n, strain: strain(21, seconds: 40_000), history: withToday).target, morning)
    }

    func testWaitingStatesAreShownInWords() {
        let h = history(14)
        // No night, an unscored night, and a scored night whose vitals check is still running.
        for s in [build(nil, history: h), build(night(score: 0, stress: 0), history: h),
                  build(night(score: 85, stress: 33), history: h, vitalsPending: true)] {
            XCTAssertEqual(s.target, .waitingForRecovery)
            XCTAssertEqual(TodayScoresCopy.strainTarget(s.target), "Waiting for last night's recovery")
        }
        let few = build(night(score: 85, stress: 33), history: history(4))
        XCTAssertEqual(few.target, .needsDays(have: 4, need: 7))
        XCTAssertEqual(TodayScoresCopy.strainTarget(few.target), "Suggested range: 4 of 7 days")
        XCTAssertEqual(TodayScoresCopy.strainTargetAccessibility(few.target),
                       "Suggested range needs 7 days of strain, 4 so far")
    }

    func testNoLineBeforeTheLoadOrWithoutAHistory() {
        XCTAssertNil(build(night(score: 85, stress: 33), history: history(14), loaded: false).target)
        XCTAssertNil(build(night(score: 85, stress: 33), history: nil).target)
        XCTAssertNil(TodayScoresCopy.strainTarget(nil))
    }

    // MARK: Detail copy

    func testDetailPositionAndWhy() {
        let r = TargetStrain.Range(low: 10.5, high: 13, typical: 11.5, tier: .good, days: 12)
        XCTAssertEqual(StrainTargetCopy.rangeLine(r), "Suggested 10.5–13.0")
        XCTAssertEqual(StrainTargetCopy.positionLine(r, reading: strain(8.4, seconds: 3_600)), "8.4 so far, below it")
        XCTAssertEqual(StrainTargetCopy.positionLine(r, reading: strain(12, seconds: 3_600)), "12.0 so far, within it")
        XCTAssertEqual(StrainTargetCopy.positionLine(r, reading: strain(13.2, seconds: 3_600)), "13.2 so far, above it")
        XCTAssertNil(StrainTargetCopy.positionLine(r, reading: strain(nil, seconds: 300)))
        XCTAssertTrue(StrainTargetCopy.why(r).contains("good"))
        XCTAssertTrue(StrainTargetCopy.why(r).contains("11.5"))
        XCTAssertTrue(StrainTargetCopy.why(r).contains("12 recent days"))
        XCTAssertNil(StrainTargetCopy.waiting(.range(r)))
        XCTAssertEqual(StrainTargetCopy.waiting(.needsDays(have: 3, need: 7)),
                       "The suggested range needs 7 days with a strain score in the last 14. So far: 3.")
        XCTAssertNotNil(StrainTargetCopy.waiting(.waitingForRecovery))
    }

    func testCopyIsASuggestionWithNoDeviceAndNoInjuryWording() {
        let r = TargetStrain.Range(low: 8, high: 10, typical: 11, tier: .needsImprovement, days: 9)
        let states: [TargetStrain.State] = [.range(r), .needsDays(have: 2, need: 7), .waitingForRecovery]
        var words = states.flatMap { [TodayScoresCopy.strainTarget($0), TodayScoresCopy.strainTargetAccessibility($0),
                                      StrainTargetCopy.waiting($0)].compactMap { $0 } }
        words += [StrainTargetCopy.footer, StrainTargetCopy.sourcesLink, StrainTargetCopy.why(r),
                  StrainTargetCopy.accessibility(r, reading: strain(9, seconds: 3_600))]
        words += [WellnessBalance.Tier.excellent, .good].map {
            StrainTargetCopy.why(.init(low: 1, high: 2, typical: 1, tier: $0, days: 7))
        }
        let source = HealthSources.source(.targetStrain)
        words += [source.title, source.method]
        for w in words.map({ $0.lowercased() }) {
            for banned in ["ring", "strap", "must hit", "injury", "risk", "acute", "chronic", "target"] {
                XCTAssertFalse(w.contains(banned), "\(banned) in: \(w)")
            }
        }
    }

    // MARK: Sources & methods

    func testSourcesCiteBothStudiesAndCallTheOffsetsAssumptions() {
        let source = HealthSources.source(.targetStrain)
        XCTAssertEqual(source.citations.map(\.url.absoluteString),
                       ["https://doi.org/10.1007/s00421-007-0552-2", "https://doi.org/10.1249/MSS.0000000000000910"])
        XCTAssertTrue(source.method.contains("These offsets are OpenCircuit assumptions"))
        XCTAssertTrue(source.method.contains("Recovery tier in place of a raw HRV reading"))
        XCTAssertEqual(HealthSources.ordered(focus: .targetStrain).first?.topic, .targetStrain)
    }
}
