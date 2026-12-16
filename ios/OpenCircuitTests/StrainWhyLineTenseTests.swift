import XCTest
import OpenCircuitKit
@testable import OpenCircuit

// Suggested strain range, round e (#463, decision 115k): the Strain detail's why-line never states a Recovery tier
// Today no longer shows. The range keeps the tier it was set with (115i); after a re-score to another tier the
// line says what Recovery was when today's range was set. SYNTHETIC values.
final class StrainWhyLineTenseTests: XCTestCase {

    private var cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/Madrid")!
        return c
    }()

    private let tiers: [WellnessBalance.Tier] = [.excellent, .good, .needsImprovement]
    private let pastKeys = [
        "Recovery was excellent when today's range was set, so it runs from your typical day (%@, the median of %@ recent days) to 2 above it.",
        "Recovery was good when today's range was set, so it sits around your typical day (%@, the median of %@ recent days).",
        "Recovery needed improvement when today's range was set, so it sits below your typical day (%@, the median of %@ recent days).",
    ]
    private let presentKeys = [
        "Recovery is excellent, so the range runs from your typical day (%@, the median of %@ recent days) to 2 above it.",
        "Recovery is good, so the range sits around your typical day (%@, the median of %@ recent days).",
        "Recovery needs improvement, so the range sits below your typical day (%@, the median of %@ recent days).",
    ]

    private func range(_ tier: WellnessBalance.Tier) -> TargetStrain.Range {
        TargetStrain.range(typical: 11.5, tier: tier, days: 14)
    }

    /// Today: the range was set while Recovery was good; the night has since been re-scored to excellent.
    func testAfterARescoreTheDetailSaysWhatRecoveryWasWhenTheRangeWasSet() throws {
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 15))!
        let wake = cal.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 7, minute: 30))!
        let rescored = TodayScores.Night(nightKey: cal.startOfDay(for: wake), inBedStart: wake.addingTimeInterval(-8.5 * 3600),
                                         inBedEnd: wake, sleepScore: 98, stressScore: 5, asleepMin: 480)
        let basis = TargetStrain.Basis.settled(.init(day: "2026-12-16", value: 11.5, days: 14, tier: .good))
        let scores = TodayScores.build(night: rescored, strain: nil, trendsLoaded: true, strainBasis: basis, now: now, calendar: cal)
        let shown = try XCTUnwrap(scores.recovery.result?.tier)
        guard case let .range(r)? = scores.target else { return XCTFail("\(String(describing: scores.target))") }
        XCTAssertEqual(shown, .excellent, "Recovery shows the re-scored tier")
        XCTAssertEqual(r.tier, .good, "the range keeps the tier it was set with")

        let line = StrainTargetCopy.why(r, recoveryTier: shown)
        XCTAssertEqual(line, "Recovery was good when today's range was set, so it sits around your typical day (11.5, the median of 14 recent days).")
        XCTAssertFalse(line.contains("Recovery is"), line)
        XCTAssertTrue(StrainTargetCopy.accessibility(r, reading: nil, recoveryTier: shown).contains(line))
        XCTAssertFalse(StrainTargetCopy.accessibility(r, reading: nil, recoveryTier: shown).contains("Recovery is"))
    }

    func testTheSameTierStaysInThePresent() {
        for t in tiers {
            XCTAssertEqual(StrainTargetCopy.why(range(t), recoveryTier: t), StrainTargetCopy.why(range(t)))
            XCTAssertTrue(StrainTargetCopy.why(range(t), recoveryTier: t).hasPrefix("Recovery is")
                          || StrainTargetCopy.why(range(t), recoveryTier: t).hasPrefix("Recovery needs"))
        }
    }

    func testAnyOtherTierOrNoRecoveryIsPastTenseAndNamesOnlyTheTierItWasSetWith() {
        let words: [WellnessBalance.Tier: String] = [.excellent: "excellent", .good: "good", .needsImprovement: "improvement"]
        for set in tiers {
            for now in tiers.map(Optional.some) + [nil] where now != set {
                let line = StrainTargetCopy.why(range(set), recoveryTier: now)
                XCTAssertTrue(line.contains("when today's range was set"), line)
                XCTAssertTrue(line.contains(words[set]!), line)
                if let now { XCTAssertFalse(line.contains(words[now]!), "\(line) names today's \(now)") }
            }
        }
    }

    /// Every shipped language has its own past-tense line, different from the present one.
    func testEveryShippedLanguageHasThePastTenseLines() throws {
        for lang in ["de", "es", "fr", "it", "pt-BR"] {
            let path = try XCTUnwrap(Bundle.main.path(forResource: lang, ofType: "lproj"), lang)
            let bundle = try XCTUnwrap(Bundle(path: path))
            for (past, present) in zip(pastKeys, presentKeys) {
                let p = bundle.localizedString(forKey: past, value: "MISSING", table: nil)
                let q = bundle.localizedString(forKey: present, value: "MISSING", table: nil)
                XCTAssertNotEqual(p, "MISSING", "\(lang): \(past)")
                XCTAssertNotEqual(p, past, "\(lang) untranslated: \(past)")
                XCTAssertNotEqual(p, q, "\(lang): past and present read the same")
                XCTAssertEqual(p.components(separatedBy: "%@").count, 3, "\(lang): \(p)")
            }
        }
    }
}
