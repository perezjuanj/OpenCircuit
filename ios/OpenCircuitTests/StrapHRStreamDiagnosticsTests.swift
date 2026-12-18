import XCTest
import OpenCircuitKit
import ZeppKit
@testable import OpenCircuit

// The strap's live heart-rate stream dying SILENTLY (triage 2026-12-18, a Helio tester on hw
// 0.132.24.2 — a different hardware revision from the one the GATT table was verified on): Measure
// sat on "measuring…" and a 12-minute workout recorded steps but zero heart-rate readings, with
// nothing in the diagnostics bundle saying why. Every test here is written against session API that
// exists on master too, so this file runs unchanged on master's code and shows each silence there:
//   • a start refused because `0x2A37` was never discovered used to do NOTHING at all;
//   • a FAILED `0x2A37` notify enable (iOS "Encryption is insufficient", a declined pairing prompt)
//     was dropped on the floor, because only `pendingNotify` characteristics were handled;
//   • a workout stream with zero valid readings left no record anywhere.
// Fixtures mirror `HelioSessionTests` (file-private there); every key and value is synthetic.

private let diagKeyHex = "00112233445566778899aabbccddeeff"
private let diagStrapPrivateKey = Array(UInt8(0x81)...UInt8(0x98))
private let diagStrapRandom = Array(UInt8(0xf0)...UInt8(0xff))

/// The endpoints a Helio lists, with the controls (§3.5), as `HelioSessionTests.helioServices`.
private let diagHelioServices: [(endpoint: UInt16, flag: UInt8)] = [
    (0x0000, 0), (0x000A, 1), (0x000F, 0), (0x001A, 1), (0x001D, 0), (0x0029, 0), (0x0043, 0), (0x0047, 0), (0x004B, 0),
    (0x0082, 0),
]

/// A device-info reply (§5.3), as `HelioSessionTests.deviceInfoReply` (made-up versions).
private let diagDeviceInfoReply: [UInt8] = [0x02, 0x01, 0x0c, 0, 0, 0, 0, 0, 0, 0]
    + Array("9.9.9.9".utf8) + [0] + Array("1.2.3.4".utf8) + [0]

@MainActor
private final class DiagKeyStore: HelioKeyStoring {
    var text: String?
    var isRejected = false
    init(_ text: String?) { self.text = text }
    func load() -> ZeppAuthKey? { text.flatMap(HelioKeyText.parse) }
    func save(pasted text: String) throws -> Bool {
        guard HelioKeyText.normalized(text) != nil else { return false }
        self.text = text
        isRejected = false
        return true
    }
    func forget() { text = nil; isRejected = false }
    func markRejected() { isRejected = true }
}

/// `HelioTransport` over `FakeZeppDevice`, as `HelioSessionTests.FakeStrapTransport`: deliveries are
/// QUEUED and handed to the session by `drain()`, as CoreBluetooth hands them over on a later
/// run-loop turn, never inside a write.
@MainActor
private final class DiagStrapTransport: HelioTransport {
    let device: FakeZeppDevice
    weak var session: HelioSession?
    var available = Set(ZeppCharacteristic.allCases).subtracting([.firmwareRevision, .currentTime])
    var maxWriteLength = 244
    private(set) var writes: [ZeppWrite] = []
    private var inbox: [(ZeppCharacteristic, [UInt8]?, Bool)] = []

    init(device: FakeZeppDevice) { self.device = device }

    func has(_ characteristic: ZeppCharacteristic) -> Bool { available.contains(characteristic) }
    func canNotify(_ characteristic: ZeppCharacteristic) -> Bool {
        has(characteristic) && ![ZeppCharacteristic.hardwareRevision, .firmwareRevision, .currentTime].contains(characteristic)
    }

    func write(_ write: ZeppWrite) {
        writes.append(write)
        for n in device.phoneWrote(write) { inbox.append((n.characteristic, n.bytes, false)) }
    }

    func setNotify(_ characteristic: ZeppCharacteristic, enabled: Bool) {
        inbox.append((characteristic, nil, enabled))
    }

    func read(_ characteristic: ZeppCharacteristic) {
        switch characteristic {
        case .hardwareRevision: inbox.append((characteristic, Array("9.9.9.9".utf8), false))
        case .batteryLevel: inbox.append((characteristic, [64], false))
        default: break
        }
    }

