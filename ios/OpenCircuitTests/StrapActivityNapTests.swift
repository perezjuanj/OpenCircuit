import SwiftData
import XCTest
import OpenCircuitKit
import ZeppKit
@testable import OpenCircuit

// Decision 76 (#327): a daytime nap the strap marks only in its activity minutes (kind `0x78`, no `0x48`
// record) is stored as a strap nap. Every sync here goes through the production path (`HelioSession` →
// `HelioStoreSink`) against the fake strap. Every key, id, minute and time is synthetic and rounded.

// MARK: - Fixtures

private let nMidnight: TimeInterval = 1_789_862_400          // 2026-09-20T00:00:00Z
private let nNow = Date(timeIntervalSince1970: nMidnight + 12 * 3600)
private let nKeyHex = "00112233445566778899aabbccddeeff"
/// Local hour `h` of the test day (fixed zone, `inFixedZone`); negative is the evening before.
private func hour(_ h: Double) -> Date { Calendar.current.startOfDay(for: nNow).addingTimeInterval(h * 3600) }
private func span(_ from: Double, _ to: Double) -> DateInterval { DateInterval(start: hour(from), end: hour(to)) }

private func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xff), UInt8(v >> 8)] }
private func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * UInt32($0))) & 0xff) } }
private func stamp(_ t: TimeInterval) -> [UInt8] {
    ZeppFetchTimestamp.encode(Date(timeIntervalSince1970: t), timeZone: TimeZone(identifier: "UTC")!)
}

private let light: UInt8 = 0x04
private let asleepKind = ZeppActivityMinute.kindSleep, upKind: UInt8 = 0x01

/// One strap sleep session record over local hours of `hour(0)`'s day (minute fields count from the
/// previous local midnight, `ZeppSleepSession.absolute`).
private func sessionRecord(_ stages: [(Double, Double, UInt8)]) -> [UInt8] {
    var r = [UInt8](repeating: 0, count: ZeppSleepSession.recordLength)
    func put(_ bytes: [UInt8], at offset: Int) { for (i, b) in bytes.enumerated() { r[offset + i] = b } }
    func minute(_ h: Double) -> UInt16 { UInt16(((h + 24) * 60).rounded()) }
    let midnight = UInt32(hour(0).timeIntervalSince1970)
    put(le32(midnight), at: 0x000)
    put(le32(midnight), at: 0x004)
    r[0x008] = 1
    r[0x009] = 1
    put(le16(minute(stages.first!.0)), at: 0x00A)
    put(le16(minute(stages.last!.1)), at: 0x00C)
    r[0x016] = 81
    r[0x054] = UInt8(stages.count)
    for (i, stage) in stages.enumerated() { put(le16(minute(stage.0)) + le16(minute(stage.1) - 1) + [stage.2], at: 0x056 + 5 * i) }
    return r
}

/// Last night's record, 23:00–07:00.
private let lastNight: [(Double, Double, UInt8)] = [(-1, 7, light)]

/// Contiguous activity minutes from local hour `from` until `until`: kind sleep over `asleep`, an
/// ordinary kind everywhere else.
private func minutes(asleep: [(Double, Double)], from: Double, until: Double) -> [(Double, Double, UInt8)] {
    var out: [(Double, Double, UInt8)] = []
    var t = from
    for s in asleep.sorted(by: { $0.0 < $1.0 }) where s.0 < until && s.1 > t {
        if s.0 > t { out.append((t, s.0, upKind)) }
        out.append((max(s.0, t), min(s.1, until), asleepKind))
        t = min(s.1, until)
    }
    if t < until { out.append((t, until, upKind)) }
    return out
}

private let services: [(endpoint: UInt16, flag: UInt8)] = [
    (0x0000, 0), (0x000A, 1), (0x000F, 0), (0x001A, 1), (0x001D, 0), (0x0029, 0), (0x0043, 0), (0x0047, 0), (0x004B, 0),
    (0x0082, 0),
]
private let deviceInfoReply: [UInt8] = [0x02, 0x01, 0x0c, 0, 0, 0, 0, 0, 0, 0]
    + Array("9.9.9.9".utf8) + [0] + Array("1.2.3.4".utf8) + [0]

@MainActor
private final class Transport: HelioTransport {
    let device: FakeZeppDevice
    weak var session: HelioSession?
    var available = Set(ZeppCharacteristic.allCases).subtracting([.firmwareRevision, .currentTime])
    var maxWriteLength = 244
    private var inbox: [(ZeppCharacteristic, [UInt8]?, Bool)] = []

