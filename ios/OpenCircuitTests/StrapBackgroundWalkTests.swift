import SwiftData
import XCTest
import OpenCircuitKit
import ZeppKit
@testable import OpenCircuit

// Decision 125 (#226): the strap's workout records are read in the background, by the walk a background
// run starts AFTER its Health flush has returned. Through the real `HelioBackgroundSyncService`,
// `HelioSession`, `HelioStoreSink` and inbox, against the simulated strap (`FakeZeppDevice`). Every key,
// time, reading and record is synthetic.

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
private let keyHex = "00112233445566778899aabbccddeeff"
private let strapID = "5B1E4C2A-0000-4000-8000-000000125B01"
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
    func write(_ write: ZeppWrite) {
        writes.append(write)
        onWrite(write)
        for n in device.phoneWrote(write) { inbox.append((n.characteristic, n.bytes, false)) }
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
        transport.session = session
        self.transport = transport
        self.session = session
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

    func rearmAfterTeardown() {}
    func noteBackgroundRunStarted(at date: Date) {}
}


// MARK: - Tests

@MainActor
final class StrapBackgroundWalkTests: XCTestCase {
    private var now = t0
    private var containers: [ModelContainer] = []
    private let ownership = OwnershipOverride()
    private var suite = ""
    private var defaults: UserDefaults!
    /// Control writes ("w:01 05", ...) and the flush ("flush"), in order.
    private var events: [String] = []
    /// Runs inside the Health flush (the flush has started; it returns right after).
    private var atFlush: (() -> Void)?
    /// After the flush: how many queued events one `pause` delivers (nil: everything), and what runs
    /// at each such pause before it.
    private var stepAfterFlush: Int?
    private var duringWalk: (() -> Void)?
    private var flushed = false
    private var workoutHolds = false

