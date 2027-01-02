// The max HR typed in Heart Rate Zones reaches every VO₂ max estimate (decision 137).

import XCTest
import OpenCircuitKit
@testable import OpenCircuit

@MainActor
final class VO2MaxTypedMaxHRTests: XCTestCase {

    func testTheInputIsTheHeartRateZonesSetting() throws {
        let suite = "vo2-typed-max-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertNil(VO2MaxInputs.userSetMaxHR(defaults), "Automatic")
        HeartRateZoneDefaults.save(HeartRateZoneSettings(manualMaxHR: 195), to: defaults)
        XCTAssertEqual(VO2MaxInputs.userSetMaxHR(defaults), 195)
        HeartRateZoneDefaults.save(HeartRateZoneSettings(manualMaxHR: nil), to: defaults)
        XCTAssertNil(VO2MaxInputs.userSetMaxHR(defaults), "back to Automatic")
    }

    func testTheStrapsProviderReadsTheSameSetting() {
        let key = HeartRateZoneDefaults.manualMaxHRKey
        let before = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(before, forKey: key) }
        UserDefaults.standard.set(195, forKey: key)
        XCTAssertEqual(StrapVO2MaxLive(store: { nil }).userSetMaxHR(), 195)
        UserDefaults.standard.set(0, forKey: key)
        XCTAssertNil(StrapVO2MaxLive(store: { nil }).userSetMaxHR())
    }

    /// The ring's two estimates are built inside `WorkoutSessionManager`, which has no test rig: both
    /// must pass the setting, never nil.
    func testBothOfTheRingsEstimatesPassTheSetting() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("OpenCircuit/WorkoutSessionManager.swift")
        let code = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        XCTAssertEqual(code.components(separatedBy: "manualMaxHR: VO2MaxInputs.userSetMaxHR()").count - 1, 2)
    }

    func testTheCaptionSaysWhereTheMaximumCameFrom() {
        let texts = [VO2MaxEstimate.MaxHRSource.ageFormula, .manual, .observed].map(WorkoutTrainingMetricsSection.maxHRSourceText)
        XCTAssertEqual(texts, [String(localized: "age formula"), String(localized: "set by you"),
                               String(localized: "the highest in this run")])
        XCTAssertEqual(Set(texts).count, 3)
    }
}
