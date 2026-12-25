import SwiftData
import XCTest
import OpenCircuitKit
import ZeppKit
@testable import OpenCircuit

// Decisions 125i-125l (#226): a stopped walk never outlives the run that started it, a run arriving
// during the walk runs as if no run were active, the walk keeps the alert passes' reserve, and the
// announcement re-ask follows the alert passes. Through the real `HelioBackgroundSyncService`,
// `HelioSession`, `HelioStoreSink` and inbox, against the simulated strap (`FakeZeppDevice`), whose
// replies can be held back (`muted`). Every key, time, reading and record is synthetic.

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
private let keyHex = "00112233445566778899aabbccddeeff"
private let strapID = "5B1E4C2A-0000-4000-8000-000000125B02"
private let walkTimeline = SyncDeviceID.timeline(for: .zeppOS(model: "Helio Strap"), identityID: strapID)

// MARK: - Synthetic records (the spec's §22.2 / §22.3 layouts)

private enum WalkRecord {
    static func varint(_ value: UInt64) -> [UInt8] {
        var v = value
        var out: [UInt8] = []
        repeat {
            var byte = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 { byte |= 0x80 }
            out.append(byte)
        } while v != 0
        return out
    }
    static func field(_ n: UInt64, _ v: UInt64) -> [UInt8] { varint(n << 3) + varint(v) }
    static func message(_ n: UInt64, _ body: [UInt8]) -> [UInt8] { varint(n << 3 | 2) + varint(UInt64(body.count)) + body }

    static func summary(start: UInt64, duration: UInt64) -> [UInt8] {
        [0x00, 0x80] + message(1, Array("2.1".utf8))
            + message(2, field(1, start) + field(3, 39) + field(13, 257))
            + message(3, field(1, 0xdf)) + message(7, field(1, duration) + field(2, duration))
            + message(16, field(1, 140)) + message(19, field(1, 121) + field(2, 149) + field(3, 95))
    }

    /// A 1 Hz track over the record, a block every 30 s.
    static func detail(start: UInt64, duration: UInt64) -> [UInt8] {
        var out: [UInt8] = []
        var t = start
        while t < start + duration {
            let ms = t * 1000
            out += [0x01, 0x0c, 0x70, 0x73, 0x6d, 0x68] + (0..<6).map { UInt8((ms >> (8 * UInt64($0))) & 0xFF) } + [0, 0]
            for k in 0..<UInt64(30) where t + k < start + duration {
                let offset = UInt16(k * 1000)
                out += [0x08, 0x03, UInt8(offset & 0xFF), UInt8(offset >> 8), UInt8(105 + (t + k) % 25)]
            }
            t += 30
        }
        return out
    }

    static func strap(start: Date, minutes: Double) -> FakeZeppDevice.WorkoutRecord {
        let s = UInt64(start.timeIntervalSince1970)
        let d = UInt64(minutes * 60)
        return FakeZeppDevice.WorkoutRecord(start: UInt32(s), summary: summary(start: s, duration: d), detail: detail(start: s, duration: d))
    }
}

// MARK: - Fakes

@MainActor
private final class WalkTransport: HelioTransport {
    let device: FakeZeppDevice
    weak var session: HelioSession?
    var available = Set(ZeppCharacteristic.allCases).subtracting([.firmwareRevision, .currentTime])
    var maxWriteLength = 244
    var onWrite: (ZeppWrite) -> Void = { _ in }
    private(set) var writes: [ZeppWrite] = []
    private var inbox: [(ZeppCharacteristic, [UInt8]?, Bool)] = []

    init(device: FakeZeppDevice) { self.device = device }

    var queued: Int { inbox.count }

    func has(_ characteristic: ZeppCharacteristic) -> Bool { available.contains(characteristic) }
    func canNotify(_ characteristic: ZeppCharacteristic) -> Bool {
        has(characteristic) && ![ZeppCharacteristic.hardwareRevision, .firmwareRevision, .currentTime].contains(characteristic)
    }
    /// The strap's replies are held back (not lost): `releaseHeld` delivers them late.
    var muted = false
    private var held: [(ZeppCharacteristic, [UInt8])] = []
    var heldCount: Int { held.count }
    func write(_ write: ZeppWrite) {
        writes.append(write)
        onWrite(write)
        let replies = device.phoneWrote(write)
        if muted {
            held += replies.map { ($0.characteristic, $0.bytes) }
            return
        }
        for n in replies { inbox.append((n.characteristic, n.bytes, false)) }
    }
    /// Hand the held replies to the session now (a late answer), dropping none.
    func releaseHeld(to target: HelioSession?) {
        let late = held
        held = []
        for (characteristic, bytes) in late { target?.received(characteristic, bytes) }
    }
    func setNotify(_ characteristic: ZeppCharacteristic, enabled: Bool) { inbox.append((characteristic, nil, enabled)) }
    func read(_ characteristic: ZeppCharacteristic) {
        if characteristic == .batteryLevel { inbox.append((characteristic, [64], false)) }
    }
    /// Deliver at most `count` queued events (CoreBluetooth hands them over one run-loop turn at a time).
    func drain(_ count: Int = 1_000_000) {
        var n = 0
        while !inbox.isEmpty, n < count {
            n += 1
            let (characteristic, bytes, enabled) = inbox.removeFirst()
            if let bytes { session?.received(characteristic, bytes) }
            else { session?.notificationStateChanged(characteristic, enabled: enabled, failed: false) }
        }
    }
}

@MainActor
private final class WalkKeys: HelioKeyStoring {
    var isRejected = false
    func load() -> ZeppAuthKey? { HelioKeyText.parse(keyHex) }
    func save(pasted text: String) throws -> Bool { true }
    func forget() {}
    func markRejected() { isRejected = true }
}

@MainActor
private final class WalkLink: HelioBackgroundLink {
    let device: FakeZeppDevice
    let keys = WalkKeys()
    let store: LocalStore
    let inbox: StrapDetectedWorkouts
    let defaults: UserDefaults
    let clock: () -> Date
    let findState = HelioFindState()
    var onWrite: (ZeppWrite) -> Void = { _ in }
    var saved = true

    var endedBusyAt: Date?
    func clearBusyLatch() { endedBusyAt = nil }
    var strapTimeline: SyncDeviceID? { saved ? walkTimeline : nil }
    var activeBackgroundRuns = 0
    var backgroundRunAdoptsNewSessions = false
    var pendingNightsFinalization: Date?
    var activeRun: HelioActiveRun?
    var handOver: HelioHandOver?
    private(set) var session: HelioSession?
    private(set) var transport: WalkTransport?
    /// Every sync end the sessions reported (owned or not): a walk must add none.
    private(set) var syncEnds: [HelioSyncResult] = []
    /// What each disconnect saw: asked to cancel now, the session's "syncing", and the writes queued before it.
    private(set) var cancels: [(cancelNow: Bool, sessionSyncing: Bool, writesBefore: Int)] = []
    private(set) var cancelledTransport: WalkTransport?
    /// Every session this link made, oldest first.
    private(set) var sessions: [HelioSession] = []
    /// Link resets a session asked for (`onLinkResetNeeded`) that this link carried out.
    private(set) var resetRequests = 0

