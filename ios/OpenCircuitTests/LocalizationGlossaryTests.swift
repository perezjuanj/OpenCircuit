import XCTest

/// #397 step 2 (decision 100c): `docs/l10n-glossary.md` fixes one term per score, metric and screen, and
/// every Spanish and German value whose English uses a checked term contains the glossary's match text.
/// Also the register (decision 100b): German is `du`, Spanish is `tú`. Decision 112b/112a extend both to
/// Brazilian Portuguese (`você`), Italian (`tu`) and French (`vous`).
final class LocalizationGlossaryTests: XCTestCase {
    struct Term {
        let english: String
        let match: [String: String]
        let anyCase: Bool
        let pattern: NSRegularExpression
    }

    /// English endings a checked term may carry ("workouts", "synced"); the match text is a stem, so
    /// the translation's own inflections ("entrenamientos", "Trainings") need no list.
    private static let englishEndings = ["workout": "s?", "nap": "s?", "ring": "s?", "strap": "s?", "wearable": "s?",
                                         "sync": "(?:s|ing|ed)?", "estimate": "(?:s|d)?", "baseline": "s?",
                                         "headache": "s?", "bedtime": "s?", "wake alarm": "s?"]

    /// Values where the English word is used in a sense the glossary term does not cover. Each entry is
    /// `catalog-relative key | language | English term`, with why.
    static let allowlist: [String: String] = [
        // An uppercase card header: "SYNCHRONISIERUNG" is wider than the screen at the largest
        // accessibility size and would truncate mid-word, so German uses its common short form "Sync".
        "SLEEP FOCUS SYNC | de | sync": "AX5 header; short form",
        // A bordered button with an icon holds about six letters a line at the largest accessibility size,
        // so pt-BR/it/fr say the verb alone; the card's title right above names the app (decision 112d).
        "Authorize Apple Health | pt-BR | Apple Health": "AX5 button; the card title names Saúde",
        "Authorize Apple Health | it | Apple Health": "AX5 button; the card title names Salute",
        "Authorize Apple Health | fr | Apple Health": "AX5 button; the card title names Santé",
        // The goal rings on the Goals chart and the dashboard, not the device: French "anneau", where
        // "bague" is the worn ring.
        "All-day vitals use all the time you wore your device. Each day shows its four goal rings — tap for a time-of-day breakdown. | fr | ring": "goal rings, not the device",
        "Rings are scored against your current goals (weekday/weekend split follows each day's own date) — earlier goal settings were never stored, so changing a goal re-scores this history. A dashed ring means that metric has no retained data for that day; it is not counted as a missed goal. Active calories and elevated-HR minutes are on-device estimates. | fr | ring": "goal rings, not the device",
        // The dashboard's progress rings, not the device: French "anneaux de progression" (Apple's word).
        "Progress rings on the dashboard show today's goal vs. actual. Elevated-HR minutes are an estimate, not detected workout duration: they count time at or above half your age-estimated maximum heart rate while you are moving (steps around it, or a recorded workout), so a raised pulse while sitting still doesn't count. Active calories use those same periods, count only energy above resting, and fall back to steps. Record non-walking exercise (cycling, weights, rowing) as a workout so it is counted in full. | fr | ring": "progress rings, not the device",
    ]

