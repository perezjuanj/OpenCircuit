import XCTest
@testable import OpenCircuit
import OpenCircuitKit

/// #397, decision 99a: every catalog plural prints its count exactly as master did, "1234", never
/// "1,234" (`String(localized:)` would group it), and still picks the right English form.
final class PluralCountTests: XCTestCase {
    private func check(_ f: (Int) -> String, one: String, two: String, many: String,
                       file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(f(1), one, file: file, line: line)
        XCTAssertEqual(f(2), two, file: file, line: line)
        XCTAssertEqual(f(1234), many, file: file, line: line)
    }

    func testEveryPluralKeepsMastersEnglishAndNeverGroups() {
        check(PluralCopy.restagedNights, one: " Re-staged 1 night.", two: " Re-staged 2 nights.", many: " Re-staged 1234 nights.")
        check(PluralCopy.sessionsReadyToExport, one: "1 session ready to export.", two: "2 sessions ready to export.",
              many: "1234 sessions ready to export.")
        check(PluralCopy.workoutsWithoutHeartRate, one: " · 1 workout without heart rate not counted",
              two: " · 2 workouts without heart rate not counted", many: " · 1234 workouts without heart rate not counted")
        check(PluralCopy.recoveredReadingsLost, one: " Its 1 heart-rate reading was lost with the app, so only the time",
              two: " Its 2 heart-rate readings were lost with the app, so only the time",
              many: " Its 1234 heart-rate readings were lost with the app, so only the time")
        check(PluralCopy.naps, one: ", 1 nap", two: ", 2 naps", many: ", 1234 naps")
        check(PluralCopy.restlessPeriods, one: "1 restless period", two: "2 restless periods", many: "1234 restless periods")
        check(PluralCopy.timesPaused, one: "1 time", two: "2 times", many: "1234 times")
        check(PluralCopy.moreNightsToLearn, one: "Learning your normal — 1 more night",
              two: "Learning your normal — 2 more nights", many: "Learning your normal — 1234 more nights")
        check(PluralCopy.healthReadingsRemoved, one: "1 heart-rate or step reading", two: "2 heart-rate or step readings",
              many: "1234 heart-rate or step readings")
        check(PluralCopy.heartRateReadings, one: "1 heart-rate reading", two: "2 heart-rate readings", many: "1234 heart-rate readings")
        check(PluralCopy.minutes, one: "1 minute", two: "2 minutes", many: "1234 minutes")
        check(PluralCopy.hours, one: "1 hour", two: "2 hours", many: "1234 hours")
        check(PluralCopy.sleepSessions, one: "1 sleep session", two: "2 sleep sessions", many: "1234 sleep sessions")
        check(PluralCopy.timesBuzzed, one: "once", two: "2 times", many: "1234 times")
    }

    /// Through the screens' own code paths.
    func testRealCallPaths() {
        XCTAssertEqual(WorkoutDeleter.Outcome.deletedLosingReadings(1234).failureMessage,
                       "The workout was deleted, but Apple Health also removed 1234 heart-rate or step readings saved with it, and they couldn't be saved back. They are still in OpenCircuit.")
        XCTAssertEqual(WorkoutDeleter.Outcome.deletedLosingReadings(1).failureMessage,
                       "The workout was deleted, but Apple Health also removed 1 heart-rate or step reading saved with it, and they couldn't be saved back. They are still in OpenCircuit.")
        XCTAssertEqual(StageDuration.spoken(minutes: 1234 * 60), "1234 hours")
        XCTAssertEqual(StageDuration.spoken(minutes: 1), "1 minute")
        XCTAssertEqual(SleepConfidence.approximateDuration(1234 * 3600), "1234 hours")
        XCTAssertEqual(SleepConfidence.approximateDuration(60), "1 minute")
        XCTAssertEqual(SleepEditedNightNotice.duration(1234 * 3600), "1234 hours")
        XCTAssertEqual(SleepEditedNightNotice.duration(120), "2 minutes")
    }
}