    init(device: FakeZeppDevice, store: LocalStore, inbox: StrapDetectedWorkouts, defaults: UserDefaults, clock: @escaping () -> Date) {
        self.device = device
        self.store = store
        self.inbox = inbox
        self.defaults = defaults
        self.clock = clock
    }

    private func makeSession(owned: Bool, autoSync: Bool) -> HelioSession {
        let transport = WalkTransport(device: device)
        transport.onWrite = { [weak self] in self?.onWrite($0) }
        let session = HelioSession(transport: transport, identityID: strapID, key: keys.load(), keyStore: keys,
                                   sink: HelioStoreSink(store: store, workouts: inbox), findState: findState,
                                   onSyncFinished: { [weak self] result, _ in
                                       guard let self else { return }
                                       self.syncEnds.append(result)
                                       // As `HelioConnection.makeSession`'s hook: every completed sync stamps it.
                                       if !result.interrupted { HelioWakeState(self.defaults).lastCompletedSync = self.clock() }
                                   },
                                   clock: clock, autoTick: false, autoSyncOnConnect: autoSync)
        session.orphanStop = StrapWorkoutOrphanStop(defaults)
        session.stepStreamFlag = StrapStepStreamFlag(defaults)
        session.workoutModeMarker = StrapWorkoutModeMarkerStore(defaults)
        session.walkOwed = StrapWorkoutWalkOwed(defaults)
        session.backgroundRunOwnsSyncs = owned
        // As `HelioConnection.makeSession`: one turn later, drop the link and arm the standing connect.
        session.onLinkResetNeeded = { [weak self, weak session] in
            Task { @MainActor in
                guard let self, let session, self.session === session, session.linkResetDue() else { return }
                self.resetRequests += 1
                self.disconnectForBackground(cancelNow: false)
                self.rearmAfterTeardown()
            }
        }
        transport.session = session
        self.transport = transport
        self.session = session
        sessions.append(session)
        session.start()
        return session
    }

    func connectForBackground() -> Bool {
        _ = makeSession(owned: backgroundRunAdoptsNewSessions, autoSync: true)
        return true
    }

    /// A connection made with the app in front, not yet synced.
    func connectInFront() -> HelioSession {
        let session = makeSession(owned: false, autoSync: false)
        transport?.drain()
        return session
    }

    func disconnectForBackground(cancelNow: Bool) {
        cancels.append((cancelNow, session?.syncing == true, transport?.writes.count ?? 0))
        cancelledTransport = transport
        session?.stopFind()
        session?.abortSync()
        session?.linkLost()
        session = nil
        transport = nil
    }

    /// The standing connect (decision 33): when the strap is in range it connects again at once. In the
    /// background that reconnect doesn't sync by itself (`HelioWakePolicy`'s cooldown sees the run); in
    /// front, or adopted by a run, it syncs on connect.
    var rearmReconnects = true
    var appInFront = false
    private(set) var rearms = 0
    func rearmAfterTeardown() {
        rearms += 1
        guard rearmReconnects, session == nil else { return }
        _ = makeSession(owned: backgroundRunAdoptsNewSessions, autoSync: appInFront || backgroundRunAdoptsNewSessions)
    }
    func noteBackgroundRunStarted(at date: Date) {}
}


// MARK: - Tests

@MainActor
final class StrapWalkEndsWithItsRunTests: XCTestCase {
    private var now = t0
    private var containers: [ModelContainer] = []
    private let ownership = OwnershipOverride()
    private var suite = ""
    private var defaults: UserDefaults!
    /// Control writes ("w:01 05", ...) and the flush ("flush"), in order.
    private var events: [String] = []
    /// Runs inside the Health flush (the flush has started; it returns right after).
    private var atFlush: (() -> Void)?
    /// After the flush: how many queued events one `pause` delivers (nil: everything, and the clock
    /// moves 1 s), and what runs at each such pause before it.
    private var stepAfterFlush: Int?
    private var duringWalk: (() -> Void)?
    private var flushed = false
    private var workoutHolds = false
    /// The Focus end each flush was handed, in order.
    private var flushFocus: [Date?] = []
    /// How far one `pause` moves the clock outside the stepped walk (the app's pause is 250 ms).
    private var pauseStep: TimeInterval = 1
    /// The time the walk was stopped, as the session recorded it.
    private var stoppedAt: Date?
    /// While set, the stepped walk's pauses deliver nothing (the strap's answers wait in the queue).
    private var deliveriesHeld = false
    /// How many queued events one teardown grace delivers (nil: everything), and how many graces ran.
    private var graceDrain: Int?
    private var graces = 0

    override func setUp() {
        super.setUp()
        suite = "strap-walk-ends-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        ownership.install(.strapOwnsAllTime)
    }

    override func tearDown() {
        ownership.restore()
        defaults.removePersistentDomain(forName: suite)
        containers.removeAll()
        super.tearDown()
    }

