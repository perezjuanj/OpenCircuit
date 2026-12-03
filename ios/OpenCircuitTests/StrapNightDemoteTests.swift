import SwiftData
import XCTest
import OpenCircuitKit
import ZeppKit
@testable import OpenCircuit

// Decision 104 (#278, reopened): the later, bigger sleep of a night becomes the night even after the
// short first part reached Apple Health. Every sync here goes through the production path (a
// `HelioSession` over `FakeZeppDevice`, `HelioStoreSink`, the store), every flush through the writer's
// own entry points (`HelioConnection.strapNights`, `mirrorStrapNight`'s bails, `cleanPrunedNaps`,
// `pendingNaps`, `mirrorNap`). The simulator has no Health access, so `FakeHealth` stands for the store
// HealthKit would hold: it applies each write the writer reaches and each delete with the writer's own
// spans and exclusions. Every key, reading, id and time is synthetic and rounded; the night is
// 2026-09-19/20 in a fixed zone, wholly in the past.

// MARK: - Fixtures

private let dMidnight: TimeInterval = 1_789_862_400          // 2026-09-20T00:00:00Z
private let dNow = Date(timeIntervalSince1970: dMidnight + 12 * 3600)
private let dKeyHex = "00112233445566778899aabbccddeeff"
/// Local hours of the night's wake day (negative: the evening before).
private func hour(_ h: Double) -> Date { Calendar.current.startOfDay(for: dNow).addingTimeInterval(h * 3600) }

private func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xff), UInt8(v >> 8)] }
private func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * UInt32($0))) & 0xff) } }
private func stamp(_ t: TimeInterval) -> [UInt8] {
    ZeppFetchTimestamp.encode(Date(timeIntervalSince1970: t), timeZone: TimeZone(identifier: "UTC")!)
}

private let light: UInt8 = 0x04, deep: UInt8 = 0x05, awake: UInt8 = 0x07, rem: UInt8 = 0x08

private typealias Stages = [(Double, Double, UInt8)]

/// One strap sleep-session record over local hours of `hour(0)`'s day. Its session timestamp (offset
/// 0x000, what the strap filters a fetch's *since* against) is its first stage's start; its midnight
/// reference is `hour(0)`.
private func strapRecord(_ stages: Stages) -> [UInt8] {
    var r = [UInt8](repeating: 0, count: ZeppSleepSession.recordLength)
    func put(_ bytes: [UInt8], at offset: Int) { for (i, b) in bytes.enumerated() { r[offset + i] = b } }
    func minute(_ h: Double) -> UInt16 { UInt16(((h + 24) * 60).rounded()) }
    put(le32(UInt32(hour(stages.first!.0).timeIntervalSince1970)), at: 0x000)
    put(le32(UInt32(hour(0).timeIntervalSince1970)), at: 0x004)
    r[0x008] = 1
    r[0x009] = 1
    put(le16(minute(stages.first!.0)), at: 0x00A)
    put(le16(minute(stages.last!.1)), at: 0x00C)
    r[0x016] = 81
    r[0x054] = UInt8(stages.count)
    for (i, stage) in stages.enumerated() { put(le16(minute(stage.0)) + le16(minute(stage.1) - 1) + [stage.2], at: 0x056 + 5 * i) }
    return r
}

/// `stages` as the strap shows them while the sleep goes on, up to `end` (local hours); nil before any
/// whole minute of it exists.
private func truncated(_ stages: Stages, at end: Double) -> Stages? {
    let out = stages.compactMap { s -> (Double, Double, UInt8)? in
        let e = min(s.1, end)
        return e - s.0 >= 1.0 / 60 ? (s.0, e, s.2) : nil
    }
    return out.isEmpty ? nil : out
}

private func asleepStages(from start: Double, minutes: Double) -> Stages {
    let end = start + minutes / 60
    let mid = start + minutes / 120
    return [(start, mid, light), (mid, end, deep)]
}

/// The first part: 23:00–00:30 (90 min asleep).
private let sleepA: Stages = [(-1, -0.25, light), (-0.25, 0.5, deep)]
/// The later, bigger sleep after a two-hour awakening: 02:30–08:00 (330 min asleep).
private let sleepB: Stages = [(2.5, 4, light), (4, 5, deep), (5, 6.5, rem), (6.5, 8, light)]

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
    func load() -> ZeppAuthKey? { HelioKeyText.parse(dKeyHex) }
    func save(pasted text: String) throws -> Bool { true }
    func forget() {}
    func markRejected() { isRejected = true }
}

/// What Apple Health would hold of OpenCircuit's sleep, plus another source's: each sample with whose
/// write it came from. Deletes follow HealthKit's own rule for this app's deletes (another source's
/// samples are never deleted) and the predicates the writer builds.
@MainActor
private final class FakeHealth {
    enum Owner: Hashable { case night(Date, write: Int), nap(Date, write: Int), otherSource }
    struct Sample: Equatable {
        let uuid: String
        let start: Date, end: Date
        let stage: SleepStage
        let owner: Owner
    }
    var samples: [Sample] = []
    private(set) var writes = 0
    /// Night writes per stored night key, nap writes per nap start: the "one write per growth" counts.
    private(set) var nightWrites: [Date: Int] = [:]
    private(set) var napWrites: [Date: Int] = [:]
    /// A delete that fails (a locked phone, sharing turned off): the pruned-nap clean reports it.
    var failDeletes = false

    func add(_ segments: [SleepSegment], owner: (Int) -> Owner) -> [String] {
        writes += 1
        return segments.map { s in
            let sample = Sample(uuid: UUID().uuidString, start: s.start, end: s.end, stage: s.stage, owner: owner(writes))
            samples.append(sample)
            return sample.uuid
        }
    }

    func addOtherSource(_ span: DateInterval) {
        samples.append(Sample(uuid: UUID().uuidString, start: span.start, end: span.end, stage: .asleepCore, owner: .otherSource))
    }

    /// `predicateForSamples(withStart:end:options: [])`: samples that share time with the span.
    static func touches(_ s: Sample, _ span: DateInterval) -> Bool { s.start <= span.end && s.end >= span.start }

    func deleteOwn(where match: (Sample) -> Bool) {
        samples.removeAll { $0.owner != .otherSource && match($0) }
    }

    func noteNightWrite(_ key: Date) { nightWrites[key, default: 0] += 1 }
    func noteNapWrite(_ start: Date) { napWrites[start, default: 0] += 1 }
}

// MARK: - Tests

@MainActor
final class StrapNightDemoteTests: XCTestCase {
    private var containers: [ModelContainer] = []
    private var clock = dNow
    private let ownership = OwnershipOverride()
    private let strapID = "5B1E4C2A-0000-4000-8000-00000000D104"
    private var observabilitySuite = ""
    private(set) var observability = ObservabilityStore()
    private var savedZone = NSTimeZone.default
    private var background = false
    /// The last sync's fake strap (its requested *since* values).
    private var lastDevice: FakeZeppDevice?

    override func setUp() {
        super.setUp()
        savedZone = NSTimeZone.default
        NSTimeZone.default = TimeZone(identifier: "America/New_York")!
        clearOverlays()
        observabilitySuite = "StrapNightDemoteTests.observability.\(UUID().uuidString)"
        observability = ObservabilityStore(UserDefaults(suiteName: observabilitySuite)!)
    }

    override func tearDown() {
        clearOverlays()
        UserDefaults().removePersistentDomain(forName: observabilitySuite)
        ownership.restore()
        containers.removeAll()
        NSTimeZone.default = savedZone
        super.tearDown()
    }

