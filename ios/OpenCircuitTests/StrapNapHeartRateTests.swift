import SwiftData
import XCTest
import OpenCircuitKit
import ZeppKit
@testable import OpenCircuit

// Decision 127 (#497): a nap candidate made of activity blocks alone (kind `0x78` minutes, no `0x48`
// record) is stored only when its heart rate is near the strap's recent sleeping heart rate. Every
// sync here goes through the production path (`HelioSession` → `HelioStoreSink`) against the fake
// strap. Every key, id, minute, night and heart rate is synthetic and rounded, and wholly in the past.

// MARK: - Fixtures

private let hMidnight: TimeInterval = 1_789_862_400          // 2026-09-20T00:00:00Z
private let hNow = Date(timeIntervalSince1970: hMidnight + 12 * 3600)
private let hKeyHex = "00112233445566778899aabbccddeeff"
/// Local hour `h` of the test day (fixed zone, `inFixedZone`); negative is before it.
private func hour(_ h: Double) -> Date { Calendar.current.startOfDay(for: hNow).addingTimeInterval(h * 3600) }
private func span(_ from: Double, _ to: Double) -> DateInterval { DateInterval(start: hour(from), end: hour(to)) }

private func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xff), UInt8(v >> 8)] }
private func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * UInt32($0))) & 0xff) } }
private func stamp(_ t: TimeInterval) -> [UInt8] {
    ZeppFetchTimestamp.encode(Date(timeIntervalSince1970: t), timeZone: TimeZone(identifier: "UTC")!)
}

private let light: UInt8 = 0x04
private let asleepKind = ZeppActivityMinute.kindSleep, upKind: UInt8 = 0x01
/// The sleeping heart rate of every night here.
private let sleepingBPM: UInt8 = 55

/// One strap sleep session record over local hours of `hour(0)`'s day.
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

/// One activity span: local hours `from ..< to`, its kind, and the heart-rate byte of each of its
/// minutes by index (`00` = no reading).
private struct ActivitySpan {
    let from: Double
    let to: Double
    let kind: UInt8
    let heartRate: (Int) -> UInt8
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
    func load() -> ZeppAuthKey? { HelioKeyText.parse(hKeyHex) }
    func save(pasted text: String) throws -> Bool { true }
    func forget() {}
    func markRejected() {}
}

// MARK: - Tests

@MainActor
final class StrapNapHeartRateTests: XCTestCase {
    private var containers: [ModelContainer] = []
    private var clock = hNow
    private let ownership = OwnershipOverride()
    private let strapID = "5B1E4C2A-0000-4000-8000-00000000D127"
    private var observabilitySuite = ""
    private var observability = ObservabilityStore()

    /// The nap every test offers: 100 minutes of kind-sleep minutes, 13:00–14:40, synced at 16:00.
    private let napStart = 13.0, napEnd = 14 + 40.0 / 60, syncHour = 16.0
    private var nap: DateInterval { span(napStart, napEnd) }

    override func setUp() {
        super.setUp()
        UserDefaults.standard.removeObject(forKey: LocalStore.prunedNapHealthSpansKey)
        UserDefaults.standard.removeObject(forKey: HelioSettlingNaps.key)
        observabilitySuite = "StrapNapHeartRateTests.observability.\(UUID().uuidString)"
        observability = ObservabilityStore(UserDefaults(suiteName: observabilitySuite)!)
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: LocalStore.prunedNapHealthSpansKey)
        UserDefaults.standard.removeObject(forKey: HelioSettlingNaps.key)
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
        let nights = (-5...2).map { hour(Double($0) * 24) }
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

