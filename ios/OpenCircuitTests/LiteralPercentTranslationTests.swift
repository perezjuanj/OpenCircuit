import XCTest
@testable import OpenCircuit

/// #397 step 2, U1 (decision 100a): a no-argument key whose English holds a literal `%` ("Incline %
/// (optional, 0-15)", "…50, 60, 70, 80 and 90 % of your maximum.") keeps a bare `%` in its Spanish and
/// German values, and that value comes back verbatim from the compiled bundle and from
/// `String(localized:)` (the path the app's copy takes). Nothing runs it through format substitution,
/// so the `%` survives; `LocalizationFormatSpecifierTests` keeps a translator from writing `%%` there or
/// a `%` the formatter could read as a specifier if that ever changed.
final class LiteralPercentTranslationTests: XCTestCase {
    private let catalog = "OpenCircuit/Localizable.xcstrings"

    func testALiteralPercentInANoArgumentValueSurvives() throws {
        let strings = try CatalogSource.strings(catalog)
        let keys = strings.keys.filter { $0.contains("%") && !FormatSpecifiers.isFormat($0) && $0 != "%" }
        XCTAssertGreaterThanOrEqual(keys.count, 8, "the no-argument % keys moved: \(keys)")
        for lang in CatalogSource.languages {
            var translated = 0
            let path = try XCTUnwrap(Bundle.main.path(forResource: lang, ofType: "lproj"), "no \(lang).lproj in the app")
            let bundle = try XCTUnwrap(Bundle(path: path))
            for key in keys {
                let entry = try XCTUnwrap(strings[key])
                let want = try XCTUnwrap(CatalogSource.unit(CatalogSource.localization(entry, lang)).value, "\(lang) \(key)")
                XCTAssertTrue(want.contains("%") && !want.contains("%%"), "\(lang) \(key): \(want)")
                XCTAssertEqual(bundle.localizedString(forKey: key, value: nil, table: nil), want, "\(lang) bundle: \(key)")
                XCTAssertEqual(String(localized: String.LocalizationValue(key), bundle: bundle), want,
                               "\(lang) String(localized:): \(key)")
                if want != key { translated += 1 }
            }
            XCTAssertGreaterThanOrEqual(translated, keys.count - 1, "\(lang): only \"SpO2 %\" may read as in English")
        }
    }
}
