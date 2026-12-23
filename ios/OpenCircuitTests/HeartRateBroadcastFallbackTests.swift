import XCTest
import OpenCircuitKit
import ZeppKit
@testable import OpenCircuit

// Decision 121 (#486): live heart rate falls back to Heart Rate Broadcast (HEALTH `83`) when the
// strap sends nothing. Driven end to end against the simulated strap (`FakeZeppDevice`) with a
// hand-driven clock. The strap's `83` switch is modelled by `BroadcastStrap`; every key, identity,
// firmware string and heart-rate value here is synthetic, and every time is in the past.

private let fallbackKeyHex = "00112233445566778899aabbccddeeff"
private let fallbackStrapID = "5B1E4C2A-0000-4000-8000-0000000000F1"

/// The endpoints a Helio lists (§3.5): config encrypted, the live-HR control `0x001D` plaintext.
private let fallbackServices: [(endpoint: UInt16, flag: UInt8)] = [
    (0x0000, 0), (0x000A, 1), (0x000F, 0), (0x001A, 1), (0x001D, 0), (0x0029, 0), (0x0043, 0), (0x0047, 0), (0x004B, 0),
    (0x0082, 0),
]

private func deviceInfo(firmware: String) -> [UInt8] {
    [0x02, 0x01, 0x0c, 0, 0, 0, 0, 0, 0, 0] + Array("9.9.9.9".utf8) + [0] + Array(firmware.utf8) + [0]
}

/// The strap's HEALTH `83` switch, shared by every connection of a test (it persists on a real strap).
private final class BroadcastStrap {
    /// nil: the strap doesn't report `83`.
    var broadcast: Bool? = false
    /// The HEALTH group version (3 is described by the spec, §17.3; 9 is not, so writes are refused).
    var version: UInt8 = 0x03
    /// A write is acknowledged `06 01` but the value doesn't change (§17.4 (c)).
    var keepsValue = false
    /// Reads that asked for `83` (the editor's group and family reads; setup's reads never do).
    private(set) var editorReads = 0
    /// Every config write, in order.
    private(set) var writes: [[UInt8]] = []
    /// Called with each write as it ARRIVES at the strap (before any reply).
    var onWrite: (([UInt8]) -> Void)?

    func answer(_ request: [UInt8]) -> [UInt8]? {
        guard request.count >= 4, request[0] == 0x03 else { return nil }
        let group = request[2]
        let withConstraints = request[1] == 0x01
        var entries: [[UInt8]] = []
        if group == 0x08, request.dropFirst(4).contains(0x83) {
            editorReads += 1
            if let on = broadcast { entries.append([0x83, 0x0b, on ? 0x01 : 0x00]) }
        }
        return [0x04, 0x01, group, group == 0x08 ? version : 0x01, withConstraints ? 0x01 : 0x00, UInt8(entries.count)]
            + entries.flatMap { $0 }
    }

    func apply(_ write: [UInt8]) {
        writes.append(write)
        onWrite?(write)
        guard !keepsValue, Array(write.dropFirst(5).prefix(2)) == [0x83, 0x0b], write.count >= 8 else { return }
        broadcast = write[7] == 0x01
    }

    var onWrites: [[UInt8]] { writes.filter { $0.last == 0x01 } }
    var offWrites: [[UInt8]] { writes.filter { $0.last == 0x00 } }
}

@MainActor
private final class FallbackKeys: HelioKeyStoring {
    var text: String?
    var isRejected = false
    init(_ text: String?) { self.text = text }
    func load() -> ZeppAuthKey? { text.flatMap(HelioKeyText.parse) }
    func save(pasted text: String) throws -> Bool { self.text = text; return true }
    func forget() { text = nil }
    func markRejected() { isRejected = true }
}

/// A sink that stores nothing: only so a sync can run (121f: a sync always wins).
@MainActor
private final class FallbackNullSink: HelioHistorySink {
    func fetchCursors(timeline: SyncDeviceID, now: Date) -> [ZeppFetchType: Date] { [:] }
    func notBefore(timeline: SyncDeviceID, now: Date) -> Date? { nil }
    func beginSync(timeline: SyncDeviceID, now: Date) {}
    func persist(_ round: ZeppFetchRound, timeline: SyncDeviceID, now: Date) -> Bool { true }
    func finishSync(timeline: SyncDeviceID, now: Date) -> HelioSyncResult { HelioSyncResult() }
}

/// Deliveries are QUEUED and handed over by `drain()` (or one at a time by `deliverOne()`), as
/// CoreBluetooth hands them over on a later run-loop turn.
@MainActor
private final class FallbackTransport: HelioTransport {
    let device: FakeZeppDevice
    weak var session: HelioSession?
    var available = Set(ZeppCharacteristic.allCases).subtracting([.firmwareRevision, .currentTime])
    var maxWriteLength = 244
    var characteristicCount = 1
    private(set) var inbox: [(ZeppCharacteristic, [UInt8]?, Bool)] = []

    init(device: FakeZeppDevice) { self.device = device }

    var heartRateCharacteristicCount: Int { characteristicCount }
    func has(_ characteristic: ZeppCharacteristic) -> Bool { available.contains(characteristic) }
    func canNotify(_ characteristic: ZeppCharacteristic) -> Bool {
        has(characteristic) && ![ZeppCharacteristic.hardwareRevision, .firmwareRevision, .currentTime].contains(characteristic)
    }
    func write(_ write: ZeppWrite) {
        for n in device.phoneWrote(write) { inbox.append((n.characteristic, n.bytes, false)) }
    }
    func setNotify(_ characteristic: ZeppCharacteristic, enabled: Bool) { inbox.append((characteristic, nil, enabled)) }
    func read(_ characteristic: ZeppCharacteristic) {
        if characteristic == .batteryLevel { inbox.append((characteristic, [64], false)) }
    }
    func push(_ characteristic: ZeppCharacteristic, _ bytes: [UInt8]) { inbox.append((characteristic, bytes, false)) }

