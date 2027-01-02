import XCTest
@testable import OpenCircuit

/// #397 (decision 99b/99g): every string catalog is well formed, English is its source language,
/// nothing in it is stale, and each catalog is bundled by its target.
final class LocalizationCatalogTests: XCTestCase {
    private static let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    private static let catalogs = [
        "OpenCircuit/Localizable.xcstrings",
        "OpenCircuit/InfoPlist.xcstrings",
        "OpenCircuit/AppShortcuts.xcstrings",
        "ScoresWidget/Localizable.xcstrings",
        "ScoresWidget/InfoPlist.xcstrings",
        "WorkoutWidget/Localizable.xcstrings",
        "WorkoutWidget/InfoPlist.xcstrings",
        "OpenCircuitKit/Sources/OpenCircuitKit/Resources/Localizable.xcstrings",
    ]

    private func catalog(_ path: String) throws -> [String: Any] {
        let data = try Data(contentsOf: Self.ios.appendingPathComponent(path))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any], path)
    }

    private func strings(_ path: String) throws -> [String: [String: Any]] {
        try XCTUnwrap(catalog(path)["strings"] as? [String: [String: Any]], path)
    }

    func testEveryCatalogParsesWithEnglishAsItsSource() throws {
        for path in Self.catalogs {
            let c = try catalog(path)
            XCTAssertEqual(c["sourceLanguage"] as? String, "en", path)
            XCTAssertEqual(c["version"] as? String, "1.0", path)
            XCTAssertFalse(try strings(path).isEmpty, "\(path) has no strings: refresh it (docs/LOCALIZATION.md)")
        }
    }

    func testNothingIsStaleAndEveryKeyHasEnglish() throws {
        for path in Self.catalogs {
            for (key, entry) in try strings(path) {
                XCTAssertNotEqual(entry["extractionState"] as? String, "stale", "\(path): stale key \(key)")
                guard let localizations = entry["localizations"] as? [String: Any] else {
                    continue   // the key is its own English value
                }
                // A key that is its own English carries only its translations (#397 step 2).
                guard let en = localizations["en"] as? [String: Any] else {
                    XCTAssertFalse(key.isEmpty, path)
                    continue
                }
                if let unit = en["stringUnit"] as? [String: Any] {
                    XCTAssertFalse((unit["value"] as? String ?? "").isEmpty, "\(path): \(key)")
                } else if let set = en["stringSet"] as? [String: Any] {
                    XCTAssertFalse((set["values"] as? [String] ?? []).isEmpty, "\(path): \(key)")
                } else {
                    let plural = try XCTUnwrap((en["variations"] as? [String: Any])?["plural"] as? [String: Any],
                                               "\(path): \(key)")
                    for form in ["one", "other"] {
                        let value = ((plural[form] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
                        XCTAssertFalse((value ?? "").isEmpty, "\(path): \(key) lacks its \(form) form")
                    }
                }
            }
        }
    }

    /// The permission prompts are in the Info.plist catalog with exactly the Info.plist wording.
    func testThePermissionStringsAreInTheInfoPlistCatalog() throws {
        let info = try XCTUnwrap(Bundle.main.infoDictionary)
        let catalog = try strings("OpenCircuit/InfoPlist.xcstrings")
        for key in ["NSAlarmKitUsageDescription", "NSHealthShareUsageDescription", "NSHealthUpdateUsageDescription",
                    "NSBluetoothAlwaysUsageDescription", "NSLocationWhenInUseUsageDescription", "CFBundleDisplayName"] {
            let entry = try XCTUnwrap(catalog[key], key)
            let value = ((entry["localizations"] as? [String: Any])?["en"] as? [String: Any])
                .flatMap { ($0["stringUnit"] as? [String: Any])?["value"] as? String }
            XCTAssertEqual(value, info[key] as? String, key)
        }
    }

    /// Every App Shortcut phrase is in the Shortcuts catalog.
    func testTheShortcutPhrasesAreInTheirCatalog() throws {
        let phrases = try strings("OpenCircuit/AppShortcuts.xcstrings")
        XCTAssertGreaterThanOrEqual(phrases.count, 7)
        // One entry per shortcut, keyed by its first phrase; the other phrases are its English set.
        let headache = try XCTUnwrap(phrases["Log a headache in ${applicationName}"])
        let set = ((headache["localizations"] as? [String: Any])?["en"] as? [String: Any])?["stringSet"] as? [String: Any]
        XCTAssertTrue((set?["values"] as? [String] ?? []).contains("Log a headache with ${applicationName}"))
    }

    /// Each target bundles its catalogs (the generated project's resource phases; for English the
    /// compiler only emits what differs from the key, so the built bundle alone can't show it).
    func testEachTargetBundlesItsCatalogs() throws {
        let pbx = try String(contentsOf: Self.ios.appendingPathComponent("OpenCircuit.xcodeproj/project.pbxproj"),
                             encoding: .utf8)
        XCTAssertEqual(pbx.components(separatedBy: "/* Localizable.xcstrings in Resources */,").count - 1, 3)
        XCTAssertEqual(pbx.components(separatedBy: "/* InfoPlist.xcstrings in Resources */,").count - 1, 3)
        XCTAssertEqual(pbx.components(separatedBy: "/* AppShortcuts.xcstrings in Resources */,").count - 1, 1)
        let yml = try String(contentsOf: Self.ios.appendingPathComponent("project.yml"), encoding: .utf8)
        XCTAssertTrue(yml.contains("developmentLanguage: en"))
        XCTAssertTrue(yml.contains("LOCALIZATION_PREFERS_STRING_CATALOGS: YES"))
        XCTAssertTrue(yml.contains("SWIFT_EMIT_LOC_STRINGS: YES"))
        // The app's own plural variants are compiled into its bundle.
        XCTAssertNotNil(Bundle.main.path(forResource: "Localizable", ofType: "stringsdict", inDirectory: nil,
                                         forLocalization: "en"))
    }
}
