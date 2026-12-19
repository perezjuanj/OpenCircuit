import HealthKit
import SwiftData
import XCTest
import OpenCircuitKit
import ZeppKit
@testable import OpenCircuit

// Decision 28 (#215, review-224 S2/S3/N1/N2): which device owns which time, end to end through the
// store, the strap's sync and Health attribution. Every key, reading, id and time is synthetic (the
// same made-up strap fixtures as HelioSessionTests and the review-224 probes).

// MARK: - Shared test seams

extension DeviceOwnershipLog {
    /// A strap-only install: the strap's first entry owns all past time.
    static let strapOwnsAllTime = DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: .distantPast)])
}

/// Replaces `LocalStore.ownershipLog` for one test and puts the original back.
@MainActor
final class OwnershipOverride {
    private var saved: (@MainActor () -> DeviceOwnershipLog)?

    func install(_ log: DeviceOwnershipLog) {
        if saved == nil { saved = LocalStore.ownershipLog }
        LocalStore.ownershipLog = { log }
    }

    func restore() {
        if let saved { LocalStore.ownershipLog = saved }
        saved = nil
    }
}

// MARK: - Fixtures

private let oMidnight: TimeInterval = 1_789_862_400          // 2026-09-20T00:00:00Z
private let oNow = Date(timeIntervalSince1970: oMidnight + 12 * 3600)
private let oKeyHex = "00112233445566778899aabbccddeeff"
private func at(_ hoursFromMidnight: Double) -> Date { Date(timeIntervalSince1970: oMidnight + hoursFromMidnight * 3600) }

private func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xff), UInt8(v >> 8)] }
private func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * UInt32($0))) & 0xff) } }
private func stamp(_ t: TimeInterval) -> [UInt8] {
    ZeppFetchTimestamp.encode(Date(timeIntervalSince1970: t), timeZone: TimeZone(identifier: "UTC")!)
}

/// One night 23:00 → 07:00 UTC: light / deep / REM / light (480 min asleep).
private func sessionRecord() -> [UInt8] {
    var r = [UInt8](repeating: 0, count: ZeppSleepSession.recordLength)
    func put(_ bytes: [UInt8], at offset: Int) { for (i, b) in bytes.enumerated() { r[offset + i] = b } }
    put(le32(UInt32(oMidnight)), at: 0x000)
    put(le32(UInt32(oMidnight)), at: 0x004)
    r[0x008] = 1
    r[0x009] = 1
    put(le16(1380), at: 0x00A)
    put(le16(1860), at: 0x00C)
    r[0x016] = 81
    let stages: [(UInt16, UInt16, UInt8)] = [(1380, 1500, 0x04), (1500, 1560, 0x05), (1560, 1620, 0x08), (1620, 1860, 0x04)]
    r[0x054] = UInt8(stages.count)
    // §6.6 (decision 70e): a stage's end minute is inclusive, so a stage ending at `end` is written as `end − 1`.
    for (i, s) in stages.enumerated() { put(le16(s.0) + le16(s.1 - 1) + [s.2], at: 0x056 + 5 * i) }
    return r
}

/// 60 worn minutes from 23:00 UTC: 5 steps, HR 55 each.
private func activityData() -> [UInt8] { (0..<60).flatMap { _ in [0x01, 0x08, 5, 55, 0, 0, 0, 0] as [UInt8] } }
private func temperatureData() -> [UInt8] {
    (0..<60).flatMap { _ in [0xff, 0x7f] + le16(3350) + [0x5a, 0x5a, 0x5a, 0x5a] }
}

private let services: [(endpoint: UInt16, flag: UInt8)] = [
    (0x0000, 0), (0x000A, 1), (0x000F, 0), (0x001A, 1), (0x001D, 0), (0x0029, 0), (0x0043, 0), (0x0047, 0), (0x004B, 0),
    (0x0082, 0),
]
private let deviceInfoReply: [UInt8] = [0x02, 0x01, 0x0c, 0, 0, 0, 0, 0, 0, 0]
    + Array("9.9.9.9".utf8) + [0] + Array("1.2.3.4".utf8) + [0]

private func makeStrap() -> FakeZeppDevice {
    let device = FakeZeppDevice(authKey: ZeppHex.bytes(oKeyHex)!, privateKey: Array(UInt8(0x81)...UInt8(0x98)),
                                random: Array(UInt8(0xf0)...UInt8(0xff)), writeLength: 244)
    device.services = services
    device.deviceInfoReply = deviceInfoReply
    device.dataPacketLength = 200
    device.fetchData = [
        .activity: (stamp(oMidnight - 3600), activityData()),
        .sleepSession: (stamp(oMidnight), sessionRecord()),
        .temperature: (stamp(oMidnight - 3600), temperatureData()),
    ]
    return device
}

@MainActor
private final class OwnershipTransport: HelioTransport {
    let device: FakeZeppDevice
    weak var session: HelioSession?
    var available = Set(ZeppCharacteristic.allCases).subtracting([.firmwareRevision, .currentTime])
    var maxWriteLength = 244
    /// U1: the strap never answers a keep-ack (`03 09`): the write is recorded but never reaches it.
    var swallowKeepAcks = false
    private(set) var writes: [ZeppWrite] = []
    private var inbox: [(ZeppCharacteristic, [UInt8]?, Bool)] = []

    init(device: FakeZeppDevice) { self.device = device }
    func has(_ c: ZeppCharacteristic) -> Bool { available.contains(c) }
    func canNotify(_ c: ZeppCharacteristic) -> Bool {
        has(c) && ![ZeppCharacteristic.hardwareRevision, .firmwareRevision, .currentTime].contains(c)
    }
    func write(_ write: ZeppWrite) {
        writes.append(write)
        if swallowKeepAcks, write.characteristic == .activityControl, write.bytes == [0x03, 0x09] { return }
        for n in device.phoneWrote(write) { inbox.append((n.characteristic, n.bytes, false)) }
    }
    func setNotify(_ c: ZeppCharacteristic, enabled: Bool) { inbox.append((c, nil, enabled)) }
    func read(_ c: ZeppCharacteristic) {
        switch c {
        case .hardwareRevision: inbox.append((c, Array("9.9.9.9".utf8), false))
        case .batteryLevel: inbox.append((c, [64], false))
        default: break
        }
    }
    func drain() {
        var n = 0
        while !inbox.isEmpty, n < 1_000_000 {
            n += 1
            let (c, bytes, enabled) = inbox.removeFirst()
            if let bytes { session?.received(c, bytes) } else { session?.notificationStateChanged(c, enabled: enabled, failed: false) }
        }
    }
}

@MainActor
private final class OwnershipKeys: HelioKeyStoring {
    var isRejected = false
    func load() -> ZeppAuthKey? { HelioKeyText.parse(oKeyHex) }
    func save(pasted text: String) throws -> Bool { true }
    func forget() {}
    func markRejected() { isRejected = true }
}

// MARK: - Tests

@MainActor
final class DeviceOwnershipAppTests: XCTestCase {
    private var containers: [ModelContainer] = []
    private var clock = oNow
    private let ownership = OwnershipOverride()
    private let strapID = "5B1E4C2A-0000-4000-8000-00000000D028"
    private let ringID = "5B1E4C2A-0000-4000-8000-00000000A028"
    private let suite = "test.DeviceOwnershipAppTests"
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        UserDefaults().removePersistentDomain(forName: suite)
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        ownership.restore()
        containers.removeAll()
        UserDefaults().removePersistentDomain(forName: suite)
        defaults = nil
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

    private func connect(_ device: FakeZeppDevice, store: LocalStore?, autoSync: Bool = true,
                         breadcrumbs: HelioBreadcrumbs? = nil,
                         configure: (OwnershipTransport) -> Void = { _ in }) -> (HelioSession, OwnershipTransport) {
        let transport = OwnershipTransport(device: device)
        configure(transport)
        let keys = OwnershipKeys()
        let session = HelioSession(transport: transport, identityID: strapID, key: keys.load(), keyStore: keys,
                                   sink: store.map { HelioStoreSink(store: $0, breadcrumbs: breadcrumbs) }, findState: HelioFindState(),
                                   clock: { [unowned self] in self.clock }, autoTick: false, autoSyncOnConnect: autoSync)
        transport.session = session
        session.start()
        transport.drain()
        return (session, transport)
    }

    private var strapTimeline: SyncDeviceID { SyncDeviceID.timeline(for: .zeppOS(model: ""), identityID: strapID) }

    private func ringNight(from start: Date, to end: Date) -> [SleepSegment] {
        [SleepSegment(start: start, end: end, stage: .asleepCore)]
    }

    private func saveRingNight(_ store: LocalStore, from start: Date, to end: Date) throws -> SleepPersistOutcome {
        let segments = ringNight(from: start, to: end)
        var extras = LocalStore.SleepNightExtras()
        extras.hypnogram = segments
        return try store.saveSleepSummary(SleepStaging.summary(segments),
                                          night: SleepNightKey.night(inBedStart: start, inBedEnd: end),
                                          inBedStart: start, inBedEnd: end, sleepOnset: start, sleepWake: end,
                                          extras: extras)
    }

    /// A ring catch-up: one HR reading every 10 minutes over `[from, to)`.
    private func ringHeartRate(from: Date, to: Date) -> [QuantitySample] {
        stride(from: from.timeIntervalSince1970, to: to.timeIntervalSince1970, by: 600).map {
            let t = Date(timeIntervalSince1970: $0)
            return QuantitySample(kind: .heartRate, start: t, end: t, value: 60)
        }
    }

    private func ringIdentity() -> WearableIdentity {
        WearableIdentity(id: ringID, kind: .ringConn(model: .gen2), name: "RingConn Gen2",
                         hardwareVersion: "00010001", firmwareVersion: "FR02.018")
    }

    // MARK: The log is recorded by the device choice

    func testASwitchIsRecordedOnlyWhenTheChoiceChanges() throws {
        let store = ActiveDeviceChoiceStore(defaults: defaults, ownership: DeviceOwnershipStore(defaults: defaults),
                                            neverHadRing: { false })
        store.set(.ringConn, now: at(1))
        XCTAssertTrue(DeviceOwnershipStore.persisted(defaults).isEmpty, "choosing the ring again records nothing")
        store.set(.helioStrap, now: at(2))
        store.set(.helioStrap, now: at(3))
        store.set(.ringConn, now: at(4))
        XCTAssertEqual(DeviceOwnershipStore.persisted(defaults).entries,
                       [.init(family: .zeppOS, since: at(2)), .init(family: .ringConn, since: at(4))])
        store.set(.helioStrap, now: at(3.5))
        XCTAssertEqual(DeviceOwnershipStore.persisted(defaults).entries.last, .init(family: .zeppOS, since: at(4)),
                       "a clock that moved back is clamped: the log stays monotonic")
    }

    func testTheFirstStrapEntryOnAnInstallThatNeverHadARingOwnsAllPastTime() throws {
        let store = ActiveDeviceChoiceStore(defaults: defaults, ownership: DeviceOwnershipStore(defaults: defaults),
                                            neverHadRing: { true })
        store.set(.helioStrap, now: at(2))
        store.set(.ringConn, now: at(4))
        store.set(.helioStrap, now: at(6))
        XCTAssertEqual(DeviceOwnershipStore.persisted(defaults).entries,
                       [.init(family: .zeppOS, since: .distantPast), .init(family: .ringConn, since: at(4)),
                        .init(family: .zeppOS, since: at(6))],
                       "only the very first entry backfills; every later switch owns time from the switch")
    }

    func testAnInstallThatHadARingGivesTheStrapTimeOnlyFromTheSwitch() throws {
        let store = ActiveDeviceChoiceStore(defaults: defaults, ownership: DeviceOwnershipStore(defaults: defaults),
                                            neverHadRing: { false })
        store.set(.helioStrap, now: at(2))
        XCTAssertEqual(DeviceOwnershipStore.persisted(defaults).entries, [.init(family: .zeppOS, since: at(2))])
    }

