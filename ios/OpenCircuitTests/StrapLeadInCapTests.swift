import HealthKit
import SwiftData
import XCTest
import OpenCircuitKit
import ZeppKit
@testable import OpenCircuit

// Decision 123 (#488): a strap night's in-bed lead-in whose walk runs into the two-hour cap with nothing
// ending it found no bedtime, so the night keeps the record's own in-bed start; and a night Apple Health
// already holds with such a capped lead-in (an earlier build wrote it) is never rewritten, deleted or
// duplicated for it (123d). Through the production sync path (`HelioSession` → `HelioStoreSink`) and the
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

    // MARK: 123d: a night Health holds with a capped lead-in is never rewritten, deleted or duplicated

    func testAWrittenCappedNightReDeliveredIdenticalIsLeftAsWritten() async throws {
        let store = try makeStore()
        let seeded = try await seedCappedNight(night, end: 7, written: true, store: store)
        let (hypnogramBefore, mirrorBefore) = (try hypnogram(store), try mirror(store))

        let again = try sync([night], at: hour(9), store: store)
        XCTAssertEqual(again.nights.map(\.window).filter { $0 != seeded.window }, [], "nothing but the written night")
        XCTAssertEqual(try rows(store).map(window), [seeded.window], "the row is the night Health holds")
        XCTAssertEqual(try hypnogram(store), hypnogramBefore)
        let rewritten = try await flush(again.nights.map(\.segments), at: hour(9), store: store)
        XCTAssertEqual(rewritten, [], "no Health write, so no delete and no duplicate")
        XCTAssertEqual(try mirror(store), mirrorBefore, "the mirror record untouched")
        XCTAssertEqual(try mirrorSpan(store), try rows(store).map(window).first, "the card and Health agree")
    }

    func testAWrittenCappedNightReDeliveredWithALaterEndIsExtendedOnceFromTheWrittenStart() async throws {
        let store = try makeStore()
        let early: [(Double, Double, UInt8)] = [(-1, 1, light), (1, 3, deep)]
        try await seedCappedNight(early, end: 3, written: true, store: store)

        let final = try sync([night], at: hour(8), store: store)
        XCTAssertEqual(final.nights.map(\.leadIn), [cappedLeadIn], "the written lead-in, not a later start")
        XCTAssertEqual(try rows(store).map(window), [DateInterval(start: capStart, end: hour(7))])
        let rewritten = try await flush(final.nights.map(\.segments), at: hour(8), store: store)
        XCTAssertEqual(rewritten, [DateInterval(start: capStart, end: hour(7))],
                       "58b's one extension write, from the start Health already holds")
        XCTAssertEqual(try mirrorSpan(store), DateInterval(start: capStart, end: hour(7)), "the card and Health agree")
        let again = try await flush(final.nights.map(\.segments), at: hour(8), store: store)
        XCTAssertEqual(again, [], "and only once")
        let later = try sync([night], at: hour(9), store: store)
        let none = try await flush(later.nights.map(\.segments), at: hour(9), store: store)
        XCTAssertEqual(none, [], "a further identical re-delivery writes nothing")
        XCTAssertEqual(try rows(store).map(window), [DateInterval(start: capStart, end: hour(7))])
    }

    func testAWrittenCappedNightReStagedLaterIsKeptOut() async throws {
        let store = try makeStore()
        let seeded = try await seedCappedNight(night, end: 7, written: true, store: store)
        let (hypnogramBefore, mirrorBefore) = (try hypnogram(store), try mirror(store))

        let restaged: [(Double, Double, UInt8)] = [(-1 + 10.0 / 60, 1, light)] + Array(night.dropFirst())
        let again = try sync([restaged], at: hour(9), store: store)
        XCTAssertEqual(again.nights, [], "kept out (28f): a same-end start-only change of a written night")
        XCTAssertEqual(try rows(store).map(window), [seeded.window])
        XCTAssertEqual(try hypnogram(store), hypnogramBefore)
        let rewritten = try await flush(again.nights.map(\.segments), at: hour(9), store: store)
        XCTAssertEqual(rewritten, [])
        XCTAssertEqual(try mirror(store), mirrorBefore)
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

// MARK: - 123j: the written capped start survives a re-staged start through the 58b extension

extension StrapLeadInCapTests {
    private var early: [(Double, Double, UInt8)] { [(-1, 1, light), (1, 3, deep)] }

    /// The final record (23:00–07:00 stages) with its first stage, and so its in-bed start, moved by
    /// `minutes` (negative: earlier).
    private func reStaged(by minutes: Double) -> [(Double, Double, UInt8)] {
        [(-1 + minutes / 60, 1, light)] + Array(night.dropFirst())
    }

    /// Health holds 21:00–03:00 (the capped lead-in 21:00–23:00, as an earlier build wrote it); the final
    /// record comes back re-staged by `minutes` and ending at 07:00. What the sync hands over, what the
    /// flush writes, and the stored row and mirror span after it.
    private func extendWrittenCappedNight(reStagedBy minutes: Double) async throws
        -> (leadIn: DateInterval?, written: [DateInterval], row: DateInterval?, mirror: DateInterval?) {
        let store = try makeStore()
        try await seedCappedNight(early, end: 3, written: true, store: store)
        let final = try sync([reStaged(by: minutes)], at: hour(8), store: store)
        let written = try await flush(final.nights.map(\.segments), at: hour(8), store: store)
        let again = try await flush(final.nights.map(\.segments), at: hour(8), store: store)
        XCTAssertEqual(again, [], "re-staged \(minutes) min: written once at most")
        return (final.nights.first?.leadIn, written, try rows(store).map(window).first, try mirrorSpan(store))
    }

    func testAWrittenCappedNightExtendedWithItsStartReStagedEarlierKeepsTheWrittenStart() async throws {
        let result = try await extendWrittenCappedNight(reStagedBy: -5)
        let kept = DateInterval(start: capStart, end: hour(7))
        XCTAssertEqual(result.leadIn, DateInterval(start: capStart, end: hour(-1 - 5.0 / 60)), "the written lead-in start, to the new in-bed start")
        XCTAssertEqual(result.written, [kept], "123h/123j: the one extension write keeps the start Health holds")
        XCTAssertEqual(result.row, kept)
        XCTAssertEqual(result.mirror, kept, "the card and Health agree")
    }

    func testAWrittenCappedNightExtendedWithItsStartReStagedLaterKeepsTheWrittenStart() async throws {
        let result = try await extendWrittenCappedNight(reStagedBy: 10)
        let kept = DateInterval(start: capStart, end: hour(7))
        XCTAssertEqual(result.leadIn?.start, capStart, "130 min: the written start, not this walk's cap")
        XCTAssertEqual(result.written, [kept])
        XCTAssertEqual(result.row, kept)
        XCTAssertEqual(result.mirror, kept)
    }

    /// Re-staging the record's start from 20 min earlier to 20 min later, minute by minute, across the
    /// tolerance's edges (`LocalStore.writtenCappedLeadInReStaging`, 10 min, plus `maxHoleMinutes` on the
    /// earlier side, where the written start lies after this walk's cap). Inside: the extension keeps the
    /// written 21:00 start. Outside: nothing is carried, and the extension writes the night from its own
    /// re-staged in-bed start (the new result). Every time: one write, and the row is the night written.
    func testReStagingFromTwentyMinutesEarlierToTwentyLaterKeepsTheWrittenStartOnlyInsideTheTolerance() async throws {
        let reStaging = LocalStore.writtenCappedLeadInReStaging / 60
        let hole = Double(HelioInBedLeadIn.maxHoleMinutes)
        XCTAssertEqual(reStaging, 10, "the sweep's edges below assume 58b's 10 min jitter")
        var carried: [Int] = []
        for minutes in -20...20 {
            clearMirrors()
            let d = Double(minutes)
            let result = try await extendWrittenCappedNight(reStagedBy: d)
            let inside = -d >= -reStaging && -d <= reStaging + hole
            let start = inside ? capStart : hour(-1 + d / 60)
            let expected = DateInterval(start: start, end: hour(7))
            XCTAssertEqual(result.written, [expected], "re-staged \(minutes) min")
            XCTAssertEqual(result.row, expected, "re-staged \(minutes) min: the row")
            // The mirror records the span its delete cleaned (the union with what was written before), so
            // it starts at 21:00 either way; the night Health got is `written`, and the row matches it.
            XCTAssertEqual(result.mirror, DateInterval(start: min(capStart, start), end: hour(7)), "re-staged \(minutes) min: the cleaned span")
            if inside { carried.append(minutes) } else { XCTAssertNil(result.leadIn, "re-staged \(minutes) min: nothing carried") }
        }
        XCTAssertEqual(carried, Array(-15...10), "carried exactly across the tolerance")
    }

    // MARK: 123j: never carried

    func testANightHealthHoldsFromItsOwnInBedStartReStagedByTenMinutesGetsNothingCarried() async throws {
        // Written before decision 77 (no heart rate before bed then): Health holds 23:00–03:00. The walk of
        // the final record now runs into the cap; 23:00 is nowhere near that cap, so nothing is carried.
        for minutes in [-10.0, 10] {
            clearMirrors()
            let store = try makeStore()
            try storeHeartRate(-1, 9, store: store)
            let first = try sync([early], at: hour(3.5), store: store)
            let written = try await flush(first.nights.map(\.segments), at: hour(3.5), store: store)
            XCTAssertEqual(written, [DateInterval(start: hour(-1), end: hour(3))])
            try storeHeartRate(-5, -1, store: store)
            let final = try sync([reStaged(by: minutes)], at: hour(8), store: store)
            XCTAssertEqual(final.nights.map(\.leadIn), [nil], "re-staged \(minutes) min")
            let own = DateInterval(start: hour(-1 + minutes / 60), end: hour(7))
            let rewritten = try await flush(final.nights.map(\.segments), at: hour(8), store: store)
            XCTAssertEqual(rewritten, [own], "re-staged \(minutes) min: one rewrite from the record's own in-bed start")
            XCTAssertEqual(try rows(store).map(window), [own])
        }
    }

    func testALeadInEvidenceEndedFarFromTheCapIsNotCarried() async throws {
        // Written with a lead-in from 22:00 that a strap-off hole ended (heart rate only from 22:00 then).
        // Heart rate stored later fills the evening, so the final walk runs into the cap at 21:00; the
        // written 22:00 is an hour from it: not a capped lead-in, nothing carried.
        let store = try makeStore()
        try storeHeartRate(-2, 9, store: store)
        let first = try sync([early], at: hour(3.5), store: store)
        XCTAssertEqual(first.nights.first?.leadIn, leadIn(from: -2))
        let written = try await flush(first.nights.map(\.segments), at: hour(3.5), store: store)
        XCTAssertEqual(written, [DateInterval(start: hour(-2), end: hour(3))])
        try storeHeartRate(-5, -2, store: store)
        let final = try sync([night], at: hour(8), store: store)
        XCTAssertEqual(final.nights.map(\.leadIn), [nil])
        let rewritten = try await flush(final.nights.map(\.segments), at: hour(8), store: store)
        XCTAssertEqual(rewritten, [record], "the new result: from the record's in-bed start")
        XCTAssertEqual(try rows(store).map(window), [record], "the card shows the night Health got")
    }

    /// 123j: inside the tolerance a real evidence-ended lead-in can't be told from a capped one, and
    /// keeping its written start is the right outcome there too. Written with a lead-in from 21:05 that a
    /// step burst at 21:04 ended (115 min); the final record is re-staged 10 min later, so its walk runs
    /// into its cap at 21:10 without reaching the burst. 21:05 is 5 min before that cap: carried.
    func testAnEvidenceEndedLeadInInsideTheToleranceKeepsItsWrittenStartToo() async throws {
        let store = try makeStore()
        try storeHeartRate(-5, 9, store: store)
        try storeSteps(at: -3 + 4.0 / 60, 30, store: store)
        let first = try sync([early], at: hour(3.5), store: store)
        let ended = hour(-3 + 5.0 / 60)
        XCTAssertEqual(first.nights.first?.leadIn?.start, ended, "ended by the step burst, 115 min")
        let written = try await flush(first.nights.map(\.segments), at: hour(3.5), store: store)
        XCTAssertEqual(written, [DateInterval(start: ended, end: hour(3))])
        let final = try sync([reStaged(by: 10)], at: hour(8), store: store)
        XCTAssertEqual(final.nights.first?.leadIn?.start, ended)
        let rewritten = try await flush(final.nights.map(\.segments), at: hour(8), store: store)
        XCTAssertEqual(rewritten, [DateInterval(start: ended, end: hour(7))], "the start Health holds")
        XCTAssertEqual(try mirrorSpan(store), DateInterval(start: ended, end: hour(7)))
    }

    func testACarriedStartNeverReachesBeforeEarliest() async throws {
        // Health holds 21:00–03:00 with the capped lead-in; the final record is re-staged 10 min later (its
        // cap 21:10). A sleep ending 21:05 lies before that cap, so the walk still runs into it, and the
        // carried start stops at that sleep's end instead of reaching over it to 21:00.
        let store = try makeStore()
        try await seedCappedNight(early, end: 3, written: true, store: store)
        let reference = try makeStore()
        try storeHeartRate(-1 + 10.0 / 60, 9, store: reference)
        let final = try XCTUnwrap(try sync([reStaged(by: 10)], at: hour(8), store: reference).nights.first)
        XCTAssertNil(final.leadIn)
        XCTAssertEqual(store.helioWithLeadIn(final, device: timeline).leadIn?.start, capStart, "nothing before it: the written start")
        let nap = DateInterval(start: hour(-4), end: hour(-3 + 5.0 / 60))
        let walk = try XCTUnwrap(store.helioLeadInWalk(final, sleeps: [nap], device: timeline))
        XCTAssertTrue(walk.reachedCap)
        XCTAssertEqual(store.helioWithLeadIn(final, sleeps: [nap], device: timeline).leadIn?.start, nap.end,
                       "never over another sleep: from `earliest`")
    }

    /// An earlier build's capped lead-in that ended in a bridged hole at the cap (21:00–21:03 empty, so
    /// it started at 21:03), extended with the same in-bed start: the written start is kept (the exact
    /// path, `startBeforeTheCapRule`).
    func testAWrittenBridgedHoleCappedNightExtendedKeepsItsStart() async throws {
        let store = try makeStore()
        try storeHeartRate(-4, -3, store: store)
        try storeHeartRate(-3 + 3.0 / 60, 9, store: store)
        let reference = try makeStore()
        try storeHeartRate(-1, 9, store: reference)
        let plain = try XCTUnwrap(try sync([early], at: hour(4), store: reference).nights.first)
        let olderStart = capStart.addingTimeInterval(180)
        let walk = try XCTUnwrap(store.helioLeadInWalk(plain, device: timeline))
        XCTAssertTrue(walk.reachedCap)
        XCTAssertEqual(walk.startBeforeTheCapRule, olderStart)
        let older = plain.withLeadIn(from: olderStart)
        XCTAssertEqual(try store.saveHelioNight(older, device: timeline), .inserted)
        let flushed = try await flush([older.segments], at: hour(4), store: store)
        XCTAssertEqual(flushed, [DateInterval(start: olderStart, end: hour(3))])
        let final = try sync([night], at: hour(8), store: store)
        let rewritten = try await flush(final.nights.map(\.segments), at: hour(8), store: store)
        XCTAssertEqual(rewritten, [DateInterval(start: olderStart, end: hour(7))])
        XCTAssertEqual(try rows(store).map(window), [DateInterval(start: olderStart, end: hour(7))])
    }
}
