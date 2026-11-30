import XCTest
@testable import OpenCircuitKit

/// #397 (decision 99b/99g): the Kit's user-facing copy lives in its own compiled catalog, found
/// through `Bundle.module`, never the app's main bundle.
final class LocalizationBundleTests: XCTestCase {
    private let missing = "\u{1}missing\u{1}"

    func testTheCompiledKitCatalogIsInThePackageBundle() {
        let bundle = KitLocalization.bundle
        XCTAssertNotEqual(bundle, Bundle.main, "the Kit must not look its copy up in the main bundle")
        XCTAssertTrue(bundle.localizations.contains("en"), "localizations: \(bundle.localizations)")
        // For the development language the compiler emits only what differs from the key: the plural
        // variants. Finding them in the package bundle proves the Kit catalog was compiled into it.
        XCTAssertNotNil(bundle.path(forResource: "Localizable", ofType: "stringsdict", inDirectory: nil,
                                    forLocalization: "en"))
        XCTAssertNotEqual(bundle.localizedString(forKey: "%lld minutes", value: missing, table: nil), missing)
    }

    func testKitCopyReadsAsBeforeInEnglish() {
        XCTAssertEqual(WorkoutSportType.runningOutdoor.displayName, "Outdoor Running")
        XCTAssertEqual(MetricKind.restingHeartRate.displayName, "Resting HR")
        // The HealthKit unit identifiers are machine text and stay exactly as they were.
        XCTAssertEqual(MetricKind.exerciseMinutes.unit, "min")
        XCTAssertEqual(MetricKind.activeEnergy.unit, "kcal")
    }

    /// The Kit's plurals are catalog variants with the exact English the hand-rolled `n == 1` had.
    func testKitPluralsKeepTheirEnglish() {
        let b = KitLocalization.bundle
        XCTAssertEqual(String(localized: "\(1) minutes", bundle: b), "1 minute")
        XCTAssertEqual(String(localized: "\(2) minutes", bundle: b), "2 minutes")
        XCTAssertEqual(String(localized: "\(1) hours", bundle: b), "1 hour")
        XCTAssertEqual(String(localized: "\(3) hours", bundle: b), "3 hours")
        // Through the real paths, and never grouped (99a): master printed "1234".
        XCTAssertEqual(SleepConfidence.approximateDuration(1234 * 3600), "1234 hours")
        XCTAssertEqual(SleepConfidence.approximateDuration(60), "1 minute")
        XCTAssertEqual(SleepEditedNightNotice.duration(1234 * 3600), "1234 hours")
        XCTAssertEqual(CountText.format(NSLocalizedString("%lld minutes", bundle: b, comment: ""), 1234), "1234 minutes")
    }

    /// Every Kit lookup names `bundle: .module` (a `.main` lookup would silently miss the Kit catalog
    /// once the app ships a second language). Read from the sources, like the audit script does. The one
    /// exception is a test seam: a file that declares `in bundle: Bundle = .module` may pass it on as
    /// `bundle: bundle` (the tests render German and Spanish through the Kit's `.lproj` bundles).
    func testEveryKitLookupUsesTheModuleBundle() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/OpenCircuitKit")
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)!
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        XCTAssertFalse(files.isEmpty)
        var offenders: [String] = []
        for url in files {
            let text = try String(contentsOf: url, encoding: .utf8)
            let seam = text.contains("bundle: Bundle = .module")
            for line in text.components(separatedBy: "\n")
            where line.contains("String(localized:") || line.contains("NSLocalizedString(") {
                let calls = line.components(separatedBy: "String(localized:").count - 1
                    + line.components(separatedBy: "NSLocalizedString(").count - 1
                let module = line.components(separatedBy: "bundle: .module").count - 1
                    + (seam ? line.components(separatedBy: "bundle: bundle").count - 1 : 0)
                if module < calls, !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                    offenders.append("\(url.lastPathComponent): \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }
        XCTAssertEqual(offenders, [], "Kit lookups without bundle: .module")
    }
}
