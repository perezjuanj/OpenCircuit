import XCTest
@testable import OpenCircuit

// The device chip's words (decision 108): key phrases pinned, no vendor or competitor names, and a
// German and a Spanish value for every key it added.

final class DeviceChipCopyTests: XCTestCase {

    private var all: [String] {
        [DeviceChipCopy.sheetTitle, DeviceChipCopy.done, DeviceChipCopy.chipHint, DeviceChipCopy.stateConnected,
         DeviceChipCopy.stateNotConnected, DeviceChipCopy.stateLooking, DeviceChipCopy.stateSyncing,
         DeviceChipCopy.battery(76), DeviceChipCopy.batteryCharging(76), DeviceChipCopy.batteryUnknown,
         DeviceChipCopy.batteryOutOfDate, DeviceChipCopy.synced("6 seconds ago"), DeviceChipCopy.lastSyncedNever,
         DeviceChipCopy.lastSynced("6 seconds ago"), DeviceChipCopy.syncNow, DeviceChipCopy.syncing]
    }

    func testKeyPhrases() {
        XCTAssertEqual(DeviceChipCopy.sheetTitle, "Device")
        XCTAssertEqual(DeviceChipCopy.chipHint, "Opens device status.")
        XCTAssertEqual(DeviceChipCopy.battery(76), "battery 76 percent")
        XCTAssertEqual(DeviceChipCopy.batteryCharging(5), "battery 5 percent, charging")
        XCTAssertEqual(DeviceChipCopy.synced("6 seconds ago"), "synced 6 seconds ago")
        XCTAssertEqual(DeviceChipCopy.lastSynced("6 seconds ago"), "Last synced 6 seconds ago")
        XCTAssertEqual(DeviceChipCopy.lastSyncedNever, "Not synced yet")
    }

    func testNoThousandsGroupingInTheBattery() {
        XCTAssertFalse(DeviceChipCopy.battery(100).contains(","))
    }

    func testNoCompetitorOrOtherVendorNames() {
        let banned = ["whoop", "oura", "garmin", "fitbit", "apple watch", "polar", "samsung", "ultrahuman", "eight sleep"]
        let sources = ["Dashboard/DeviceChipCopy.swift", "Dashboard/DeviceChip.swift", "Dashboard/DeviceChipState.swift",
                       "Dashboard/DeviceStatusSheet.swift", "Dashboard/DeviceAttention.swift"]
        let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let text = (all + sources.compactMap {
            try? String(contentsOf: ios.appendingPathComponent("OpenCircuit/" + $0), encoding: .utf8)
        }).joined(separator: "\n").lowercased()
        for name in banned { XCTAssertFalse(text.contains(name), name) }
    }

    func testEveryNewKeyHasGermanAndSpanish() throws {
        let strings = try CatalogSource.strings("OpenCircuit/Localizable.xcstrings")
        let keys = ["Device", "Opens device status.", "connected", "not connected", "looking for it",
                    "connected and syncing", "battery %@ percent", "battery %@ percent, charging",
                    "battery level unknown", "battery level out of date", "synced %@", "Not synced yet",
                    "Last synced %@"]
        for key in keys {
            let entry = try XCTUnwrap(strings[key], "missing catalog key \(key)")
            for lang in CatalogSource.languages {
                let value = CatalogSource.unit(CatalogSource.localization(entry, lang)).value
                XCTAssertFalse((value ?? "").isEmpty, "\(key) has no \(lang) value")
            }
        }
    }
}