    // MARK: A ring-only install is unchanged (empty log)

    func testARingOnlyInstallIsUnchanged() throws {
        ownership.install(DeviceOwnershipLog())
        let store = try makeStore()
        let hr = ringHeartRate(from: at(-2), to: at(9))
        _ = try store.ingest(hr, device: .ringConn)

        // Pending sets: every stored ring reading, exactly the unfiltered query.
        let everything = try store.samples(kind: .heartRate, from: .distantPast, to: .distantFuture)
        XCTAssertEqual(try store.pendingHealthSamples(device: .ringConn, kinds: [.heartRate]), everything)
        XCTAssertEqual(everything.count, hr.count)
        XCTAssertEqual(try store.ownedSamples(kind: .heartRate, from: .distantPast, to: .distantFuture), everything)

        // Sleep save outcome.
        XCTAssertEqual(try saveRingNight(store, from: at(-1), to: at(7)), .inserted)
        XCTAssertTrue(HealthKitWriter.ringOwnsNight(ringNight(from: at(-1), to: at(7)), store: store))

        // Step totals.
        try store.addDailySteps(120, day: at(9), windowStart: at(8.75))
        try store.addDailySteps(80, day: at(9.25), windowStart: at(9))
        XCTAssertEqual(try store.todaySteps(day: at(9)), 200)
        XCTAssertEqual(try store.pendingStepSamples().map(\.delta), [120, 80])

        // Attribution fields: every per-row resolution is exactly the pre-decision answer.
        let identities = WearableIdentityStore(defaults)
        let live = WearableSeamTests.FakeWearable(identity: ringIdentity())
        let connected = ActiveWearable(session: { live }, fallbackDeviceID: { nil }, identityStore: identities,
                                       ringFallbackID: { nil }, strapFallbackID: { nil }, ownership: { DeviceOwnershipLog() })
        let before = HealthDeviceAttribution.fields(for: connected.identityForHealthWrite(), origin: .device)
        XCTAssertNotNil(before)
        XCTAssertEqual(HealthDeviceAttribution.fields(for: connected.identityForHealthWrite(timeline: .ringConn), origin: .device), before)
        XCTAssertEqual(HealthDeviceAttribution.fields(for: connected.identityForHealthWrite(at: at(3)), origin: .device), before)
        XCTAssertEqual(HealthDeviceAttribution.fields(for: connected.identityForHealthWrite(at: .distantPast), origin: .device), before)

        let disconnected = ActiveWearable(session: { nil }, fallbackDeviceID: { self.ringID }, identityStore: identities,
                                          ringFallbackID: { self.ringID }, strapFallbackID: { nil },
                                          ownership: { DeviceOwnershipLog() })
        let offline = HealthDeviceAttribution.fields(for: disconnected.identityForHealthWrite(), origin: .device)
        XCTAssertEqual(offline, before)
        XCTAssertEqual(HealthDeviceAttribution.fields(for: disconnected.identityForHealthWrite(timeline: .ringConn), origin: .device), offline)
        XCTAssertEqual(HealthDeviceAttribution.fields(for: disconnected.identityForHealthWrite(at: at(3)), origin: .device), offline)
    }

    // MARK: The review-224 probes, now asserting the fixed behaviour