    /// A raw notification on a standard characteristic (e.g. `0x2A37`).
    func push(_ characteristic: ZeppCharacteristic, _ bytes: [UInt8]) {
        inbox.append((characteristic, bytes, false))
    }

    func drain() {
        var guardCount = 0
        while !inbox.isEmpty, guardCount < 100_000 {
            guardCount += 1
            let (characteristic, bytes, enabled) = inbox.removeFirst()
            if let bytes {
                session?.received(characteristic, bytes)
            } else {
                session?.notificationStateChanged(characteristic, enabled: enabled, failed: false)
            }
        }
    }
}

/// A connected, authenticated session with a hand-driven clock (the `LiveMeasureRig` shape).
/// `withoutHeartRateCharacteristic` models the open question on the tester's hardware revision:
/// a GATT dump with no `0x2A37` (§2 verified it present only on hw 0.132.27.2).
@MainActor
private final class DiagRig {
    var clock = Date(timeIntervalSince1970: 1_760_000_000)
    var events: [HelioSessionEvent] = []
    private(set) var session: HelioSession!
    private(set) var transport: DiagStrapTransport!

    init(withoutHeartRateCharacteristic: Bool = false) {
        let device = FakeZeppDevice(authKey: ZeppHex.bytes(diagKeyHex)!, privateKey: diagStrapPrivateKey,
                                    random: diagStrapRandom, writeLength: 244)
        device.services = diagHelioServices
        device.deviceInfoReply = diagDeviceInfoReply
        let transport = DiagStrapTransport(device: device)
        if withoutHeartRateCharacteristic { transport.available.remove(.heartRateMeasurement) }
        let keys = DiagKeyStore(diagKeyHex)
        let session = HelioSession(transport: transport, identityID: "5B1E4C2A-0000-4000-8000-0000000000D1",
                                   key: keys.load(), keyStore: keys,
                                   sink: nil, findState: HelioFindState(),
                                   onSyncFinished: { _, _ in }, onEvent: { [weak self] in self?.events.append($0) },
                                   clock: { [unowned self] in self.clock }, autoTick: false, autoSyncOnConnect: false)
        transport.session = session
        self.session = session
        self.transport = transport
        session.start()
        transport.drain()
    }

    func advance(_ seconds: TimeInterval) {
        clock = clock.addingTimeInterval(seconds)
        session.tick(now: clock)
    }
}

/// The two silent failure points of a Measure, and the workout stream's missing record — written
/// against master-era API only, so the whole class is the master-red / branch-green proof.
@MainActor
final class StrapHRStreamDiagnosticsTests: XCTestCase {

    /// (a) `0x2A37` never discovered: starting a Measure used to do NOTHING — no stream, no notice,
    /// no breadcrumb — while the card's control simply vanished. Now the no-reading notice comes up
    /// and a counts-only report is emitted for the bundle.
    func testAMeasureStartWithoutTheCharacteristicLeavesTheNoticeAndAReport() {
        let rig = DiagRig(withoutHeartRateCharacteristic: true)
        XCTAssertTrue(rig.session.isAuthenticated, "the rig authenticates; only 0x2A37 is missing")
        XCTAssertFalse(rig.session.canStreamHeartRate)
        let eventsBeforeStart = rig.events.count

        rig.session.startLiveHeartRate(duration: 90)
        XCTAssertFalse(rig.session.liveHeartRateRunning, "nothing can stream; nothing may start")
        XCTAssertTrue(rig.session.measureEndedWithoutReading,
                      "the person must see WHY there is no reading, not a silently missing control")
        XCTAssertTrue(StrapLiveHeartRate(session: rig.session).noReading)
        XCTAssertGreaterThan(rig.events.count, eventsBeforeStart,
                             "the refused start leaves a record for the diagnostics bundle")
        XCTAssertEqual(rig.transport.writes.filter { $0.characteristic == .activityControl }.count, 0,
                       "nothing was sent for the refused start")
    }

