import XCTest

/// #397 polish (decision 101c, #414 review S3): a key whose English has plural variants is a plural in
/// Spanish and German too, with exactly the categories each language needs. A flat value ("%lld Tage"
/// with no variants, so "1 Tage") used to pass every other localization test.
final class LocalizationPluralStructureTests: XCTestCase {
    func testEveryEnglishPluralIsAPluralInSpanishAndGerman() throws {
        var problems: [String] = []
        var plurals = 0
        for path in CatalogSource.catalogs {
            for (key, entry) in try CatalogSource.strings(path) where CatalogSource.isPlural(entry, "en") {
                plurals += 1
                for lang in CatalogSource.languages {
                    guard CatalogSource.localization(entry, lang) != nil else {
                        problems.append("\(lang) \(path): \(key) has no translation"); continue
                    }
                    guard CatalogSource.isPlural(entry, lang) else {
                        problems.append("\(lang) \(path): \(key) is one flat string"); continue
                    }
                    let plural = (CatalogSource.localization(entry, lang)?["variations"] as? [String: Any])?["plural"]
                        as? [String: Any] ?? [:]
                    let want = Set(CatalogSource.pluralCategories[lang] ?? [])
                    if Set(plural.keys) != want {
                        problems.append("\(lang) \(path): \(key) has \(plural.keys.sorted()), wants \(want.sorted())")
                    }
                }
            }
        }
        XCTAssertGreaterThan(plurals, 20, "the catalogs hold the app's plurals")
        XCTAssertTrue(problems.isEmpty, "\(problems.count) plural problems:\n" + problems.joined(separator: "\n"))
    }
}