    @discardableResult
    func deliverOne() -> Bool {
        guard !inbox.isEmpty else { return false }
        let (characteristic, bytes, enabled) = inbox.removeFirst()
        if let bytes {
            session?.received(characteristic, bytes)
        } else {
            session?.notificationStateChanged(characteristic, enabled: enabled, failed: false)
        }
        return true
    }

    func drain() {
        var guardCount = 0
        while deliverOne(), guardCount < 100_000 { guardCount += 1 }
    }

    /// A kill: whatever the strap sent back is never delivered.
    func dropInbox() { inbox.removeAll() }
}

/// One connection to the strap, with a hand-driven clock. `reconnect()` is a new connection (a
/// relaunch after a kill, or the link coming back): a new session over the same strap and defaults.
@MainActor
private final class FallbackRig {
    var clock = Date(timeIntervalSince1970: 1_760_000_000)
    var events: [HelioSessionEvent] = []
    let strap: BroadcastStrap
    let defaults: UserDefaults
    var firmware = "1.2.3.4"
    var withSink = false
    private(set) var session: HelioSession!
    private(set) var transport: FallbackTransport!
    private(set) var device: FakeZeppDevice!

    init(strap: BroadcastStrap = BroadcastStrap(), defaults: UserDefaults, withSink: Bool = false) {
        self.strap = strap
        self.defaults = defaults
        self.withSink = withSink
        connect()
    }

    var marker: StrapBroadcastRestoreMarker { StrapBroadcastRestoreMarker(defaults) }
    var memory: StrapBroadcastMemory { StrapBroadcastMemory(defaults) }

    func connect() {
        let device = FakeZeppDevice(authKey: ZeppHex.bytes(fallbackKeyHex)!, privateKey: Array(UInt8(0x81)...UInt8(0x98)),
                                    random: Array(UInt8(0xf0)...UInt8(0xff)), writeLength: 244)
        device.services = fallbackServices
        device.deviceInfoReply = deviceInfo(firmware: firmware)
        device.configCapabilitiesReply = [0x02, 0x03, 0x05, 0x00, 0x0b, 0x08, 0x09, 0x0a]
        device.configReadHandler = { [strap] in strap.answer($0) }
        device.onConfigWrite = { [strap] in strap.apply($0) }
        let transport = FallbackTransport(device: device)
        let keys = FallbackKeys(fallbackKeyHex)
        let session = HelioSession(transport: transport, identityID: fallbackStrapID,
                                   key: keys.load(), keyStore: keys,
                                   sink: withSink ? FallbackNullSink() : nil, findState: HelioFindState(),
                                   onSyncFinished: { _, _ in }, onEvent: { [weak self] in self?.events.append($0) },
                                   clock: { [unowned self] in self.clock }, autoTick: false, autoSyncOnConnect: false)
        session.broadcast.marker = StrapBroadcastRestoreMarker(defaults)
        session.broadcast.memory = StrapBroadcastMemory(defaults)
        transport.session = session
        self.session = session
        self.transport = transport
        self.device = device
        session.start()
        transport.drain()
    }

    /// The process dies: undelivered replies are lost; then a new connection.
    func killAndReconnect() {
        transport.dropInbox()
        session.linkLost()
        connect()
    }

    /// One tick `seconds` later, then every queued delivery.
    func advance(_ seconds: TimeInterval) {
        clock = clock.addingTimeInterval(seconds)
        session.tick(now: clock)
        transport.drain()
    }

    /// One tick per second for `seconds` seconds.
    func run(_ seconds: Int) {
        for _ in 0..<seconds { advance(1) }
    }

    /// A valid `0x2A37` frame (synthetic 72 bpm).
    func frame() {
        transport.push(.heartRateMeasurement, [0x00, 72])
        transport.drain()
    }

    var heartRateEndpointMessages: Int { device.receivedEndpoints.filter { $0 == 0x001D }.count }
    var restoreLines: [String] { events.compactMap { if case .heartRateBroadcastRestore(let s) = $0 { return s }; return nil } }
    var measureReports: [StrapLiveMeasureReport] {
        events.compactMap { if case .liveMeasureNoReading(let r) = $0 { return r }; return nil }
    }
    var fallbackLines: [StrapLiveMeasureReport] {
        events.compactMap { if case .heartRateBroadcastFallback(let r, _) = $0 { return r }; return nil }
    }
}