    init(device: FakeZeppDevice) { self.device = device }
    func has(_ c: ZeppCharacteristic) -> Bool { available.contains(c) }
    func canNotify(_ c: ZeppCharacteristic) -> Bool {
        has(c) && ![ZeppCharacteristic.hardwareRevision, .firmwareRevision, .currentTime].contains(c)
    }
    func write(_ write: ZeppWrite) {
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
private final class Keys: HelioKeyStoring {
    var isRejected = false
    func load() -> ZeppAuthKey? { HelioKeyText.parse(nKeyHex) }
    func save(pasted text: String) throws -> Bool { true }
    func forget() {}
    func markRejected() { isRejected = true }
}

// MARK: - Tests

@MainActor
final class StrapActivityNapTests: XCTestCase {
    private var containers: [ModelContainer] = []
    private var clock = nNow
    private let ownership = OwnershipOverride()
    private let strapID = "5B1E4C2A-0000-4000-8000-00000000D076"
    private var observabilitySuite = ""
    private var observability = ObservabilityStore()

    override func setUp() {
        super.setUp()
        UserDefaults.standard.removeObject(forKey: LocalStore.prunedNapHealthSpansKey)
        observabilitySuite = "StrapActivityNapTests.observability.\(UUID().uuidString)"
        observability = ObservabilityStore(UserDefaults(suiteName: observabilitySuite)!)
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: LocalStore.prunedNapHealthSpansKey)
        UserDefaults().removePersistentDomain(forName: observabilitySuite)
        ownership.restore()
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

    private var timeline: SyncDeviceID { SyncDeviceID.timeline(for: .zeppOS(model: ""), identityID: strapID) }

    /// Runs `body` with local times in a fixed zone (New York), and clears the mirror records it may leave.
    private func inFixedZone(_ body: () throws -> Void) throws {
        let saved = NSTimeZone.default
        NSTimeZone.default = TimeZone(identifier: "America/New_York")!
        let nights = (-2...2).map { hour(Double($0) * 24) }
        func clear() {
            for night in nights {
                UserDefaults.standard.removeObject(forKey: "sleep.mirror.night.\(Calendar.current.startOfDay(for: night).timeIntervalSince1970)")
            }
        }
        clear()
        defer {
            clear()
            NSTimeZone.default = saved
        }
        try body()
    }

    /// One strap sync at local hour `now` delivering each of `sessions` as a session record and the
    /// activity minutes `activity`, through the production path. The sync's result.
    /// Decision 77 (merge of #330), a lead-in-free fixture: an "up" minute carries 30 steps (the wearer
    /// is up and moving), so the night's in-bed lead-in, which ends at a minute with 10 steps or more,
    /// never reaches past the last up minute before the record. `noHeartRateBefore`: minutes before that
    /// local hour carry the strap's "no reading" heart-rate byte (a record that starts inside a doze).
    @discardableResult
    private func sync(_ sessions: [[(Double, Double, UInt8)]] = [lastNight], activity: [(Double, Double, UInt8)],
                      at now: Double, store: LocalStore, noHeartRateBefore: Double? = nil,
                      noHeartRate: (Double, Double)? = nil) throws -> HelioSyncResult {
        clock = hour(now)
        let device = FakeZeppDevice(authKey: ZeppHex.bytes(nKeyHex)!, privateKey: Array(UInt8(0x81)...UInt8(0x98)),
                                    random: Array(UInt8(0xf0)...UInt8(0xff)), writeLength: 244)
        device.services = services
        device.deviceInfoReply = deviceInfoReply
        device.dataPacketLength = 200
        device.fetchData = [.sleepSession: (stamp(hour(0).timeIntervalSince1970 - 86_400), sessions.flatMap(sessionRecord))]
        if let first = activity.first {
            let bytes = activity.flatMap { span in
                (0..<Int(((span.1 - span.0) * 60).rounded())).flatMap { i -> [UInt8] in
                    let h = span.0 + Double(i) / 60
                    let worn = (noHeartRateBefore.map { h >= $0 - 1e-9 } ?? true)
                        && (noHeartRate.map { !(h >= $0.0 - 1e-9 && h < $0.1 - 1e-9) } ?? true)
                    return [span.2, 0x08, span.2 == upKind ? 30 : 0, worn ? 55 : 0, 0, 0, 0, 0]
                }
            }
            device.fetchData[.activity] = (stamp(hour(first.0).timeIntervalSince1970), bytes)
        }
        let transport = Transport(device: device)
        let keys = Keys()
        let helio = HelioSession(transport: transport, identityID: strapID, key: keys.load(), keyStore: keys,
                                 sink: HelioStoreSink(store: store, observability: observability), findState: HelioFindState(),
                                 clock: { [unowned self] in self.clock }, autoTick: false, autoSyncOnConnect: true)
        transport.session = helio
        helio.start()
        transport.drain()
        let result = try XCTUnwrap(helio.lastSyncResult)
        XCTAssertEqual(result.interrupted, false)
        return result
    }

    /// Last night (record and its sleep minutes from 23:00) and the day's sleep minutes `asleep`, up to `until`.
    private func day(asleep: [(Double, Double)], until: Double, from: Double = -1) -> [(Double, Double, UInt8)] {
        minutes(asleep: [(-1, 7)].filter { $0.1 > from } + asleep, from: from, until: until)
    }

    private func napRows(_ store: LocalStore) throws -> [StoredNap] {
        try store.context.fetch(FetchDescriptor<StoredNap>(sortBy: [SortDescriptor(\.start)]))
    }

    private func napWindows(_ store: LocalStore) throws -> [DateInterval] {
        try napRows(store).map { DateInterval(start: $0.start, end: $0.end) }
    }

    private func nightWindows(_ store: LocalStore) throws -> [DateInterval] {
        try store.context.fetch(FetchDescriptor<StoredSleepSummary>(sortBy: [SortDescriptor(\.inBedStart)]))
            .map { DateInterval(start: $0.inBedStart, end: $0.inBedEnd) }
    }

    private func pendingNapWindows(_ store: LocalStore) throws -> [DateInterval] {
        try store.pendingNaps().map { DateInterval(start: $0.start, end: $0.end) }
    }

    // MARK: 76b/76c: a standalone daytime block is a nap

    /// A daytime block of 30, 45, 90 or 150 min, hours after the night: one nap row, the strap's, with
    /// one `.inBed` over the block and its minutes as generic sleep; it reaches the nap flush; later
    /// syncs that re-derive it leave that one row exactly as it is and store nothing again.
    func testADaytimeBlockAwayFromTheNightIsOneNapThatReachesTheFlushOnce() throws {
        for minutesLong in [30.0, 45, 90, 150] {
            try inFixedZone {
                let label = "\(Int(minutesLong)) min"
                ownership.install(.strapOwnsAllTime)
                let store = try makeStore()
                let nap = span(13, 13 + minutesLong / 60)
                let end = 13 + minutesLong / 60
                let first = try sync(activity: day(asleep: [(13, end)], until: end + 1.5), at: end + 1.5, store: store)
                XCTAssertEqual(try nightWindows(store), [span(-1, 7)], label)
                XCTAssertEqual(try napWindows(store), [nap], label)
                let row = try XCTUnwrap(try napRows(store).first)
                XCTAssertEqual(row.asleepMin, Int(minutesLong), label)
                XCTAssertFalse(row.isLongNap, label)
                XCTAssertEqual(row.stagedSegments?.map(\.stage), [.inBed, HelioSleepSelection.activityBlockStage], label)
                XCTAssertEqual(row.stagedSegments?.map { DateInterval(start: $0.start, end: $0.end) }, [nap, nap], label)
                XCTAssertEqual(try pendingNapWindows(store), [nap], "\(label): offered to the nap flush")
                XCTAssertEqual(first.sleepRound?.activityBlocksAlone, 1, label)
                XCTAssertEqual(first.sleepRound?.napsFromBlocks, 1, label)
                let firstUpdate = row.updatedAt
                try store.markNapWritten(start: nap.start)

                for later in [end + 2.5, end + 5] {
                    let again = try sync(activity: day(asleep: [(13, end)], until: later), at: later, store: store)
                    XCTAssertEqual(try napWindows(store), [nap], "\(label): one row")
                    XCTAssertEqual(try pendingNapWindows(store), [], "\(label): written once")
                    XCTAssertEqual(again.sleepRound?.napsFromBlocks, 0, "\(label): nothing stored again")
                    XCTAssertEqual(try napRows(store).first?.updatedAt, firstUpdate, "\(label): the row is left as it is")
                }
            }
        }
    }

    /// Decision 76c: an awake gap of up to 5 min inside the block stays a gap (no segment), inside the
    /// one `.inBed` envelope; the sleep minutes on either side are counted, the gap isn't.
    func testAShortAwakeGapInsideTheBlockStaysAGapInTheNap() throws {
        try inFixedZone {
            ownership.install(.strapOwnsAllTime)
            let store = try makeStore()
            try sync(activity: day(asleep: [(13, 13 + 40.0 / 60), (13 + 44.0 / 60, 14.5)], until: 16), at: 16, store: store)
            let row = try XCTUnwrap(try napRows(store).first)
            XCTAssertEqual(try napWindows(store), [span(13, 14.5)])
            XCTAssertEqual(row.stagedSegments?.map { DateInterval(start: $0.start, end: $0.end) },
                           [span(13, 14.5), span(13, 13 + 40.0 / 60), span(13 + 44.0 / 60, 14.5)])
            XCTAssertEqual(row.asleepMin, 40 + 46)
        }
    }

    /// The owner's day (decision 76's evidence): last night's record and a daytime block of sleep
    /// minutes. On master the line read `naps: stored=0`; now the nap is stored and said so.
    func testAnOwnerShapedDayStoresItsDaytimeNapAndSaysSo() throws {
        try inFixedZone {
            ownership.install(.strapOwnsAllTime)
            let store = try makeStore()
            let result = try sync(activity: day(asleep: [(14, 14.75)], until: 17), at: 17, store: store)
            XCTAssertEqual(try napWindows(store), [span(14, 14.75)])
            let line = try XCTUnwrap(result.sleepRound?.text)
            XCTAssertTrue(line.contains("naps: stored=1 unsettled=0 tooShort=0 napsFromBlocks=1; "), line)
            XCTAssertTrue(line.hasSuffix("; activity blocks: joined=0 alone=1"), line)
            XCTAssertNil(line.range(of: #"\d{1,2}:\d{2}"#, options: .regularExpression), line)
        }
    }

    // MARK: 76b: what is no nap

    /// Under 20 minutes of sleep minutes is no block, so no nap and nothing counted.
    func testABlockUnderTwentyMinutesIsNoNap() throws {
        try inFixedZone {
            ownership.install(.strapOwnsAllTime)
            let store = try makeStore()
            let result = try sync(activity: day(asleep: [(13, 13.25)], until: 15), at: 15, store: store)
            XCTAssertEqual(try napWindows(store), [])
            XCTAssertEqual(result.sleepRound?.activityBlocksAlone, 0)
        }
    }

    /// Decision 73d, then the nap's own settle: a block still going on is not used; one that ended less
    /// than an hour ago is an unsettled nap; a later sync stores it.
    func testABlockStillGoingOnOrEndedUnderAnHourAgoIsANapOnlyOnALaterSync() throws {
        try inFixedZone {
            ownership.install(.strapOwnsAllTime)
            let store = try makeStore()
            let during = try sync(activity: day(asleep: [(13, 14 + 10.0 / 60)], until: 14 + 10.0 / 60), at: 14 + 10.0 / 60, store: store)
            XCTAssertEqual(try napWindows(store), [], "still going on")
            XCTAssertEqual(during.sleepRound?.activityBlocksAlone, 0)

            let justEnded = try sync(activity: day(asleep: [(13, 14)], until: 14.5), at: 14.5, store: store)
            XCTAssertEqual(try napWindows(store), [], "ended half an hour ago")
            XCTAssertEqual(justEnded.sleepRound?.napsUnsettled, 1)

            let settled = try sync(activity: day(asleep: [(13, 14)], until: 15 + 5.0 / 60), at: 15 + 5.0 / 60, store: store)
            XCTAssertEqual(try napWindows(store), [span(13, 14)])
            XCTAssertEqual(settled.sleepRound?.napsFromBlocks, 1)
        }
    }

    /// Decision 76e: a block within an hour after the night's last record joins the night (73, 28f), so a
    /// sleep-in after waking is the night's, not a nap.
    func testABlockWithinAnHourAfterTheNightJoinsItAndIsNoNap() throws {
        try inFixedZone {
            ownership.install(.strapOwnsAllTime)
            let store = try makeStore()
            let result = try sync(activity: day(asleep: [(7.5, 8.5)], until: 10), at: 10, store: store)
            XCTAssertEqual(try napWindows(store), [])
            XCTAssertEqual(try nightWindows(store), [span(-1, 8.5)])
            XCTAssertEqual(result.sleepRound?.activityBlocksJoined, 1)
            XCTAssertEqual(result.sleepRound?.napsFromBlocks, 0)
        }
    }

    /// A block within an hour BEFORE the night's record (a doze 22:00–22:40) is never a lead-in (73f), so
    /// it stands alone; judged as a nap, it lies 20 min from the stored night and belongs to it (§21.5
    /// step 3): no nap, nothing stored for it.
    func testABlockWithinAnHourBeforeTheNightBelongsToItAndIsNoNap() throws {
        try inFixedZone {
            ownership.install(.strapOwnsAllTime)
            let store = try makeStore()
            let result = try sync(activity: minutes(asleep: [(-2, -1 - 20.0 / 60), (-1, 7)], from: -2, until: 10), at: 10, store: store)
            XCTAssertEqual(try napWindows(store), [])
            XCTAssertEqual(try nightWindows(store), [span(-1, 7)])
            XCTAssertEqual(result.sleepRound?.activityBlocksAlone, 1)
            XCTAssertEqual(result.sleepRound?.napsFromBlocks, 0)
        }
    }

    /// 28f's stitch in the nap split: two blocks 40 min apart are one nap (both `.inBed` envelopes, the
    /// gap a gap); two 3 h apart are two.
    func testTwoBlocksFortyMinutesApartAreOneNapAndThreeHoursApartAreTwo() throws {
        try inFixedZone {
            ownership.install(.strapOwnsAllTime)
            let store = try makeStore()
            let close = try sync(activity: day(asleep: [(13, 13.5), (14 + 10.0 / 60, 14 + 40.0 / 60)], until: 16), at: 16, store: store)
            XCTAssertEqual(try napWindows(store), [span(13, 14 + 40.0 / 60)])
            XCTAssertEqual(try napRows(store).first?.asleepMin, 60)
            XCTAssertEqual(close.sleepRound?.napsFromBlocks, 1)

            let apart = try makeStore()
            let far = try sync(activity: day(asleep: [(13, 13.5), (16.5, 17)], until: 18.5), at: 18.5, store: apart)
            XCTAssertEqual(try napWindows(apart), [span(13, 13.5), span(16.5, 17)])
            XCTAssertEqual(far.sleepRound?.napsFromBlocks, 2)
        }
    }

    /// Decision 76b: a block inside 00:00–08:00 on a night no stored night covers (the strap's only
    /// record is the next night's) is that night's provisional main sleep: no nap, no night, counted.
    func testABlockThatIsTheMainSleepOfANightWithNoRecordIsStoredNowhereAndCounted() throws {
        try inFixedZone {
            ownership.install(.strapOwnsAllTime)
            let store = try makeStore()
            let result = try sync([[(23, 31, light)]], activity: minutes(asleep: [(-1, 6), (23, 31)], from: -1, until: 32),
                                  at: 32, store: store)
            XCTAssertEqual(try nightWindows(store), [span(23, 31)], "only the night with a record")
            XCTAssertEqual(try napWindows(store), [])
            XCTAssertEqual(result.sleepRound?.mainOnlyBlocks, 1)
            let line = try XCTUnwrap(result.sleepRound?.text)
            XCTAssertTrue(line.contains("naps: stored=0 unsettled=0 tooShort=0 mainOnlyBlocks=1; "), line)
        }
    }

    // MARK: 76h (review-327 B1): a nap waits while sleep follows it within the hour

    /// The review's repro: a doze 22:00–22:40, tonight's sleep minutes from 23:00. A sync at 23:50 sees
    /// the night still going on (73d keeps its minutes out of the blocks) and no record yet: the doze
    /// waits (unsettled), no nap. The morning sync stores the night, and the doze is 20 min before it:
    /// no nap. Control: the same minutes with the morning sync only give no nap either.
    func testADozeWithinAnHourBeforeTheNightIsNoNapWhenASyncRunsWhileTheNightGoesOn() throws {
        try inFixedZone {
            ownership.install(.strapOwnsAllTime)
            let doze = (22.0, 22 + 40.0 / 60)
            let store = try makeStore()
            let during = try sync(activity: day(asleep: [doze, (23, 23 + 50.0 / 60)], until: 23 + 50.0 / 60),
                                  at: 23 + 50.0 / 60, store: store)
            XCTAssertEqual(try napWindows(store), [], "the night goes on within the hour after the doze")
            XCTAssertEqual(during.sleepRound?.napsUnsettled, 1, "judged again later")
            XCTAssertEqual(during.sleepRound?.napsFromBlocks, 0)

            let morning = try sync([lastNight, [(23, 31, light)]], activity: day(asleep: [doze, (23, 31)], until: 31.5),
                                   at: 31.5, store: store)
            XCTAssertEqual(try nightWindows(store), [span(-1, 7), span(23, 31)])
            XCTAssertEqual(try napWindows(store), [], "the doze belongs to the night")
            XCTAssertEqual(morning.sleepRound?.napsFromBlocks, 0)

            let control = try makeStore()
            try sync([lastNight, [(23, 31, light)]], activity: day(asleep: [doze, (23, 31)], until: 31.5), at: 31.5, store: control)
            XCTAssertEqual(try nightWindows(control), [span(-1, 7), span(23, 31)])
            XCTAssertEqual(try napWindows(control), [])
        }
    }

    /// The mirror shape: sleep still going on MORE than an hour after a nap doesn't hold it. A nap
    /// 13:00–14:00 is stored by a 15:30 sync whose sleep minutes from 15:05 go on, and by a 22:30 sync
    /// with the evening's sleep from 22:00 going on.
    func testSleepGoingOnMoreThanAnHourAfterANapDoesNotHoldIt() throws {
        for (label, later, at) in [("sleep from 15:05", 15 + 5.0 / 60, 15.5), ("the evening's sleep from 22:00", 22.0, 22.5)] {
            try inFixedZone {
                ownership.install(.strapOwnsAllTime)
                let store = try makeStore()
                let result = try sync(activity: day(asleep: [(13, 14), (later, at)], until: at), at: at, store: store)
                XCTAssertEqual(try napWindows(store), [span(13, 14)], label)
                XCTAssertEqual(result.sleepRound?.napsFromBlocks, 1, label)
            }
        }
    }

    /// A doze 20:00–20:40 with 90 min awake before the night's sleep minutes (from 22:10): a nap, even
    /// while the night goes on; the morning's record (22:10–07:00) stores the night beside it.
    func testADozeNinetyMinutesBeforeTheNightsSleepIsANap() throws {
        try inFixedZone {
            ownership.install(.strapOwnsAllTime)
            let store = try makeStore()
            let doze = (20.0, 20 + 40.0 / 60), onset = 22 + 10.0 / 60
            let during = try sync(activity: day(asleep: [doze, (onset, 22.5)], until: 22.5), at: 22.5, store: store)
            XCTAssertEqual(try napWindows(store), [span(doze.0, doze.1)])
            XCTAssertEqual(during.sleepRound?.napsFromBlocks, 1)

            try sync([lastNight, [(onset, 31, light)]], activity: day(asleep: [doze, (onset, 31)], until: 31.5), at: 31.5, store: store)
            XCTAssertEqual(try nightWindows(store), [span(-1, 7), span(onset, 31)])
            XCTAssertEqual(try napWindows(store), [span(doze.0, doze.1)], "the nap stays beside the night")
        }
    }

    /// A nap held by sleep minutes that followed it within the hour (12:00–12:40, sleep from 13:20 still
    /// going on at 13:45) is stored once a later sync has no sleep minute within the hour after it (the
    /// strap's minutes for 13:20–13:45 now read awake). And when the sleep that followed finished as a
    /// block (13:20–14:00), the two are one nap, stored once settled.
    func testAHeldNapIsStoredOnceNoSleepFollowsItWithinTheHour() throws {
        try inFixedZone {
            ownership.install(.strapOwnsAllTime)
            let doze = (12.0, 12 + 40.0 / 60)
            let store = try makeStore()
            let held = try sync(activity: day(asleep: [doze, (13 + 20.0 / 60, 13.75)], until: 13.75), at: 13.75, store: store)
            XCTAssertEqual(try napWindows(store), [])
            XCTAssertEqual(held.sleepRound?.napsUnsettled, 1)
            let released = try sync(activity: day(asleep: [doze], until: 14.75), at: 14.75, store: store)
            XCTAssertEqual(try napWindows(store), [span(doze.0, doze.1)])
            XCTAssertEqual(released.sleepRound?.napsFromBlocks, 1)

            let finished = try makeStore()
            try sync(activity: day(asleep: [doze, (13 + 20.0 / 60, 14)], until: 15 + 10.0 / 60), at: 15 + 10.0 / 60, store: finished)
            XCTAssertEqual(try napWindows(finished), [span(12, 14)], "one nap over both")
        }
    }

    /// Decision 76j (round 3's 76i version of this test let the nap go as soon as the blip had finished):
    /// a finished blip under 20 min within the hour after a nap (13:00–14:00, then 14:30–14:40 asleep)
    /// holds the nap until an hour after the blip ended, since a next run starting in that hour would
    /// chain to it. Then the nap is stored, once only, however many later syncs fetch the blip.
    func testAFinishedBlipWithinTheHourAfterANapLetsItGoAnHourAfterTheBlipEnded() throws {
        try inFixedZone {
            ownership.install(.strapOwnsAllTime)
            let store = try makeStore()
            let held = try sync(activity: day(asleep: [(13, 14), (14.5, 14 + 40.0 / 60)], until: 15.5), at: 15.5, store: store)
            XCTAssertEqual(try napWindows(store), [], "the blip ended under an hour ago")
            XCTAssertEqual(held.sleepRound?.napsUnsettled, 1)
            var stored: [Int] = []
            for at in [16.0, 20] {
                let result = try sync(activity: day(asleep: [(13, 14), (14.5, 14 + 40.0 / 60)], until: at), at: at, store: store)
                XCTAssertEqual(try napWindows(store), [span(13, 14)], "at \(at)")
                stored.append(result.sleepRound?.napsFromBlocks ?? -1)
            }
            XCTAssertEqual(stored, [1, 0], "stored once")
        }
    }

    /// Decision 76j (round 3's 76i version stored the nap at 15:10): a 10-min blip 30 min after a nap,
    /// finished, still holds it at 15:10 (it ended 30 min before) and lets it go at 15:45.
    func testAFinishedTenMinuteBlipHalfAnHourAfterANapHoldsItUntilAnHourAfterTheBlip() throws {
        try inFixedZone {
            ownership.install(.strapOwnsAllTime)
            let store = try makeStore()
            let early = try sync(activity: day(asleep: [(13, 14), (14.5, 14 + 40.0 / 60)], until: 15 + 10.0 / 60),
                                 at: 15 + 10.0 / 60, store: store)
            XCTAssertEqual(try napWindows(store), [])
            XCTAssertEqual(early.sleepRound?.napsUnsettled, 1)
            let later = try sync(activity: day(asleep: [(13, 14), (14.5, 14 + 40.0 / 60)], until: 15.75), at: 15.75, store: store)
            XCTAssertEqual(try napWindows(store), [span(13, 14)])
            XCTAssertEqual(later.sleepRound?.napsFromBlocks, 1)
        }
    }

    /// Decision 76j: a run still going on within the hour after a nap holds it; once it has finished as
    /// a 10-min blip it still holds it until an hour after the blip ended, then the nap is stored. Two
    /// placements: 30 min after the nap, and 55 min after it (there the nap has settled and only the
    /// hold keeps it waiting).
    func testASleepStillGoingOnWithinTheHourHoldsTheNapUntilTheBlipItBecameIsAnHourOld() throws {
        for (label, blipStart) in [("30 min after", 14.5), ("55 min after", 14 + 55.0 / 60)] {
            try inFixedZone {
                ownership.install(.strapOwnsAllTime)
                let store = try makeStore()
                let blipEnd = blipStart + 10.0 / 60
                let held = try sync(activity: day(asleep: [(13, 14), (blipStart, blipEnd)], until: blipEnd), at: blipEnd, store: store)
                XCTAssertEqual(try napWindows(store), [], "\(label): still going on")
                XCTAssertEqual(held.sleepRound?.napsUnsettled, 1, label)

                let halfHour = blipEnd + 0.5
                try sync(activity: day(asleep: [(13, 14), (blipStart, blipEnd)], until: halfHour), at: halfHour, store: store)
                XCTAssertEqual(try napWindows(store), [], "\(label): finished, but under an hour ago")

                let hourOld = blipEnd + 61.0 / 60
                let released = try sync(activity: day(asleep: [(13, 14), (blipStart, blipEnd)], until: hourOld), at: hourOld, store: store)
                XCTAssertEqual(try napWindows(store), [span(13, 14)], "\(label): the blip is an hour old")
                XCTAssertEqual(released.sleepRound?.napsFromBlocks, 1, label)
            }
        }
    }

    /// The B1 shape through two syncs in the night: a doze 22:00–22:40, the night's minutes from 23:00
    /// going on at 23:50 and at 01:00 with no record yet (no nap either time, held), then the morning
    /// sync with the record 23:00–07:00 (the night stored, the doze 20 min before it: no nap).
    func testADozeBeforeANightStillGoingOnOverTwoSyncsIsNoNapWhenTheRecordArrives() throws {
        try inFixedZone {
            ownership.install(.strapOwnsAllTime)
            let doze = (22.0, 22 + 40.0 / 60)
            let store = try makeStore()
            for at in [23 + 50.0 / 60, 25] {
                let result = try sync(activity: day(asleep: [doze, (23, at)], until: at), at: at, store: store)
                XCTAssertEqual(try napWindows(store), [], "at \(at)")
                XCTAssertEqual(result.sleepRound?.napsUnsettled, 1, "at \(at)")
            }
            try sync([lastNight, [(23, 31, light)]], activity: day(asleep: [doze, (23, 31)], until: 31.5), at: 31.5, store: store)
            XCTAssertEqual(try nightWindows(store), [span(-1, 7), span(23, 31)])
            XCTAssertEqual(try napWindows(store), [])
        }
    }

    /// Decision 76j's limit, pinned: an evening doze (20:40–21:20) 40 min before a night that has a
    /// 70-min awakening (asleep 22:00–23:20, awake to 00:30, asleep 00:30–07:00). A sync at 00:25, in the
    /// awakening and with no record yet, sees two finished blocks 40 min apart: stitched, they are one
    /// sleep (20:40–23:20), no main sleep (it ends before midnight), settled, and nothing goes on after
    /// it, so it is stored as a nap. The morning's record (22:00–07:00, the awakening inside it) stores
    /// the night, which overlaps the nap and prunes it; the doze alone is 40 min before the night: no nap.
    func testADozeAndANightsFirstPartSyncedInAnAwakeningAreANapThatTheNightLaterPrunes() throws {
        try inFixedZone {
            ownership.install(.strapOwnsAllTime)
            let doze = (20 + 40.0 / 60, 21 + 20.0 / 60), firstPart = (22.0, 23 + 20.0 / 60)
            let store = try makeStore()
            let during = try sync(activity: day(asleep: [doze, firstPart], until: 24 + 25.0 / 60), at: 24 + 25.0 / 60, store: store)
            XCTAssertEqual(try napWindows(store), [span(doze.0, firstPart.1)], "doze and first part, one sleep")
            XCTAssertEqual(during.sleepRound?.napsFromBlocks, 1)

            let record: [(Double, Double, UInt8)] = [(22, firstPart.1, light), (firstPart.1, 24.5, 0x07), (24.5, 31, light)]
            try sync([lastNight, record], activity: day(asleep: [doze, firstPart, (24.5, 31)], until: 31.5), at: 31.5, store: store)
            XCTAssertEqual(try nightWindows(store), [span(-1, 7), span(22, 31)])
            XCTAssertEqual(try napWindows(store), [], "pruned by the overlapping night")
        }
    }

    // MARK: 76j: the hold over every sync time (review-327b)

    /// One night's sleep for the sweep: the day's sleep spans after last night, the night's `0x48`
    /// record (delivered only by the morning sync), the first sync (the doze's end + 60 min), and the
    /// naps that may exist after every sync from then on.
    private struct SweepScenario {
        let label: String
        let asleep: [(Double, Double)]
        let record: [(Double, Double, UInt8)]
        let firstSync: Double
        let naps: [DateInterval]
    }

    /// The 76j hold over sync times, for these six nights only: each synced every 10 min from the
    /// doze's end + 60 min until 07:00, with the activity minutes a strap would hold at that time and no
    /// record for tonight, then the morning sync with the record. After EVERY sync the nap rows are
    /// exactly the scenario's: none for a doze whose following sleep chains within 60 min to the night
    /// (a-d), the daytime nap from 15:00 on and never removed (e), the doze 130 min before the night
    /// from the first sync on (f). It says nothing of a night whose sleep starts more than 60 min after
    /// the doze or after a first fragment (an awakening over 60 min): there a sync before the record
    /// can store the doze as a nap, and decision 76l prunes it when the record is stored (the
    /// `testTheRecordPrunesEveryNapNearTheNight…` sweeps).
    func testNoSyncTimeStoresANapWithinTheHourOfTheNightThatFollows() throws {
        let awake: UInt8 = 0x07
        let scenarios = [
            SweepScenario(label: "a: doze 22:00-22:40, sleep from 23:00", asleep: [(22, 22 + 40.0 / 60), (23, 31)],
                          record: [(23, 31, light)], firstSync: 23 + 40.0 / 60, naps: []),
            SweepScenario(label: "b: doze 20:40-21:20, a 15-min fragment 21:40, 30 min awake, asleep from 22:25",
                          asleep: [(20 + 40.0 / 60, 21 + 20.0 / 60), (21 + 40.0 / 60, 21 + 55.0 / 60), (22 + 25.0 / 60, 31)],
                          record: [(21 + 40.0 / 60, 21 + 55.0 / 60, light), (21 + 55.0 / 60, 22 + 25.0 / 60, awake), (22 + 25.0 / 60, 31, light)],
                          firstSync: 22 + 20.0 / 60, naps: []),
            SweepScenario(label: "c: doze 21:00-21:40, night from 22:20 with a 30-min awakening at 02:00",
                          asleep: [(21, 21 + 40.0 / 60), (22 + 20.0 / 60, 26), (26.5, 31)],
                          record: [(22 + 20.0 / 60, 26, light), (26, 26.5, awake), (26.5, 31, light)],
                          firstSync: 22 + 40.0 / 60, naps: []),
            SweepScenario(label: "d: doze 20:40-21:20, a 25-min first fragment at 22:00, 50 min awake, the rest",
                          asleep: [(20 + 40.0 / 60, 21 + 20.0 / 60), (22, 22 + 25.0 / 60), (23 + 15.0 / 60, 31)],
                          record: [(22, 22 + 25.0 / 60, light), (22 + 25.0 / 60, 23 + 15.0 / 60, awake), (23 + 15.0 / 60, 31, light)],
                          firstSync: 22 + 20.0 / 60, naps: []),
            SweepScenario(label: "e: a daytime nap 13:00-14:00, the night from 22:00", asleep: [(13, 14), (22, 31)],
                          record: [(22, 31, light)], firstSync: 15, naps: [span(13, 14)]),
            SweepScenario(label: "f: doze 20:40-21:20, the night from 23:30", asleep: [(20 + 40.0 / 60, 21 + 20.0 / 60), (23.5, 31)],
                          record: [(23.5, 31, light)], firstSync: 22 + 20.0 / 60, naps: [span(20 + 40.0 / 60, 21 + 20.0 / 60)]),
        ]
        var syncs = 0
        for scenario in scenarios {
            try inFixedZone {
                ownership.install(.strapOwnsAllTime)
                let store = try makeStore()
                let first = Int((scenario.firstSync * 60).rounded())
                for minute in stride(from: first, through: 31 * 60, by: 10) {
                    let at = Double(minute) / 60
                    try sync(activity: day(asleep: scenario.asleep, until: at), at: at, store: store)
                    XCTAssertEqual(try napWindows(store), scenario.naps, "\(scenario.label), sync at minute \(minute)")
                    syncs += 1
                }
                try sync([lastNight, scenario.record], activity: day(asleep: scenario.asleep, until: 31.5), at: 31.5, store: store)
                let night = span(scenario.record[0].0, scenario.record[scenario.record.count - 1].1)
                XCTAssertEqual(try nightWindows(store), [span(-1, 7), night], "\(scenario.label): the morning stores the night")
                XCTAssertEqual(try napWindows(store), scenario.naps, "\(scenario.label), the morning sync")
            }
        }
        XCTAssertGreaterThan(syncs, 250)
    }

    // MARK: #327 S1: a pruned strap nap's Health write

    /// The awakening shape: the doze and the night's first part stored as one nap at 00:25 and written to
    /// Health (20:40–23:20); the morning's night (22:00–07:00) prunes it. The next nap flush cleans what
    /// the nap wrote outside the night, once: 20:40 up to a second before the night, nothing inside it
    /// (that is the night's own mirror's), and never a nap the person added (21:00–21:30).
    func testAPrunedStrapNapsHealthWriteOutsideTheNightIsCleanedOnceAndSparesOtherSleep() async throws {
        for withManualNap in [false, true] {
            let saved = NSTimeZone.default
            NSTimeZone.default = TimeZone(identifier: "America/New_York")!
            defer { NSTimeZone.default = saved }
            ownership.install(.strapOwnsAllTime)
            let label = "manual nap: \(withManualNap)"
            let doze = (20 + 40.0 / 60, 21 + 20.0 / 60), firstPart = (22.0, 23 + 20.0 / 60)
            let store = try makeStore()
            try sync(activity: day(asleep: [doze, firstPart], until: 24 + 25.0 / 60), at: 24 + 25.0 / 60, store: store)
            let nap = span(doze.0, firstPart.1)
            XCTAssertEqual(try napWindows(store), [nap], label)
            try store.markNapWritten(start: nap.start)
            if withManualNap { XCTAssertTrue(try store.addManualNap(start: hour(21), end: hour(21.5)), label) }

            let record: [(Double, Double, UInt8)] = [(22, firstPart.1, light), (firstPart.1, 24.5, 0x07), (24.5, 31, light)]
            try sync([lastNight, record], activity: day(asleep: [doze, firstPart, (24.5, 31)], until: 31.5), at: 31.5, store: store)
            XCTAssertEqual(try napWindows(store), withManualNap ? [span(21, 21.5)] : [], "\(label): the strap nap is pruned")

            var cleaned: [DateInterval] = []
            await HealthKitWriter.cleanPrunedNaps(store: store, now: hour(31.5), delete: { cleaned.append($0); return true })
            let second: TimeInterval = 1
            let expected = withManualNap
                ? [DateInterval(start: nap.start, end: hour(21).addingTimeInterval(-second)),
                   DateInterval(start: hour(21.5).addingTimeInterval(second), end: hour(22).addingTimeInterval(-second))]
                : [DateInterval(start: nap.start, end: hour(22).addingTimeInterval(-second))]
            XCTAssertEqual(cleaned, expected, label)
            var again: [DateInterval] = []
            await HealthKitWriter.cleanPrunedNaps(store: store, now: hour(31.5), delete: { again.append($0); return true })
            XCTAssertEqual(again, [], "\(label): once")
        }
    }

    /// A pruned strap nap that never reached Health leaves nothing to clean; a pruned RING nap keeps the
    /// behaviour it had (nothing remembered, ring-only install).
    func testAPrunedNapWithNoStrapHealthWriteLeavesNothingToClean() async throws {
        let saved = NSTimeZone.default
        NSTimeZone.default = TimeZone(identifier: "America/New_York")!
        defer { NSTimeZone.default = saved }
        ownership.install(.strapOwnsAllTime)
        let doze = (20 + 40.0 / 60, 21 + 20.0 / 60), firstPart = (22.0, 23 + 20.0 / 60)
        let store = try makeStore()
        try sync(activity: day(asleep: [doze, firstPart], until: 24 + 25.0 / 60), at: 24 + 25.0 / 60, store: store)
        let record: [(Double, Double, UInt8)] = [(22, firstPart.1, light), (firstPart.1, 24.5, 0x07), (24.5, 31, light)]
        try sync([lastNight, record], activity: day(asleep: [doze, firstPart, (24.5, 31)], until: 31.5), at: 31.5, store: store)
        XCTAssertEqual(try napWindows(store), [])
        var cleaned: [DateInterval] = []
        await HealthKitWriter.cleanPrunedNaps(store: store, now: hour(31.5), delete: { cleaned.append($0); return true })
        XCTAssertEqual(cleaned, [], "never written")

        ownership.install(DeviceOwnershipLog(entries: []))
        let ring = try makeStore()
        try ring.saveNap(start: hour(20.5), end: hour(23), asleepMin: 150, isLongNap: false, family: .ringConn)
        try ring.markNapWritten(start: hour(20.5))
        let segments = [SleepSegment(start: hour(22), end: hour(31), stage: .inBed), SleepSegment(start: hour(22), end: hour(31), stage: .asleepCore)]
        try ring.saveSleepSummary(SleepStaging.summary(segments), night: SleepNightKey.night(inBedStart: hour(22), inBedEnd: hour(31)),
                                  inBedStart: hour(22), inBedEnd: hour(31))
        XCTAssertEqual(try napWindows(ring), [], "the ring's night prunes the ring's nap")
        await HealthKitWriter.cleanPrunedNaps(store: ring, now: hour(31.5), delete: { cleaned.append($0); return true })
        XCTAssertEqual(cleaned, [], "a ring nap: nothing remembered")
    }

    // MARK: #327 S2: a failed clean keeps its span; the list is bounded

    /// A pruned strap nap written to Health (20:00–21:00) and the strap night that overlaps it
    /// (20:30–07:00). The span the nap flush may clean: 20:00 up to a second before the night.
    private func prunedWrittenStrapNap(_ store: LocalStore) throws -> DateInterval {
        try store.saveNap(start: hour(20), end: hour(21), asleepMin: 60, isLongNap: false, family: .zeppOS)
        try store.markNapWritten(start: hour(20))
        XCTAssertEqual(try store.saveHelioNight(strapNight(20.5, 31), device: timeline), .inserted)
        XCTAssertEqual(try napWindows(store), [])
        return DateInterval(start: hour(20), end: hour(20.5).addingTimeInterval(-1))
    }

    /// One strap night over local hours `from ..< to`: one `.inBed` and asleep all of it.
    private func strapNight(_ from: Double, _ to: Double) -> HelioSleepSelection.Night {
        HelioSleepSelection.Night(segments: [SleepSegment(start: hour(from), end: hour(to), stage: .inBed),
                                             SleepSegment(start: hour(from), end: hour(to), stage: .asleepCore)],
                                  window: span(from, to), strapScore: nil)
    }

    /// S2: a delete that fails (a locked phone, sharing off) keeps the span; the next flush tries it
    /// again and, once it succeeds, forgets it; a third flush does nothing.
    func testAFailedCleanOfAPrunedNapKeepsItsSpanUntilADeleteSucceeds() async throws {
        let saved = NSTimeZone.default
        NSTimeZone.default = TimeZone(identifier: "America/New_York")!
        defer { NSTimeZone.default = saved }
        ownership.install(.strapOwnsAllTime)
        let store = try makeStore()
        let piece = try prunedWrittenStrapNap(store)
        var tried: [DateInterval] = []
        await HealthKitWriter.cleanPrunedNaps(store: store, now: hour(31.5), delete: { tried.append($0); return false })
        XCTAssertEqual(tried, [piece], "tried")
        XCTAssertEqual((UserDefaults.standard.array(forKey: LocalStore.prunedNapHealthSpansKey) ?? []).count, 1, "kept after a failure")
        await HealthKitWriter.cleanPrunedNaps(store: store, now: hour(32), delete: { tried.append($0); return true })
        XCTAssertEqual(tried, [piece, piece], "retried by the next flush")
        XCTAssertNil(UserDefaults.standard.array(forKey: LocalStore.prunedNapHealthSpansKey), "forgotten once cleaned")
        await HealthKitWriter.cleanPrunedNaps(store: store, now: hour(33), delete: { tried.append($0); return true })
        XCTAssertEqual(tried, [piece, piece], "once")
    }

    /// S2: a span still not cleaned 14 days after it ended (Health access denied for good) is dropped,
    /// so the list never grows without limit; one younger than that is still tried.
    func testAPrunedNapSpanOlderThanFourteenDaysIsDropped() async throws {
        let saved = NSTimeZone.default
        NSTimeZone.default = TimeZone(identifier: "America/New_York")!
        defer { NSTimeZone.default = saved }
        ownership.install(.strapOwnsAllTime)
        let store = try makeStore()
        let piece = try prunedWrittenStrapNap(store)
        var tried: [DateInterval] = []
        await HealthKitWriter.cleanPrunedNaps(store: store, now: hour(21 + 13 * 24), delete: { tried.append($0); return false })
        XCTAssertEqual(tried, [piece], "13 days on: still tried")
        await HealthKitWriter.cleanPrunedNaps(store: store, now: hour(21 + 14 * 24 + 1), delete: { tried.append($0); return false })
        XCTAssertEqual(tried, [piece], "over 14 days: not tried")
        XCTAssertNil(UserDefaults.standard.array(forKey: LocalStore.prunedNapHealthSpansKey), "and dropped")
    }

    // MARK: 76l: a strap night's record prunes the strap's auto naps within the hour of it

    /// Decision 76l through the store: a strap night (22:00–07:00) prunes the strap's auto naps that
    /// end 60 min or less before it (21:00, 21:30) or start 60 min or less after it (08:00), and keeps
    /// one that ends 61 min before (20:59). A nap it prunes that was written to Health is scheduled for
    /// the clean.
    func testAStrapNightPrunesTheStrapsAutoNapsWithinTheHourOfIt() throws {
        try inFixedZone {
            ownership.install(.strapOwnsAllTime)
            let store = try makeStore()
            for (from, to) in [(19.0, 20 + 59.0 / 60), (21.0, 21.5), (32.0, 32.5)] {
                try store.saveNap(start: hour(from), end: hour(to), asleepMin: 30, isLongNap: false, family: .zeppOS)
            }
            try store.markNapWritten(start: hour(21))
            XCTAssertEqual(try store.saveHelioNight(strapNight(22, 31), device: timeline), .inserted)
            XCTAssertEqual(try napWindows(store), [span(19, 20 + 59.0 / 60)], "61 min before: kept")
            XCTAssertEqual(UserDefaults.standard.array(forKey: LocalStore.prunedNapHealthSpansKey) as? [[Double]],
                           [[hour(21).timeIntervalSince1970, hour(21.5).timeIntervalSince1970]], "the written one is scheduled")

            let edge = try makeStore()
            try edge.saveNap(start: hour(20), end: hour(21), asleepMin: 60, isLongNap: false, family: .zeppOS)
            _ = try edge.saveHelioNight(strapNight(22, 31), device: timeline)
            XCTAssertEqual(try napWindows(edge), [], "ending exactly 60 min before: pruned")
            XCTAssertEqual(LocalStore.strapNapProximity, HelioSleepSelection.napGap)
        }
    }

    /// Decision 76l's limits: a strap night never prunes by proximity a nap the person added, nor the
    /// RING's nap (time the ring owned), and a ring night never prunes the strap's nap by proximity.
    /// Each lies 40 min before the night; overlap still prunes as before.
    func testOnlyAStrapNightPrunesByProximityAndOnlyTheStrapsAutoNaps() throws {
        try inFixedZone {
            // A nap the person added.
            ownership.install(.strapOwnsAllTime)
            let manual = try makeStore()
            XCTAssertTrue(try manual.addManualNap(start: hour(20), end: hour(21 + 20.0 / 60)))
            _ = try manual.saveHelioNight(strapNight(22, 31), device: timeline)
            XCTAssertEqual(try napWindows(manual), [span(20, 21 + 20.0 / 60)], "a manual nap stays")

            // The ring's nap, in time the ring owned; the strap chosen at 21:30.
            ownership.install(DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: hour(21.5))]))
            let ringNap = try makeStore()
            try ringNap.saveNap(start: hour(20), end: hour(21 + 20.0 / 60), asleepMin: 80, isLongNap: false, family: .ringConn)
            XCTAssertEqual(try ringNap.saveHelioNight(strapNight(22, 31), device: timeline), .inserted)
            XCTAssertEqual(try napWindows(ringNap), [span(20, 21 + 20.0 / 60)], "the ring's nap stays")

            // The strap's nap before a RING night; the ring chosen again at 21:30.
            ownership.install(DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: .distantPast),
                                                           .init(family: .ringConn, since: hour(21.5))]))
            let ringNight = try makeStore()
            try ringNight.saveNap(start: hour(20), end: hour(21 + 20.0 / 60), asleepMin: 80, isLongNap: false, family: .zeppOS)
            let segments = [SleepSegment(start: hour(22), end: hour(31), stage: .inBed), SleepSegment(start: hour(22), end: hour(31), stage: .asleepCore)]
            try ringNight.saveSleepSummary(SleepStaging.summary(segments), night: SleepNightKey.night(inBedStart: hour(22), inBedEnd: hour(31)),
                                           inBedStart: hour(22), inBedEnd: hour(31))
            XCTAssertEqual(try napWindows(ringNight), [span(20, 21 + 20.0 / 60)], "a ring night prunes by overlap only")
        }
    }

    // MARK: 76l: the reviewer's sweep over sync times (review-327c)

    /// One night for the 76l sweep. `dozes`, then a first fragment of `fragMinutes` at `fragStart`,
    /// `awakeMinutes` awake, then asleep to 07:00. The record runs from `recordStart` (the fragment's
    /// start unless set; an earlier start is an awake stage) to 07:00 with the awakening as an awake
    /// stage. `recordFrom`: the record is delivered, in progress, on every sync from that hour.
    private struct NightShape {
        var label: String
        var dozes: [(Double, Double)]
        var fragStart: Double
        var fragMinutes: Double
        var awakeMinutes: Double
        var recordFrom: Double? = nil
        var recordStart: Double? = nil
        /// Local hours with no heart rate (decision 136k: a night whose first hour is mostly unworn is
        /// never judged by 136).
        var noHeartRate: (Double, Double)? = nil
    }

    /// The reviewer's 32 shapes (review-327c), and the in-progress-record variant of each.
    private func reviewShapes(recordFrom: Double?) -> [NightShape] {
        let doze40 = [(20 + 40.0 / 60, 21 + 20.0 / 60)]
        var shapes: [NightShape] = []
        for frag in [5.0, 15, 19, 25] {
            for awake in [25.0, 59, 61, 90, 130] {
                shapes.append(NightShape(label: "doze40 frag\(Int(frag)) awake\(Int(awake))", dozes: doze40, fragStart: 21 + 40.0 / 60,
                                         fragMinutes: frag, awakeMinutes: awake, recordFrom: recordFrom))
            }
        }
        for (name, doze) in [("doze20", (21.0, 21 + 20.0 / 60)), ("doze90", (19 + 50.0 / 60, 21 + 20.0 / 60))] {
            for awake in [25.0, 61, 130] {
                shapes.append(NightShape(label: "\(name) frag15 awake\(Int(awake))", dozes: [doze], fragStart: 21 + 40.0 / 60,
                                         fragMinutes: 15, awakeMinutes: awake, recordFrom: recordFrom))
            }
        }
        for awake in [25.0, 61] {
            shapes.append(NightShape(label: "twoDozes frag15 awake\(Int(awake))", dozes: [(19 + 20.0 / 60, 20), (20 + 40.0 / 60, 21 + 20.0 / 60)],
                                     fragStart: 21 + 40.0 / 60, fragMinutes: 15, awakeMinutes: awake, recordFrom: recordFrom))
        }
        // Decision 136k: with the record in progress, heart rate in 15 of the night's first 60 minutes
        // (22:30-23:30), so 136 never judges this night and the 76l prune this sweep is about still happens.
        shapes.append(NightShape(label: "record starts in the doze, sleep 70 min after it", dozes: doze40, fragStart: 22.5,
                                 fragMinutes: 30, awakeMinutes: 0, recordFrom: recordFrom, recordStart: 21 + 10.0 / 60,
                                 noHeartRate: recordFrom == nil ? nil : (22.75, 23.5)))
        shapes.append(NightShape(label: "record's first 50 min awake from 20 min after the doze", dozes: doze40, fragStart: 22.5,
                                 fragMinutes: 30, awakeMinutes: 0, recordFrom: recordFrom, recordStart: 21 + 40.0 / 60))
        return shapes
    }

    /// Apple Health as the sweep sees it: the samples each nap flush wrote (its staged segments), keyed
    /// by the nap's start. A delete removes every sample that overlaps its span (HealthKit's predicate).
    private struct FakeHealth {
        var samples: [(nap: Date, span: DateInterval)] = []
        mutating func delete(overlapping piece: DateInterval, sparing kept: [DateInterval] = []) {
            samples.removeAll { sample in
                sample.span.start < piece.end && sample.span.end > piece.start
                    && !kept.contains { $0.start <= sample.span.start && sample.span.end <= $0.end }
            }
        }
    }

    /// The flush after a sync, as `HealthKitWriter.flushNaps` runs it: the pruned naps' clean first
    /// (over the fake), then every pending nap written and marked. Checks first that every nap written
    /// earlier and gone now was scheduled for the clean (76l through `rememberPrunedNapHealthSpan`).
    private func flushNaps(_ store: LocalStore, health: inout FakeHealth, written: inout [Date: DateInterval],
                           at now: Double, _ label: String) async throws {
        let rows = Set(try napRows(store).map(\.start))
        let scheduled = (UserDefaults.standard.array(forKey: LocalStore.prunedNapHealthSpansKey) as? [[Double]] ?? [])
            .map { DateInterval(start: Date(timeIntervalSince1970: $0[0]), end: Date(timeIntervalSince1970: $0[1])) }
        for (start, span) in written where !rows.contains(start) {
            XCTAssertTrue(scheduled.contains(span), "\(label): the written nap \(span) was pruned and scheduled for the clean")
            written[start] = nil
        }
        var pieces: [DateInterval] = []
        await HealthKitWriter.cleanPrunedNaps(store: store, now: hour(now), delete: { pieces.append($0); return true })
        for piece in pieces { health.delete(overlapping: piece) }
        for nap in try store.pendingNaps() {
            let segments = nap.stagedSegments ?? [SleepSegment(start: nap.start, end: nap.end, stage: .asleepCore)]
            health.samples += segments.map { (nap.start, DateInterval(start: $0.start, end: $0.end)) }
            try store.markNapWritten(start: nap.start)
            written[nap.start] = DateInterval(start: nap.start, end: nap.end)
        }
    }

    /// One shape: a sync every 10 min from the last doze's end + 60 min to 07:00 with the activity
    /// minutes up to then (and the record in progress from `recordFrom`), each followed by the nap
    /// flush, then the morning sync at 08:00 with the whole record, the night's own mirror (it deletes
    /// this app's samples in the night's span, sparing the stored naps' written windows) and the flush.
    /// After the morning: no strap auto nap within 60 min of the stored night or overlapping it (76l),
    /// and nothing in Health outside the night that no nap row explains. The number of syncs.
    private func sweep(_ shape: NightShape) async throws -> Int {
        let store = try makeStore()
        var health = FakeHealth()
        var written: [Date: DateInterval] = [:]
        let fragEnd = shape.fragStart + shape.fragMinutes / 60
        let resume = fragEnd + shape.awakeMinutes / 60
        let recordStart = shape.recordStart ?? shape.fragStart
        func record(until end: Double) -> [(Double, Double, UInt8)] {
            var stages: [(Double, Double, UInt8)] = []
            if recordStart < shape.fragStart { stages.append((recordStart, shape.fragStart, 0x07)) }
            stages += [(shape.fragStart, fragEnd, light), (fragEnd, resume, 0x07), (resume, 31, light)]
            return stages.compactMap { $0.0 < end ? ($0.0, min($0.1, end), $0.2) : nil }.filter { $0.1 > $0.0 }
        }
        let lastDozeEnd = shape.dozes.map(\.1).max() ?? 0
        var syncs = 0
        var minute = Int(((lastDozeEnd + 1) * 6).rounded(.up)) * 10
        while minute <= 31 * 60 {
            let at = Double(minute) / 60
            let asleep = shape.dozes + [(shape.fragStart, fragEnd)] + (at > resume ? [(resume, min(at, 31))] : [])
            var sessions = [lastNight]
            if let from = shape.recordFrom, at >= from { sessions.append(record(until: at)) }
            try sync(sessions, activity: minutes(asleep: asleep, from: 12, until: at), at: at, store: store,
                     noHeartRateBefore: recordStart, noHeartRate: shape.noHeartRate)
            try await flushNaps(store, health: &health, written: &written, at: at, "\(shape.label) at minute \(minute)")
            syncs += 1
            minute += 10
        }
        let asleep = shape.dozes + [(shape.fragStart, fragEnd), (resume, 31)]
        try sync([lastNight, record(until: 31)], activity: minutes(asleep: asleep, from: 12, until: 32), at: 32, store: store,
                 noHeartRateBefore: recordStart, noHeartRate: shape.noHeartRate)
        syncs += 1
        let night = try XCTUnwrap(try nightWindows(store).last, shape.label)
        XCTAssertEqual(night.start, hour(recordStart), "\(shape.label): the record's night is stored")
        let keptNaps = try napRows(store).filter { !$0.isManuallyAdded && !$0.isManuallyEdited }.map { DateInterval(start: $0.start, end: $0.end) }
        let hour60: TimeInterval = 3600
        XCTAssertEqual(keptNaps.filter { $0.end >= night.start.addingTimeInterval(-hour60) && $0.start <= night.end.addingTimeInterval(hour60) }, [],
                       "\(shape.label): no strap auto nap within 60 min of the night (76l)")
        // The night's own mirror, then the flush (its clean of the pruned naps).
        health.delete(overlapping: night, sparing: try napRows(store).map { DateInterval(start: $0.healthWrittenStart, end: $0.healthWrittenEnd) })
        try await flushNaps(store, health: &health, written: &written, at: 32, "\(shape.label) morning")
        let rows = try napRows(store).map { DateInterval(start: $0.start, end: $0.end) }
        let orphans = health.samples.filter { sample in !rows.contains { $0.start <= sample.span.start && sample.span.end <= $0.end } }
        XCTAssertEqual(orphans.map(\.span), [], "\(shape.label): nothing in Health outside the night with no row")
        XCTAssertNil(UserDefaults.standard.array(forKey: LocalStore.prunedNapHealthSpansKey), "\(shape.label): every clean done")
        return syncs
    }

    private func sweepShapes(_ shapes: [NightShape]) async throws {
        let saved = NSTimeZone.default
        NSTimeZone.default = TimeZone(identifier: "America/New_York")!
        defer { NSTimeZone.default = saved }
        ownership.install(.strapOwnsAllTime)
        var syncs = 0
        for shape in shapes {
            syncs += try await sweep(shape)
            containers.removeAll()
        }
        XCTAssertGreaterThan(syncs, shapes.count * 40)
    }

    /// Review-327c's grid, no record until the morning: a 40-min doze, a first fragment of 5/15/19/25 min
    /// 20 min after it, then 25/59/61/90/130 min awake (B3 is every fragment under 20 min with an
    /// awakening over 60). After the morning's record: no strap auto nap within 60 min of the night,
    /// and nothing it wrote to Health left outside the night (76l and the S1 clean), whenever the
    /// earlier syncs ran.
    func testTheRecordPrunesEveryNapNearTheNightAfterAFortyMinuteDozeAtEverySyncTime() async throws {
        try await sweepShapes(reviewShapes(recordFrom: nil).filter { $0.label.hasPrefix("doze40") })
    }

    /// The rest of review-327c's grid, no record until the morning: 20- and 90-min dozes, two dozes 40
    /// min apart, a record that starts inside the doze, and one whose first 50 min are awake.
    func testTheRecordPrunesEveryNapNearTheNightForOtherDozesAtEverySyncTime() async throws {
        try await sweepShapes(reviewShapes(recordFrom: nil).filter { !$0.label.hasPrefix("doze40") })
    }

    /// The same grid with the night's record delivered in progress on every sync from 23:00.
    func testTheRecordPrunesEveryNapNearTheNightWhenItArrivesInProgressAfterAFortyMinuteDoze() async throws {
        try await sweepShapes(reviewShapes(recordFrom: 23).filter { $0.label.hasPrefix("doze40") })
    }

    func testTheRecordPrunesEveryNapNearTheNightWhenItArrivesInProgressForOtherDozes() async throws {
        try await sweepShapes(reviewShapes(recordFrom: 23).filter { !$0.label.hasPrefix("doze40") })
    }

    /// 76l leaves a nap far from the night alone: a daytime nap 13:00–14:00 with the night from 15:30
    /// or 22:00 is stored by the first sync at or after 15:00 and never removed, and a doze 130 min (or
    /// 2 h) before the night stays a nap through the record. A sync every 10 min, as in the sweep.
    func testANapMoreThanAnHourFromTheNightIsStoredOnceAndNeverRemoved() throws {
        try inFixedZone {
            ownership.install(.strapOwnsAllTime)
            let cases: [(String, (Double, Double), Double)] = [
                ("daytime nap, night from 15:30", (13, 14), 15.5),
                ("daytime nap, night from 22:00", (13, 14), 22),
                ("doze 130 min before the night", (20 + 40.0 / 60, 21 + 20.0 / 60), 23.5),
                ("doze 2 h before the night", (19 + 20.0 / 60, 20), 22),
            ]
            for (label, nap, nightStart) in cases {
                let store = try makeStore()
                var firstStored: Int?
                var minute = Int((nap.1 * 60).rounded()) + 10
                while minute <= 31 * 60 {
                    let at = Double(minute) / 60
                    let asleep: [(Double, Double)] = [nap] + (at > nightStart ? [(nightStart, at)] : [])
                    try sync(activity: minutes(asleep: asleep, from: 12, until: at), at: at, store: store)
                    let naps = try napWindows(store)
                    if naps == [span(nap.0, nap.1)], firstStored == nil { firstStored = minute }
                    if firstStored != nil { XCTAssertEqual(naps, [span(nap.0, nap.1)], "\(label) at minute \(minute): kept") }
                    minute += 10
                }
                try sync([lastNight, [(nightStart, 31, light)]], activity: minutes(asleep: [nap, (nightStart, 31)], from: 12, until: 32),
                         at: 32, store: store)
                XCTAssertEqual(try nightWindows(store).last, span(nightStart, 31), label)
                XCTAssertEqual(try napWindows(store), [span(nap.0, nap.1)], "\(label): kept through the record")
                XCTAssertEqual(firstStored, Int((nap.1 * 60).rounded()) + 60, "\(label): stored by the first sync an hour after it ended")
                containers.removeAll()
            }
        }
    }

    // MARK: 76d: re-derivation

    /// A nap in Apple Health, re-derived by later syncs from fewer minutes (the end, or a fetch that
    /// starts inside it) or with its start a few minutes either way: still one row, as written, and
    /// nothing re-armed for the flush (whose clean would delete what was written).
    func testARederivedNapWithFewerMinutesOrAMovedStartLeavesTheWrittenNapAlone() throws {
        try inFixedZone {
            ownership.install(.strapOwnsAllTime)
            let store = try makeStore()
            try sync(activity: day(asleep: [(13, 14.5)], until: 16), at: 16, store: store)
            let nap = span(13, 14.5)
            XCTAssertEqual(try napWindows(store), [nap])
            try store.markNapWritten(start: nap.start)
            let shapes: [(String, [(Double, Double, UInt8)])] = [
                ("its last half hour no longer asleep", day(asleep: [(13, 14)], until: 17)),
                ("its start five minutes later", day(asleep: [(13 + 5.0 / 60, 14.5)], until: 17)),
                ("its start five minutes earlier", day(asleep: [(13 - 5.0 / 60, 14.5)], until: 17)),
                ("a fetch that starts inside it", minutes(asleep: [(13, 14.5)], from: 13 + 40.0 / 60, until: 17)),
                ("the same minutes", day(asleep: [(13, 14.5)], until: 17)),
            ]
            for (label, activity) in shapes {
                try sync(activity: activity, at: 17, store: store)
                XCTAssertEqual(try napWindows(store), [nap], label)
                XCTAssertEqual(try pendingNapWindows(store), [], label)
                let row = try XCTUnwrap(try napRows(store).first)
                XCTAssertTrue(row.healthWritten, label)
                XCTAssertEqual(DateInterval(start: row.healthWrittenStart, end: row.healthWrittenEnd), nap, label)
            }
        }
    }

    // MARK: 76e: a nap never displaces a night

    /// An evening doze (20:00–21:00) is stored as a nap at 22:30. The next morning's record starts at
    /// 20:30, overlapping it: the night is stored whole and prunes the nap; the doze's minutes before the
    /// record are no nap again.
    func testANightStoredLaterOverTheNapPrunesItAndKeepsItsWindow() throws {
        try inFixedZone {
            ownership.install(.strapOwnsAllTime)
            let store = try makeStore()
            try sync(activity: day(asleep: [(20, 21)], until: 22.5), at: 22.5, store: store)
            XCTAssertEqual(try napWindows(store), [span(20, 21)])

            try sync([lastNight, [(20.5, 31, light)]], activity: minutes(asleep: [(20, 31)], from: 20, until: 31.5), at: 31.5, store: store)
            XCTAssertEqual(try nightWindows(store), [span(-1, 7), span(20.5, 31)])
            XCTAssertEqual(try napWindows(store), [])
        }
    }

    // MARK: Decision 28: ownership

    /// The ring owns part of the block's time (the strap is chosen, or the ring re-chosen, inside it):
    /// no nap. The strap chosen after the night (the ring keeps the night) still stores the strap's
    /// own daytime nap.
    func testABlockPartlyInTheRingsTimeIsNoNap() throws {
        let cases: [(String, DeviceOwnershipLog, [DateInterval])] = [
            ("the ring re-chosen inside it", DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: .distantPast),
                                                                         .init(family: .ringConn, since: hour(13.75))]), []),
            ("the strap chosen inside it", DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: hour(13.5))]), []),
            ("the strap chosen after the night", DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: hour(10))]), [span(13, 14)]),
        ]
        for (label, log, naps) in cases {
            try inFixedZone {
                ownership.install(log)
                let store = try makeStore()
                try sync(activity: day(asleep: [(13, 14)], until: 15.5), at: 15.5, store: store)
                XCTAssertEqual(try napWindows(store), naps, label)
                XCTAssertEqual(try pendingNapWindows(store), naps, label)
            }
        }
    }

    /// A ring-only install (no ownership entry): the strap owns nothing, so its blocks are no nap, and
    /// the line is the one decision 72/73 shipped.
    func testOnARingOnlyInstallABlockIsNoNap() throws {
        try inFixedZone {
            ownership.install(DeviceOwnershipLog(entries: []))
            let store = try makeStore()
            let result = try sync(activity: day(asleep: [(13, 14)], until: 15.5), at: 15.5, store: store)
            XCTAssertEqual(try napWindows(store), [])
            XCTAssertEqual(try nightWindows(store), [])
            let line = result.sleepRound?.text ?? ""
            XCTAssertFalse(line.contains("napsFromBlocks"), line)
            XCTAssertFalse(line.contains("mainOnlyBlocks"), line)
        }
    }

    // MARK: 76f: the line

    /// The new counts appear only when non-zero, inside the naps group, digits only; with both zero the
    /// line is byte for byte the one shipped before.
    func testTheNewNapCountsAppearOnlyWhenNonZero() {
        var summary = StrapSleepRoundSummary()
        summary.records = 2
        summary.napsStored = 1
        let before = "sleep round: records=2 staged=0 nights=0 (joined 0) outcomes: inserted=0 updated=0 keptFuller=0 "
            + "ownedByOther=0 keyCollision=0 manualEdit=0 keptOut58b=0 other=0; naps: stored=1 unsettled=0 tooShort=0; "
            + "endsAfterNewestNight=0; activity sleep min outside sessions (24 h)=0"
        XCTAssertEqual(summary.text, before)
        summary.napsFromBlocks = 1
        summary.mainOnlyBlocks = 2
        XCTAssertTrue(summary.text.contains("naps: stored=1 unsettled=0 tooShort=0 napsFromBlocks=1 mainOnlyBlocks=2; "), summary.text)
    }
}
