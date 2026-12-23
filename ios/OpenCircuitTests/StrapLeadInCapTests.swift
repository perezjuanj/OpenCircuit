import HealthKit
import SwiftData
import XCTest
import OpenCircuitKit
import ZeppKit
@testable import OpenCircuit

// Decision 123 (#488): a strap night's in-bed lead-in whose walk runs into the two-hour cap with nothing
// ending it found no bedtime, so the night keeps the record's own in-bed start. A night Apple Health
// already holds with such a capped lead-in (an earlier build wrote it) is left exactly as written by 28f
// unless the strap extends it; an extension (58b) rewrites it once from the start this build derives, so
// its start moves later in Health, once (123k: no carry). Through the production sync path (`HelioSession` → `HelioStoreSink`) and the
// strap flush's night list (`HelioConnection.strapNights`). Fixtures as `StrapInBedLeadInTests`: every
// key, reading, id and time is synthetic, round minutes, round beats per minute, round step counts.

// MARK: - Fixtures

private let lMidnight: TimeInterval = 1_789_862_400          // 2026-09-20T00:00:00Z
private let lNow = Date(timeIntervalSince1970: lMidnight + 12 * 3600)
private let lKeyHex = "00112233445566778899aabbccddeeff"
/// Local hour `h` of `lNow`'s day (negative: the evening before), in the zone current at the call.
private func hour(_ h: Double) -> Date { Calendar.current.startOfDay(for: lNow).addingTimeInterval(h * 3600) }

private func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xff), UInt8(v >> 8)] }
private func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * UInt32($0))) & 0xff) } }
private func stamp(_ t: TimeInterval) -> [UInt8] {
    ZeppFetchTimestamp.encode(Date(timeIntervalSince1970: t), timeZone: TimeZone(identifier: "UTC")!)
}

/// Stage bytes (ZEPP_PROTOCOL.md §6.6): light, deep, awake, REM.
private let light: UInt8 = 0x04, deep: UInt8 = 0x05, awake: UInt8 = 0x07, rem: UInt8 = 0x08