    override func setUp() {
        super.setUp()
        suite = "strap-bg-walk-\(UUID().uuidString)"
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
            flush: { [unowned self] _, _, _, _ in
                self.events.append("flush")
                self.atFlush?()
                self.flushed = true
                return HealthKitWriter.FlushResult()
            },
            now: { [unowned self] in self.now },
            pause: { [unowned self] in
                if self.flushed, let step = self.stepAfterFlush {
                    self.duringWalk?()
                    link.transport?.drain(step)
                } else {
                    link.transport?.drain()
                    self.now = self.now.addingTimeInterval(1)
                }
                link.session?.tick(now: self.now)
                await Task.yield()
            },
            grace: { link.transport?.drain() },
            appIsActive: { false })
        service.workoutHoldsStrap = { [unowned self] in self.workoutHolds }
        service.walksStrapWorkouts = true
        return service
    }

    private func isWalkStart(_ e: String) -> Bool { e == "w:01 05" || e == "w:01 06" }
    private var flushIndex: Int? { events.firstIndex(of: "flush") }
    private func owed() -> Bool { StrapWorkoutWalkOwed(defaults).isOwed(walkTimeline) }
    private func served(_ record: FakeZeppDevice.WorkoutRecord, detail: Bool = false) -> FakeZeppDevice.WorkoutRound {
        .init(type: detail ? 0x06 : 0x05, start: record.start)
    }

    // MARK: 125a: after the flush, and not a sync

    func testASyncedRunWalksOnlyAfterItsFlushAndTheWalkIsNotASync() async throws {
        let record = WalkRecord.strap(start: now.addingTimeInterval(-3 * 3600), minutes: 30)
        let link = try makeLink([record])
        var atFlushState: (syncs: Int, result: HelioSyncResult?, lastSyncAt: Date?, completed: Date?, owed: Bool)?
        atFlush = { [unowned self] in
            let s = link.session!
            atFlushState = (s.syncsFinished, s.lastSyncResult, s.lastSyncAt, HelioWakeState(self.defaults).lastCompletedSync, self.owed())
        }
        let run = await service(link).run(kind: .appRefresh, timeout: RingBackgroundSyncService.defaultTimeout)

        XCTAssertEqual(run.ending, .synced)
        XCTAssertEqual(run.walk, .finished(.noMoreRecords))
        // Never before the flush: every 01 05 / 01 06 comes after it, and the history sync itself had none.
        let flushAt = try XCTUnwrap(flushIndex)
        XCTAssertEqual(events.filter { $0 == "flush" }.count, 1, "one flush: the walk flushes nothing")
        let walkStarts = events.indices.filter { isWalkStart(events[$0]) }
        XCTAssertFalse(walkStarts.isEmpty)
        XCTAssertTrue(walkStarts.allSatisfy { $0 > flushAt }, "\(events)")
        // Not a sync: nothing a sync moves has moved since the flush.
        let state = try XCTUnwrap(atFlushState)
        let session = try XCTUnwrap(link.session)
        XCTAssertEqual(session.syncsFinished, 1)
        XCTAssertEqual(session.syncsFinished, state.syncs)
        XCTAssertEqual(session.lastSyncResult, state.result)
        XCTAssertEqual(session.lastSyncAt, state.lastSyncAt)
        for _ in 0..<10 { await Task.yield() }   // the hook runs in its own task
        XCTAssertEqual(link.syncEnds.count, 1, "no second sync-end hook")
        XCTAssertEqual(HelioWakeState(defaults).lastCompletedSync, state.completed)
        XCTAssertNotNil(state.completed)
        XCTAssertEqual(session.phase, .ready)
        XCTAssertFalse(session.backgroundWalkRunning)
        // One run-log row, written for the sync.
        let records = ObservabilityStore(defaults).records()
        XCTAssertEqual(records.count, 1)
        XCTAssertTrue(records.first?.detail?.hasPrefix("helio strap: synced") == true, records.first?.detail ?? "")
        // The record reached the inbox, every round was kept on the strap, and nothing is owed any more.
        XCTAssertEqual(link.inbox.items.map(\.start), [Date(timeIntervalSince1970: TimeInterval(record.start))])
        XCTAssertEqual(Set(link.device.fetchAcks), [0x09])
        XCTAssertFalse(events.contains("w:03 01"))
        XCTAssertTrue(state.owed, "125d: owed from the history's end, before any walk")
        XCTAssertFalse(owed(), "a finished walk clears it")
    }

    /// 125b's basis: one record and the end of the list is 8 writes, each answered before the next.
    func testOneRecordAndTheEndOfTheListIsEightExchangesTheMinimumsBasis() async throws {
        let link = try makeLink([WalkRecord.strap(start: now.addingTimeInterval(-3 * 3600), minutes: 30)])
        _ = await service(link).run(kind: .appRefresh, timeout: RingBackgroundSyncService.defaultTimeout)
        let flushAt = try XCTUnwrap(flushIndex)
        XCTAssertEqual(Array(events[(flushAt + 1)...]),
                       ["w:01 05", "w:02", "w:03 09", "w:01 06", "w:02", "w:03 09", "w:01 05", "w:03 09"])
    }

    // MARK: 125b: budget

    func testWithLessThanTheMinimumLeftTheRunDoesNotWalkAndTheWalkStaysOwed() async throws {
        let link = try makeLink([WalkRecord.strap(start: now.addingTimeInterval(-3 * 3600), minutes: 30)])
        // 125k: an app-refresh run's walk ends `afterRunReserve` before its timeout.
        let deadline = now.addingTimeInterval(RingBackgroundSyncService.defaultTimeout - HelioWakePolicy.afterRunReserve)
        atFlush = { [unowned self] in self.now = deadline.addingTimeInterval(-4.5) }
        let run = await service(link).run(kind: .appRefresh, timeout: RingBackgroundSyncService.defaultTimeout)
        XCTAssertEqual(run.ending, .synced)
        XCTAssertEqual(run.walk, .noTime)
        XCTAssertFalse(events.contains(where: isWalkStart), "no 01 05 / 01 06 at all")
        XCTAssertTrue(link.inbox.state.pending.isEmpty)
        XCTAssertTrue(owed(), "the walk stays owed for the next open")
        XCTAssertEqual(ObservabilityStore(defaults).records().count, 1, "the run is recorded all the same")
    }

    func testWithExactlyTheMinimumLeftTheRunWalks() async throws {
        let link = try makeLink([WalkRecord.strap(start: now.addingTimeInterval(-3 * 3600), minutes: 30)])
        let deadline = now.addingTimeInterval(RingBackgroundSyncService.defaultTimeout - HelioWakePolicy.afterRunReserve)
        atFlush = { [unowned self] in self.now = deadline.addingTimeInterval(-StrapWorkoutWalkBudget.minimumToStart) }
        let run = await service(link).run(kind: .appRefresh, timeout: RingBackgroundSyncService.defaultTimeout)
        XCTAssertEqual(run.walk, .finished(.noMoreRecords))
        XCTAssertEqual(link.inbox.items.count, 1)
    }

    /// Two records; the walk is let through one event per turn, and the clock jumps to the deadline the
    /// moment the second record's summary round is open.
    func testTheDeadlineStopsAnOpenRoundWith0309AndKeepsWhatWasJudged() async throws {
        let first = WalkRecord.strap(start: now.addingTimeInterval(-5 * 3600), minutes: 30)
        let second = WalkRecord.strap(start: now.addingTimeInterval(-3 * 3600), minutes: 30)
        let link = try makeLink([first, second])
        let deadline = now.addingTimeInterval(RingBackgroundSyncService.processingTimeout)
        stepAfterFlush = 1
        var stopAt: Int?
        duringWalk = { [unowned self] in
            if stopAt == nil, link.device.workoutRoundsServed.contains(self.served(second)) {
                stopAt = self.events.count
                self.now = deadline
            }
        }
        let run = await service(link).run(kind: .processing, timeout: RingBackgroundSyncService.processingTimeout)
        XCTAssertEqual(run.ending, .synced)
        XCTAssertEqual(run.walk, .stopped)
        let cut = try XCTUnwrap(stopAt)
        XCTAssertEqual(events.last, "w:03 09", "the open round is acked 03 09 at the deadline")
        link.transport?.drain()   // the strap's last answers
        XCTAssertFalse(events[cut...].contains(where: isWalkStart), "no round asked for after the deadline")
        XCTAssertFalse(events.contains("w:03 01"))
        XCTAssertEqual(link.inbox.items.map(\.start), [Date(timeIntervalSince1970: TimeInterval(first.start))], "what was judged stays")
        XCTAssertEqual(link.inbox.cursor(for: walkTimeline), Date(timeIntervalSince1970: TimeInterval(first.start)),
                       "the cursor stops before the open record")
        XCTAssertTrue(owed())
        XCTAssertFalse(link.session?.backgroundWalkRunning ?? true)
        XCTAssertEqual(link.session?.lastBackgroundWalkEnd, .stopped)
        XCTAssertEqual(link.session?.syncsFinished, 1)
    }

    func testCancellationStopsTheWalkTheSameWayAndTheRunStaysRecorded() async throws {
        let first = WalkRecord.strap(start: now.addingTimeInterval(-5 * 3600), minutes: 30)
        let second = WalkRecord.strap(start: now.addingTimeInterval(-3 * 3600), minutes: 30)
        let link = try makeLink([first, second])
        stepAfterFlush = 1
        var cancelledAt: Int?
        duringWalk = { [unowned self] in
            if cancelledAt == nil, link.device.workoutRoundsServed.contains(self.served(second)) {
                cancelledAt = self.events.count
                withUnsafeCurrentTask { $0?.cancel() }   // iOS expiring the BGTask
            }
        }
        let svc = service(link)
        let run = await Task { await svc.run(kind: .processing, timeout: RingBackgroundSyncService.processingTimeout) }.value
        XCTAssertEqual(run.ending, .synced)
        XCTAssertEqual(run.walk, .stopped)
        XCTAssertEqual(events.last, "w:03 09")
        link.transport?.drain()
        XCTAssertFalse(events[try XCTUnwrap(cancelledAt)...].contains(where: isWalkStart))
        let records = ObservabilityStore(defaults).records()
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.success, true)
        XCTAssertEqual(link.inbox.items.count, 1)
        XCTAssertTrue(owed())
        XCTAssertTrue(run.taskEndedInWalk)
        XCTAssertFalse(run.allowsAlertPasses, "125k: no alert pass in the ended task")
        XCTAssertFalse(link.session?.backgroundWalkRunning ?? true)
    }

    // MARK: 91h B2 stands: never before an owned run's flush, over the whole run

    /// A session adopted mid-walk: a foreground sync's walk is reading the second record when a run
    /// adopts the session. The walk stops at once; no walk round goes out until that run's flush; then
    /// the run's own walk picks up at the cursor.
    func testARunThatAdoptsASessionMidWalkStopsItAndWalksOnlyAfterItsFlush() async throws {
        let first = WalkRecord.strap(start: now.addingTimeInterval(-5 * 3600), minutes: 30)
        let second = WalkRecord.strap(start: now.addingTimeInterval(-3 * 3600), minutes: 30)
        let link = try makeLink([first, second])
        let session = link.connectInFront()
        XCTAssertTrue(session.ready)
        session.syncHistory(manual: true)
        while !link.device.workoutRoundsServed.contains(served(second)), (link.transport?.queued ?? 0) > 0 {
            link.transport?.drain(1)
        }
        XCTAssertTrue(session.syncing)
        let adoptedAt = events.count

        let run = await service(link).run(kind: .appRefresh, timeout: RingBackgroundSyncService.defaultTimeout)
        XCTAssertEqual(run.ending, .synced)
        let flushAt = try XCTUnwrap(flushIndex)
        XCTAssertFalse(events[adoptedAt..<flushAt].contains(where: isWalkStart), "\(events[adoptedAt...])")
        XCTAssertEqual(session.syncsFinished, 1, "the adopted sync is the run's one sync")
        XCTAssertEqual(session.lastSyncResult?.endedInBackgroundRun, true)
        // After the flush the run walks again, from the cursor, and reads the second record.
        XCTAssertEqual(run.walk, .finished(.noMoreRecords))
        XCTAssertEqual(link.inbox.items.count, 2)
        XCTAssertFalse(owed())
    }

    /// The flag flipping mid-run: a later run adopts the session while this run's walk (after its flush)
    /// is reading. The walk stops at once and can't start again while the session is owned.
    func testTheOwnedFlagFlippingMidWalkStopsTheWalkAfterTheFlush() async throws {
        let first = WalkRecord.strap(start: now.addingTimeInterval(-5 * 3600), minutes: 30)
        let second = WalkRecord.strap(start: now.addingTimeInterval(-3 * 3600), minutes: 30)
        let link = try makeLink([first, second])
        stepAfterFlush = 1
        var flippedAt: Int?
        duringWalk = { [unowned self] in
            if flippedAt == nil, link.device.workoutRoundsServed.contains(self.served(second)) {
                flippedAt = self.events.count
                link.session?.backgroundRunOwnsSyncs = true
            }
        }
        let run = await service(link).run(kind: .processing, timeout: RingBackgroundSyncService.processingTimeout)
        XCTAssertEqual(run.walk, .stopped)
        link.transport?.drain()
        let flipped = try XCTUnwrap(flippedAt)
        XCTAssertEqual(events[flipped...].first, "w:03 09")
        XCTAssertFalse(events[flipped...].contains(where: isWalkStart))
        let session = try XCTUnwrap(link.session)
        XCTAssertFalse(session.backgroundWalkRunning)
        XCTAssertFalse(session.startBackgroundWorkoutWalk(), "never on an owned session")
        XCTAssertEqual(link.inbox.items.count, 1)
        XCTAssertTrue(owed())
    }

    // MARK: 125c: everything that can happen during the walk

    func testTheAppComingToTheFrontMidWalkRunsTheActivationSyncAndLosesNothing() async throws {
        let first = WalkRecord.strap(start: now.addingTimeInterval(-5 * 3600), minutes: 30)
        let second = WalkRecord.strap(start: now.addingTimeInterval(-3 * 3600), minutes: 30)
        let link = try makeLink([first, second])
        stepAfterFlush = 1
        var gate = HelioActivationSync()
        var activatedAt: Date?
        duringWalk = { [unowned self] in
            guard activatedAt == nil, link.device.workoutRoundsServed.contains(self.served(second)), let session = link.session else { return }
            activatedAt = self.now
            // A background sync completed seconds ago: throttled, but the walk is owed, so it's lifted.
            HelioConnection.becameActive(session, gate: &gate, lastCompletedSync: HelioWakeState(self.defaults).lastCompletedSync,
                                         now: self.now)
        }
        let run = await service(link).run(kind: .processing, timeout: RingBackgroundSyncService.processingTimeout)
        XCTAssertEqual(run.walk, .stopped)
        let session = try XCTUnwrap(link.session)
        XCTAssertTrue(session.syncing, "the activation sync is under way, not lost")
        link.transport?.drain()
        XCTAssertFalse(session.syncing)
        XCTAssertEqual(session.syncsFinished, 2, "the run's sync, then the activation sync")
        XCTAssertEqual(session.lastSyncResult?.endedInBackgroundRun, false)
        XCTAssertEqual(link.inbox.items.count, 2, "the activation sync walked from the cursor")
        XCTAssertFalse(owed())
        XCTAssertEqual(StrapWorkoutWalkOwed(defaults).lastLift(walkTimeline), activatedAt)
        XCTAssertEqual(Set(link.device.fetchAcks), [0x09])
    }

    func testLiveHeartRateStartedMidWalkEndsItCleanly() async throws {
        let first = WalkRecord.strap(start: now.addingTimeInterval(-5 * 3600), minutes: 30)
        let second = WalkRecord.strap(start: now.addingTimeInterval(-3 * 3600), minutes: 30)
        let link = try makeLink([first, second])
        stepAfterFlush = 1
        var startedAt: Int?
        duringWalk = { [unowned self] in
            if startedAt == nil, link.device.workoutRoundsServed.contains(self.served(second)) {
                startedAt = self.events.count
                link.session?.startLiveHeartRate()
            }
        }
        let run = await service(link).run(kind: .processing, timeout: RingBackgroundSyncService.processingTimeout)
        XCTAssertEqual(run.walk, .stopped)
        link.transport?.drain()
        let started = try XCTUnwrap(startedAt)
        XCTAssertEqual(events[started...].first, "w:03 09")
        XCTAssertFalse(events[started...].contains(where: isWalkStart))
        XCTAssertTrue(link.session?.liveHeartRateRunning ?? false)
        XCTAssertEqual(link.inbox.items.count, 1)
        XCTAssertEqual(link.inbox.cursor(for: walkTimeline), Date(timeIntervalSince1970: TimeInterval(first.start)))
        XCTAssertTrue(owed())
    }

    func testAStrapWorkoutTakingTheLinkMidWalkStopsIt() async throws {
        let first = WalkRecord.strap(start: now.addingTimeInterval(-5 * 3600), minutes: 30)
        let second = WalkRecord.strap(start: now.addingTimeInterval(-3 * 3600), minutes: 30)
        let link = try makeLink([first, second])
        stepAfterFlush = 1
        var heldAt: Int?
        duringWalk = { [unowned self] in
            if heldAt == nil, link.device.workoutRoundsServed.contains(self.served(second)) {
                heldAt = self.events.count
                self.workoutHolds = true
            }
        }
        let run = await service(link).run(kind: .processing, timeout: RingBackgroundSyncService.processingTimeout)
        XCTAssertEqual(run.walk, .stopped)
        link.transport?.drain()
        XCTAssertFalse(events[try XCTUnwrap(heldAt)...].contains(where: isWalkStart))
        XCTAssertEqual(link.inbox.items.count, 1)
        XCTAssertTrue(owed())
    }

    func testTheLinkDroppingMidWalkEndsItAndLosesNothing() async throws {
        let first = WalkRecord.strap(start: now.addingTimeInterval(-5 * 3600), minutes: 30)
        let second = WalkRecord.strap(start: now.addingTimeInterval(-3 * 3600), minutes: 30)
        let link = try makeLink([first, second])
        stepAfterFlush = 1
        duringWalk = {
            if link.device.workoutRoundsServed.contains(.init(type: 0x05, start: second.start)), link.session?.isLinkConnected == true {
                link.session?.linkLost()
            }
        }
        let run = await service(link).run(kind: .processing, timeout: RingBackgroundSyncService.processingTimeout)
        XCTAssertEqual(run.walk, .cut)
        XCTAssertEqual(link.inbox.items.count, 1)
        XCTAssertEqual(link.inbox.cursor(for: walkTimeline), Date(timeIntervalSince1970: TimeInterval(first.start)))
        XCTAssertTrue(owed())
        XCTAssertEqual(link.session?.syncsFinished, 1, "a dropped walk is no interrupted sync")
        XCTAssertEqual(ObservabilityStore(defaults).records().count, 1)
    }

    /// iOS ending a catch-up's assertion: `tearDownForExpiry` stops the walk and cancels the link in the
    /// same call, with the open round's `03 09` queued first.
    func testAnExpiryTeardownMidWalkStopsItAndCancelsTheLinkInTheSameCall() async throws {
        let first = WalkRecord.strap(start: now.addingTimeInterval(-5 * 3600), minutes: 30)
        let second = WalkRecord.strap(start: now.addingTimeInterval(-3 * 3600), minutes: 30)
        let link = try makeLink([first, second])
        stepAfterFlush = 1
        var writesAtExpiry: Int?
        duringWalk = {
            if writesAtExpiry == nil, link.device.workoutRoundsServed.contains(.init(type: 0x05, start: second.start)) {
                writesAtExpiry = link.transport?.writes.count
                link.tearDownForExpiry()
            }
        }
        let run = await service(link).run(kind: .cbWake, timeout: 20)
        XCTAssertEqual(run.walk, .cut)
        let cancel = try XCTUnwrap(link.cancels.last)
        XCTAssertTrue(cancel.cancelNow)
        XCTAssertFalse(cancel.sessionSyncing)
        let before = try XCTUnwrap(writesAtExpiry)
        let teardownWrites = try XCTUnwrap(link.cancelledTransport?.writes[before..<cancel.writesBefore])
        XCTAssertEqual(teardownWrites.filter { $0.characteristic == .activityControl }.map(\.bytes), [[0x03, 0x09]],
                       "the open round's 03 09, queued before the cancel")
        XCTAssertEqual(link.inbox.items.count, 1)
        XCTAssertTrue(owed())
    }

    /// 125j (replaces 125c's "coalesce rules unchanged"): a second run arriving during the walk stops it
    /// and runs as if no run were active: its own sync, its own flush, then its own walk from the cursor.
    func testASecondRunArrivingMidWalkRunsItsOwnSyncAndWalksOn() async throws {
        let first = WalkRecord.strap(start: now.addingTimeInterval(-5 * 3600), minutes: 30)
        let second = WalkRecord.strap(start: now.addingTimeInterval(-3 * 3600), minutes: 30)
        let link = try makeLink([first, second])
        let svc = service(link)
        stepAfterFlush = 1
        var other: Task<HelioBackgroundRun, Never>?
        duringWalk = {
            if other == nil, link.device.workoutRoundsServed.contains(.init(type: 0x05, start: second.start)) {
                other = Task { await svc.run(kind: .appRefresh, timeout: RingBackgroundSyncService.defaultTimeout) }
            }
        }
        let run = await svc.run(kind: .processing, timeout: RingBackgroundSyncService.processingTimeout)
        let otherRun = try await XCTUnwrap(other).value
        XCTAssertEqual(run.walk, .stopped)
        XCTAssertEqual(otherRun.ending, .synced, "never a coalesce into the walking run")
        XCTAssertEqual(otherRun.result?.interrupted, false)
        XCTAssertEqual(otherRun.walk, .finished(.noMoreRecords), "its own walk, from the cursor")
        XCTAssertEqual(events.filter { $0 == "flush" }.count, 2, "each run its own flush")
        XCTAssertEqual(link.inbox.items.count, 2)
        XCTAssertEqual(link.session?.syncsFinished, 2)
        XCTAssertFalse(link.session?.backgroundWalkRunning ?? true)
        XCTAssertEqual(link.activeBackgroundRuns, 0)
        XCTAssertEqual(Set(link.device.fetchAcks), [0x09])
        XCTAssertFalse(owed())
    }

    // MARK: 125d: the owed mark survives a kill at every point

    func testTheOwedMarkIsOnDiskBeforeTheWalkAndAfterEveryCut() async throws {
        let first = WalkRecord.strap(start: now.addingTimeInterval(-5 * 3600), minutes: 30)
        let second = WalkRecord.strap(start: now.addingTimeInterval(-3 * 3600), minutes: 30)
        let link = try makeLink([first, second])
        var owedDuringWalk: [Bool] = []
        var owedAtFlush: Bool?
        atFlush = { [unowned self] in owedAtFlush = self.owed() }
        stepAfterFlush = 1
        duringWalk = { [unowned self] in owedDuringWalk.append(self.owed()) }
        _ = await service(link).run(kind: .processing, timeout: RingBackgroundSyncService.processingTimeout)
        XCTAssertEqual(owedAtFlush, true, "on disk once the history finished: a kill in the flush keeps it")
        XCTAssertFalse(owedDuringWalk.isEmpty)
        XCTAssertTrue(owedDuringWalk.allSatisfy { $0 }, "on disk at every turn of the walk")
        XCTAssertFalse(owed(), "cleared by the finished walk only")
    }
}