    /// Focus 8 / S2: the ring owned the night; the wearer switched to the strap after waking. The
    /// strap's sync (which re-delivers that night) leaves the ring's night, and its Health mirror, alone.
    func testAStrapSyncAfterARingOwnedNightLeavesTheRingNightAndItsHealthMirrorUntouched() throws {
        ownership.install(DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: at(8))]))
        let store = try makeStore()
        XCTAssertEqual(try saveRingNight(store, from: at(-0.5), to: at(6.5)), .inserted)   // 420 min
        let before = try store.context.fetch(FetchDescriptor<StoredSleepSummary>())
            .map { "\($0.asleepMin) \($0.inBedStart) \($0.inBedEnd) \($0.updatedAt)" }

        let (session, _) = connect(makeStrap(), store: store)
        XCTAssertEqual(session.lastSyncResult?.interrupted, false)
        let after = try store.context.fetch(FetchDescriptor<StoredSleepSummary>())
            .map { "\($0.asleepMin) \($0.inBedStart) \($0.inBedEnd) \($0.updatedAt)" }
        XCTAssertEqual(after, before, "the ring's stored night is untouched")
        XCTAssertEqual(session.lastSyncResult?.nights.count, 0, "no strap night is handed to the Health flush")
        XCTAssertTrue(HealthKitWriter.ringOwnsNight(ringNight(from: at(-0.5), to: at(6.5)), store: store),
                      "the ring's own mirror of its night still runs")
        XCTAssertEqual(try store.pendingHealthSamples(device: strapTimeline, kinds: HelioHealthPolicy.healthMirroredKinds()), [],
                       "nothing the strap recorded before the switch is pending for Health")
        XCTAssertEqual(try store.pendingStepSamples().count, 0)
    }

    /// Focus 8 / S2: the ring counted 300 steps in an hour it owned; the strap's 300 for the same
    /// hour don't add to them.
    func testRingAndStrapStepsForARingOwnedHourCountOnce() throws {
        ownership.install(DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: at(0))]))
        let store = try makeStore()
        try store.addDailySteps(300, day: at(-0.1), windowStart: at(-1))
        let day = Calendar.current.startOfDay(for: at(-1))
        _ = connect(makeStrap(), store: store)
        let daily = try store.context.fetch(FetchDescriptor<StoredDaily>()).first { $0.day == day }
        XCTAssertEqual(daily?.steps, 300, "ring 300 + strap 300 for the same ring-owned hour is 300")
        XCTAssertEqual(try store.pendingStepSamples().map(\.delta), [300])
    }

    /// And the other way round: in an hour the strap owned, the ring's steps are refused and the
    /// strap's count.
    func testInAStrapOwnedHourOnlyTheStrapsStepsCount() throws {
        ownership.install(DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: at(-2))]))
        let store = try makeStore()
        try store.addDailySteps(300, day: at(-0.1), windowStart: at(-1))
        XCTAssertEqual(try store.pendingStepSamples().count, 0)
        _ = connect(makeStrap(), store: store)
        let day = Calendar.current.startOfDay(for: at(-1))
        XCTAssertEqual(try store.context.fetch(FetchDescriptor<StoredDaily>()).first { $0.day == day }?.steps, 300)
        XCTAssertEqual(try store.pendingStepSamples().count, 60, "the strap's minutes, one row each")
    }

    /// S2: after a switch back, the ring's catch-up of the strap's window is stored but nothing of
    /// it is pending for Health, feeds a derived value, or becomes a night.
    func testARingCatchUpForAStrapOwnedWindowIsStoredButNeverReachesHealth() throws {
        ownership.install(DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: at(-2)),
                                                       .init(family: .ringConn, since: at(8))]))
        let store = try makeStore()
        _ = try store.ingest(ringHeartRate(from: at(-3), to: at(9)), device: .ringConn)
        let stored = try store.samples(kind: .heartRate, from: .distantPast, to: .distantFuture)
        XCTAssertEqual(stored.count, 72, "the catch-up is kept in the app")

        let pending = try store.pendingHealthSamples(device: .ringConn, kinds: [.heartRate])
        XCTAssertEqual(pending.count, 12, "only the hour before the switch to the strap and the hour after the switch back")
        XCTAssertTrue(pending.allSatisfy { $0.start < at(-2) || $0.start >= at(8) })
        XCTAssertEqual(try store.ownedSamples(kind: .heartRate, from: .distantPast, to: .distantFuture), pending)

        XCTAssertEqual(try saveRingNight(store, from: at(-1), to: at(7)), .ownedByOtherDeviceNoRow,
                       "the strap owns it and stored none (review-224b N-3)")
        XCTAssertEqual(try store.context.fetch(FetchDescriptor<StoredSleepSummary>()).count, 0, "no night saved")
        XCTAssertFalse(HealthKitWriter.ringOwnsNight(ringNight(from: at(-1), to: at(7)), store: store), "and none mirrored")
    }

    /// S3: a strap sync whose flush runs after the wearer switched back to the ring names the STRAP,
    /// resolved from the row's timeline, not the current choice.
    func testAStrapFlushAfterASwitchBackToTheRingNamesTheStrap() throws {
        let log = DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: at(-2)), .init(family: .ringConn, since: at(10))])
        ownership.install(log)
        let store = try makeStore()
        let (session, _) = connect(makeStrap(), store: store)
        let result = try XCTUnwrap(session.lastSyncResult)
        let synced = try XCTUnwrap(result.identity, "the sync result carries the strap's identity")

        let identities = WearableIdentityStore(defaults)
        let ring = WearableSeamTests.FakeWearable(identity: ringIdentity())
        let active = ActiveWearable(session: { ring }, fallbackDeviceID: { self.ringID }, identityStore: identities,
                                    ringFallbackID: { self.ringID }, strapFallbackID: { self.strapID }, ownership: { log })
        active.recordIdentity(synced)                                      // what flushToHealth does first

        let strap = try XCTUnwrap(HealthDeviceAttribution.fields(for: active.identityForHealthWrite(timeline: session.timeline),
                                                                 origin: .device))
        XCTAssertEqual(strap.name, "Helio Strap")
        XCTAssertEqual(strap.manufacturer, "Amazfit")
        XCTAssertEqual(strap.firmwareVersion, "1.2.3.4")
        XCTAssertEqual(strap.localIdentifier, session.timeline.rawValue)
        XCTAssertTrue(HelioConnection.mayFlush(timeline: session.timeline, strapChosen: false, wearable: active))

        // Untagged rows (steps, the night) name the device that owned their time.
        XCTAssertEqual(HealthDeviceAttribution.fields(for: active.identityForHealthWrite(at: at(3)), origin: .device), strap)
        let ringFields = HealthDeviceAttribution.fields(for: active.identityForHealthWrite(at: at(11)), origin: .device)
        XCTAssertEqual(ringFields?.localIdentifier, SyncDeviceID.ringConn.rawValue)
        XCTAssertEqual(ringFields?.name, "RingConn Gen2")
    }

    /// S3, first-write guard: a strap that never had an identity writes nothing once it isn't chosen,
    /// rather than anonymous rows. While chosen, the guard's own rule stands (no device attached).
    func testAStrapWithoutAnIdentityWritesNothingOnceItIsNoLongerChosen() throws {
        let identities = WearableIdentityStore(defaults)
        let ring = WearableSeamTests.FakeWearable(identity: ringIdentity())
        let active = ActiveWearable(session: { ring }, fallbackDeviceID: { self.ringID }, identityStore: identities,
                                    ringFallbackID: { self.ringID }, strapFallbackID: { self.strapID },
                                    ownership: { DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: at(-2)),
                                                                             .init(family: .ringConn, since: at(10))]) })
        XCTAssertNil(active.identityForHealthWrite(timeline: strapTimeline))
        XCTAssertFalse(HelioConnection.mayFlush(timeline: strapTimeline, strapChosen: false, wearable: active))
        XCTAssertTrue(HelioConnection.mayFlush(timeline: strapTimeline, strapChosen: true, wearable: active))
        XCTAssertNotEqual(HealthDeviceAttribution.fields(for: active.identityForHealthWrite(at: at(3)), origin: .device)?.localIdentifier,
                          SyncDeviceID.ringConn.rawValue, "strap-owned time never names the ring")
    }

    /// Decision 28 (b): the strap never fetches earlier than its current ownership start, except on a
    /// strap-only install, whose first sync is the normal backfill.
    func testTheStrapsFetchIsBoundedByItsOwnershipStart() throws {
        let store = try makeStore()
        let sink = HelioStoreSink(store: store)
        ownership.install(DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: at(8))]))
        XCTAssertEqual(sink.notBefore(timeline: strapTimeline, now: oNow), at(8))
        ownership.install(.strapOwnsAllTime)
        XCTAssertEqual(sink.notBefore(timeline: strapTimeline, now: oNow), .distantPast)
        ownership.install(DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: at(-2)), .init(family: .ringConn, since: at(8))]))
        XCTAssertEqual(sink.notBefore(timeline: strapTimeline, now: oNow), oNow, "switched away: nothing older than now")
    }

    // MARK: Regression tests kept from the review-224 probes (U1, re-download)

    func testAStallInAwaitingAckReplyTripsTheWatchdogAndTheNextSyncWorks() throws {
        ownership.install(.strapOwnsAllTime)
        let store = try makeStore()
        let device = makeStrap()
        // Over the 4 MiB cap: 524,289 activity records announced → failRound → 03 09 with no 02.
        let oversized = [UInt8](repeating: 0, count: (4 << 20) + 8)
        device.fetchData[.activity] = (stamp(oMidnight - 3600), oversized)
        let (session, transport) = connect(device, store: store, autoSync: false) { $0.swallowKeepAcks = true }
        session.syncHistory(manual: true)
        transport.drain()
        XCTAssertEqual(session.phase, .syncing, "waiting in .awaitingAckReply for a 10 03 that never comes")
        XCTAssertEqual(session.fetchAcksSent, [0x09], "the over-cap round was acked keep, never 03 01")
        XCTAssertEqual(device.fetchAcks, [], "the strap never saw it (U1)")

        clock = clock.addingTimeInterval(HelioSession.syncStallTimeout - 1)
        session.tick(now: clock)
        XCTAssertEqual(session.phase, .syncing)
        clock = clock.addingTimeInterval(2)
        session.tick(now: clock)
        transport.drain()
        XCTAssertEqual(session.phase, .ready, "the watchdog ends the sync")
        XCTAssertEqual(session.lastSyncResult?.interrupted, true)
        XCTAssertNil(session.lastSyncAt, "an interrupted sync is not reported as a sync")

        // The strap answers again and the oversized round is gone: the next sync completes.
        transport.swallowKeepAcks = false
        device.fetchData[.activity] = (stamp(oMidnight - 3600), activityData())
        clock = clock.addingTimeInterval(60)
        session.syncHistory(manual: true)
        transport.drain()
        XCTAssertEqual(session.phase, .ready)
        XCTAssertEqual(session.lastSyncResult?.interrupted, false)
        XCTAssertEqual(session.lastSyncResult?.roundsFailed, 0)
        XCTAssertNotNil(session.lastSyncAt)
        XCTAssertEqual(Set(session.fetchAcksSent), [0x09])
        let hr = try store.context.fetch(FetchDescriptor<StoredSample>()).filter { $0.kindRaw == "heartRate" }
        XCTAssertEqual(hr.count, 60)
    }

    func testARedownloadAfterAHealthFlushWritesNothingTwice() throws {
        ownership.install(.strapOwnsAllTime)
        let store = try makeStore()
        let device = makeStrap()
        let (first, _) = connect(device, store: store)
        let timeline = first.timeline
        let kinds = HelioHealthPolicy.healthMirroredKinds()
        let pending = try store.pendingHealthSamples(device: timeline, kinds: kinds)
        let steps = try store.pendingStepSamples()
        XCTAssertFalse(pending.isEmpty)
        XCTAssertEqual(steps.count, 60)
        // What a successful flush does (HealthKitWriter.flushToHealth: mark after save).
        try store.markHealthWritten(pending, device: timeline)
        try store.markStepSamplesWritten(steps)

        clock = clock.addingTimeInterval(600)
        _ = connect(device, store: store)          // the strap re-delivers the same history
        XCTAssertEqual(try store.pendingHealthSamples(device: timeline, kinds: kinds).count, 0)
        XCTAssertEqual(try store.pendingStepSamples().count, 0)
    }

    // MARK: Decision 44: the strap's HRV reaches Apple Health, its backlog included

    /// The strap stored HRV all along while decision 14 kept it out of Health, and its other kinds were
    /// mirrored, so their `hk:` watermarks sit ahead of every HRV row. With `HelioHealthPolicy.writesHRV`
    /// on, the next flush offers the WHOLE backlog: the strap has no `hk:hrvSDNN` watermark, there is no
    /// lookback cutoff, and nothing already written is offered again.
    func testStrapHRVStoredWhileWithheldBackfillsInFullOnTheNextFlush() throws {
        ownership.install(.strapOwnsAllTime)
        let store = try makeStore()
        // Four made-up readings a night for 25 nights, the oldest 25 days back (inside retention).
        var hrv: [QuantitySample] = []
        for night in 0..<25 {
            for i in 0..<4 {
                let hoursBack = Double(24 * night + 2 + i)
                hrv.append(QuantitySample(kind: .hrvSDNN, start: at(-hoursBack), value: Double(40 + i)))
            }
        }
        hrv.sort { $0.start < $1.start }
        let heartRate: [QuantitySample] = (0..<10).map {
            QuantitySample(kind: .heartRate, start: at(11 + Double($0) / 60), value: 60)
        }
        _ = try store.ingest(hrv + heartRate, device: strapTimeline)

        // Every flush before the switch: the old policy's kinds were written and their watermark advanced.
        let before = try store.pendingHealthSamples(device: strapTimeline,
                                                    kinds: HelioHealthPolicy.healthMirroredKinds(writesHRV: false))
        XCTAssertEqual(before.map(\.kind), Array(repeating: .heartRate, count: 10))
        try store.markHealthWritten(before, device: strapTimeline)
        let healthCursors = try store.context.fetch(FetchDescriptor<StoredCursor>())
            .filter { $0.deviceID == strapTimeline.rawValue }
            .compactMap { SyncCursorKey.name(fromKey: $0.kindRaw, device: strapTimeline) }
            .filter { $0.hasPrefix("hk:") }
        XCTAssertEqual(healthCursors, ["hk:heartRate"], "no hk:hrvSDNN watermark for the strap")

        // The default policy: every stored HRV row, oldest first, and nothing else.
        let kinds = HelioHealthPolicy.healthMirroredKinds()
        let pending = try store.pendingHealthSamples(device: strapTimeline, kinds: kinds)
        XCTAssertEqual(pending.map(\.kind), Array(repeating: .hrvSDNN, count: 100))
        XCTAssertEqual(pending.map(\.start), hrv.map(\.start))
        XCTAssertEqual(pending.map(\.value), hrv.map(\.value))
        XCTAssertTrue(pending.allSatisfy { $0.start < heartRate[0].start }, "all older than the strap's heart-rate watermark")
        try store.markHealthWritten(pending, device: strapTimeline)
        XCTAssertEqual(try store.pendingHealthSamples(device: strapTimeline, kinds: kinds), [], "written once")
        XCTAssertTrue(try store.pendingHealthSamples().isEmpty, "the ring's timeline is untouched")
    }

    /// Decision 44: a strap HRV row is written as the ring's is, the RMSSD value in Health's SDNN type
    /// tagged `OpenCircuitHRVStatistic = "RMSSD"`, and it names the strap.
    func testAStrapHRVSampleIsWrittenTaggedRMSSDAndNamesTheStrap() throws {
        ownership.install(.strapOwnsAllTime)
        let store = try makeStore()
        let (session, _) = connect(makeStrap(), store: store)
        let synced = try XCTUnwrap(session.lastSyncResult?.identity)
        let active = ActiveWearable(session: { nil }, fallbackDeviceID: { nil }, identityStore: WearableIdentityStore(defaults),
                                    ringFallbackID: { self.ringID }, strapFallbackID: { self.strapID },
                                    ownership: { .strapOwnsAllTime })
        active.recordIdentity(synced)
        let strap = try XCTUnwrap(HealthKitWriter.wearableDevice(forTimeline: session.timeline, wearable: active))

        let reading = QuantitySample(kind: .hrvSDNN, start: at(3), value: 47)
        let sample = try XCTUnwrap(HealthKitWriter.quantitySample(reading, device: strap))
        XCTAssertEqual(sample.quantityType, HKQuantityType(.heartRateVariabilitySDNN))
        XCTAssertEqual(sample.quantity.doubleValue(for: .secondUnit(with: .milli)), 47)
        XCTAssertEqual(sample.metadata?[HealthKitWriter.hrvStatisticMetadataKey] as? String, "RMSSD")
        XCTAssertEqual(sample.device?.localIdentifier, session.timeline.rawValue)
        XCTAssertEqual(sample.device?.manufacturer, "Amazfit")
        // One statistic for every device: the tag doesn't depend on which device the row names.
        let ring = try XCTUnwrap(HealthKitWriter.wearableDevice(forTimeline: .ringConn, wearable: ringOnly()))
        XCTAssertEqual(HealthKitWriter.quantitySample(reading, device: ring)?.metadata?[HealthKitWriter.hrvStatisticMetadataKey]
                       as? String, "RMSSD")
    }

    /// Review-244 SF-2: both strap flush sites (`HelioConnection.healthFlush`, `ContentView.flushHealth`)
    /// run `HelioConnection.flushStrap`, and what it asks the writer to mirror includes HRV (decision 44).
    /// A strap flush that withholds HRV fails here. Without Health access the writer stops at its gate,
    /// after recording the request.
    func testTheStrapFlushAsksTheWriterToMirrorHRV() async throws {
        let store = try makeStore()
        let writer = HealthKitWriter()
        _ = await HelioConnection.flushStrap(writer, store: store, timeline: strapTimeline, nights: [])
        let request = try XCTUnwrap(writer.lastFlushRequest)
        XCTAssertEqual(request.device, strapTimeline)
        XCTAssertEqual(request.mirroredKinds, [.heartRate, .spo2, .respiratoryRate, .temperature, .hrvSDNN])
    }

    private func ringOnly() -> ActiveWearable {
        let ring = WearableSeamTests.FakeWearable(identity: ringIdentity())
        return ActiveWearable(session: { ring }, fallbackDeviceID: { self.ringID }, identityStore: WearableIdentityStore(defaults),
                              ringFallbackID: { self.ringID }, strapFallbackID: { nil }, ownership: { DeviceOwnershipLog() })
    }

    // MARK: Review-224b S-A: a strap chosen before the log existed

    /// From the review's probe: `device.activeChoice.v1 = helioStrap` with no log (a choice persisted
    /// before `1f3164b`). Building the choice store reconciles the two, so the chosen strap owns time
    /// from then and stores what it measures.
    func testAStrapChosenBeforeTheLogExistedOwnsTimeFromTheNextLaunch() throws {
        defaults.set(ActiveDeviceChoice.helioStrap.rawValue, forKey: ActiveDeviceChoiceStore.key)
        let log = DeviceOwnershipStore(defaults: defaults)
        let choice = ActiveDeviceChoiceStore(defaults: defaults, ownership: log, neverHadRing: { false }, now: at(-2))
        XCTAssertTrue(choice.isHelio)
        XCTAssertEqual(log.log.entries, [.init(family: .zeppOS, since: at(-2))])
        XCTAssertEqual(DeviceOwnershipStore.persisted(defaults), log.log, "persisted, not only in memory")
        XCTAssertEqual(choice.ownershipLog, log.log)

        ownership.install(log.log)
        let store = try makeStore()
        let (session, _) = connect(makeStrap(), store: store)
        XCTAssertEqual(session.lastSyncResult?.interrupted, false)
        let strapRows = try store.context.fetch(FetchDescriptor<StoredSample>()).filter { $0.deviceID == strapTimeline.rawValue }
        XCTAssertFalse(strapRows.isEmpty, "the chosen strap stores what it measured while chosen")

        // Reconciled once: the next launch appends nothing.
        _ = ActiveDeviceChoiceStore(defaults: defaults, ownership: DeviceOwnershipStore(defaults: defaults),
                                    neverHadRing: { false }, now: at(5))
        XCTAssertEqual(DeviceOwnershipStore.persisted(defaults).entries, [.init(family: .zeppOS, since: at(-2))])
    }

    func testTheReconciliationUsesTheFirstEntryRule() throws {
        defaults.set(ActiveDeviceChoice.helioStrap.rawValue, forKey: ActiveDeviceChoiceStore.key)
        _ = ActiveDeviceChoiceStore(defaults: defaults, ownership: DeviceOwnershipStore(defaults: defaults),
                                    neverHadRing: { true }, now: at(-2))
        XCTAssertEqual(DeviceOwnershipStore.persisted(defaults).entries, [.init(family: .zeppOS, since: .distantPast)],
                       "an install that never had a ring backfills as a strap-only user")
    }

    func testTheRingChosenReconcilesNothing() throws {
        var neverHadRingAsked = false
        _ = ActiveDeviceChoiceStore(defaults: defaults, ownership: DeviceOwnershipStore(defaults: defaults),
                                    neverHadRing: { neverHadRingAsked = true; return true }, now: at(-2))
        defaults.set(ActiveDeviceChoice.ringConn.rawValue, forKey: ActiveDeviceChoiceStore.key)
        _ = ActiveDeviceChoiceStore(defaults: defaults, ownership: DeviceOwnershipStore(defaults: defaults),
                                    neverHadRing: { neverHadRingAsked = true; return true }, now: at(-2))
        XCTAssertTrue(DeviceOwnershipStore.persisted(defaults).isEmpty, "a ring-only install records nothing")
        XCTAssertFalse(neverHadRingAsked, "and doesn't even look at the store")
    }

    // MARK: Review-224b B-1 / decision 28b: step rows lie wholly in their device's time

    /// From the review's probe: back to the ring at 08:05. The ring's first reading at 08:07 credits
    /// its 08:00 bucket (120 steps). The row is clamped to 08:05, delta kept: wholly ring time, named
    /// the ring, given distance, and clear of the strap's 08:00–08:04 minutes.
    func testARingBucketSpanningASwitchBackIsStoredWhollyInRingTime() throws {
        let switchBack = at(8 + 5.0 / 60)
        let log = DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: at(-2)), .init(family: .ringConn, since: switchBack)])
        ownership.install(log)
        let store = try makeStore()
        let strapMinutes = (0..<5).map { m -> QuantitySample in
            let t = at(8 + Double(m) / 60)
            return QuantitySample(kind: .steps, start: t, end: t.addingTimeInterval(60), value: 10)
        }
        XCTAssertEqual(try store.ingestHelioStepMinutes(strapMinutes, device: strapTimeline, now: oNow), 5)
        try store.addDailySteps(120, day: at(8 + 7.0 / 60), windowStart: at(8))

        let rows = try store.pendingStepSamples()
        let ringRow = try XCTUnwrap(rows.first { $0.delta == 120 })
        let strapRows = rows.filter { $0.delta == 10 }
        XCTAssertEqual(ringRow.start, switchBack, "clamped to the ring's ownership start")
        XCTAssertEqual(ringRow.end, at(8 + 7.0 / 60))
        XCTAssertEqual(strapRows.count, 5)
        XCTAssertTrue(strapRows.allSatisfy { $0.end <= ringRow.start }, "no overlap with the strap's minutes")
        XCTAssertEqual(try store.todaySteps(day: at(8)), 170, "the delta is kept")

        // Named the ring (untagged rows name the owner at their start) and given distance.
        XCTAssertEqual(log.owner(at: ringRow.start), .ringConn)
        let active = ActiveWearable(session: { nil }, fallbackDeviceID: { nil }, identityStore: WearableIdentityStore(defaults),
                                    ringFallbackID: { self.ringID }, strapFallbackID: { self.strapID }, ownership: { log })
        active.recordIdentity(ringIdentity())
        XCTAssertEqual(HealthDeviceAttribution.fields(for: active.identityForHealthWrite(at: ringRow.start), origin: .device)?.localIdentifier,
                       SyncDeviceID.ringConn.rawValue)
        XCTAssertEqual(HealthKitWriter.distanceRows(rows, ownership: log).map(\.delta), [120],
                       "distance from the ring's row only")
        // The day's distance sample starts at midnight, which the strap owned: it still names the ring.
        XCTAssertEqual(log.owner(at: Calendar.current.startOfDay(for: ringRow.end)), .zeppOS)
        XCTAssertEqual(HealthKitWriter.wearableDevice(forTimeline: HealthKitWriter.distanceTimeline, wearable: active)?.localIdentifier,
                       SyncDeviceID.ringConn.rawValue)
    }

    /// The mirror (28b for the strap): the minute a ring→strap switch lands in counts for the strap,
    /// clamped to the switch; a minute that ends after a switch away is the ring's, not the strap's.
    func testAStrapMinuteSpanningASwitchIsClampedToTheStrapsTime() throws {
        let toStrap = at(-2 + 30.0 / 3600), backToRing = at(-1 + 30.0 / 3600)
        ownership.install(DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: toStrap), .init(family: .ringConn, since: backToRing)]))
        let store = try makeStore()
        let minutes = [at(-2), at(-2 + 1.0 / 60), at(-1)].map {
            QuantitySample(kind: .steps, start: $0, end: $0.addingTimeInterval(60), value: 10)
        }
        XCTAssertEqual(try store.ingestHelioStepMinutes(minutes, device: strapTimeline, now: oNow), 2)
        let rows = try store.pendingStepSamples().sorted { $0.start < $1.start }
        XCTAssertEqual(rows.map(\.start), [toStrap, at(-2 + 1.0 / 60)], "the spanning minute starts at the switch")
        XCTAssertEqual(rows.map(\.delta), [10, 10])
    }

    // MARK: Review-224b S-C / decision 28a: the device you went to bed with keeps the night

    private func saveNight(_ store: LocalStore, _ device: SyncDeviceID, _ from: Double, _ to: Double) throws -> SleepPersistOutcome {
        let segments = ringNight(from: at(from), to: at(to))
        var extras = LocalStore.SleepNightExtras()
        extras.hypnogram = segments
        return try store.saveSleepSummary(SleepStaging.summary(segments),
                                          night: SleepNightKey.night(inBedStart: at(from), inBedEnd: at(to)),
                                          inBedStart: at(from), inBedEnd: at(to), sleepOnset: at(from), sleepWake: at(to),
                                          extras: extras, device: device)
    }

    /// Saves `ring` and `strap` nights in both orders under `log`; each order must end with exactly one
    /// stored night, the expected one, and the device that lost must not be allowed to mirror.
    private func assertOneKeptNight(_ log: DeviceOwnershipLog, ring: (Double, Double), strap: (Double, Double),
                                    ringFirst keptRingFirst: SyncDeviceID, strapFirst keptStrapFirst: SyncDeviceID,
                                    file: StaticString = #filePath, line: UInt = #line) throws {
        ownership.install(log)
        for ringFirst in [true, false] {
            let store = try makeStore()
            let order: [(SyncDeviceID, (Double, Double))] = ringFirst
                ? [(.ringConn, ring), (strapTimeline, strap)] : [(strapTimeline, strap), (.ringConn, ring)]
            let outcomes = try order.map { try saveNight(store, $0.0, $0.1.0, $0.1.1) }
            let expected = ringFirst ? keptRingFirst : keptStrapFirst
            let window = expected == .ringConn ? ring : strap
            let rows = try store.context.fetch(FetchDescriptor<StoredSleepSummary>())
            let label = ringFirst ? "ring first" : "strap first"
            XCTAssertEqual(rows.count, 1, "\(label): exactly one kept night", file: file, line: line)
            XCTAssertEqual(rows.first?.inBedStart, at(window.0), "\(label): the kept night is the \(expected.rawValue)'s", file: file, line: line)
            XCTAssertEqual(rows.first?.inBedEnd, at(window.1), "\(label): never merged", file: file, line: line)
            XCTAssertEqual(outcomes.filter(\.wroteRow).count, 1, "\(label): \(outcomes)", file: file, line: line)
            // Health: only the keeper may mirror, and the loser's mirror delete never reaches the kept night.
            let ringKeeps = HealthKitWriter.ringOwnsNight(ringNight(from: at(ring.0), to: at(ring.1)), store: store)
            XCTAssertEqual(ringKeeps, expected == .ringConn, "\(label): ring mirror", file: file, line: line)
            let strapFamily: DeviceOwnershipLog.Family = .zeppOS
            let loser: DeviceOwnershipLog.Family = expected == .ringConn ? strapFamily : .ringConn
            XCTAssertFalse(store.nightKeeping(loser, inBedStart: at(expected == .ringConn ? strap.0 : ring.0),
                                              inBedEnd: at(expected == .ringConn ? strap.1 : ring.1)).keep,
                           "\(label): the other device's night may not be mirrored", file: file, line: line)
            XCTAssertEqual(store.otherDevicesNightWindows(loser, overlapping: at(-6), to: at(12)),
                           [DateInterval(start: at(window.0), end: at(window.1))],
                           "\(label): excluded from the loser's union delete", file: file, line: line)
        }
    }

    func testSwitchedBeforeBedTheStrapKeepsTheNight() throws {
        try assertOneKeptNight(DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: at(-2))]),
                               ring: (-1, 7), strap: (-0.5, 6.5), ringFirst: strapTimeline, strapFirst: strapTimeline)
    }

    /// The review's "neither" probe: switch at 03:00; each device's own midpoint pointed at the other.
    func testASwitchMidSleepLeavesTheNightWithTheDeviceYouWentToBedWith() throws {
        try assertOneKeptNight(DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: at(3))]),
                               ring: (-1, 7.5), strap: (-0.5, 6), ringFirst: .ringConn, strapFirst: .ringConn)
    }

    /// The review's "both" probe: the strap's fuller night must never replace the ring's.
    func testAStrapNightNeverReplacesTheRingsNightAfterAMidSleepSwitch() throws {
        try assertOneKeptNight(DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: at(3))]),
                               ring: (-0.5, 6), strap: (-1, 7.5), ringFirst: .ringConn, strapFirst: .ringConn)
    }

    /// A switch between the two devices' in-bed starts: each window says "mine", so the first stored
    /// wins and the other never replaces it.
    func testASwitchBetweenTheTwoBedtimesKeepsWhicheverSyncedFirst() throws {
        try assertOneKeptNight(DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: at(-0.75))]),
                               ring: (-1, 7), strap: (-0.5, 7), ringFirst: .ringConn, strapFirst: strapTimeline)
    }

    func testTwoSwitchesInOneNightStillKeepOneNight() throws {
        try assertOneKeptNight(DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: at(1)),
                                                            .init(family: .ringConn, since: at(4))]),
                               ring: (-1, 7), strap: (1.2, 3.8), ringFirst: .ringConn, strapFirst: strapTimeline)
    }

    /// Ring-only: the verdict never refuses and never queries.
    func testNightKeepingIsANoOpWithAnEmptyLog() throws {
        ownership.install(DeviceOwnershipLog())
        let store = try makeStore()
        XCTAssertEqual(try saveNight(store, .ringConn, -1, 7), .inserted)
        XCTAssertTrue(store.nightKeeping(.ringConn, inBedStart: at(-1), inBedEnd: at(7)).keep)
        XCTAssertEqual(store.otherDevicesNightWindows(.ringConn, overlapping: at(-6), to: at(12)), [])
    }

    // MARK: Review-224b N-3: an owned night with no stored row is a gap, not a keep

    func testTheRingsStagingOfAStrapNightSaysWhetherTheStrapStoredOne() throws {
        ownership.install(DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: at(-2)), .init(family: .ringConn, since: at(8))]))
        let store = try makeStore()
        let noRow = try saveNight(store, .ringConn, -1, 7)
        XCTAssertEqual(noRow, .ownedByOtherDeviceNoRow, "the strap stored no night: nothing backs this one")
        XCTAssertTrue(noRow.isSilentLoss, "so the Sleep card shows its unsaved-night notice")
        XCTAssertTrue(SleepCardView.unsavedNightCopy(noRow).contains("the strap’s night"))
        XCTAssertFalse(SleepCardView.unsavedNightCopy(noRow).contains("Sync again"), "no promise a retry can't keep")

        XCTAssertEqual(try saveNight(store, strapTimeline, -0.5, 6.5), .inserted)
        let kept = try saveNight(store, .ringConn, -1, 7)
        XCTAssertEqual(kept, .ownedByOtherDevice, "the strap's night is stored: a deliberate keep")
        XCTAssertFalse(kept.isSilentLoss)
    }

    // MARK: Review-224c S-1 / decision 28c: only an overnight strap sleep is a night

    /// Hours on the LOCAL day of `oNow`: the overnight gate judges local time, as it does the ring's.
    private func localHour(_ h: Double) -> Date { Calendar.current.startOfDay(for: oNow).addingTimeInterval(h * 3600) }

    /// A strap sleep session record between two local hours (minute fields count from the previous
    /// local midnight, `ZeppSleepSession.absolute`).
    private func localSession(_ from: Double, _ to: Double, stages: [(Double, Double, UInt8)],
                              midnight reference: Date? = nil) -> [UInt8] {
        var r = [UInt8](repeating: 0, count: ZeppSleepSession.recordLength)
        func put(_ bytes: [UInt8], at offset: Int) { for (i, b) in bytes.enumerated() { r[offset + i] = b } }
        func minute(_ h: Double) -> UInt16 { UInt16((h + 24) * 60) }
        let midnight = UInt32((reference ?? localHour(0)).timeIntervalSince1970)
        put(le32(midnight), at: 0x000)
        put(le32(midnight), at: 0x004)
        r[0x008] = 1
        r[0x009] = 1
        put(le16(minute(from)), at: 0x00A)
        put(le16(minute(to)), at: 0x00C)
        r[0x016] = 81
        r[0x054] = UInt8(stages.count)
        for (i, stage) in stages.enumerated() {
            // §6.6 (decision 70e): a stage's end minute is inclusive, so a stage ending at `end` is written as `end − 1`.
            put(le16(minute(stage.0)) + le16(minute(stage.1) - 1) + [stage.2], at: 0x056 + 5 * i)
        }
        return r
    }

    /// From review-224c's probe, through the strap's real path: ring→strap at 05:00, mid-sleep (the
    /// ring went to bed with the night, 28a). The strap syncs a 13:00–14:00 daytime session on the
    /// same night key. Back to the ring at 18:00: the ring's 23:00–07:00 night is stored and mirrored.
    func testAStrapDaytimeSessionNeverTakesTheRingsNightKey() throws {
        ownership.install(DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: localHour(5))]))
        let store = try makeStore()
        let device = makeStrap()
        device.fetchData[.sleepSession] = (stamp(oMidnight), localSession(13, 14, stages: [(13, 14, 0x04)]))
        clock = localHour(16)
        let (session, _) = connect(device, store: store)
        XCTAssertEqual(session.lastSyncResult?.interrupted, false)
        XCTAssertEqual(session.lastSyncResult?.nights.count, 0, "a daytime session is not a night")
        XCTAssertEqual(try store.context.fetch(FetchDescriptor<StoredSleepSummary>()).count, 0, "and takes no night key")

        ownership.install(DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: localHour(5)),
                                                       .init(family: .ringConn, since: localHour(18))]))
        XCTAssertEqual(try saveRingNight(store, from: localHour(-1), to: localHour(7)), .inserted,
                       "the night the wearer went to bed with is stored")
        XCTAssertTrue(HealthKitWriter.ringOwnsNight(ringNight(from: localHour(-1), to: localHour(7)), store: store),
                      "and mirrored to Health")
    }

    /// The gate changes nothing for an overnight strap night: stored with the same window and minutes.
    func testAnOvernightStrapNightStillStoresExactlyAsBefore() throws {
        ownership.install(.strapOwnsAllTime)
        let store = try makeStore()
        let device = makeStrap()
        device.fetchData[.sleepSession] = (stamp(oMidnight), localSession(-1, 7, stages: [(-1, 1, 0x04), (1, 2, 0x05), (2, 3, 0x08), (3, 7, 0x04)]))
        clock = localHour(12)
        let (session, _) = connect(device, store: store)
        XCTAssertEqual(session.lastSyncResult?.nights.map(\.window), [DateInterval(start: localHour(-1), end: localHour(7))])
        let rows = try store.context.fetch(FetchDescriptor<StoredSleepSummary>())
        XCTAssertEqual(rows.map { "\($0.asleepMin) light \($0.lightMin) deep \($0.deepMin) rem \($0.remMin)" },
                       ["480 light 360 deep 60 rem 60"])
        XCTAssertEqual(rows.first?.inBedStart, localHour(-1))
        XCTAssertEqual(rows.first?.inBedEnd, localHour(7))
    }

    // MARK: Review-224c S-3: the Sleep card after a switch back

    /// The strap keeps the night (390 min); after the switch back the ring stages a fuller reading of
    /// it (540 min) and gets `.ownedByOtherDevice`. The card shows the strap's stored row, the one Edit
    /// targets, not the ring's reading.
    func testTheSleepCardShowsTheStrapsKeptNightNotTheRingsLargerStaging() throws {
        ownership.install(DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: at(-2)), .init(family: .ringConn, since: at(8))]))
        let store = try makeStore()
        XCTAssertEqual(try saveNight(store, strapTimeline, -0.5, 6), .inserted)
        let ringStaging = ringNight(from: at(-1.5), to: at(7.5))
        let outcome = try saveNight(store, .ringConn, -1.5, 7.5)
        XCTAssertEqual(outcome, .ownedByOtherDevice)
        let row = try XCTUnwrap(store.context.fetch(FetchDescriptor<StoredSleepSummary>()).first)
        XCTAssertEqual(SleepCardView.selectNight(liveSegments: ringStaging, stored: row)?.stageSource, .live,
                       "unfiltered, the fuller ring staging would win the card")

        let shown = SleepCardView.selectNight(liveSegments: SleepCardView.liveSegments(ringStaging, outcome: outcome), stored: row)
        XCTAssertEqual(shown?.stageSource, .stored)
        XCTAssertEqual(shown?.summary.minutes.asleep, 390, "the strap's kept night")
        XCTAssertEqual(shown?.inBedStart, at(-0.5))
        XCTAssertEqual(shown?.nightKey, row.night, "the row Edit targets is the row on screen")
    }

    /// The strap owns the ring's latest night and stored none: no ring stages as the night, and the
    /// notice says why.
    func testANightTheStrapOwnsWithNoRowShowsTheNoticeNotTheRingsStages() {
        let staged = ringNight(from: at(-1), to: at(7))
        XCTAssertEqual(SleepCardView.liveSegments(staged, outcome: .ownedByOtherDeviceNoRow), [])
        XCTAssertNil(SleepCardView.selectNight(liveSegments: SleepCardView.liveSegments(staged, outcome: .ownedByOtherDeviceNoRow),
                                               stored: nil))
        let copy = SleepCardView.unsavedNightCopy(.ownedByOtherDeviceNoRow)
        XCTAssertTrue(copy.contains("the strap’s night") && copy.contains("no strap night is stored"))
    }

    /// Ring-only: no save ever returns an ownership outcome on an empty log, so the card's live
    /// staging passes through untouched for every outcome it can get.
    func testARingOnlyInstallNeverGetsAnOwnershipOutcomeAndTheCardIsUnchanged() throws {
        ownership.install(DeviceOwnershipLog())
        let store = try makeStore()
        let shapes: [(Double, Double)] = [(-1, 7), (-1, 7), (-0.5, 6), (-1.5, 7.5), (23, 31), (13, 15), (46, 55)]
        let outcomes = try shapes.map { try saveNight(store, .ringConn, $0.0, $0.1) }
        XCTAssertFalse(outcomes.contains(.ownedByOtherDevice), "\(outcomes)")
        XCTAssertFalse(outcomes.contains(.ownedByOtherDeviceNoRow), "\(outcomes)")
        let staged = ringNight(from: at(-1), to: at(7))
        for outcome in [nil] + SleepPersistOutcome.allCases.map(Optional.some)
        where outcome != .ownedByOtherDevice && outcome != .ownedByOtherDeviceNoRow {
            XCTAssertEqual(SleepCardView.liveSegments(staged, outcome: outcome), staged, "\(String(describing: outcome))")
        }
    }

    // MARK: Review-224d S-1 / decision 28d: a strap sleep takes a night key only if it could be that night

    /// One strap sync of `spans` (local hours of `oNow`'s day, one session each) through the production
    /// path, under `log`. Returns the sync's night windows.
    @discardableResult
    private func strapSync(_ spans: [(Double, Double)], midnight: Date? = nil, now: Date, log: DeviceOwnershipLog,
                           store: LocalStore) throws -> [DateInterval] {
        ownership.install(log)
        let device = makeStrap()
        let reference = midnight ?? localHour(0)
        device.fetchData[.sleepSession] = (stamp(reference.timeIntervalSince1970 - 86_400),
                                           spans.flatMap { localSession($0.0, $0.1, stages: [($0.0, $0.1, 0x04)], midnight: reference) })
        clock = now
        let (session, _) = connect(device, store: store)
        XCTAssertEqual(session.lastSyncResult?.interrupted, false)
        return session.lastSyncResult?.nights.map(\.window) ?? []
    }

    private func nightRows(_ store: LocalStore) throws -> [String] {
        try store.context.fetch(FetchDescriptor<StoredSleepSummary>(sortBy: [SortDescriptor(\.inBedStart)])).map {
            "\(($0.inBedStart.timeIntervalSince(localHour(0))) / 3600)…\(($0.inBedEnd.timeIntervalSince(localHour(0))) / 3600) asleep=\($0.asleepMin)"
        }
    }

    /// From review-224d's probe: ring→strap at 05:00, mid-sleep (the ring went to bed with the night);
    /// the strap syncs a 20:00–22:30 evening doze the overnight gate accepts (midpoint 21:15). Back to the
    /// ring at 23:15: the ring's 23:00–07:00 night is stored and mirrored, and the doze took no key.
    func testAnEveningStrapDozeNeverTakesTheRingsNightKey() throws {
        let store = try makeStore()
        let nights = try strapSync([(20, 22.5)], now: localHour(23),
                                   log: DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: localHour(5))]), store: store)
        XCTAssertEqual(nights, [], "an evening doze is never a night")
        XCTAssertEqual(try nightRows(store), [])
        ownership.install(DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: localHour(5)),
                                                       .init(family: .ringConn, since: localHour(23.25))]))
        XCTAssertEqual(try saveRingNight(store, from: localHour(-1), to: localHour(7)), .inserted)
        XCTAssertTrue(HealthKitWriter.ringOwnsNight(ringNight(from: localHour(-1), to: localHour(7)), store: store))
    }

    /// The morning variant: a switch at 07:15 after the ring's night, then the strap's 07:30–10:00
    /// back-to-sleep (a legal night by 28c and 28d, and on the same key). The two don't overlap, so the
    /// longer one that ends in the wake window, the ring's 23:00–07:00, is the night, in either order.
    func testAMorningStrapSleepNeverMakesTheRingsLongerNightUnkeepable() throws {
        let strapTime = DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: localHour(7.25))])
        let backToRing = DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: localHour(7.25)),
                                                      .init(family: .ringConn, since: localHour(12))])
        // Strap first (the review's order): its sleep is stored, then the ring's night replaces it.
        let store = try makeStore()
        XCTAssertEqual(try strapSync([(7.5, 10)], now: localHour(11), log: strapTime, store: store).count, 1)
        ownership.install(backToRing)
        XCTAssertTrue(try saveRingNight(store, from: localHour(-1), to: localHour(7)).wroteRow)
        XCTAssertEqual(try nightRows(store), ["-1.0…7.0 asleep=480"], "one row, the ring's night")
        XCTAssertTrue(HealthKitWriter.ringOwnsNight(ringNight(from: localHour(-1), to: localHour(7)), store: store))
        XCTAssertEqual(store.nightKeeping(.zeppOS, inBedStart: localHour(7.5), inBedEnd: localHour(10)).keep, false,
                       "and the strap's re-sync of its shorter sleep never takes the key back")

        // Ring first: the strap's shorter sleep on the same key is skipped.
        let other = try makeStore()
        ownership.install(strapTime)
        XCTAssertEqual(try saveRingNight(other, from: localHour(-1), to: localHour(7)), .inserted)
        XCTAssertEqual(try strapSync([(7.5, 10)], now: localHour(11), log: strapTime, store: other), [])
        XCTAssertEqual(try nightRows(other), ["-1.0…7.0 asleep=480"])
    }

    /// From review-224d's `evening-then-night` probe, strap only: an evening doze and the night in one
    /// sync, more than 60 min apart. The doze doesn't end in a wake window, so only the night is stored.
    /// (The probe's exact shape, a 60-minute gap, is one night under 28f; see the stitching test.)
    func testAnEveningDozeBeforeTheNightIsNotStoredAsItsOwnNight() throws {
        let store = try makeStore()
        let nights = try strapSync([(-4, -2), (-0.5, 7)], now: localHour(9), log: .strapOwnsAllTime, store: store)
        XCTAssertEqual(nights, [DateInterval(start: localHour(-0.5), end: localHour(7))])
        XCTAssertEqual(try nightRows(store), ["-0.5…7.0 asleep=450"])
    }

    /// Decision 28d is only reached with a non-empty log: on an empty log the keyed-row rule never runs.
    func testTheKeyedRowRuleIsANoOpWithAnEmptyLog() throws {
        ownership.install(DeviceOwnershipLog())
        let store = try makeStore()
        let outcomes = try [(7.5, 10.0), (-1.0, 7.0), (20.0, 22.5)].map { try saveNight(store, .ringConn, $0.0, $0.1) }
        XCTAssertFalse(outcomes.contains(.ownedByOtherDevice) || outcomes.contains(.ownedByOtherDeviceNoRow))
        XCTAssertTrue(store.nightKeeping(.ringConn, inBedStart: at(-1), inBedEnd: at(7)).keep)
    }

    // MARK: Review-224d U-1: Edit only on a night the ring owns

    func testEditIsOfferedOnlyOnANightTheRingOwns() throws {
        let log = DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: at(-2)), .init(family: .ringConn, since: at(8))])
        ownership.install(log)
        let store = try makeStore()
        XCTAssertEqual(try saveNight(store, strapTimeline, -0.5, 6.5), .inserted)
        XCTAssertEqual(try saveNight(store, .ringConn, 22, 31), .inserted)   // the next night, the ring's
        let rows = try store.context.fetch(FetchDescriptor<StoredSleepSummary>(sortBy: [SortDescriptor(\.inBedStart)]))
        XCTAssertEqual(rows.count, 2)
        XCTAssertFalse(SleepCardView.ringMayEdit(rows[0], log: log), "the strap's kept night: no ring Edit over it")
        XCTAssertTrue(SleepCardView.ringMayEdit(rows[1], log: log), "the ring's own night stays editable")
        XCTAssertTrue(SleepCardView.ringMayEdit(rows[0], log: DeviceOwnershipLog()), "ring-only: always editable, as before")
    }

    // MARK: Decision 30: the strap's live heart rate works like the ring's Measure

    func testTheStrapsMeasureStartsStopsRestartsAndStopsItselfAfterTheRingsBudget() throws {
        ownership.install(.strapOwnsAllTime)
        let (session, transport) = connect(makeStrap(), store: nil, autoSync: false)
        defer { withExtendedLifetime(transport) {} }   // the session holds its transport weakly
        let live = StrapLiveHeartRate(session: session)
        XCTAssertTrue(live.canMeasure, "authenticated, with the heart-rate endpoint: the control shows")
        XCTAssertFalse(live.measuring)
        XCTAssertFalse(live.disabled)

        session.received(.heartRateMeasurement, [0x00, 61])   // an earlier reading
        live.toggle()
        XCTAssertTrue(live.measuring)
        XCTAssertNil(live.liveHR, "a new measurement shows only its own readings")
        session.received(.heartRateMeasurement, [0x00, 72])
        XCTAssertEqual(live.liveHR, 72)

        live.toggle()
        XCTAssertFalse(live.measuring, "stop")
        XCTAssertNil(live.liveHR)
        live.toggle()
        XCTAssertTrue(live.measuring, "and restart")
        // A reading, so only the 90 s budget can end this run (the 30 s no-reading stop has its
        // own tests in HelioSessionTests).
        session.received(.heartRateMeasurement, [0x00, 70])

        XCTAssertEqual(StrapLiveHeartRate.duration, 90, "the ring's heart-rate Measure budget")
        clock = clock.addingTimeInterval(StrapLiveHeartRate.duration - 1)
        session.tick(now: clock)
        XCTAssertTrue(live.measuring)
        clock = clock.addingTimeInterval(2)
        session.tick(now: clock)
        XCTAssertFalse(live.measuring, "stops by itself, as the live card says")
    }

    func testAKeylessStrapHasNoMeasureControl() throws {
        let transport = OwnershipTransport(device: makeStrap())
        let session = HelioSession(transport: transport, identityID: strapID, key: nil, keyStore: OwnershipKeys(),
                                   sink: nil, findState: HelioFindState(), clock: { oNow },
                                   autoTick: false, autoSyncOnConnect: false)
        transport.session = session
        session.start()
        transport.drain()
        XCTAssertEqual(session.phase, .keyless)
        XCTAssertFalse(StrapLiveHeartRate(session: session).canMeasure, "nothing to start without the key")
    }

    // MARK: Review-224d S-2 / decision 28e: judged in the zone it was recorded in

    /// From review-224d's probe: a night recorded 23:00–07:00 in New York, first synced after flying.
    /// It is judged in New York's zone (the strap's own local-midnight reference), so every flight
    /// stores it, Berlin and Tokyo included (the phone's zone would put its midpoint at 09:00 or later).
    func testANightIsJudgedInTheZoneItWasRecordedIn() throws {
        let saved = NSTimeZone.default
        defer { NSTimeZone.default = saved }
        var newYork = Calendar(identifier: .gregorian)
        newYork.timeZone = TimeZone(identifier: "America/New_York")!
        let sep20 = newYork.date(from: DateComponents(year: 2026, month: 9, day: 20))!
        for zone in ["America/New_York", "America/Los_Angeles", "Europe/London", "Europe/Berlin", "Asia/Tokyo"] {
            NSTimeZone.default = TimeZone(identifier: zone)!
            let store = try makeStore()
            let nights = try strapSync([(-1, 7)], midnight: sep20, now: sep20.addingTimeInterval(14 * 3600),
                                       log: .strapOwnsAllTime, store: store)
            XCTAssertEqual(nights, [DateInterval(start: sep20.addingTimeInterval(-3600), end: sep20.addingTimeInterval(7 * 3600))],
                           "synced in \(zone)")
            XCTAssertEqual(try store.context.fetch(FetchDescriptor<StoredSleepSummary>()).map(\.asleepMin), [480], zone)
        }
    }

    // MARK: Review-224d S-3 / decision 28f: one night is one row

    /// From review-224d's probe: the strap reports one night as 23:00–03:00 and 03:30–07:00. Stitched,
    /// it is one row with both halves (450 asleep minutes), and the 30-minute gap stays a gap.
    func testANightReportedAsTwoSessionsIsOneRowWithBothHalves() throws {
        let store = try makeStore()
        let nights = try strapSync([(-1, 3), (3.5, 7)], now: localHour(9), log: .strapOwnsAllTime, store: store)
        XCTAssertEqual(nights, [DateInterval(start: localHour(-1), end: localHour(7))])
        let rows = try store.context.fetch(FetchDescriptor<StoredSleepSummary>())
        XCTAssertEqual(rows.map(\.asleepMin), [450])
        let segments = SleepHypnogramCodec.decode(try XCTUnwrap(rows.first).hypnogramData)
        XCTAssertEqual(segments.map(\.start), [localHour(-1), localHour(-1), localHour(3.5), localHour(3.5)], "both halves, as reported")
        XCTAssertEqual(segments.map(\.end), [localHour(3), localHour(3), localHour(7), localHour(7)], "the gap stays a gap")
    }

    /// The `evening-then-night` probe's exact shape, a doze ending 60 minutes before the night: within
    /// 28f's gap, so it is part of the night (one row, 20:00–07:00), never a night of its own.
    func testADozeAnHourBeforeTheNightIsPartOfIt() throws {
        let store = try makeStore()
        let nights = try strapSync([(-4, -1.5), (-0.5, 7)], now: localHour(9), log: .strapOwnsAllTime, store: store)
        XCTAssertEqual(nights, [DateInterval(start: localHour(-4), end: localHour(7))])
        XCTAssertEqual(try nightRows(store), ["-4.0…7.0 asleep=600"])
    }
}