    private func clearOverlays() {
        for day in -40...3 {
            let key = Calendar.current.startOfDay(for: hour(Double(day) * 24))
            MirroredNightOverlay.clear(storedNight: key)
            StrapNightDeclinedOverlay.clear(storedNight: key)
        }
        UserDefaults.standard.removeObject(forKey: LocalStore.prunedNapHealthSpansKey)
        UserDefaults.standard.removeObject(forKey: LocalStore.demotedNapNearnessExemptKey)
        UserDefaults.standard.removeObject(forKey: StrapSleepRehealLedger.key(device: timeline))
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

    /// One strap sync at `now` through the production path, in a fresh session and sink (what a
    /// relaunch's sync is too: nothing is carried between syncs but the store and the defaults).
    /// `records`: what the strap holds. With `bySince`, a fetch is served only the records whose session
    /// timestamp is at or after its *since* (the strap's documented filter); otherwise every one.
    @discardableResult
    private func sync(_ records: [Stages], at now: Date, store: LocalStore, bySince: Bool = false) throws -> HelioSyncResult {
        clock = now
        let device = FakeZeppDevice(authKey: ZeppHex.bytes(dKeyHex)!, privateKey: Array(UInt8(0x81)...UInt8(0x98)),
                                    random: Array(UInt8(0xf0)...UInt8(0xff)), writeLength: 244)
        device.services = services
        device.deviceInfoReply = deviceInfoReply
        device.dataPacketLength = 200
        let bytes = records.map(strapRecord)
        if !bytes.isEmpty {
            device.fetchData = [.sleepSession: (stamp(hour(0).timeIntervalSince1970 - 86_400), bytes.flatMap { $0 })]
        }
        if bySince {
            device.fetchDataSince = { type, since in
                guard type == .sleepSession else { return nil }
                let served = zip(records, bytes).filter { hour($0.0.first!.0).timeIntervalSince1970 >= TimeInterval(since) }.map(\.1)
                return (stamp(TimeInterval(since)), served.flatMap { $0 })
            }
        }
        let transport = Transport(device: device)
        let keys = Keys()
        let background = self.background
        let session = HelioSession(transport: transport, identityID: strapID, key: keys.load(), keyStore: keys,
                                   sink: HelioStoreSink(store: store, observability: observability, isBackgroundSync: { background }),
                                   findState: HelioFindState(), clock: { [unowned self] in self.clock }, autoTick: false,
                                   autoSyncOnConnect: true)
        transport.session = session
        session.start()
        transport.drain()
        lastDevice = device
        let result = try XCTUnwrap(session.lastSyncResult)
        XCTAssertEqual(result.interrupted, false)
        return result
    }

    /// One strap flush at `now`, as `HealthKitWriter.flushToHealth` runs it for the strap: the nights
    /// `HelioConnection.strapNights` offers (the sync's, then the 50b backstop's), each through the
    /// writer's margin gate and `mirrorStrapNight`'s bails; a night that reaches the write step is
    /// written and its prior copy deleted over the writer's union span with the writer's exclusions,
    /// and the record set as the writer sets it. Then the naps, as `flushNaps` runs them: the pruned
    /// and demoted spans' clean (`cleanPrunedNaps`), then every `pendingNaps` row through `mirrorNap`.
    private func flush(_ nights: [[SleepSegment]], at now: Date, store: LocalStore, health: FakeHealth) async throws {
        for night in HelioConnection.strapNights(nights, store: store, timeline: timeline, now: now)
        where SleepHealthGate.isReadyToWrite(latestSegmentEnd: night.map(\.end).max(), now: now, finalized: false) {
            let outcome = await HealthKitWriter().mirrorStrapNight(local: store, segments: night)
            if case .declined = outcome { store.noteStrapNightDeclined(night) }
            switch outcome {
            case .unchanged, .declined: continue
            case .wrote, .failed: break
            }
            let start = night.map(\.start).min()!, end = night.map(\.end).max()!
            let row = try store.sleepSummaryOverlapping(start: start, end: end)
            let key = row?.night ?? SleepNightKey.night(inBedStart: start, inBedEnd: end)
            let last = store.mirroredNight(night: key)
            let cleanStart = min(start, last?.spanStart ?? start, row?.inBedStart ?? start)
            let cleanEnd = max(end, last?.spanEnd ?? end, row?.inBedEnd ?? end)
            let family = LocalStore.ownershipLog().owner(ofNightFrom: start, to: end)
            let fenced = store.healthWrittenNapWindows(overlapping: cleanStart, to: cleanEnd)
                + store.otherDevicesNightWindows(family, overlapping: cleanStart, to: cleanEnd)
            let fresh = Set(health.add(night) { .night(key, write: $0) })
            health.deleteOwn { s in
                !fresh.contains(s.uuid) && FakeHealth.touches(s, DateInterval(start: cleanStart, end: cleanEnd))
                    && !fenced.contains { FakeHealth.touches(s, $0) }
            }
            health.noteNightWrite(key)
            store.setMirroredNight(night: key, signature: HealthKitWriter.sleepSignature(night), spanStart: cleanStart, spanEnd: cleanEnd)
        }
        await HealthKitWriter.cleanPrunedNaps(store: store, now: now, delete: { piece in
            guard !health.failDeletes else { return false }
            health.deleteOwn { FakeHealth.touches($0, piece) }
            return true
        })
        for nap in try store.pendingNaps() {
            let segments = nap.stagedSegments ?? [SleepSegment(start: nap.effectiveStart, end: nap.effectiveEnd, stage: .asleepCore)]
            try await HealthKitWriter.mirrorNap(nap, segments: segments, store: store,
                                                write: { segs, _ in health.add(segs) { .nap(nap.start, write: $0) } },
                                                deleteStale: { stale, keep, current in
                                                    health.deleteOwn { s in
                                                        FakeHealth.touches(s, stale) && !keep.contains(s.uuid)
                                                            && !(current.lowerBound < current.upperBound
                                                                 && s.start > current.lowerBound && s.end < current.upperBound)
                                                    }
                                                })
            health.noteNapWrite(nap.start)
        }
    }

    private func syncAndFlush(_ records: [Stages], at now: Date, store: LocalStore, health: FakeHealth,
                              bySince: Bool = false) async throws -> HelioSyncResult {
        let result = try sync(records, at: now, store: store, bySince: bySince)
        try await flush(result.nights.map(\.segments), at: now, store: store, health: health)
        return result
    }

    // MARK: Reading the state

    private func nightRows(_ store: LocalStore) throws -> [StoredSleepSummary] {
        try store.context.fetch(FetchDescriptor<StoredSleepSummary>(sortBy: [SortDescriptor(\.inBedStart)]))
    }

    private func napRows(_ store: LocalStore) throws -> [StoredNap] {
        try store.context.fetch(FetchDescriptor<StoredNap>(sortBy: [SortDescriptor(\.start)]))
    }

    private func nightWindows(_ store: LocalStore) throws -> [DateInterval] {
        try nightRows(store).map { DateInterval(start: $0.inBedStart, end: $0.inBedEnd) }
    }

    private func napWindows(_ store: LocalStore) throws -> [DateInterval] {
        try napRows(store).map { DateInterval(start: $0.start, end: $0.end) }
    }

    private func breadcrumbs(_ source: String) -> [String] {
        observability.metricRecords().filter { $0.source == source }.map(\.detail)
    }

    /// The raw `[napStart, night]` pairs `demote()` has marked exempt from the nearness prune.
    private func exemptMarks() -> [[Double]] {
        UserDefaults.standard.array(forKey: LocalStore.demotedNapNearnessExemptKey) as? [[Double]] ?? []
    }

    /// Decision 104p: the spans of dropped first parts still waiting for their Health clean (the
    /// `[start, end, night]` entries beside the pruned naps' and the demoted naps').
    private func droppedSpans() -> [DateInterval] {
        (UserDefaults.standard.array(forKey: LocalStore.prunedNapHealthSpansKey) as? [[Double]] ?? [])
            .filter { $0.count == 3 }
            .map { DateInterval(start: Date(timeIntervalSince1970: $0[0]), end: Date(timeIntervalSince1970: $0[1])) }
    }

    /// A strap night saved directly (not through a sync), for a second, independent store whose
    /// defaults carry a planted exemption mark for a DIFFERENT night key.
    private func saveStrapNight(_ store: LocalStore, from start: Date, to end: Date) throws -> String {
        let segs = [SleepSegment(start: start, end: hour(4), stage: .asleepCore), SleepSegment(start: hour(4), end: end, stage: .asleepDeep)]
        var extras = LocalStore.SleepNightExtras()
        extras.hypnogram = segs
        let o = try store.saveSleepSummary(SleepStaging.summary(segs), night: key, inBedStart: start, inBedEnd: end,
                                           sleepOnset: start, sleepWake: end, extras: extras, device: timeline)
        return "\(o)"
    }

    private var key: Date { Calendar.current.startOfDay(for: hour(0)) }

    private static func span(_ stages: Stages) -> DateInterval { DateInterval(start: hour(stages.first!.0), end: hour(stages.last!.1)) }
    private static func asleepSeconds(_ stages: Stages) -> TimeInterval {
        stages.filter { $0.2 != awake }.map { ($0.1 - $0.0) * 3600 }.reduce(0, +)
    }

    /// The invariants every sync and flush must keep (brief, test 2), for every combination:
    /// - at most one night row per key;
    /// - no sleep stored both as a night and as a nap (no nap row shares time with a night row's sleep);
    /// - Health never holds two OpenCircuit night writes for one key, and no two of OpenCircuit's asleep
    ///   samples from different writes share time (nothing counted twice);
    /// - nothing OpenCircuit wrote is left with no local row (every sample shares time with a night or
    ///   nap row; a pruned nap's samples inside a night are that night's union delete's, #327).
    ///
    /// `exceptDropped` (decision 104p): a first part dropped by a promotion has no local row by design;
    /// while its span still waits for its clean (the new night not written yet, or a failed delete), its
    /// samples inside that span are the one exception.
    private func assertInvariants(_ store: LocalStore, _ health: FakeHealth, _ label: String, exceptDropped: Bool = false,
                                  file: StaticString = #filePath, line: UInt = #line) throws {
        let rows = try nightRows(store)
        let keys = rows.map(\.night)
        XCTAssertEqual(keys.count, Set(keys).count, "\(label): one night row per key", file: file, line: line)
        let naps = try napRows(store)
        for nap in naps {
            for row in rows where row.inBedEnd > row.inBedStart {
                let sleepStart = LocalStore.sleepStartForNearness(hypnogram: SleepHypnogramCodec.decode(row.hypnogramData),
                                                                  inBedStart: row.inBedStart, inBedEnd: row.inBedEnd)
                XCTAssertFalse(nap.start < row.inBedEnd && sleepStart < nap.end, "\(label): a nap inside a night", file: file, line: line)
            }
        }
        var writesByKey: [Date: Set<Int>] = [:]
        for sample in health.samples {
            if case let .night(key, write) = sample.owner { writesByKey[key, default: []].insert(write) }
        }
        for (key, writes) in writesByKey {
            XCTAssertEqual(writes.count, 1, "\(label): one night write in Health for key \(key)", file: file, line: line)
        }
        let own = health.samples.filter { $0.owner != .otherSource }
        let asleep = own.filter { $0.stage != .inBed && $0.stage != .awake }
        for (i, a) in asleep.enumerated() {
            for b in asleep[(i + 1)...] where a.owner != b.owner && a.start < b.end && b.start < a.end {
                XCTFail("\(label): sleep counted twice in Health (\(a.owner) / \(b.owner))", file: file, line: line)
            }
        }
        let windows = rows.map { DateInterval(start: $0.inBedStart, end: $0.inBedEnd) } + naps.map { DateInterval(start: $0.start, end: $0.end) }
        let dropped = exceptDropped ? droppedSpans() : []
        for sample in own where !windows.contains(where: { sample.start < $0.end && $0.start < sample.end })
            && !dropped.contains(where: { sample.start >= $0.start && sample.end <= $0.end }) {
            XCTFail("\(label): a Health sample with no local row (\(sample.owner))", file: file, line: line)
        }
    }

    /// The end state of a promotion: the later sleep is the key's one night, the first part its one
    /// nap, and Health holds exactly the night's write and the nap's.
    private func assertPromoted(_ store: LocalStore, _ health: FakeHealth, first: Stages, second: Stages, _ label: String,
                                file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try nightWindows(store), [Self.span(second)], "\(label): the later sleep is the night", file: file, line: line)
        XCTAssertEqual(try napWindows(store), [Self.span(first)], "\(label): the first part is a nap", file: file, line: line)
        let owners = Set(health.samples.map(\.owner))
        XCTAssertEqual(owners.filter { if case .night = $0 { return true }; return false }.count, 1, label, file: file, line: line)
        XCTAssertEqual(owners.filter { if case .nap = $0 { return true }; return false }.count, 1, label, file: file, line: line)
        let nightSpan = health.samples.filter { if case .night = $0.owner { return true }; return false }
        XCTAssertEqual(nightSpan.map(\.start).min(), hour(second.first!.0), label, file: file, line: line)
        XCTAssertEqual(nightSpan.map(\.end).max(), hour(second.last!.1), label, file: file, line: line)
        let napSpan = health.samples.filter { if case .nap = $0.owner { return true }; return false }
        XCTAssertEqual(napSpan.map(\.start).min(), hour(first.first!.0), label, file: file, line: line)
        XCTAssertEqual(napSpan.map(\.end).max(), hour(first.last!.1), label, file: file, line: line)
        XCTAssertEqual(store.napsAwaitingDemotionClean(), [], "\(label): the old span was cleaned", file: file, line: line)
    }