@MainActor
final class HeartRateBroadcastFallbackTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "HeartRateBroadcastFallbackTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func rig(_ strap: BroadcastStrap = BroadcastStrap(), withSink: Bool = false) -> FallbackRig {
        let rig = FallbackRig(strap: strap, defaults: defaults, withSink: withSink)
        XCTAssertTrue(rig.session.canStreamHeartRate, "the rig authenticates and can stream")
        XCTAssertTrue(rig.session.canReadStrapSettings, "the rig offers the strap's settings")
        return rig
    }

    // MARK: 121b — a strap that streams is byte-identical to master

    func testAMeasureThatReadsBeforeTheTriggerSendsNothingNew() {
        let rig = rig()
        let readsBefore = rig.strap.editorReads
        let messagesBefore = rig.heartRateEndpointMessages
        rig.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration)
        rig.run(3)
        rig.frame()
        rig.run(57)   // 60 s in all, past every fallback deadline
        rig.session.stopLiveHeartRate()
        rig.run(5)

        XCTAssertEqual(rig.strap.editorReads, readsBefore, "no read of HEALTH 83")
        XCTAssertTrue(rig.strap.writes.isEmpty, "no config write")
        // 04 01 once, a 04 02 on each of the 60 one-second ticks, then 04 00: no extra start.
        XCTAssertEqual(rig.heartRateEndpointMessages - messagesBefore, 1 + 60 + 1)
        XCTAssertNil(rig.marker.isOwed(strap: fallbackStrapID) ? true : nil, "nothing is owed")
        XCTAssertTrue(rig.restoreLines.isEmpty)
        XCTAssertTrue(rig.fallbackLines.isEmpty, "a working stream's log is unchanged too")
        XCTAssertFalse(rig.session.heartRateBroadcastFallbackOn)
    }

    func testAWorkoutThatReadsBeforeTheTriggerSendsNothingNew() {
        let rig = rig()
        let readsBefore = rig.strap.editorReads
        let messagesBefore = rig.heartRateEndpointMessages
        rig.session.startWorkoutHeartRate()
        for second in 1...40 {
            rig.advance(1)
            if second >= 2 { rig.frame() }   // streams from 2 s on, so the watchdog never resends
        }
        XCTAssertEqual(rig.strap.editorReads, readsBefore)
        XCTAssertTrue(rig.strap.writes.isEmpty)
        XCTAssertEqual(rig.heartRateEndpointMessages - messagesBefore, 1 + 40, "04 01 once, then 04 02 each second")
        rig.session.stopWorkoutHeartRate()
        XCTAssertTrue(rig.strap.writes.isEmpty)
    }

    // MARK: 121a — the trigger

    func testASilentMeasureTurnsBroadcastOnAtEightSecondsAndStartsOnceMore() {
        let rig = rig()
        rig.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration)
        rig.run(7)
        XCTAssertEqual(rig.strap.editorReads, 0, "nothing before 8 s")
        XCTAssertTrue(rig.strap.writes.isEmpty)

        let messagesBefore = rig.heartRateEndpointMessages
        rig.advance(1)   // 8 s: read, then (the editor's own sequence) fresh read, write, re-read
        XCTAssertEqual(rig.strap.writes, [[0x05, 0x08, 0x03, 0x00, 0x01, 0x83, 0x0b, 0x01]], "ONE entry, the version read")
        XCTAssertEqual(rig.strap.editorReads, 3, "group read, the change's fresh read, the re-read")
        XCTAssertEqual(rig.strap.broadcast, true)
        XCTAssertEqual(rig.heartRateEndpointMessages - messagesBefore, 2, "this tick's 04 02, and 04 01 once more")
        XCTAssertTrue(rig.session.heartRateBroadcastFallbackOn)
        XCTAssertTrue(StrapLiveHeartRate(session: rig.session).broadcastOn)
        XCTAssertTrue(rig.marker.isOwed(strap: fallbackStrapID))
        XCTAssertEqual(rig.restoreLines, ["owed"])
    }

    func testTheMarkerIsPersistedBeforeTheWriteLeaves() {
        let rig = rig()
        var markerAtWrite: [Bool] = []
        rig.strap.onWrite = { [defaults] _ in
            markerAtWrite.append(StrapBroadcastRestoreMarker(defaults!).isOwed(strap: fallbackStrapID))
        }
        rig.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration)
        rig.run(8)
        XCTAssertEqual(markerAtWrite, [true], "the owed restore is on disk when the ON write reaches the strap")
    }

    func testNotReportedReadOnlyAndAlreadyOnWriteNothing() {
        let cases: [(BroadcastStrap, String)] = [
            ({ let s = BroadcastStrap(); s.broadcast = nil; return s }(), "not reported"),
            ({ let s = BroadcastStrap(); s.version = 0x09; return s }(), "read-only"),
            ({ let s = BroadcastStrap(); s.broadcast = true; return s }(), "already on"),
        ]
        for (strap, word) in cases {
            let rig = rig(strap)
            rig.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration)
            rig.run(40)
            XCTAssertTrue(strap.writes.isEmpty, word)
            XCTAssertFalse(rig.marker.isOwed(strap: fallbackStrapID), word)
            XCTAssertEqual(rig.measureReports.first?.fallback, word, "the report says which")
            XCTAssertEqual(rig.measureReports.first?.elapsed ?? 0, 30, accuracy: 1, "\(word): today's 30 s cutoff")
            defaults.removePersistentDomain(forName: suiteName)
        }
    }

    func testAtMostOneFallbackPerStream() {
        let strap = BroadcastStrap()
        strap.keepsValue = true   // acknowledges, but the re-read shows off: refused
        let rig = rig(strap)
        rig.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration)
        rig.run(29)
        XCTAssertEqual(strap.writes.count, 1, "one attempt, never retried in the stream")
        XCTAssertFalse(rig.marker.isOwed(strap: fallbackStrapID), "the re-read shows off: nothing is owed")
        let readsAfterAttempt = strap.editorReads
        rig.run(5)
        XCTAssertEqual(strap.editorReads, readsAfterAttempt)
        XCTAssertEqual(rig.measureReports.first?.fallback, "refused")
    }

    func testAFailedNotifyEnableNeverTriggersTheFallback() {
        let rig = rig()
        rig.session.startWorkoutHeartRate()
        rig.transport.drain()
        rig.session.notificationStateChanged(.heartRateMeasurement, enabled: false, failed: true, errorCode: 15)
        rig.run(20)
        XCTAssertEqual(rig.strap.editorReads, 0)
        XCTAssertTrue(rig.strap.writes.isEmpty)
    }

    // MARK: 121e — timing

    func testTheMeasureCutoffRestartsOnceWhenTheReReadConfirmsAndStaysUnderSixtySeconds() {
        let rig = rig()
        let start = rig.clock
        rig.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration)
        rig.run(8)   // confirmed on at 8 s
        rig.run(29)
        XCTAssertTrue(rig.session.liveHeartRateRunning, "the cutoff counts from the confirm, not the start")
        rig.run(2)
        XCTAssertFalse(rig.session.liveHeartRateRunning)
        XCTAssertLessThan(rig.clock.timeIntervalSince(start), 60)
        XCTAssertEqual(rig.measureReports.first?.fallback, "on, silent")
        XCTAssertTrue(rig.session.measureEndedWithoutReading)
    }

    func testALateConfirmStillEndsTheMeasureUnderSixtySeconds() {
        let rig = rig()
        rig.device.configWriteAckStatus = nil   // no 06: the editor waits its 5 s, then re-reads
        let start = rig.clock
        rig.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration)
        var endedAt: Date?
        for _ in 0..<70 where endedAt == nil {
            rig.advance(1)
            if !rig.session.liveHeartRateRunning { endedAt = rig.clock }
        }
        let elapsed = try? XCTUnwrap(endedAt).timeIntervalSince(start)
        XCTAssertEqual(rig.strap.onWrites.count, 1, "turned on, unacknowledged")
        XCTAssertEqual(rig.strap.broadcast, false, "and put back when the Measure ended")
        XCTAssertGreaterThan(elapsed ?? 0, 40, "restarted once, at the late confirm")
        XCTAssertLessThan(elapsed ?? 99, 60)
    }

    // MARK: 121d — remember what works

    func testFramesSoonAfterTheFallbackRememberTheStrapAndTheNextStreamStartsWithIt() {
        let rig = rig()
        rig.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration)
        rig.run(9)
        rig.frame()
        XCTAssertTrue(rig.memory.needsBroadcast(strap: fallbackStrapID, firmware: "1.2.3.4"))
        rig.session.stopLiveHeartRate()
        rig.transport.drain()
        XCTAssertEqual(rig.strap.broadcast, false, "put back at the stream's end")
        XCTAssertEqual(rig.fallbackLines.first?.fallback, "on, frames")

        let writesBefore = rig.strap.writes.count
        rig.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration)
        rig.transport.drain()
        XCTAssertEqual(rig.strap.writes.count, writesBefore + 1, "turned on at the start, not after 8 s")
        XCTAssertEqual(rig.strap.broadcast, true)
        rig.run(2)
        rig.frame()
        rig.session.stopLiveHeartRate()
        rig.transport.drain()
        XCTAssertEqual(rig.fallbackLines.last?.fallback, "remembered")
        XCTAssertEqual(rig.strap.broadcast, false)
    }

    func testFramesLaterThanTenSecondsAreNotRemembered() {
        let rig = rig()
        rig.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration)
        rig.run(8)
        rig.run(11)
        rig.frame()
        XCTAssertFalse(rig.memory.needsBroadcast(strap: fallbackStrapID, firmware: "1.2.3.4"))
    }

    func testAChangedFirmwareForgetsTheMemory() {
        let rig = rig()
        rig.memory.remember(strap: fallbackStrapID, firmware: "1.2.3.4")
        rig.firmware = "1.2.3.5"
        rig.killAndReconnect()
        rig.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration)
        rig.transport.drain()
        XCTAssertTrue(rig.strap.writes.isEmpty, "a new firmware waits the 8 s again")
        XCTAssertFalse(rig.memory.needsBroadcast(strap: fallbackStrapID, firmware: "1.2.3.4"), "and the entry is gone")
    }

    func testARememberedStrapThatStaysSilentFallsToNoReadingAndForgets() {
        let rig = rig()
        rig.memory.remember(strap: fallbackStrapID, firmware: "1.2.3.4")
        rig.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration)
        rig.run(45)
        XCTAssertTrue(rig.session.measureEndedWithoutReading)
        XCTAssertEqual(rig.measureReports.first?.fallback, "remembered")
        XCTAssertFalse(rig.memory.needsBroadcast(strap: fallbackStrapID, firmware: "1.2.3.4"))
        XCTAssertEqual(rig.strap.broadcast, false, "and put back")
    }

    // MARK: 121c — put it back

    func testTheRestoreRunsWhenTheStreamEnds() {
        let rig = rig()
        rig.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration)
        rig.run(10)
        XCTAssertEqual(rig.strap.broadcast, true)
        rig.session.stopLiveHeartRate()
        rig.transport.drain()
        XCTAssertEqual(rig.strap.broadcast, false)
        XCTAssertEqual(rig.strap.offWrites, [[0x05, 0x08, 0x03, 0x00, 0x01, 0x83, 0x0b, 0x00]])
        XCTAssertFalse(rig.marker.isOwed(strap: fallbackStrapID))
        XCTAssertEqual(rig.restoreLines, ["owed", "done, turned off"])
        XCTAssertFalse(rig.session.heartRateBroadcastFallbackOn)
    }

    func testTheRestoreWaitsForTheForegroundWhenTheStreamEndsInTheBackground() {
        let rig = rig()
        rig.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration)
        rig.run(10)
        rig.session.appDidEnterBackground()   // the Measure stops; no write may leave now
        rig.transport.drain()
        rig.run(30)
        XCTAssertEqual(rig.strap.broadcast, true)
        XCTAssertTrue(rig.strap.offWrites.isEmpty)
        XCTAssertTrue(rig.marker.isOwed(strap: fallbackStrapID))

        rig.session.appDidBecomeActive()
        rig.advance(1)
        XCTAssertEqual(rig.strap.broadcast, false, "restored at the next moment settings may be written")
        XCTAssertFalse(rig.marker.isOwed(strap: fallbackStrapID))
    }

    func testTheRestoreWaitsForASyncToFinish() {
        let rig = rig(withSink: true)
        rig.marker.set(strap: fallbackStrapID, at: rig.clock)   // owed since an earlier connection
        rig.strap.broadcast = true
        rig.session.syncHistory(manual: true)
        XCTAssertTrue(rig.session.syncing)
        rig.clock = rig.clock.addingTimeInterval(1)
        rig.session.tick(now: rig.clock)
        XCTAssertEqual(rig.strap.editorReads, 0, "nothing while a sync holds the link")
        rig.transport.drain()   // the sync runs to its end
        XCTAssertFalse(rig.session.syncing)
        rig.advance(1)
        XCTAssertEqual(rig.strap.broadcast, false, "restored once the sync finished")
        XCTAssertFalse(rig.marker.isOwed(strap: fallbackStrapID))
    }

    func testTheRestoreNeverTurnsOffASettingThePersonHadOn() {
        let strap = BroadcastStrap()
        strap.broadcast = true
        let rig = rig(strap)
        rig.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration)
        rig.run(40)
        rig.session.stopLiveHeartRate()
        rig.run(5)
        rig.killAndReconnect()
        rig.run(5)
        XCTAssertTrue(strap.writes.isEmpty)
        XCTAssertEqual(strap.broadcast, true)
        XCTAssertFalse(rig.marker.isOwed(strap: fallbackStrapID))
    }

    // MARK: 121k — a person's change: what the strap then shows clears the marker, not the tap

    /// Review P1: the person's OFF is refused because the app went to the background before its
    /// fresh read answered. The marker stays, and the restore does what they asked once it may.
    func testAPersonsOffLostToBackgroundingIsCarriedOutByTheRestore() {
        let rig = rig()
        rig.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration)
        rig.run(10)
        XCTAssertEqual(rig.strap.broadcast, true)
        XCTAssertNil(rig.session.changeStrapSetting(.heartRateBroadcast, from: .bool(true), to: .bool(false)))
        rig.session.appDidEnterBackground()   // before the fresh read's reply
        rig.transport.drain()
        XCTAssertEqual(rig.strap.broadcast, true, "their OFF never reached the strap")
        XCTAssertTrue(rig.marker.isOwed(strap: fallbackStrapID), "so the restore is still owed")
        rig.session.appDidBecomeActive()
        rig.advance(1)
        XCTAssertEqual(rig.strap.broadcast, false)
        XCTAssertFalse(rig.marker.isOwed(strap: fallbackStrapID))
    }

    /// Review P2: killed right after the person's OFF tap, before any reply.
    func testAPersonsOffLostToAKillIsCarriedOutByTheNextConnection() {
        let rig = rig()
        rig.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration)
        rig.run(10)
        _ = rig.session.changeStrapSetting(.heartRateBroadcast, from: .bool(true), to: .bool(false))
        XCTAssertTrue(rig.marker.isOwed(strap: fallbackStrapID), "the tap alone clears nothing")
        rig.killAndReconnect()
        rig.run(3)
        XCTAssertEqual(rig.strap.broadcast, false)
        XCTAssertFalse(rig.marker.isOwed(strap: fallbackStrapID))
    }

    /// The strap doesn't take the person's OFF (`06 01`, the re-read still shows on): still owed.
    func testAPersonsRefusedOffIsCarriedOutWhenTheStreamEnds() {
        let rig = rig()
        rig.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration)
        rig.run(10)
        rig.strap.keepsValue = true
        rig.session.changeStrapSetting(.heartRateBroadcast, from: .bool(true), to: .bool(false))
        rig.transport.drain()
        XCTAssertEqual(rig.strap.broadcast, true)
        XCTAssertTrue(rig.marker.isOwed(strap: fallbackStrapID))
        rig.strap.keepsValue = false
        rig.session.stopLiveHeartRate()
        rig.transport.drain()
        XCTAssertEqual(rig.strap.broadcast, false, "the restore does what they asked for")
        XCTAssertFalse(rig.marker.isOwed(strap: fallbackStrapID))
    }

    /// The person's OFF reaches the strap but its re-read never answers: unverified, still owed. The
    /// next connection's read shows off and clears it without writing again.
    func testAPersonsUnverifiedOffIsSettledByTheNextRead() {
        let rig = rig()
        rig.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration)
        rig.run(10)
        rig.strap.onWrite = { [weak rig] _ in rig?.device.configReadHandler = { _ in [] } }
        rig.session.changeStrapSetting(.heartRateBroadcast, from: .bool(true), to: .bool(false))
        rig.transport.drain()
        rig.run(6)   // the re-read times out
        XCTAssertEqual(rig.strap.broadcast, false, "the strap did take it")
        XCTAssertTrue(rig.marker.isOwed(strap: fallbackStrapID), "but nothing showed it: still owed")
        rig.session.stopLiveHeartRate()
        rig.killAndReconnect()
        rig.run(3)
        XCTAssertFalse(rig.marker.isOwed(strap: fallbackStrapID))
        XCTAssertEqual(rig.strap.offWrites.count, 1, "only the person's own OFF was ever written")
    }

    /// The person's fresh read finds it already off (changed elsewhere): their pre-read clears it.
    func testAPersonsOffFoundAlreadyOffInItsFreshReadClearsTheMarker() {
        let rig = rig()
        rig.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration)
        rig.run(10)
        rig.strap.broadcast = false   // turned off by something else; the screen still shows on
        let writes = rig.strap.writes.count
        rig.session.changeStrapSetting(.heartRateBroadcast, from: .bool(true), to: .bool(false))
        rig.transport.drain()
        XCTAssertEqual(rig.strap.writes.count, writes, "nothing to write")
        XCTAssertFalse(rig.marker.isOwed(strap: fallbackStrapID))
        XCTAssertEqual(rig.restoreLines.last, "done, read off")
    }

    /// The person's OFF is acknowledged, but its re-read no longer reports `83`: that is not off, so the
    /// OFF is still owed, and the restore carries it out once the strap reports the setting again.
    func testAPersonsOffWhoseReReadDoesNotReportTheSettingIsStillOwed() {
        let rig = rig()
        rig.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration)
        rig.run(10)
        XCTAssertTrue(rig.marker.isOwed(strap: fallbackStrapID))
        rig.strap.onWrite = { [weak rig] _ in
            rig?.strap.keepsValue = true
            rig?.strap.broadcast = nil
        }
        XCTAssertNil(rig.session.changeStrapSetting(.heartRateBroadcast, from: .bool(true), to: .bool(false)))
        rig.transport.drain()
        XCTAssertEqual(rig.strap.offWrites.count, 1, "their OFF went out")
        XCTAssertTrue(rig.marker.isOwed(strap: fallbackStrapID), "nothing showed it off: still owed")

        rig.strap.onWrite = nil
        rig.strap.keepsValue = false
        rig.strap.broadcast = true   // the strap never took it
        rig.session.stopLiveHeartRate()
        rig.killAndReconnect()
        rig.run(10)
        XCTAssertEqual(rig.strap.broadcast, false)
        XCTAssertFalse(rig.marker.isOwed(strap: fallbackStrapID))
    }

    /// The person turns their OWN broadcast off before a silent stream's trigger: the fallback never
    /// turns it on for that stream.
    func testAPersonsOffBeforeTheTriggerIsNeverUndoneByTheFallback() {
        let strap = BroadcastStrap()
        strap.broadcast = true   // theirs
        let rig = rig(strap)
        rig.session.readStrapSettings(groups: [ZeppConfig.healthGroup])
        rig.transport.drain()
        rig.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration)
        rig.run(3)
        XCTAssertNil(rig.session.changeStrapSetting(.heartRateBroadcast, from: .bool(true), to: .bool(false)))
        rig.transport.drain()
        XCTAssertEqual(strap.broadcast, false)
        rig.run(25)
        XCTAssertTrue(strap.onWrites.isEmpty, "the app turned on what the person just turned off")
        rig.session.stopLiveHeartRate()
        rig.run(3)
        XCTAssertEqual(strap.broadcast, false)
        XCTAssertFalse(rig.marker.isOwed(strap: fallbackStrapID))
    }

    /// OFF then ON on the settings screen: their OFF's re-read clears the marker, their ON is theirs.
    func testAPersonsOffThenOnIsNeverUndone() {
        let rig = rig()
        rig.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration)
        rig.run(10)
        rig.session.changeStrapSetting(.heartRateBroadcast, from: .bool(true), to: .bool(false))
        rig.transport.drain()
        XCTAssertFalse(rig.marker.isOwed(strap: fallbackStrapID), "the re-read showed off")
        rig.session.changeStrapSetting(.heartRateBroadcast, from: .bool(false), to: .bool(true))
        rig.transport.drain()
        rig.session.stopLiveHeartRate()
        rig.run(5)
        XCTAssertEqual(rig.strap.broadcast, true, "never turned off: the person chose on")
        XCTAssertFalse(rig.marker.isOwed(strap: fallbackStrapID))
        XCTAssertEqual(rig.strap.offWrites.count, 1, "only their own OFF")
    }

    /// A person's ON clears the marker at the tap: even killed before any reply, it is never undone.
    func testAPersonsOnClearsTheMarkerAtTheTap() {
        let rig = rig()
        rig.session.readStrapSettings(groups: [ZeppConfig.healthGroup])
        rig.transport.drain()
        rig.marker.set(strap: fallbackStrapID, at: rig.clock)   // owed (e.g. an earlier connection's write)
        rig.session.changeStrapSetting(.heartRateBroadcast, from: .bool(false), to: .bool(true))
        XCTAssertFalse(rig.marker.isOwed(strap: fallbackStrapID), "theirs from the tap on")
        rig.killAndReconnect()
        rig.run(5)
        XCTAssertTrue(rig.strap.offWrites.isEmpty)
        XCTAssertEqual(rig.restoreLines.first, "cleared, turned on in the app")
    }

    /// A person's ON before the trigger: the fallback never acts on that stream, and nothing is undone.
    func testAPersonsOnDuringAStreamEndsTheFallbackForIt() {
        let rig = rig()
        rig.session.readStrapSettings(groups: [ZeppConfig.healthGroup])
        rig.transport.drain()
        rig.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration)
        rig.run(3)
        rig.session.changeStrapSetting(.heartRateBroadcast, from: .bool(false), to: .bool(true))
        rig.transport.drain()
        rig.run(20)
        XCTAssertEqual(rig.strap.onWrites.count, 1, "only the person's own ON")
        XCTAssertFalse(rig.marker.isOwed(strap: fallbackStrapID))
        rig.session.stopLiveHeartRate()
        rig.run(3)
        XCTAssertEqual(rig.strap.broadcast, true)
        XCTAssertTrue(rig.strap.offWrites.isEmpty)
    }

    /// OFF tapped while the stream still runs: it goes off, and the fallback never turns it on again
    /// for that stream (nor does the restore write anything when it ends).
    func testAPersonsOffWhileTheStreamRunsIsFinalForThatStream() {
        let rig = rig()
        rig.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration)
        rig.run(10)
        rig.session.changeStrapSetting(.heartRateBroadcast, from: .bool(true), to: .bool(false))
        rig.transport.drain()
        XCTAssertFalse(rig.session.heartRateBroadcastFallbackOn)
        XCTAssertFalse(StrapLiveHeartRate(session: rig.session).broadcastOn)
        rig.run(15)
        XCTAssertEqual(rig.strap.onWrites.count, 1, "never turned on again for this stream")
        rig.session.stopLiveHeartRate()
        rig.run(3)
        XCTAssertEqual(rig.strap.broadcast, false)
        XCTAssertEqual(rig.strap.offWrites.count, 1, "only their own OFF")
        XCTAssertFalse(rig.marker.isOwed(strap: fallbackStrapID))
    }

    func testAReadOnlyRestoreIsTriedOncePerConnection() {
        let rig = rig()
        rig.marker.set(strap: fallbackStrapID, at: rig.clock)
        rig.strap.broadcast = true
        rig.strap.version = 0x09   // read-only: can't be written on this connection
        rig.killAndReconnect()
        rig.run(30)
        XCTAssertEqual(rig.strap.editorReads, 1, "one try, no loop")
        XCTAssertTrue(rig.strap.writes.isEmpty)
        XCTAssertTrue(rig.marker.isOwed(strap: fallbackStrapID), "still owed for the next connection")
        rig.strap.version = 0x03
        rig.killAndReconnect()
        rig.advance(1)
        XCTAssertEqual(rig.strap.broadcast, false)
        XCTAssertFalse(rig.marker.isOwed(strap: fallbackStrapID))
    }

    func testAnUnconfirmedOnWriteStillOwesTheRestore() {
        let rig = rig()
        rig.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration)
        rig.run(7)
        // The strap takes the write, then stops answering reads: the re-read never confirms.
        rig.strap.onWrite = { [weak rig] _ in rig?.device.configReadHandler = { _ in [] } }
        rig.run(1)
        rig.run(6)
        XCTAssertEqual(rig.strap.broadcast, true)
        XCTAssertTrue(rig.marker.isOwed(strap: fallbackStrapID), "never confirmed: the marker stays")
        XCTAssertFalse(rig.session.heartRateBroadcastFallbackOn, "not confirmed, so not claimed on screen")
        rig.session.stopLiveHeartRate()
        rig.killAndReconnect()   // reads are answered again on the new connection
        rig.advance(1)
        XCTAssertEqual(rig.strap.broadcast, false, "the restore still runs")
    }

    /// A kill at every delivery of the ON sequence and of the restore: the next connection always
    /// ends with the setting off and nothing owed, and never wrote it off unless the app had turned it on.
    func testAKillAtEveryStepIsRepairedByTheNextConnection() {
        for phase in ["on", "restore"] {
            var step = 0
            while true {
                defaults.removePersistentDomain(forName: suiteName)
                let strap = BroadcastStrap()
                let rig = rig(strap)
                rig.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration)
                rig.run(7)
                rig.clock = rig.clock.addingTimeInterval(1)
                rig.session.tick(now: rig.clock)   // 8 s: the read leaves; nothing delivered yet
                if phase == "restore" {
                    rig.transport.drain()
                    XCTAssertEqual(strap.broadcast, true)
                    rig.session.stopLiveHeartRate()   // the restore's first message leaves
                }
                var delivered = 0
                while delivered < step, rig.transport.deliverOne() { delivered += 1 }
                let finished = rig.transport.inbox.isEmpty
                rig.killAndReconnect()
                rig.run(3)
                XCTAssertEqual(strap.broadcast, false, "\(phase) killed after \(step) deliveries")
                XCTAssertFalse(rig.marker.isOwed(strap: fallbackStrapID), "\(phase) killed after \(step) deliveries")
                if finished || step > 60 { break }
                step += 1
            }
        }
    }

    // MARK: 121f — gates

    func testAWorkoutStartedInTheBackgroundWaitsForTheGateThenTriesOnce() {
        let rig = rig()
        rig.session.startWorkoutHeartRate()
        rig.session.appDidEnterBackground()   // a workout's stream keeps running
        rig.run(20)
        XCTAssertEqual(rig.strap.editorReads, 0, "no read or write from the background")
        XCTAssertTrue(rig.strap.writes.isEmpty)
        XCTAssertTrue(rig.session.liveHeartRateRunning)

        rig.session.appDidBecomeActive()
        rig.advance(1)
        XCTAssertEqual(rig.strap.onWrites.count, 1, "once the gate opens during the stream")
        rig.run(20)
        XCTAssertEqual(rig.strap.onWrites.count, 1)
        XCTAssertTrue(rig.session.heartRateBroadcastFallbackOn)
    }

    func testAPersonsChangeInFlightGoesFirst() {
        let rig = rig()
        rig.session.readStrapSettings(groups: [ZeppConfig.healthGroup])
        rig.transport.drain()
        rig.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration)
        rig.run(7)
        // The person flips the switch on; its fresh read is in flight when the trigger comes.
        rig.session.changeStrapSetting(.heartRateBroadcast, from: .bool(false), to: .bool(true))
        rig.clock = rig.clock.addingTimeInterval(1)
        rig.session.tick(now: rig.clock)
        XCTAssertEqual(rig.session.personSettingsChangeInFlight?.setting, .heartRateBroadcast, "theirs is running")
        rig.transport.drain()
        XCTAssertEqual(rig.session.settingsNotice?.text, String(localized: "Saved on the strap."), "theirs completed as theirs")
        rig.run(3)
        XCTAssertEqual(rig.strap.onWrites.count, 1, "the app never wrote over the person's change")
        XCTAssertFalse(rig.marker.isOwed(strap: fallbackStrapID), "their choice: nothing is owed")
        XCTAssertEqual(rig.measureReports.count, 0)
    }

    func testASyncStartingMidExchangeWinsAndNothingIsWritten() {
        let rig = rig(withSink: true)
        rig.session.readStrapSettings(groups: [ZeppConfig.healthGroup])
        rig.transport.drain()
        rig.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration)
        rig.run(7)
        rig.clock = rig.clock.addingTimeInterval(1)
        rig.session.tick(now: rig.clock)   // the change's fresh read leaves
        rig.session.syncHistory(manual: true)
        XCTAssertTrue(rig.session.syncing)
        rig.transport.drain()
        XCTAssertTrue(rig.strap.writes.isEmpty, "a sync always wins")
        XCTAssertFalse(rig.marker.isOwed(strap: fallbackStrapID))
    }

    // MARK: 121f — the settings screen never shows our write as the person's

    func testTheAppsOwnWriteShowsNoneOfThePersonsNotices() {
        let rig = rig()
        rig.session.readStrapSettings(groups: [ZeppConfig.healthGroup])
        rig.transport.drain()
        rig.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration)
        rig.run(7)
        rig.clock = rig.clock.addingTimeInterval(1)
        rig.session.tick(now: rig.clock)
        XCTAssertNotNil(rig.session.settingsEditor?.changeInFlight, "the app's change is in the editor")
        XCTAssertNil(rig.session.personSettingsChangeInFlight, "but never shown as \"Saving to the strap…\"")
        rig.transport.drain()
        XCTAssertEqual(rig.strap.broadcast, true)
        XCTAssertNil(rig.session.settingsNotice, "no \"Saved on the strap.\" for a write the person didn't make")
        rig.session.stopLiveHeartRate()
        rig.transport.drain()
        XCTAssertEqual(rig.strap.broadcast, false)
        XCTAssertNil(rig.session.settingsNotice)
    }

    func testAPersonsReadDuringTheAppsExchangeIsDeferredNotRefused() {
        let rig = rig()
        rig.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration)
        rig.run(7)
        rig.clock = rig.clock.addingTimeInterval(1)
        rig.session.tick(now: rig.clock)   // the app's group read is in flight
        rig.session.readStrapSettings(groups: [ZeppConfig.workoutGroup])   // the person opens a screen
        XCTAssertNil(rig.session.settingsNotice, "no busy error")
        rig.transport.drain()
        rig.run(2)
        XCTAssertTrue(rig.session.settingsEditor?.hasRead(group: ZeppConfig.workoutGroup) == true, "their read ran")
        XCTAssertEqual(rig.strap.broadcast, true, "and ours completed")
    }

    // MARK: 121g / 121h — copy and diagnostics

    func testAWorkoutsFallbackShowsTheQuietLineAndTheNoHeartRateNoticeComesDown() {
        let rig = rig()
        rig.session.startWorkoutHeartRate()
        rig.run(31)
        XCTAssertTrue(rig.session.workoutHeartRateNoReading)
        XCTAssertTrue(rig.session.heartRateBroadcastFallbackOn)
        rig.frame()
        XCTAssertFalse(rig.session.workoutHeartRateNoReading, "down on the first valid frame, as today")
        rig.session.stopWorkoutHeartRate()
        rig.transport.drain()
        XCTAssertEqual(rig.strap.broadcast, false)
    }

    func testTheNoReadingReportCarriesTheNewCounts() {
        let rig = rig()
        rig.transport.characteristicCount = 2
        rig.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration)
        rig.transport.push(.heartRateMeasurement, [0x00])   // too short to read
        rig.transport.drain()
        rig.run(40)
        let report = try? XCTUnwrap(rig.measureReports.first)
        XCTAssertEqual(report?.unparseableFrames, 1)
        XCTAssertEqual(report?.heartRateCharacteristics, 2)
        XCTAssertEqual(report.map(HelioBreadcrumbs.liveMeasureNoReadingText)?.hasSuffix(
            "unparseable=1, 0x2A37 chars=2, fallback=on, silent"), true)
    }

    func testTheNoReadingCopyAfterAFailedFallbackDoesNotSuggestBroadcast() {
        let rig = rig()
        rig.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration)
        rig.run(45)
        let live = StrapLiveHeartRate(session: rig.session)
        XCTAssertTrue(live.noReading)
        XCTAssertFalse(live.noReadingText.localizedCaseInsensitiveContains("broadcast"))
        XCTAssertFalse(StrapLiveHeartRate.noReadingShortCopy.localizedCaseInsensitiveContains("broadcast"))
    }

    /// Decision 121k: the general footer on the screens that hold Heart Rate Broadcast names the one
    /// exception; the screens without it keep the plain sentence, which stays true there.
    func testTheGeneralFooterNamesTheOneException() {
        XCTAssertNotEqual(HelioSettingsCopy.measurementSavedOnStrap, HelioSettingsCopy.savedOnStrap)
        XCTAssertTrue(HelioSettingsCopy.measurementSavedOnStrap.contains(HelioSettingsCopy.label(.heartRateBroadcast)))
        XCTAssertEqual(String(localized: "Saved on the strap itself. OpenCircuit changes a setting only when you do, with one exception: it may turn Heart Rate Broadcast on while measuring your heart rate, and turns it off again afterwards."),
                       HelioSettingsCopy.measurementSavedOnStrap)
    }

    func testTheSettingsFooterSaysTheAppMayTurnItOn() {
        XCTAssertFalse(HelioSettingsCopy.broadcastFallbackNote.isEmpty)
        XCTAssertNotEqual(HelioSettingsCopy.broadcastFallbackNote, HelioSettingsCopy.broadcastFooter)
        XCTAssertFalse(StrapLiveHeartRate.broadcastOnCopy.isEmpty)
    }
}