    static func terms() throws -> [Term] {
        let url = CatalogSource.ios.deletingLastPathComponent().appendingPathComponent("docs/l10n-glossary.md")
        let text = try String(contentsOf: url, encoding: .utf8)
        // The first table holds es/de; the second ("Terms: Brazilian Portuguese, Italian, French",
        // decision 112b) holds pt-BR/it/fr for the same English terms.
        let sections = text.components(separatedBy: "\n## Terms: Brazilian Portuguese")
        func rows(_ section: String) -> [[String]] {
            section.components(separatedBy: "\n").filter { $0.hasPrefix("| ") && !$0.hasPrefix("| English") }.map { line in
                line.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "|"))
                    .components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            }
        }
        var newer: [String: [String]] = [:]
        if sections.count > 1 { for cells in rows(sections[1]) where cells.count >= 7 { newer[cells[0]] = cells } }
        var out: [Term] = []
        for cells in rows(sections[0]) {
            guard cells.count >= 7, cells[5] == "yes" else { continue }
            let anyCase = cells[6].contains("any case")
            let core = NSRegularExpression.escapedPattern(for: cells[0]).replacingOccurrences(of: " ", with: "[ -]")
            let pattern = try NSRegularExpression(pattern: "(?<![A-Za-z])" + core + (englishEndings[cells[0]] ?? "") + "(?![A-Za-z])",
                                                  options: anyCase ? [.caseInsensitive] : [])
            var match = ["es": cells[3], "de": cells[4]]
            if let n = newer[cells[0]] { (match["pt-BR"], match["it"], match["fr"]) = (n[4], n[5], n[6]) }
            out.append(Term(english: cells[0], match: match, anyCase: anyCase, pattern: pattern))
        }
        return out
    }

    func testTheGlossaryParses() throws {
        let terms = try Self.terms()
        XCTAssertGreaterThanOrEqual(terms.count, 30)
        for name in ["Recovery", "Strain", "Sleep score", "HRV", "resting heart rate", "SpO₂", "Vitals", "Today",
                     "Sources & methods", "Apple Health"] {
            XCTAssertTrue(terms.contains { $0.english == name }, name)
        }
        // Decision 112b: every checked term has its pt-BR, it and fr match text.
        for term in terms {
            for lang in ["pt-BR", "it", "fr"] {
                XCTAssertFalse((term.match[lang] ?? "").isEmpty, "\(term.english) has no \(lang) match")
            }
        }
        XCTAssertEqual(terms.first { $0.english == "Apple Health" }?.match["fr"], "santé")
    }

    func testEveryTranslationUsesTheGlossaryTerms() throws {
        let terms = try Self.terms()
        var problems: [String] = []
        var used = Set<String>()
        for lang in CatalogSource.languages {
            for t in try CatalogSource.texts(lang) where !t.form.hasPrefix("phrase") && t.form != "one" && t.form != "many" {
                guard let value = t.value else { continue }
                for term in terms {
                    let english = t.english
                    // A match may list alternatives separated by " / " (pt-BR "anel / anéis"); any one satisfies it.
                    guard term.pattern.firstMatch(in: english, range: NSRange(english.startIndex..., in: english)) != nil,
                          let match = term.match[lang], !match.isEmpty,
                          !match.components(separatedBy: " / ").contains(where: {
                              value.range(of: $0, options: [.caseInsensitive]) != nil
                          }) else { continue }
                    let id = "\(t.key) | \(lang) | \(term.english)"
                    if Self.allowlist[id] != nil { used.insert(id); continue }
                    problems.append("\(id): needs \"\(match)\" — \(value)")
                }
            }
        }
        XCTAssertTrue(problems.isEmpty, "\(problems.count) off-glossary values:\n" + problems.prefix(40).joined(separator: "\n"))
        XCTAssertEqual(Set(Self.allowlist.keys).subtracting(used), [], "allowlist entries that no longer apply")
    }

    func testGermanIsDuAndSpanishIsTu() throws {
        let sie = try NSRegularExpression(pattern: #"(?<=[a-zäöüß,;:–—] )(Sie|Ihnen|Ihr|Ihre|Ihren|Ihrem|Ihrer|Ihres)\b"#)
        let usted = try NSRegularExpression(pattern: #"\b(usted|ustedes|vosotros|vosotras|vuestr\w*)\b"#, options: [.caseInsensitive])
        var problems: [String] = []
        for (lang, re) in [("de", sie), ("es", usted)] {
            for t in try CatalogSource.texts(lang) {
                guard let v = t.value, re.firstMatch(in: v, range: NSRange(v.startIndex..., in: v)) != nil else { continue }
                problems.append("\(lang) \(t.key): \(v)")
            }
        }
        XCTAssertTrue(problems.isEmpty, problems.joined(separator: "\n"))
    }

    /// Decision 112a: Brazilian Portuguese is `você`, Italian is `tu`, French is `vous`.
    func testPortugueseIsVoceItalianIsTuAndFrenchIsVous() throws {
        let tu = try NSRegularExpression(pattern: #"\b(tu|teu|tua|teus|tuas|contigo|vós|vosso|vossa|vossos|vossas|senhor|senhora)\b"#,
                                         options: [.caseInsensitive])
        let lei = try NSRegularExpression(pattern: #"(?<=[a-zàèéìòù,;:–—] )(Lei|Suo|Sua|Suoi|Sue)\b|\b(voi|vostro|vostra|vostri|vostre)\b"#)
        let toi = try NSRegularExpression(pattern: #"\b(tu|toi|ton|ta|tes|te)\b|\bt[’']"#, options: [.caseInsensitive])
        var problems: [String] = []
        var checked = 0
        for (lang, re) in [("pt-BR", tu), ("it", lei), ("fr", toi)] {
            for t in try CatalogSource.texts(lang) {
                guard let v = t.value else { continue }
                checked += 1
                if re.firstMatch(in: v, range: NSRange(v.startIndex..., in: v)) != nil { problems.append("\(lang) \(t.key): \(v)") }
            }
        }
        XCTAssertGreaterThan(checked, 3 * 2_500, "every pt-BR, it and fr value is checked")
        XCTAssertTrue(problems.isEmpty, problems.joined(separator: "\n"))
    }
}