    /// Decision 104p: the end state of a promotion over a first part that can't be a nap: the later
    /// sleep is the key's one night, the first part has no nap row (`otherNaps` are the only naps), its
    /// span's clean has run, and Health holds the new night's one write and no sample of the first part's.
    private func assertDropped(_ store: LocalStore, _ health: FakeHealth, first: Stages, second: Stages,
                               otherNaps: [DateInterval] = [], _ label: String,
                               file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try nightWindows(store), [Self.span(second)], "\(label): the later sleep is the night", file: file, line: line)
        XCTAssertEqual(try napWindows(store), otherNaps, "\(label): no nap row for the first part", file: file, line: line)
        let nights = health.samples.filter { if case .night = $0.owner { return true }; return false }
        XCTAssertEqual(Set(nights.map(\.owner)).count, 1, "\(label): one night write in Health", file: file, line: line)
        XCTAssertEqual(nights.map(\.start).min(), hour(second.first!.0), "\(label): Health's night is the later sleep", file: file, line: line)
        XCTAssertEqual(nights.map(\.end).max(), hour(second.last!.1), label, file: file, line: line)
        XCTAssertFalse(health.samples.contains { if case .nap(hour(first.first!.0), _) = $0.owner { return true }; return false },
                       "\(label): the first part is no nap in Health", file: file, line: line)
        XCTAssertEqual(droppedSpans(), [], "\(label): the first part's span was cleaned", file: file, line: line)
        XCTAssertEqual(store.napsAwaitingDemotionClean(), [], label, file: file, line: line)
    }

    // MARK: 1. The repro

    /// Build 110's shape, synthetic: the short first part settles and is written; the strap then holds
    /// one record for the night, the later sleep alone. Before decision 104 the later sleep was kept
    /// out on every sync and stored nowhere. Now it is the night, the first part a nap, and Health
    /// holds the new night and the nap, nothing stale.
    func testTheLaterBiggerSleepBecomesTheNightAndTheWrittenFirstPartANap() async throws {
        ownership.install(.strapOwnsAllTime)
        let store = try makeStore()
        let health = FakeHealth()
        _ = try await syncAndFlush([sleepA], at: hour(1), store: store, health: health)
        XCTAssertEqual(try nightWindows(store), [Self.span(sleepA)])
        XCTAssertEqual(health.nightWrites[key], 1, "the first part reached Health")
        try assertInvariants(store, health, "after A")

        let morning = try await syncAndFlush([sleepB], at: hour(8.5), store: store, health: health)
        try assertInvariants(store, health, "after B")
        try assertPromoted(store, health, first: sleepA, second: sleepB, "repro")
        XCTAssertEqual(try nightRows(store).count, 1)
        XCTAssertEqual(try napRows(store).count, 1)
        XCTAssertEqual(morning.sleepRound?.demoted, 1)
        XCTAssertEqual(morning.sleepRound?.keptOut58b, 0)
        XCTAssertTrue(morning.sleepRound?.text.contains("keptOut58b=0 demoted=1") == true, morning.sleepRound?.text ?? "")
        XCTAssertEqual(breadcrumbs("sleep-demote"), ["DEMOTED night=09-20 written=23:00–00:30 incoming=02:30–08:00 healthReconcile=scheduled"])

        // Every later re-delivery leaves it exactly so: no second demotion, no further write.
        let writes = health.writes
        for t in [9.0, 10, 12] {
            _ = try await syncAndFlush([sleepB], at: hour(t), store: store, health: health)
            try assertInvariants(store, health, "re-delivery \(t)")
        }
        try await flush([], at: hour(14), store: store, health: health)
        try assertPromoted(store, health, first: sleepA, second: sleepB, "after re-deliveries")
        XCTAssertEqual(health.writes, writes, "nothing written again")
        XCTAssertEqual(breadcrumbs("sleep-demote").count, 1)
    }

    /// 104e's first step, the mechanism: a relaunch's sync is a fresh session and sink over the same
    /// store, so it plans the same fetch from the same persisted watermarks and derives the same night.
    /// What the incremental sync and a relaunch see differs only by what the strap delivers: the later
    /// sleep alone (one record per night, the build-110 shape) is left apart from the written part,
    /// while both records together are one night (71b) that extends it (58b).
    func testARelaunchPlansTheSameFetchAndDerivesTheSameNightAsTheIncrementalSync() async throws {
        ownership.install(.strapOwnsAllTime)
        // The incremental path: one session that stays connected, syncing again at 08:30.
        let incremental = try makeStore()
        clock = hour(1)
        let device = FakeZeppDevice(authKey: ZeppHex.bytes(dKeyHex)!, privateKey: Array(UInt8(0x81)...UInt8(0x98)),
                                    random: Array(UInt8(0xf0)...UInt8(0xff)), writeLength: 244)
        device.services = services
        device.deviceInfoReply = deviceInfoReply
        device.dataPacketLength = 200
        device.fetchData = [.sleepSession: (stamp(hour(0).timeIntervalSince1970 - 86_400), strapRecord(sleepA))]
        let transport = Transport(device: device)
        let keys = Keys()
        let session = HelioSession(transport: transport, identityID: strapID, key: keys.load(), keyStore: keys,
                                   sink: HelioStoreSink(store: incremental, observability: observability), findState: HelioFindState(),
                                   clock: { [unowned self] in self.clock }, autoTick: false, autoSyncOnConnect: true)
        transport.session = session
        session.start()
        transport.drain()
        let stranded = try XCTUnwrap(session.lastSyncResult)
        XCTAssertEqual(stranded.nights.map(\.window), [Self.span(sleepA)])
        store(write: stranded.nights, in: incremental)
        let before = device.fetchSinces.count
        clock = hour(8.5)
        device.fetchData = [.sleepSession: (stamp(hour(0).timeIntervalSince1970 - 86_400), strapRecord(sleepB))]
        session.syncHistory(manual: false)
        transport.drain()
        let incrementalSinces = device.fetchSinces[before...].filter { $0.type == .sleepSession }.map(\.since)
        let incrementalNights = try nightWindows(incremental)
        let incrementalNaps = try napWindows(incremental)

        // A relaunch: a fresh session and sink over a store in the same state.
        clearOverlays()
        let relaunched = try makeStore()
        let first = try sync([sleepA], at: hour(1), store: relaunched)
        store(write: first.nights, in: relaunched)
        try sync([sleepB], at: hour(8.5), store: relaunched)
        let relaunchSinces = lastDevice?.fetchSinces.filter { $0.type == .sleepSession }.map(\.since) ?? []
        XCTAssertEqual(incrementalSinces, relaunchSinces, "the same sleep fetch")
        XCTAssertFalse(relaunchSinces.isEmpty)
        XCTAssertEqual(incrementalNights, try nightWindows(relaunched), "the same night")
        XCTAssertEqual(incrementalNaps, try napWindows(relaunched), "the same nap")
        XCTAssertEqual(incrementalNights, [Self.span(sleepB)], "104a on both paths")

        // Both records in one round: one joined night, an extension (no demotion).
        clearOverlays()
        UserDefaults().removePersistentDomain(forName: observabilitySuite)
        let store = try makeStore()
        let health = FakeHealth()
        _ = try await syncAndFlush([sleepA], at: hour(1), store: store, health: health)
        _ = try await syncAndFlush([sleepA, sleepB], at: hour(8.5), store: store, health: health)
        XCTAssertEqual(try nightWindows(store), [DateInterval(start: hour(-1), end: hour(8))])
        XCTAssertEqual(try napRows(store).count, 0)
        XCTAssertEqual(breadcrumbs("sleep-demote"), [])
        try assertInvariants(store, health, "joined")
    }

    /// What a successful write of each of `nights` leaves: its mirror record (the writer's span).
    private func store(write nights: [HelioSleepSelection.Night], in store: LocalStore) {
        for night in nights {
            let key = (try? store.sleepSummaryOverlapping(start: night.window.start, end: night.window.end))?.night
                ?? SleepNightKey.night(inBedStart: night.window.start, inBedEnd: night.window.end)
            store.setMirroredNight(night: key, signature: HealthKitWriter.sleepSignature(night.segments),
                                   spanStart: night.window.start, spanEnd: night.window.end)
        }
    }

    // MARK: 2. The 10-minute-grid sweep

    /// Every sync on a 10-minute grid from the first part's start to four hours after the later sleep
    /// ends, each followed by its flush, for every combination of: the first part's length, the
    /// awakening's length (under and over the stitch gap), the later sleep's length (shorter and longer
    /// asleep than the first part), how long after it starts the strap exposes the later sleep's
    /// in-progress record, and whether the strap keeps one record per night (the later sleep replaces
    /// the first) or two. The invariants hold after every sync; at the end the outcome is 104a's.
    func testTheInvariantsHoldAfterEverySyncOnATenMinuteGrid() async throws {
        ownership.install(.strapOwnsAllTime)
        var combinations = 0
        for firstMinutes in [45.0, 90] {
            for awakeMinutes in [40.0, 75, 150] {
                for secondMinutes in [60.0, 300] {
                    for readableAfter in [5.0, 30] {
                        for oneRecordPerNight in [true, false] {
                            combinations += 1
                            try await sweep(firstMinutes: firstMinutes, awakeMinutes: awakeMinutes, secondMinutes: secondMinutes,
                                            readableAfter: readableAfter, oneRecordPerNight: oneRecordPerNight)
                        }
                    }
                }
            }
        }
        XCTAssertEqual(combinations, 48)
    }

    private func sweep(firstMinutes: Double, awakeMinutes: Double, secondMinutes: Double, readableAfter: Double,
                       oneRecordPerNight: Bool) async throws {
        clearOverlays()
        let label = "A \(Int(firstMinutes)) min, awake \(Int(awakeMinutes)) min, B \(Int(secondMinutes)) min, "
            + "readable +\(Int(readableAfter)) min, \(oneRecordPerNight ? "one record" : "two records")"
        let store = try makeStore()
        let health = FakeHealth()
        // It starts at 23:30, so it ends after midnight and files under the later sleep's key (a part that
        // ends before midnight is another key's sleep: 71's known gap, not this rule's).
        let first = asleepStages(from: -0.5, minutes: firstMinutes)
        let secondStart = first.last!.1 + awakeMinutes / 60
        let second = asleepStages(from: secondStart, minutes: secondMinutes)
        let lag = 5.0 / 60   // an in-progress record ends a few minutes before the sync that reads it
        var t = -0.5 + 10.0 / 60
        while t <= second.last!.1 + 4 {
            var records: [Stages] = []
            let readA = truncated(first, at: t - lag)
            let bReadable = t >= secondStart + readableAfter / 60
            let readB = bReadable ? truncated(second, at: t - lag) : nil
            if oneRecordPerNight {
                if let readB { records = [readB] } else if let readA { records = [readA] }
            } else {
                records = [readA, readB].compactMap { $0 }
            }
            _ = try await syncAndFlush(records, at: hour(t), store: store, health: health)
            try assertInvariants(store, health, "\(label) at \(String(format: "%.2f", t))", exceptDropped: true)
            t += 10.0 / 60
        }
        try await flush([], at: hour(second.last!.1 + 8), store: store, health: health)
        try assertInvariants(store, health, "\(label) end")

        let longer = secondMinutes > firstMinutes
        if !oneRecordPerNight {
            // Both records reach every sync together: the join rules decide (28f/71b), never 104a.
            XCTAssertEqual(try nightWindows(store), [DateInterval(start: hour(-0.5), end: hour(second.last!.1))], label)
            XCTAssertEqual(breadcrumbs("sleep-demote"), [], label)
        } else if longer && awakeMinutes > 60 {
            try assertPromoted(store, health, first: first, second: second, label)
            XCTAssertEqual(health.nightWrites[key], 2, "\(label): the first part once, the night once")
            XCTAssertEqual(health.napWrites.values.reduce(0, +), 1, "\(label): the nap once")
        } else if longer {
            // Decision 104p: longer, but within the stitch gap (the first part would be no nap): the
            // later sleep is the night all the same, and the first part is dropped.
            try assertDropped(store, health, first: first, second: second, label)
            XCTAssertEqual(health.nightWrites[key], 2, "\(label): the first part once, the night once")
            XCTAssertEqual(health.napWrites.values.reduce(0, +), 0, "\(label): no nap")
        } else {
            // Shorter: 104a never fires, so 58b stands.
            XCTAssertEqual(try nightWindows(store), [Self.span(first)], label)
            XCTAssertEqual(try napRows(store).count, 0, label)
            XCTAssertEqual(health.nightWrites[key], 1, label)
        }
        XCTAssertLessThanOrEqual(breadcrumbs("sleep-demote").count, 1, label)
        UserDefaults().removePersistentDomain(forName: observabilitySuite)
    }

    // MARK: 2b. Decision 104m: the later sleep's start and end jitter between syncs

    /// The B-1 shape, swept: the later sleep's START and END both vary from one sync to the next (a few
    /// minutes either side, as the strap re-stages a record), on top of its growth, before AND after the
    /// new night's Health write, for every combination of: the first part's length, an awakening just
    /// over the stitch gap (62 min, which jitter pulls under it) and longer ones, the later sleep's
    /// length, its in-progress exposure delay, and two jitter orders. One record per night (the shape a
    /// promotion needs). After every sync, besides the invariants: the first part is stored somewhere
    /// (a night or a nap), and everything in Health has a local row.
    func testTheFirstPartIsNeverLostWhileTheLaterSleepJittersOnATenMinuteGrid() async throws {
        ownership.install(.strapOwnsAllTime)
        let orders: [(start: [Double], end: [Double])] = [
            ([0, -5, 3, -2, 5, -4], [0, 3, -2, 2, -3, 1]),
            ([-5, 0, -3, 4, -1, 2], [2, -3, 0, 3, -1, -2]),
        ]
        var combinations = 0
        for firstMinutes in [45.0, 90] {
            for awakeMinutes in [62.0, 75, 150] {
                for secondMinutes in [60.0, 300] {
                    for readableAfter in [5.0, 30] {
                        for (index, order) in orders.enumerated() {
                            combinations += 1
                            try await jitterSweep(firstMinutes: firstMinutes, awakeMinutes: awakeMinutes, secondMinutes: secondMinutes,
                                                  readableAfter: readableAfter, order: order, orderLabel: index)
                        }
                    }
                }
            }
        }
        XCTAssertEqual(combinations, 48)
    }

    private func jitterSweep(firstMinutes: Double, awakeMinutes: Double, secondMinutes: Double, readableAfter: Double,
                             order: (start: [Double], end: [Double]), orderLabel: Int) async throws {
        clearOverlays()
        let label = "jitter: A \(Int(firstMinutes)) min, awake \(Int(awakeMinutes)) min, B \(Int(secondMinutes)) min, "
            + "readable +\(Int(readableAfter)) min, order \(orderLabel)"
        let store = try makeStore()
        let health = FakeHealth()
        let first = asleepStages(from: -0.5, minutes: firstMinutes)
        let firstSpan = Self.span(first)
        let secondStart = first.last!.1 + awakeMinutes / 60
        let second = asleepStages(from: secondStart, minutes: secondMinutes)
        let lag = 5.0 / 60
        var t = -0.5 + 10.0 / 60
        var index = 0
        var firstStored = false
        while t <= second.last!.1 + 4 {
            var records: [Stages] = []
            if t >= secondStart + readableAfter / 60 {
                // The record as re-staged this time: its start and its end moved by a few minutes.
                let startShift = order.start[index % order.start.count] / 60
                let endShift = order.end[index % order.end.count] / 60
                index += 1
                let end = min(t - lag, second.last!.1 + endShift)
                var jittered = second
                jittered[0] = (second[0].0 + startShift, second[0].1, second[0].2)
                jittered[1] = (second[1].0, second.last!.1 + endShift, second[1].2)
                if let read = truncated(jittered, at: end) { records = [read] }
            } else if let readA = truncated(first, at: t - lag) {
                records = [readA]
            }
            _ = try await syncAndFlush(records, at: hour(t), store: store, health: health)
            let at = "\(label) at \(String(format: "%.2f", t))"
            try assertInvariants(store, health, at)
            let stored = try nightWindows(store) + napWindows(store)
            if stored.contains(where: { $0.start < firstSpan.end && firstSpan.start < $0.end }) {
                firstStored = true
            } else if firstStored {
                XCTFail("\(at): the first part is stored nowhere")
            }
            t += 10.0 / 60
        }
        try await flush([], at: hour(second.last!.1 + 8), store: store, health: health)
        try assertInvariants(store, health, "\(label) end")
        XCTAssertTrue(firstStored, label)
        let asleepInFirst = health.samples.filter { $0.owner != .otherSource && $0.stage != .inBed && $0.stage != .awake
            && $0.start < firstSpan.end && firstSpan.start < $0.end }
        XCTAssertFalse(asleepInFirst.isEmpty, "\(label): Health still holds the first part's sleep")
        if secondMinutes > firstMinutes {
            XCTAssertEqual(try napWindows(store), [firstSpan], "\(label): the first part is a nap")
            let night = try nightWindows(store)
            XCTAssertEqual(night.count, 1, label)
            XCTAssertLessThanOrEqual(abs(night.first?.start.timeIntervalSince(hour(secondStart)) ?? .infinity), 5 * 60,
                                     "\(label): the later sleep is the night")
            XCTAssertEqual(store.napsAwaitingDemotionClean(), [], "\(label): cleaned")
        } else {
            XCTAssertEqual(try nightWindows(store), [firstSpan], "\(label): 58b stands")
            XCTAssertEqual(try napRows(store).count, 0, label)
        }
        UserDefaults().removePersistentDomain(forName: observabilitySuite)
    }

    /// The reviewer's R2 probe, ported with all its parameters: the first part 23:00-00:30 written at
    /// 01:00; the later sleep 01:32-07:00 (62 min after it, sleep to sleep) promoted at 07:30; at 07:45,
    /// inside the new night's hold, the strap re-delivers it as 01:27-07:30 (5 min earlier, and grown),
    /// which the merge accepts and whose save runs 76l's prune 57 min from the nap; then syncs at 08:30,
    /// 10:30 and 11:00 and a flush at 14:00. Decision 104m: the nap survives, and Health keeps the first
    /// part's sleep.
    func testAJitteredReDeliveryOfThePromotedNightKeepsTheNap() async throws {
        ownership.install(.strapOwnsAllTime)
        let store = try makeStore()
        let health = FakeHealth()
        _ = try await syncAndFlush([sleepA], at: hour(1), store: store, health: health)       // ends 00:30
        let b: Stages = [(0.5 + 62.0 / 60, 4, light), (4, 7, deep)]                         // 01:32-07:00
        let r = try await syncAndFlush([b], at: hour(7.5), store: store, health: health)
        XCTAssertEqual(r.sleepRound?.demoted, 1, "promoted")
        XCTAssertEqual(try napWindows(store), [Self.span(sleepA)], "the first part is a nap")
        let jittered: Stages = [(0.5 + 57.0 / 60, 4, light), (4, 7.5, deep)]                // 01:27-07:30 (start jitter + growth)
        _ = try await syncAndFlush([jittered], at: hour(7.75), store: store, health: health)
        XCTAssertEqual(try nightWindows(store), [DateInterval(start: hour(0.5 + 57.0 / 60), end: hour(7.5))], "the jittered copy WAS stored (non-vacuous)")
        XCTAssertEqual(try napWindows(store), [Self.span(sleepA)], "the nap survives the jittered re-delivery")
        for t in [8.5, 10.5, 11] { _ = try await syncAndFlush([jittered], at: hour(t), store: store, health: health) }
        try await flush([], at: hour(14), store: store, health: health)
        let asleepInA = health.samples.filter { $0.start < hour(0.5) && $0.end > hour(-1) && $0.stage != .inBed && $0.stage != .awake }
        XCTAssertFalse(asleepInA.isEmpty, "Health still holds the first part's sleep (as a nap or the old night)")
        XCTAssertEqual(try napWindows(store), [Self.span(sleepA)], "the first part is stored as the nap")
        XCTAssertTrue(health.samples.contains { if case .nap(hour(-1), _) = $0.owner { return true }; return false }, "and written as one")
        try assertInvariants(store, health, "R2")
    }

    /// Decision 104m keeps overlap as it was: a re-delivery of the promoted night that now OVERLAPS the
    /// demoted nap prunes it, exactly as any night prunes an auto nap it overlaps.
    func testAnOverlappingReDeliveryStillPrunesTheDemotedNap() async throws {
        ownership.install(.strapOwnsAllTime)
        let store = try makeStore()
        let health = FakeHealth()
        _ = try await syncAndFlush([sleepA], at: hour(1), store: store, health: health)
        _ = try await syncAndFlush([sleepB], at: hour(8 + 5.0 / 60), store: store, health: health)
        XCTAssertEqual(try napWindows(store), [Self.span(sleepA)], "promoted, the night still in its hold")
        let overlapping: Stages = [(0, 4, light), (4, 8, deep)]                              // 00:00-08:00, over the nap's end
        _ = try sync([overlapping], at: hour(8.25), store: store)
        XCTAssertEqual(try nightWindows(store), [Self.span(overlapping)], "stored over the promoted night")
        XCTAssertEqual(try napRows(store).count, 0, "overlap still prunes it")
    }

    // MARK: 3. What must not change

    /// A thinner, equal, shorter, re-staged or jittered re-delivery of the written night, and a later
    /// sleep shorter than the written part, are still kept out by 58b: nothing demoted, nothing written.
    func testShorterEqualAndOverlappingReDeliveriesAreStillKeptOut() async throws {
        let shorterLater: Stages = [(3, 3.75, light)]                       // 45 min < 90
        let equalLater: Stages = [(3, 4.5, light)]                           // 90 min = 90
        let restaged: Stages = [(-1 + 2.0 / 60, 0, deep), (0, 0.5 + 2.0 / 60, light)] // re-staged, 2 min later
        let jittered: Stages = [(-1 + 3.0 / 60, 0.5 + 4.0 / 60, light)]      // a few minutes either side
        let overlappingLonger: Stages = [(-2, -0.5, light), (-0.5, 0.5, deep)] // starts earlier, same end
        for (label, later) in [("shorter", shorterLater), ("equal", equalLater), ("re-staged", restaged),
                               ("jittered", jittered), ("overlapping, longer", overlappingLonger)] {
            clearOverlays()
            ownership.install(.strapOwnsAllTime)
            let store = try makeStore()
            let health = FakeHealth()
            _ = try await syncAndFlush([sleepA], at: hour(1), store: store, health: health)
            let before = try nightWindows(store)
            let writes = health.writes
            let result = try await syncAndFlush([later], at: hour(9), store: store, health: health)
            try await flush([], at: hour(13), store: store, health: health)
            XCTAssertEqual(try nightWindows(store), before, label)
            XCTAssertEqual(try napRows(store).count, 0, label)
            XCTAssertEqual(health.writes, writes, "\(label): nothing written")
            XCTAssertEqual(result.sleepRound?.demoted, 0, label)
            XCTAssertEqual(breadcrumbs("sleep-demote"), [], label)
            try assertInvariants(store, health, label)
        }
    }

    /// An in-progress later sleep, shorter than the written part on the early sync and longer later:
    /// no demotion while it is shorter, the right one once it is longer, and one write of the new night
    /// once it has settled (the in-progress copies are never written).
    func testAnInProgressLaterSleepIsPromotedOnlyOnceLongerAndWrittenOnce() async throws {
        ownership.install(.strapOwnsAllTime)
        let store = try makeStore()
        let health = FakeHealth()
        _ = try await syncAndFlush([sleepA], at: hour(1), store: store, health: health)
        let early = try await syncAndFlush([truncated(sleepB, at: 3.5)!], at: hour(3.5 + 5.0 / 60), store: store, health: health)
        XCTAssertEqual(early.sleepRound?.demoted, 0, "60 min asleep, not longer than 90")
        XCTAssertEqual(early.sleepRound?.keptOut58b, 1)
        XCTAssertEqual(try nightWindows(store), [Self.span(sleepA)])
        let longer = try await syncAndFlush([truncated(sleepB, at: 5)!], at: hour(5 + 5.0 / 60), store: store, health: health)
        XCTAssertEqual(longer.sleepRound?.demoted, 1)
        XCTAssertEqual(try nightWindows(store), [DateInterval(start: hour(2.5), end: hour(5))])
        XCTAssertEqual(health.nightWrites[key], 1, "the in-progress night is not written")
        try assertInvariants(store, health, "in progress")
        for t in [6.0, 7, 8 + 5.0 / 60] {
            _ = try await syncAndFlush([truncated(sleepB, at: t - 5.0 / 60)!], at: hour(t), store: store, health: health)
            try assertInvariants(store, health, "growing \(t)")
        }
        XCTAssertEqual(health.nightWrites[key], 1, "nothing written while it grows")
        _ = try await syncAndFlush([sleepB], at: hour(8.5), store: store, health: health)
        _ = try await syncAndFlush([sleepB], at: hour(9.5), store: store, health: health)
        try assertPromoted(store, health, first: sleepA, second: sleepB, "settled")
        XCTAssertEqual(health.nightWrites[key], 2, "one write of the new night")
        XCTAssertEqual(breadcrumbs("sleep-demote").count, 1)
    }

    /// A manually edited written night is never demoted, and neither is a night the ring keeps.
    func testAnEditedNightOrTheRingsNightIsNeverDemoted() async throws {
        do {
            ownership.install(.strapOwnsAllTime)
            let store = try makeStore()
            let health = FakeHealth()
            _ = try await syncAndFlush([sleepA], at: hour(1), store: store, health: health)
            let row = try XCTUnwrap(try nightRows(store).first)
            row.isManuallyEdited = true
            row.editedInBedStart = hour(-1)
            row.editedInBedEnd = hour(0.5)
            try store.context.save()
            let result = try await syncAndFlush([sleepB], at: hour(9), store: store, health: health)
            XCTAssertEqual(result.sleepRound?.demoted, 0)
            XCTAssertEqual(try nightWindows(store), [Self.span(sleepA)])
            XCTAssertEqual(try napRows(store).count, 0)
            XCTAssertEqual(breadcrumbs("sleep-demote"), [])
        }
        do {
            clearOverlays()
            // The ring went to bed with the first part; the strap was chosen during the awakening.
            ownership.install(DeviceOwnershipLog(entries: [.init(family: .ringConn, since: .distantPast),
                                                           .init(family: .zeppOS, since: hour(1.5))]))
            let store = try makeStore()
            let health = FakeHealth()
            let segments = [SleepSegment(start: hour(-1), end: hour(0.5), stage: .inBed),
                            SleepSegment(start: hour(-1), end: hour(0.5), stage: .asleepCore)]
            var extras = LocalStore.SleepNightExtras()
            extras.hypnogram = segments
            _ = try store.saveSleepSummary(SleepStaging.summary(segments), night: key, inBedStart: hour(-1), inBedEnd: hour(0.5),
                                           sleepOnset: hour(-1), sleepWake: hour(0.5), extras: extras)
            store.setMirroredNight(night: key, signature: HealthKitWriter.sleepSignature(segments), spanStart: hour(-1), spanEnd: hour(0.5))
            let result = try sync([sleepB], at: hour(9), store: store)
            XCTAssertEqual(result.sleepRound?.demoted ?? 0, 0)
            XCTAssertEqual(try nightWindows(store), [DateInterval(start: hour(-1), end: hour(0.5))], "the ring's night stands")
            XCTAssertEqual(try napRows(store).count, 0)
            XCTAssertEqual(breadcrumbs("sleep-demote"), [])
        }
    }

    /// A ring-only install (empty ownership log): the strap's sync stores nothing, demotes nothing,
    /// leaves no breadcrumb and no ledger, and rewinds no watermark.
    func testRingOnlyNothingIsDemotedOrReDerived() async throws {
        ownership.install(DeviceOwnershipLog())
        let store = try makeStore()
        background = true
        let result = try sync([sleepB], at: hour(9), store: store)
        XCTAssertEqual(result.nights.count, 0)
        XCTAssertEqual(try nightRows(store).count, 0)
        XCTAssertEqual(breadcrumbs("sleep-demote") + breadcrumbs("sleep-reheal"), [])
        XCTAssertNil(UserDefaults.standard.data(forKey: StrapSleepRehealLedger.key(device: timeline)))
        XCTAssertEqual(store.napsAwaitingDemotionClean(), [])
    }

    // MARK: 104b: the nap survives the new night's own save

    /// `saveNap` refuses a nap overlapping a stored night: the demoted part is disjoint from the new
    /// night, so it is stored. And the new night's every later save runs 76l's prune (60 min from its
    /// SLEEP): the stitch left the two apart by more than that, so the nap is never pruned, at the
    /// smallest awakening that still demotes (61 min) as at a long one.
    func testTheDemotedNapSurvivesTheNewNightsOwnSaves() async throws {
        for awakeMinutes in [61.0, 120] {
            clearOverlays()
            ownership.install(.strapOwnsAllTime)
            let store = try makeStore()
            let health = FakeHealth()
            let second = asleepStages(from: 0.5 + awakeMinutes / 60, minutes: 300)
            _ = try await syncAndFlush([sleepA], at: hour(1), store: store, health: health)
            _ = try await syncAndFlush([second], at: hour(second.last!.1 + 0.5), store: store, health: health)
            XCTAssertEqual(try napWindows(store), [Self.span(sleepA)], "\(awakeMinutes): stored as a nap")
            // The night saved again and again (its re-deliveries, and `finishSync`'s re-save).
            for extra in [1.0, 2, 3] {
                _ = try await syncAndFlush([second], at: hour(second.last!.1 + extra), store: store, health: health)
            }
            XCTAssertEqual(try napWindows(store), [Self.span(sleepA)], "\(awakeMinutes): never pruned")
            try assertPromoted(store, health, first: sleepA, second: second, "\(awakeMinutes)")
        }
        // At 60 minutes or less the first part would be the night's own (no nap, 76l). Decision 104p: the
        // later sleep is the night all the same; 104r: at exactly 60 min the gap is inside the jitter
        // band, so the first part is kept as the nap rather than dropped.
        clearOverlays()
        let store = try makeStore()
        let health = FakeHealth()
        let close = asleepStages(from: 1.5, minutes: 300)
        _ = try await syncAndFlush([sleepA], at: hour(1), store: store, health: health)
        _ = try await syncAndFlush([close], at: hour(7), store: store, health: health)
        XCTAssertEqual(try nightWindows(store), [Self.span(close)])
        XCTAssertEqual(try napWindows(store), [Self.span(sleepA)])
    }

    // MARK: 4. The Health delete, adversarially

    /// The first part written, then promoted with its clean FAILING (a locked phone): the old span stays
    /// remembered and the nap held, so a neighbour can be put beside the span before the retry. The
    /// write id of the old night's samples.
    private func promotedWithHeldClean(_ store: LocalStore, _ health: FakeHealth) async throws -> Int {
        _ = try await syncAndFlush([sleepA], at: hour(1), store: store, health: health)
        let oldWrite = health.writes
        health.failDeletes = true
        _ = try await syncAndFlush([sleepB], at: hour(8.5), store: store, health: health)
        XCTAssertEqual(store.napsAwaitingDemotionClean(), [hour(-1)], "held for the retry")
        return oldWrite
    }

    /// The retry: a flush that still fails (anything the neighbour has to write is written), then one
    /// that succeeds. Afterwards the old night's samples are gone (the delete ran) and the nap is written.
    private func retryTheClean(_ store: LocalStore, _ health: FakeHealth, oldWrite: Int, _ label: String,
                               file: StaticString = #filePath, line: UInt = #line) async throws {
        try await flush([], at: hour(8.75), store: store, health: health)
        health.failDeletes = false
        try await flush([], at: hour(9), store: store, health: health)
        XCTAssertFalse(health.samples.contains { $0.owner == .night(key, write: oldWrite) }, "\(label): the old night's samples are deleted",
                       file: file, line: line)
        XCTAssertTrue(health.samples.contains { if case .nap(hour(-1), _) = $0.owner { return true }; return false },
                      "\(label): the nap is written", file: file, line: line)
        XCTAssertEqual(store.napsAwaitingDemotionClean(), [], label, file: file, line: line)
    }

    private func count(_ owner: FakeHealth.Owner, in health: FakeHealth) -> Int { health.samples.filter { $0.owner == owner }.count }

    /// Decision 104o (S-2), each fence of the demoted span's clean pinned by its own assertion. In
    /// production, 104b's nap pre-check already refuses a promotion when any stored or edited night lies
    /// within 60 min of the first part, so no delete is ever scheduled beside one; these neighbours are
    /// put there AFTER the promotion (a night another device stored late, an edit), which is when only
    /// the fences stand. Each touches the span (the delete's predicate is not strict at its edges).
    ///
    /// Fence 1, a stored night's recorded window: the ring's night, written by OpenCircuit (so this app
    /// could delete it), ending exactly where the span starts.
    func testTheCleanSparesAStoredNightTouchingTheSpan() async throws {
        ownership.install(DeviceOwnershipLog(entries: [.init(family: .ringConn, since: .distantPast),
                                                       .init(family: .zeppOS, since: hour(-1))]))
        let store = try makeStore()
        let health = FakeHealth()
        let oldWrite = try await promotedWithHeldClean(store, health)
        let ringNight = [SleepSegment(start: hour(-4), end: hour(-1), stage: .asleepCore)]
        var extras = LocalStore.SleepNightExtras()
        extras.hypnogram = ringNight
        let ringKey = Calendar.current.startOfDay(for: hour(-4))
        _ = try store.saveSleepSummary(SleepStaging.summary(ringNight), night: ringKey, inBedStart: hour(-4), inBedEnd: hour(-1),
                                       sleepOnset: hour(-4), sleepWake: hour(-1), extras: extras)
        let ringWrite = health.add(ringNight) { .night(ringKey, write: $0) }.count
        XCTAssertEqual(ringWrite, 1)
        let owner = health.samples.last!.owner
        try await retryTheClean(store, health, oldWrite: oldWrite, "stored night")
        XCTAssertEqual(count(owner, in: health), 1, "the stored night's samples are spared")
    }

    /// Fence 2, a stored night's mirror span: the evening before's night, whose Health write (its mirror
    /// record's span) reaches past its row to the span's start.
    func testTheCleanSparesANightsWrittenSpanTouchingTheSpan() async throws {
        ownership.install(.strapOwnsAllTime)
        let store = try makeStore()
        let health = FakeHealth()
        let oldWrite = try await promotedWithHeldClean(store, health)
        let prev = [SleepSegment(start: hour(-7), end: hour(-5), stage: .asleepCore)]
        var extras = LocalStore.SleepNightExtras()
        extras.hypnogram = prev
        let prevKey = Calendar.current.startOfDay(for: hour(-7))
        _ = try store.saveSleepSummary(SleepStaging.summary(prev), night: prevKey, inBedStart: hour(-7), inBedEnd: hour(-5),
                                       sleepOnset: hour(-7), sleepWake: hour(-5), extras: extras, device: timeline)
        store.setMirroredNight(night: prevKey, signature: "earlier", spanStart: hour(-7), spanEnd: hour(-1))
        _ = health.add([SleepSegment(start: hour(-3), end: hour(-1), stage: .asleepCore)]) { .night(prevKey, write: $0) }
        let owner = health.samples.last!.owner
        try await retryTheClean(store, health, oldWrite: oldWrite, "mirror span")
        XCTAssertEqual(count(owner, in: health), 1, "what the earlier night wrote is spared")
    }

    /// Fence 3, an edited night's window: the promoted night edited back to the first part's end, its
    /// edited picture's samples there.
    func testTheCleanSparesAnEditedWindowTouchingTheSpan() async throws {
        ownership.install(.strapOwnsAllTime)
        let store = try makeStore()
        let health = FakeHealth()
        let oldWrite = try await promotedWithHeldClean(store, health)
        let row = try XCTUnwrap(try nightRows(store).first)
        row.isManuallyEdited = true
        row.editedInBedStart = hour(0.5)
        row.editedInBedEnd = hour(8)
        try store.context.save()
        _ = health.add([SleepSegment(start: hour(0.5), end: hour(2.5), stage: .asleepCore)]) { .night(self.key, write: $0) }
        let owner = health.samples.last!.owner
        try await retryTheClean(store, health, oldWrite: oldWrite, "edited window")
        XCTAssertEqual(count(owner, in: health), 1, "the edited night's samples are spared")
    }

    /// Fence 4, another nap's written span: a strap nap that wrote from the span's end and has since
    /// shrunk to start later (its window no longer touches the span; what it wrote does).
    func testTheCleanSparesAnotherNapsWrittenSpanTouchingTheSpan() async throws {
        ownership.install(.strapOwnsAllTime)
        let store = try makeStore()
        let health = FakeHealth()
        let oldWrite = try await promotedWithHeldClean(store, health)
        try store.saveNap(start: hour(0.75), end: hour(1.25), asleepMin: 30, isLongNap: false, family: .zeppOS)
        let nap = try XCTUnwrap(try napRows(store).first { $0.start == hour(0.75) })
        nap.healthWritten = true
        nap.healthWrittenStart = hour(0.5)
        nap.healthWrittenEnd = hour(1.25)
        try store.context.save()
        _ = health.add([SleepSegment(start: hour(0.5), end: hour(1.25), stage: .asleepCore)]) { .nap(hour(0.75), write: $0) }
        let owner = health.samples.last!.owner
        try await retryTheClean(store, health, oldWrite: oldWrite, "nap written span")
        XCTAssertEqual(count(owner, in: health), 1, "the other nap's write is spared")
    }

    /// Fence 5, another nap's window: a nap the person added right after the first part, touching it,
    /// written by the ordinary nap flush.
    func testTheCleanSparesAManualNapTouchingTheSpan() async throws {
        ownership.install(.strapOwnsAllTime)
        let store = try makeStore()
        let health = FakeHealth()
        let oldWrite = try await promotedWithHeldClean(store, health)
        try store.saveNap(start: hour(0.5), end: hour(1), asleepMin: 30, isLongNap: false, family: .zeppOS)
        let manual = try XCTUnwrap(try napRows(store).first { $0.start == hour(0.5) })
        manual.isManuallyAdded = true
        try store.context.save()
        try await retryTheClean(store, health, oldWrite: oldWrite, "manual nap")
        XCTAssertEqual(health.samples.filter { if case .nap(hour(0.5), _) = $0.owner { return true }; return false }.count, 1,
                       "the manual nap's write is spared")
    }

    /// Not a fence of ours: another source's sleep inside the span is never deleted (HealthKit deletes
    /// only this app's samples); the fake holds to that rule.
    func testTheCleanNeverDeletesAnotherSourcesSleep() async throws {
        ownership.install(.strapOwnsAllTime)
        let store = try makeStore()
        let health = FakeHealth()
        let oldWrite = try await promotedWithHeldClean(store, health)
        health.addOtherSource(DateInterval(start: hour(-0.5), end: hour(0)))
        try await retryTheClean(store, health, oldWrite: oldWrite, "another source")
        XCTAssertEqual(health.samples.filter { $0.owner == .otherSource }.count, 1)
    }

    /// A clean that fails keeps the span (and the nap's write waits); the retry recomputes the pieces
    /// against the rows then, and the span is consumed exactly once. Past 14 days it is dropped.
    func testAFailedCleanIsRetriedAndTheSpanIsConsumedOnceOrDroppedAfterFourteenDays() async throws {
        ownership.install(.strapOwnsAllTime)
        let store = try makeStore()
        let health = FakeHealth()
        _ = try await syncAndFlush([sleepA], at: hour(1), store: store, health: health)
        health.failDeletes = true
        _ = try await syncAndFlush([sleepB], at: hour(8.5), store: store, health: health)
        XCTAssertEqual(store.napsAwaitingDemotionClean(), [hour(-1)], "kept until the delete succeeds")
        XCTAssertEqual(health.napWrites.values.reduce(0, +), 0, "the nap's write waits for the clean")
        XCTAssertEqual(health.nightWrites[key], 2, "the new night is written; the old one stays until the delete succeeds")
        health.failDeletes = false
        try await flush([], at: hour(9), store: store, health: health)
        try assertPromoted(store, health, first: sleepA, second: sleepB, "retried")
        XCTAssertNil(UserDefaults.standard.array(forKey: LocalStore.prunedNapHealthSpansKey), "consumed")
        var pieces = 0
        await HealthKitWriter.cleanPrunedNaps(store: store, now: hour(10), delete: { _ in pieces += 1; return true })
        XCTAssertEqual(pieces, 0, "exactly once")

        // The 14-day drop.
        clearOverlays()
        let other = try makeStore()
        let health2 = FakeHealth()
        _ = try await syncAndFlush([sleepA], at: hour(1), store: other, health: health2)
        health2.failDeletes = true
        _ = try await syncAndFlush([sleepB], at: hour(8.5), store: other, health: health2)
        XCTAssertEqual(other.prunedNapHealthCleanWork(now: hour(0.5 + 14 * 24 - 1)).count, 1)
        XCTAssertEqual(other.prunedNapHealthCleanWork(now: hour(0.5 + 14 * 24 + 1)).count, 0)
        XCTAssertEqual(other.napsAwaitingDemotionClean(), [])
    }

    /// Never delete first: while the new night isn't written (inside its settle margin), the old span
    /// is not cleaned and the nap is not written, so Health keeps the old night, never a hole.
    func testTheOldSpanIsNotCleanedBeforeTheNewNightIsWritten() async throws {
        ownership.install(.strapOwnsAllTime)
        let store = try makeStore()
        let health = FakeHealth()
        _ = try await syncAndFlush([sleepA], at: hour(1), store: store, health: health)
        _ = try await syncAndFlush([sleepB], at: hour(8 + 5.0 / 60), store: store, health: health)
        XCTAssertEqual(try nightWindows(store), [Self.span(sleepB)], "promoted locally")
        XCTAssertEqual(health.nightWrites[key], 1, "inside its margin: not written yet")
        XCTAssertFalse(health.samples.filter { if case .night = $0.owner { return true }; return false }.isEmpty, "the old night stays")
        XCTAssertEqual(health.napWrites.count, 0)
        try assertInvariants(store, health, "held")
        _ = try await syncAndFlush([sleepB], at: hour(8.5), store: store, health: health)
        try assertPromoted(store, health, first: sleepA, second: sleepB, "written")
    }

    // MARK: 5. 104e: the self-heal

    /// A night stranded before this build (the first part in Health, the later sleep stored nowhere) and
    /// now out of the plan's regular re-fetch: the next background wake rewinds the sleep fetch once,
    /// the strap re-delivers the later sleep and 104a promotes it, with no user action. The ledger
    /// holds: no second rewind on the next wakes, and a foreground sync never sweeps.
    func testAStrandedNightHealsOnTheNextBackgroundWakeAndOnlyOnce() async throws {
        ownership.install(.strapOwnsAllTime)
        let store = try makeStore()
        let health = FakeHealth()
        _ = try await syncAndFlush([sleepA], at: hour(1), store: store, health: health)
        // Two days on: the strap's record for the night is the later sleep alone, and the plan's own
        // window (the temperature watermark less 24 h) starts after it.
        let later = 48.0
        try store.setHelioFetchCursor(.temperature, to: hour(later - 2), device: timeline)
        try store.setHelioFetchCursor(.sleepSession, to: hour(later - 2), device: timeline)
        _ = try await syncAndFlush([sleepB], at: hour(later), store: store, health: health, bySince: true)
        XCTAssertEqual(try nightWindows(store), [Self.span(sleepA)], "a foreground sync re-derives nothing")
        XCTAssertEqual(breadcrumbs("sleep-reheal"), [])

        background = true
        _ = try await syncAndFlush([sleepB], at: hour(later + 1), store: store, health: health, bySince: true)
        try assertPromoted(store, health, first: sleepA, second: sleepB, "healed")
        XCTAssertEqual(breadcrumbs("sleep-reheal"), ["REDERIVE trigger=opportunistic night=09-20"])
        XCTAssertEqual(lastDevice?.fetchSinces.first { $0.type == .sleepSession }?.since,
                       Int64(key.addingTimeInterval(-86_400).timeIntervalSince1970), "rewound to the day before the key")

        for t in [later + 2, later + 3] {
            _ = try await syncAndFlush([sleepB], at: hour(t), store: store, health: health, bySince: true)
            XCTAssertGreaterThan(lastDevice?.fetchSinces.first { $0.type == .sleepSession }?.since ?? 0,
                                 Int64(hour(sleepB.first!.0).timeIntervalSince1970), "\(t): no second rewind")
        }
        XCTAssertEqual(breadcrumbs("sleep-reheal").count, 1, "at most once per night key")
        try assertInvariants(store, health, "after")
    }

    /// A night that still cannot be healed (the strap no longer has the later sleep) is re-derived once
    /// and then never again; a night older than the plan's reach, or one that began before the strap's
    /// current ownership start, is left alone (no rewind before it).
    func testAnUnhealableNightIsReDerivedOnceAndNothingReachesPastTheWindowOrOwnership() async throws {
        ownership.install(.strapOwnsAllTime)
        let store = try makeStore()
        let health = FakeHealth()
        _ = try await syncAndFlush([sleepA], at: hour(1), store: store, health: health)
        try store.setHelioFetchCursor(.temperature, to: hour(46), device: timeline)
        try store.setHelioFetchCursor(.sleepSession, to: hour(46), device: timeline)
        background = true
        for t in [48.0, 49, 50] { _ = try sync([], at: hour(t), store: store, bySince: true) }
        XCTAssertEqual(breadcrumbs("sleep-reheal").count, 1, "once, then the ledger holds")
        XCTAssertEqual(try nightWindows(store), [Self.span(sleepA)])

        // The strap chosen after the night: its records are the ring's time; nothing is rewound before
        // the ownership start.
        clearOverlays()
        UserDefaults().removePersistentDomain(forName: observabilitySuite)
        ownership.install(.strapOwnsAllTime)
        let owned = try makeStore()
        _ = try await syncAndFlush([sleepA], at: hour(1), store: owned, health: FakeHealth())
        ownership.install(DeviceOwnershipLog(entries: [.init(family: .ringConn, since: .distantPast),
                                                       .init(family: .zeppOS, since: hour(30))]))
        try owned.setHelioFetchCursor(.temperature, to: hour(46), device: timeline)
        try owned.setHelioFetchCursor(.sleepSession, to: hour(46), device: timeline)
        _ = try sync([sleepB], at: hour(48), store: owned, bySince: true)
        XCTAssertEqual(breadcrumbs("sleep-reheal"), [])
        let since = lastDevice?.fetchSinces.first { $0.type == .sleepSession }?.since ?? 0
        XCTAssertGreaterThanOrEqual(since, Int64(hour(30).timeIntervalSince1970) - 60, "never before the ownership start")

        // Past the plan's reach (30 days): the pure rule refuses it.
        XCTAssertNil(HelioFetchPlan.sleepRehealCursor(nightKeys: [key], plannedSince: hour(31 * 24), now: hour(31 * 24 + 12), notBefore: nil))
    }

    /// 104e (i): a sleep kept out by 58b that is longer than its key's stored night, where 104a can't
    /// promote it (it overlaps the first part and ends only 5 min later: no extension, and no disjoint
    /// sleep to promote), is re-derived once on the next sync and never again: the strap re-delivers the
    /// same record, so it is still kept out (the measured mechanism: a relaunch would derive the same),
    /// and the ledger stops it repeating.
    func testADetectedKeptOutLongerSleepIsReDerivedOnceAndNotOnEveryWake() async throws {
        ownership.install(.strapOwnsAllTime)
        let store = try makeStore()
        let health = FakeHealth()
        let close: Stages = [(-1, 0.5 + 5.0 / 60, deep)]   // 95 min asleep, over the written 90
        _ = try await syncAndFlush([sleepA], at: hour(1), store: store, health: health)
        let kept = try await syncAndFlush([close], at: hour(7), store: store, health: health, bySince: true)
        XCTAssertEqual(kept.sleepRound?.keptOut58b, 1)
        XCTAssertEqual(kept.sleepRound?.demoted, 0)
        XCTAssertEqual(breadcrumbs("sleep-reheal"), [])
        for t in [7.5, 8, 9] {
            _ = try await syncAndFlush([close], at: hour(t), store: store, health: health, bySince: true)
        }
        XCTAssertEqual(breadcrumbs("sleep-reheal"), ["REDERIVE trigger=detected night=09-20"], "once")
        XCTAssertEqual(try nightWindows(store), [Self.span(sleepA)], "still the written night")
        XCTAssertEqual(StrapSleepRehealLedger.load(device: timeline).done, [key])
        XCTAssertEqual(StrapSleepRehealLedger.load(device: timeline).pending, [:])
        try await flush([], at: hour(12), store: store, health: health)
        try assertInvariants(store, health, "detected")
    }

    // MARK: 104n / 104o: the evidence of record, and the demoting line's redaction shape

    /// Decision 104n: the evidence of record for a demotion is the unbudgeted `sleep-demote`
    /// breadcrumb. Syncs at 01:00, 02:00, 03:00, 04:00, 05:00, 06:00, 07:00 and 08:30, the promotion at
    /// 05:00: the sleep-round line's 12 h budget (4 lines, 72c) is spent by 04:00, so the demoting
    /// sync's line is dropped, and `sleep-demote` still reaches the diagnostics export and the
    /// activity-log export.
    func testADemotionLeavesSleepDemoteInBothExportsWhenTheRoundLineIsBudgetedOut() async throws {
        ownership.install(.strapOwnsAllTime)
        let store = try makeStore()
        let health = FakeHealth()
        let suite = observabilitySuite + ".crumbs"
        let defaults = UserDefaults(suiteName: suite)!
        var now = hour(1)
        let crumbs = HelioBreadcrumbs(observability: observability, defaults: defaults, clock: { now })
        var demotedAt: [Double] = []
        for t in [1.0, 2, 3, 4, 5, 6, 7, 8.5] {
            now = hour(t)
            let records: [Stages] = t < 2.5 ? [sleepA] : (t < 8 ? [truncated(sleepB, at: t - 5.0 / 60)!] : [sleepB])
            let r = try await syncAndFlush(records, at: hour(t), store: store, health: health)
            if let summary = r.sleepRound {
                if summary.demoted > 0 { demotedAt.append(t) }
                crumbs.strapSleepRound(summary)
            }
        }
        XCTAssertEqual(demotedAt, [5], "the promotion at 05:00")
        let lines = observability.metricRecords().filter { $0.source == HelioBreadcrumbs.source }.map(\.detail)
        XCTAssertEqual(lines.filter { $0.hasPrefix("sleep round:") }.count, 4, "the line's budget")
        XCTAssertFalse(lines.contains { $0.contains("demoted=") }, "the demoting line was budgeted out (non-vacuous)")
        let bundle = DiagnosticsReport.buildForStrap(firmware: nil, hardware: nil, observability: observability, now: hour(9))
        XCTAssertTrue(bundle.contains("sleep-demote  DEMOTED night=09-20 written=23:00–00:30 incoming=02:30–04:55"), bundle)
        let log = ActivityLogExport.machineLines(periodLabel: "all", records: [], metricRecords: observability.metricRecords(), now: hour(9))
        XCTAssertTrue(log.contains { $0.contains("sleep-demote") && $0.contains("DEMOTED night=09-20") }, "\(log)")
        UserDefaults().removePersistentDomain(forName: suite)
    }

    /// Decision 104o (S-1): the redaction guard of `DeviceOwnershipAppTests` (no clock time; every
    /// number blanked leaves fixed wording), applied to a line that DOES carry `demoted=`.
    func testADemotingSleepRoundLineHoldsNoClockTimeAndNoSampleValue() async throws {
        ownership.install(.strapOwnsAllTime)
        let store = try makeStore()
        let health = FakeHealth()
        _ = try await syncAndFlush([sleepA], at: hour(1), store: store, health: health)
        let morning = try await syncAndFlush([sleepB], at: hour(8.5), store: store, health: health)
        let line = try XCTUnwrap(morning.sleepRound?.text)
        XCTAssertEqual(morning.sleepRound?.demoted, 1, "a demoting line (non-vacuous)")
        XCTAssertNil(line.range(of: #"\d{1,2}:\d{2}"#, options: .regularExpression), "no clock time: \(line)")
        let skeleton = line.replacingOccurrences(of: #"\d+"#, with: "N", options: .regularExpression)
        XCTAssertEqual(skeleton, "sleep round: records=N staged=N nights=N (joined N) outcomes: inserted=N updated=N keptFuller=N "
            + "ownedByOther=N keyCollision=N manualEdit=N keptOutNb=N demoted=N other=N; naps: stored=N unsettled=N tooShort=N; "
            + "endsAfterNewestNight=N; activity sleep min outside sessions (N h)=N")
    }

    // MARK: 104m: the nearness exemption is scoped to the demoted nap, not every nap of that night

    /// Decision 104m (round 2, R2-B1): the exemption that keeps a promotion-created nap out of its own
    /// night's nearness prune (`strapProximity > 0 && !demoted.contains(nap.start)`) must not leak to
    /// every OTHER auto nap of a night that happens to have a demoted nap. Two ordinary strap auto naps
    /// are placed within 60 min of the promoted night (one between the two parts, one right after it) next
    /// to the demoted nap itself; only the demoted nap must survive the night's next save, and the only
    /// exemption mark written must be the demoted nap's own. A second check: a mark planted for a
    /// DIFFERENT night key (same clock time, different day) must exempt nothing, because the mark is keyed
    /// by the promoted night's day, not by the nap's start time alone.
    func testTheNearnessExemptionIsScopedToOnlyTheDemotedNapNotEveryAutoNapOfThatNight() async throws {
        ownership.install(.strapOwnsAllTime)
        let store = try makeStore()
        let health = FakeHealth()
        _ = try await syncAndFlush([sleepA], at: hour(1), store: store, health: health)
        let b: Stages = [(0.5 + 62.0 / 60, 4, light), (4, 7, deep)]
        let r = try await syncAndFlush([b], at: hour(7.5), store: store, health: health)
        XCTAssertEqual(r.sleepRound?.demoted, 1)
        try store.saveNap(start: hour(0.75), end: hour(1.1), asleepMin: 21, isLongNap: false, family: .zeppOS)
        try store.saveNap(start: hour(7.5), end: hour(8), asleepMin: 30, isLongNap: false, family: .zeppOS)
        XCTAssertEqual(try napRows(store).count, 3, "both ordinary naps stored (non-vacuous)")
        let grown: Stages = [(0.5 + 62.0 / 60, 4, light), (4, 7 + 10.0 / 60, deep)]
        _ = try await syncAndFlush([grown], at: hour(8.25), store: store, health: health)
        XCTAssertEqual(try nightWindows(store), [Self.span(grown)], "accepted")
        XCTAssertEqual(try napWindows(store), [Self.span(sleepA)], "only the demoted nap survives")
        XCTAssertEqual(exemptMarks().map { $0[0] }, [hour(-1).timeIntervalSince1970], "one mark, the demoted nap's own")
        // An ordinary nap stored AT the same place as a marked start for ANOTHER night key is not exempt:
        // the mark is keyed by the promoted night's day.
        clearOverlays()
        let other = try makeStore()
        UserDefaults.standard.set([[hour(-1).timeIntervalSince1970, key.addingTimeInterval(-86_400).timeIntervalSince1970]],
                                  forKey: LocalStore.demotedNapNearnessExemptKey)
        try other.saveNap(start: hour(-1), end: hour(0.5), asleepMin: 90, isLongNap: false, family: .zeppOS)
        _ = try saveStrapNight(other, from: hour(1), to: hour(7.5))
        XCTAssertEqual(try napRows(other).count, 0, "a mark for another night exempts nothing here")
    }

    // MARK: 6. Decision 104p: a first part that can't be a nap is dropped

    /// The later sleep 45 min after `sleepA` (inside `napGap`, so `sleepA` can't be a nap beside it):
    /// 01:15–08:00, 405 min asleep.
    private static let closeLater: Stages = [(1.25, 4, light), (4, 8, deep)]

    /// Too short: a 15-min first part (under `minNapLength`) is written as the night. The later, longer
    /// sleep becomes the night all the same, and the first part is dropped: no nap row, its Health
    /// write cleaned once the new night is written, one breadcrumb that says so, no nearness mark (there
    /// is no nap), and nothing more on any re-delivery.
    func testAFirstPartTooShortToBeANapIsDroppedAndTheLaterSleepIsTheNight() async throws {
        ownership.install(.strapOwnsAllTime)
        let store = try makeStore()
        let health = FakeHealth()
        let short: Stages = [(-10.0 / 60, 5.0 / 60, light)]   // 15 min
        _ = try await syncAndFlush([short], at: hour(1), store: store, health: health)
        XCTAssertEqual(try nightWindows(store), [Self.span(short)])
        XCTAssertEqual(health.nightWrites[key], 1, "the first part reached Health")

        let morning = try await syncAndFlush([sleepB], at: hour(8.5), store: store, health: health)
        try assertInvariants(store, health, "after B")
        try assertDropped(store, health, first: short, second: sleepB, "too short")
        XCTAssertEqual(health.nightWrites[key], 2, "the first part once, the night once")
        XCTAssertEqual(health.napWrites.count, 0)
        XCTAssertEqual(morning.sleepRound?.demoted, 1)
        XCTAssertEqual(morning.sleepRound?.keptOut58b, 0)
        XCTAssertEqual(breadcrumbs("sleep-demote"),
                       ["DEMOTED night=09-20 written=23:50–00:05 incoming=02:30–08:00 healthReconcile=scheduled kind=dropped"])
        XCTAssertEqual(exemptMarks(), [], "no nap, so no nearness exemption")

        let writes = health.writes
        for t in [9.0, 10, 12] {
            _ = try await syncAndFlush([sleepB], at: hour(t), store: store, health: health)
            try assertInvariants(store, health, "re-delivery \(t)")
        }
        try await flush([], at: hour(14), store: store, health: health)
        try assertDropped(store, health, first: short, second: sleepB, "after re-deliveries")
        XCTAssertEqual(health.writes, writes, "nothing written again")
        XCTAssertEqual(breadcrumbs("sleep-demote").count, 1)
    }

    /// Too close: the later sleep starts 45 min after the first part (inside `napGap`: beside the new
    /// night it belongs to the main sleep, never a nap, 76b). The later sleep is the night; the first
    /// part is dropped.
    func testAFirstPartTooCloseToTheLaterSleepIsDroppedAndTheLaterSleepIsTheNight() async throws {
        ownership.install(.strapOwnsAllTime)
        let store = try makeStore()
        let health = FakeHealth()
        _ = try await syncAndFlush([sleepA], at: hour(1), store: store, health: health)
        let morning = try await syncAndFlush([Self.closeLater], at: hour(8.5), store: store, health: health)
        try assertInvariants(store, health, "after the later sleep")
        try assertDropped(store, health, first: sleepA, second: Self.closeLater, "too close")
        XCTAssertEqual(morning.sleepRound?.demoted, 1)
        XCTAssertEqual(breadcrumbs("sleep-demote"),
                       ["DEMOTED night=09-20 written=23:00–00:30 incoming=01:15–08:00 healthReconcile=scheduled kind=dropped"])
        for t in [9.0, 12] {
            _ = try await syncAndFlush([Self.closeLater], at: hour(t), store: store, health: health)
            try assertInvariants(store, health, "re-delivery \(t)")
        }
        try assertDropped(store, health, first: sleepA, second: Self.closeLater, "after re-deliveries")
        XCTAssertEqual(health.nightWrites[key], 2)
    }

    /// Overlapping another nap: a nap the person logged over the first part's end (put in the store
    /// directly, past the add sheet's own guard) makes the first part no nap (104b). The later sleep is
    /// the night, the first part is dropped, and the logged nap and its Health write are untouched.
    func testAFirstPartOverlappingAnotherNapIsDroppedAndThatNapIsKept() async throws {
        ownership.install(.strapOwnsAllTime)
        let store = try makeStore()
        let health = FakeHealth()
        _ = try await syncAndFlush([sleepA], at: hour(1), store: store, health: health)
        let logged = StoredNap(start: hour(0.25), end: hour(0.75), asleepMin: 30, isLongNap: false)
        logged.isManuallyAdded = true
        logged.stagedSegments = [SleepSegment(start: hour(0.25), end: hour(0.75), stage: .inBed),
                                 SleepSegment(start: hour(0.25), end: hour(0.75), stage: .asleepCore)]
        store.context.insert(logged)
        try store.context.save()
        try await flush([], at: hour(1.25), store: store, health: health)
        let loggedSamples = health.samples.filter { if case .nap(hour(0.25), _) = $0.owner { return true }; return false }
        XCTAssertEqual(loggedSamples.count, 2, "the logged nap reached Health")

        _ = try await syncAndFlush([sleepB], at: hour(8.5), store: store, health: health)
        try assertInvariants(store, health, "after B")
        let loggedWindow = DateInterval(start: hour(0.25), end: hour(0.75))
        try assertDropped(store, health, first: sleepA, second: sleepB, otherNaps: [loggedWindow], "overlaps a nap")
        XCTAssertEqual(health.samples.filter { if case .nap(hour(0.25), _) = $0.owner { return true }; return false }, loggedSamples,
                       "the logged nap's write is spared")
        XCTAssertEqual(breadcrumbs("sleep-demote").count, 1)
        XCTAssertTrue(breadcrumbs("sleep-demote").first?.hasSuffix("kind=dropped") == true, "\(breadcrumbs("sleep-demote"))")
    }

    /// Decision 104p leaves the nap branch alone, and 104r keeps a nap wherever the incoming record's
    /// own jitter could have made the gap look too close. At the edges: a 20-min first part, and gaps
    /// of 61 min, exactly `napGap` and `napGap` - 9 min, are naps exactly as before (the breadcrumb's
    /// wording unchanged, no `kind=`, the nearness mark set); a 19-min first part and a gap of `napGap`
    /// - 10 min (`strapNightExtensionMinimum`) are dropped. A too-short first part is dropped at every
    /// gap: its own length is no jitter of the incoming record.
    func testAtTheBandEdgesTheFirstPartIsKeptOrDroppedByItsGapAndATooShortOneAlwaysDrops() async throws {
        let twenty: Stages = [(-10.0 / 60, 10.0 / 60, light)]          // 20 min
        let nineteen: Stages = [(-10.0 / 60, 9.0 / 60, light)]         // 19 min
        let short: Stages = [(-10.0 / 60, 5.0 / 60, light)]            // 15 min
        let gap = HelioSleepSelection.napGap / 60, jitter = LocalStore.strapNightExtensionMinimum / 60
        XCTAssertEqual(gap, 60)
        XCTAssertEqual(jitter, 10)
        func later(after first: Stages, minutes: Double) -> Stages { asleepStages(from: first.last!.1 + minutes / 60, minutes: 330) }
        var cases: [(String, Stages, Stages, Bool)] = [
            ("20 min", twenty, sleepB, true), ("19 min", nineteen, sleepB, false),
            ("61 min away", sleepA, later(after: sleepA, minutes: gap + 1), true),
            ("napGap away", sleepA, later(after: sleepA, minutes: gap), true),
            ("napGap - 9 min away", sleepA, later(after: sleepA, minutes: gap - jitter + 1), true),
            ("napGap - 10 min away", sleepA, later(after: sleepA, minutes: gap - jitter), false),
        ]
        for minutes in [gap - jitter, gap - jitter + 1, gap, gap + 1, 145] {
            cases.append(("too short, \(Int(minutes)) min away", short, later(after: short, minutes: minutes), false))
        }
        for (label, first, second, nap) in cases {
            clearOverlays()
            UserDefaults().removePersistentDomain(forName: observabilitySuite)
            ownership.install(.strapOwnsAllTime)
            let store = try makeStore()
            let health = FakeHealth()
            _ = try await syncAndFlush([first], at: hour(1), store: store, health: health)
            XCTAssertEqual(health.nightWrites[key], 1, "\(label): the first part reached Health")
            _ = try await syncAndFlush([second], at: hour(second.last!.1 + 0.5), store: store, health: health)
            try assertInvariants(store, health, label)
            let crumbs = breadcrumbs("sleep-demote")
            XCTAssertEqual(crumbs.count, 1, label)
            if nap {
                try assertPromoted(store, health, first: first, second: second, label)
                XCTAssertFalse(crumbs.contains { $0.contains("kind=") }, "\(label): \(crumbs)")
                XCTAssertEqual(exemptMarks().count, 1, "\(label): the nap is marked as before")
            } else {
                try assertDropped(store, health, first: first, second: second, label)
                XCTAssertTrue(crumbs.allSatisfy { $0.hasSuffix(" kind=dropped") }, "\(label): \(crumbs)")
            }
        }
    }

    /// Decision 104r, the reviewer's R-P2 probe: a real 62-min awakening, and the strap's record of the
    /// later sleep on the promoting sync starts 3 min early (a 59-min gap as read); every later
    /// re-delivery has the true start. The first part is the nap and stays in Apple Health, exactly as
    /// with no early read; nothing is dropped.
    func testOneEarlyReadOfTheLaterSleepNeverDropsAFirstPartWhoseRealGapIsOverTheNapGap() async throws {
        for shift in [0.0, -3.0] {
            clearOverlays()
            UserDefaults().removePersistentDomain(forName: observabilitySuite)
            ownership.install(.strapOwnsAllTime)
            let store = try makeStore()
            let health = FakeHealth()
            let trueLater = asleepStages(from: 0.5 + 62.0 / 60, minutes: 330)
            var early = trueLater
            early[0] = (trueLater[0].0 + shift / 60, trueLater[0].1, trueLater[0].2)
            let label = "shift \(Int(shift)) min"
            _ = try await syncAndFlush([sleepA], at: hour(1), store: store, health: health)
            _ = try await syncAndFlush([early], at: hour(7.5), store: store, health: health)
            for t in [8.0, 9, 12] {
                _ = try await syncAndFlush([trueLater], at: hour(t), store: store, health: health)
                try assertInvariants(store, health, "\(label) at \(t)")
            }
            try await flush([], at: hour(16), store: store, health: health)
            let asleepInA = health.samples.filter { $0.owner != .otherSource && $0.stage != .inBed && $0.stage != .awake
                && $0.start < hour(0.5) && hour(-1) < $0.end }
            let night = try nightWindows(store)
            XCTAssertEqual(night.count, 1, label)
            XCTAssertLessThanOrEqual(abs(night.first?.start.timeIntervalSince(hour(trueLater.first!.0)) ?? .infinity), 3 * 60,
                                     "\(label): the later sleep is the night")
            XCTAssertEqual(night.first?.end, hour(trueLater.last!.1), label)
            XCTAssertEqual(try napWindows(store), [Self.span(sleepA)], "\(label): the first part is the nap")
            XCTAssertFalse(asleepInA.isEmpty, "\(label): and present in Health")
            XCTAssertTrue(health.samples.contains { if case .nap(hour(-1), _) = $0.owner { return true }; return false }, label)
            XCTAssertFalse(breadcrumbs("sleep-demote").contains { $0.contains("kind=dropped") }, "\(label): \(breadcrumbs("sleep-demote"))")
            try assertInvariants(store, health, label)
        }
    }

    /// Decision 104r, the reviewer's R-P1 probe: over the 104m jitter sweep's 48 combinations (every
    /// real awakening over `napGap`, the later sleep's start and end jittering by up to 5 min), no
    /// promotion drops the first part. The sweep's own assertions run as they ship; this counts drops.
    func testNoJitterOrderDropsAFirstPartWhoseRealGapIsOverTheNapGap() async throws {
        ownership.install(.strapOwnsAllTime)
        let orders: [(start: [Double], end: [Double])] = [
            ([0, -5, 3, -2, 5, -4], [0, 3, -2, 2, -3, 1]),
            ([-5, 0, -3, 4, -1, 2], [2, -3, 0, 3, -1, -2]),
        ]
        var combinations = 0
        var drops: [String] = []
        let suite = observabilitySuite
        defer { observabilitySuite = suite }
        for firstMinutes in [45.0, 90] {
            for awakeMinutes in [62.0, 75, 150] {
                XCTAssertGreaterThan(awakeMinutes * 60, HelioSleepSelection.napGap)
                for secondMinutes in [60.0, 300] {
                    for readableAfter in [5.0, 30] {
                        for (index, order) in orders.enumerated() {
                            combinations += 1
                            // The sweep clears its observability suite when it ends; point that at a
                            // throwaway one so its breadcrumbs can be read here, then clear them.
                            observabilitySuite = "\(suite).sweep"
                            try await jitterSweep(firstMinutes: firstMinutes, awakeMinutes: awakeMinutes, secondMinutes: secondMinutes,
                                                  readableAfter: readableAfter, order: order, orderLabel: index)
                            if breadcrumbs("sleep-demote").contains(where: { $0.hasSuffix(" kind=dropped") }) {
                                drops.append("A \(Int(firstMinutes)), awake \(Int(awakeMinutes)), B \(Int(secondMinutes)), +\(Int(readableAfter)), order \(index)")
                            }
                            UserDefaults().removePersistentDomain(forName: suite)
                        }
                    }
                }
            }
        }
        XCTAssertEqual(combinations, 48)
        XCTAssertEqual(drops, [], "no drop where the real gap is over napGap")
    }

    /// The reviewer's R-P3 probe: after a drop, the strap re-delivers BOTH records (a full sleep round),
    /// settled, several times. Nothing is written again for the dropped part, the night stays the later
    /// sleep, and nothing in Health is left without a local row.
    func testADroppedFirstPartStaysDroppedWhenBothRecordsAreReDelivered() async throws {
        for (label, first, second) in [("too close", sleepA, Self.closeLater), ("too short", [(-10.0 / 60, 5.0 / 60, light)] as Stages, sleepB)] {
            clearOverlays()
            UserDefaults().removePersistentDomain(forName: observabilitySuite)
            ownership.install(.strapOwnsAllTime)
            let store = try makeStore()
            let health = FakeHealth()
            _ = try await syncAndFlush([first], at: hour(1), store: store, health: health)
            _ = try await syncAndFlush([second], at: hour(8.5), store: store, health: health)
            try assertDropped(store, health, first: first, second: second, "\(label) dropped")
            let writes = health.writes
            for t in [9.0, 10, 12] {
                _ = try await syncAndFlush([first, second], at: hour(t), store: store, health: health)
                try assertInvariants(store, health, "\(label) both re-delivered \(t)")
            }
            try await flush([], at: hour(14), store: store, health: health)
            try assertDropped(store, health, first: first, second: second, "\(label) after both re-delivered")
            XCTAssertEqual(health.writes, writes, "\(label): nothing written again")
            XCTAssertEqual(breadcrumbs("sleep-demote").count, 1, label)
        }
    }

    /// What 104p must not move: a later sleep NOT longer asleep than a first part that couldn't be a nap
    /// (104a never fires, so 58b stands: nothing dropped, nothing written, nothing cleaned), and an
    /// edited first part or the ring's night, each too close to a longer later sleep, never dropped. A
    /// ring-only install stores and remembers nothing.
    func testNothingIsDroppedWhenThePromotionDoesNotFire() async throws {
        let shorterClose: Stages = [(1.25, 2.25, light)]   // 60 min, 45 min after sleepA
        for label in ["shorter, too close", "edited", "the ring's night"] {
            clearOverlays()
            UserDefaults().removePersistentDomain(forName: observabilitySuite)
            let store = try makeStore()
            let health = FakeHealth()
            var later = Self.closeLater
            switch label {
            case "shorter, too close":
                ownership.install(.strapOwnsAllTime)
                later = shorterClose
                _ = try await syncAndFlush([sleepA], at: hour(1), store: store, health: health)
            case "edited":
                ownership.install(.strapOwnsAllTime)
                _ = try await syncAndFlush([sleepA], at: hour(1), store: store, health: health)
                let row = try XCTUnwrap(try nightRows(store).first)
                row.isManuallyEdited = true
                row.editedInBedStart = hour(-1)
                row.editedInBedEnd = hour(0.5)
                try store.context.save()
            default:
                ownership.install(DeviceOwnershipLog(entries: [.init(family: .ringConn, since: .distantPast),
                                                               .init(family: .zeppOS, since: hour(1))]))
                let segments = [SleepSegment(start: hour(-1), end: hour(0.5), stage: .asleepCore)]
                var extras = LocalStore.SleepNightExtras()
                extras.hypnogram = segments
                _ = try store.saveSleepSummary(SleepStaging.summary(segments), night: key, inBedStart: hour(-1), inBedEnd: hour(0.5),
                                               sleepOnset: hour(-1), sleepWake: hour(0.5), extras: extras)
                store.setMirroredNight(night: key, signature: HealthKitWriter.sleepSignature(segments), spanStart: hour(-1), spanEnd: hour(0.5))
                _ = health.add(segments) { .night(self.key, write: $0) }
            }
            let before = health.samples
            let writes = health.writes
            let result = try await syncAndFlush([later], at: hour(9), store: store, health: health)
            try await flush([], at: hour(13), store: store, health: health)
            XCTAssertEqual(try nightWindows(store), [Self.span(sleepA)], "\(label): the written night stands")
            XCTAssertEqual(try napRows(store).count, 0, label)
            XCTAssertEqual(result.sleepRound?.demoted ?? 0, 0, label)
            XCTAssertEqual(breadcrumbs("sleep-demote"), [], label)
            XCTAssertNil(UserDefaults.standard.array(forKey: LocalStore.prunedNapHealthSpansKey), "\(label): nothing to clean")
            XCTAssertEqual(health.writes, writes, "\(label): nothing written")
            XCTAssertEqual(health.samples, before, "\(label): nothing deleted")
        }
        clearOverlays()
        ownership.install(DeviceOwnershipLog())
        let store = try makeStore()
        let result = try sync([Self.closeLater], at: hour(9), store: store)
        XCTAssertEqual(result.nights.count, 0, "ring-only")
        XCTAssertEqual(try nightRows(store).count, 0)
        XCTAssertNil(UserDefaults.standard.array(forKey: LocalStore.prunedNapHealthSpansKey), "ring-only: nothing remembered")
    }

    /// Never delete first: while the new night isn't written (inside its settle margin), the dropped
    /// part's span is not cleaned, so Health keeps the old night, never a hole; the next flush writes
    /// the new night and only then cleans the span.
    func testTheDroppedFirstPartStaysInHealthUntilTheNewNightIsWritten() async throws {
        ownership.install(.strapOwnsAllTime)
        let store = try makeStore()
        let health = FakeHealth()
        _ = try await syncAndFlush([sleepA], at: hour(1), store: store, health: health)
        let oldWrite = health.writes
        let oldSamples = count(.night(key, write: oldWrite), in: health)
        XCTAssertGreaterThan(oldSamples, 0)
        _ = try await syncAndFlush([Self.closeLater], at: hour(8 + 5.0 / 60), store: store, health: health)
        XCTAssertEqual(try nightWindows(store), [Self.span(Self.closeLater)], "promoted locally")
        XCTAssertEqual(try napRows(store).count, 0)
        XCTAssertEqual(health.nightWrites[key], 1, "inside its margin: not written yet")
        XCTAssertEqual(count(.night(key, write: oldWrite), in: health), oldSamples, "the old night stays in Health")
        XCTAssertEqual(droppedSpans(), [Self.span(sleepA)], "its clean waits")
        try assertInvariants(store, health, "held", exceptDropped: true)
        _ = try await syncAndFlush([Self.closeLater], at: hour(8.5), store: store, health: health)
        try assertDropped(store, health, first: sleepA, second: Self.closeLater, "written")
        try assertInvariants(store, health, "written")
    }

    /// The first part (too close to be a nap) written, then dropped with its clean FAILING (a locked
    /// phone): the new night is written, the span stays remembered, and a neighbour can be put beside
    /// it before the retry. The old night's write id.
    private func droppedWithHeldClean(_ store: LocalStore, _ health: FakeHealth, _ label: String) async throws -> Int {
        _ = try await syncAndFlush([sleepA], at: hour(1), store: store, health: health)
        let oldWrite = health.writes
        health.failDeletes = true
        _ = try await syncAndFlush([Self.closeLater], at: hour(8.5), store: store, health: health)
        XCTAssertEqual(droppedSpans(), [Self.span(sleepA)], "\(label): held for the retry")
        XCTAssertEqual(health.nightWrites[key], 2, "\(label): the new night is written before the old span goes")
        return oldWrite
    }

    /// Adversarial delete (104c's limits, unchanged for 104p): with the dropped span's clean held, a
    /// neighbour touching or inside it is put there, then the clean fails once more and succeeds. Each
    /// neighbour is spared by its own fence; the old night's samples are gone; the span is consumed
    /// exactly once. The neighbours: another nap (one the person logged right after the first part), the
    /// other device's night (written by OpenCircuit, so this app could delete it), an edited night's
    /// window, and another source's sleep.
    func testTheDroppedFirstPartsCleanSparesEveryNeighbourAndRunsOnce() async throws {
        for label in ["another nap", "the other device's night", "an edited night", "another source"] {
            clearOverlays()
            UserDefaults().removePersistentDomain(forName: observabilitySuite)
            if label == "the other device's night" {
                ownership.install(DeviceOwnershipLog(entries: [.init(family: .ringConn, since: .distantPast),
                                                               .init(family: .zeppOS, since: hour(-1))]))
            } else {
                ownership.install(.strapOwnsAllTime)
            }
            let store = try makeStore()
            let health = FakeHealth()
            let oldWrite = try await droppedWithHeldClean(store, health, label)
            let spared: FakeHealth.Owner
            switch label {
            case "another nap":
                XCTAssertTrue(try store.addManualNap(start: hour(0.5), end: hour(1)), label)
                try await flush([], at: hour(8.6), store: store, health: health)   // the nap's own write
                spared = .nap(hour(0.5), write: health.writes)
            case "the other device's night":
                let ringNight = [SleepSegment(start: hour(-4), end: hour(-1), stage: .asleepCore)]
                var extras = LocalStore.SleepNightExtras()
                extras.hypnogram = ringNight
                let ringKey = Calendar.current.startOfDay(for: hour(-4))
                _ = try store.saveSleepSummary(SleepStaging.summary(ringNight), night: ringKey, inBedStart: hour(-4), inBedEnd: hour(-1),
                                               sleepOnset: hour(-4), sleepWake: hour(-1), extras: extras)
                _ = health.add(ringNight) { .night(ringKey, write: $0) }
                spared = health.samples.last!.owner
            case "an edited night":
                let row = try XCTUnwrap(try nightRows(store).first)
                row.isManuallyEdited = true
                row.editedInBedStart = hour(0.5)
                row.editedInBedEnd = hour(8)
                try store.context.save()
                _ = health.add([SleepSegment(start: hour(0.5), end: hour(1.25), stage: .asleepCore)]) { .night(self.key, write: $0) }
                spared = health.samples.last!.owner
            default:
                health.addOtherSource(DateInterval(start: hour(-0.5), end: hour(0)))
                spared = .otherSource
            }
            let sparedCount = count(spared, in: health)
            XCTAssertGreaterThan(sparedCount, 0, "\(label): the neighbour is in Health")
            try await flush([], at: hour(8.75), store: store, health: health)
            XCTAssertEqual(droppedSpans(), [Self.span(sleepA)], "\(label): a failed delete keeps the span")
            health.failDeletes = false
            try await flush([], at: hour(9), store: store, health: health)
            XCTAssertEqual(count(.night(key, write: oldWrite), in: health), 0, "\(label): the old night's samples are deleted")
            XCTAssertEqual(count(spared, in: health), sparedCount, "\(label): the neighbour is spared")
            XCTAssertEqual(droppedSpans(), [], "\(label): consumed")
            var pieces = 0
            await HealthKitWriter.cleanPrunedNaps(store: store, now: hour(10), delete: { _ in pieces += 1; return true })
            XCTAssertEqual(pieces, 0, "\(label): exactly once")
            XCTAssertEqual(try napRows(store).filter { !$0.isManuallyAdded }.count, 0, "\(label): no nap row for the first part")
        }
    }

    // MARK: 104g: the diagnostics reach the exports

    func testTheDemoteAndRehealBreadcrumbsReachTheStrapDiagnosticsSection() {
        let records = [MetricRecord(date: hour(9), source: "sleep-demote", detail: "DEMOTED night=09-20 written=23:00–00:30 incoming=02:30–08:00 healthReconcile=scheduled"),
                       MetricRecord(date: hour(10), source: "sleep-reheal", detail: "REDERIVE trigger=opportunistic night=09-20")]
        let section = DiagnosticsReport.strapLinkSection(records, format: { _ in "t" }) ?? []
        XCTAssertTrue(section.contains("  t  sleep-demote  DEMOTED night=09-20 written=23:00–00:30 incoming=02:30–08:00 healthReconcile=scheduled"), "\(section)")
        XCTAssertTrue(section.contains("  t  sleep-reheal  REDERIVE trigger=opportunistic night=09-20"), "\(section)")
        let log = ActivityLogExport.machineLines(periodLabel: "all", records: [], metricRecords: records, now: hour(11))
        XCTAssertTrue(log.contains { $0.contains("sleep-demote") && $0.contains("DEMOTED night=09-20") }, "\(log)")
        XCTAssertTrue(log.contains { $0.contains("sleep-reheal") }, "\(log)")
    }
}
