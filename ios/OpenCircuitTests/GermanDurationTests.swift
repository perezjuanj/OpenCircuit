import XCTest

/// #397 polish (decision 101d, #414 review N4): German on-screen durations use German units ("7 Std.
/// 17 Min.", or the clock form "1:05 h" / "28:00 Min."), never English "7h 17m": a German reader takes
/// "m" for metres. Read from the source catalogs, so every duration key is held, not a sample.
final class GermanDurationTests: XCTestCase {
    /// A count directly followed by an English duration unit: "%@h", "%@ m", "%02ds", "%lldm".
    private let englishUnit = try! NSRegularExpression(pattern: #"%(?:[0-9]+\$)?(?:@|l?l?d|02d)\s?(?:h|m|s|d)\b"#)
    /// The same in a German value, except the hour "h" after a clock time ("1:05 h"), which German uses.
    private let germanSlip = try! NSRegularExpression(pattern: #"%(?:[0-9]+\$)?(?:@|l?l?d|02d)\s?(?:m|s|d)\b|%(?:[0-9]+\$)?(?:@|l?l?d)h\b"#)
    /// Keys whose "m" is metres, not minutes.
    private let metres: Set<String> = [", %@m est."]

    private func matches(_ re: NSRegularExpression, _ s: String) -> Bool {
        re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    func testEveryGermanDurationUsesGermanUnits() throws {
        var checked = 0
        var problems: [String] = []
        for path in CatalogSource.catalogs {
            for (key, entry) in try CatalogSource.strings(path) where matches(englishUnit, key) && !metres.contains(key) {
                guard let value = CatalogSource.unit(CatalogSource.localization(entry, "de")).value else { continue }
                checked += 1
                if matches(germanSlip, value) { problems.append("\(path): \(key) → \(value)") }
            }
        }
        XCTAssertGreaterThan(checked, 15, "the catalogs hold the app's duration formats")
        XCTAssertTrue(problems.isEmpty, "German durations with English units:\n" + problems.joined(separator: "\n"))
    }

    /// The workout clock and the sleep duration as a German reader sees them.
    func testTheCommonFormsReadAsGerman() throws {
        let app = try CatalogSource.strings("OpenCircuit/Localizable.xcstrings")
        func de(_ key: String) -> String? { app[key].flatMap { CatalogSource.unit(CatalogSource.localization($0, "de")).value } }
        XCTAssertEqual(de("%dh %02dm").map { String(format: $0, locale: nil, 1, 5) }, "1:05 h")
        XCTAssertEqual(de("%dm %02ds").map { String(format: $0, locale: nil, 28, 0) }, "28:00 Min.")
        XCTAssertEqual(de("%@h %@m").map { String(format: $0, locale: nil, "7" as NSString, "17" as NSString) }, "7 Std. 17 Min.")
    }
}
