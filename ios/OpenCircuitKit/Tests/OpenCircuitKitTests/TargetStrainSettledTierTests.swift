import XCTest
@testable import OpenCircuitKit

// Suggested strain range, round c (#463, decision 115i). SYNTHETIC values only.
//   - A basis settled for another day is never drawn as today's range: today waits for its own.
//   - The Recovery tier is saved with the typical day the first time Recovery exists, and reused all day,
//     so a later re-score of last night can't move the range.
final class TargetStrainSettledTierTests: XCTestCase {

    private let good = WellnessBalance.Input(sleepScore: 85, overnightStress: 33)
    private let low = WellnessBalance.Input(sleepScore: 40, overnightStress: 80)
    private let high = WellnessBalance.Input(sleepScore: 98, overnightStress: 5)

    private func typical(_ day: String, tier: WellnessBalance.Tier? = nil) -> TargetStrain.Typical {
        .init(day: day, value: 11, days: 14, tier: tier)
    }

    func testTheInputsSpanThreeTiers() {
        XCTAssertEqual(TargetStrain.settledTier(low), .needsImprovement)
        XCTAssertEqual(TargetStrain.settledTier(good), .good)
        XCTAssertEqual(TargetStrain.settledTier(high), .excellent)
    }

    // MARK: Another day's basis

    func testABasisForAnotherDayWaitsForYesterday() {
        let yesterdays = TargetStrain.Basis.settled(typical("2026-12-15", tier: .good))
        XCTAssertEqual(TargetStrain.state(basis: yesterdays, todayKey: "2026-12-16", recovery: good), .waitingForYesterday)
        XCTAssertEqual(TargetStrain.state(basis: .settled(typical("2026-12-15")), todayKey: "2026-12-16", recovery: good),
                       .waitingForYesterday)
        XCTAssertNil(TargetStrain.tierToSave(basis: yesterdays, todayKey: "2026-12-16", recovery: good))
        XCTAssertNil(TargetStrain.tierToSave(basis: .settled(typical("2026-12-15")), todayKey: "2026-12-16", recovery: good))
    }

    func testTodaysBasisGivesTheRange() {
        let s = TargetStrain.state(basis: .settled(typical("2026-12-16")), todayKey: "2026-12-16", recovery: good)
        XCTAssertEqual(s, .range(TargetStrain.range(typical: 11, tier: .good, days: 14)))
        XCTAssertEqual(TargetStrain.state(basis: .waitingForYesterday(have: 13), todayKey: "2026-12-16", recovery: good),
                       .waitingForYesterday)
        XCTAssertEqual(TargetStrain.state(basis: .waitingForYesterday(have: 3), todayKey: "2026-12-16", recovery: good),
                       .needsDays(have: 3, need: 7))
    }

    // MARK: The saved tier

    func testTheFirstTierIsHandedBackToSave() {
        let basis = TargetStrain.Basis.settled(typical("2026-12-16"))
        XCTAssertEqual(TargetStrain.tierToSave(basis: basis, todayKey: "2026-12-16", recovery: low),
                       typical("2026-12-16", tier: .needsImprovement))
        XCTAssertEqual(TargetStrain.tierToSave(basis: basis, todayKey: "2026-12-16", recovery: high),
                       typical("2026-12-16", tier: .excellent))
    }

    func testNothingToSaveWithoutRecoveryARangeOrWithATierSaved() {
        XCTAssertNil(TargetStrain.tierToSave(basis: .settled(typical("2026-12-16")), todayKey: "2026-12-16", recovery: nil))
        XCTAssertNil(TargetStrain.tierToSave(basis: .settled(typical("2026-12-16", tier: .good)), todayKey: "2026-12-16",
                                             recovery: high))
        XCTAssertNil(TargetStrain.tierToSave(basis: .waitingForYesterday(have: 13), todayKey: "2026-12-16", recovery: good))
        XCTAssertNil(TargetStrain.tierToSave(basis: .settled(.init(day: "2026-12-16", value: 9, days: 5)),
                                             todayKey: "2026-12-16", recovery: good))
        XCTAssertNil(TargetStrain.tierToSave(basis: .settled(.init(day: "2026-12-16", value: nil, days: 0)),
                                             todayKey: "2026-12-16", recovery: good))
    }

    func testASavedTierPlacesTheRangeWhateverRecoveryNowSays() {
        let basis = TargetStrain.Basis.settled(typical("2026-12-16", tier: .needsImprovement))
        let expected = TargetStrain.State.range(TargetStrain.range(typical: 11, tier: .needsImprovement, days: 14))
        for recovery in [low, good, high, nil] {
            XCTAssertEqual(TargetStrain.state(basis: basis, todayKey: "2026-12-16", recovery: recovery), expected)
        }
    }

    func testTheSavedTierRoundTripsAndAnOlderFileReadsWithoutOne() throws {
        let t = typical("2026-12-16", tier: .excellent)
        XCTAssertEqual(try JSONDecoder().decode(TargetStrain.Typical.self, from: JSONEncoder().encode(t)), t)
        let roundB = Data(#"{"day":"2026-12-16","value":11,"days":14}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(TargetStrain.Typical.self, from: roundB), typical("2026-12-16"))
    }
}
