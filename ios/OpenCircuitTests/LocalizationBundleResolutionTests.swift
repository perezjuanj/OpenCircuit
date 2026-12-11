import XCTest
@testable import OpenCircuit
import OpenCircuitKit

/// #397 step 2 (decision 100b) and decision 112a: the compiled Spanish, German, Brazilian Portuguese,
/// Italian and French localizations ship in every bundle
/// (the app, the Kit's resource bundle, both widget extensions, the Info.plist strings) and a sample of
/// keys resolves through them to the catalog's value.
final class LocalizationBundleResolutionTests: XCTestCase {
    private func lproj(_ bundle: Bundle, _ lang: String, file: StaticString = #filePath, line: UInt = #line) throws -> Bundle {
        let path = try XCTUnwrap(bundle.path(forResource: lang, ofType: "lproj"),
                                 "\(bundle.bundleURL.lastPathComponent) has no \(lang).lproj", file: file, line: line)
        return try XCTUnwrap(Bundle(path: path), file: file, line: line)
    }

    private var kitBundle: Bundle {
        get throws {
            let url = try XCTUnwrap(Bundle.main.url(forResource: "OpenCircuitKit_OpenCircuitKit", withExtension: "bundle"))
            return try XCTUnwrap(Bundle(url: url))
        }
    }

    private func appex(_ name: String) throws -> Bundle {
        let url = try XCTUnwrap(Bundle.main.builtInPlugInsURL?.appendingPathComponent("\(name).appex"))
        return try XCTUnwrap(Bundle(url: url), "\(name).appex is not in the app")
    }

    /// The catalog's value for a plain key, read from the source catalog.
    private func catalogValue(_ catalog: String, _ key: String, _ lang: String) throws -> String {
        let entry = try XCTUnwrap(try CatalogSource.strings(catalog)[key], key)
        return try XCTUnwrap(CatalogSource.unit(CatalogSource.localization(entry, lang)).value, "\(lang) \(key)")
    }

    private func assertResolves(_ bundle: Bundle, table: String? = nil, catalog: String, keys: [String],
                                file: StaticString = #filePath, line: UInt = #line) throws {
        for lang in CatalogSource.languages {
            let b = try lproj(bundle, lang, file: file, line: line)
            for key in keys {
                let want = try catalogValue(catalog, key, lang)
                XCTAssertNotEqual(want, key, "\(lang) \(key): pick a sample whose translation differs", file: file, line: line)
                XCTAssertEqual(b.localizedString(forKey: key, value: "<missing>", table: table), want,
                               "\(lang) \(catalog): \(key)", file: file, line: line)
            }
        }
    }

    func testTheAppResolvesSpanishAndGerman() throws {
        try assertResolves(.main, catalog: "OpenCircuit/Localizable.xcstrings",
                           keys: ["Today", "Profile", "Sleep", "Awake", "Deep"])
    }

    func testTheAppPluralsResolveInBothLanguages() throws {
        for (lang, want) in [("es", ["1 minuto", "2 minutos"]), ("de", ["1 Minute", "2 Minuten"]),
                             ("pt-BR", ["1 minuto", "2 minutos"]), ("it", ["1 minuto", "2 minuti"]),
                             ("fr", ["1 minute", "2 minutes"])] {
            let format = try lproj(.main, lang).localizedString(forKey: "%lld minutes", value: nil, table: nil)
            XCTAssertEqual(CountText.format(format, 1), want[0], lang)
            XCTAssertEqual(CountText.format(format, 2), want[1], lang)
        }
    }

    func testTheKitBundleResolvesSpanishAndGerman() throws {
        try assertResolves(try kitBundle, catalog: "OpenCircuitKit/Sources/OpenCircuitKit/Resources/Localizable.xcstrings",
                           keys: ["last night", "Sleep"])
        for (lang, want) in [("es", "2 horas"), ("de", "2 Stunden"), ("pt-BR", "2 horas"), ("it", "2 ore"),
                             ("fr", "2 heures")] {
            let format = try lproj(try kitBundle, lang).localizedString(forKey: "%lld hours", value: nil, table: nil)
            XCTAssertEqual(CountText.format(format, 2), want, lang)
        }
    }

    func testBothWidgetsResolveSpanishAndGerman() throws {
        try assertResolves(try appex("ScoresWidget"), catalog: "ScoresWidget/Localizable.xcstrings",
                           keys: ["Recovery", "Strain", "Open to update"])
        try assertResolves(try appex("WorkoutWidget"), catalog: "WorkoutWidget/Localizable.xcstrings",
                           keys: ["Paused", "HEART RATE", "Workout"])   // not "DISTANCE": French is the same word
    }

    func testTheInfoPlistStringsResolveSpanishAndGerman() throws {
        try assertResolves(.main, table: "InfoPlist", catalog: "OpenCircuit/InfoPlist.xcstrings",
                           keys: ["NSHealthShareUsageDescription", "NSHealthUpdateUsageDescription",
                                  "NSBluetoothAlwaysUsageDescription", "NSLocationWhenInUseUsageDescription"])
        try assertResolves(try appex("ScoresWidget"), table: "InfoPlist", catalog: "ScoresWidget/InfoPlist.xcstrings",
                           keys: ["CFBundleDisplayName"])
        try assertResolves(try appex("WorkoutWidget"), table: "InfoPlist", catalog: "WorkoutWidget/InfoPlist.xcstrings",
                           keys: ["CFBundleDisplayName"])
    }

    /// The generated project lists every shipped language (scripts/known_regions.py, run by project.yml).
    func testTheProjectKnowsEveryShippedLanguage() throws {
        let pbx = try String(contentsOf: CatalogSource.ios.appendingPathComponent("OpenCircuit.xcodeproj/project.pbxproj"),
                             encoding: .utf8)
        let range = try XCTUnwrap(pbx.range(of: #"knownRegions = \([^)]*\)"#, options: .regularExpression))
        let regions = String(pbx[range])
        for lang in ["en"] + CatalogSource.languages {
            // A region with a hyphen is quoted, as Xcode writes it ("pt-BR").
            let entry = lang.contains("-") ? "\t\"\(lang)\"," : "\t\(lang),"
            XCTAssertTrue(regions.contains(entry), "knownRegions lacks \(lang): \(regions)")
        }
    }
}
