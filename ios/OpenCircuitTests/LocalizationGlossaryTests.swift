import XCTest

/// #397 step 2 (decision 100c): `docs/l10n-glossary.md` fixes one term per score, metric and screen, and
/// every Spanish and German value whose English uses a checked term contains the glossary's match text.
/// Also the register (decision 100b): German is `du`, Spanish is `tú`.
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
    ]

    static func terms() throws -> [Term] {
        let url = CatalogSource.ios.deletingLastPathComponent().appendingPathComponent("docs/l10n-glossary.md")
        let text = try String(contentsOf: url, encoding: .utf8)
        var out: [Term] = []
        for line in text.components(separatedBy: "\n") where line.hasPrefix("| ") && !line.hasPrefix("| English") {
            let cells = line.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "|"))
                .components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            guard cells.count >= 7, cells[5] == "yes" else { continue }
            let anyCase = cells[6].contains("any case")
            let core = NSRegularExpression.escapedPattern(for: cells[0]).replacingOccurrences(of: " ", with: "[ -]")
            let pattern = try NSRegularExpression(pattern: "(?<![A-Za-z])" + core + (englishEndings[cells[0]] ?? "") + "(?![A-Za-z])",
                                                  options: anyCase ? [.caseInsensitive] : [])
            out.append(Term(english: cells[0], match: ["es": cells[3], "de": cells[4]], anyCase: anyCase, pattern: pattern))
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
                    guard term.pattern.firstMatch(in: english, range: NSRange(english.startIndex..., in: english)) != nil,
                          let match = term.match[lang], !match.isEmpty,
                          value.range(of: match, options: [.caseInsensitive]) == nil else { continue }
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
}
