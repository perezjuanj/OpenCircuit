import XCTest

/// Decision 112 (the pt-BR/it/fr round of #397): on-screen durations use each language's own units, as
/// German does (`GermanDurationTests`). Brazilian Portuguese, Italian and French write "7 h 17 min": a
/// space before "h", and "min" for minutes, never English "7h 17m" (a reader takes "m" for metres).
/// Italian writes days as "g" (giorni) and French as "j" (jours), never English "d". Read from the source
/// catalogs, so every duration key is held, not a sample.
final class TranslatedDurationTests: XCTestCase {
    /// A count directly followed by an English duration unit: "%@h", "%@ m", "%02ds", "%lldm".
    private let englishUnit = try! NSRegularExpression(pattern: #"%(?:[0-9]+\$)?(?:@|l?l?d|02d)\s?(?:h|m|s|d)\b"#)
    /// English units in a translated value: "m" for minutes, "h" glued to the count, and (it/fr) "d" for days.
    private let slip = ["pt-BR": #"%(?:[0-9]+\$)?(?:@|l?l?d|02d)\s?m\b|%(?:[0-9]+\$)?(?:@|l?l?d|02d)h\b"#,
                        "it": #"%(?:[0-9]+\$)?(?:@|l?l?d|02d)\s?(?:m|d)\b|%(?:[0-9]+\$)?(?:@|l?l?d|02d)h\b"#,
                        "fr": #"%(?:[0-9]+\$)?(?:@|l?l?d|02d)\s?(?:m|d)\b|%(?:[0-9]+\$)?(?:@|l?l?d|02d)h\b"#]
    /// Keys whose "m" is metres, not minutes (as in `GermanDurationTests`).
    private let metres: Set<String> = [", %@m est."]

    private func matches(_ re: NSRegularExpression, _ s: String) -> Bool {
        re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    func testEveryDurationUsesTheLanguagesUnits() throws {
        var checked = 0
        var problems: [String] = []
        for (lang, pattern) in slip {
            let re = try NSRegularExpression(pattern: pattern)
            for path in CatalogSource.catalogs {
                for (key, entry) in try CatalogSource.strings(path) where matches(englishUnit, key) && !metres.contains(key) {
                    guard let value = CatalogSource.unit(CatalogSource.localization(entry, lang)).value else { continue }
                    checked += 1
                    if matches(re, value) { problems.append("\(lang) \(path): \(key) → \(value)") }
                }
            }
        }
        XCTAssertGreaterThan(checked, 3 * 15, "the catalogs hold the app's duration formats in each language")
        XCTAssertTrue(problems.isEmpty, "durations with English units:\n" + problems.joined(separator: "\n"))
    }
}
