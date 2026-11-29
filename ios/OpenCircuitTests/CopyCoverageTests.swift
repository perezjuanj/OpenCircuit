import XCTest
@testable import OpenCircuit
import OpenCircuitKit
import ZeppKit

/// #397 (fix round 1, S3): the surfaces the first pass missed now come from the catalog. Functions
/// run with every catalog lookup marked (`CatalogLookupMarker`); static copy is checked against the
/// committed catalog's keys. English is unchanged (asserted without the marker).
final class CopyCoverageTests: XCTestCase {
    private func catalogKeys() throws -> Set<String> {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("OpenCircuit/Localizable.xcstrings")
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        return Set((json?["strings"] as? [String: Any] ?? [:]).keys)
    }

    @MainActor func testShortcutsDialogsComeFromTheCatalog() {
        let time = StrapWakeAlarmTime(hour: 7, minute: 0, days: .everyDay)
        let noon = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
        CatalogLookupMarker.run {
            XCTAssertTrue(CatalogLookupMarker.isMarked(WearableShortcuts.vibrated("Helio Strap", 2).dialog))
            XCTAssertTrue(CatalogLookupMarker.isMarked(WearableShortcuts.sentence(.timedOut, "Helio Strap")))
            XCTAssertTrue(CatalogLookupMarker.isMarked(WearableShortcuts.describe(time, now: noon)))
        }
        XCTAssertTrue(WearableShortcuts.describe(time, now: noon).hasSuffix(", every day"))
    }

    @MainActor func testStrapErrorsAndDeviceSentencesComeFromTheCatalog() {
        CatalogLookupMarker.run {
            XCTAssertTrue(CatalogLookupMarker.isMarked(HelioSession.describe(ZeppFindDevice.Error.alreadyActive)))
            XCTAssertTrue(CatalogLookupMarker.isMarked(SharedScreenCopy.exportNoNights(.ringConn)))
            XCTAssertTrue(CatalogLookupMarker.isMarked(ProfileDeviceCopy.healthWriting(.helioStrap)))
            XCTAssertTrue(CatalogLookupMarker.isMarked(RingSession.workoutDetectedCopy(kind: .walking, duration: 1800,
                                                                                       start: Date()).title))
        }
        XCTAssertEqual(HelioSession.describe(ZeppFindDevice.Error.alreadyActive), "The strap is already vibrating.")
        XCTAssertEqual(SharedScreenCopy.exportNoNights(.helioStrap), "No recorded nights yet — sync your strap first.")
        XCTAssertEqual(ProfileDeviceCopy.healthWriting(.ringConn), "OpenCircuit is writing your ring's metrics into Apple Health.")
        XCTAssertEqual(RingSession.workoutDetectedCopy(kind: .running, duration: 1800, start: Date()).title, "Possible run detected")
    }

    /// Sources & methods: every title and method paragraph is a catalog key (citations stay as published).
    func testSourcesAndMethodsTextIsInTheCatalog() throws {
        let keys = try catalogKeys()
        for source in HealthSources.all {
            XCTAssertTrue(keys.contains(source.title), source.title)
            XCTAssertTrue(keys.contains(source.method), String(source.method.prefix(60)))
        }
    }

    func testStaticCopyTheReviewListedIsInTheCatalog() throws {
        let keys = try catalogKeys()
        for s in [HelioStatus.keyOriginCopy, HelioSetupView.keyStorageNote, ProfileDeviceCopy.exportNote] {
            XCTAssertTrue(keys.contains(s), String(s.prefix(60)))
        }
    }
}
