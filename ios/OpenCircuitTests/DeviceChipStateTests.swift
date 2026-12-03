import XCTest
@testable import OpenCircuit

// The Today device chip's look per state (decision 108a), for the ring's inputs and the strap's. The
// mapping is pure: both devices reduce to `DeviceChipInputs`, so every row is pinned for both.

final class DeviceChipStateTests: XCTestCase {

    private func connected(_ name: String = "Test Device", battery: Int? = 76, stale: Bool = false,
                           charging: Bool = false, syncing: Bool = false, synced: String? = nil) -> DeviceChipInputs {
        DeviceChipInputs(deviceName: name, link: .connected, batteryPercent: battery, batteryStale: stale,
                         charging: charging, syncing: syncing, lastSyncedRelative: synced)
    }

    private let names = [ActiveDeviceChoice.ringConn.displayName, ActiveDeviceChoice.helioStrap.displayName]

    // MARK: Level boundaries

    func testBatteryGlyphBoundaries() {
        for name in names {
            let rows: [(Int, KeylineIcon, DeviceChipState.Tint)] = [
                (100, .batteryFull, .secondary), (76, .batteryFull, .secondary), (70, .batteryFull, .secondary),
                (69, .batteryMedium, .secondary), (30, .batteryMedium, .secondary), (29, .batteryLow, .secondary),
                (20, .batteryLow, .secondary), (19, .batteryLow, .red), (1, .batteryLow, .red), (0, .batteryLow, .red),
            ]
            for (pct, icon, tint) in rows {
                let s = DeviceChipState.make(connected(name, battery: pct))
                XCTAssertEqual(s.icon, icon, "\(name) \(pct)%")
                XCTAssertEqual(s.tint, tint, "\(name) \(pct)%")
                XCTAssertEqual(s.number, pct)
                XCTAssertEqual(s.opacity, 1)
            }
        }
    }

    func testChargingOverridesLowRed() {
        for name in names {
            let low = DeviceChipState.make(connected(name, battery: 15, charging: true))
            XCTAssertEqual(low.icon, .batteryCharging)
            XCTAssertEqual(low.tint, .green)
            XCTAssertEqual(low.number, 15)
            let mid = DeviceChipState.make(connected(name, battery: 55, charging: true))
            XCTAssertEqual(mid.icon, .batteryCharging)
            XCTAssertEqual(mid.tint, .green)
        }
    }

    func testStaleBatteryIsGlyphOnlyNoNumber() {
        for name in names {
            let s = DeviceChipState.make(connected(name, battery: 12, stale: true))
            XCTAssertEqual(s.icon, .battery)
            XCTAssertNil(s.number)
            XCTAssertEqual(s.tint, .secondary, "a stale low reading is not red")
            XCTAssertTrue(s.voiceOver.contains("out of date"))
            XCTAssertFalse(s.voiceOver.contains("12"))
        }
    }

    func testChargingFrameIsFreshEvenIfFlaggedStale() {
        let s = DeviceChipState.make(connected(battery: 40, stale: true, charging: true))
        XCTAssertEqual(s.icon, .batteryCharging)
        XCTAssertEqual(s.number, 40)
    }

    func testUnknownBatteryIsOutlineWithoutNumber() {
        for name in names {
            let s = DeviceChipState.make(connected(name, battery: nil))
            XCTAssertEqual(s.icon, .battery)
            XCTAssertNil(s.number)
            XCTAssertTrue(s.voiceOver.contains("unknown"))
        }
    }

    // MARK: Link states

    func testNotConnectedIsDimmedBluetoothWithoutNumber() {
        for name in names {
            let s = DeviceChipState.make(DeviceChipInputs(deviceName: name, link: .notConnected, batteryPercent: 80))
            XCTAssertEqual(s.icon, .bluetooth)
            XCTAssertEqual(s.opacity, 0.4)
            XCTAssertNil(s.number)
            XCTAssertFalse(s.pulses)
            XCTAssertTrue(s.voiceOver.contains("not connected"))
        }
    }

    func testSearchingShowsTheSearchingGlyph() {
        for name in names {
            let s = DeviceChipState.make(DeviceChipInputs(deviceName: name, link: .searching, batteryPercent: 80))
            XCTAssertEqual(s.icon, .bluetoothSearching)
            XCTAssertNil(s.number)
            XCTAssertEqual(s.opacity, 1)
        }
    }

    func testSyncingPulsesTheBatteryGlyphAndKeepsTheNumber() {
        for name in names {
            let s = DeviceChipState.make(connected(name, battery: 76, syncing: true))
            XCTAssertTrue(s.pulses)
            XCTAssertEqual(s.icon, .batteryFull)
            XCTAssertEqual(s.number, 76)
            XCTAssertFalse(DeviceChipState.make(connected(name, battery: 76)).pulses)
        }
    }

    func testBatteryIsClampedToAPercentage() {
        XCTAssertEqual(DeviceChipState.make(connected(battery: 140)).number, 100)
        XCTAssertEqual(DeviceChipState.make(connected(battery: -3)).number, 0)
    }

    // MARK: VoiceOver

    func testVoiceOverNamesTheDeviceStateBatteryAndSync() {
        for name in names {
            let s = DeviceChipState.make(connected(name, battery: 76, synced: "6 seconds ago"))
            XCTAssertEqual(s.voiceOver, "\(name), connected, battery 76 percent, synced 6 seconds ago.")
        }
    }

    func testVoiceOverSaysCharging() {
        let s = DeviceChipState.make(connected(battery: 40, charging: true))
        XCTAssertTrue(s.voiceOver.contains("battery 40 percent, charging"))
    }

    // MARK: Adapters

    func testRingStatesMapToTheRightLink() {
        XCTAssertEqual(DeviceChipInputs.Link(RingScanner.State.connected("Test Ring")), .connected)
        XCTAssertEqual(DeviceChipInputs.Link(RingScanner.State.scanning), .searching)
        XCTAssertEqual(DeviceChipInputs.Link(RingScanner.State.connecting("Test Ring")), .searching)
        for state in [RingScanner.State.idle, .noRingFound, .poweredOff, .unauthorized] {
            XCTAssertEqual(DeviceChipInputs.Link(state), .notConnected, "\(state)")
        }
    }

    func testStrapStatusKindsMapToTheRightLink() {
        for kind in [HelioStatus.Kind.ready, .syncing] { XCTAssertEqual(DeviceChipInputs.Link(kind), .connected) }
        for kind in [HelioStatus.Kind.searching, .connecting, .authenticating, .settingUp] {
            XCTAssertEqual(DeviceChipInputs.Link(kind), .searching, "\(kind)")
        }
        for kind in [HelioStatus.Kind.disconnected, .notFound, .keyNeeded, .keyRejected, .strapBusy, .notSetUp,
                     .bluetoothOff, .bluetoothDenied, .unsupported] {
            XCTAssertEqual(DeviceChipInputs.Link(kind), .notConnected, "\(kind)")
        }
    }
}