// MARK: - Review-224e S-1: 28f stitches only the strap's own sleeps (fixed in #225)

extension DeviceOwnershipAppTests {
    /// One strap sync of whole-asleep sessions between local hours, through the production path; the
    /// night segments handed to Health.
    private func syncSessions(_ spans: [(Double, Double)], now: Date, log: DeviceOwnershipLog, store: LocalStore,
                              breadcrumbs: HelioBreadcrumbs? = nil) -> [[SleepSegment]] {
        ownership.install(log)
        let device = makeStrap()
        let reference = localHour(0)
        device.fetchData[.sleepSession] = (stamp(reference.timeIntervalSince1970 - 86_400),
                                           spans.flatMap { localSession($0.0, $0.1, stages: [($0.0, $0.1, 0x04)], midnight: reference) })
        clock = now
        let (session, _) = connect(device, store: store, breadcrumbs: breadcrumbs)
        return session.lastSyncResult?.nights.map(\.segments) ?? []
    }

    /// Review-224e's probe (`testProbe224eStitchAcrossASwitchDropsTheStrapsNight`), as the regression
    /// test. Ring → strap at 22:15; the strap delivers a 21:00–22:30 doze and its 23:30–07:00 night,
    /// 60 min apart. Stitching first made one 21:00–07:00 night that began in ring time, so the strap
    /// skipped it and the ring couldn't keep it either. Each sleep is now judged on its own window first:
    /// the doze is the ring's, the night is the strap's, and the night is stored and handed to Health.
    func testAStrapNightAfterASwitchIsNotStitchedToThePreSwitchDoze() throws {
        let store = try makeStore()
        let log = DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: localHour(-1.75))])
        let health = syncSessions([(-3, -1.5), (-0.5, 7)], now: localHour(9), log: log, store: store)
        let rows = try store.context.fetch(FetchDescriptor<StoredSleepSummary>())
        XCTAssertEqual(rows.map(\.asleepMin), [450], "the strap's own night (23:30–07:00) is stored")
        XCTAssertEqual(rows.first?.inBedStart, localHour(-0.5))
        XCTAssertEqual(rows.first?.inBedEnd, localHour(7))
        XCTAssertEqual(health.count, 1, "and handed to Health")
        XCTAssertEqual(health.first?.first?.start, localHour(-0.5))
        XCTAssertEqual(health.first?.last?.end, localHour(7))
    }

    /// No switch: the strap owns both sleeps, 60 min apart, and they are still one night (28f).
    func testWithoutASwitchTheStrapsOwnSleepsAnHourApartAreStillOneNight() throws {
        let store = try makeStore()
        let health = syncSessions([(-1, 3), (4, 7)], now: localHour(10), log: .strapOwnsAllTime, store: store)
        let rows = try store.context.fetch(FetchDescriptor<StoredSleepSummary>())
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.asleepMin, 420)
        XCTAssertEqual(rows.first?.inBedStart, localHour(-1))
        XCTAssertEqual(rows.first?.inBedEnd, localHour(7))
        XCTAssertEqual(health.count, 1)
    }

    /// Decision 71b (#278), superseding review-224e S-2's split for this shape: a sleep 61 min from the
    /// rest of its night, both overnight sleeps of one night key, is joined to it. One row with both
    /// halves (240 + 179 asleep minutes), no nap, and no kept-out breadcrumb.
    func testASleepOverAnHourFromItsNightJoinsItWhenBothAreOvernight() throws {
        let store = try makeStore()
        let observability = ObservabilityStore(defaults)
        let breadcrumbs = HelioBreadcrumbs(observability: observability, defaults: defaults, clock: { [unowned self] in self.clock })
        _ = syncSessions([(-1, 3), (3 + 61.0 / 60, 7)], now: localHour(10), log: .strapOwnsAllTime, store: store,
                         breadcrumbs: breadcrumbs)
        let rows = try store.context.fetch(FetchDescriptor<StoredSleepSummary>())
        XCTAssertEqual(rows.map(\.asleepMin), [419], "one night with both halves (decision 71b)")
        let naps = try store.context.fetch(FetchDescriptor<StoredNap>())
        XCTAssertEqual(naps.map(\.start), [], "no nap")
        XCTAssertEqual(naps.map(\.end), [])
        let lines = observability.metricRecords().filter { $0.source == HelioBreadcrumbs.source }.map(\.detail)
        XCTAssertEqual(lines, [])
    }
}