    /// (a, per connection) With `0x2A37` missing, the connection itself records that live HR can't
    /// run, even when no Measure or workout is attempted on it.
    func testAConnectionThatCannotStreamLeavesARecordAtSetup() {
        let rig = DiagRig(withoutHeartRateCharacteristic: true)
        XCTAssertGreaterThan(rig.events.count, 1,
                             "beyond .authenticated, setup records that the stream can't run here")
    }

    /// (b) A FAILED `0x2A37` notify enable (iOS 'Encryption is insufficient' after a declined
    /// pairing prompt) used to be dropped: the Measure kept running as dead air to its 90 s end.
    /// Now it ends at once with the notice and its report.
    func testAFailedNotifyEnableEndsTheMeasureWithTheNotice() {
        let rig = DiagRig()
        rig.session.startLiveHeartRate(duration: 90)
        XCTAssertTrue(rig.session.liveHeartRateRunning)
        let eventsBeforeFailure = rig.events.count

        rig.session.notificationStateChanged(.heartRateMeasurement, enabled: false, failed: true)
        XCTAssertFalse(rig.session.liveHeartRateRunning,
                       "a stream whose frames can never arrive is over, not 'measuring…'")
        XCTAssertTrue(rig.session.measureEndedWithoutReading)
        XCTAssertTrue(StrapLiveHeartRate(session: rig.session).noReading)
        XCTAssertGreaterThan(rig.events.count, eventsBeforeFailure, "the failed enable leaves a record")
    }

    /// (b, workouts) The same failed enable during a workout's stream leaves a record too (the
    /// stream itself is left to the restart watchdog, #227).
    func testAFailedNotifyEnableDuringAWorkoutLeavesARecord() {
        let rig = DiagRig()
        rig.session.startWorkoutHeartRate()
        XCTAssertTrue(rig.session.liveHeartRateRunning)
        let eventsBeforeFailure = rig.events.count

        rig.session.notificationStateChanged(.heartRateMeasurement, enabled: false, failed: true)
        XCTAssertTrue(rig.session.liveHeartRateRunning, "the workout stream is never cut by this")
        XCTAssertGreaterThan(rig.events.count, eventsBeforeFailure)
    }

    /// (c) A workout stream with no valid reading in its first 30 s leaves one counts-only record
    /// (the tester's 12-minute walking workout had 1023 steps and zero HR readings, and the bundle
    /// held nothing about it). The stream itself keeps running.
    func testAWorkoutStreamWithNoReadingsLeavesOneRecordAtThirtySeconds() {
        let rig = DiagRig()
        rig.session.startWorkoutHeartRate()
        let eventsAfterStart = rig.events.count

        for _ in 0..<6 { rig.advance(5) }   // 30 s, nothing valid
        XCTAssertTrue(rig.session.liveHeartRateRunning, "reported, never stopped")
        XCTAssertGreaterThan(rig.events.count, eventsAfterStart,
                             "a workout recording 0 HR must say so in the next export")

        let count = rig.events.count
        for _ in 0..<6 { rig.advance(5) }   // one record per workout stream, not one per tick
        XCTAssertEqual(rig.events.count, count, "at most one record per workout stream")
    }

    /// (c) A workout stream that ENDS with zero valid readings before the 30 s check leaves the
    /// record at its end.
    func testAWorkoutStreamEndingEarlyWithNoReadingsLeavesTheRecord() {
        let rig = DiagRig()
        rig.session.startWorkoutHeartRate()
        let eventsAfterStart = rig.events.count
        rig.advance(10)
        rig.session.stopWorkoutHeartRate()
        XCTAssertGreaterThan(rig.events.count, eventsAfterStart)
    }

    /// A workout stream that DOES read leaves no such record: the first valid frame settles it.
    /// (Green on master and on the branch: the guard that the new line can't cry wolf.)
    func testAWorkoutStreamWithAReadingLeavesNoRecord() {
        let rig = DiagRig()
        rig.session.startWorkoutHeartRate()
        rig.transport.drain()   // deliver the notify confirm and the start's 05 reply
        rig.transport.push(.heartRateMeasurement, [0x00, 96])
        rig.transport.drain()
        let eventsAfterFrame = rig.events.count
        for _ in 0..<8 { rig.advance(5) }   // 40 s
        rig.session.stopWorkoutHeartRate()
        XCTAssertEqual(rig.events.count, eventsAfterFrame, "a working stream has nothing to report")
    }
}
