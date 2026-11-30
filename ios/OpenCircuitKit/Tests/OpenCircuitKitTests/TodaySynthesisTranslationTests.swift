import XCTest
@testable import OpenCircuitKit

/// #397 (#415 review S2): Today's summary sentence is one whole catalog sentence per tier and basis, and
/// per steady/concern case. Rendered here through the Kit's own `de` and `es` bundles, whatever language
/// the test host runs in, so a clause re-glued from separate fragments (which loses the Spanish comma and
/// the German dash) turns this red.
final class TodaySynthesisTranslationTests: XCTestCase {
    private func bundle(_ lang: String) throws -> Bundle {
        let path = try XCTUnwrap(KitLocalization.bundle.path(forResource: lang, ofType: "lproj"), "no \(lang).lproj")
        return try XCTUnwrap(Bundle(path: path))
    }

    private let now = Date(timeIntervalSince1970: 1_780_000_000)

    private struct C {
        let tier, basis, extra, lang, expected: String
        init(_ tier: String, _ basis: String, _ extra: String, _ lang: String, _ expected: String) {
            (self.tier, self.basis, self.extra, self.lang, self.expected) = (tier, basis, extra, lang, expected)
        }
    }

    private let cases: [C] = [
        C("excellent", "full", "none", "de", "Die Erholung ist ausgezeichnet (72)."),
        C("excellent", "full", "none", "es", "La recuperación es excelente (72)."),
        C("excellent", "sleepAlone", "none", "de", "Die Erholung ist ausgezeichnet (72) – nur anhand des Schlafs der letzten Nacht."),
        C("excellent", "sleepAlone", "none", "es", "La recuperación es excelente (72), basada solo en el sueño de anoche."),
        C("excellent", "sleepAndVitals", "none", "de", "Die Erholung ist ausgezeichnet (72) – nur anhand von Schlaf und Vitalwerten der letzten Nacht."),
        C("excellent", "sleepAndVitals", "none", "es", "La recuperación es excelente (72), basada solo en el sueño y los signos vitales de anoche."),
        C("good", "full", "none", "de", "Die Erholung ist gut (72)."),
        C("good", "full", "none", "es", "La recuperación es buena (72)."),
        C("good", "sleepAlone", "none", "de", "Die Erholung ist gut (72) – nur anhand des Schlafs der letzten Nacht."),
        C("good", "sleepAlone", "none", "es", "La recuperación es buena (72), basada solo en el sueño de anoche."),
        C("good", "sleepAndVitals", "none", "de", "Die Erholung ist gut (72) – nur anhand von Schlaf und Vitalwerten der letzten Nacht."),
        C("good", "sleepAndVitals", "none", "es", "La recuperación es buena (72), basada solo en el sueño y los signos vitales de anoche."),
        C("needsImprovement", "full", "none", "de", "Die Erholung ist verbesserungsbedürftig (72), daher kann ein leichterer Tag helfen."),
        C("needsImprovement", "full", "none", "es", "La recuperación necesita mejorar (72), así que un día más tranquilo podría ayudar."),
        C("needsImprovement", "sleepAlone", "none", "de", "Die Erholung ist verbesserungsbedürftig (72) – nur anhand des Schlafs der letzten Nacht, daher kann ein leichterer Tag helfen."),
        C("needsImprovement", "sleepAlone", "none", "es", "La recuperación necesita mejorar (72), basada solo en el sueño de anoche, así que un día más tranquilo podría ayudar."),
        C("needsImprovement", "sleepAndVitals", "none", "de", "Die Erholung ist verbesserungsbedürftig (72) – nur anhand von Schlaf und Vitalwerten der letzten Nacht, daher kann ein leichterer Tag helfen."),
        C("needsImprovement", "sleepAndVitals", "none", "es", "La recuperación necesita mejorar (72), basada solo en el sueño y los signos vitales de anoche, así que un día más tranquilo podría ayudar."),
        C("good", "full", "steadyBoth", "de", "Die Erholung ist gut (72), mit HRV und Ruheherzfrequenz im üblichen Bereich."),
        C("good", "full", "steadyHRV", "de", "Die Erholung ist gut (72), mit der HRV im üblichen Bereich."),
        C("good", "full", "steadyRHR", "de", "Die Erholung ist gut (72), mit der Ruheherzfrequenz im üblichen Bereich."),
        C("good", "full", "hrvBelow", "de", "Die Erholung ist gut (72), aber die HRV liegt unter deinem üblichen Wert."),
        C("good", "full", "hrvAbove", "de", "Die Erholung ist gut (72), und die HRV liegt über deinem üblichen Wert."),
        C("good", "full", "fever", "de", "Die Erholung ist gut (72), aber Hauttemperatur und Ruheherzfrequenz liegen beide über deinem üblichen Wert, also lass es heute ruhig angehen."),
        C("noNight", "-", "steadyBoth", "de", "Der Schlaf der letzten Nacht ist noch nicht synchronisiert, daher gibt es keinen Erholungswert, aber HRV und Ruheherzfrequenz liegen im üblichen Bereich."),
        C("pending", "-", "steadyHRV", "de", "Die HRV liegt im üblichen Bereich."),
        C("good", "full", "steadyBoth", "es", "La recuperación es buena (72), con la VFC y la frecuencia cardiaca en reposo en tu rango habitual."),
        C("good", "full", "steadyHRV", "es", "La recuperación es buena (72), con la VFC en tu rango habitual."),
        C("good", "full", "steadyRHR", "es", "La recuperación es buena (72), con la frecuencia cardiaca en reposo en tu rango habitual."),
        C("good", "full", "hrvBelow", "es", "La recuperación es buena (72), aunque la VFC está por debajo de lo habitual."),
        C("good", "full", "hrvAbove", "es", "La recuperación es buena (72), y la VFC está por encima de lo habitual."),
        C("good", "full", "fever", "es", "La recuperación es buena (72), pero la temperatura de la piel y la frecuencia cardiaca en reposo están ambas por encima de lo habitual, así que tómate el día con calma."),
        C("noNight", "-", "steadyBoth", "es", "El sueño de anoche todavía no se sincronizó, así que no hay puntuación de recuperación, pero la VFC y la frecuencia cardiaca en reposo están en tu rango habitual."),
        C("pending", "-", "steadyHRV", "es", "La VFC está en tu rango habitual."),
    ]

