import XCTest
@testable import OpenCircuitKit

// Suggested strain range, round d (#463, decision 115j). SYNTHETIC values only.
//   - A same-day basis without a tier never drops the tier already saved for that day.
//   - Another day's basis with under 7 days says how many it has instead of a bare wait.
final class TargetStrainStaleBasisTests: XCTestCase {

    private let good = WellnessBalance.Input(sleepScore: 85, overnightStress: 33)

    private func settled(_ day: String, days: Int = 14, tier: WellnessBalance.Tier? = nil) -> TargetStrain.Basis {
        .settled(.init(day: day, value: 11, days: days, tier: tier))
    }

    func testASameDayBasisWithoutATierKeepsTheSavedOne() {
        let saved = settled("2026-12-16", tier: .good)
        XCTAssertEqual(settled("2026-12-16").keepingTier(of: saved), saved)
    }

    func testEverythingElseIsTakenAsItComes() {
        // A new day, a basis that already has a tier, nothing kept yet, or no tier kept: the incoming basis.
        XCTAssertEqual(settled("2026-12-17").keepingTier(of: settled("2026-12-16", tier: .good)), settled("2026-12-17"))
        XCTAssertEqual(settled("2026-12-16", tier: .excellent).keepingTier(of: settled("2026-12-16", tier: .good)),
                       settled("2026-12-16", tier: .excellent))
        XCTAssertEqual(settled("2026-12-16").keepingTier(of: nil), settled("2026-12-16"))
        XCTAssertEqual(settled("2026-12-16").keepingTier(of: settled("2026-12-16")), settled("2026-12-16"))
        XCTAssertEqual(TargetStrain.Basis.waitingForYesterday(have: 13).keepingTier(of: settled("2026-12-16", tier: .good)),
                       .waitingForYesterday(have: 13))
    }

    func testAnotherDaysShortBasisSaysHowManyDaysItHas() {
        XCTAssertEqual(TargetStrain.state(basis: settled("2026-12-15", days: 3), todayKey: "2026-12-16", recovery: good),
                       .needsDays(have: 3, need: 7))
        XCTAssertEqual(TargetStrain.state(basis: settled("2026-12-15", days: 5, tier: .good), todayKey: "2026-12-16",
                                          recovery: good), .needsDays(have: 5, need: 7))
        // One more day could reach 7: it waits for yesterday, as a waiting basis with the same count does.
        XCTAssertEqual(TargetStrain.state(basis: settled("2026-12-15", days: 6), todayKey: "2026-12-16", recovery: good),
                       .waitingForYesterday)
    }
}