/// One strap sleep session record over local hours of `hour(0)`'s day (minute fields from the previous
/// local midnight; a stage's end minute inclusive, decision 70e).
private func session(_ stages: [(Double, Double, UInt8)]) -> [UInt8] {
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

/// The owner's shape: in the record 23:00–07:00 (light, deep, REM, a short wake, light).
private let night: [(Double, Double, UInt8)] = [(-1, 1, light), (1, 2, deep), (2, 3, rem), (3, 3.25, awake), (3.25, 7, light)]

private let services: [(endpoint: UInt16, flag: UInt8)] = [
    (0x0000, 0), (0x000A, 1), (0x000F, 0), (0x001A, 1), (0x001D, 0), (0x0029, 0), (0x0043, 0), (0x0047, 0), (0x004B, 0),
    (0x0082, 0),
]
private let deviceInfoReply: [UInt8] = [0x02, 0x01, 0x0c, 0, 0, 0, 0, 0, 0, 0]
    + Array("9.9.9.9".utf8) + [0] + Array("1.2.3.4".utf8) + [0]

@MainActor
private final class CapTransport: HelioTransport {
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
private final class CapKeys: HelioKeyStoring {
    var isRejected = false
    func load() -> ZeppAuthKey? { HelioKeyText.parse(lKeyHex) }
    func save(pasted text: String) throws -> Bool { true }
    func forget() {}
    func markRejected() { isRejected = true }
}

// MARK: - Tests

@MainActor
final class StrapLeadInCapTests: XCTestCase {
    private var containers: [ModelContainer] = []
    private var clock = lNow
    private let ownership = OwnershipOverride()
    private let strapID = "5B1E4C2A-0000-4000-8000-00000000D123"
    private var savedZone = NSTimeZone.default

    override func setUp() {
        super.setUp()
        savedZone = NSTimeZone.default
        NSTimeZone.default = TimeZone(identifier: "America/New_York")!
        clearMirrors()
        ownership.install(.strapOwnsAllTime)
    }

    override func tearDown() {
        clearMirrors()
        NSTimeZone.default = savedZone
        ownership.restore()
        containers.removeAll()
        super.tearDown()
    }

    private func clearMirrors() {
        for day in -3...2 {
            let key = Calendar.current.startOfDay(for: hour(Double(day) * 24))
            UserDefaults.standard.removeObject(forKey: "sleep.mirror.night.\(key.timeIntervalSince1970)")
            StrapNightDeclinedOverlay.clear(storedNight: key)
        }
    }

    private var timeline: SyncDeviceID { SyncDeviceID.timeline(for: .zeppOS(model: ""), identityID: strapID) }

    private func makeStore() throws -> LocalStore {
        let container = try ModelContainer(
            for: StoredSample.self, StoredCursor.self, StoredSleepSummary.self, StoredDaily.self, StoredNap.self,
            StoredPeriodEntry.self, StoredDaytimeTemp.self, StoredStepSample.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        containers.append(container)
        return LocalStore(container.mainContext)
    }

    /// One strap sync at `now` delivering each of `sessions` as its own record, and the activity minutes
    /// `activity` (spans of local hours: kind, heart rate, steps per minute), through the production path.
    private func sync(_ sessions: [[(Double, Double, UInt8)]], activity: [(Double, Double, UInt8, UInt8, UInt8)] = [],
                      at now: Date, store: LocalStore) throws -> HelioSyncResult {
        clock = now
        let device = FakeZeppDevice(authKey: ZeppHex.bytes(lKeyHex)!, privateKey: Array(UInt8(0x81)...UInt8(0x98)),
                                    random: Array(UInt8(0xf0)...UInt8(0xff)), writeLength: 244)
        device.services = services
        device.deviceInfoReply = deviceInfoReply
        device.dataPacketLength = 200
        device.fetchData = [.sleepSession: (stamp(hour(0).timeIntervalSince1970 - 86_400), sessions.flatMap(session))]
        if let first = activity.first {
            let bytes = activity.flatMap { span in
                (0..<Int(((span.1 - span.0) * 60).rounded())).flatMap { _ in [span.2, 0x08, span.4, span.3, 0, 0, 0, 0] as [UInt8] }
            }
            device.fetchData[.activity] = (stamp(hour(first.0).timeIntervalSince1970), bytes)
        }
        let transport = CapTransport(device: device)
        let keys = CapKeys()
        let helio = HelioSession(transport: transport, identityID: strapID, key: keys.load(), keyStore: keys,
                                 sink: HelioStoreSink(store: store), findState: HelioFindState(),
                                 clock: { [unowned self] in self.clock }, autoTick: false, autoSyncOnConnect: true)
        transport.session = helio
        helio.start()
        transport.drain()
        let result = try XCTUnwrap(helio.lastSyncResult)
        XCTAssertEqual(result.interrupted, false)
        return result
    }

    /// The strap's heart rate, one reading a minute over local hours `from ..< to`, inserted as stored
    /// rows of its timeline (`device`: another device's id instead).
    private func storeHeartRate(_ from: Double, _ to: Double, bpm: Double = 58, device: SyncDeviceID? = nil,
                                store: LocalStore) throws {
        let id = (device ?? timeline).rawValue
        for t in stride(from: hour(from).timeIntervalSince1970, to: hour(to).timeIntervalSince1970, by: 60) {
            store.context.insert(StoredSample(kindRaw: MetricKind.heartRate.rawValue, start: Date(timeIntervalSince1970: t),
                                              end: Date(timeIntervalSince1970: t), value: bpm, deviceID: id))
        }
        try store.context.save()
    }

    /// The strap's per-minute steps at local hour `at`, through its own step writer.
    private func storeSteps(at h: Double, _ count: Int, store: LocalStore) throws {
        try store.ingestHelioStepMinutes([QuantitySample(kind: .steps, start: hour(h), end: hour(h).addingTimeInterval(60),
                                                         value: Double(count))], device: timeline, now: hour(12))
    }

    private func rows(_ store: LocalStore) throws -> [StoredSleepSummary] {
        try store.context.fetch(FetchDescriptor<StoredSleepSummary>(sortBy: [SortDescriptor(\.inBedStart)]))
    }

    private func window(_ row: StoredSleepSummary) -> DateInterval { DateInterval(start: row.inBedStart, end: row.inBedEnd) }

    private func hypnogram(_ store: LocalStore) throws -> [SleepSegment] {
        SleepHypnogramCodec.decode(try XCTUnwrap(try rows(store).first).hypnogramData)
    }

    private var record: DateInterval { DateInterval(start: hour(-1), end: hour(7)) }

    private func leadIn(from h: Double) -> DateInterval { DateInterval(start: hour(h), end: hour(-1)) }

    /// The night stored and handed to the flush with no heart rate before it: what master stores.
    private func plainNight() throws -> HelioSleepSelection.Night {
        let reference = try makeStore()
        try storeHeartRate(-1, 7, store: reference)
        return try XCTUnwrap(try sync([night], at: hour(8), store: reference).nights.first)
    }

    /// What `mirrorSettledNight` records once its write succeeded: signature and the union span.
    @discardableResult
    private func recordWrite(_ segments: [SleepSegment], store: LocalStore) throws -> DateInterval {
        let start = segments.map(\.start).min()!, end = segments.map(\.end).max()!
        let row = try store.sleepSummaryOverlapping(start: start, end: end)
        let key = row?.night ?? SleepNightKey.night(inBedStart: start, inBedEnd: end)
        let last = store.mirroredNight(night: key)
        let lo = min(start, last?.spanStart ?? start, row?.inBedStart ?? start)
        let hi = max(end, last?.spanEnd ?? end, row?.inBedEnd ?? end)
        store.setMirroredNight(night: key, signature: HealthKitWriter.sleepSignature(segments), spanStart: lo, spanEnd: hi)
        return DateInterval(start: lo, end: hi)
    }

    /// One strap flush at `now`, as `HelioConnection.flushStrap` hands the writer its nights (the sync's,
    /// then the backstop's): each ready night to `mirrorSettledNight`; a write is recorded. The spans written.
    private func flush(_ nights: [[SleepSegment]], at now: Date, store: LocalStore) async throws -> [DateInterval] {
        var written: [DateInterval] = []
        for segments in HelioConnection.strapNights(nights, store: store, timeline: timeline, now: now)
        where SleepHealthGate.isReadyToWrite(latestSegmentEnd: segments.map(\.end).max(), now: now, finalized: false) {
            let outcome = await HealthKitWriter().mirrorSettledNight(local: store, segments: segments)
            if case .declined = outcome { store.noteStrapNightDeclined(segments) }
            switch outcome {
            case .unchanged, .declined: continue
            case .wrote, .failed: break
            }
            try recordWrite(segments, store: store)
            written.append(DateInterval(start: segments.map(\.start).min()!, end: segments.map(\.end).max()!))
        }
        return written
    }


    private func mirror(_ store: LocalStore) throws -> String? {
        store.mirroredNight(night: try XCTUnwrap(try rows(store).first).night)
            .map { "\($0.signature) \($0.spanStart.timeIntervalSince1970) \($0.spanEnd.timeIntervalSince1970)" }
    }

    private func mirrorSpan(_ store: LocalStore) throws -> DateInterval? {
        store.mirroredNight(night: try XCTUnwrap(try rows(store).first).night)
            .map { DateInterval(start: $0.spanStart, end: $0.spanEnd) }
    }

    /// The cap of a walk back from the record's in-bed start (23:00): 21:00.
    private var capStart: Date { hour(-1).addingTimeInterval(-HelioInBedLeadIn.maxLength) }

    /// The lead-in builds before decision 123 stored for a night whose walk ran into the cap.
    private var cappedLeadIn: DateInterval { DateInterval(start: capStart, end: hour(-1)) }

    /// `stages` as an earlier build left them: the strap's heart rate stored over the whole evening (so
    /// the walk runs into the cap), the night stored with the capped lead-in, and, when `written`, written
    /// to Apple Health (the mirror record `mirrorSettledNight` leaves). The night itself is derived on a
    /// reference store through the production sync, so only its lead-in is the earlier build's.
    @discardableResult
    private func seedCappedNight(_ stages: [(Double, Double, UInt8)], end: Double, written: Bool,
                                 store: LocalStore) async throws -> HelioSleepSelection.Night {
        try storeHeartRate(-5, 9, store: store)
        let reference = try makeStore()
        try storeHeartRate(-1, 9, store: reference)
        let plain = try XCTUnwrap(try sync([stages], at: hour(end + 1), store: reference).nights.first)
        XCTAssertNil(plain.leadIn)
        let capped = plain.withLeadIn(from: capStart)
        XCTAssertEqual(capped.leadIn, cappedLeadIn)
        XCTAssertEqual(try store.saveHelioNight(capped, device: timeline), .inserted)
        XCTAssertEqual(try rows(store).map(window), [DateInterval(start: capStart, end: hour(end))])
        if written {
            let flushed = try await flush([capped.segments], at: hour(end + 1), store: store)
            XCTAssertEqual(flushed, [DateInterval(start: capStart, end: hour(end))], "written with the capped lead-in")
        }
        return capped
    }

    // MARK: 123a: the cap is no bedtime

    func testAWalkThatRunsIntoTheCapGivesNoLeadInAndTheNightKeepsTheRecordsInBedStart() async throws {
        let store = try makeStore()
        try storeHeartRate(-5, 7, store: store)
        let result = try sync([night], at: hour(8), store: store)
        XCTAssertEqual(result.nights.map(\.leadIn), [nil], "no bedtime found: no lead-in")
        XCTAssertEqual(result.nights.map(\.window), [record])
        XCTAssertEqual(try rows(store).map(window), [record], "the card's night starts at the record's in-bed start")
        XCTAssertNil(HelioSleepSelection.leadIn(in: try hypnogram(store)))
        let written = try await flush(result.nights.map(\.segments), at: hour(8), store: store)
        XCTAssertEqual(written, [record], "Health gets the record's in-bed span, no two-hour awake stretch")
        XCTAssertEqual(try mirrorSpan(store), record, "the card and Health agree")
    }

    func testAStepBurstInTheCapsMinuteEndsTheWalkAndTheLeadInIsKept() throws {
        let store = try makeStore()
        try storeHeartRate(-5, 7, store: store)
        try storeSteps(at: -3, 30, store: store)
        let result = try sync([night], at: hour(8), store: store)
        let kept = DateInterval(start: capStart.addingTimeInterval(60), end: hour(-1))
        XCTAssertEqual(result.nights.map(\.leadIn), [kept], "ended by steps a minute under the cap: as before")
        XCTAssertEqual(try rows(store).map(window), [DateInterval(start: kept.start, end: hour(7))])
    }

    func testAPreviousSleepEndingAMinuteAfterTheCapStopsTheWalkAndTheLeadInIsKept() throws {
        let store = try makeStore()
        try storeHeartRate(-5, 7, store: store)
        let plain = try plainNight()
        let nap = DateInterval(start: hour(-4), end: capStart.addingTimeInterval(60))
        XCTAssertEqual(store.helioLeadInStart(plain, sleeps: [nap], device: timeline), nap.end, "stopped by the sleep before")
        let onTheCap = DateInterval(start: hour(-4), end: capStart)
        XCTAssertNil(store.helioLeadInStart(plain, sleeps: [onTheCap], device: timeline), "a sleep ending on the cap: the cap rule wins")
        XCTAssertEqual(store.helioLeadInWalk(plain, sleeps: [onTheCap], device: timeline)?.reachedCap, true)
    }

    // MARK: 28f: a written capped night that the strap does not extend is left exactly as written

    private var rehealLedgerKey: String { StrapSleepRehealLedger.key(device: timeline) }

    private func napRows(_ store: LocalStore) throws -> [DateInterval] {
        try store.context.fetch(FetchDescriptor<StoredNap>()).map { DateInterval(start: $0.start, end: $0.end) }
    }

    /// The final record (23:00–07:00 stages) with its in-bed start moved by `minutes` (negative: earlier)
    /// and its last stage ending at `end`.
    private func finalRecord(reStagedBy minutes: Double, end: Double = 7) -> [(Double, Double, UInt8)] {
        [(-1 + minutes / 60, 1, light), (1, 2, deep), (2, 3, rem), (3, 3.25, awake), (3.25, end, light)]
    }

    /// A written capped night (21:00–07:00) re-delivered as `again` at 09:00: nothing reaches Health (no
    /// write, so no delete and no duplicate), the row, its stages and the mirror record are untouched,
    /// no nap is made of it (104a), and the launch backstop at 20:00 offers nothing. The 104e ledger's
    /// pending keys after the re-delivery are returned.
    private func assertLeftAsWritten(_ again: [(Double, Double, UInt8)], _ label: String) async throws -> Set<Date> {
        clearMirrors()
        UserDefaults.standard.removeObject(forKey: rehealLedgerKey)
        defer { UserDefaults.standard.removeObject(forKey: rehealLedgerKey) }
        let store = try makeStore()
        let seeded = try await seedCappedNight(night, end: 7, written: true, store: store)
        let (hypnogramBefore, mirrorBefore) = (try hypnogram(store), try mirror(store))
        let asleepBefore = try XCTUnwrap(try rows(store).first).asleepMin

        let result = try sync([again], at: hour(9), store: store)
        XCTAssertEqual(result.nights.map(\.leadIn), [], "\(label): kept out (28f), nothing handed to the flush")
        let written = try await flush(result.nights.map(\.segments), at: hour(9), store: store)
        XCTAssertEqual(written, [], "\(label): no write, so no delete and no duplicate")
        XCTAssertEqual(try rows(store).map(window), [seeded.window], "\(label): the row")
        XCTAssertEqual(try hypnogram(store), hypnogramBefore, "\(label): its stages")
        XCTAssertEqual(try XCTUnwrap(try rows(store).first).asleepMin, asleepBefore, "\(label): its asleep minutes")
        XCTAssertEqual(try mirror(store), mirrorBefore, "\(label): the mirror record")
        XCTAssertEqual(try napRows(store), [], "\(label): no 104a promotion (the sleep overlaps the written night)")
        let pending = Set(StrapSleepRehealLedger.load(device: timeline).pending.keys)

        // 104e: whatever was noted is re-derived once, which is the strap re-delivering the record: the
        // same keep-out. Then the launch backstop.
        let rederived = try sync([again], at: hour(10), store: store)
        let none = try await flush(rederived.nights.map(\.segments), at: hour(10), store: store)
        XCTAssertEqual(none, [], "\(label): the re-derivation is kept out too")
        XCTAssertEqual(try mirror(store), mirrorBefore, "\(label): the mirror record after it")
        XCTAssertEqual(HelioConnection.strapNights([], store: store, timeline: timeline, now: hour(20)), [], "\(label): the backstop")
        let backstop = try await flush([], at: hour(20), store: store)
        XCTAssertEqual(backstop, [], "\(label): the launch flush")
        XCTAssertEqual(try rows(store).map(window), [seeded.window], "\(label): the row at the end")
        return pending
    }

    func testAWrittenCappedNightReDeliveredIdenticalIsLeftAsWritten() async throws {
        let pending = try await assertLeftAsWritten(night, "identical")
        XCTAssertEqual(pending, [], "the same asleep time: 104e notes nothing")
    }

    func testAWrittenCappedNightReStagedEitherWayWithoutExtendingIsLeftAsWritten() async throws {
        let key = SleepNightKey.night(inBedStart: capStart, inBedEnd: hour(7))
        for (minutes, end) in [(-8.0, 7.0), (8, 7), (-8, 7 + 5.0 / 60), (8, 7 + 5.0 / 60), (-30, 7)] {
            let label = "re-staged \(minutes) min, ending \(Int(((end - 7) * 60).rounded())) min later"
            let pending = try await assertLeftAsWritten(finalRecord(reStagedBy: minutes, end: end), label)
            // 104e (i) notes a kept-out sleep with MORE asleep time than the stored night, as on master
            // (it compares the sleep without any lead-in); its one re-derivation is kept out above.
            XCTAssertEqual(pending, minutes < 0 ? [key] : [], "\(label): 104e")
        }
    }

    func testTheBackstopRebuildNeverOffersAWrittenCappedNight() async throws {
        let store = try makeStore()
        let seeded = try await seedCappedNight(night, end: 7, written: true, store: store)
        let mirrorBefore = try mirror(store)
        for now in [hour(9), hour(11), hour(20)] {
            XCTAssertEqual(store.strapNightsAwaitingHealth(timeline: timeline, now: now), [], "the 50b backstop")
            XCTAssertEqual(HelioConnection.strapNights([], store: store, timeline: timeline, now: now), [],
                           "what a flush with no sync nights (the app's launch flush) offers")
            let written = try await flush([], at: now, store: store)
            XCTAssertEqual(written, [])
        }
        XCTAssertEqual(try rows(store).map(window), [seeded.window])
        XCTAssertEqual(try mirror(store), mirrorBefore)
    }

    // MARK: 123k: a written capped night the strap EXTENDS is rewritten once, from the start this build derives

    private var early: [(Double, Double, UInt8)] { [(-1, 1, light), (1, 3, deep)] }

    /// The asleep minutes the strap's record `stages` holds: every stage but awake, each from its start
    /// minute to its end (the fixture's spans, as `session` encodes them, decision 70e). An oracle from
    /// the record itself, not from any store (a second store would share the mirror records' defaults).
    private func asleepMinutes(of stages: [(Double, Double, UInt8)]) -> Int {
        stages.filter { $0.2 != awake }.reduce(0) { $0 + Int((($1.1 - $1.0) * 60).rounded()) }
    }

    /// `final` (synced at `at`) extends a written night: exactly one write, of `expected`; the span the
    /// writer cleaned (the mirror's, the union `mirrorSettledNight` deletes over) covers every span
    /// written before (`cleaned`); nothing at the next flush or the launch backstop; the row is the
    /// written span (card and Health the same night); asleep minutes are the final record's.
    private func assertExtendedOnce(_ final: [(Double, Double, UInt8)], at: Double, expected: DateInterval,
                                    cleaned: DateInterval, store: LocalStore, backstop checksBackstop: Bool = true,
                                    _ label: String) async throws {
        let result = try sync([final], at: hour(at), store: store)
        let written = try await flush(result.nights.map(\.segments), at: hour(at), store: store)
        XCTAssertEqual(written, [expected], "\(label): one write, from the start this build derives")
        XCTAssertEqual(try mirrorSpan(store), cleaned, "\(label): the old span fully cleaned")
        let again = try await flush(result.nights.map(\.segments), at: hour(at), store: store)
        XCTAssertEqual(again, [], "\(label): no second write")
        if checksBackstop {
            let backstop = try await flush([], at: hour(at + 12), store: store)
            XCTAssertEqual(backstop, [], "\(label): nothing from the launch backstop")
        }
        XCTAssertEqual(try rows(store).map(window), [expected], "\(label): the card shows the night Health got")
        let asleep = asleepMinutes(of: final)
        XCTAssertEqual(try XCTUnwrap(try rows(store).first).asleepMin, asleep, "\(label): asleep minutes of the final record")
        XCTAssertEqual(Int((SleepStaging.totalAsleep(try XCTUnwrap(result.nights.first).segments) / 60).rounded()), asleep,
                       "\(label): asleep minutes written")
    }

    func testAWrittenCappedNightThatExtendsIsRewrittenOnceFromTheStartThisBuildDerives() async throws {
        let store = try makeStore()
        try await seedCappedNight(early, end: 3, written: true, store: store)
        try await assertExtendedOnce(night, at: 8, expected: record, cleaned: DateInterval(start: capStart, end: hour(7)),
                                     store: store, "same in-bed start")
    }

    func testAWrittenCappedNightThatExtendsWithItsStartReStagedEitherWayIsRewrittenOnceFromItsOwnStart() async throws {
        for minutes in [-5.0, 10] {
            clearMirrors()
            let store = try makeStore()
            try await seedCappedNight(early, end: 3, written: true, store: store)
            try await assertExtendedOnce(finalRecord(reStagedBy: minutes), at: 8, expected: DateInterval(start: hour(-1 + minutes / 60), end: hour(7)),
                                         cleaned: DateInterval(start: capStart, end: hour(7)), store: store, "re-staged \(minutes) min")
        }
    }

    /// Review R1: Health held 21:00–03:00 (capped). An extension re-staged 12 min later rewrites it from
    /// 23:12; the final record, back at 23:00, extends again: written from 23:00, no lead-in.
    func testReviewR1ATwiceExtendedCappedNightIsWrittenFromEachOwnStart() async throws {
        let store = try makeStore()
        try await seedCappedNight(early, end: 3, written: true, store: store)
        try await assertExtendedOnce(finalRecord(reStagedBy: 12, end: 5), at: 6,
                                     expected: DateInterval(start: hour(-1 + 12.0 / 60), end: hour(5)),
                                     cleaned: DateInterval(start: capStart, end: hour(5)), store: store, backstop: false, "R1 first extension")
        try await assertExtendedOnce(night, at: 8, expected: record, cleaned: DateInterval(start: capStart, end: hour(7)),
                                     store: store, "R1 final")
    }

    /// Review R1b: as R1, the final record re-staged 5 min later (23:05).
    func testReviewR1bTheFinalRecordReStagedLaterIsWrittenFromItsOwnStart() async throws {
        let store = try makeStore()
        try await seedCappedNight(early, end: 3, written: true, store: store)
        try await assertExtendedOnce(finalRecord(reStagedBy: 12, end: 5), at: 6,
                                     expected: DateInterval(start: hour(-1 + 12.0 / 60), end: hour(5)),
                                     cleaned: DateInterval(start: capStart, end: hour(5)), store: store, backstop: false, "R1b first extension")
        try await assertExtendedOnce(finalRecord(reStagedBy: 5), at: 8, expected: DateInterval(start: hour(-1 + 5.0 / 60), end: hour(7)),
                                     cleaned: DateInterval(start: capStart, end: hour(7)), store: store, "R1b final")
    }

    /// Review R2: re-staged 10 min later with a step burst at 23:03, so the walk ends by evidence: the
    /// lead-in this build derives is 23:04–23:10, and the night is written from 23:04.
    func testReviewR2AnEvidenceEndedLeadInAfterARestageIsTheStartWritten() async throws {
        let store = try makeStore()
        try await seedCappedNight(early, end: 3, written: true, store: store)
        try storeSteps(at: -1 + 3.0 / 60, 30, store: store)
        try await assertExtendedOnce(finalRecord(reStagedBy: 10), at: 8, expected: DateInterval(start: hour(-1 + 4.0 / 60), end: hour(7)),
                                     cleaned: DateInterval(start: capStart, end: hour(7)), store: store, "R2")
        XCTAssertEqual(HelioSleepSelection.leadIn(in: try hypnogram(store)),
                       DateInterval(start: hour(-1 + 4.0 / 60), end: hour(-1 + 10.0 / 60)))
    }

    /// An earlier build's capped lead-in that ended in a bridged hole at the cap (21:00–21:03 empty, so it
    /// started at 21:03), extended with the same in-bed start: this build's walk runs into the cap too,
    /// so the night is written from the record's 23:00.
    func testAWrittenBridgedHoleCappedNightThatExtendsIsWrittenFromTheRecordsStart() async throws {
        let store = try makeStore()
        try storeHeartRate(-4, -3, store: store)
        try storeHeartRate(-3 + 3.0 / 60, 9, store: store)
        let reference = try makeStore()
        try storeHeartRate(-1, 9, store: reference)
        let plain = try XCTUnwrap(try sync([early], at: hour(4), store: reference).nights.first)
        let walk = try XCTUnwrap(store.helioLeadInWalk(plain, device: timeline))
        XCTAssertTrue(walk.reachedCap)
        let olderStart = capStart.addingTimeInterval(180)
        let older = plain.withLeadIn(from: olderStart)
        XCTAssertEqual(try store.saveHelioNight(older, device: timeline), .inserted)
        let flushed = try await flush([older.segments], at: hour(4), store: store)
        XCTAssertEqual(flushed, [DateInterval(start: olderStart, end: hour(3))])
        try await assertExtendedOnce(night, at: 8, expected: record, cleaned: DateInterval(start: olderStart, end: hour(7)),
                                     store: store, "bridged hole")
    }

    func testANightHealthHoldsFromItsOwnInBedStartReStagedByTenMinutesIsWrittenFromItsNewStart() async throws {
        // Written before decision 77 (no heart rate before bed then): Health holds 23:00–03:00. The final
        // record's walk now runs into the cap: no lead-in; the extension writes from its own in-bed start.
        for minutes in [-10.0, 10] {
            clearMirrors()
            let store = try makeStore()
            try storeHeartRate(-1, 9, store: store)
            let first = try sync([early], at: hour(3.5), store: store)
            let written = try await flush(first.nights.map(\.segments), at: hour(3.5), store: store)
            XCTAssertEqual(written, [DateInterval(start: hour(-1), end: hour(3))])
            try storeHeartRate(-5, -1, store: store)
            let own = DateInterval(start: hour(-1 + minutes / 60), end: hour(7))
            try await assertExtendedOnce(finalRecord(reStagedBy: minutes), at: 8, expected: own,
                                         cleaned: DateInterval(start: min(hour(-1), own.start), end: hour(7)), store: store,
                                         "re-staged \(minutes) min")
        }
    }

    func testALeadInEvidenceEndedThenFilledInIsWrittenFromTheRecordsStartWhenItExtends() async throws {
        // Written with a lead-in from 22:00 that a strap-off hole ended (heart rate only from 22:00 then).
        // Heart rate stored later fills the evening, so the final walk runs into the cap: no lead-in.
        let store = try makeStore()
        try storeHeartRate(-2, 9, store: store)
        let first = try sync([early], at: hour(3.5), store: store)
        XCTAssertEqual(first.nights.first?.leadIn, leadIn(from: -2))
        let written = try await flush(first.nights.map(\.segments), at: hour(3.5), store: store)
        XCTAssertEqual(written, [DateInterval(start: hour(-2), end: hour(3))])
        try storeHeartRate(-5, -2, store: store)
        try await assertExtendedOnce(night, at: 8, expected: record, cleaned: DateInterval(start: hour(-2), end: hour(7)),
                                     store: store, "evidence-ended, then filled in")
    }

    // MARK: 123d: an UNWRITTEN capped night takes the new result

    func testAnUnwrittenCappedNightTakesTheNewResultAndIsWrittenOnce() async throws {
        let store = try makeStore()
        try await seedCappedNight(night, end: 7, written: false, store: store)
        let again = try sync([night], at: hour(8), store: store)
        XCTAssertEqual(again.nights.map(\.leadIn), [nil])
        XCTAssertEqual(try rows(store).map(window), [record], "the stored capped lead-in is replaced (79e)")
        let written = try await flush(again.nights.map(\.segments), at: hour(8), store: store)
        XCTAssertEqual(written, [record], "written once, without the cap")
        let twice = try await flush(again.nights.map(\.segments), at: hour(8), store: store)
        XCTAssertEqual(twice, [])
        XCTAssertEqual(try mirrorSpan(store), record, "the card and Health agree")
    }

    func testANightHealthHoldsWithoutALeadInTakesNoCapAlongWhenItExtends() async throws {
        // Health holds the early part WITHOUT a lead-in (a build before decision 77 wrote it). Its walk
        // now runs into the cap: nothing is carried over (the written start is not the cap), so the one
        // 58b extension rewrite keeps the record's in-bed start, where a build before 123 put the cap.
        let store = try makeStore()
        try storeHeartRate(-1, 9, store: store)
        let early: [(Double, Double, UInt8)] = [(-1, 1, light), (1, 3, deep)]
        let first = try sync([early], at: hour(3.5), store: store)
        let written = try await flush(first.nights.map(\.segments), at: hour(3.5), store: store)
        XCTAssertEqual(written, [DateInterval(start: hour(-1), end: hour(3))])

        try storeHeartRate(-5, -1, store: store)
        let final = try sync([night], at: hour(8), store: store)
        XCTAssertEqual(final.nights.map(\.leadIn), [nil])
        let rewritten = try await flush(final.nights.map(\.segments), at: hour(8), store: store)
        XCTAssertEqual(rewritten, [record], "one rewrite, from the record's in-bed start")
        XCTAssertEqual(try mirrorSpan(store), record)
        XCTAssertEqual(try rows(store).map(window), [record])
    }
}
