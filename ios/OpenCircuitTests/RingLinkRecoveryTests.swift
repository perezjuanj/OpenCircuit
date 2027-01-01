import XCTest
import CoreBluetooth
@testable import OpenCircuit

/// The ring's link recovery that needs no radio: what a Bluetooth power cycle leaves armed, and which
/// error means the bond itself is gone.
@MainActor
final class RingLinkRecoveryTests: XCTestCase {
    private let key = "com.opencircuit.ring.activePeripheralID"
    private var saved: String?

    override func setUp() async throws { saved = UserDefaults.standard.string(forKey: key) }
    override func tearDown() async throws {
        RingScanner.shared.disconnect()
        UserDefaults.standard.set(saved, forKey: key)
    }

    private func lose(_ state: CBManagerState, want: Bool, ring: String?) -> Bool {
        UserDefaults.standard.set(ring, forKey: key)
        RingScanner.shared.setWantConnectionForTesting(want)
        RingScanner.shared.centralStateChanged(state)
        return RingScanner.shared.reconnectWhenPoweredOn
    }

    func testLosingBluetoothArmsTheReconnectOnlyWhenOneIsWanted() {
        let ring = UUID().uuidString
        XCTAssertTrue(lose(.poweredOff, want: true, ring: ring))
        XCTAssertEqual(RingScanner.shared.state, .poweredOff)
        XCTAssertTrue(lose(.resetting, want: true, ring: ring))
        XCTAssertFalse(lose(.poweredOff, want: false, ring: ring), "after a user stop nothing reconnects")
        XCTAssertFalse(lose(.poweredOff, want: true, ring: nil), "no saved ring")
    }

    func testTheLinkBreadcrumbReachesTheDiagnosticsExport() {
        let row = MetricRecord(date: Date(), source: RingScanner.linkBreadcrumbSource, detail: "silent challenges=0")
        XCTAssertTrue(DiagnosticsReport.historyDrainSection([row]) { _ in "t" }.contains("  t  ring-link  silent challenges=0"))
    }

    func testOnlyARemovedBondReadsAsPairingLost() {
        XCTAssertTrue(RingScanner.isPairingLost(CBError(.peerRemovedPairingInformation)))
        XCTAssertFalse(RingScanner.isPairingLost(CBError(.connectionTimeout)))
    }
}
