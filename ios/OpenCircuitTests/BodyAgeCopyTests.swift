import XCTest
import OpenCircuitKit
@testable import OpenCircuit

/// Body age copy (#426, decision 105e): the key phrases, the banned ones, and a Spanish and German value
/// for every new catalog key. Run under `-AppleLanguages (de)` / `(es)` too: the English pins skip there,
/// and the translated copy is checked instead.
final class BodyAgeCopyTests: XCTestCase {

    private var isEnglish: Bool { (Bundle.main.preferredLocalizations.first ?? "en").hasPrefix("en") }

    private var allRows: [BodyAge.HabitRow] {
        BodyAge.Habit.allCases.flatMap { h in
            [BodyAge.Verdict.better, .typical, .worse].map {
                BodyAge.HabitRow(habit: h, verdict: $0, value: 42, reference: 40)
            }
        }
    }

    /// Every string the feature can show.
    private var everything: [String] {
        var all = [BodyAgeCopy.title, BodyAgeCopy.estimateTag, BodyAgeCopy.chartTitle, BodyAgeCopy.habitsTitle,
                   BodyAgeCopy.habitsNote, BodyAgeCopy.methodTitle, BodyAgeCopy.notMedicalAdvice,
                   BodyAgeCopy.historyStarts, BodyAgeCopy.noHabitData, BodyAgeCopy.gatedExplainer,
                   BodyAgeCopy.sourcesTitle, BodyAgeCopy.sourcesMethod, BodyAgeCopy.realAge(40)]
        all += BodyAgeCopy.methodLines
        all += [-3, -1, 0, 1, 3].map(BodyAgeCopy.delta)
        let gates: [BodyAge.Gate] = [.ageNotSet, .sexNotSet, .stale, .restingHRDays(8), .activityDays(5)]
        all += gates.flatMap { [BodyAgeCopy.gate($0), BodyAgeCopy.tileGate($0)] }
        all += allRows.flatMap { [BodyAgeCopy.sentence($0), BodyAgeCopy.suggestion($0), BodyAgeCopy.value($0),
                                  BodyAgeCopy.rowAccessibility($0)] }
        all.append(BodyAgeCopy.accessibility(shown: 37, years: -3, gate: nil))
        return all
    }

    func testBannedPhrasesAreAbsent() {
        for text in everything {
            let lower = text.lowercased()
            for banned in ["biological age", "diagnos", "younger every"] {
                XCTAssertFalse(lower.contains(banned), "\(banned) in: \(text)")
            }
        }
    }

    func testTheDetailPageSaysNotMedicalAdvice() throws {
        try XCTSkipUnless(isEnglish)
        XCTAssertTrue(BodyAgeCopy.notMedicalAdvice.hasPrefix("Not medical advice."))
        XCTAssertTrue(BodyAgeCopy.notMedicalAdvice.contains("estimate of fitness"))
    }

    func testTheDetailPageCarriesThePeerAssumptionAndTheDirectionLine() throws {
        XCTAssertTrue(BodyAgeCopy.methodLines.contains(BodyAgeCopy.peerAssumption))
        XCTAssertTrue(BodyAgeCopy.methodLines.contains(BodyAgeCopy.direction))
        try XCTSkipUnless(isEnglish)
        XCTAssertEqual(BodyAgeCopy.direction,
                       "Estimates like this get the direction of a change right only about half the time, so it moves slowly on purpose.")
        XCTAssertTrue(BodyAgeCopy.peerAssumption.contains("2–3 times a week"))
        XCTAssertTrue(BodyAgeCopy.peerAssumption.contains("breathless and sweaty"))
        XCTAssertTrue(BodyAgeCopy.peerAssumption.contains("30–60 minutes"))
        XCTAssertTrue(BodyAgeCopy.peerAssumption.contains("OpenCircuit's own assumption"))
        XCTAssertTrue(BodyAgeCopy.method.contains("HUNT"))
        // The three citations are on the page (through the Sources & methods topic).
        let dois = HealthSources.source(.bodyAge).citations.map(\.url.absoluteString)
        XCTAssertEqual(dois, ["https://doi.org/10.1249/MSS.0b013e31821d3f6f",
                              "https://doi.org/10.1371/journal.pone.0045021",
                              "https://doi.org/10.1161/JAHA.119.015117"])
    }