// MARK: - Decision 71 (#278): overnight sleeps of one night join; every other sleep keeps the 60-min rule

extension DeviceOwnershipAppTests {
    private func storedNaps(_ store: LocalStore) throws -> [DateInterval] {
        try store.context.fetch(FetchDescriptor<StoredNap>(sortBy: [SortDescriptor(\.start)])).map { DateInterval(start: $0.start, end: $0.end) }
    }

    /// 71c: around a night with a three-hour awakening (23:30–02:00, 05:00–07:00, one night), an evening
    /// doze ending before midnight (20:30–22:00, 90 min before the night) and an afternoon sleep
    /// (13:00–14:00) are naps exactly as before; neither part of the night is one.
    func testAnEveningDozeAndAnAfternoonSleepStayNapsBesideAJoinedNight() throws {
        let store = try makeStore()
        _ = syncSessions([(-3.5, -2), (-0.5, 2), (5, 7), (13, 14)], now: localHour(16), log: .strapOwnsAllTime, store: store)
        XCTAssertEqual(try nightRows(store), ["-0.5…7.0 asleep=270"])
        XCTAssertEqual(try storedNaps(store), [DateInterval(start: localHour(-3.5), end: localHour(-2)),
                                               DateInterval(start: localHour(13), end: localHour(14))])
    }

