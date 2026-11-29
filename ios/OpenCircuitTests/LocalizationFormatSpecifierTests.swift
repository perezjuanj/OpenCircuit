import XCTest

/// #397 step 2 (decision 100e): every Spanish and German value, plural variants included, has the same
/// format specifiers as its English source (count, type and argument index; a reorder uses positional
/// specifiers), and a no-argument string never gains a `%` the formatter could read as a specifier.
final class LocalizationFormatSpecifierTests: XCTestCase {
    func testEveryTranslationKeepsItsSourcesSpecifiers() throws {
        var problems: [String] = []
        for lang in CatalogSource.languages {
            for t in try CatalogSource.texts(lang) where !t.form.hasPrefix("phrase") {
                guard let value = t.value else { continue }   // LocalizationCompletenessTests reports it
                for p in FormatSpecifiers.problems(english: t.english, value: value) {
                    problems.append("\(lang) \(t.catalog): \(t.key) \(t.form): \(p) — \(value)")
                }
            }
        }
        XCTAssertTrue(problems.isEmpty, "\(problems.count) format problems:\n" + problems.prefix(40).joined(separator: "\n"))
    }

    /// The checker itself: a dropped, retyped or misnumbered specifier is caught; a reorder is not.
    func testTheCheckerCatchesWhatItMust() {
        XCTAssertEqual(FormatSpecifiers.problems(english: "%@ of %@", value: "%2$@ de %1$@"), [])
        XCTAssertEqual(FormatSpecifiers.problems(english: "%1$@ of %2$@", value: "%2$@ von %1$@"), [])
        XCTAssertEqual(FormatSpecifiers.problems(english: "%lld%% efficiency", value: "%lld %% Effizienz"), [])
        XCTAssertFalse(FormatSpecifiers.problems(english: "%@ of %@", value: "%@ de").isEmpty)
        XCTAssertFalse(FormatSpecifiers.problems(english: "%lld nights", value: "%@ noches").isEmpty)
        XCTAssertFalse(FormatSpecifiers.problems(english: "%@ of %@", value: "%2$@ de %2$@").isEmpty)
        XCTAssertFalse(FormatSpecifiers.problems(english: "%@ of %@", value: "%2$@ de %@").isEmpty)
        XCTAssertFalse(FormatSpecifiers.problems(english: "%.1f km", value: "%.0f km").isEmpty)
        XCTAssertFalse(FormatSpecifiers.problems(english: "%lld%% done", value: "%lld % fertig").isEmpty)
        XCTAssertEqual(FormatSpecifiers.problems(english: "Incline % (optional, 0-15)", value: "Steigung % (optional, 0–15)"), [])
        XCTAssertFalse(FormatSpecifiers.problems(english: "Zones at 90 % of max", value: "Zonen bei 90 % des Maximums").isEmpty)
    }
}
