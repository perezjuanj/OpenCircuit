import XCTest
@testable import OpenCircuitKit

/// #397 polish (decision 101a/101c, #414 review S1): the headache-signal notification is one whole
/// catalog sentence per case. Rendered here through the Kit's own `en`, `de` and `es` bundles, whatever
/// language the test host runs in, and compared with the sentence a reader gets. The German used to be
/// glued as name + "wich am stärksten … ab" + timeframe, which left a singular verb on two subjects and
/// the timeframe after the separable particle.
final class HeadacheNotificationTranslationTests: XCTestCase {
    private func bundle(_ lang: String) throws -> Bundle {
        let path = try XCTUnwrap(KitLocalization.bundle.path(forResource: lang, ofType: "lproj"), "no \(lang).lproj")
        return try XCTUnwrap(Bundle(path: path))
    }

    private struct Case {
        let name: String
        let signals: [HeadacheSignals.Feature]
        let en, de, es: String
    }

    private let cases: [Case] = [
        Case(name: "none", signals: [],
             en: "Several of your overnight signals drifted furthest from your usual range last night (estimate). A measurement, not a forecast.",
             de: "Mehrere deiner nächtlichen Signale sind letzte Nacht am stärksten von deinem üblichen Bereich abgewichen (Schätzung). Eine Messung, keine Vorhersage.",
             es: "Varias de tus señales nocturnas fueron las que más se alejaron de tu rango habitual anoche (estimación). Una medición, no un pronóstico."),
        Case(name: "one nightly", signals: [.restingHRDeviation],
             en: "Resting heart rate drifted furthest from your usual range last night (estimate). A measurement, not a forecast.",
             de: "Ruheherzfrequenz ist letzte Nacht am stärksten von deinem üblichen Bereich abgewichen (Schätzung). Eine Messung, keine Vorhersage.",
             es: "La frecuencia cardiaca en reposo fue lo que más se alejó de tu rango habitual anoche (estimación). Una medición, no un pronóstico."),
        Case(name: "one daytime", signals: [.arousalLetdown],
             en: "Daytime heart rate drifted furthest from your usual range over the past two days (estimate). A measurement, not a forecast.",
             de: "Herzfrequenz am Tag ist in den letzten zwei Tagen am stärksten von deinem üblichen Bereich abgewichen (Schätzung). Eine Messung, keine Vorhersage.",
             es: "La frecuencia cardiaca diurna fue lo que más se alejó de tu rango habitual en los últimos dos días (estimación). Una medición, no un pronóstico."),
        Case(name: "two, same timeframe", signals: [.hrvDeviation, .restingHRDeviation],
             en: "Heart rate variability and resting heart rate drifted furthest from your usual range last night (estimate). A measurement, not a forecast.",
             de: "Herzfrequenzvariabilität und Ruheherzfrequenz sind letzte Nacht am stärksten von deinem üblichen Bereich abgewichen (Schätzung). Eine Messung, keine Vorhersage.",
             es: "La variabilidad de la frecuencia cardiaca y la frecuencia cardiaca en reposo fueron las señales que más se alejaron de tu rango habitual anoche (estimación). Una medición, no un pronóstico."),
        Case(name: "two, nightly then daytime", signals: [.sleepEfficiencyDrop, .arousalLetdown],
             en: "Sleep efficiency last night and daytime heart rate over the past two days drifted furthest from your usual range (estimate). A measurement, not a forecast.",
             de: "Letzte Nacht ist Schlafeffizienz am stärksten von deinem üblichen Bereich abgewichen, in den letzten zwei Tagen Herzfrequenz am Tag (Schätzung). Eine Messung, keine Vorhersage.",
             es: "La eficiencia del sueño anoche y la frecuencia cardiaca diurna en los últimos dos días fueron las señales que más se alejaron de tu rango habitual (estimación). Una medición, no un pronóstico."),
        Case(name: "two, daytime then nightly", signals: [.arousalLetdown, .sleepEfficiencyDrop],
             en: "Daytime heart rate over the past two days and sleep efficiency last night drifted furthest from your usual range (estimate). A measurement, not a forecast.",
             de: "In den letzten zwei Tagen ist Herzfrequenz am Tag am stärksten von deinem üblichen Bereich abgewichen, letzte Nacht Schlafeffizienz (Schätzung). Eine Messung, keine Vorhersage.",
             es: "La frecuencia cardiaca diurna en los últimos dos días y la eficiencia del sueño anoche fueron las señales que más se alejaron de tu rango habitual (estimación). Una medición, no un pronóstico."),
        // More than two named: the notification names the two that drifted furthest.
        Case(name: "several", signals: [.hrvDeviation, .restingHRDeviation, .skinTempDeviation],
             en: "Heart rate variability and resting heart rate drifted furthest from your usual range last night (estimate). A measurement, not a forecast.",
             de: "Herzfrequenzvariabilität und Ruheherzfrequenz sind letzte Nacht am stärksten von deinem üblichen Bereich abgewichen (Schätzung). Eine Messung, keine Vorhersage.",
             es: "La variabilidad de la frecuencia cardiaca y la frecuencia cardiaca en reposo fueron las señales que más se alejaron de tu rango habitual anoche (estimación). Una medición, no un pronóstico."),
    ]