    /// 71c: a sleep after the night whose midpoint is at or after 09:00 (07:30–11:00) is no overnight
    /// sleep, so it is not joined, and once settled it is a nap, as before.
    func testALateMorningSleepAfterTheNightIsStillANap() throws {
        let store = try makeStore()
        _ = syncSessions([(-1, 5), (7.5, 11)], now: localHour(12.5), log: .strapOwnsAllTime, store: store)
        XCTAssertEqual(try nightRows(store), ["-1.0…5.0 asleep=360"])
        XCTAssertEqual(try storedNaps(store), [DateInterval(start: localHour(7.5), end: localHour(11))])
    }

    /// Review-224e S-2 where decision 71 doesn't reach: two overnight sleeps of one key whose join would
    /// be longer than the longest night (15:00–03:00 and 05:00–11:30). The longer keeps the night, the
    /// other is a nap, and the breadcrumb says so, as before.
    func testOvernightSleepsTooLongToJoinStillSplitIntoANightAndANap() throws {
        let store = try makeStore()
        let observability = ObservabilityStore(defaults)
        let breadcrumbs = HelioBreadcrumbs(observability: observability, defaults: defaults, clock: { [unowned self] in self.clock })
        _ = syncSessions([(-9, 3), (5, 11.5)], now: localHour(13), log: .strapOwnsAllTime, store: store, breadcrumbs: breadcrumbs)
        XCTAssertEqual(try nightRows(store), ["-9.0…3.0 asleep=720"])
        XCTAssertEqual(try storedNaps(store), [DateInterval(start: localHour(5), end: localHour(11.5))])
        let lines = observability.metricRecords().filter { $0.source == HelioBreadcrumbs.source }.map(\.detail)
        XCTAssertEqual(lines, ["a strap sleep was kept out of its night (over 60 min from the night's longer part); stored as a nap (#231)"])
    }
}

