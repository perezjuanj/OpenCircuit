import XCTest
import OpenCircuitKit
@testable import OpenCircuit

// Suggested strain range, round e (#463, decisions 115j, 115k): Today adopts a trends load and a saved basis through
// `TrendsData.adopting(_:over:)` / `adopt(strainBasis:)`, which keep a tier already held for the same day. The
// rule is tested here, and a wiring check reads `ContentView.swift` so dropping it from `loadTrends` or either
// `onStrainBasis` turns this red (the view itself can't run `loadTrends` in a unit test). SYNTHETIC values.
final class TrendsAdoptionKeepsStrainTierTests: XCTestCase {

    private func trends(_ basis: TargetStrain.Basis?) -> TrendsData {
        var t = TrendsData()
        t.strainBasis = basis
        return t
    }

    private let saved = TargetStrain.Basis.settled(.init(day: "2026-12-16", value: 11, days: 14, tier: .good))
    private let tierless = TargetStrain.Basis.settled(.init(day: "2026-12-16", value: 11, days: 14))

    func testALoadThatReadTheDayBeforeItsTierWasSavedKeepsTheSavedTier() {
        XCTAssertEqual(TrendsData.adopting(trends(tierless), over: trends(saved)).strainBasis, saved)
    }

    func testALoadIsOtherwiseTakenAsItComes() {
        let tomorrow = TargetStrain.Basis.settled(.init(day: "2026-12-17", value: 12, days: 14))
        XCTAssertEqual(TrendsData.adopting(trends(tomorrow), over: trends(saved)).strainBasis, tomorrow)
        XCTAssertEqual(TrendsData.adopting(trends(tierless), over: trends(nil)).strainBasis, tierless)
        XCTAssertNil(TrendsData.adopting(trends(nil), over: trends(saved)).strainBasis)
        var loaded = trends(.waitingForYesterday(have: 13))
        loaded.todayStrain = DailyStrain.Reading(strain: 8.4, coveredSeconds: 3600, latestSampleAt: nil, maxHR: 185, restingHR: 54)
        let adopted = TrendsData.adopting(loaded, over: trends(saved))
        XCTAssertEqual(adopted.strainBasis, .waitingForYesterday(have: 13))
        XCTAssertEqual(adopted.todayStrain?.strain, 8.4, "the rest of the load is adopted")
    }

    func testAHandedBackBasisKeepsATierAlreadyHeld() {
        var t = trends(saved)
        t.adopt(strainBasis: tierless)
        XCTAssertEqual(t.strainBasis, saved)
        var fresh = trends(tierless)
        fresh.adopt(strainBasis: saved)
        XCTAssertEqual(fresh.strainBasis, saved)
    }

    /// `ContentView.loadTrends` and both `onStrainBasis` sites go through the adoption rule.
    func testTodayAdoptsLoadsAndSavedBasesThroughTheRule() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("OpenCircuit/ContentView.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        let lines = source.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let assignments = lines.filter { $0.hasPrefix("trends = ") }
        XCTAssertEqual(assignments, ["trends = TrendsData.adopting(await loadedTrends, over: trends)"],
                       "every trends load is adopted through TrendsData.adopting")
        XCTAssertEqual(source.components(separatedBy: "onStrainBasis: { trends.adopt(strainBasis: $0) }").count - 1, 2)
        XCTAssertFalse(source.contains("trends.strainBasis = "), "the basis is only set through adopt(strainBasis:)")
    }
}