    private func input(_ c: C) -> TodaySynthesis.Input {
        let readiness: TodaySynthesis.Readiness
        var withoutSleepingHRV = false
        switch c.tier {
        case "noNight": readiness = .noNight
        case "pending": readiness = .pending
        default:
            let tier: WellnessBalance.Tier = c.tier == "excellent" ? .excellent : c.tier == "good" ? .good : .needsImprovement
            readiness = .scored(score: 72, tier: tier, factorCount: c.basis == "sleepAlone" ? 1 : 3)
            withoutSleepingHRV = c.basis == "sleepAndVitals"
        }
        var hrv: BaselineTrend.Direction?
        var rhr: BaselineTrend.Direction?
        var fever = false
        switch c.extra {
        case "steadyBoth": (hrv, rhr) = (.within, .within)
        case "steadyHRV": hrv = .within
        case "steadyRHR": rhr = .within
        case "hrvBelow": hrv = .below
        case "hrvAbove": hrv = .above
        case "fever": fever = true
        default: break
        }
        var i = TodaySynthesis.Input(readiness: readiness, hrv: hrv, restingHR: rhr, skinTemp: nil,
                                     feverSuspected: fever, lastNightSleepMinutes: nil, usualSleepMinutes: nil,
                                     newestDataAt: now.addingTimeInterval(-2 * 3600), now: now)
        i.withoutSleepingHRV = withoutSleepingHRV
        return i
    }

    func testEveryCaseReadsAsOneSentenceInGermanAndSpanish() throws {
        let bundles = ["de": try bundle("de"), "es": try bundle("es")]
        for c in cases {
            let got = TodaySynthesis.sentence(input(c), in: try XCTUnwrap(bundles[c.lang]))
            XCTAssertEqual(got, c.expected, "\(c.lang) \(c.tier)/\(c.basis)/\(c.extra)")
        }
    }

    /// The seam leaves English as `sentence(_:)` renders it.
    func testTheEnglishBundleMatchesThePublicSentence() throws {
        let en = try bundle("en")
        for c in cases where c.lang == "de" {
            XCTAssertEqual(TodaySynthesis.sentence(input(c), in: en), TodaySynthesis.sentence(input(c)))
        }
    }
}