// MARK: - #231: naps from the strap (ZEPP_PROTOCOL.md §21.5)

extension DeviceOwnershipAppTests {
    private func napRows(_ store: LocalStore) throws -> [String] {
        try store.context.fetch(FetchDescriptor<StoredNap>(sortBy: [SortDescriptor(\.start)])).map {
            "\($0.start.timeIntervalSince(localHour(0)) / 3600)…\($0.end.timeIntervalSince(localHour(0)) / 3600) asleep=\($0.asleepMin)"
        }
    }

    /// An afternoon nap on a strap-only install: stored like the ring's naps, with the strap's stages, and
    /// offered to Apple Health. The night is stored exactly as before.
    func testAStrapAfternoonNapIsStoredBesideTheNight() throws {
        let store = try makeStore()
        ownership.install(.strapOwnsAllTime)
        let device = makeStrap()
        device.fetchData[.sleepSession] = (stamp(localHour(0).timeIntervalSince1970 - 86_400),
                                           localSession(-1, 7, stages: [(-1, 7, 0x04)])
                                           + localSession(14, 15, stages: [(14, 14.5, 0x04), (14.5, 15, 0x05)]))
        clock = localHour(17)
        let (session, _) = connect(device, store: store)
        XCTAssertEqual(session.lastSyncResult?.nights.map(\.window), [DateInterval(start: localHour(-1), end: localHour(7))],
                       "only the night is a night")
        XCTAssertEqual(try nightRows(store), ["-1.0…7.0 asleep=480"])
        XCTAssertEqual(try napRows(store), ["14.0…15.0 asleep=60"])
        let nap = try XCTUnwrap(try store.context.fetch(FetchDescriptor<StoredNap>()).first)
        XCTAssertEqual(nap.stagedSegments?.map(\.stage), [.inBed, .asleepCore, .asleepDeep], "the strap's own stages")
        XCTAssertFalse(nap.isManuallyAdded || nap.isManuallyEdited)
        XCTAssertEqual(try store.pendingNaps().map(\.start), [localHour(14)], "offered to Apple Health")
        XCTAssertEqual(try store.naps(on: localHour(14)).map(\.start), [localHour(14)], "the Sleep card's nap list")

        // Named the strap: the nap's Health write names the device that owned its start, as the strap's
        // nights do.
        let synced = try XCTUnwrap(session.lastSyncResult?.identity)
        let active = ActiveWearable(session: { nil }, fallbackDeviceID: { nil }, identityStore: WearableIdentityStore(defaults),
                                    ringFallbackID: { self.ringID }, strapFallbackID: { self.strapID },
                                    ownership: { .strapOwnsAllTime })
        active.recordIdentity(synced)
        let named = try XCTUnwrap(HealthKitWriter.wearableDevice(ownerAt: nap.start, wearable: active))
        XCTAssertEqual(named.localIdentifier, session.timeline.rawValue)
        XCTAssertEqual(named.manufacturer, "Amazfit")

        // A re-sync re-delivers both sessions: still one nap, one night.
        _ = connect(device, store: store)
        XCTAssertEqual(try napRows(store), ["14.0…15.0 asleep=60"])
        XCTAssertEqual(try nightRows(store), ["-1.0…7.0 asleep=480"])
    }

    /// The evening doze: 20:00–22:00, then the night from 23:30 (90 min apart). The night is stored
    /// exactly as before and the doze, which never takes the night's key, is a nap.
    func testAnEveningDozeIsANapAndTheNightIsStillTheNight() throws {
        let store = try makeStore()
        let nights = try strapSync([(-4, -2), (-0.5, 7)], now: localHour(9), log: .strapOwnsAllTime, store: store)
        XCTAssertEqual(nights, [DateInterval(start: localHour(-0.5), end: localHour(7))])
        XCTAssertEqual(try nightRows(store), ["-0.5…7.0 asleep=450"])
        XCTAssertEqual(try napRows(store), ["-4.0…-2.0 asleep=120"])
    }

    /// Synced soon after a nap: under an hour since it ended, it isn't judged yet (a session starting
    /// within the hour would still stitch it into a longer sleep). An hour after, it is a nap.
    func testASleepIsNotANapUntilAnHourAfterItEnded() throws {
        let store = try makeStore()
        _ = try strapSync([(-1, 7), (13, 14)], now: localHour(14.5), log: .strapOwnsAllTime, store: store)
        XCTAssertEqual(try napRows(store), [])
        XCTAssertEqual(try nightRows(store), ["-1.0…7.0 asleep=480"])
        _ = try strapSync([(-1, 7), (13, 14)], now: localHour(15), log: .strapOwnsAllTime, store: store)
        XCTAssertEqual(try napRows(store), ["13.0…14.0 asleep=60"])
    }

    /// §21.5 step 4: a sleep under 20 minutes is no nap; one arriving is logged in the breadcrumbs.
    func testASleepUnderTwentyMinutesIsNoNapAndIsLogged() throws {
        let store = try makeStore()
        let observability = ObservabilityStore(defaults)
        let breadcrumbs = HelioBreadcrumbs(observability: observability, defaults: defaults, clock: { [unowned self] in self.clock })
        _ = syncSessions([(-1, 7), (13, 13.25)], now: localHour(16), log: .strapOwnsAllTime, store: store,
                         breadcrumbs: breadcrumbs)
        XCTAssertEqual(try napRows(store), [])
        let lines = observability.metricRecords().filter { $0.source == HelioBreadcrumbs.source }.map(\.detail)
        XCTAssertEqual(lines, ["the strap sent a sleep under 20 min; not a nap (§21.5: Amazfit doesn't record these)"])
    }

