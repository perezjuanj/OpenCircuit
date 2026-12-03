import XCTest
@testable import OpenCircuit

// Decision 108c: the in-list connection card shows ONLY when the person must act, decided by one pure
// predicate. One test per attention state (both devices where it applies), and the transient states
// that must NOT show it.

final class DeviceAttentionTests: XCTestCase {

    private func ring(_ state: RingScanner.State = .connected("Test Ring"), bt: RingScanner.BTAvailability = .ready,
                      found: Int = 0, saved: Bool = true, notStreaming: Bool = false,
                      measureFailed: Bool = false, stalled: Bool = false) -> Bool {
        DeviceAttention.needsCard(ring: .init(scannerState: state, btAvailability: bt, discoveredCount: found,
                                              hasSavedRing: saved, notStreaming: notStreaming,
                                              userMeasureFailed: measureFailed, recorderStalled: stalled))
    }

    private func strap(_ kind: HelioStatus.Kind, warnings: Bool = false) -> Bool {
        DeviceAttention.needsCard(strap: .init(kind: kind, hasRecordingWarnings: warnings))
    }

    // MARK: Ring: must act

    func testRingWithNoSavedDeviceNeedsTheCard() { XCTAssertTrue(ring(.idle, saved: false)) }
    func testRingBluetoothOffNeedsTheCard() {
        XCTAssertTrue(ring(.poweredOff))
        XCTAssertTrue(ring(.idle, bt: .poweredOff))
    }
    func testRingBluetoothNotAllowedNeedsTheCard() {
        XCTAssertTrue(ring(.unauthorized))
        XCTAssertTrue(ring(.idle, bt: .denied))
    }
    func testSeveralRingsFoundNeedsTheCard() { XCTAssertTrue(ring(.scanning, found: 2)) }
    func testRingNotFoundAfterTheScanNeedsTheCard() { XCTAssertTrue(ring(.noRingFound)) }
    func testRingNotStreamingNeedsTheCard() { XCTAssertTrue(ring(notStreaming: true)) }
    func testFailedMeasurementNeedsTheCard() { XCTAssertTrue(ring(measureFailed: true)) }
    func testStoppedRecorderNeedsTheCard() { XCTAssertTrue(ring(stalled: true)) }

    // MARK: Ring: transient, chip only

    func testRingConnectedAndHealthyDoesNot() { XCTAssertFalse(ring()) }
    func testRingScanningAtLaunchDoesNot() {
        XCTAssertFalse(ring(.scanning, found: 0))
        XCTAssertFalse(ring(.scanning, found: 1))
    }
    func testRingConnectingDoesNot() { XCTAssertFalse(ring(.connecting("Test Ring"))) }
    func testRingSavedAndIdleDoesNot() { XCTAssertFalse(ring(.idle, saved: true)) }

    // MARK: Strap: must act

    func testStrapNotSetUpNeedsTheCard() { XCTAssertTrue(strap(.notSetUp)) }
    func testStrapKeyNeededNeedsTheCard() { XCTAssertTrue(strap(.keyNeeded)) }
    func testStrapKeyRejectedNeedsTheCard() { XCTAssertTrue(strap(.keyRejected)) }
    func testStrapBluetoothOffOrDeniedNeedsTheCard() {
        XCTAssertTrue(strap(.bluetoothOff))
        XCTAssertTrue(strap(.bluetoothDenied))
    }
    func testStrapNotFoundNeedsTheCard() { XCTAssertTrue(strap(.notFound)) }
    func testStrapBusyNeedsTheCard() { XCTAssertTrue(strap(.strapBusy)) }
    func testStrapUnsupportedNeedsTheCard() { XCTAssertTrue(strap(.unsupported)) }
    func testStrapRecordingWarningsNeedTheCardEvenWhenReady() {
        XCTAssertTrue(strap(.ready, warnings: true))
        XCTAssertTrue(strap(.syncing, warnings: true))
    }

    // MARK: Strap: transient, chip only

    func testStrapReadyDoesNot() { XCTAssertFalse(strap(.ready)) }
    func testStrapSyncingDoesNot() { XCTAssertFalse(strap(.syncing)) }
    func testStrapSearchingConnectingAndSettingUpDoNot() {
        for kind in [HelioStatus.Kind.searching, .connecting, .authenticating, .settingUp] {
            XCTAssertFalse(strap(kind), "\(kind)")
        }
    }
    func testStrapDisconnectedDoesNot() { XCTAssertFalse(strap(.disconnected)) }

    // MARK: Wiring (source)

    private func source(_ path: String) throws -> String {
        let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }

    /// The text of `private var <name>` in ContentView, up to the next blank-line-separated member.
    private func body(of marker: String, in text: String) throws -> String {
        let start = try XCTUnwrap(text.range(of: marker), marker)
        let rest = text[start.upperBound...]
        let end = rest.range(of: "\n    }\n")?.upperBound ?? rest.endIndex
        return String(rest[..<end])
    }

    func testTodayListGatesTheConnectionBlockOnTheAttentionPredicate() throws {
        let content = try source("OpenCircuit/ContentView.swift")
        let list = try body(of: "private var todayList: some View {", in: content)
        let scores = try XCTUnwrap(list.range(of: "todayScoresCard"))
        let gate = try XCTUnwrap(list.range(of: "if deviceNeedsCard {"), "todayList must gate the card on deviceNeedsCard")
        XCTAssertLessThan(scores.lowerBound, gate.lowerBound, "the card stays right after the scores card")
        let connection = try XCTUnwrap(list.range(of: "connectionCard"))
        XCTAssertGreaterThan(connection.lowerBound, gate.lowerBound)
        XCTAssertTrue(try body(of: "private var deviceNeedsCard: Bool {", in: content).contains("DeviceAttention.needsCard"))
    }

    func testBothTodayLayoutsCarryTheChip() throws {
        let content = try source("OpenCircuit/ContentView.swift")
        XCTAssertEqual(content.components(separatedBy: ".toolbar { deviceChipButton; editTodayButton }").count - 1, 2,
                       "the compact stack and the wide column each put the chip before Edit")
        XCTAssertFalse(content.contains(".toolbar { editTodayButton }"))
        XCTAssertTrue(try body(of: "private var deviceChipButton: some ToolbarContent {", in: content).contains("DeviceChip("))
        XCTAssertTrue(content.contains(".sheet(isPresented: $showDeviceSheet)"))
    }
}