    func testTheDeltaReadsInWholeYears() throws {
        try XCTSkipUnless(isEnglish)
        XCTAssertEqual(BodyAgeCopy.delta(-3), "3 years younger than your age")
        XCTAssertEqual(BodyAgeCopy.delta(-1), "1 year younger than your age")
        XCTAssertEqual(BodyAgeCopy.delta(2), "2 years older than your age")
        XCTAssertEqual(BodyAgeCopy.delta(0), "Same as your age")
        XCTAssertEqual(BodyAgeCopy.accessibility(shown: 34, years: -3, gate: nil),
                       "Body age 34, 3 years younger than your age, estimate")
        XCTAssertEqual(BodyAgeCopy.tileGate(.restingHRDays(8)), "8 of 14 days")
        XCTAssertTrue(BodyAgeCopy.gate(.ageNotSet).contains("age and sex in Profile"))
    }

    func testTheHRVNormIsLabelledAsOpenCircuitsEstimate() throws {
        try XCTSkipUnless(isEnglish)
        let row = BodyAge.HabitRow(habit: .hrv, verdict: .typical, value: 41, reference: 40)
        XCTAssertTrue(BodyAgeCopy.value(row).contains("OpenCircuit estimate"))
    }

    /// Under `-AppleLanguages (de)` or `(es)`: the copy is the translation, not the English key.
    func testTheCopyIsTranslatedInTheRunLanguage() throws {
        try XCTSkipIf(isEnglish, "an English run")
        for (text, english) in [(BodyAgeCopy.title, "Body age"), (BodyAgeCopy.direction, "Estimates like this get the direction of a change right only about half the time, so it moves slowly on purpose."),
                                (BodyAgeCopy.delta(-3), "3 years younger than your age"),
                                (BodyAgeCopy.delta(-1), "1 year younger than your age"),
                                (BodyAgeCopy.peerAssumption, ""), (BodyAgeCopy.notMedicalAdvice, "")] where !english.isEmpty {
            XCTAssertNotEqual(text, english)
        }
        XCTAssertNotEqual(BodyAgeCopy.notMedicalAdvice,
                          "Not medical advice. Body age is an estimate of fitness, not a measure of your health.")
    }

    /// Every `String(localized:)` / `NSLocalizedString` key the feature's files use has a Spanish and a
    /// German value in the app catalog.
    func testEveryNewKeyHasSpanishAndGermanValues() throws {
        let strings = try CatalogSource.strings("OpenCircuit/Localizable.xcstrings")
        var checked = 0
        for file in ["BodyAgeCopy.swift", "BodyAgeTileView.swift", "BodyAgeDetailView.swift"] {
            let source = try String(contentsOf: CatalogSource.ios.appendingPathComponent("OpenCircuit/BodyAge/" + file),
                                    encoding: .utf8)
            for key in Self.keys(in: source) {
                checked += 1
                let entry = try XCTUnwrap(strings[key], "\(file): no catalog entry for \(key)")
                for lang in CatalogSource.languages {
                    XCTAssertNotNil(CatalogSource.localization(entry, lang), "\(lang) missing for \(key)")
                }
            }
        }
        XCTAssertGreaterThan(checked, 40)
    }

    /// The catalog keys in `source`: `String(localized: "…")`, `NSLocalizedString("…"`, `Text("…")`, with
    /// each `\(…)` interpolation as `%@`.
    static func keys(in source: String) -> [String] {
        var keys: [String] = []
        let chars = Array(source)
        let openers = ["String(localized: \"", "NSLocalizedString(\"", "Text(\""]
        var i = 0
        while i < chars.count {
            guard let opener = openers.first(where: { o in
                i + o.count <= chars.count && String(chars[i..<(i + o.count)]) == o
            }) else { i += 1; continue }
            i += opener.count
            var key = ""
            while i < chars.count, chars[i] != "\"" {
                if chars[i] == "\\", i + 1 < chars.count, chars[i + 1] == "(" {
                    var depth = 0
                    i += 1
                    repeat {
                        if chars[i] == "(" { depth += 1 }
                        if chars[i] == ")" { depth -= 1 }
                        i += 1
                    } while depth > 0 && i < chars.count
                    key += "%@"
                    continue
                }
                if chars[i] == "\\", i + 1 < chars.count { key.append(chars[i + 1]); i += 2; continue }
                key.append(chars[i]); i += 1
            }
            if !key.isEmpty { keys.append(key) }
        }
        return keys
    }
}