    private func makeStore() throws -> LocalStore {
        let container = try ModelContainer(
            for: StoredSample.self, StoredCursor.self, StoredSleepSummary.self, StoredDaily.self, StoredNap.self,
            StoredPeriodEntry.self, StoredDaytimeTemp.self, StoredStepSample.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        containers.append(container)
        return LocalStore(container.mainContext)
    }

    private func makeInbox() -> StrapDetectedWorkouts {
        StrapDetectedWorkouts(defaults: defaults, historyWindows: { _ in StrapWorkoutHistoryRead() },
                              notify: { _ in true }, zones: { HeartRateZones(percentOfMax: 185) },
                              isStrapChosen: { true }, clock: { [unowned self] in self.now })
    }

    private func makeStrap(_ records: [FakeZeppDevice.WorkoutRecord]) -> FakeZeppDevice {
        let device = FakeZeppDevice(authKey: ZeppHex.bytes(keyHex)!, privateKey: Array(UInt8(0x81)...UInt8(0x98)),
                                    random: Array(UInt8(0xf0)...UInt8(0xff)), writeLength: 244)
        device.services = [(0x0000, 0), (0x000A, 1), (0x001D, 0), (0x0029, 0), (0x0043, 0), (0x0047, 0), (0x0082, 0)]
        device.deviceInfoReply = [0x02, 0x01, 0x0c, 0, 0, 0, 0, 0, 0, 0] + Array("9.9.9.9".utf8) + [0] + Array("1.2.3.4".utf8) + [0]
        device.startReplyTrailingZero = true
        device.workoutRecords = records
        return device
    }

    private func makeLink(_ records: [FakeZeppDevice.WorkoutRecord]) throws -> WalkLink {
        let link = WalkLink(device: makeStrap(records), store: try makeStore(), inbox: makeInbox(), defaults: defaults,
                            clock: { [unowned self] in self.now })
        link.onWrite = { [unowned self] write in
            guard write.characteristic == .activityControl else { return }
            self.events.append("w:" + write.bytes.prefix(2).map { String(format: "%02x", $0) }.joined(separator: " "))
        }
        return link
    }

    private func service(_ link: WalkLink) -> HelioBackgroundSyncService {
        var service = HelioBackgroundSyncService(
            link: link, keyStore: link.keys, observability: ObservabilityStore(defaults),
            flush: { [unowned self] _, _, _, focus in
                self.events.append("flush")
                self.flushFocus.append(focus)
                self.atFlush?()
                self.flushed = true
                return HealthKitWriter.FlushResult()
            },
            now: { [unowned self] in self.now },
            pause: { [unowned self] in
                if self.flushed, let step = self.stepAfterFlush {
                    self.duringWalk?()
                    if !self.deliveriesHeld { link.transport?.drain(step) }
                } else {
                    link.transport?.drain()
                    self.now = self.now.addingTimeInterval(self.pauseStep)
                }
                if let at = link.session?.backgroundWalkStoppedAt { self.stoppedAt = at }
                link.session?.tick(now: self.now)
                await Task.yield()
            },
            grace: { [unowned self] in
                self.graces += 1
                link.transport?.drain(self.graceDrain ?? 1_000_000)
            },
            appIsActive: { false })
        service.workoutHoldsStrap = { [unowned self] in self.workoutHolds }
        service.walksStrapWorkouts = true
        return service
    }

    private func isWalkStart(_ e: String) -> Bool { e == "w:01 05" || e == "w:01 06" }
    private func owed() -> Bool { StrapWorkoutWalkOwed(defaults).isOwed(walkTimeline) }
    private func served(_ record: FakeZeppDevice.WorkoutRecord, detail: Bool = false) -> FakeZeppDevice.WorkoutRound {
        .init(type: detail ? 0x06 : 0x05, start: record.start)
    }
    /// History types' starts (`01 xx` that aren't the walk's) from `index` on.
    private func historyStarts(from index: Int) -> [String] {
        events[index...].filter { $0.hasPrefix("w:01 ") && !isWalkStart($0) }
    }
    private func record(hoursAgo: Double) -> FakeZeppDevice.WorkoutRecord {
        WalkRecord.strap(start: now.addingTimeInterval(-hoursAgo * 3600), minutes: 30)
    }

    /// An app-refresh run whose walk's first start command (`01 05`) the strap never answers: the
    /// strap goes quiet the moment the flush starts.
    private func runWithUnansweredWalkStart(_ link: WalkLink) async -> HelioBackgroundRun {
        atFlush = { link.transport?.muted = true }
        let run = await service(link).run(kind: .appRefresh, timeout: RingBackgroundSyncService.defaultTimeout)
        atFlush = nil
        return run
    }

    // MARK: Review 1's probes (BLOCKER 1 and 2), kept

    /// BLOCKER 1: the deadline stopped the walk on an unanswered start; the next run, ten minutes later,
    /// must sync as it does on master.
    func testAStaleWalkDoesNotCostTheNextRunsSync() async throws {
        let link = try makeLink([record(hoursAgo: 3)])
        let run1 = await runWithUnansweredWalkStart(link)
        XCTAssertEqual(run1.ending, .synced)
        XCTAssertFalse(link.session?.backgroundWalkRunning ?? false, "125i: no walk outlives its run")
        // Suspended for 10 minutes (no ticks); the strap answers again.
        now = now.addingTimeInterval(600)
        link.transport?.muted = false
        flushed = false
        let mark = events.count
        let run2 = await service(link).run(kind: .appRefresh, timeout: RingBackgroundSyncService.defaultTimeout)
        XCTAssertEqual(run2.ending, .synced)
        XCTAssertEqual(run2.result?.interrupted, false, "the next run's sync is not lost to the stale walk")
        XCTAssertFalse(historyStarts(from: mark).isEmpty, "the next run fetches history: \(Array(events[mark...]))")
        XCTAssertEqual(Set(link.device.fetchAcks), [0x09])
    }

    /// BLOCKER 1, the activation side: the app opened ten minutes after that run syncs as on master.
    func testAStaleWalkDoesNotCostTheActivationSync() async throws {
        let link = try makeLink([record(hoursAgo: 3)])
        _ = await runWithUnansweredWalkStart(link)
        now = now.addingTimeInterval(600)
        link.transport?.muted = false
        link.transport?.drain()
        let session = try XCTUnwrap(link.session)
        let mark = events.count
        var gate = HelioActivationSync()
        HelioConnection.becameActive(session, gate: &gate, lastCompletedSync: HelioWakeState(defaults).lastCompletedSync, now: now)
        for _ in 0..<40 {
            link.transport?.drain()
            now = now.addingTimeInterval(0.25)
            session.tick(now: now)
            await Task.yield()
        }
        for _ in 0..<10 { await Task.yield() }
        XCTAssertFalse(session.syncing)
        XCTAssertEqual(session.lastSyncResult?.interrupted, false, "the activation sync is not lost to the stale walk")
        XCTAssertEqual(session.lastSyncResult?.endedInBackgroundRun, false)
        XCTAssertFalse(historyStarts(from: mark).isEmpty, "\(Array(events[mark...]))")
        XCTAssertEqual(Set(link.device.fetchAcks), [0x09])
    }

    /// BLOCKER 2: a Sleep Focus run arriving while a processing run walks keeps its "the night is over".
    func testAFocusRunArrivingMidWalkFlushesItsOwnFinalization() async throws {
        let first = record(hoursAgo: 5)
        let second = record(hoursAgo: 3)
        let link = try makeLink([first, second])
        let svc = service(link)
        stepAfterFlush = 1
        let focusEnd = now.addingTimeInterval(-60)
        var other: Task<HelioBackgroundRun, Never>?
        duringWalk = { [unowned self] in
            if other == nil, link.device.workoutRoundsServed.contains(self.served(second)) {
                other = Task { await svc.run(kind: .sleepFocus, timeout: RingBackgroundSyncService.defaultTimeout, nightsFinalized: focusEnd) }
            }
        }
        _ = await svc.run(kind: .processing, timeout: RingBackgroundSyncService.processingTimeout)
        let focusRun = try await XCTUnwrap(other).value
        XCTAssertEqual(focusRun.ending, .synced, "its own sync, not a coalesce into the walking run")
        XCTAssertTrue(flushFocus.contains(focusEnd), "the Focus end reaches a flush, as on master: \(flushFocus)")
        XCTAssertNil(link.pendingNightsFinalization)
    }

    /// Control (master's run: no walk): the processing run returns after its flush; the Focus run that
    /// comes next syncs and flushes with its Focus end.
    func testControlWithoutTheWalkTheFocusRunFlushesItsFinalization() async throws {
        let link = try makeLink([record(hoursAgo: 5)])
        var svc = service(link)
        svc.walksStrapWorkouts = false
        let focusEnd = now.addingTimeInterval(-60)
        _ = await svc.run(kind: .processing, timeout: RingBackgroundSyncService.processingTimeout)
        flushed = false
        let focusRun = await svc.run(kind: .sleepFocus, timeout: RingBackgroundSyncService.defaultTimeout, nightsFinalized: focusEnd)
        XCTAssertEqual(focusRun.ending, .synced)
        XCTAssertTrue(flushFocus.contains(focusEnd))
    }

    // MARK: 125i: a stop on an unanswered start or ack, a suspension, then what comes next

    enum Unanswered { case start, ack }

    /// An app-refresh run whose walk waits on the strap at its deadline: for the start reply to its
    /// first `01 05`, or for the `10 03` to the summary round's `03 09`. The strap's replies are held from
    /// that moment. Checks the run left no walk, kept to its timeout, and dropped the link.
    private func strandWalk(_ which: Unanswered) async throws -> (WalkLink, HelioSession) {
        let link = try makeLink([record(hoursAgo: 3)])
        switch which {
        case .start:
            atFlush = { link.transport?.muted = true }
        case .ack:
            var opened = false
            var done = false
            link.onWrite = { [unowned self] write in
                guard write.characteristic == .activityControl else { return }
                let text = "w:" + write.bytes.prefix(2).map { String(format: "%02x", $0) }.joined(separator: " ")
                self.events.append(text)
                guard !done, self.flushed else { return }
                if text == "w:01 05" { opened = true }
                if opened, text == "w:03 09" { link.transport?.muted = true; done = true }
            }
        }
        let runStart = now
        let run = await service(link).run(kind: .appRefresh, timeout: RingBackgroundSyncService.defaultTimeout)
        atFlush = nil
        let old = try XCTUnwrap(link.sessions.first)
        XCTAssertEqual(run.ending, .synced)
        XCTAssertEqual(run.result?.interrupted, false)
        XCTAssertEqual(run.walk, .cut, "abandoned without its reply")
        XCTAssertFalse(old.backgroundWalkRunning, "125i: when the run returns, the session has no walk")
        XCTAssertTrue(old.needsLinkReset)
        XCTAssertEqual(link.cancels.count, 1, "the link was dropped by the run itself")
        XCTAssertEqual(link.rearms, 1, "and the standing connect armed")
        XCTAssertLessThanOrEqual(now, runStart.addingTimeInterval(RingBackgroundSyncService.defaultTimeout),
                                 "the wait for the reply stays inside the run")
        XCTAssertEqual(old.syncsFinished, 1, "the walk is no sync, even abandoned")
        XCTAssertTrue(owed(), "still owed")
        XCTAssertFalse(events.contains("w:03 01"))
        if which == .ack { XCTAssertEqual(link.inbox.items.count, 0, "the record's detail round never ran") }
        // Suspended for 10 minutes: the clock moves, nothing ticks. Then the strap answers again.
        now = now.addingTimeInterval(600)
        let current = try XCTUnwrap(link.session)
        XCTAssertFalse(current === old, "the reconnect made a new session")
        link.transport?.muted = false
        link.transport?.drain()
        flushed = false
        return (link, current)
    }

    private func nextRunSyncs(_ which: Unanswered) async throws {
        let (link, _) = try await strandWalk(which)
        let mark = events.count
        let run2 = await service(link).run(kind: .appRefresh, timeout: RingBackgroundSyncService.defaultTimeout)
        XCTAssertEqual(run2.ending, .synced)
        XCTAssertEqual(run2.result?.interrupted, false)
        XCTAssertFalse(historyStarts(from: mark).isEmpty)
        XCTAssertEqual(run2.walk, .finished(.noMoreRecords), "and walks the record the first run couldn't")
        XCTAssertEqual(link.inbox.items.count, 1)
        XCTAssertFalse(owed())
        XCTAssertEqual(Set(link.device.fetchAcks), [0x09])
    }

    private func activationSyncs(_ which: Unanswered) async throws {
        let (link, session) = try await strandWalk(which)
        let mark = events.count
        var gate = HelioActivationSync()
        HelioConnection.becameActive(session, gate: &gate, lastCompletedSync: HelioWakeState(defaults).lastCompletedSync, now: now)
        XCTAssertTrue(session.syncing)
        for _ in 0..<40 {
            link.transport?.drain()
            now = now.addingTimeInterval(0.25)
            session.tick(now: now)
            await Task.yield()
        }
        XCTAssertFalse(session.syncing)
        XCTAssertEqual(session.syncsFinished, 1)
        XCTAssertEqual(session.lastSyncResult?.interrupted, false)
        XCTAssertFalse(historyStarts(from: mark).isEmpty)
        XCTAssertEqual(link.inbox.items.count, 1, "the activation sync walked the record")
        XCTAssertEqual(Set(link.device.fetchAcks), [0x09])
    }

    private func workoutStarts(_ which: Unanswered) async throws {
        let (link, session) = try await strandWalk(which)
        let mark = link.transport?.writes.count ?? 0
        session.startWorkoutHeartRate()
        link.transport?.drain()
        XCTAssertTrue(session.liveHeartRateRunning)
        XCTAssertEqual(session.liveHeartRateOwner, .workout)
        XCTAssertFalse(link.transport?.writes[mark...].contains { $0.characteristic == .activityControl } ?? true,
                       "nothing on the activity channel")
    }

    func testAStopOnAnUnansweredStartThenASuspensionThenTheNextRunSyncs() async throws { try await nextRunSyncs(.start) }
    func testAStopOnAnUnansweredStartThenASuspensionThenTheActivationSyncs() async throws { try await activationSyncs(.start) }
    func testAStopOnAnUnansweredStartThenASuspensionThenAWorkoutStarts() async throws { try await workoutStarts(.start) }
    func testAStopOnAnUnansweredAckThenASuspensionThenTheNextRunSyncs() async throws { try await nextRunSyncs(.ack) }
    func testAStopOnAnUnansweredAckThenASuspensionThenTheActivationSyncs() async throws { try await activationSyncs(.ack) }
    func testAStopOnAnUnansweredAckThenASuspensionThenAWorkoutStarts() async throws { try await workoutStarts(.ack) }

    /// A stop whose reply comes within the wait ends the walk cleanly: no link reset.
    func testAReplyWithinTheWaitEndsTheWalkWithoutAReset() async throws {
        let first = record(hoursAgo: 5)
        let second = record(hoursAgo: 3)
        let link = try makeLink([first, second])
        stepAfterFlush = 1
        let deadline = now.addingTimeInterval(RingBackgroundSyncService.processingTimeout - HelioWakePolicy.afterRunReserve)
        var stopped = false
        duringWalk = { [unowned self] in
            if !stopped, link.device.workoutRoundsServed.contains(self.served(second)) {
                stopped = true
                self.now = deadline.addingTimeInterval(-HelioSession.walkStopReplyWait)
            }
        }
        let run = await service(link).run(kind: .processing, timeout: RingBackgroundSyncService.processingTimeout)
        XCTAssertEqual(run.walk, .stopped)
        XCTAssertEqual(link.cancels.count, 0)
        XCTAssertFalse(link.session?.needsLinkReset ?? true)
        XCTAssertFalse(link.session?.backgroundWalkRunning ?? true)
    }

    // MARK: 125i: the late reply never answers the next round

    /// The run abandoned the walk and reset the link; the next sync's first write goes out on the new
    /// link, and only then does the old round's reply arrive. It reaches the old session, which sends
    /// nothing, and the new sync goes on with its own answers, acked `03 09` only.
    func testALateReplyAfterTheNextSyncsFirstWriteIsNeverItsAnswer() async throws {
        let (link, session) = try await strandWalk(.start)
        let old = try XCTUnwrap(link.sessions.first)
        let oldTransport = try XCTUnwrap(link.cancelledTransport)
        XCTAssertGreaterThan(oldTransport.heldCount, 0, "the strap's answer to the walk's 01 05, held back")
        let oldWrites = oldTransport.writes.count
        let mark = events.count
        session.syncHistory(manual: true)
        link.transport?.drain(3)   // the notify enables, then the sync's first write
        XCTAssertFalse(historyStarts(from: mark).isEmpty, "the next sync's first write is out")
        oldTransport.releaseHeld(to: old)
        XCTAssertEqual(oldTransport.writes.count, oldWrites, "the old session sends nothing for the late reply")
        for _ in 0..<40 {
            link.transport?.drain()
            now = now.addingTimeInterval(0.25)
            session.tick(now: now)
        }
        XCTAssertEqual(session.lastSyncResult?.interrupted, false)
        XCTAssertEqual(session.syncsFinished, 1)
        XCTAssertFalse(events.contains("w:03 01"))
        XCTAssertEqual(Set(link.device.fetchAcks), [0x09])
    }

    /// In front: the activation sync arrives while the walk waits for a start reply that doesn't come. The
    /// wait ends, the walk is abandoned, the asked-for sync is neither ended nor recorded on this link,
    /// and it asks the strap nothing more; the late reply there sends nothing either. The link is reset,
    /// and the sync runs on the reconnect.
    func testAnActivationSyncBehindAnUnansweredWalkRunsOnTheReconnectAndIsNeverRecordedLost() async throws {
        let link = try makeLink([record(hoursAgo: 3)])
        var svc = service(link)
        svc.walksStrapWorkouts = false
        _ = await svc.run(kind: .appRefresh, timeout: RingBackgroundSyncService.defaultTimeout)
        let old = try XCTUnwrap(link.session)
        link.appInFront = true
        XCTAssertTrue(old.startBackgroundWorkoutWalk())
        link.transport?.muted = true
        link.transport?.drain()   // notify enables confirmed: the walk's 01 05 goes out, its reply held
        XCTAssertTrue(old.backgroundWalkRunning)
        now = now.addingTimeInterval(600)   // the activation comes ten minutes later
        var gate = HelioActivationSync()
        HelioConnection.becameActive(old, gate: &gate, lastCompletedSync: HelioWakeState(defaults).lastCompletedSync, now: now)
        XCTAssertTrue(old.syncing, "queued behind the walk")
        XCTAssertNotNil(old.backgroundWalkStoppedAt)
        let writesAtAsk = link.transport?.writes.count ?? 0
        now = now.addingTimeInterval(HelioSession.walkStopReplyWait)
        old.tick(now: now)
        XCTAssertFalse(old.backgroundWalkRunning)
        XCTAssertTrue(old.needsLinkReset)
        XCTAssertFalse(old.syncing, "the asked-for sync never started on this link")
        XCTAssertEqual(old.syncsFinished, 1, "and is not recorded as a sync, lost or otherwise")
        XCTAssertEqual(old.lastSyncResult?.interrupted, false)
        let oldTransport = try XCTUnwrap(link.transport)
        oldTransport.releaseHeld(to: old)   // the late reply, before the reset lands
        old.syncHistory(manual: true)        // and a tap on "Sync": not on this link
        XCTAssertEqual(oldTransport.writes.count, writesAtAsk, "nothing more asked of the strap on this link")
        for _ in 0..<10 { await Task.yield() }   // the reset, one turn later
        XCTAssertEqual(link.resetRequests, 1)
        let fresh = try XCTUnwrap(link.session)
        XCTAssertFalse(fresh === old)
        for _ in 0..<40 {
            link.transport?.drain()
            now = now.addingTimeInterval(0.25)
            fresh.tick(now: now)
        }
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(fresh.syncsFinished, 1, "the reconnect (in front) synced on connect")
        XCTAssertEqual(fresh.lastSyncResult?.interrupted, false)
        XCTAssertFalse(link.syncEnds.contains { $0.interrupted }, "no sync anywhere ended interrupted")
        XCTAssertEqual(link.inbox.items.count, 1)
        XCTAssertEqual(Set(link.device.fetchAcks), [0x09])
    }

    /// A walk that went quiet across a suspension (no ticks), then a sync asked for: the sync has its
    /// own fresh progress clock, so the stop gets its reply wait instead of a stall measured from the
    /// walk's last frame. The strap answers; the walk ends and the sync runs on this same link.
    func testASyncAskedBehindAQuietWalkHasItsOwnClockAndRunsOnThisLink() async throws {
        let link = try makeLink([record(hoursAgo: 3)])
        var svc = service(link)
        svc.walksStrapWorkouts = false
        _ = await svc.run(kind: .appRefresh, timeout: RingBackgroundSyncService.defaultTimeout)
        let session = try XCTUnwrap(link.session)
        XCTAssertTrue(session.startBackgroundWorkoutWalk())
        link.transport?.muted = true
        link.transport?.drain()
        now = now.addingTimeInterval(600)
        session.syncHistory(manual: false)
        XCTAssertTrue(session.syncing)
        session.tick(now: now)
        XCTAssertTrue(session.backgroundWalkRunning, "judged by the reply wait, not the stall timeout")
        XCTAssertFalse(session.needsLinkReset)
        link.transport?.muted = false
        link.transport?.releaseHeld(to: session)
        for _ in 0..<40 {
            link.transport?.drain()
            now = now.addingTimeInterval(0.25)
            session.tick(now: now)
        }
        XCTAssertEqual(link.sessions.count, 1, "no reset")
        XCTAssertEqual(session.syncsFinished, 2)
        XCTAssertEqual(session.lastSyncResult?.interrupted, false)
        XCTAssertEqual(link.inbox.items.count, 1)
    }

    // MARK: 125j: runs arriving during the walk run as on master

    /// Two records; the walk is let through one event per turn. `arrive` starts at the second record's
    /// summary round. Returns the walking processing run and the arriving one.
    private func arriveMidWalk(_ arrive: @escaping (HelioBackgroundSyncService) async -> HelioBackgroundRun)
        async throws -> (walking: HelioBackgroundRun, arriving: HelioBackgroundRun, link: WalkLink) {
        let first = record(hoursAgo: 5)
        let second = record(hoursAgo: 3)
        let link = try makeLink([first, second])
        let svc = service(link)
        stepAfterFlush = 1
        var other: Task<HelioBackgroundRun, Never>?
        duringWalk = { [unowned self] in
            if other == nil, link.device.workoutRoundsServed.contains(self.served(second)) {
                XCTAssertEqual(link.activeBackgroundRuns, 0, "the walking run holds nothing")
                XCTAssertNil(link.activeRun)
                other = Task { await arrive(svc) }
            }
        }
        let walking = await svc.run(kind: .processing, timeout: RingBackgroundSyncService.processingTimeout)
        let arriving = try await XCTUnwrap(other).value
        return (walking, arriving, link)
    }

    func testAnOrdinaryWakeRunArrivingMidWalkRunsItsOwnSync() async throws {
        let (walking, arriving, link) = try await arriveMidWalk { svc in
            await svc.run(kind: .appRefresh, timeout: RingBackgroundSyncService.defaultTimeout)
        }
        XCTAssertEqual(walking.walk, .stopped)
        XCTAssertEqual(arriving.ending, .synced)
        XCTAssertEqual(arriving.result?.interrupted, false)
        XCTAssertEqual(arriving.result?.endedInBackgroundRun, true)
        XCTAssertEqual(flushFocus.count, 2)
        XCTAssertEqual(ObservabilityStore(defaults).records().count, 2, "each its own row")
        XCTAssertEqual(link.inbox.items.count, 2)
    }

    func testACatchUpArrivingMidWalkRunsItsOwnSync() async throws {
        let (walking, arriving, link) = try await arriveMidWalk { svc in
            await svc.run(kind: .cbWake, timeout: 20, wake: .strapEvent)
        }
        XCTAssertEqual(walking.walk, .stopped)
        XCTAssertEqual(arriving.ending, .synced)
        XCTAssertEqual(arriving.result?.interrupted, false)
        XCTAssertEqual(flushFocus.count, 2)
        XCTAssertEqual(link.inbox.items.count, 2)
    }

    /// The walking run's return comes after the arriving Focus run began, and after a third run (another
    /// Focus wake) coalesced into it and left its Focus end on the link. That end survives the walking
    /// run's cleanup and reaches the Focus run's flush.
    func testTheWalkingRunsCleanupNeverClearsWhatTheNewRunSet() async throws {
        let first = record(hoursAgo: 5)
        let second = record(hoursAgo: 3)
        let link = try makeLink([first, second])
        let svc = service(link)
        stepAfterFlush = 1
        let focusEnd = now.addingTimeInterval(-120)
        let laterFocusEnd = now.addingTimeInterval(-60)
        var focusRun: Task<HelioBackgroundRun, Never>?
        var thirdRun: Task<HelioBackgroundRun, Never>?
        var thirdDone = false
        var turns = 0
        duringWalk = { [unowned self] in
            turns += 1
            if turns > 500, self.deliveriesHeld {
                self.deliveriesHeld = false   // never hang: a Focus run that never took the link fails below
                return
            }
            if focusRun == nil, link.device.workoutRoundsServed.contains(self.served(second)) {
                // Nothing reaches the session until the third run is in: the walk's stop waits on the strap.
                self.deliveriesHeld = true
                focusRun = Task { await svc.run(kind: .sleepFocus, timeout: RingBackgroundSyncService.defaultTimeout, nightsFinalized: focusEnd) }
            } else if thirdRun == nil, link.activeRun?.wake == .sleepFocus {
                thirdRun = Task {
                    let r = await svc.run(kind: .sleepFocus, timeout: RingBackgroundSyncService.defaultTimeout, nightsFinalized: laterFocusEnd)
                    thirdDone = true
                    return r
                }
            } else if thirdDone, self.deliveriesHeld {
                XCTAssertEqual(link.pendingNightsFinalization, laterFocusEnd)
                XCTAssertTrue(link.session?.backgroundWalkRunning ?? false, "the walk still waits on the strap")
                self.deliveriesHeld = false
            }
        }
        let walking = await svc.run(kind: .processing, timeout: RingBackgroundSyncService.processingTimeout)
        XCTAssertEqual(walking.walk, .stopped)
        XCTAssertTrue(thirdDone, "the third run coalesced before the walking run returned")
        XCTAssertEqual(link.activeRun?.wake, .sleepFocus, "the Focus run still holds the link")
        XCTAssertEqual(link.activeBackgroundRuns, 1)
        XCTAssertEqual(link.pendingNightsFinalization, laterFocusEnd, "the walking run's return left it")
        let focus = try await XCTUnwrap(focusRun).value
        let third = try await XCTUnwrap(thirdRun).value
        XCTAssertEqual(third.ending, .coalesced(into: .sleepFocus))
        XCTAssertEqual(focus.ending, .synced)
        XCTAssertEqual(flushFocus.last ?? nil, laterFocusEnd, "the later Focus end reached the Focus run's flush")
        XCTAssertNil(link.pendingNightsFinalization)
        XCTAssertEqual(link.activeBackgroundRuns, 0)
    }

    // MARK: 125k: the walk keeps the alert passes' reserve; an expiry starts no alert pass

    /// The strap goes quiet at the flush, so the walk waits until it must stop; the clock moves 250 ms
    /// per turn, as the app's pause does. Returns when the run stopped the walk and when it returned.
    /// `flushAt`: the flush's moment (a long sync), so a long walk's quiet strap meets the deadline
    /// before the 90 s stall timeout would end it.
    private func stopMoment(kind: TaskRecord.Kind, timeout: TimeInterval, wake: HelioWake? = nil,
                            flushAt: TimeInterval? = nil) async throws -> (stop: TimeInterval, end: TimeInterval) {
        let link = try makeLink([record(hoursAgo: 3)])
        pauseStep = 0.25
        let start = now
        atFlush = { [unowned self] in
            if let flushAt { self.now = start.addingTimeInterval(flushAt) }
            link.transport?.muted = true
        }
        let run = await service(link).run(kind: kind, timeout: timeout, wake: wake)
        XCTAssertEqual(run.ending, .synced)
        XCTAssertEqual(run.walk, .cut)
        XCTAssertFalse(link.sessions[0].backgroundWalkRunning)
        let stop = try XCTUnwrap(stoppedAt)
        return (stop.timeIntervalSince(start), now.timeIntervalSince(start))
    }

    func testAnAppRefreshWalkKeepsTheAlertReserve() async throws {
        let (stop, end) = try await stopMoment(kind: .appRefresh, timeout: RingBackgroundSyncService.defaultTimeout)
        XCTAssertEqual(stop, 28 - 4 - HelioSession.walkStopReplyWait, accuracy: 0.001)
        XCTAssertLessThanOrEqual(end, 24.001, "everything done 4 s before the task's 28")
    }

    func testAProcessingWalkKeepsTheAlertReserve() async throws {
        let (stop, end) = try await stopMoment(kind: .processing, timeout: RingBackgroundSyncService.processingTimeout, flushAt: 100)
        XCTAssertEqual(stop, 150 - 4 - HelioSession.walkStopReplyWait, accuracy: 0.001)
        XCTAssertLessThanOrEqual(end, 146.001)
    }

    func testACatchUpWalkUsesItsWholeTimeout() async throws {
        let (stop, end) = try await stopMoment(kind: .cbWake, timeout: 20, wake: .reconnect)
        XCTAssertEqual(stop, 20 - HelioSession.walkStopReplyWait, accuracy: 0.001,
                       "the catch-up's timeout already excludes the reserve")
        XCTAssertLessThanOrEqual(end, 20.001)
    }

    /// iOS ends the task while the walk waits for a start reply that doesn't come: the wait is the
    /// teardown graces, then the walk is abandoned and the link cancelled in that call. The synced result
    /// stands; no alert pass is allowed.
    func testAnExpiryMidWalkStartsNoAlertPassAndLeavesNoWalk() async throws {
        let link = try makeLink([record(hoursAgo: 3)])
        stepAfterFlush = 1
        var cancelled = false
        atFlush = { link.transport?.muted = true }
        duringWalk = {
            if !cancelled, link.session?.backgroundWalkRunning == true, (link.transport?.heldCount ?? 0) > 0 {
                cancelled = true
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        let svc = service(link)
        let run = await Task { await svc.run(kind: .processing, timeout: RingBackgroundSyncService.processingTimeout) }.value
        XCTAssertTrue(cancelled)
        XCTAssertEqual(run.ending, .synced)
        XCTAssertTrue(run.success, "the synced result and its flush stand")
        XCTAssertTrue(run.taskEndedInWalk)
        XCTAssertFalse(run.allowsAlertPasses)
        XCTAssertFalse(link.sessions[0].backgroundWalkRunning)
        XCTAssertEqual(link.cancels.last?.cancelNow, true, "cancelled in this call: the app is about to be suspended")
        XCTAssertEqual(ObservabilityStore(defaults).records().count, 1)
        XCTAssertTrue(owed())
        var order: [String] = []
        await StrapRunFollowUp.perform(run, taskEnded: { false }, alertPasses: { _ in order.append("alerts") },
                                       reask: { order.append("reask") })
        XCTAssertEqual(order, [], "no alert pass and no re-ask after an expiry in the walk")
    }

    /// A workout's stream starts while the walk waits for a start reply that never comes: the walk is
    /// abandoned after the wait, but the link the workout streams on is not dropped. Once the stream
    /// ends, the next tick resets it.
    func testAnAbandonedWalkNeverDropsTheLinkUnderAWorkoutsStream() async throws {
        let link = try makeLink([record(hoursAgo: 3)])
        var svc = service(link)
        svc.walksStrapWorkouts = false
        _ = await svc.run(kind: .appRefresh, timeout: RingBackgroundSyncService.defaultTimeout)
        let session = try XCTUnwrap(link.session)
        XCTAssertTrue(session.startBackgroundWorkoutWalk())
        link.transport?.muted = true
        link.transport?.drain()
        session.startWorkoutHeartRate()
        XCTAssertNotNil(session.backgroundWalkStoppedAt, "the workout stopped the walk")
        now = now.addingTimeInterval(HelioSession.walkStopReplyWait)
        session.tick(now: now)
        XCTAssertFalse(session.backgroundWalkRunning)
        XCTAssertTrue(session.needsLinkReset)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(link.resetRequests, 0)
        XCTAssertTrue(link.session === session, "the workout keeps its link")
        XCTAssertTrue(session.liveHeartRateRunning)
        session.stopLiveHeartRate()
        now = now.addingTimeInterval(0.25)
        session.tick(now: now)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(link.resetRequests, 1, "reset once the stream has ended")
        XCTAssertFalse(link.session === session)
    }

    // MARK: 125n: a stopped round still streaming is being answered

    /// A processing run walks one record; while its detail round (the 1 Hz heart-rate track, hundreds of
    /// packets) streams, a sync is asked for. Each stepped turn delivers one strap event and moves the
    /// clock `perEvent`. Returns the stop's time; `whileStopped` runs at each turn after it.
    private func stopMidDetail(_ link: WalkLink, kind: TaskRecord.Kind = .processing,
                               timeout: TimeInterval = RingBackgroundSyncService.processingTimeout,
                               perEvent: TimeInterval, askSync: Bool = true,
                               atDetail: (() -> Void)? = nil,
                               whileStopped: (() -> Void)? = nil) async throws -> (run: HelioBackgroundRun, stop: Date) {
        let rec = link.device.workoutRecords[0]
        stepAfterFlush = 1
        var asked = false
        var stop: Date?
        duringWalk = { [unowned self] in
            self.now = self.now.addingTimeInterval(perEvent)
            guard let session = link.session else { return }
            if !asked, link.device.workoutRoundsServed.contains(self.served(rec, detail: true)), (link.transport?.queued ?? 0) > 400 {
                asked = true
                atDetail?()
                if askSync { session.syncHistory(manual: false) }
            }
            if stop == nil, let at = session.backgroundWalkStoppedAt { stop = at }
            if stop != nil { whileStopped?() }
        }
        let run = await service(link).run(kind: kind, timeout: timeout)
        XCTAssertTrue(asked, "the detail round was streaming")
        return (run, try XCTUnwrap(stop ?? stoppedAt))
    }

    private func finishOn(_ session: HelioSession, _ link: WalkLink) async {
        for _ in 0..<200 {
            link.transport?.drain()
            now = now.addingTimeInterval(0.25)
            session.tick(now: now)
        }
        for _ in 0..<10 { await Task.yield() }
    }

    /// The rest of the round takes more than the 1.5 s reply wait but ends within the 6 s cap: each frame
    /// restarts the wait, the walk ends by its reply, and the sync asked for runs on this same link.
    func testAStopMidDetailAnsweredWithinTheCapEndsByItsReplyOnThisLink() async throws {
        let link = try makeLink([record(hoursAgo: 3)])
        var endedAt: Date?
        let (run, stop) = try await stopMidDetail(link, perEvent: 0.005, whileStopped: { [unowned self] in
            if endedAt == nil, link.session?.backgroundWalkRunning == false { endedAt = self.now }
        })
        let session = try XCTUnwrap(link.sessions.first)
        XCTAssertEqual(run.walk, .stopped, "ended by the strap's reply")
        let took = try XCTUnwrap(endedAt ?? Optional(now)).timeIntervalSince(stop)
        XCTAssertGreaterThan(took, HelioSession.walkStopReplyWait, "the rest of the round outlasted one reply wait")
        XCTAssertLessThan(took, 6)
        XCTAssertEqual(link.cancels.count, 0)
        XCTAssertEqual(link.resetRequests, 0)
        XCTAssertFalse(session.needsLinkReset)
        await finishOn(session, link)
        XCTAssertEqual(link.sessions.count, 1, "the asked-for sync ran on the same link")
        XCTAssertEqual(session.syncsFinished, 2)
        XCTAssertEqual(session.lastSyncResult?.interrupted, false)
        XCTAssertEqual(Set(link.device.fetchAcks), [0x09])
        XCTAssertFalse(events.contains("w:03 01"))
    }

    /// The same round still streaming at the 6 s cap: abandoned there (not at 1.5 s), the link reset, and
    /// the asked-for sync runs on the reconnect.
    func testAStopMidDetailStillStreamingAtTheCapIsAbandonedAndTheSyncRunsOnTheReconnect() async throws {
        let link = try makeLink([record(hoursAgo: 3)])
        link.appInFront = true   // the reconnect syncs on connect
        let (run, stop) = try await stopMidDetail(link, perEvent: 0.02)
        let old = try XCTUnwrap(link.sessions.first)
        XCTAssertEqual(run.walk, .cut)
        XCTAssertTrue(old.needsLinkReset)
        XCTAssertEqual(now.timeIntervalSince(stop), 6, accuracy: 0.03, "abandoned at the cap, not before")
        XCTAssertEqual(link.cancels.count, 1)
        XCTAssertEqual(old.syncsFinished, 1, "the asked-for sync was never ended or recorded on the old link")
        let fresh = try XCTUnwrap(link.session)
        XCTAssertFalse(fresh === old)
        await finishOn(fresh, link)
        XCTAssertEqual(fresh.syncsFinished, 1)
        XCTAssertEqual(fresh.lastSyncResult?.interrupted, false)
        XCTAssertFalse(link.syncEnds.contains { $0.interrupted })
        XCTAssertEqual(Set(link.device.fetchAcks), [0x09])
    }

    /// Frames that stop arriving: abandoned 1.5 s after the last one, not 1.5 s after the stop.
    func testAStoppedRoundThatGoesQuietIsAbandonedOneReplyWaitAfterItsLastFrame() async throws {
        let link = try makeLink([record(hoursAgo: 3)])
        var turns = 0
        var lastFrame: Date?
        let (run, stop) = try await stopMidDetail(link, perEvent: 0.1, whileStopped: { [unowned self] in
            turns += 1
            if turns == 6 {
                self.deliveriesHeld = true
                lastFrame = self.now.addingTimeInterval(-0.1)   // the previous turn's delivery
            }
        })
        XCTAssertEqual(run.walk, .cut)
        let last = try XCTUnwrap(lastFrame)
        XCTAssertGreaterThan(last.timeIntervalSince(stop), 0.3, "frames kept coming after the stop")
        XCTAssertGreaterThanOrEqual(now.timeIntervalSince(last), HelioSession.walkStopReplyWait - 0.001)
        XCTAssertLessThan(now.timeIntervalSince(last), HelioSession.walkStopReplyWait + 0.15)
        XCTAssertEqual(link.cancels.count, 1)
    }

    /// Still streaming when the run's walk deadline comes: abandoned at the deadline, as before.
    func testAStopMidDetailStillStreamingAtTheRunsDeadlineEndsTheRunOnTime() async throws {
        let link = try makeLink([record(hoursAgo: 3)])
        let start = now
        let deadline = RingBackgroundSyncService.defaultTimeout - HelioWakePolicy.afterRunReserve
        let (run, _) = try await stopMidDetail(link, kind: .appRefresh, timeout: RingBackgroundSyncService.defaultTimeout,
                                               perEvent: 0.1, askSync: false, atDetail: { [unowned self] in
            self.now = start.addingTimeInterval(deadline - HelioSession.walkStopReplyWait - 0.05)
        })
        XCTAssertEqual(run.walk, .cut)
        XCTAssertLessThanOrEqual(now.timeIntervalSince(start), deadline + 0.15, "no later than the walk's deadline")
        XCTAssertEqual(link.cancels.count, 1)
        XCTAssertFalse(link.sessions[0].backgroundWalkRunning)
    }

    /// Still streaming when iOS ends the task: the two teardown graces, then abandoned, as before.
    func testAStopMidDetailStillStreamingInAnExpiryEndsAfterTheGraces() async throws {
        let link = try makeLink([record(hoursAgo: 3)])
        graceDrain = 5
        let rec = link.device.workoutRecords[0]
        stepAfterFlush = 1
        var cancelled = false
        duringWalk = { [unowned self] in
            self.now = self.now.addingTimeInterval(0.1)
            if !cancelled, link.device.workoutRoundsServed.contains(self.served(rec, detail: true)), (link.transport?.queued ?? 0) > 400 {
                cancelled = true
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        let svc = service(link)
        let run = await Task { await svc.run(kind: .processing, timeout: RingBackgroundSyncService.processingTimeout) }.value
        XCTAssertTrue(cancelled)
        XCTAssertTrue(run.taskEndedInWalk)
        XCTAssertEqual(run.walk, .cut)
        XCTAssertEqual(graces, HelioBackgroundSyncService.expiryReplyGraces, "no more graces than before")
        XCTAssertEqual(link.cancels.last?.cancelNow, true)
        XCTAssertFalse(link.sessions[0].backgroundWalkRunning)
    }

    /// Review 2's P2 (125j): a run arrives during the walk, the strap goes quiet, the walk is abandoned.
    /// When the walking run returns, the arriving run is still in its watch loop, and its adoption mark
    /// survives the walking run's return.
    func testTheWalkingRunsReturnLeavesTheArrivingRunsAdoptionMark() async throws {
        let first = record(hoursAgo: 5)
        let second = record(hoursAgo: 3)
        let link = try makeLink([first, second])
        let svc = service(link)
        stepAfterFlush = 1
        var other: Task<HelioBackgroundRun, Never>?
        duringWalk = { [unowned self] in
            if other == nil, link.device.workoutRoundsServed.contains(self.served(second)) {
                self.deliveriesHeld = true
                other = Task { await svc.run(kind: .appRefresh, timeout: RingBackgroundSyncService.defaultTimeout) }
            } else if other != nil {
                self.now = self.now.addingTimeInterval(0.25)
            }
        }
        _ = await svc.run(kind: .processing, timeout: RingBackgroundSyncService.processingTimeout)
        var arrivingWatching = false
        if case .watching? = link.activeRun?.stage { arrivingWatching = true }
        let flagAtReturn = link.backgroundRunAdoptsNewSessions
        stepAfterFlush = nil
        deliveriesHeld = false
        let arriving = try await XCTUnwrap(other).value
        XCTAssertEqual(arriving.ending, .synced)
        XCTAssertEqual(arriving.result?.interrupted, false)
        XCTAssertEqual(ObservabilityStore(defaults).records().count, 2)
        XCTAssertEqual(flushFocus.count, 2)
        XCTAssertTrue(arrivingWatching, "the arriving run was still in its watch loop")
        XCTAssertTrue(flagAtReturn, "the walking run's return left the arriving run's adoption mark")
    }

    /// 125n NIT 2a: the walk is abandoned with the link free, so a reset is asked for; live heart rate
    /// starts before the reset's turn comes. It is not cut, and the reset happens once it has ended.
    func testLiveHeartRateStartedBeforeTheResetsTurnIsNotCutAndTheResetFollowsItsEnd() async throws {
        let link = try makeLink([record(hoursAgo: 3)])
        var svc = service(link)
        svc.walksStrapWorkouts = false
        _ = await svc.run(kind: .appRefresh, timeout: RingBackgroundSyncService.defaultTimeout)
        let session = try XCTUnwrap(link.session)
        XCTAssertTrue(session.startBackgroundWorkoutWalk())
        link.transport?.muted = true
        link.transport?.drain()
        session.stopBackgroundWalk()
        now = now.addingTimeInterval(HelioSession.walkStopReplyWait)
        session.tick(now: now)
        XCTAssertTrue(session.needsLinkReset, "abandoned with the link free: the reset is asked for")
        session.startLiveHeartRate()   // before the reset's turn
        for _ in 0..<10 { await Task.yield() }
        XCTAssertTrue(link.session === session, "the live stream keeps its link")
        XCTAssertTrue(session.liveHeartRateRunning)
        XCTAssertEqual(link.resetRequests, 0)
        session.stopLiveHeartRate()
        now = now.addingTimeInterval(0.25)
        session.tick(now: now)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(link.resetRequests, 1, "reset once the stream has ended")
        XCTAssertFalse(link.session === session)
    }
}
