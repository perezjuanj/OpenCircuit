import XCTest

/// #397 step 2 (decision 100b): every key of all 8 catalogs is translated into Spanish and German, with
/// the plural categories each language needs, and nothing is left `new`, `needs_review` or `stale`.
final class LocalizationCompletenessTests: XCTestCase {
    func testEveryKeyHasATranslatedSpanishAndGermanValue() throws {
        var problems: [String] = []
        for lang in CatalogSource.languages {
            for t in try CatalogSource.texts(lang) {
                let at = "\(lang) \(t.catalog): \(t.key) \(t.form)"
                if t.form.hasPrefix("unexpected") { problems.append("\(at) (not a \(lang) CLDR category)"); continue }
                if t.form == "flattened plural" { problems.append("\(at): English is a plural, \(lang) is one flat string"); continue }
                guard let value = t.value, !value.trimmingCharacters(in: .whitespaces).isEmpty || t.english.trimmingCharacters(in: .whitespaces).isEmpty,
                      !value.isEmpty else {
                    problems.append("\(at): missing or empty"); continue
                }
                if t.state != "translated" { problems.append("\(at): state \(t.state ?? "nil")") }
            }
        }
        XCTAssertTrue(problems.isEmpty, "\(problems.count) untranslated:\n" + problems.prefix(40).joined(separator: "\n"))
    }

    func testNoEntryIsStaleOrUntranslatable() throws {
        for path in CatalogSource.catalogs {
            for (key, entry) in try CatalogSource.strings(path) {
                XCTAssertNotEqual(entry["extractionState"] as? String, "stale", "\(path): stale key \(key)")
                XCTAssertNotEqual(entry["shouldTranslate"] as? Bool, false, "\(path): \(key) is marked do-not-translate")
            }
        }
    }

    /// Each Siri / Shortcuts phrase set is translated and every phrase still names the app.
    func testEveryShortcutPhraseKeepsTheApplicationName() throws {
        for lang in CatalogSource.languages {
            let phrases = try CatalogSource.texts(lang).filter { $0.catalog == "OpenCircuit/AppShortcuts.xcstrings" }
            XCTAssertGreaterThanOrEqual(phrases.count, 7, lang)
            for p in phrases {
                XCTAssertTrue(p.value?.contains("${applicationName}") == true, "\(lang) \(p.key) \(p.form): \(p.value ?? "nil")")
            }
            for p in phrases where p.form == "phrase 0" && p.key.contains("${workoutType}") {
                XCTAssertTrue(p.value?.contains("${workoutType}") == true, "\(lang) \(p.key): \(p.value ?? "nil")")
            }
        }
    }
}