    /// Sleeping in after a morning switch: the ring kept 23:00–07:00; the wearer switched to the strap at
    /// 07:15 and slept again 08:30–10:30. In either sync order the ring keeps its night and the strap's
    /// sleep-in is a nap.
    func testSleepingInAfterAMorningSwitchIsANapAndTheRingKeepsItsNight() throws {
        let strapTime = DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: localHour(7.25))])

        // The ring's night first.
        let store = try makeStore()
        ownership.install(strapTime)
        XCTAssertEqual(try saveRingNight(store, from: localHour(-1), to: localHour(7)), .inserted)
        XCTAssertEqual(try strapSync([(8.5, 10.5)], now: localHour(12), log: strapTime, store: store), [])
        XCTAssertEqual(try nightRows(store), ["-1.0…7.0 asleep=480"], "the ring keeps its night")
        XCTAssertEqual(try napRows(store), ["8.5…10.5 asleep=120"])

        // The strap first: its nap never stops the ring's night from being kept.
        let other = try makeStore()
        XCTAssertEqual(try strapSync([(8.5, 10.5)], now: localHour(12), log: strapTime, store: other), [])
        XCTAssertEqual(try napRows(other), ["8.5…10.5 asleep=120"])
        ownership.install(strapTime)
        XCTAssertEqual(try saveRingNight(other, from: localHour(-1), to: localHour(7)), .inserted)
        XCTAssertTrue(HealthKitWriter.ringOwnsNight(ringNight(from: localHour(-1), to: localHour(7)), store: other))
        XCTAssertEqual(try nightRows(other), ["-1.0…7.0 asleep=480"])
        XCTAssertEqual(try napRows(other), ["8.5…10.5 asleep=120"], "and the nap, which doesn't overlap it, stays")
    }

    /// Back to sleep within the hour of the ring's night (07:30–10:00 after 23:00–07:00): part of the
    /// main sleep (§21.5 step 3), so no nap, and still no strap night on the ring's key.
    func testBackToSleepWithinTheHourOfTheRingsNightIsNoNap() throws {
        let strapTime = DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: localHour(7.25))])
        let store = try makeStore()
        ownership.install(strapTime)
        XCTAssertEqual(try saveRingNight(store, from: localHour(-1), to: localHour(7)), .inserted)
        XCTAssertEqual(try strapSync([(7.5, 10)], now: localHour(12), log: strapTime, store: store), [])
        XCTAssertEqual(try nightRows(store), ["-1.0…7.0 asleep=480"])
        XCTAssertEqual(try napRows(store), [])
    }

    /// Decision 28 for naps: a strap nap is the strap's only in the strap's time, and the ring's nap
    /// detection still stores nothing there.
    func testTheRingStoresNoNapInTheStrapsTimeAndTheStrapNoneInTheRings() throws {
        let store = try makeStore()
        ownership.install(.strapOwnsAllTime)
        try store.saveNap(start: localHour(14), end: localHour(15), asleepMin: 60, isLongNap: false)
        XCTAssertEqual(try napRows(store), [], "the ring's detection in the strap's time")
        ownership.install(DeviceOwnershipLog())
        try store.saveNap(start: localHour(14), end: localHour(15), asleepMin: 60, isLongNap: false, family: .zeppOS)
        XCTAssertEqual(try napRows(store), [], "the strap's nap in the ring's time")
    }
}

// MARK: - The strap's HRV backfill boundary (review-244 P1–P3; all synthetic)

extension DeviceOwnershipAppTests {

    /// From review-244 P1: the backfill reaches back exactly to the raw-sample retention and no further.
    func testStrapHRVBackfillStopsAtTheRetentionPrune() throws {
        ownership.install(.strapOwnsAllTime)
        let store = try makeStore()
        let old = QuantitySample(kind: .hrvSDNN, start: at(-24 * 35), value: 38)
        let kept = QuantitySample(kind: .hrvSDNN, start: at(-24 * 25), value: 44)
        _ = try store.ingest([old, kept], device: strapTimeline)
        try store.pruneExpiredSamples(now: at(12))
        let pending = try store.pendingHealthSamples(device: strapTimeline, kinds: HelioHealthPolicy.healthMirroredKinds())
        XCTAssertEqual(pending, [kept], "the 25-day row backfills; the 35-day row was pruned before the flag flipped")
    }

    /// From review-244 P2: the ring wrote HRV for weeks (its `hk:hrvSDNN` watermark is NEWER than every strap
    /// row). The strap's backlog must still be offered in full: the watermark is per device.
    func testRingHRVWatermarkDoesNotHideTheStrapBacklog() throws {
        ownership.install(.strapOwnsAllTime)
        let store = try makeStore()
        let strapRows = (0..<5).map { QuantitySample(kind: .hrvSDNN, start: at(-24 * Double(20 - $0)), value: 40 + Double($0)) }
        _ = try store.ingest(strapRows, device: strapTimeline)
        let ringRow = QuantitySample(kind: .hrvSDNN, start: at(11), value: 55)
        _ = try store.ingest([ringRow], device: .ringConn)
        try store.markHealthWritten([ringRow], device: .ringConn)
        let pending = try store.pendingHealthSamples(device: strapTimeline, kinds: HelioHealthPolicy.healthMirroredKinds())
        XCTAssertEqual(pending, strapRows)
    }

    /// From review-244 P3: decision 28 still bounds the backfill. Strap rows from time the ring owned (before the
    /// switch) stay in the app; rows after the switch backfill.
    func testStrapHRVBackfillHonoursTheOwnershipSwitch() throws {
        let switchAt = at(-24 * 10)
        ownership.install(DeviceOwnershipLog(entries: [.init(family: .ringConn, since: .distantPast),
                                                       .init(family: .zeppOS, since: switchAt)]))
        let store = try makeStore()
        let before = QuantitySample(kind: .hrvSDNN, start: at(-24 * 15), value: 41)
        let after = QuantitySample(kind: .hrvSDNN, start: at(-24 * 5), value: 46)
        _ = try store.ingest([before, after], device: strapTimeline)
        let pending = try store.pendingHealthSamples(device: strapTimeline, kinds: HelioHealthPolicy.healthMirroredKinds())
        XCTAssertEqual(pending, [after])
    }
}

// MARK: - Decision 72 (#278): the sleep round's counts-only line

extension DeviceOwnershipAppTests {
    /// One strap sync through the production path with the session's sync-finished callback wired to the breadcrumbs as
    /// `HelioConnection` does. `spans` are sleep sessions in local hours; `sleepMinutes` is a run
    /// of kind-sleep activity minutes from a local hour. The "sleep round" lines it left.
    private func sleepRoundLines(spans: [(Double, Double)]?, sleepMinutes: (from: Double, count: Int)? = nil,
                                 now: Date, store: LocalStore) async -> [String] {
        ownership.install(.strapOwnsAllTime)
        let observability = ObservabilityStore(defaults)
        let breadcrumbs = HelioBreadcrumbs(observability: observability, defaults: defaults, clock: { [unowned self] in self.clock })
        let device = makeStrap()
        let reference = localHour(0)
        if let spans {
            device.fetchData[.sleepSession] = (stamp(reference.timeIntervalSince1970 - 86_400),
                                               spans.flatMap { localSession($0.0, $0.1, stages: [($0.0, $0.1, 0x04)], midnight: reference) })
        } else {
            device.fetchData[.sleepSession] = nil
        }
        if let sleepMinutes {
            device.fetchData[.activity] = (stamp(localHour(sleepMinutes.from).timeIntervalSince1970),
                                           (0..<sleepMinutes.count).flatMap { _ in [0x78, 0x08, 0, 55, 0, 0, 0, 0] as [UInt8] })
        }
        clock = now
        let transport = OwnershipTransport(device: device)
        let keys = OwnershipKeys()
        let session = HelioSession(transport: transport, identityID: strapID, key: keys.load(), keyStore: keys,
                                   sink: HelioStoreSink(store: store), findState: HelioFindState(),
                                   onSyncFinished: { result, _ in
                                       if let summary = result.sleepRound { breadcrumbs.strapSleepRound(summary) }
                                   },
                                   clock: { [unowned self] in self.clock }, autoTick: false, autoSyncOnConnect: true)
        transport.session = session
        session.start()
        transport.drain()
        XCTAssertEqual(session.lastSyncResult?.interrupted, false)
        for _ in 0..<5 { await Task.yield() }   // the sync-finished callback runs in a task
        return observability.metricRecords().filter { $0.source == HelioBreadcrumbs.source }.map(\.detail)
    }

    func testASyncThatJoinsTwoOvernightSessionsLeavesOneCountsLineSayingBothArrived() async throws {
        let store = try makeStore()
        let lines = await sleepRoundLines(spans: [(-1, 3), (5, 7)], now: localHour(10), store: store)
        XCTAssertEqual(lines, ["sleep round: records=2 staged=2 nights=1 (joined 2) outcomes: inserted=1 updated=0 keptFuller=0 "
            + "ownedByOther=0 keyCollision=0 manualEdit=0 keptOut58b=0 other=0; naps: stored=0 unsettled=0 tooShort=0; "
            + "endsAfterNewestNight=0; activity sleep min outside sessions (24 h)=0"])
    }

    func testASingleSessionWithSleepActivityAfterItShowsNoSecondRecordButTheStrapThinkingItAsleep() async throws {
        let store = try makeStore()
        let lines = await sleepRoundLines(spans: [(-1, 3)], sleepMinutes: (from: 5, count: 90), now: localHour(10), store: store)
        XCTAssertEqual(lines, ["sleep round: records=1 staged=1 nights=1 (joined 0) outcomes: inserted=1 updated=0 keptFuller=0 "
            + "ownedByOther=0 keyCollision=0 manualEdit=0 keptOut58b=0 other=0; naps: stored=0 unsettled=0 tooShort=0; "
            + "endsAfterNewestNight=0; activity sleep min outside sessions (24 h)=90"])
    }

    func testSleepActivityInsideAStagedSessionIsNotCountedAsOutsideIt() async throws {
        let store = try makeStore()
        let lines = await sleepRoundLines(spans: [(-1, 3)], sleepMinutes: (from: 1, count: 60), now: localHour(10), store: store)
        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(lines[0].hasSuffix("activity sleep min outside sessions (24 h)=0"), lines[0])
    }

    func testASyncWithNoSleepRoundLeavesNoSleepLine() async throws {
        let store = try makeStore()
        let lines = await sleepRoundLines(spans: nil, sleepMinutes: (from: 5, count: 90), now: localHour(10), store: store)
        XCTAssertEqual(lines, [])
    }

    func testTheSleepRoundLineHoldsNoClockTimeAndNoSampleValue() async throws {
        let store = try makeStore()
        let lines = await sleepRoundLines(spans: [(-1, 3), (5, 7)], sleepMinutes: (from: 8, count: 30), now: localHour(10), store: store)
        let line = try XCTUnwrap(lines.first)
        XCTAssertNil(line.range(of: #"\d{1,2}:\d{2}"#, options: .regularExpression), "no clock time: \(line)")
        // Every number is a count: with them blanked, what is left is fixed wording, so no heart rate,
        // stage, score or timestamp can ride along.
        let skeleton = line.replacingOccurrences(of: #"\d+"#, with: "N", options: .regularExpression)
        XCTAssertEqual(skeleton, "sleep round: records=N staged=N nights=N (joined N) outcomes: inserted=N updated=N keptFuller=N "
            + "ownedByOther=N keyCollision=N manualEdit=N keptOutNb=N other=N; naps: stored=N unsettled=N tooShort=N; "
            + "endsAfterNewestNight=N; activity sleep min outside sessions (N h)=N")
    }

    /// 72c: its own key, at most 4 lines per 12 h window and one per 10 minutes, so a day of re-syncs
    /// can't take more than a quarter of the sync lines' budget, and link lines are a separate budget.
    func testSleepRoundLinesAreBudgetedAndNeverCrowdOutLinkLines() {
        var now = localHour(8)
        let observability = ObservabilityStore(defaults)
        let breadcrumbs = HelioBreadcrumbs(observability: observability, defaults: defaults, clock: { now })
        for _ in 0..<10 {
            breadcrumbs.strapSleepRound(StrapSleepRoundSummary())
            now = now.addingTimeInterval(11 * 60)
        }
        for _ in 0..<HelioBreadcrumbBudget.Kind.link.linesPerWindow {
            breadcrumbs.bluetoothOff(standingConnectArmed: true)
            now = now.addingTimeInterval(11 * 60)
        }
        let lines = observability.metricRecords().filter { $0.source == HelioBreadcrumbs.source }.map(\.detail)
        XCTAssertEqual(lines.filter { $0.hasPrefix("sleep round:") }.count, 4)
        XCTAssertEqual(lines.filter { $0.hasPrefix("Bluetooth off") }.count, HelioBreadcrumbBudget.Kind.link.linesPerWindow)
    }
}
