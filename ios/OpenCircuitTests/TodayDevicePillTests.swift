import XCTest
@testable import OpenCircuit

/// Today's device pill: when the full connection card stays on the list, and what the pill says.
@MainActor
final class TodayDevicePillTests: XCTestCase {

    // MARK: Ring

    func testConnectedQuietRingIsThePillAlone() {
        XCTAssertFalse(TodayDeviceCard.ringInline(.connected("R"), reconnectStalled: false, notStreaming: false,
                                                  measureFailed: false, recorderStalled: false))
        XCTAssertEqual(TodayDeviceCard.ringLink(.connected("R"), reconnectStalled: false), .up)
    }

    func testRingNoticesKeepTheCardInline() {
        XCTAssertTrue(TodayDeviceCard.ringInline(.connected("R"), reconnectStalled: false, notStreaming: true,
                                                 measureFailed: false, recorderStalled: false))
        XCTAssertTrue(TodayDeviceCard.ringInline(.connected("R"), reconnectStalled: false, notStreaming: false,
                                                 measureFailed: true, recorderStalled: false))
        XCTAssertTrue(TodayDeviceCard.ringInline(.connected("R"), reconnectStalled: false, notStreaming: false,
                                                 measureFailed: false, recorderStalled: true))
    }

    func testRingReconnectIsQuietUntilItStalls() {
        XCTAssertFalse(TodayDeviceCard.ringInline(.connecting("R"), reconnectStalled: false, notStreaming: false,
                                                  measureFailed: false, recorderStalled: false))
        XCTAssertEqual(TodayDeviceCard.ringLink(.connecting("R"), reconnectStalled: false), .working)
        XCTAssertTrue(TodayDeviceCard.ringInline(.connecting("R"), reconnectStalled: true, notStreaming: false,
                                                 measureFailed: false, recorderStalled: false))
        XCTAssertEqual(TodayDeviceCard.ringLink(.connecting("R"), reconnectStalled: true), .down)
    }

    /// Every state with a button (scan, picker, Bluetooth, search again) keeps the card on Today.
    func testRingActionableStatesStayInline() {
        for state: RingScanner.State in [.idle, .scanning, .noRingFound, .poweredOff, .unauthorized] {
            XCTAssertTrue(TodayDeviceCard.ringInline(state, reconnectStalled: false, notStreaming: false,
                                                     measureFailed: false, recorderStalled: false), "\(state)")
        }
    }

    // MARK: Strap

    func testStrapQuietStatesAreThePillAlone() {
        for kind: HelioStatus.Kind in [.ready, .syncing, .searching, .connecting, .authenticating, .settingUp] {
            XCTAssertFalse(TodayDeviceCard.strapInline(kind, hasRecordingWarnings: false), "\(kind)")
        }
    }

    func testStrapActionableStatesStayInline() {
        for kind: HelioStatus.Kind in [.bluetoothOff, .bluetoothDenied, .notSetUp, .keyNeeded, .notFound,
                                       .keyRejected, .strapBusy, .unsupported, .disconnected] {
            XCTAssertTrue(TodayDeviceCard.strapInline(kind, hasRecordingWarnings: false), "\(kind)")
            XCTAssertEqual(TodayDeviceCard.strapLink(kind), .down, "\(kind)")
        }
    }

    func testStrapRecordingWarningsKeepTheCardInline() {
        XCTAssertTrue(TodayDeviceCard.strapInline(.ready, hasRecordingWarnings: true))
    }

    /// The pill's link ignores the key flags the ContentView passes as constants: every key state
    /// is a not-connected state either way.
    func testStrapLinkDoesNotDependOnKeyFlags() {
        for (hasKey, rejected, saved) in [(true, false, true), (false, false, true), (true, true, true), (false, false, false)] {
            let kind = HelioStatus.from(connection: .idle, phase: nil, hasKey: hasKey, keyRejected: rejected,
                                        hasSavedStrap: saved).kind
            XCTAssertEqual(TodayDeviceCard.strapLink(kind), .down)
            XCTAssertTrue(TodayDeviceCard.strapInline(kind, hasRecordingWarnings: false))
        }
    }

    // MARK: Wiring

    /// The pill sits in Today's top bar and opens the card; the list shows the card only behind the rule.
    func testTodayWiresThePillAndGatesTheCard() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("OpenCircuit")
        let content = try String(contentsOf: app.appendingPathComponent("ContentView.swift"), encoding: .utf8)
        let toolbar = try XCTUnwrap(content.range(of: "private var editTodayButton: some ToolbarContent {"))
        let bar = String(content[toolbar.upperBound...].prefix(1_500))
        XCTAssertTrue(bar.contains("TodayDevicePill(summary: deviceSummary)"))
        XCTAssertTrue(bar.contains(".popover(isPresented: $showDeviceDetails"))
        let list = try XCTUnwrap(content.range(of: "private var todayList: some View {"))
        let body = String(content[list.upperBound...].prefix(3_000))
        let gate = try XCTUnwrap(body.range(of: "TodayCollapsibleRow(isShown: deviceCardInline) {")).lowerBound
        let card = try XCTUnwrap(body.range(of: "connectionCard")).lowerBound
        XCTAssertLessThan(gate, card)
    }

    // MARK: Pill text

    func testLowBatteryNeverWhileCharging() {
        XCTAssertTrue(TodayDeviceSummary(device: .helioStrap, link: .up, battery: 20).isLow)
        XCTAssertFalse(TodayDeviceSummary(device: .helioStrap, link: .up, battery: 21).isLow)
        XCTAssertFalse(TodayDeviceSummary(device: .helioStrap, link: .up, battery: 12, charging: true).isLow)
        XCTAssertFalse(TodayDeviceSummary(device: .helioStrap, link: .down, battery: nil).isLow)
    }

    func testAccessibilityLabelNamesDeviceLinkAndBattery() throws {
        try XCTSkipUnless(Locale.preferredLanguages.first?.hasPrefix("en") ?? true)
        let s = TodayDeviceSummary(device: .helioStrap, link: .up, battery: 76, charging: true)
        XCTAssertEqual(s.accessibilityLabel, "Amazfit Helio Strap, connected, battery 76 percent, charging")
        let down = TodayDeviceSummary(device: .ringConn, link: .down, battery: nil, needsAttention: true)
        XCTAssertEqual(down.accessibilityLabel, "RingConn ring, not connected, needs attention")
    }
}