    func testEveryCaseReadsAsOneSentenceInEachLanguage() throws {
        let (en, de, es) = (try bundle("en"), try bundle("de"), try bundle("es"))
        for c in cases {
            XCTAssertEqual(HeadacheSignsNotifications.copy(topSignals: c.signals, in: en).body, c.en, "en \(c.name)")
            XCTAssertEqual(HeadacheSignsNotifications.copy(topSignals: c.signals, in: de).body, c.de, "de \(c.name)")
            XCTAssertEqual(HeadacheSignsNotifications.copy(topSignals: c.signals, in: es).body, c.es, "es \(c.name)")
        }
    }

    func testTheTitleFollowsTheSignalsInEachLanguage() throws {
        let (de, es) = (try bundle("de"), try bundle("es"))
        XCTAssertEqual(HeadacheSignsNotifications.copy(topSignals: [.arousalLetdown], in: de).title, "Deine letzten Signale fielen auf")
        XCTAssertEqual(HeadacheSignsNotifications.copy(topSignals: [.hrvDeviation], in: de).title, "Letzte Nacht war ungewöhnlich für dich")
        XCTAssertEqual(HeadacheSignsNotifications.copy(topSignals: [.arousalLetdown], in: es).title, "Tus señales recientes destacaron")
        XCTAssertEqual(HeadacheSignsNotifications.copy(topSignals: [], in: es).title, "Anoche fue inusual para ti")
    }

    /// Every pair of named signals renders in German and Spanish with the hedge, the disclaimer and
    /// both names, and never with the English verb phrase.
    func testEveryPairKeepsTheHedgeAndBothNames() throws {
        for lang in ["de", "es"] {
            let b = try bundle(lang)
            let hedge = lang == "de" ? "(Schätzung). Eine Messung, keine Vorhersage." : "(estimación). Una medición, no un pronóstico."
            for a in HeadacheSignals.Feature.allCases {
                for c in HeadacheSignals.Feature.allCases where c != a {
                    let body = HeadacheSignsNotifications.copy(topSignals: [a, c], in: b).body
                    XCTAssertTrue(body.hasSuffix(hedge), "\(lang) \(a)+\(c): \(body)")
                    XCTAssertFalse(body.contains("drifted"), "\(lang) \(a)+\(c): \(body)")
                    let names = [a, c].map { HeadacheSignsNotifications.plainName($0, in: b) }
                    for n in names {
                        XCTAssertTrue(body.localizedCaseInsensitiveContains(n), "\(lang) \(a)+\(c) lacks \(n): \(body)")
                    }
                }
            }
        }
    }

    /// Decision 112e: the same in Brazilian Portuguese, Italian and French. The hedge is the language's own
    /// tail of the no-signal body ("(estimativa). …"), so every pair keeps it word for word.
    func testEveryPairKeepsTheHedgeAndBothNamesInPortugueseItalianAndFrench() throws {
        for lang in ["pt-BR", "it", "fr"] {
            let b = try bundle(lang)
            let none = HeadacheSignsNotifications.copy(topSignals: [], in: b).body
            let open = try XCTUnwrap(none.range(of: "(", options: .backwards), "\(lang): \(none)")
            let hedge = String(none[open.lowerBound...])
            XCTAssertNotEqual(none, try bundle("en").localizedString(forKey: "Several of your overnight signals drifted furthest from your usual range last night (estimate). A measurement, not a forecast.", value: nil, table: nil), lang)
            for a in HeadacheSignals.Feature.allCases {
                let one = HeadacheSignsNotifications.copy(topSignals: [a], in: b).body
                XCTAssertTrue(one.hasSuffix(hedge), "\(lang) \(a): \(one)")
                XCTAssertTrue(one.localizedCaseInsensitiveContains(HeadacheSignsNotifications.plainName(a, in: b)), "\(lang) \(a): \(one)")
                for c in HeadacheSignals.Feature.allCases where c != a {
                    let body = HeadacheSignsNotifications.copy(topSignals: [a, c], in: b).body
                    XCTAssertTrue(body.hasSuffix(hedge), "\(lang) \(a)+\(c): \(body)")
                    XCTAssertFalse(body.contains("drifted"), "\(lang) \(a)+\(c): \(body)")
                    XCTAssertFalse(body.contains("%"), "\(lang) \(a)+\(c): \(body)")
                    for n in [a, c].map({ HeadacheSignsNotifications.plainName($0, in: b) }) {
                        XCTAssertTrue(body.localizedCaseInsensitiveContains(n), "\(lang) \(a)+\(c) lacks \(n): \(body)")
                    }
                }
            }
        }
    }
}