    /// One strap sync at local hour `now` delivering `sessions` as session records and `activity`, through
    /// the production path. An "up" minute carries 30 steps, so no night here grows an in-bed lead-in.
    @discardableResult
    private func sync(_ sessions: [[(Double, Double, UInt8)]] = [lastNight], activity: [ActivitySpan],
                      at now: Double, store: LocalStore) throws -> HelioSyncResult {
        clock = hour(now)
        let device = FakeZeppDevice(authKey: ZeppHex.bytes(hKeyHex)!, privateKey: Array(UInt8(0x81)...UInt8(0x98)),
                                    random: Array(UInt8(0xf0)...UInt8(0xff)), writeLength: 244)
        device.services = services
        device.deviceInfoReply = deviceInfoReply
        device.dataPacketLength = 200
        device.fetchData = [.sleepSession: (stamp(hour(0).timeIntervalSince1970 - 86_400), sessions.flatMap(sessionRecord))]
        if let first = activity.first {
            let bytes = activity.flatMap { span in
                (0..<Int(((span.to - span.from) * 60).rounded())).flatMap { i -> [UInt8] in
                    [span.kind, 0x08, span.kind == upKind ? 30 : 0, span.heartRate(i), 0, 0, 0, 0]
                }
            }
            device.fetchData[.activity] = (stamp(hour(first.from).timeIntervalSince1970), bytes)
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

    /// The day's activity: last night asleep 23:00–07:00 at the sleeping level, up until the nap, the nap's
    /// 100 kind-sleep minutes (`napHeartRate` by minute index), then up until `until`.
    private func day(napHeartRate: @escaping (Int) -> UInt8, until: Double? = nil) -> [ActivitySpan] {
        [ActivitySpan(from: -1, to: 7, kind: asleepKind, heartRate: { _ in sleepingBPM }),
         ActivitySpan(from: 7, to: napStart, kind: upKind, heartRate: { _ in 80 }),
         ActivitySpan(from: napStart, to: napEnd, kind: asleepKind, heartRate: napHeartRate),
         ActivitySpan(from: napEnd, to: until ?? syncHour, kind: upKind, heartRate: { _ in 80 })]
    }

    /// The nap's heart rate: `bpm` in the first `withReading` of its 100 minutes, no reading in the rest.
    private func napBeats(_ bpm: Int, withReading: Int = 100) -> (Int) -> UInt8 {
        { i in i < withReading ? UInt8(bpm) : 0 }
    }

    /// A strap night stored by an earlier sync `daysBack` days before last night (23:00–07:00), asleep
    /// throughout, and its heart rate stored a minute at a time at `bpm` under `device`'s id.
    /// `leadInAndAwakeBPM`: the night also has a 2 h lead-in before 23:00 and is awake 01:00–05:00, both
    /// with that heart rate (360 minutes against 240 asleep). Called oldest first, before any sync (the ingest cursor only moves on).
    private func seedNight(_ store: LocalStore, daysBack: Int, bpm: Double = Double(sleepingBPM),
                           device: SyncDeviceID? = nil, leadInAndAwakeBPM: Double? = nil) throws {
        let offset = -24 * Double(daysBack)
        let bed = offset - 1, wake = offset + 7
        var segments: [SleepSegment]
        var window = span(bed, wake)
        var heartRate: [QuantitySample] = []
        func beats(_ from: Double, _ to: Double, _ value: Double) {
            var t = hour(from)
            while t < hour(to) {
                heartRate.append(QuantitySample(kind: .heartRate, start: t, value: value))
                t = t.addingTimeInterval(60)
            }
        }
        if let high = leadInAndAwakeBPM {
            window = span(bed - 2, wake)
            segments = [SleepSegment(start: hour(bed - 2), end: hour(bed), stage: .inBed),
                        SleepSegment(start: hour(bed - 2), end: hour(bed), stage: .awake),
                        SleepSegment(start: hour(bed), end: hour(wake), stage: .inBed),
                        SleepSegment(start: hour(bed), end: hour(offset + 1), stage: .asleepCore),
                        SleepSegment(start: hour(offset + 1), end: hour(offset + 5), stage: .awake),
                        SleepSegment(start: hour(offset + 5), end: hour(wake), stage: .asleepCore)]
            beats(bed - 2, bed, high)
            beats(bed, offset + 1, bpm)
            beats(offset + 1, offset + 5, high)
            beats(offset + 5, wake, bpm)
        } else {
            segments = [SleepSegment(start: hour(bed), end: hour(wake), stage: .inBed),
                        SleepSegment(start: hour(bed), end: hour(wake), stage: .asleepCore)]
            beats(bed, wake, bpm)
        }
        let night = HelioSleepSelection.Night(segments: segments, window: window, strapScore: 80,
                                              recordedTimeZone: TimeZone(identifier: "America/New_York"))
        let owner = LocalStore.ownershipLog().owner(ofNightFrom: window.start, to: window.end) == .zeppOS ? timeline : .ringConn
        XCTAssertEqual(try store.saveHelioNight(night, device: owner), .inserted, "seeded night \(daysBack)")
        _ = try store.ingest(heartRate, device: device ?? timeline)
    }

    /// `count` earlier strap nights at the sleeping level, oldest first: with last night's (stored by the
    /// sync itself), `count + 1` nights.
    private func seedNights(_ store: LocalStore, count: Int) throws {
        for daysBack in stride(from: count, through: 1, by: -1) { try seedNight(store, daysBack: daysBack) }
    }

    private func napRows(_ store: LocalStore) throws -> [StoredNap] {
        try store.context.fetch(FetchDescriptor<StoredNap>(sortBy: [SortDescriptor(\.start)]))
    }

    private func napWindows(_ store: LocalStore) throws -> [DateInterval] {
        try napRows(store).map { DateInterval(start: $0.start, end: $0.end) }
    }

    private func pendingNapWindows(_ store: LocalStore) throws -> [DateInterval] {
        try store.pendingNaps().map { DateInterval(start: $0.start, end: $0.end) }
    }

    // MARK: 127b–127e through the production path

    /// The sweep: the nap's level from 0 to 20 bpm above the sleeping level in 1 bpm steps, with 4 nights
    /// (enough) and 2 (too few), and a reading in 0%, 49%, 50% and 100% of its minutes. Only with enough
    /// nights AND a reading in half its minutes or more is it judged: more than 12.5 above is not stored
    /// (and so never offered to Health), less is stored exactly as before. Everything else is
    /// stored as before, however warm.
    func testTheSweepStoresOnlyCandidatesNearTheSleepingLevelWhenThereIsEvidence() throws {
        for nights in [3, 1] {
            for withReading in [0, 49, 50, 100] {
                for delta in 0...20 {
                    try inFixedZone {
                        let label = "\(nights + 1) nights, \(withReading)% read, +\(delta) bpm"
                        ownership.install(.strapOwnsAllTime)
                        let store = try makeStore()
                        try seedNights(store, count: nights)
                        let result = try sync(activity: day(napHeartRate: napBeats(Int(sleepingBPM) + delta, withReading: withReading)),
                                              at: syncHour, store: store)
                        let judged = nights + 1 >= 3 && withReading >= 50
                        let rejected = judged && delta > 12
                        XCTAssertEqual(try napWindows(store), rejected ? [] : [nap], label)
                        XCTAssertEqual(try pendingNapWindows(store), rejected ? [] : [nap], "\(label): the Health flush")
                        let line = try XCTUnwrap(result.sleepRound?.text, label)
                        XCTAssertTrue(line.contains(rejected ? "naps: stored=0 unsettled=0 tooShort=0 aboveSleepingHR=1; "
                                                             : "naps: stored=1 unsettled=0 tooShort=0 napsFromBlocks=1; "), "\(label): \(line)")
                    }
                }
            }
        }
    }

    /// 127c: exactly 3 nights with a usable level are enough; 2 are not.
    func testThreeNightsAreEnoughAndTwoAreNot() throws {
        for (seeded, stored) in [(2, false), (1, true)] {
            try inFixedZone {
                ownership.install(.strapOwnsAllTime)
                let store = try makeStore()
                try seedNights(store, count: seeded)
                try sync(activity: day(napHeartRate: napBeats(Int(sleepingBPM) + 15)), at: syncHour, store: store)
                XCTAssertEqual(try napWindows(store), stored ? [nap] : [], "\(seeded + 1) nights")
            }
        }
    }

    /// 127c: a night more than 14 days before the candidate is not read. Three of them (15 to 17 days
    /// back), plus last night, are too few nights, so the warm nap is stored as before; three within 14
    /// days (11 to 13 back) count.
    func testNightsOlderThanFourteenDaysAreNotRead() throws {
        for (firstDaysBack, stored) in [(15, true), (11, false)] {
            try inFixedZone {
                ownership.install(.strapOwnsAllTime)
                let store = try makeStore()
                for daysBack in stride(from: firstDaysBack + 2, through: firstDaysBack, by: -1) { try seedNight(store, daysBack: daysBack) }
                try sync(activity: day(napHeartRate: napBeats(Int(sleepingBPM) + 15)), at: syncHour, store: store)
                XCTAssertEqual(try napWindows(store), stored ? [nap] : [], "nights from \(firstDaysBack) days back")
            }
        }
    }

    /// 127c: the sleeping level reads only the nights' asleep segments. Each earlier night has a 2 h
    /// lead-in and 4 awake hours at 75 bpm, more minutes than its 4 asleep hours at 55, so the awake
    /// time would set the level (75) if it counted, and a nap at 72 bpm would pass. Read on sleep alone
    /// the level is 55, and 72 is 17 above it: not stored.
    func testTheLeadInAndAwakeTimeAreNotPartOfTheSleepingLevel() throws {
        try inFixedZone {
            ownership.install(.strapOwnsAllTime)
            let store = try makeStore()
            for daysBack in [3, 2, 1] { try seedNight(store, daysBack: daysBack, leadInAndAwakeBPM: 75) }
            let rows = try store.context.fetch(FetchDescriptor<StoredSleepSummary>())
            XCTAssertEqual(rows.compactMap { HelioSleepSelection.leadIn(in: SleepHypnogramCodec.decode($0.hypnogramData)) }.count, 3,
                           "the seeded nights carry a lead-in")
            try sync(activity: day(napHeartRate: napBeats(72)), at: syncHour, store: store)
            XCTAssertEqual(try napWindows(store), [])
        }
    }

    /// 127c: the strap's own samples only. Heart rate stored under the ring's id over the strap's nights,
    /// and nights in the ring's time, give no usable level: with last night alone there are too few
    /// nights, and the warm nap is stored as before.
    func testOnlyTheStrapsOwnHeartRateAndNightsCount() throws {
        try inFixedZone {
            ownership.install(.strapOwnsAllTime)
            let store = try makeStore()
            for daysBack in [3, 2, 1] { try seedNight(store, daysBack: daysBack, device: .ringConn) }
            try sync(activity: day(napHeartRate: napBeats(Int(sleepingBPM) + 15)), at: syncHour, store: store)
            XCTAssertEqual(try napWindows(store), [nap], "the ring's samples")
        }
        try inFixedZone {
            // The ring owned all time until 30 h before the test day's midnight: the nights 2 and 3 days
            // back are the ring's, whatever id their heart rate carries.
            ownership.install(DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: hour(-30))]))
            let store = try makeStore()
            for daysBack in [3, 2, 1] { try seedNight(store, daysBack: daysBack) }
            try sync(activity: day(napHeartRate: napBeats(Int(sleepingBPM) + 15)), at: syncHour, store: store)
            XCTAssertEqual(try napWindows(store), [nap], "the ring's nights")
        }
    }

    // MARK: 127a: what is never judged

    /// A daytime nap that holds a `0x48` session is never judged, however warm its minutes.
    func testANapHoldingASessionIsNeverJudged() throws {
        try inFixedZone {
            ownership.install(.strapOwnsAllTime)
            let store = try makeStore()
            try seedNights(store, count: 3)
            let result = try sync([lastNight, [(napStart, napEnd, light)]], activity: day(napHeartRate: napBeats(75)),
                                  at: syncHour, store: store)
            XCTAssertEqual(try napWindows(store), [nap])
            XCTAssertEqual(try pendingNapWindows(store), [nap])
            let line = try XCTUnwrap(result.sleepRound?.text)
            XCTAssertTrue(line.contains("naps: stored=1 unsettled=0 tooShort=0; "), line)
        }
    }

    /// 127f: a nap an earlier sync stored is left exactly as it is: never deleted or rewritten, in the
    /// store or on its way to Health, even when a later sync has the evidence that would have kept it out.
    func testANapAnEarlierSyncStoredIsLeftExactlyAsItIs() throws {
        try inFixedZone {
            ownership.install(.strapOwnsAllTime)
            let store = try makeStore()
            // The earlier nights' heart rate is stored first (the ingest cursor), their rows only later.
            var heartRate: [QuantitySample] = []
            for daysBack in [3, 2, 1] {
                var t = hour(-24 * Double(daysBack) - 1)
                while t < hour(-24 * Double(daysBack) + 7) {
                    heartRate.append(QuantitySample(kind: .heartRate, start: t, value: Double(sleepingBPM)))
                    t = t.addingTimeInterval(60)
                }
            }
            _ = try store.ingest(heartRate, device: timeline)
            let warm = day(napHeartRate: napBeats(75))
            try sync(activity: warm, at: syncHour, store: store)
            XCTAssertEqual(try napWindows(store), [nap], "one night: stored as before")
            let firstUpdate = try XCTUnwrap(try napRows(store).first?.updatedAt)
            try store.markNapWritten(start: nap.start)

            for daysBack in [3, 2, 1] {
                let offset = -24 * Double(daysBack)
                let night = HelioSleepSelection.Night(
                    segments: [SleepSegment(start: hour(offset - 1), end: hour(offset + 7), stage: .inBed),
                               SleepSegment(start: hour(offset - 1), end: hour(offset + 7), stage: .asleepCore)],
                    window: span(offset - 1, offset + 7), strapScore: 80, recordedTimeZone: TimeZone(identifier: "America/New_York"))
                XCTAssertEqual(try store.saveHelioNight(night, device: timeline), .inserted)
            }
            let again = try sync(activity: day(napHeartRate: napBeats(75), until: syncHour + 1), at: syncHour + 1, store: store)
            XCTAssertEqual(try napWindows(store), [nap], "still there")
            XCTAssertEqual(try napRows(store).first?.updatedAt, firstUpdate, "not rewritten")
            XCTAssertEqual(try pendingNapWindows(store), [], "not offered to Health again, nor removed from it")
            let line = try XCTUnwrap(again.sleepRound?.text)
            XCTAssertFalse(line.contains("aboveSleepingHR"), line)
        }
    }

    // MARK: 127f: the diagnostics line

    /// The count only: no heart rate, no clock time; a sync with none says nothing new.
    func testTheDiagnosticsLineCountsAKeptOutCandidateWithoutItsHeartRateOrTime() throws {
        try inFixedZone {
            ownership.install(.strapOwnsAllTime)
            let store = try makeStore()
            try seedNights(store, count: 3)
            let result = try sync(activity: day(napHeartRate: napBeats(73)), at: syncHour, store: store)
            let line = try XCTUnwrap(result.sleepRound?.text)
            XCTAssertTrue(line.contains(" aboveSleepingHR=1; "), line)
            XCTAssertNil(line.range(of: #"\d{1,2}:\d{2}"#, options: .regularExpression), line)
            XCTAssertFalse(line.contains("73"), line)
            XCTAssertFalse(line.contains("55"), line)
            XCTAssertEqual(result.sleepRound?.activityBlocksAlone, 1)
        }
    }

    // MARK: Decision 129: a nap inside its hour, through the production path

    private func settling() -> [DateInterval] { LocalStore.helioSettlingNaps() }

    /// A day synced at every 5 min from the nap's end to 2 h after it. For the first 20 min there is no
    /// block yet; then it is settling, with no row and nothing for Health; from 60 min on it is saved, and no longer settling.
    func testANapIsShownAsSettlingUntilItIsSavedAndNeverBoth() throws {
        for minutes in stride(from: 5, through: 120, by: 5) {
            try inFixedZone {
                UserDefaults.standard.removeObject(forKey: HelioSettlingNaps.key)
                ownership.install(.strapOwnsAllTime)
                let store = try makeStore()
                try seedNights(store, count: 3)
                let at = napEnd + Double(minutes) / 60
                try sync(activity: day(napHeartRate: napBeats(Int(sleepingBPM)), until: at), at: at, store: store)
                let label = "\(minutes) min after waking"
                let saved = try napWindows(store)
                XCTAssertEqual(saved.isEmpty, settling().isEmpty ? minutes < 60 : true, label)
                XCTAssertEqual(try pendingNapWindows(store), saved, "\(label): Health gets the saved nap only")
                if minutes < 20 { XCTAssertEqual(settling(), [], label) }
                if (25..<60).contains(minutes) {
                    XCTAssertEqual(settling(), [nap], label)
                }
                if minutes >= 65 {
                    XCTAssertEqual(saved, [nap], label)
                    XCTAssertEqual(settling(), [], label)
                }
            }
        }
    }

    /// One phone across the hour: found, still found on a second sync, then saved by the sync after it.
    func testLaterSyncsKeepThenReplaceTheSettlingNap() throws {
        try inFixedZone {
            ownership.install(.strapOwnsAllTime)
            let store = try makeStore()
            try seedNights(store, count: 3)
            for (minutes, expected) in [(30.0, [nap]), (45, [nap]), (70, [])] {
                let at = napEnd + minutes / 60
                try sync(activity: day(napHeartRate: napBeats(Int(sleepingBPM)), until: at), at: at, store: store)
                XCTAssertEqual(settling(), expected, "\(minutes) min")
                XCTAssertEqual(try napWindows(store), expected.isEmpty ? [nap] : [], "\(minutes) min")
            }
        }
    }

    /// A nap the heart-rate rule will refuse is not announced as a coming one.
    func testANapTheHeartRateRuleWillRefuseIsNotShownAsSettling() throws {
        try inFixedZone {
            ownership.install(.strapOwnsAllTime)
            let store = try makeStore()
            try seedNights(store, count: 3)
            let at = napEnd + 0.5
            try sync(activity: day(napHeartRate: napBeats(Int(sleepingBPM) + 20), until: at), at: at, store: store)
            XCTAssertEqual(settling(), [])
            XCTAssertEqual(try napWindows(store), [])
        }
    }

    /// A sync that brought no activity minutes judged nothing: the settling nap stays.
    func testASyncWithoutActivityMinutesKeepsTheSettlingNap() throws {
        try inFixedZone {
            ownership.install(.strapOwnsAllTime)
            let store = try makeStore()
            try seedNights(store, count: 3)
            let at = napEnd + 0.5
            try sync(activity: day(napHeartRate: napBeats(Int(sleepingBPM)), until: at), at: at, store: store)
            XCTAssertEqual(settling(), [nap])
            try sync(activity: [], at: at + 0.1, store: store)
            XCTAssertEqual(settling(), [nap])
        }
    }

    /// A strap night stored within the hour of the settling nap takes it, as it would prune the saved row.
    func testAStoredNightNearTheSettlingNapDropsIt() throws {
        try inFixedZone {
            ownership.install(.strapOwnsAllTime)
            let store = try makeStore()
            store.updateHelioSettlingNaps(found: [span(20, 21)], read: [], now: hour(21.5))
            XCTAssertEqual(settling(), [span(20, 21)])
            let night = HelioSleepSelection.Night(
                segments: [SleepSegment(start: hour(21.75), end: hour(26), stage: .inBed),
                           SleepSegment(start: hour(21.75), end: hour(26), stage: .asleepCore)],
                window: span(21.75, 26), strapScore: 80, recordedTimeZone: TimeZone(identifier: "America/New_York"))
            XCTAssertEqual(try store.saveHelioNight(night, device: timeline), .inserted)
            store.updateHelioSettlingNaps(found: [], read: [], now: hour(26.5))
            XCTAssertEqual(settling(), [])
            XCTAssertNil(UserDefaults.standard.object(forKey: HelioSettlingNaps.key), "nothing left behind")
        }
    }

    /// Held after its own hour because a later doze may still become a night (decision 76j): not saved, so
    /// still shown.
    func testANapHeldByTheSleepThatFollowsItIsShownAsSettling() throws {
        try inFixedZone {
            ownership.install(.strapOwnsAllTime)
            let store = try makeStore()
            try seedNights(store, count: 3)
            // 13:00-14:40, up 40 min, asleep again from 15:20 and still so at 15:50.
            let at = 15 + 50.0 / 60, again = 15 + 20.0 / 60
            let activity = day(napHeartRate: napBeats(Int(sleepingBPM)), until: again)
                + [ActivitySpan(from: again, to: at, kind: asleepKind, heartRate: { _ in sleepingBPM })]
            let result = try sync(activity: activity, at: at, store: store)
            XCTAssertEqual(result.sleepRound?.napsUnsettled, 1)
            XCTAssertEqual(try napWindows(store), [])
            XCTAssertEqual(settling(), [nap])
        }
    }

    /// Not shown as coming when the save would refuse it: time the ring owned, or a nap already there.
    func testANapTheSaveWouldRefuseIsNotShownAsSettling() throws {
        let at = napEnd + 0.5
        try inFixedZone {
            ownership.install(DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: hour(-200)),
                                                           .init(family: .ringConn, since: hour(12.5)),
                                                           .init(family: .zeppOS, since: hour(13.5))]))
            let store = try makeStore()
            try sync(activity: day(napHeartRate: napBeats(Int(sleepingBPM)), until: at), at: at, store: store)
            XCTAssertEqual(settling(), [], "partly the ring's time")
        }
        try inFixedZone {
            ownership.install(.strapOwnsAllTime)
            let store = try makeStore()
            store.context.insert(StoredNap(start: hour(13.5), end: hour(14), asleepMin: 30, isLongNap: false))
            try store.context.save()
            try sync(activity: day(napHeartRate: napBeats(Int(sleepingBPM)), until: at), at: at, store: store)
            XCTAssertEqual(settling(), [], "another nap is stored there")
        }
    }
}
