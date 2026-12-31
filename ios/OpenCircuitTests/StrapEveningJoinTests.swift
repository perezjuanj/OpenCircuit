import SwiftData
import XCTest
import OpenCircuitKit
import ZeppKit
@testable import OpenCircuit

// Decision 136 (#278): a strap night starts at its first evening sleep when the wearer stayed in bed.
//
// Every sync here goes through the production path (a `HelioSession` over `FakeZeppDevice`,
// `HelioStoreSink`, the store), served the way the strap serves it: the night's `0x48` record readable
// while it goes on (its end a few minutes before the sync), and every type fetched only from the
// watermark the app asked for (so the evening's activity minutes stop coming once the record has moved
// the temperature watermark past them). Every flush goes through the writer's own entry points
// (`HelioConnection.strapNights`, `mirrorStrapNight`'s bails, `writeNightThenClean`,
// `retryOwedNightCleans`, `cleanPrunedNaps`, `pendingNaps`, `mirrorNap`) against `FakeHealth`, which
// stands for the store HealthKit would hold. Every key, reading, id and time is synthetic and rounded;
// the nights are in October and November 2026, in a fixed zone, wholly in the past.

// MARK: - Fixtures

private let eMidnight: TimeInterval = 1_791_936_000          // 2026-10-14T00:00:00Z
private let eNow = Date(timeIntervalSince1970: eMidnight + 12 * 3600)
private let eKeyHex = "00112233445566778899aabbccddeeff"
/// The zone the strap records in (every test runs with it as the phone's zone too, unless it changes it).
private let recordedZone = TimeZone(identifier: "America/New_York")!
/// Local hour `h` of the night's wake day in `recordedZone` (negative: the evening before), whatever the
/// phone's zone is later.
private func hour(_ h: Double) -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = recordedZone
    return calendar.startOfDay(for: eNow).addingTimeInterval(h * 3600)
}
private func span(_ from: Double, _ to: Double) -> DateInterval { DateInterval(start: hour(from), end: hour(to)) }
private func minutes(_ m: Double) -> Double { m / 60 }

private func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xff), UInt8(v >> 8)] }
private func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * UInt32($0))) & 0xff) } }
private func stamp(_ t: TimeInterval) -> [UInt8] {
    ZeppFetchTimestamp.encode(Date(timeIntervalSince1970: t), timeZone: TimeZone(identifier: "UTC")!)
}

private let light: UInt8 = 0x04, deep: UInt8 = 0x05
private typealias Stages = [(Double, Double, UInt8)]

/// One strap sleep-session record over local hours, its minutes counted from the local midnight at hour
/// `midnight` minus a day. Its session timestamp (what the strap filters a fetch's *since* against) is
/// its first stage's start.
private func strapRecord(_ stages: Stages, midnight: Double) -> [UInt8] {
    var r = [UInt8](repeating: 0, count: ZeppSleepSession.recordLength)
    func put(_ bytes: [UInt8], at offset: Int) { for (i, b) in bytes.enumerated() { r[offset + i] = b } }
    func minute(_ h: Double) -> UInt16 { UInt16(((h - midnight + 24) * 60).rounded()) }
    put(le32(UInt32(hour(stages.first!.0).timeIntervalSince1970)), at: 0x000)
    put(le32(UInt32(hour(midnight).timeIntervalSince1970)), at: 0x004)
    r[0x008] = 1
    r[0x009] = 1
    put(le16(minute(stages.first!.0)), at: 0x00A)
    put(le16(minute(stages.last!.1)), at: 0x00C)
    r[0x016] = 81
    r[0x054] = UInt8(stages.count)
    for (i, stage) in stages.enumerated() { put(le16(minute(stage.0)) + le16(minute(stage.1) - 1) + [stage.2], at: 0x056 + 5 * i) }
    return r
}

/// A record's stages over `from ..< to`: an hour light, an hour deep, the rest light.
private func stages(_ from: Double, _ to: Double) -> Stages {
    let a = min(from + 1, to), b = min(from + 2, to)
    return [(from, a, light), (a, b, deep), (b, to, light)].filter { $0.1 > $0.0 }
}

/// `stages` as the strap shows them while the sleep goes on, up to `end`; nil before a whole minute exists.
private func truncated(_ stages: Stages, at end: Double) -> Stages? {
    let out = stages.compactMap { s -> (Double, Double, UInt8)? in
        let e = min(s.1, end)
        return e - s.0 >= 1.0 / 60 - 1e-9 ? (s.0, e, s.2) : nil
    }
    return out.isEmpty ? nil : out
}

/// The strap's sleeping heart rate in these fixtures, and an up-and-about one.
private let sleepingBPM: UInt8 = 55
private let upBPM: UInt8 = 80

/// One evening and night as the strap records it.
private struct Scene {
    /// The night before (record and sleep minutes), local hours.
    var previousNight = (-25.0, -17.0)
    /// The evening's sleep, in the activity minutes only (kind sleep), local hours.
    var parts: [(Double, Double)]
    /// The night's `0x48` record.
    var record: (Double, Double)
    /// Heart rate of a not-asleep minute between the first part's start and the record, by local hour.
    var gapBPM: (Double) -> UInt8 = { _ in sleepingBPM }
    /// Steps in a not-asleep minute between the first part's start and the record, by local hour.
    var gapSteps: (Double) -> UInt8 = { _ in 0 }
    /// The record is readable up to this long before the sync (decision 58's measured lag).
    var lag = minutes(3)
    /// false: the evening parts' minutes are still and at the sleeping level but not marked asleep.
    var partsMarkedAsleep = true
    /// Heart rate of a record minute, by local hour: the night's sleeping level is the median of the
    /// record's first hour, so a profile that falls or rises through it moves the level between syncs
    /// while the record is in progress.
    var recordBPM: (Double) -> UInt8 = { _ in sleepingBPM }
    /// The activity minutes (and so the heart rate) are readable up to this long before the sync, later
    /// than the record (decision 136q).
    var activityLag: Double = 0
    /// Heart rate of a minute outside the evening and the record (up and about), by local hour; 0 for none.
    var outsideBPM: (Double) -> UInt8 = { _ in upBPM }
    /// A second `0x48` record after a time up (back to bed after waking in the night), local hours.
    var secondRecord: (Double, Double)?
    /// The activity round fails (serves nothing) in a sync at this local hour.
    var activityFails: (Double) -> Bool = { _ in false }

    var firstPartStart: Double { parts.map(\.0).min() ?? record.0 }

    func inPart(_ h: Double) -> Bool { parts.contains { $0.0 <= h + 1e-9 && h < $0.1 - 1e-9 } }
    func inRecord(_ h: Double) -> Bool { record.0 <= h + 1e-9 && h < record.1 - 1e-9 }
    func inPreviousNight(_ h: Double) -> Bool { previousNight.0 <= h + 1e-9 && h < previousNight.1 - 1e-9 }

    /// One activity minute at local hour `h`: kind, steps, heart rate.
    func minute(_ h: Double) -> (UInt8, UInt8, UInt8) {
        if inRecord(h) || secondRecord.map({ $0.0 <= h + 1e-9 && h < $0.1 - 1e-9 }) == true {
            return (ZeppActivityMinute.kindSleep, 0, recordBPM(h))
        }
        if inPreviousNight(h) || (partsMarkedAsleep && inPart(h)) { return (ZeppActivityMinute.kindSleep, 0, sleepingBPM) }
        if inPart(h) { return (0x01, 0, sleepingBPM) }
        if h >= firstPartStart && h < record.0 { return (0x01, gapSteps(h), gapBPM(h)) }
        return (0x01, 30, outsideBPM(h))
    }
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
    func load() -> ZeppAuthKey? { HelioKeyText.parse(eKeyHex) }
    func save(pasted text: String) throws -> Bool { true }
    func forget() {}
    func markRejected() { isRejected = true }
}

private struct DeleteFailed: Error {}

/// A count a notification observer adds to (the observer runs on the posting thread, here the main one).
private final class SaveCount: @unchecked Sendable { var n = 0 }

/// What Apple Health would hold of OpenCircuit's sleep: each sample with whose write it came from.
/// Deletes follow HealthKit's rule for this app's deletes and the predicates the writer builds.
@MainActor
private final class FakeHealth {
    enum Owner: Hashable { case night(Date), nap(Date) }
    struct Sample: Equatable {
        let uuid: String
        let start: Date, end: Date
        let stage: SleepStage
        let owner: Owner
    }
    var samples: [Sample] = []
    /// How many times each night (by key) was written.
    var nightWrites: [Date: Int] = [:]
    /// A night write's delete that throws (a locked phone): the clean is owed (decision 126).
    var failNightDeletes = false

    func add(_ segments: [SleepSegment], owner: Owner) -> [String] {
        segments.map { s in
            let sample = Sample(uuid: UUID().uuidString, start: s.start, end: s.end, stage: s.stage, owner: owner)
            samples.append(sample)
            return sample.uuid
        }
    }

    /// `predicateForSamples(withStart:end:options: [])`: samples that share time with the span.
    static func touches(_ s: Sample, _ span: DateInterval) -> Bool { s.start <= span.end && s.end >= span.start }

    func delete(where match: (Sample) -> Bool) { samples.removeAll(where: match) }

    static func isAsleep(_ stage: SleepStage) -> Bool { stage == .asleepCore || stage == .asleepDeep || stage == .asleepREM }

    /// Asleep time (seconds) that a night's and a nap's samples both cover.
    var asleepInBothNightAndNap: TimeInterval {
        let asleep = samples.filter { Self.isAsleep($0.stage) }
        var total: TimeInterval = 0
        for a in asleep { guard case .night = a.owner else { continue }
            for b in asleep { guard case .nap = b.owner else { continue }
                total += max(0, min(a.end, b.end).timeIntervalSince(max(a.start, b.start)))
            }
        }
        return total
    }
}

// MARK: - Tests

@MainActor
final class StrapEveningJoinTests: XCTestCase {
    private var containers: [ModelContainer] = []
    private var clock = eNow
    private let ownership = OwnershipOverride()
    private let strapID = "5B1E4C2A-0000-4000-8000-00000000E136"
    private var observabilitySuite = ""
    private(set) var observability = ObservabilityStore()
    private var savedZone = NSTimeZone.default

    override func setUp() {
        super.setUp()
        savedZone = NSTimeZone.default
        NSTimeZone.default = recordedZone
        clearOverlays()
        observabilitySuite = "StrapEveningJoinTests.observability.\(UUID().uuidString)"
        observability = ObservabilityStore(UserDefaults(suiteName: observabilitySuite)!)
        ownership.install(.strapOwnsAllTime)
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
        for day in -40...40 {
            let key = Calendar.current.startOfDay(for: hour(Double(day) * 24))
            MirroredNightOverlay.clear(storedNight: key)
            StrapNightDeclinedOverlay.clear(storedNight: key)
        }
        for key in [LocalStore.prunedNapHealthSpansKey, LocalStore.demotedNapNearnessExemptKey, HelioSettlingNaps.key,
                    StrapSleepRehealLedger.key(device: timeline)] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        UserDefaults.standard.removeObject(forKey: LocalStore.owedNightCleansKey)
        HelioEveningMemory.clear()
        HelioEveningVerdicts.clear()
        HelioNightZones.clear()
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

    // MARK: Syncing and flushing

    /// One strap sync at local hour `at` through the production path, in a fresh session and sink, the
    /// strap serving `scene` as it stands then: each type only from the *since* the app asked for, the
    /// night's record up to `lag` before the sync, activity minutes up to the minute before it, skin
    /// temperature while asleep.
    @discardableResult
    private func sync(_ scene: Scene, at now: Double, store: LocalStore) throws -> HelioSyncResult {
        clock = hour(now)
        let device = FakeZeppDevice(authKey: ZeppHex.bytes(eKeyHex)!, privateKey: Array(UInt8(0x81)...UInt8(0x98)),
                                    random: Array(UInt8(0xf0)...UInt8(0xff)), writeLength: 244)
        device.services = services
        device.deviceInfoReply = deviceInfoReply
        device.dataPacketLength = 200
        let dataStart = scene.previousNight.0 - 1
        let lastMinute = now - minutes(1) - scene.activityLag
        var records: [(Double, [UInt8])] = []
        if scene.previousNight.1 <= now - scene.lag {
            records.append((scene.previousNight.0, strapRecord(stages(scene.previousNight.0, scene.previousNight.1), midnight: -24)))
        }
        if let shown = truncated(stages(scene.record.0, scene.record.1), at: min(scene.record.1, now - scene.lag)) {
            records.append((scene.record.0, strapRecord(shown, midnight: 0)))
        }
        if let second = scene.secondRecord, let shown = truncated(stages(second.0, second.1), at: min(second.1, now - scene.lag)) {
            records.append((second.0, strapRecord(shown, midnight: 0)))
        }
        func minuteHours(since: Int64) -> [Double] {
            let first = max(dataStart, (Double(since) - hour(0).timeIntervalSince1970) / 3600)
            let firstMinute = (first * 60).rounded(.up) / 60
            guard firstMinute <= lastMinute else { return [] }
            return stride(from: firstMinute, through: lastMinute + 1e-9, by: minutes(1)).map { ($0 * 60).rounded() / 60 }
        }
        device.fetchDataSince = { type, since in
            switch type {
            case .sleepSession:
                let served = records.filter { Int64(hour($0.0).timeIntervalSince1970) >= since }.flatMap(\.1)
                return (stamp(TimeInterval(since)), served)
            case .activity:
                if scene.activityFails(now) { return (stamp(TimeInterval(since)), []) }
                let hours = minuteHours(since: since)
                guard let first = hours.first else { return (stamp(TimeInterval(since)), []) }
                let bytes = hours.flatMap { h -> [UInt8] in
                    let (kind, steps, bpm) = scene.minute(h)
                    return [kind, 0x08, steps, bpm, 0, 0, 0, 0]
                }
                return (stamp(hour(first).timeIntervalSince1970), bytes)
            case .temperature:
                let hours = minuteHours(since: since)
                guard let first = hours.first else { return (stamp(TimeInterval(since)), []) }
                let bytes = hours.flatMap { h -> [UInt8] in
                    let asleep = scene.inPreviousNight(h) || (scene.inRecord(h) && h < now - scene.lag)
                        || (scene.secondRecord.map { $0.0 <= h && h < $0.1 && h < now - scene.lag } ?? false)
                    return [0xff, 0x7f] + (asleep ? le16(3350) : [0xff, 0x7f]) + [0x5a, 0x5a, 0x5a, 0x5a]
                }
                return (stamp(hour(first).timeIntervalSince1970), bytes)
            default:
                return nil
            }
        }
        let transport = Transport(device: device)
        let keys = Keys()
        let session = HelioSession(transport: transport, identityID: strapID, key: keys.load(), keyStore: keys,
                                   sink: HelioStoreSink(store: store, observability: observability),
                                   findState: HelioFindState(), clock: { [unowned self] in self.clock }, autoTick: false,
                                   autoSyncOnConnect: true)
        transport.session = session
        session.start()
        transport.drain()
        let result = try XCTUnwrap(session.lastSyncResult)
        XCTAssertEqual(result.interrupted, false)
        return result
    }

    /// One strap flush at `now`, as `HealthKitWriter.flushToHealth` runs it for the strap: the nights
    /// `HelioConnection.strapNights` offers through the writer's margin gate and `mirrorStrapNight`'s
    /// bails, each that reaches the write step through `writeNightThenClean` (write, union delete with the
    /// writer's exclusions, record; a delete that throws is owed); then the owed cleans' retry; then the
    /// naps as `flushNaps` runs them.
    private func flush(_ nights: [[SleepSegment]], at now: Date, store: LocalStore, health: FakeHealth,
                       finalization: SleepFocusFinalization.Nights = .none) async throws {
        for night in HelioConnection.strapNights(nights, store: store, timeline: timeline, now: now, finalization: finalization)
        where SleepHealthGate.isReadyToWrite(latestSegmentEnd: night.map(\.end).max(), now: now, finalized: finalization.finalizes(night)) {
            switch await HealthKitWriter().mirrorStrapNight(local: store, segments: night) {
            case .unchanged, .declined: continue
            case .wrote, .failed: break
            }
            let start = night.map(\.start).min()!, end = night.map(\.end).max()!
            let row = try store.sleepSummaryOverlapping(start: start, end: end)
            let key = row?.night ?? SleepNightKey.night(inBedStart: start, inBedEnd: end)
            let family = LocalStore.ownershipLog().owner(ofNightFrom: start, to: end)
            _ = await HealthKitWriter.writeNightThenClean(
                local: store, segments: night, night: key, signature: HealthKitWriter.sleepSignature(night),
                start: start, end: end, last: store.mirroredNight(night: key), row: row, family: family, now: now,
                write: { health.nightWrites[key, default: 0] += 1; return health.add($0, owner: .night(key)) },
                delete: { span, fenced, fresh in
                    if health.failNightDeletes { throw DeleteFailed() }
                    health.delete { s in
                        !fresh.contains(s.uuid) && FakeHealth.touches(s, span) && !fenced.contains { FakeHealth.touches(s, $0) }
                    }
                })
        }
        await HealthKitWriter.retryOwedNightCleans(store: store, now: now, delete: { work in
            if health.failNightDeletes { throw DeleteFailed() }
            health.delete { s in
                s.start >= work.span.start && s.end <= work.span.end && !work.keep.contains(s.uuid)
                    && !work.excluded.contains { FakeHealth.touches(s, $0) }
            }
        })
        await HealthKitWriter.cleanPrunedNaps(store: store, now: now, delete: { piece in
            health.delete { FakeHealth.touches($0, piece) }
            return true
        })
        for nap in try store.pendingNaps() {
            let segments = nap.stagedSegments ?? [SleepSegment(start: nap.effectiveStart, end: nap.effectiveEnd, stage: .asleepCore)]
            try await HealthKitWriter.mirrorNap(nap, segments: segments, store: store,
                                                write: { segs, _ in health.add(segs, owner: .nap(nap.start)) },
                                                deleteStale: { stale, keep, current in
                                                    health.delete { s in
                                                        FakeHealth.touches(s, stale) && !keep.contains(s.uuid)
                                                            && !(current.lowerBound < current.upperBound
                                                                 && s.start > current.lowerBound && s.end < current.upperBound)
                                                    }
                                                })
        }
    }

    @discardableResult
    private func syncAndFlush(_ scene: Scene, at now: Double, store: LocalStore, health: FakeHealth) async throws -> HelioSyncResult {
        let result = try sync(scene, at: now, store: store)
        try await flush(result.nights.map(\.segments), at: hour(now), store: store, health: health)
        return result
    }

    // MARK: Reading the state

    private func nightRows(_ store: LocalStore) throws -> [StoredSleepSummary] {
        try store.context.fetch(FetchDescriptor<StoredSleepSummary>(sortBy: [SortDescriptor(\.inBedStart)]))
    }

    private func napRows(_ store: LocalStore) throws -> [StoredNap] {
        try store.context.fetch(FetchDescriptor<StoredNap>(sortBy: [SortDescriptor(\.start)]))
    }

    /// The night of the scene's key (the row whose window ends on the wake day), if stored.
    private func night(_ store: LocalStore) throws -> StoredSleepSummary? {
        try nightRows(store).last { $0.inBedEnd > hour(0) }
    }

    private static func asleepSpans(_ segments: [SleepSegment]) -> [DateInterval] {
        segments.filter { FakeHealth.isAsleep($0.stage) && $0.end > $0.start }.map { DateInterval(start: $0.start, end: $0.end) }
    }

    /// Asleep time (seconds) that a stored night and a stored nap both cover.
    private func asleepInBothNightAndNap(_ store: LocalStore) throws -> TimeInterval {
        let nights = try nightRows(store).flatMap { Self.asleepSpans(SleepHypnogramCodec.decode($0.hypnogramData)) }
        let naps = try napRows(store).flatMap { Self.asleepSpans($0.stagedSegments ?? []) }
        var total: TimeInterval = 0
        for a in nights { for b in naps { total += max(0, min(a.end, b.end).timeIntervalSince(max(a.start, b.start))) } }
        return total
    }

    /// Seconds of `span` covered by the union of `spans`.
    private static func covered(_ spans: [DateInterval], in span: DateInterval) -> TimeInterval {
        let clipped = spans.compactMap { s -> DateInterval? in
            let a = max(s.start, span.start), b = min(s.end, span.end)
            return b > a ? DateInterval(start: a, end: b) : nil
        }.sorted { $0.start < $1.start }
        var total: TimeInterval = 0
        var current: DateInterval?
        for s in clipped {
            if let c = current, s.start <= c.end { current = DateInterval(start: c.start, end: max(c.end, s.end)) } else {
                if let c = current { total += c.duration }
                current = s
            }
        }
        if let c = current { total += c.duration }
        return total
    }

    /// Asleep minutes of `span` the store holds, in any night or nap row.
    private func storeAsleepMinutes(in span: DateInterval, _ store: LocalStore) throws -> Int {
        let nights = try nightRows(store).flatMap { Self.asleepSpans(SleepHypnogramCodec.decode($0.hypnogramData)) }
        let naps = try napRows(store).flatMap { Self.asleepSpans($0.stagedSegments ?? []) }
        return Int((Self.covered(nights + naps, in: span) / 60).rounded())
    }

    /// Asleep minutes of `span` Health holds.
    private func healthAsleepMinutes(in span: DateInterval, _ health: FakeHealth) -> Int {
        let spans = health.samples.filter { FakeHealth.isAsleep($0.stage) }.map { DateInterval(start: $0.start, end: $0.end) }
        return Int((Self.covered(spans, in: span) / 60).rounded())
    }

    /// What a test compares of a night: window, asleep minutes and the set of segments.
    private struct NightShape: Equatable {
        let window: DateInterval
        let asleepMin: Int
        let segments: Set<[TimeInterval]>
    }

    private func shape(_ row: StoredSleepSummary?) -> NightShape? {
        guard let row else { return nil }
        let segments = SleepHypnogramCodec.decode(row.hypnogramData)
        return NightShape(window: DateInterval(start: row.inBedStart, end: row.inBedEnd), asleepMin: row.asleepMin,
                          segments: Set(segments.map { [$0.start.timeIntervalSince1970, $0.end.timeIntervalSince1970,
                                                         Double(SleepStage.allCases.firstIndex(of: $0.stage) ?? -1)] }))
    }

    private func asleepMinutes(_ row: StoredSleepSummary?) -> Int { row?.asleepMin ?? -1 }

    /// The night a single sync at noon stores from `scene`, in a fresh store.
    private func singleSyncNight(_ scene: Scene) throws -> NightShape? {
        // A fresh install: a fresh store, and none of the defaults another store's syncs and flushes wrote
        // (Health records, kept answers, remembered parts), which are put back afterwards.
        let domain = try XCTUnwrap(Bundle.main.bundleIdentifier)
        let snapshot = UserDefaults.standard.persistentDomain(forName: domain) ?? [:]
        clearOverlays()
        defer { UserDefaults.standard.setPersistentDomain(snapshot, forName: domain) }
        let store = try makeStore()
        try syncAndJudge(scene, at: 12, store: store)
        return shape(try night(store))
    }

    /// One sync, then the evening step every strap flush runs before it offers Health anything
    /// (`HelioConnection.strapNights`, decision 136u), without Health.
    @discardableResult
    private func syncAndJudge(_ scene: Scene, at now: Double, store: LocalStore) throws -> HelioSyncResult {
        let result = try sync(scene, at: now, store: store)
        _ = HelioConnection.strapNights(result.nights.map(\.segments), store: store, timeline: timeline, now: hour(now))
        return result
    }

    // MARK: Field shapes, one sync at noon

    /// A 60 min first part, a 90 min still gap at the sleeping level with no steps, then a 7 h record:
    /// one night from the first part, the gap asleep (one generic-sleep segment), no nap.
    private let stillGap = Scene(parts: [(-3, -2)], record: (-0.5, 6.5))

    func testAStillGapAtSleepingLevelMakesOneNightFromTheFirstPart() throws {
        let store = try makeStore()
        try syncAndJudge(stillGap, at: 12, store: store)
        let row = try XCTUnwrap(try night(store))
        XCTAssertEqual(row.inBedStart, hour(-3))
        XCTAssertEqual(row.inBedEnd, hour(6.5))
        XCTAssertEqual(row.asleepMin, 60 + 90 + 420)
        let segments = SleepHypnogramCodec.decode(row.hypnogramData)
        XCTAssertTrue(segments.contains(SleepSegment(start: hour(-2), end: hour(-0.5), stage: HelioSleepSelection.activityBlockStage)))
        XCTAssertEqual(try napRows(store).count, 0)
    }

    /// The shortest first part and gap seen (30 and 35 min): joined.
    func testAShortFirstPartAndShortGapJoin() throws {
        let store = try makeStore()
        try syncAndJudge(Scene(parts: [(-2, -1.5)], record: (-1.5 + minutes(35), 5.5)), at: 12, store: store)
        let row = try XCTUnwrap(try night(store))
        XCTAssertEqual(row.inBedStart, hour(-2))
        XCTAssertEqual(row.asleepMin, 30 + 35 + Int(((5.5 - (-1.5 + minutes(35))) * 60).rounded()))
        XCTAssertEqual(try napRows(store).count, 0)
    }

    /// The longest seen (90 min first part, 115 min gap, a 5 h record that starts before midnight).
    func testALongFirstPartAndLongGapJoin() throws {
        let store = try makeStore()
        let record = (-4 + 1.5 + minutes(115), 4.5)
        try syncAndJudge(Scene(parts: [(-4, -2.5)], record: record), at: 12, store: store)
        let row = try XCTUnwrap(try night(store))
        XCTAssertEqual(row.inBedStart, hour(-4))
        XCTAssertEqual(row.asleepMin, 90 + 115 + Int(((record.1 - record.0) * 60).rounded()))
        XCTAssertEqual(try napRows(store).count, 0)
    }

    /// A calm gap a little above the sleeping level: joined, the gap awake in bed (decision 74's fill).
    func testACalmGapAboveTheSleepingLevelJoinsAsAwakeInBed() throws {
        let store = try makeStore()
        var scene = stillGap
        scene.gapBPM = { _ in sleepingBPM + 8 }
        try syncAndJudge(scene, at: 12, store: store)
        let row = try XCTUnwrap(try night(store))
        XCTAssertEqual(row.inBedStart, hour(-3))
        XCTAssertEqual(row.asleepMin, 60 + 420)
        let segments = SleepHypnogramCodec.decode(row.hypnogramData)
        XCTAssertEqual(HelioSleepSelection.awakeFillRuns(in: segments), [span(-2, -0.5)])
        XCTAssertEqual(try napRows(store).count, 0)
    }

    /// A trip out of bed 10 min before the record: stays split (the first part a nap, as before).
    func testATripOutOfBedInTheGapKeepsTheNightSplit() throws {
        let store = try makeStore()
        var scene = stillGap
        scene.gapSteps = { h in abs(h - (-0.5 - minutes(10))) < minutes(0.5) ? 40 : 0 }
        try syncAndJudge(scene, at: 12, store: store)
        let row = try XCTUnwrap(try night(store))
        XCTAssertGreaterThanOrEqual(row.inBedStart, hour(-0.5 - minutes(10)))
        XCTAssertEqual(row.asleepMin, 420)
        XCTAssertEqual(try napRows(store).map { DateInterval(start: $0.start, end: $0.end) }, [span(-3, -2)])
    }

    /// An evening doze two hours before bed, with walking and a raised heart rate between: stays a nap.
    func testAnEveningDozeWithWalkingBetweenStaysANap() throws {
        let store = try makeStore()
        var scene = Scene(parts: [(-3.5, -2.5)], record: (-0.5, 6.5))
        scene.gapBPM = { h in h < -1.5 ? 92 : sleepingBPM }
        scene.gapSteps = { h in h < -1.5 ? 25 : 0 }
        try syncAndJudge(scene, at: 12, store: store)
        let row = try XCTUnwrap(try night(store))
        XCTAssertGreaterThan(row.inBedStart, hour(-2.5))
        XCTAssertEqual(row.asleepMin, 420)
        XCTAssertEqual(try napRows(store).map { DateInterval(start: $0.start, end: $0.end) }, [span(-3.5, -2.5)])
    }

    /// Two evening parts before one record (136d): both join.
    func testTwoEveningPartsBeforeOneRecordBothJoin() throws {
        let store = try makeStore()
        try syncAndJudge(Scene(parts: [(-5, -4.5), (-3, -2)], record: (-0.5, 6.5)), at: 12, store: store)
        let row = try XCTUnwrap(try night(store))
        XCTAssertEqual(row.inBedStart, hour(-5))
        XCTAssertEqual(row.asleepMin, 30 + 90 + 60 + 90 + 420)
        XCTAssertEqual(try napRows(store).count, 0)
    }

    /// A first part that starts at 17:59 is no earlier part; at 18:00 it is.
    func testAFirstPartFromSixJoinsAndOneFromAMinuteEarlierDoesNot() throws {
        let atSix = try makeStore()
        try syncAndJudge(Scene(parts: [(-6, -5)], record: (-3, 6)), at: 12, store: atSix)
        XCTAssertEqual(try night(atSix)?.inBedStart, hour(-6))
        HelioEveningMemory.clear()
        HelioEveningVerdicts.clear()
        let before = try makeStore()
        try syncAndJudge(Scene(parts: [(-6 - minutes(1), -5)], record: (-3, 6)), at: 12, store: before)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(try night(before)).inBedStart, hour(-5))
    }

    // MARK: The sync sweep (136e/136f)

    private struct SweepOptions {
        var skipFlushAt: Double?
        var failNightDeletesFrom: Double?
        var failNightDeletesUntil: Double?
        /// Hours between syncs.
        var every: Double = 1.0 / 6
        /// false: the single sync does not join (the first part stays what it is without 136); nil: either.
        var joins: Bool? = true
        /// The first sync (local hour), and the sync times when not every `every` from it.
        var from: Double = -5
        var times: [Double]?
        /// false: no comparison with the single sync, and no re-delivery or extension after the sweep.
        var comparesSingle = true
        /// How many times the night reaches Health in the sweep (more than once only when the strap extends it).
        var writes = 1
        /// false: no re-delivery and extension after the sweep.
        var tail = true
        /// Called after every sync of the sweep (and its flush), with the local hour.
        var afterEachSync: ((LocalStore, Double) throws -> Void)?
    }

    /// A sync (and flush) every `options.every` from 19:00 to noon, then a re-delivery, then an extension.
    /// After every finished sync no minute is asleep in both a nap and the night, in the store or in Health
    /// (except while a night write's delete keeps failing: then the old nap's samples stay until the owed
    /// clean runs, decision 126). After the last: the night equals the single-sync result, and Health
    /// holds exactly the stored night and naps.
    /// The store of the last `sweep`.
    private var lastSweepStore: LocalStore?

    private func sweep(_ scene: Scene, _ label: String, options: SweepOptions = SweepOptions(), file: StaticString = #filePath,
                       line: UInt = #line) async throws {
        clearOverlays()  // each sweep is a fresh install, also when one test runs several
        let store = try makeStore()
        lastSweepStore = store
        let health = FakeHealth()
        var napWrittenBeforeRecord = false
        let times = options.times ?? Array(stride(from: options.from, through: 12 + 1e-9, by: options.every))
        let over = scene.record.1 + SleepHealthGate.settleMargin / 3600
        for now in times {
            if let from = options.failNightDeletesFrom { health.failNightDeletes = now >= from && now < (options.failNightDeletesUntil ?? 99) }
            let result = try sync(scene, at: now, store: store)
            if options.skipFlushAt.map({ abs($0 - now) < 1e-6 }) != true {
                try await flush(result.nights.map(\.segments), at: hour(now), store: store, health: health)
            }
            if now < scene.record.0, health.samples.contains(where: { if case .nap = $0.owner { return true } else { return false } }) {
                napWrittenBeforeRecord = true
            }
            let at = String(format: "%@ at %.2f h", label, now)
            try options.afterEachSync?(store, now)
            XCTAssertEqual(try asleepInBothNightAndNap(store), 0, "store: \(at)", file: file, line: line)
            if !health.failNightDeletes {
                XCTAssertEqual(health.asleepInBothNightAndNap, 0, "Health: \(at)", file: file, line: line)
                // Health holds no asleep minute the store doesn't.
                let stored = try nightRows(store).flatMap { Self.asleepSpans(SleepHypnogramCodec.decode($0.hypnogramData)) }
                    + napRows(store).flatMap { Self.asleepSpans($0.stagedSegments ?? []) }
                let written = health.samples.filter { FakeHealth.isAsleep($0.stage) }.map { DateInterval(start: $0.start, end: $0.end) }
                XCTAssertEqual(Self.covered(stored, in: span(-12, 12)), Self.covered(stored + written, in: span(-12, 12)), "Health beyond the store: \(at)",
                               file: file, line: line)
            }
            // 136t: before the night is over nothing joins anywhere: no answer, and no night holds an asleep
            // minute before the record.
            if now < over - 1e-9 {
                XCTAssertNil(store.helioEveningVerdict(for: span(scene.record.0, scene.record.1)), "an answer before the night is over: \(at)",
                             file: file, line: line)
                let nightAsleep = try nightRows(store).flatMap { Self.asleepSpans(SleepHypnogramCodec.decode($0.hypnogramData)) }
                XCTAssertEqual(Self.covered(nightAsleep, in: span(scene.record.0 - 6, scene.record.0)), 0, "joined before the night is over: \(at)",
                               file: file, line: line)
            }
        }
        // 136u: the night reaches Health once, already joined, never split first and rewritten after.
        if let key = try night(store)?.night {
            XCTAssertEqual(health.nightWrites[key], options.writes, "\(label): the night was written once", file: file, line: line)
        }
        guard options.comparesSingle else { return }
        let expected = try singleSyncNight(scene)
        let partMinutes = scene.parts.reduce(0) { $0 + Int((($1.1 - $1.0) * 60).rounded()) }
        if options.joins == true {
            // The night starts at the first part and counts every part's minutes.
            XCTAssertEqual(expected?.window.start, hour(scene.parts.map(\.0).min()!), "\(label): joined", file: file, line: line)
            XCTAssertGreaterThanOrEqual(expected?.asleepMin ?? 0, Int(((scene.record.1 - scene.record.0) * 60).rounded()) + partMinutes,
                                        "\(label): joined", file: file, line: line)
        } else if options.joins == false {
            XCTAssertEqual(expected?.window.start, hour(scene.record.0), "\(label): not joined", file: file, line: line)
        }
        XCTAssertEqual(shape(try night(store)), expected, "\(label): the sweep's night is the single sync's", file: file, line: line)
        if options.joins == true { XCTAssertEqual(try napRows(store).count, 0, "\(label): no nap left", file: file, line: line) }
        // Every part's sleep is in the store once and in Health once, joined or not.
        for part in scene.parts {
            let minutes = Int(((part.1 - part.0) * 60).rounded())
            XCTAssertEqual(try storeAsleepMinutes(in: span(part.0, part.1), store), minutes, "\(label): part kept in the store", file: file, line: line)
            XCTAssertEqual(healthAsleepMinutes(in: span(part.0, part.1), health), minutes, "\(label): part kept in Health", file: file, line: line)
        }
        // Health holds the stored night and naps and nothing else this evening (the night before is its
        // own), asleep where they are asleep.
        let row = try XCTUnwrap(try night(store), label, file: file, line: line)
        let napAsleep = try napRows(store).flatMap { Self.asleepSpans($0.stagedSegments ?? []) }.filter { $0.start >= hour(-12) }
        let written = Set(health.samples.filter { FakeHealth.isAsleep($0.stage) && $0.start >= hour(-12) }.map { [$0.start, $0.end] })
        let stored = Set((Self.asleepSpans(SleepHypnogramCodec.decode(row.hypnogramData)) + napAsleep).map { [$0.start, $0.end] })
        XCTAssertEqual(written, stored, "\(label): Health holds the stored night", file: file, line: line)
        if options.joins == true, scene.record.0 - scene.parts.map(\.1).max()! > 1 + minutes(10) {
            XCTAssertTrue(napWrittenBeforeRecord, "\(label): the first part reached Health as a nap before the record", file: file, line: line)
        }

        guard options.tail else { return }
        // A re-delivery: nothing changes.
        try await syncAndFlush(scene, at: 13, store: store, health: health)
        XCTAssertEqual(shape(try night(store)), expected, "\(label): re-delivered", file: file, line: line)
        // An extension (the strap re-stages the end 20 min later): the night grows at the end, its
        // first part and gap stay, and Health holds the grown night.
        var extended = scene
        extended.record.1 += minutes(20)
        try await syncAndFlush(extended, at: 13.5, store: store, health: health)
        try await flush([], at: hour(18), store: store, health: health)
        let grown = try XCTUnwrap(try night(store), label, file: file, line: line)
        XCTAssertEqual(grown.inBedStart, expected?.window.start, "\(label): extended", file: file, line: line)
        XCTAssertEqual(grown.inBedEnd, hour(extended.record.1), "\(label): extended", file: file, line: line)
        XCTAssertEqual(grown.asleepMin, (expected?.asleepMin ?? 0) + 20, "\(label): extended", file: file, line: line)
        let grownNaps = try napRows(store).flatMap { Self.asleepSpans($0.stagedSegments ?? []) }.filter { $0.start >= hour(-12) }
        let rewritten = Set(health.samples.filter { FakeHealth.isAsleep($0.stage) && $0.start >= hour(-12) }.map { [$0.start, $0.end] })
        let grownStored = Set((Self.asleepSpans(SleepHypnogramCodec.decode(grown.hypnogramData)) + grownNaps).map { [$0.start, $0.end] })
        XCTAssertEqual(rewritten, grownStored, "\(label): Health holds the extended night", file: file, line: line)
        XCTAssertEqual(health.asleepInBothNightAndNap, 0, "\(label): extended", file: file, line: line)
    }

    /// A record whose heart rate falls through its first hour (62 bpm for 15 min, then 50): the level
    /// is 50 once the hour is whole.
    private func falling(_ scene: Scene, from high: UInt8 = 62, to low: UInt8 = 50, for span: Double = 0.25) -> Scene {
        var s = scene
        let start = s.record.0
        s.recordBPM = { h in h < start + span ? high : low }
        return s
    }

    // MARK: 136t: judged once, when the night is over

    /// The strap's heart rate stops 30 min into the record's first hour and comes back only 40 min after
    /// the night ends. The night is judged once it is over, on the half hour stored, and reaches Health
    /// once, joined: never written split and rewritten for the join after.
    func testANightWhoseHeartRateStopsInItsFirstHourIsJudgedOnceAndWrittenOnce() async throws {
        var scene = Scene(parts: [(-1.5, -1.0)], record: (0, 7))
        scene.recordBPM = { h in h < 0.5 ? sleepingBPM : 0 }
        scene.outsideBPM = { h in h > 0 && h < 7 + minutes(40) ? 0 : upBPM }
        try await sweep(scene, "heart rate stops at 00:30, back at 07:40")
    }

    /// The same with a part wider than the lead-in reaches (60 min, then a 90 min gap): the sweep ends with
    /// the single sync's night, not a night that depends on when the syncs ran.
    func testAWideEveningPartWithHeartRateBackAfterTheNightEndsAsTheSingleSync() async throws {
        var scene = Scene(parts: [(-2.5, -1.5)], record: (0, 7))
        scene.recordBPM = { h in h < 0.5 ? sleepingBPM : 0 }
        scene.outsideBPM = { h in h > 0 && h < 7 + minutes(40) ? 0 : upBPM }
        try await sweep(scene, "a 60 min part, heart rate back at 07:40")
    }

    /// 136y: the flush that judges the night offers Health the stored night, and a later flush repeating
    /// the same sync's copy (`ContentView.flushHealth` passes the last sync's nights) changes nothing.
    func testAFlushOffersHealthTheStoredNightNeverTheSyncsCopy() async throws {
        let store = try makeStore()
        let health = FakeHealth()
        for at in stride(from: -4.0, to: 6.75, by: 1.0 / 6) { try await syncAndFlush(stillGap, at: at, store: store, health: health) }
        let copy = try sync(stillGap, at: 7, store: store).nights.map(\.segments)
        try await flush(copy, at: hour(7), store: store, health: health)
        try await flush(copy, at: hour(7.5), store: store, health: health)
        let row = try XCTUnwrap(try night(store))
        XCTAssertEqual(row.inBedStart, hour(-3))
        XCTAssertEqual(try napRows(store).count, 0)
        let written = Set(health.samples.filter { FakeHealth.isAsleep($0.stage) && $0.start >= hour(-12) }.map { [$0.start, $0.end] })
        XCTAssertEqual(written, Set(Self.asleepSpans(SleepHypnogramCodec.decode(row.hypnogramData)).map { [$0.start, $0.end] }))
        XCTAssertEqual(health.nightWrites[row.night], 1)
        XCTAssertNil(StrapNightDeclinedOverlay.load(storedNight: row.night))
    }

    // MARK: 136u: the sweeps

    /// Sync times from `from` to noon, 1 to 47 min apart (a fixed sequence).
    private static func irregular(from: Double) -> [Double] {
        var seed: UInt64 = 136
        var t = from
        var out: [Double] = []
        while t <= 12 {
            out.append(t)
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            t += Double(1 + Int(seed >> 33) % 47) / 60
        }
        return out
    }

    /// A 30 min part ending `gap` min before a 7 h record from 22:45 and from 00:30, still at the sleeping
    /// level between, synced at `times` (every `every` from an hour before the part, or irregular). After
    /// every sync and flush nothing is asleep twice and Health holds nothing the store doesn't; nothing joins
    /// before the night is over; the night reaches Health once; the sweep ends with the single sync's night.
    private func matrix(every: Double?, _ label: String) async throws {
        for recordStart in [-1.25, 0.5] {
            for gap in [0.0, 5, 10, 20, 36, 59, 60, 61, 90, 120] {
                let partEnd = recordStart - minutes(gap)
                let scene = Scene(parts: [(partEnd - 0.5, partEnd)], record: (recordStart, recordStart + 7))
                var options = SweepOptions(joins: nil, from: partEnd - 1)
                if let every { options.every = every } else { options.times = Self.irregular(from: partEnd - 1) }
                try await sweep(scene, String(format: "%@, record %.2f, gap %.0f", label, recordStart, gap), options: options)
            }
        }
    }

    func testTheSweepsEveryThreeMinutes() async throws { try await matrix(every: 3.0 / 60, "every 3 min") }
    func testTheSweepsEverySevenMinutes() async throws { try await matrix(every: 7.0 / 60, "every 7 min") }
    func testTheSweepsEveryTenMinutes() async throws { try await matrix(every: 10.0 / 60, "every 10 min") }
    func testTheSweepsEveryTwentyFiveMinutes() async throws { try await matrix(every: 25.0 / 60, "every 25 min") }
    func testTheSweepsAtIrregularTimes() async throws { try await matrix(every: nil, "irregular") }

    /// The same, every 10 min, with the heart rate 47 min late, missing for 24 min of the first hour, and
    /// missing from the first hour's end to 40 min after the night.
    func testTheSweepsWithHeartRateLateOrMissing() async throws {
        for recordStart in [-1.25, 0.5] {
            for gap in [20.0, 90] {
                let partEnd = recordStart - minutes(gap)
                let base = Scene(parts: [(partEnd - 0.5, partEnd)], record: (recordStart, recordStart + 7))
                var late = base
                late.activityLag = minutes(47)
                var partly = base
                partly.recordBPM = { h in h >= recordStart + 0.6 && h < recordStart + 1 ? 0 : sleepingBPM }
                var rest = base
                rest.recordBPM = { h in h < recordStart + 1 ? sleepingBPM : 0 }
                rest.outsideBPM = { h in h > recordStart && h < recordStart + 7 + minutes(40) ? 0 : upBPM }
                for (scene, what) in [(late, "47 min late"), (partly, "missing for 24 min of the first hour"), (rest, "missing after the first hour")] {
                    // A known limit older than 136: activity minutes 47 min late and a 20 min gap. When the
                    // record arrives, the part's minutes are only partly readable; afterwards the activity
                    // round starts at its own cursor (the record's end holds temperature's), so each later
                    // sync fetches a slice of the part shorter than `minNapLength` and it is never a
                    // block, a nap or a remembered part. The per-sync checks still hold.
                    let lost = scene.activityLag > minutes(gap) + scene.lag
                    try await sweep(scene, String(format: "%@, record %.2f, gap %.0f", what, recordStart, gap),
                                    options: SweepOptions(joins: nil, from: partEnd - 1, comparesSingle: !lost))
                }
            }
        }
    }

    // MARK: 136u: the moment

    /// Syncs and flushes every 10 min from 20:00 to `until`.
    private func syncsUntil(_ until: Double, _ scene: Scene, store: LocalStore, health: FakeHealth) async throws {
        for at in stride(from: -4.0, through: until + 1e-9, by: 1.0 / 6) { try await syncAndFlush(scene, at: at, store: store, health: health) }
    }

    private func writtenAsleep(_ health: FakeHealth) -> Set<[Date]> {
        Set(health.samples.filter { FakeHealth.isAsleep($0.stage) && $0.start >= hour(-12) }.map { [$0.start, $0.end] })
    }

    private func storedAsleep(_ store: LocalStore) throws -> Set<[Date]> {
        let night = try XCTUnwrap(try night(store))
        let naps = try napRows(store).flatMap { Self.asleepSpans($0.stagedSegments ?? []) }.filter { $0.start >= hour(-12) }
        return Set((Self.asleepSpans(SleepHypnogramCodec.decode(night.hypnogramData)) + naps).map { [$0.start, $0.end] })
    }

    /// Sleep Focus ends 5 min after the record: the flush 10 min after it treats the night as over, joins it
    /// and writes it once, before the 20 min margin.
    func testSleepFocusEndingJudgesTheNightAtOnce() async throws {
        let store = try makeStore()
        let health = FakeHealth()
        try await syncsUntil(6.5, stillGap, store: store, health: health)
        XCTAssertEqual(try night(store)?.inBedStart, hour(-2), "not judged before Focus ends (the lead-in to the nap)")
        let result = try sync(stillGap, at: 6.5 + minutes(10), store: store)
        try await flush(result.nights.map(\.segments), at: hour(6.5 + minutes(10)), store: store, health: health,
                        finalization: SleepFocusFinalization.Nights(focusEnd: hour(6.5 + minutes(5)), fromPersisted: false))
        let row = try XCTUnwrap(try night(store))
        XCTAssertEqual(row.inBedStart, hour(-3))
        XCTAssertEqual(health.nightWrites[row.night], 1)
        XCTAssertEqual(writtenAsleep(health), try storedAsleep(store))
    }

    /// 19 min after the record's end nothing is judged and the night is not in Health; at 20 min it is joined
    /// and written once.
    func testTheNightIsJudgedOnceItsTwentyMinuteMarginHasPassed() async throws {
        let store = try makeStore()
        let health = FakeHealth()
        try await syncsUntil(6.5, stillGap, store: store, health: health)
        try await syncAndFlush(stillGap, at: 6.5 + minutes(19), store: store, health: health)
        XCTAssertNil(store.helioEveningVerdict(for: span(-0.5, 6.5)))
        XCTAssertEqual(try napRows(store).map { DateInterval(start: $0.start, end: $0.end) }, [span(-3, -2)])
        XCTAssertNil(health.nightWrites[try XCTUnwrap(try night(store)).night])
        try await syncAndFlush(stillGap, at: 6.5 + minutes(20), store: store, health: health)
        let row = try XCTUnwrap(try night(store))
        XCTAssertEqual(row.inBedStart, hour(-3))
        XCTAssertEqual(try napRows(store).count, 0)
        XCTAssertEqual(health.nightWrites[row.night], 1)
        XCTAssertEqual(writtenAsleep(health), try storedAsleep(store))
    }

    /// No sync after the record: the backstop's flush (no night carried) holds the newest night 3 h, then
    /// judges it, joins it and writes it once.
    func testANightNoSyncCarriesIsJudgedByTheBackstopThreeHoursAfterItsEnd() async throws {
        let store = try makeStore()
        let health = FakeHealth()
        try await syncsUntil(6.5 + minutes(10), stillGap, store: store, health: health)
        try await flush([], at: hour(9.5), store: store, health: health)
        XCTAssertNil(store.helioEveningVerdict(for: span(-0.5, 6.5)), "3 h exactly: still held")
        XCTAssertEqual(try night(store)?.inBedStart, hour(-2))
        try await flush([], at: hour(9.5 + minutes(1)), store: store, health: health)
        let row = try XCTUnwrap(try night(store))
        XCTAssertEqual(row.inBedStart, hour(-3))
        XCTAssertEqual(health.nightWrites[row.night], 1)
        XCTAssertEqual(writtenAsleep(health), try storedAsleep(store))
    }

    /// Health not authorized: every flush still runs the step, so the night joins. Allowed the next day, one
    /// flush writes the joined night once.
    func testWithoutHealthTheNightStillJoinsAndReachesHealthOnceWhenAllowed() async throws {
        let store = try makeStore()
        for at in stride(from: -4.0, through: 12 + 1e-9, by: 1.0 / 6) { try syncAndJudge(stillGap, at: at, store: store) }
        let row = try XCTUnwrap(try night(store))
        XCTAssertEqual(row.inBedStart, hour(-3))
        XCTAssertEqual(try napRows(store).count, 0)
        let health = FakeHealth()
        try await flush([], at: hour(30), store: store, health: health)
        XCTAssertEqual(health.nightWrites[row.night], 1)
        XCTAssertEqual(writtenAsleep(health), try storedAsleep(store))
    }

    /// A strap flush without Health permission (the simulator never has it) still runs the step through
    /// `flushStrap`, before the writer's own guard returns.
    func testAFlushWithoutHealthPermissionStillRunsTheStep() async throws {
        let store = try makeStore()
        for at in stride(from: -4.0, through: 6.5 + 1e-9, by: 1.0 / 6) { try sync(stillGap, at: at, store: store) }
        let result = try sync(stillGap, at: 7, store: store)
        let writer = HealthKitWriter()
        XCTAssertFalse(writer.isShareAuthorized)
        _ = await HelioConnection.flushStrap(writer, store: store, timeline: timeline, nights: result.nights.map(\.segments), now: hour(7))
        XCTAssertEqual(try night(store)?.inBedStart, hour(-3))
        XCTAssertNotNil(store.helioEveningVerdict(for: span(-0.5, 6.5)))
    }

    /// Heart rate only in the night's first hour, none after it until 40 min past its end, the activity
    /// minutes all in: the activity cursor is past the hour, so the night is judged and written once its
    /// margin has passed, not held for a later heart-rate minute.
    func testANightWithNoHeartRateAfterItsFirstHourIsJudgedAtItsMargin() async throws {
        var scene = stillGap
        scene.recordBPM = { h in h < -0.5 + 1 ? sleepingBPM : 0 }
        scene.outsideBPM = { h in h > -0.5 && h < 6.5 + minutes(40) ? 0 : upBPM }
        let store = try makeStore()
        let health = FakeHealth()
        try await syncsUntil(6.5 + minutes(30), scene, store: store, health: health)
        let row = try XCTUnwrap(try night(store))
        XCTAssertNotNil(store.helioEveningVerdict(for: span(-0.5, 6.5)), "judged by 07:00")
        XCTAssertEqual(row.inBedStart, hour(-3))
        XCTAssertEqual(health.nightWrites[row.night], 1)
        XCTAssertEqual(writtenAsleep(health), try storedAsleep(store))
    }

    /// A strap flush `mayFlush` skips (the strap left before it had an identity) still runs the step.
    func testAFlushSkippedBeforeItWritesStillRunsTheStep() async throws {
        XCTAssertFalse(HelioConnection.mayFlush(timeline: timeline, strapChosen: ActiveDeviceChoiceStore.shared.isHelio,
                                                wearable: ActiveWearable.shared))
        let store = try makeStore()
        for at in stride(from: -4.0, through: 6.5 + 1e-9, by: 1.0 / 6) { try sync(stillGap, at: at, store: store) }
        let result = try sync(stillGap, at: 7, store: store)
        let flushed = await HelioConnection.healthFlush(timeline: timeline, store: store, nights: result.nights, identity: nil, now: hour(7))
        XCTAssertNil(flushed)
        XCTAssertEqual(try night(store)?.inBedStart, hour(-3))
        XCTAssertNotNil(store.helioEveningVerdict(for: span(-0.5, 6.5)))
    }

    /// 136z: the step saves when it changes something (so every screen's query refreshes) and saves nothing
    /// when it changes nothing.
    func testTheStepSavesOnlyWhenItChangesSomething() async throws {
        let store = try makeStore()
        for at in stride(from: -4.0, through: 7 + 1e-9, by: 1.0 / 6) { try sync(stillGap, at: at, store: store) }
        let saves = SaveCount()
        let observer = NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: nil, queue: nil) { _ in saves.n += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }
        _ = HelioConnection.strapNights([], store: store, timeline: timeline, now: hour(10))
        XCTAssertGreaterThan(saves.n, 0, "the join was saved")
        XCTAssertEqual(try night(store)?.inBedStart, hour(-3))
        saves.n = 0
        _ = HelioConnection.strapNights([], store: store, timeline: timeline, now: hour(10.5))
        XCTAssertEqual(saves.n, 0, "nothing changed, nothing saved")
    }

    // MARK: Waking in the night

    /// Up for 30 min after 40 min of sleep (00:30-01:10, part 22:30-23:30 before it), back to bed at 01:40:
    /// the short sleep is written as it is with no answer; the night is judged before its extension is
    /// written, and ends as the single sync's night.
    func testWakingAfterFortyMinutesWritesTheShortSleepAndJudgesTheExtension() async throws {
        var scene = Scene(parts: [(-1.5, -0.5)], record: (0.5, 0.5 + minutes(40)))
        scene.secondRecord = (0.5 + minutes(70), 7)
        var answeredAtFirstWrite: Bool?
        var options = SweepOptions(joins: true, from: -2.5, comparesSingle: true, writes: 2)
        options.afterEachSync = { store, _ in
            guard answeredAtFirstWrite == nil, let row = try self.night(store), store.mirroredNight(night: row.night) != nil else { return }
            answeredAtFirstWrite = store.helioEveningVerdict(for: span(0.5, 0.5 + minutes(40))) != nil
        }
        try await wakeSweep(scene, "40 min, then up 30", options: options)
        XCTAssertEqual(answeredAtFirstWrite, false, "the short sleep went to Health with no answer")
    }

    /// The same after 2 h of sleep (00:30-02:30, back to bed 03:00): judged and written joined before the
    /// time up ends; the extension keeps the answer and ends as the single sync's night.
    func testWakingAfterTwoHoursKeepsTheAnswerThroughTheExtension() async throws {
        var scene = Scene(parts: [(-1.5, -0.5)], record: (0.5, 2.5))
        scene.secondRecord = (3, 7)
        var first: HelioEveningVerdicts.Verdict?
        var options = SweepOptions(joins: true, from: -2.5, comparesSingle: true, writes: 2)
        options.afterEachSync = { store, now in
            if first == nil, now < 3, let kept = store.helioEveningVerdict(for: span(0.5, 2.5)) {
                first = kept
                XCTAssertEqual(try self.night(store)?.inBedStart, hour(-1.5), "joined before the time up ends")
            }
        }
        try await wakeSweep(scene, "2 h, then up 30", options: options)
        let kept = try XCTUnwrap(first, "judged before going back to bed")
        XCTAssertEqual(HelioEveningVerdicts.read().filter { $0.matches(span(0.5, 7)) }, [kept], "the extension kept the answer")
    }

    /// `sweep` for a scene with a second record: no re-delivery or extension of the first record afterwards.
    private func wakeSweep(_ scene: Scene, _ label: String, options: SweepOptions) async throws {
        var o = options
        o.tail = false
        try await sweep(scene, label, options: o)
    }

    // MARK: 136v: complete data

    /// The activity round fails from the record's start to 25 min after its end: the night is held (no answer,
    /// not in Health) while the cursor is behind, judged on the next sync with the minutes in, and ends as the
    /// single sync's night, written once.
    func testAnActivityRoundFailingAtTheEndHoldsTheNightUntilItsMinutesAreIn() async throws {
        var scene = stillGap
        scene.activityFails = { at in at >= -0.5 && at < 6.5 + minutes(25) }
        var options = SweepOptions()
        options.afterEachSync = { store, now in
            guard abs(now - (6.5 + minutes(20))) < 1e-6 else { return }
            XCTAssertNil(store.helioEveningVerdict(for: span(-0.5, 6.5)), "held at 06:50")
        }
        try await sweep(scene, "activity fails until 06:55", options: options)
    }

    /// 136w: a kept "not joined" (the activity round failed past 3 h) holds when the minutes come later and
    /// the strap then extends the night: the extension is written without the part, which stays its nap,
    /// and the answer is the one kept.
    func testAKeptAnswerIsNotJudgedAgainWhenTheStrapExtendsTheNight() async throws {
        var scene = stillGap
        scene.activityFails = { at in at >= -0.5 && at < 6.5 + 3.25 }
        let store = try makeStore()
        let health = FakeHealth()
        for at in stride(from: -4.0, through: 10.5 + 1e-9, by: 1.0 / 6) { try await syncAndFlush(scene, at: at, store: store, health: health) }
        let kept = try XCTUnwrap(store.helioEveningVerdict(for: span(-0.5, 6.5)))
        XCTAssertEqual(kept.parts, [])
        var extended = scene
        extended.record.1 += minutes(20)
        for at in [11.0, 11.5] { try await syncAndFlush(extended, at: at, store: store, health: health) }
        let row = try XCTUnwrap(try night(store))
        XCTAssertEqual(row.inBedEnd, hour(6.5 + minutes(20)), "extended")
        XCTAssertEqual(store.helioEveningVerdict(for: span(-0.5, 6.5 + minutes(20))), kept, "never judged again")
        XCTAssertEqual(try napRows(store).map { DateInterval(start: $0.start, end: $0.end) }, [span(-3, -2)])
        XCTAssertGreaterThanOrEqual(row.inBedStart, hour(-2))
        XCTAssertEqual(health.nightWrites[row.night], 2, "the first write and the extension")
        // The night only: the nap ends where the night's lead-in starts, and master's night write removes
        // such a nap's samples from Health (U1, unchanged here).
        let nightAsleep = Set(Self.asleepSpans(SleepHypnogramCodec.decode(row.hypnogramData)).map { [$0.start, $0.end] })
        XCTAssertEqual(writtenAsleep(health).filter { $0[0] >= row.inBedStart }, nightAsleep)
    }

    /// The activity round fails until 3 h 15 min after the night: held for 3 h, then judged on what is stored
    /// (no heart rate in the first hour: not joined), and never judged again when the minutes come. The part
    /// stays the nap it is in the store (Health never holds it twice; whether it keeps it at all is U1).
    func testAnActivityRoundFailingPastThreeHoursJudgesTheNightOnWhatIsStored() async throws {
        var scene = stillGap
        scene.activityFails = { at in at >= -0.5 && at < 6.5 + 3.25 }
        var options = SweepOptions(joins: nil, comparesSingle: false)
        options.afterEachSync = { store, now in
            if now <= 9.5 + 1e-6 { XCTAssertNil(store.helioEveningVerdict(for: span(-0.5, 6.5)), String(format: "held at %.2f", now)) }
        }
        try await sweep(scene, "activity fails until 09:45", options: options)
        let store = try XCTUnwrap(lastSweepStore)
        let kept = try XCTUnwrap(store.helioEveningVerdict(for: span(-0.5, 6.5)))
        XCTAssertEqual(kept.parts, [])
        XCTAssertEqual(try napRows(store).map { DateInterval(start: $0.start, end: $0.end) }, [span(-3, -2)])
    }

    // MARK: 136w/136x: the kept answer

    /// 136x: the save of the joined row fails once (a stop between the answer and the row): the answer is kept,
    /// the night is held from Health, and the next flush stores the joined row and writes it once.
    func testAStopBetweenTheAnswerAndTheRowHealsOnTheNextFlush() async throws {
        let store = try makeStore()
        let health = FakeHealth()
        try await syncsUntil(6.5 + minutes(10), stillGap, store: store, health: health)
        LocalStore.eveningJoinWillSave = { throw DeleteFailed() }
        defer { LocalStore.eveningJoinWillSave = {} }
        try await syncAndFlush(stillGap, at: 7, store: store, health: health)
        XCTAssertNotNil(store.helioEveningVerdict(for: span(-0.5, 6.5)), "the answer first")
        XCTAssertEqual(try night(store)?.inBedStart, hour(-2), "the row not yet")
        XCTAssertNil(health.nightWrites[try XCTUnwrap(try night(store)).night], "held from Health")
        LocalStore.eveningJoinWillSave = {}
        try await syncAndFlush(stillGap, at: 7.25, store: store, health: health)
        let row = try XCTUnwrap(try night(store))
        XCTAssertEqual(row.inBedStart, hour(-3))
        XCTAssertEqual(try napRows(store).count, 0)
        XCTAssertEqual(health.nightWrites[row.night], 1)
        XCTAssertEqual(writtenAsleep(health), try storedAsleep(store))
    }

    // MARK: 136aa: a refusal reaches a kept answer not yet in its row

    /// Asleep minutes of `span` in the stored night rows only.
    private func nightAsleepMinutes(in span: DateInterval, _ store: LocalStore) throws -> Int {
        let nights = try nightRows(store).flatMap { Self.asleepSpans(SleepHypnogramCodec.decode($0.hypnogramData)) }
        return Int((Self.covered(nights, in: span) / 60).rounded())
    }

    /// Syncs and flushes to 06:40, then the join's save fails at 07:00 (136x's stop between the answer and
    /// the row): the answer is kept with its parts, the naps are still stored.
    private func stoppedJoin(_ scene: Scene, store: LocalStore, health: FakeHealth) async throws {
        try await syncsUntil(6.5 + minutes(10), scene, store: store, health: health)
        LocalStore.eveningJoinWillSave = { throw DeleteFailed() }
        defer { LocalStore.eveningJoinWillSave = {} }
        try await syncAndFlush(scene, at: 7, store: store, health: health)
        XCTAssertFalse(try XCTUnwrap(store.helioEveningVerdict(for: span(scene.record.0, scene.record.1))).parts.isEmpty, "premise: the answer joins")
    }

    /// The wearer deletes a nap as the app does: its Health samples, then the row.
    private func deleteNap(startingAt start: Double, store: LocalStore, health: FakeHealth) throws {
        let rows = try napRows(store).filter { $0.start == hour(start) }
        XCTAssertEqual(rows.count, 1, "premise: the nap at \(start) is stored")
        health.delete { $0.owner == .nap(hour(start)) }
        store.deleteNaps(rows, reason: "user")
    }

    /// The join's save stopped, then the wearer deleted the nap the answer joins: it never comes back inside
    /// the night, in the store or in Health, and the answer no longer holds it.
    func testANapDeletedAfterAStoppedJoinNeverComesBackInsideTheNight() async throws {
        let store = try makeStore()
        let health = FakeHealth()
        try await stoppedJoin(stillGap, store: store, health: health)
        try deleteNap(startingAt: -3, store: store, health: health)
        try await syncAndFlush(stillGap, at: 7.25, store: store, health: health)
        try await flush([], at: hour(8), store: store, health: health)
        XCTAssertEqual(try storeAsleepMinutes(in: span(-3, -2), store), 0, "store")
        XCTAssertEqual(healthAsleepMinutes(in: span(-3, -2), health), 0, "Health")
        XCTAssertEqual(store.helioEveningVerdict(for: span(-0.5, 6.5))?.parts, [])
        XCTAssertEqual(health.nightWrites[try XCTUnwrap(try night(store)).night], 1)
    }

    /// Two parts chained (the nearer joined first, the farther through it), the join's save stopped, the
    /// nearer nap deleted: neither part comes back, and the farther stays the nap it is.
    func testAChainWithTheNearerNapDeletedJoinsNeitherPart() async throws {
        let scene = Scene(parts: [(-5, -4.5), (-3, -2)], record: (-0.5, 6.5))
        let store = try makeStore()
        let health = FakeHealth()
        try await stoppedJoin(scene, store: store, health: health)
        XCTAssertEqual(store.helioEveningVerdict(for: span(-0.5, 6.5))?.parts.count, 2, "premise: both parts")
        try deleteNap(startingAt: -3, store: store, health: health)
        try await syncAndFlush(scene, at: 7.25, store: store, health: health)
        XCTAssertEqual(try nightAsleepMinutes(in: span(-5, -2), store), 0)
        XCTAssertEqual(try napRows(store).map { DateInterval(start: $0.start, end: $0.end) }, [span(-5, -4.5)])
        XCTAssertEqual(store.helioEveningVerdict(for: span(-0.5, 6.5))?.parts, [])
        XCTAssertEqual(try asleepInBothNightAndNap(store), 0)
        XCTAssertEqual(health.asleepInBothNightAndNap, 0)
    }

    /// The same chain with the FARTHER nap deleted: the nearer part still joins, the farther never.
    func testAChainWithTheFartherNapDeletedStillJoinsTheNearer() async throws {
        let scene = Scene(parts: [(-5, -4.5), (-3, -2)], record: (-0.5, 6.5))
        let store = try makeStore()
        let health = FakeHealth()
        try await stoppedJoin(scene, store: store, health: health)
        try deleteNap(startingAt: -5, store: store, health: health)
        try await syncAndFlush(scene, at: 7.25, store: store, health: health)
        let row = try XCTUnwrap(try night(store))
        XCTAssertEqual(row.inBedStart, hour(-3))
        XCTAssertEqual(try nightAsleepMinutes(in: span(-5, -4.5), store), 0)
        XCTAssertEqual(try storeAsleepMinutes(in: span(-3, -2), store), 60)
        XCTAssertEqual(try napRows(store).count, 0)
        XCTAssertEqual(store.helioEveningVerdict(for: span(-0.5, 6.5))?.parts.count, 1)
        XCTAssertEqual(health.nightWrites[row.night], 1)
        XCTAssertEqual(writtenAsleep(health), try storedAsleep(store))
    }

    /// The join's save stopped, then the wearer EDITS the nap instead: the part never joins, the edited nap
    /// stays as edited.
    func testANapEditedAfterAStoppedJoinNeverJoins() async throws {
        let store = try makeStore()
        let health = FakeHealth()
        try await stoppedJoin(stillGap, store: store, health: health)
        XCTAssertTrue(try store.editNap(originalStart: hour(-3), newStart: hour(-3), newEnd: hour(-2.25)))
        try await syncAndFlush(stillGap, at: 7.25, store: store, health: health)
        XCTAssertEqual(try nightAsleepMinutes(in: span(-3, -2), store), 0)
        XCTAssertEqual(store.helioEveningVerdict(for: span(-0.5, 6.5))?.parts, [])
        let naps = try napRows(store)
        XCTAssertEqual(naps.count, 1)
        XCTAssertTrue(naps.allSatisfy(\.isManuallyEdited))
        XCTAssertEqual(try asleepInBothNightAndNap(store), 0)
    }

    /// A part already IN the stored night stays, whatever nap is later added and deleted over it: the
    /// app's own add refuses a nap inside the night; a manual nap row there anyway (an older build's) is
    /// deleted; then the strap extends the night and the part is still joined.
    func testAPartAlreadyInTheNightStaysWhenANapOverItIsDeleted() async throws {
        let store = try makeStore()
        let health = FakeHealth()
        try await syncsUntil(7, stillGap, store: store, health: health)
        XCTAssertEqual(try night(store)?.inBedStart, hour(-3), "premise: joined and stored")
        XCTAssertFalse(try store.addManualNap(start: hour(-3), end: hour(-2.5)), "the add refuses a nap inside the night")
        let manual = StoredNap(start: hour(-3), end: hour(-2.5), asleepMin: 30, isLongNap: false)
        manual.isManuallyAdded = true
        store.context.insert(manual)
        try store.context.save()
        store.deleteNaps([manual], reason: "user")
        var extended = stillGap
        extended.record.1 += minutes(20)
        for at in [8.0, 8.5] { try await syncAndFlush(extended, at: at, store: store, health: health) }
        let row = try XCTUnwrap(try night(store))
        XCTAssertEqual(row.inBedEnd, hour(6.5 + minutes(20)), "extended")
        XCTAssertEqual(row.inBedStart, hour(-3), "the part stays")
        XCTAssertEqual(try nightAsleepMinutes(in: span(-3, -2), store), 60)
        XCTAssertEqual(store.helioEveningVerdict(for: span(-0.5, 6.5))?.parts.count, 1)
        XCTAssertEqual(writtenAsleep(health), try storedAsleep(store))
    }

    // MARK: 136ad: the recorded zone, not the phone's

    /// The night's syncs in New York (where the strap records) until 06:40, then the phone in `zone` for the
    /// flush that judges it. The test host's `Calendar.current` follows `NSTimeZone.default` (its
    /// `TimeZone.current` does not), so the zone truly changes for the step.
    private func judgedIn(_ zone: String, _ scene: Scene, store: LocalStore, health: FakeHealth) async throws {
        try await syncsUntil(scene.record.1 + minutes(10), scene, store: store, health: health)
        XCTAssertNil(store.helioEveningVerdict(for: span(scene.record.0, scene.record.1)), "premise: not judged before the zone change")
        NSTimeZone.default = TimeZone(identifier: zone)!
        XCTAssertEqual(Calendar.current.timeZone.identifier, zone, "premise: the zone changed")
        try await syncAndFlush(scene, at: scene.record.1 + minutes(30), store: store, health: health)
    }

    /// A night recorded in New York (a part 19:30-20:30, the record from 22:00) is judged in Los Angeles,
    /// London and Tokyo: it joins as it does in New York (18:00 and the night's key in the recorded zone).
    func testANightRecordedInNewYorkJoinsTheSameJudgedInAnotherZone() async throws {
        let scene = Scene(parts: [(-4.5, -3.5)], record: (-2, 6))
        for zone in ["America/Los_Angeles", "Europe/London", "Asia/Tokyo"] {
            clearOverlays()
            NSTimeZone.default = recordedZone
            let store = try makeStore()
            let health = FakeHealth()
            try await judgedIn(zone, scene, store: store, health: health)
            let row = try XCTUnwrap(try night(store), zone)
            XCTAssertEqual(row.inBedStart, hour(-4.5), "joined: \(zone)")
            XCTAssertEqual(try napRows(store).count, 0, zone)
            XCTAssertEqual(store.helioEveningVerdict(for: span(-2, 6))?.parts.count, 1, zone)
            XCTAssertEqual(writtenAsleep(health), try storedAsleep(store), zone)
        }
    }

    /// A part from 17:30 recorded time never joins and one from 18:30 does, judged in Los Angeles, London
    /// or Tokyo.
    func testAPartFrom1730RecordedNeverJoinsAndOneFrom1830DoesInAnyZone() async throws {
        for zone in ["America/Los_Angeles", "Europe/London", "Asia/Tokyo"] {
            for (start, joins) in [(-6.5, false), (-5.5, true)] {
                clearOverlays()
                NSTimeZone.default = recordedZone
                let scene = Scene(parts: [(start, start + 0.5)], record: (start + 2, 6))
                let store = try makeStore()
                let health = FakeHealth()
                try await judgedIn(zone, scene, store: store, health: health)
                let row = try XCTUnwrap(try night(store), zone)
                let label = "\(zone), part from \(start)"
                if joins {
                    XCTAssertEqual(row.inBedStart, hour(start), label)
                } else {
                    XCTAssertGreaterThanOrEqual(row.inBedStart, hour(start + 0.5), label)
                    XCTAssertEqual(try nightAsleepMinutes(in: span(start, start + 0.5), store), 0, label)
                }
                XCTAssertEqual(try asleepInBothNightAndNap(store), 0, label)
            }
        }
    }

    /// 136ad's list: a stored strap night keeps its recorded zone; a reset keeps it (the rows stay); 30 days,
    /// the bound, and a value that doesn't decode or has another version reads as empty.
    func testTheRecordedZonesAreKeptBoundedAndVersioned() throws {
        let store = try makeStore()
        try sync(stillGap, at: 7, store: store)
        let row = try XCTUnwrap(try night(store))
        let zone = try XCTUnwrap(store.helioRecordedZone(overlapping: DateInterval(start: row.inBedStart, end: row.inBedEnd)))
        XCTAssertEqual(zone.secondsFromGMT(for: hour(0)), recordedZone.secondsFromGMT(for: hour(0)))
        let kept = HelioNightZones.read()
        let reset = SyncStateReset(defaults: .standard, syncRunning: { false }, workoutRunning: { false }, clearStrapBusyLatch: {})
        XCTAssertEqual(reset.run(), .done)
        XCTAssertEqual(HelioNightZones.read(), kept, "kept through the reset")
        let unknown = try JSONEncoder().encode(HelioNightZones.Value(version: 2, nights: kept))
        for bad: Any in [Data("not json".utf8), unknown, "text", Data()] {
            UserDefaults.standard.set(bad, forKey: HelioNightZones.key)
            XCTAssertEqual(HelioNightZones.read(), [], "\(bad)")
            XCTAssertNil(store.helioRecordedZone(overlapping: span(-1, 6)))
        }
        HelioNightZones.clear()
        let tokyo = TimeZone(identifier: "Asia/Tokyo")!
        LocalStore.keepHelioNightZone(tokyo, window: span(-1, 6), now: hour(6) + HelioEveningMemory.lifetime)
        XCTAssertEqual(store.helioRecordedZone(overlapping: span(5, 7)), tokyo)
        LocalStore.keepHelioNightZone(recordedZone, window: span(23, 30), now: hour(6) + HelioEveningMemory.lifetime + 60)
        XCTAssertNil(store.helioRecordedZone(overlapping: span(-1, 6)), "gone 30 days after it ended")
        for day in 2..<(HelioEveningMemory.limit + 5) {
            LocalStore.keepHelioNightZone(tokyo, window: span(Double(day) * 24 - 1, Double(day) * 24 + 6), now: hour(0))
        }
        XCTAssertEqual(HelioNightZones.read().count, HelioEveningMemory.limit)
    }

    /// Joined in New York; the strap extends the night after the phone moved to Los Angeles: the kept
    /// answer is found (matched by overlap alone, never by a key made in another zone), the extension is
    /// stored, and the joined part survives in the store and in Health.
    func testAnExtensionAfterAZoneChangeFindsTheAnswerAndKeepsThePart() async throws {
        let store = try makeStore()
        let health = FakeHealth()
        try await syncsUntil(7.5, stillGap, store: store, health: health)
        XCTAssertEqual(try night(store)?.inBedStart, hour(-3), "premise: joined in New York")
        NSTimeZone.default = TimeZone(identifier: "America/Los_Angeles")!
        XCTAssertNotNil(store.helioEveningVerdict(for: span(-0.5, 6.5)), "the answer is found after the zone change")
        var extended = stillGap
        extended.record.1 += minutes(20)
        for at in [8.0, 8.5, 12.0] { try await syncAndFlush(extended, at: at, store: store, health: health) }
        let row = try XCTUnwrap(try night(store))
        XCTAssertEqual(row.inBedStart, hour(-3), "the part survives")
        XCTAssertEqual(try nightAsleepMinutes(in: span(-3, -2), store), 60)
        XCTAssertEqual(healthAsleepMinutes(in: span(-3, -2), health), 60)
        XCTAssertEqual(try napRows(store).count, 0)
        XCTAssertNotNil(store.helioEveningVerdict(for: DateInterval(start: row.inBedStart, end: row.inBedEnd)))
        XCTAssertEqual(row.inBedEnd, hour(6.5 + minutes(20)), "extended")
    }

    /// After the answer: a relaunch (a new store over the same data), re-deliveries with the record's start
    /// moved 5 min either way, and a switch to the ring all leave the joined night as it is, and nothing is
    /// judged again.
    func testTheKeptAnswerHoldsThroughRelaunchesMovedReDeliveriesAndADeviceSwitch() async throws {
        for moved in [-5.0, 5.0] {
            clearOverlays()
            let store = try makeStore()
            let health = FakeHealth()
            try await syncsUntil(7, stillGap, store: store, health: health)
            let before = try XCTUnwrap(try night(store))
            let window = DateInterval(start: before.inBedStart, end: before.inBedEnd)
            let asleep = before.asleepMin
            let answers = HelioEveningVerdicts.read()
            let relaunched = LocalStore(store.context)
            var later = stillGap
            later.record.0 += minutes(moved)
            try await syncAndFlush(later, at: 8, store: relaunched, health: health)
            let row = try XCTUnwrap(try night(relaunched))
            XCTAssertEqual(DateInterval(start: row.inBedStart, end: row.inBedEnd), window, "moved \(moved)")
            XCTAssertEqual(row.asleepMin, asleep, "moved \(moved)")
            XCTAssertEqual(try napRows(relaunched).count, 0, "moved \(moved)")
            XCTAssertEqual(HelioEveningVerdicts.read(), answers, "moved \(moved): never judged again")
            XCTAssertEqual(health.asleepInBothNightAndNap, 0)
        }
        ownership.install(DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: .distantPast), .init(family: .ringConn, since: hour(9))]))
        let store = try makeStore()
        clearOverlays()
        try await syncsUntil(7, stillGap, store: store, health: FakeHealth())
        let answers = HelioEveningVerdicts.read()
        let before = shape(try night(store))
        try await syncAndFlush(stillGap, at: 13, store: store, health: FakeHealth())
        XCTAssertEqual(shape(try night(store)), before, "after the switch to the ring")
        XCTAssertEqual(HelioEveningVerdicts.read(), answers)
    }

    /// The kept answers survive "Reset sync state" (not in its inventory); a value that doesn't decode or has
    /// another version reads as empty; an answer goes 30 days after its night, and at most `limit` are kept.
    func testTheKeptAnswersSurviveAResetAndAreBoundedAndVersioned() async throws {
        XCTAssertFalse(SyncStateReset.derivedSleepKeys.contains(HelioEveningVerdicts.key))
        XCTAssertFalse(SyncStateReset.clearedKeys.contains(HelioEveningVerdicts.key))
        let store = try makeStore()
        try await syncsUntil(7, stillGap, store: store, health: FakeHealth())
        let answers = HelioEveningVerdicts.read()
        XCTAssertFalse(answers.isEmpty)
        let reset = SyncStateReset(defaults: .standard, syncRunning: { false }, workoutRunning: { false }, clearStrapBusyLatch: {})
        XCTAssertEqual(reset.run(), .done)
        XCTAssertEqual(HelioEveningVerdicts.read(), answers, "kept through the reset")

        let unknown = try JSONEncoder().encode(HelioEveningVerdicts.Value(version: 2, verdicts: answers))
        for bad: Any in [Data("not json".utf8), unknown, [[1.0, 2.0]], "text", Data()] {
            UserDefaults.standard.set(bad, forKey: HelioEveningVerdicts.key)
            XCTAssertEqual(HelioEveningVerdicts.read(), [], "\(bad)")
        }

        HelioEveningVerdicts.clear()
        func answer(_ day: Int) -> HelioEveningVerdicts.Verdict {
            let night = span(Double(day) * 24 - 1, Double(day) * 24 + 6)
            return HelioEveningVerdicts.Verdict(record: [night.start.timeIntervalSince1970, night.end.timeIntervalSince1970], parts: [],
                                                notJoined: 0)
        }
        LocalStore.keepHelioEveningVerdict(answer(0), now: hour(6) + HelioEveningMemory.lifetime)
        LocalStore.keepHelioEveningVerdict(answer(1), now: hour(6) + HelioEveningMemory.lifetime)
        XCTAssertEqual(HelioEveningVerdicts.read().count, 2, "kept 30 days")
        LocalStore.keepHelioEveningVerdict(answer(1), now: hour(6) + HelioEveningMemory.lifetime + 60)
        XCTAssertEqual(HelioEveningVerdicts.read(), [answer(1)], "gone a minute later; the same night's answer replaced")
        for day in 2..<(HelioEveningMemory.limit + 5) { LocalStore.keepHelioEveningVerdict(answer(day), now: hour(0)) }
        XCTAssertEqual(HelioEveningVerdicts.read().count, HelioEveningMemory.limit)
    }

    /// A ring-only install: the step writes nothing, not even an answer.
    func testARingOnlyInstallKeepsNoAnswer() throws {
        ownership.install(DeviceOwnershipLog())
        let store = try makeStore()
        try syncAndJudge(stillGap, at: 12, store: store)
        XCTAssertNil(UserDefaults.standard.object(forKey: HelioEveningVerdicts.key))
        XCTAssertNil(UserDefaults.standard.object(forKey: HelioEveningMemory.key))
    }

    // MARK: 136k: no judgement before the level is final

    /// The first part 90 min before an after-midnight record, a 70 bpm still gap, and a record whose
    /// heart rate falls from 62 to 50 in its first hour. On the final level (50) the gap ends the walk, so
    /// a single sync keeps the first part a nap. Syncing every 10 min never joins it early on the first
    /// minutes' level, so the part is never lost from the store or Health.
    func testAFallingFirstHourNeverJoinsEarlyAndTheFirstPartStaysANap() async throws {
        var scene = falling(Scene(parts: [(-1.5, -1.0)], record: (0.5, 7)))
        scene.gapBPM = { _ in 70 }
        let store = try makeStore()
        try syncAndJudge(scene, at: 12, store: store)
        XCTAssertEqual(try night(store)?.inBedStart, hour(0.5), "single sync: not joined")
        XCTAssertEqual(try napRows(store).map { DateInterval(start: $0.start, end: $0.end) }, [span(-1.5, -1.0)], "single sync: a nap")
        try await sweep(scene, "falling first hour, 70 bpm gap", options: SweepOptions(joins: false))
    }

    /// The same with a milder fall (58 to 50) and a 66 bpm gap.
    func testAMildlyFallingFirstHourNeverJoinsEarly() async throws {
        var scene = falling(Scene(parts: [(-1.5, -1.0)], record: (0.5, 7)), from: 58)
        scene.gapBPM = { _ in 66 }
        try await sweep(scene, "mildly falling first hour, 66 bpm gap", options: SweepOptions(joins: false))
    }

    /// A 62 bpm gap is asleep on the first minutes' level (60) and awake on the final one (50): every
    /// sync ends at the single sync's night, joined with the gap awake, and no awake minute in Health is
    /// written as sleep.
    func testAGapWhoseStageFlipsWithTheLevelIsJudgedOnceOnTheFinalLevel() async throws {
        var scene = falling(Scene(parts: [(-1.5, -1.0)], record: (0.5, 7)), from: 60)
        scene.gapBPM = { _ in 62 }
        let single = try singleSyncNight(scene)
        XCTAssertEqual(single?.window.start, hour(-1.5))
        XCTAssertEqual(single?.asleepMin, 30 + 390, "the gap is awake: only the part and the record are asleep")
        try await sweep(scene, "stage flips with the level")
    }

    func testTheSweepGivesTheSingleSyncNightForAStillGap() async throws {
        try await sweep(stillGap, "still gap 90 min")
    }

    /// The record's heart rate falls through its first hour (60 to 52): the gap at 55 is asleep on both.
    func testTheSweepGivesTheSingleSyncNightForAStillGapWithAFallingFirstHour() async throws {
        try await sweep(falling(stillGap, from: 60, to: 52, for: minutes(20)), "still gap, falling first hour")
    }

    /// The record's heart rate rises through its first hour (48 to 54): the gap at 55 is awake on the
    /// first minutes' level and asleep on the final one.
    func testTheSweepGivesTheSingleSyncNightForAStillGapWithARisingFirstHour() async throws {
        let scene = falling(stillGap, from: 48, to: 54, for: minutes(20))
        XCTAssertEqual(try singleSyncNight(scene)?.asleepMin, 60 + 90 + 420, "asleep on the final level")
        try await sweep(scene, "still gap, rising first hour")
    }

    /// An awake gap (63 bpm) under a falling first hour (60 to 52): asleep on the first minutes' level,
    /// awake on the final one.
    func testTheSweepGivesTheSingleSyncNightForAnAwakeGapWithAFallingFirstHour() async throws {
        var scene = falling(stillGap, from: 60, to: 52, for: minutes(20))
        scene.gapBPM = { _ in 63 }
        XCTAssertEqual(try singleSyncNight(scene)?.asleepMin, 60 + 420, "awake on the final level")
        try await sweep(scene, "awake gap, falling first hour")
    }

    func testTheSweepGivesTheSingleSyncNightForTheLongestShape() async throws {
        try await sweep(Scene(parts: [(-4, -2.5)], record: (-4 + 1.5 + minutes(115), 4.5)), "90 min part, 115 min gap")
    }

    func testTheSweepGivesTheSingleSyncNightForAnAwakeGap() async throws {
        var scene = stillGap
        scene.gapBPM = { _ in sleepingBPM + 8 }
        try await sweep(scene, "awake gap")
    }

    func testTheSweepGivesTheSingleSyncNightForTwoEveningParts() async throws {
        try await sweep(Scene(parts: [(-5, -4.5), (-3, -2)], record: (-0.5, 6.5)), "two parts")
    }

    /// A short gap before a record that starts after midnight: the record is a night on its first delivery.
    func testTheSweepGivesTheSingleSyncNightForAShortGapBeforeARecordAfterMidnight() async throws {
        try await sweep(Scene(parts: [(-1, -0.25)], record: (0.5, 7)), "45 min gap, record after midnight")
    }

    /// Killed between the store and the flush on the sync that first stores the joined night.
    func testTheSweepHoldsWhenKilledBetweenTheStoreAndTheFlush() async throws {
        try await sweep(stillGap, "killed before the flush", options: SweepOptions(skipFlushAt: 0 + 1.0 / 6))
    }

    /// The night write's delete fails for the first hours it is written: the old nap's samples stay
    /// (the clean is owed) until a delete succeeds, then the invariant holds again.
    func testTheSweepRecoversFromAFailedHealthDelete() async throws {
        try await sweep(stillGap, "failed delete", options: SweepOptions(failNightDeletesFrom: 9, failNightDeletesUntil: 11))
    }

    /// A 35 min gap before a record that starts before midnight: on the record's first delivery it is no
    /// overnight sleep yet and the part is no nap (within the hour), and later syncs no longer fetch the
    /// part's minutes. The remembered part (136l) joins it on every grid.
    func testTheSweepJoinsAShortGapBeforeARecordBeforeMidnight() async throws {
        try await sweep(Scene(parts: [(-2, -1.5)], record: (-1.5 + minutes(35), 5.5)), "35 min gap, record before midnight")
    }

    // MARK: 136g: forward only

    /// A night already in Health before this build (written from the record, its first part a nap in
    /// Health too) is unchanged by re-deliveries: row, nap, mirror record and Health.
    func testANightAlreadyInHealthIsUnchangedByReDeliveries() async throws {
        let store = try makeStore()
        let health = FakeHealth()
        // Master's state, built through the same paths: the night from the record, written; the first part
        // a strap nap, written. (The first sync's minutes are as still as tonight's, so the stored rows
        // would let the walk reach the first part.)
        var before = stillGap
        before.partsMarkedAsleep = false
        try await syncAndFlush(before, at: 10, store: store, health: health)
        let napSegments = [SleepSegment(start: hour(-3), end: hour(-2), stage: .inBed),
                           SleepSegment(start: hour(-3), end: hour(-2), stage: HelioSleepSelection.activityBlockStage)]
        try store.saveNap(start: hour(-3), end: hour(-2), asleepMin: 60, isLongNap: false, segments: napSegments, family: .zeppOS)
        try await flush([], at: hour(10), store: store, health: health)
        HelioEveningVerdicts.clear()  // a night written before this build has no kept answer (136z)
        let written = shape(try night(store))
        let key = try XCTUnwrap(try night(store)).night
        let mirror = try XCTUnwrap(store.mirroredNight(night: key), "the night is in Health")
        XCTAssertEqual(written?.window.start, hour(-0.5))
        XCTAssertTrue(health.samples.contains { $0.owner == .nap(hour(-3)) }, "the nap is in Health")
        let samples = health.samples.map(\.uuid)
        for at in [10.5, 11.0, 12.0] {
            try await syncAndFlush(stillGap, at: at, store: store, health: health)
            XCTAssertEqual(shape(try night(store)), written, "at \(at)")
            XCTAssertEqual(try napRows(store).map { DateInterval(start: $0.start, end: $0.end) }, [span(-3, -2)], "at \(at)")
            XCTAssertEqual(store.mirroredNight(night: key)?.signature, mirror.signature, "at \(at)")
            XCTAssertEqual(health.samples.map(\.uuid), samples, "at \(at)")
        }
    }

    /// An edited night is untouched, and so is its first part's nap.
    func testAnEditedNightIsUntouched() async throws {
        let store = try makeStore()
        try syncAndJudge(Scene(parts: [], record: stillGap.record), at: 12, store: store)
        let row = try XCTUnwrap(try night(store))
        row.isManuallyEdited = true
        row.editedInBedStart = hour(-0.75)
        row.editedInBedEnd = hour(6.5)
        try store.context.save()
        let napSegments = [SleepSegment(start: hour(-3), end: hour(-2), stage: .inBed),
                           SleepSegment(start: hour(-3), end: hour(-2), stage: HelioSleepSelection.activityBlockStage)]
        try store.saveNap(start: hour(-3), end: hour(-2), asleepMin: 60, isLongNap: false, segments: napSegments, family: .zeppOS)
        let before = shape(row)
        try syncAndJudge(stillGap, at: 12.5, store: store)
        XCTAssertEqual(shape(try night(store)), before)
        XCTAssertTrue(try XCTUnwrap(try night(store)).isManuallyEdited)
        XCTAssertEqual(try napRows(store).map { DateInterval(start: $0.start, end: $0.end) }, [span(-3, -2)])
    }

    /// A night edited BEFORE it was ever judged: the step leaves it alone, though nothing else would (it has
    /// no answer and no Health record, and its first part would join). Joining it would keep the edited
    /// window but remove the first part's nap, so that sleep would be in neither.
    func testANightEditedBeforeItIsJudgedKeepsItsFirstPartsNap() throws {
        let store = try makeStore()
        try sync(stillGap, at: 12, store: store)
        let row = try XCTUnwrap(try night(store))
        XCTAssertNil(store.helioEveningVerdict(for: span(-0.5, 6.5)), "premise: not judged yet")
        XCTAssertEqual(try napRows(store).map { DateInterval(start: $0.start, end: $0.end) }, [span(-3, -2)], "premise: a nap")
        row.isManuallyEdited = true
        row.editedInBedStart = hour(-0.75)
        row.editedInBedEnd = hour(6.5)
        try store.context.save()
        let before = shape(row)
        XCTAssertEqual(store.judgeHelioEveningNights(carried: [], timeline: timeline, now: hour(12.5)), [])
        XCTAssertEqual(shape(try night(store)), before)
        XCTAssertEqual(try napRows(store).map { DateInterval(start: $0.start, end: $0.end) }, [span(-3, -2)], "the nap stays")
        XCTAssertNil(store.helioEveningVerdict(for: span(-0.5, 6.5)), "no answer is kept")
    }

    /// A nap the person added over the first part is untouched, and the night doesn't reach over it.
    func testAManualNapIsUntouchedAndNotJoined() throws {
        let store = try makeStore()
        XCTAssertTrue(try store.addManualNap(start: hour(-3), end: hour(-2)))
        try syncAndJudge(stillGap, at: 12, store: store)
        let row = try XCTUnwrap(try night(store))
        XCTAssertGreaterThanOrEqual(row.inBedStart, hour(-2))
        XCTAssertEqual(row.asleepMin, 420)
        let naps = try napRows(store)
        XCTAssertEqual(naps.map { DateInterval(start: $0.start, end: $0.end) }, [span(-3, -2)])
        XCTAssertTrue(naps.allSatisfy(\.isManuallyAdded))
    }

    // MARK: The lead-in still stops at a nap that can't join (136o)

    /// The night's lead-in from the stored hypnogram (decision 77), if any.
    private func leadIn(_ store: LocalStore) throws -> DateInterval? {
        HelioSleepSelection.leadIn(in: SleepHypnogramCodec.decode(try XCTUnwrap(try night(store)).hypnogramData))
    }

    /// The strap's evening sleep 17:45-19:30 starts before 18:00, so it never joins, though the wearer
    /// lay still at the sleeping level for the 90 min to the record: it stays a nap, and the night's
    /// lead-in stops exactly at its end.
    func testTheLeadInStopsAtAStrapNapThatStartsBefore1800() throws {
        let store = try makeStore()
        try syncAndJudge(Scene(parts: [(-6.25, -4.5)], record: (-3, 6)), at: 12, store: store)
        let row = try XCTUnwrap(try night(store))
        XCTAssertEqual(try leadIn(store), span(-4.5, -3), "the lead-in stops at the nap's end")
        XCTAssertEqual(row.inBedStart, hour(-4.5))
        XCTAssertEqual(row.asleepMin, 540, "the record's sleep only")
        XCTAssertEqual(try napRows(store).map { DateInterval(start: $0.start, end: $0.end) }, [span(-6.25, -4.5)], "still a nap")
    }

    /// A nap the wearer added 21:00-22:00, then 90 min lying still at the sleeping level to the record:
    /// the manual nap never joins, and the night's lead-in stops exactly at its end.
    func testTheLeadInStopsAtAManualNap() throws {
        let store = try makeStore()
        XCTAssertTrue(try store.addManualNap(start: hour(-3), end: hour(-2)))
        var scene = stillGap
        scene.partsMarkedAsleep = false
        try syncAndJudge(scene, at: 12, store: store)
        let row = try XCTUnwrap(try night(store))
        XCTAssertEqual(try leadIn(store), span(-2, -0.5), "the lead-in stops at the manual nap's end")
        XCTAssertEqual(row.inBedStart, hour(-2))
        XCTAssertEqual(row.asleepMin, 420, "the record's sleep only")
        let naps = try napRows(store)
        XCTAssertEqual(naps.map { DateInterval(start: $0.start, end: $0.end) }, [span(-3, -2)])
        XCTAssertTrue(naps.allSatisfy(\.isManuallyAdded))
    }

    /// The ring's nap 21:00-22:00, the strap chosen at 22:00, then 90 min lying still at the sleeping
    /// level to the record: the ring's nap never joins and stays, and the night's lead-in stops exactly
    /// at its end.
    func testTheLeadInStopsAtTheOtherDevicesNap() throws {
        ownership.install(DeviceOwnershipLog(entries: [.init(family: .ringConn, since: .distantPast),
                                                       .init(family: .zeppOS, since: hour(-2))]))
        let store = try makeStore()
        try store.saveNap(start: hour(-3), end: hour(-2), asleepMin: 60, isLongNap: false, family: .ringConn)
        var scene = stillGap
        scene.partsMarkedAsleep = false
        try syncAndJudge(scene, at: 12, store: store)
        let row = try XCTUnwrap(try night(store))
        XCTAssertEqual(try leadIn(store), span(-2, -0.5), "the lead-in stops at the ring nap's end")
        XCTAssertEqual(row.inBedStart, hour(-2))
        XCTAssertEqual(row.asleepMin, 420, "the record's sleep only")
        XCTAssertEqual(try napRows(store).map { DateInterval(start: $0.start, end: $0.end) }, [span(-3, -2)], "the ring's nap stays")
    }

    // MARK: Devices

    /// A ring-only install: the strap's sync stores nothing, as before.
    func testARingOnlyInstallStoresNothing() throws {
        ownership.install(DeviceOwnershipLog())
        let store = try makeStore()
        let result = try syncAndJudge(stillGap, at: 12, store: store)
        XCTAssertEqual(result.nights.count, 0)
        XCTAssertEqual(try nightRows(store).count, 0)
        XCTAssertEqual(try napRows(store).count, 0)
    }

    /// The ring's stored night is left exactly as it is.
    func testTheRingsNightIsUntouched() throws {
        ownership.install(DeviceOwnershipLog(entries: [.init(family: .ringConn, since: .distantPast),
                                                       .init(family: .zeppOS, since: hour(8))]))
        let store = try makeStore()
        let segments = [SleepSegment(start: hour(-3), end: hour(6.5), stage: .inBed),
                        SleepSegment(start: hour(-3), end: hour(6.5), stage: .asleepCore)]
        var extras = LocalStore.SleepNightExtras()
        extras.hypnogram = segments
        let key = Calendar.current.startOfDay(for: hour(0))
        _ = try store.saveSleepSummary(SleepStaging.summary(segments), night: key, inBedStart: hour(-3), inBedEnd: hour(6.5),
                                       sleepOnset: hour(-3), sleepWake: hour(6.5), extras: extras)
        let before = shape(try night(store))
        try syncAndJudge(stillGap, at: 12, store: store)
        XCTAssertEqual(try nightRows(store).count, 1)
        XCTAssertEqual(shape(try night(store)), before)
    }

    /// The strap was chosen between the first part and the record: the first part is the ring's time and
    /// never joins; the strap's night is the record's.
    func testADeviceSwitchBetweenTheFirstPartAndTheRecordKeepsThemApart() throws {
        ownership.install(DeviceOwnershipLog(entries: [.init(family: .ringConn, since: .distantPast),
                                                       .init(family: .zeppOS, since: hour(-1.5))]))
        let store = try makeStore()
        try syncAndJudge(stillGap, at: 12, store: store)
        let row = try XCTUnwrap(try night(store))
        XCTAssertGreaterThanOrEqual(row.inBedStart, hour(-1.5))
        XCTAssertEqual(row.asleepMin, 420)
        XCTAssertEqual(try napRows(store).count, 0)
    }

    // MARK: Decisions 104 and 129 with an earlier part present

    /// Decision 104: a written first part of the night, then a longer later sleep delivered alone, with an
    /// evening part before the written one (stored as a nap). The later sleep is promoted and the written
    /// part becomes a nap as before; the evening part stays the nap it is.
    func testAPromotionWithAnEveningPartPresentIsUnchanged() async throws {
        let store = try makeStore()
        let health = FakeHealth()
        // The evening part: stored as a nap by the evening's syncs (a separate block, more than an hour
        // before the first record).
        let evening = Scene(parts: [(-4, -3)], record: (-0.5, 1.5))
        for at in stride(from: -2.5, through: -1.0, by: 0.5) { try await syncAndFlush(evening, at: at, store: store, health: health) }
        XCTAssertEqual(try napRows(store).map { DateInterval(start: $0.start, end: $0.end) }, [span(-4, -3)])
        // The first record (23:30 to 01:30) is stored, settles and is written; then the strap holds only
        // the later sleep (03:00 to 09:00), with the wearer up between.
        for at in [2.0, 2.5, 5.0] { try await syncAndFlush(evening, at: at, store: store, health: health) }
        let firstNight = try XCTUnwrap(try night(store))
        XCTAssertEqual(DateInterval(start: firstNight.inBedStart, end: firstNight.inBedEnd).end, hour(1.5))
        XCTAssertNotNil(store.mirroredNight(night: firstNight.night), "the first part is in Health")
        var later = Scene(parts: [], record: (3, 9))
        later.previousNight = evening.previousNight
        later.gapBPM = { _ in upBPM }
        later.gapSteps = { _ in 30 }
        let result = try await syncAndFlush(later, at: 12.5, store: store, health: health)
        XCTAssertEqual(result.sleepRound?.demoted, 1)
        XCTAssertEqual(try night(store).map { DateInterval(start: $0.inBedStart, end: $0.inBedEnd).end }, hour(9))
        let naps = try napRows(store).map { DateInterval(start: $0.start, end: $0.end) }
        XCTAssertTrue(naps.contains(span(-4, -3)), "the evening part stays a nap: \(naps)")
        XCTAssertTrue(naps.contains { $0.start >= hour(-0.75) && $0.end <= hour(1.5) }, "the written first part is a nap: \(naps)")
    }

    /// Decision 129: a first part within the hour of the record is shown as settling while it is held;
    /// once the night joins it, it is no longer shown.
    func testASettlingFirstPartGoesOnceTheNightJoinsIt() throws {
        let store = try makeStore()
        let scene = Scene(parts: [(-1, -0.25)], record: (0.5, 7))
        try sync(scene, at: 0.25, store: store)
        XCTAssertTrue(LocalStore.helioSettlingNaps().contains(span(-1, -0.25)), "settling before the record")
        try sync(scene, at: 0.5 + 1.0 / 6, store: store)
        try syncAndJudge(scene, at: 12, store: store)
        XCTAssertEqual(try night(store)?.inBedStart, hour(-1))
        XCTAssertFalse(LocalStore.helioSettlingNaps().contains { $0.start < hour(0.5) && hour(-1) < $0.end }, "no longer settling")
        XCTAssertEqual(try napRows(store).count, 0)
    }

    // MARK: Decision 136i: diagnostics

    func testTheSleepRoundLineCountsTheEveningPartsAndHoldsNoTime() throws {
        let store = try makeStore()
        try syncAndJudge(stillGap, at: 12, store: store)
        let joined = try sync(stillGap, at: 12.5, store: store)
        let line = try XCTUnwrap(joined.sleepRound?.text)
        XCTAssertTrue(line.hasSuffix("; evening parts: joinedAsleep=1 joinedAwake=0 notJoined=0"), line)
        XCTAssertNil(line.range(of: #"\d{1,2}:\d{2}"#, options: .regularExpression), line)

        HelioEveningMemory.clear()
        HelioEveningVerdicts.clear()
        let apart = try makeStore()
        var tripped = stillGap
        tripped.gapSteps = { h in abs(h - (-0.5 - minutes(10))) < minutes(0.5) ? 40 : 0 }
        try syncAndJudge(tripped, at: 12, store: apart)
        let kept = try XCTUnwrap(try sync(tripped, at: 12.5, store: apart).sleepRound?.text)
        XCTAssertTrue(kept.hasSuffix("; evening parts: joinedAsleep=0 joinedAwake=0 notJoined=1"), kept)

        HelioEveningMemory.clear()
        HelioEveningVerdicts.clear()
        let none = try makeStore()
        try syncAndJudge(Scene(parts: [], record: stillGap.record), at: 12, store: none)
        let plain = try XCTUnwrap(try sync(Scene(parts: [], record: stillGap.record), at: 12.5, store: none).sleepRound?.text)
        XCTAssertFalse(plain.contains("evening parts"), plain)
    }

    // MARK: 136l: the evening part is remembered

    /// Gaps of 15, 36 and 59 min before a record from `recordStart`, synced every `every` hours with the
    /// record readable while in progress: each sweep ends at the single sync's night, joined.
    private func shortGapSweeps(recordStart: Double, every: Double, _ label: String) async throws {
        for gap in [15.0, 36, 59] {
            let partEnd = recordStart - minutes(gap)
            let scene = Scene(parts: [(partEnd - 0.5, partEnd)], record: (recordStart, recordStart + 7))
            try await sweep(scene, "\(label), \(Int(gap)) min gap", options: SweepOptions(every: every))
            clearOverlays()
        }
    }

    func testShortGapsBeforeARecordFrom2245JoinWhenSyncingEveryTenMinutes() async throws {
        try await shortGapSweeps(recordStart: -1.25, every: 1.0 / 6, "record 22:45, every 10 min")
    }

    func testShortGapsBeforeARecordFrom2245JoinWhenSyncingEverySevenMinutes() async throws {
        try await shortGapSweeps(recordStart: -1.25, every: 7.0 / 60, "record 22:45, every 7 min")
    }

    func testShortGapsBeforeARecordAfterMidnightJoinWhenSyncingEveryTenMinutes() async throws {
        try await shortGapSweeps(recordStart: 0.5, every: 1.0 / 6, "record 00:30, every 10 min")
    }

    func testShortGapsBeforeARecordAfterMidnightJoinWhenSyncingEverySevenMinutes() async throws {
        try await shortGapSweeps(recordStart: 0.5, every: 7.0 / 60, "record 00:30, every 7 min")
    }

    // MARK: 136q: the level is final only once the hour's heart rate is in

    /// The strap's activity minutes (its heart rate) readable 13 or 23 min later than the record, so the
    /// first hour's heart rate is complete one or two 10-min syncs after the record has covered the hour,
    /// with half of it already in. The level falls (62 bpm for 29 min, then 50: the whole hour's median is
    /// 50, a partial one's 62) or rises (48, then 56): the part joins either way, and the 90 min gap (60
    /// or 58 bpm) is awake on the whole hour's falling level and asleep on the partial one's, or the
    /// reverse when it rises. After every sync, a night that holds the part has the gap the whole hour
    /// gives; the sweep ends at the single sync's night.
    private func lateHeartRateSweep(rising: Bool, lag: Double) async throws {
        var scene = Scene(parts: [(-1.5, -1.0)], record: (0.5, 7))
        scene.activityLag = lag
        scene.gapBPM = { _ in rising ? 58 : 60 }
        scene.recordBPM = { h in h < 0.5 + minutes(28.5) ? (rising ? 48 : 62) : (rising ? 56 : 50) }
        let label = "\(rising ? "rising" : "falling") level, heart rate \(Int((lag * 60).rounded())) min late"
        let gap = span(-1.0, 0.5)
        let final = rising ? 90 : 0
        var judged: [Double] = []
        var options = SweepOptions()
        options.afterEachSync = { store, now in
            guard let row = try self.night(store) else { return }
            let hypnogram = SleepHypnogramCodec.decode(row.hypnogramData)
            let asleep = Self.asleepSpans(hypnogram)
            let partInNight = Int((Self.covered(asleep, in: span(-1.5, -1.0)) / 60).rounded())
            guard partInNight > 0 else { return }
            judged.append(now)
            XCTAssertEqual(Int((Self.covered(asleep, in: gap) / 60).rounded()), final,
                           String(format: "%@ at %.2f h: the gap as the whole hour judges it", label, now))
        }
        try await sweep(scene, label, options: options)
        XCTAssertFalse(judged.isEmpty, "\(label): joined")
    }

    func testAFallingLevelWithHeartRateOneSyncLateIsJudgedOnTheWholeHour() async throws {
        try await lateHeartRateSweep(rising: false, lag: minutes(13))
    }

    func testAFallingLevelWithHeartRateTwoSyncsLateIsJudgedOnTheWholeHour() async throws {
        try await lateHeartRateSweep(rising: false, lag: minutes(23))
    }

    func testARisingLevelWithHeartRateOneSyncLateIsJudgedOnTheWholeHour() async throws {
        try await lateHeartRateSweep(rising: true, lag: minutes(13))
    }

    func testARisingLevelWithHeartRateTwoSyncsLateIsJudgedOnTheWholeHour() async throws {
        try await lateHeartRateSweep(rising: true, lag: minutes(23))
    }

    // MARK: 136p: a part the record follows is complete

    /// Gaps of 0 to 21 min (73d's 20 min settle time and either side of it) before a record from
    /// `recordStart`, a 40 min part, synced every `every` hours with the record readable 3 min late:
    /// each sweep ends at the single sync's night, joined.
    private func recordFollowsSweeps(recordStart: Double, every: Double, _ label: String) async throws {
        for gap in [0.0, 1, 2, 5, 6, 10, 14, 19, 20, 21] {
            let partEnd = recordStart - minutes(gap)
            let scene = Scene(parts: [(partEnd - minutes(40), partEnd)], record: (recordStart, recordStart + 7))
            try await sweep(scene, "\(label), \(Int(gap)) min gap", options: SweepOptions(every: every))
            clearOverlays()
        }
    }

    func testAPartTheRecordFollowsWithinTwentyMinutesJoinsBeforeA2245RecordEveryTenMinutes() async throws {
        try await recordFollowsSweeps(recordStart: -1.25, every: 1.0 / 6, "record 22:45, every 10 min")
    }

    func testAPartTheRecordFollowsWithinTwentyMinutesJoinsBeforeA2245RecordEverySevenMinutes() async throws {
        try await recordFollowsSweeps(recordStart: -1.25, every: 7.0 / 60, "record 22:45, every 7 min")
    }

    func testAPartTheRecordFollowsWithinTwentyMinutesJoinsBeforeARecordAfterMidnightEveryTenMinutes() async throws {
        try await recordFollowsSweeps(recordStart: 0.25, every: 1.0 / 6, "record 00:15, every 10 min")
    }

    func testAPartTheRecordFollowsWithinTwentyMinutesJoinsBeforeARecordAfterMidnightEverySevenMinutes() async throws {
        try await recordFollowsSweeps(recordStart: 0.25, every: 7.0 / 60, "record 00:15, every 7 min")
    }

    /// Two parts, the later ending 5 min before the record at 22:45 and the earlier 75 min before that:
    /// both join, under syncs every 10 and every 7 min, as in the single sync.
    func testTwoPartsTheLaterWithinTenMinutesOfTheRecordBothJoin() async throws {
        let later = -1.25 - minutes(5)
        let scene = Scene(parts: [(later - minutes(40) - minutes(75) - 0.5, later - minutes(40) - minutes(75)), (later - minutes(40), later)],
                          record: (-1.25, 5.75))
        try await sweep(scene, "two parts, every 10 min")
        clearOverlays()
        try await sweep(scene, "two parts, every 7 min", options: SweepOptions(every: 7.0 / 60))
    }

    /// A sync (and flush) every `every` hours from 19:00 to noon, no minute asleep in both a nap and the
    /// night after any of them, then the night a single noon sync stores in a fresh store. Both stores,
    /// and the evening memory as the sweep left it.
    private func sweepAndSingle(_ scene: Scene, every: Double, _ label: String) async throws
        -> (sweep: LocalStore, single: LocalStore, health: FakeHealth, memory: HelioEveningMemory.Contents) {
        let store = try makeStore()
        let health = FakeHealth()
        var step = 0
        while true {
            let now = -5 + Double(step) * every
            if now > 12 + 1e-9 { break }
            step += 1
            try await syncAndFlush(scene, at: now, store: store, health: health)
            XCTAssertEqual(try asleepInBothNightAndNap(store), 0, String(format: "store: %@ at %.2f h", label, now))
            XCTAssertEqual(health.asleepInBothNightAndNap, 0, String(format: "Health: %@ at %.2f h", label, now))
        }
        let memory = HelioEveningMemory.read()
        HelioEveningMemory.clear()
        HelioEveningVerdicts.clear()
        let single = try makeStore()
        try syncAndJudge(scene, at: 12, store: single)
        return (store, single, health, memory)
    }

    /// A 15 min part (under `minNapLength`) 2 min before the record: no block in any sync, never
    /// remembered, so it joins in neither the sweep nor the single sync; the two nights are the same.
    func testAPartUnderTheShortestNapJoinsInNeitherTheSweepNorTheSingleSync() async throws {
        for every in [1.0 / 6, 7.0 / 60] {
            let partEnd = -1.25 - minutes(2)
            let scene = Scene(parts: [(partEnd - minutes(15), partEnd)], record: (-1.25, 5.75))
            let label = "15 min part, every \(Int((every * 60).rounded())) min"
            let (store, single, health, memory) = try await sweepAndSingle(scene, every: every, label)
            XCTAssertEqual(shape(try night(store)), shape(try night(single)), label)
            XCTAssertEqual(try storeAsleepMinutes(in: span(partEnd - minutes(15), partEnd), single), 0, "\(label): single sync")
            XCTAssertEqual(try storeAsleepMinutes(in: span(partEnd - minutes(15), partEnd), store), 0, "\(label): sweep")
            XCTAssertEqual(healthAsleepMinutes(in: span(partEnd - minutes(15), partEnd), health), 0, "\(label): Health")
            XCTAssertEqual(memory.parts.filter { $0.end > hour(-3) && $0.start < hour(-1.25) }, [], "\(label): never remembered")
            clearOverlays()
        }
    }

    /// A part the ring owns (the strap chosen at the record's start, 22:45), 2 min before the record:
    /// never remembered, never joined, the strap's night is the record's in the sweep and the single sync.
    func testAPartTheRingOwnsIsNeverRememberedBeforeTheRecord() async throws {
        for every in [1.0 / 6, 7.0 / 60] {
            ownership.install(DeviceOwnershipLog(entries: [.init(family: .ringConn, since: .distantPast),
                                                           .init(family: .zeppOS, since: hour(-1.25))]))
            let partEnd = -1.25 - minutes(2)
            let scene = Scene(parts: [(partEnd - minutes(40), partEnd)], record: (-1.25, 5.75))
            let label = "ring's part, every \(Int((every * 60).rounded())) min"
            let (store, single, _, memory) = try await sweepAndSingle(scene, every: every, label)
            XCTAssertEqual(memory.parts.filter { $0.end > hour(-3) && $0.start < hour(-1.25) }, [], "\(label): never remembered")
            XCTAssertEqual(try night(store)?.inBedStart, hour(-1.25), label)
            XCTAssertEqual(shape(try night(store)), shape(try night(single)), label)
            clearOverlays()
        }
    }

    /// A 15 min gap before a record from 23:00.
    private let shortGap = Scene(parts: [(-1.75, -1.25)], record: (-1.0, 6))

    /// The app relaunched between every two syncs (a new store on a new context of the same container):
    /// the remembered part still joins.
    func testARelaunchBetweenTheSyncsStillJoinsTheRememberedPart() async throws {
        let expected = try singleSyncNight(shortGap)
        _ = try makeStore()
        let container = try XCTUnwrap(containers.last)
        let health = FakeHealth()
        var store = LocalStore(ModelContext(container))
        for at in stride(from: -3.0, through: 12.0 + 1e-9, by: 1.0 / 6) {
            try await syncAndFlush(shortGap, at: at, store: store, health: health)
            store = LocalStore(ModelContext(container))
        }
        XCTAssertEqual(expected?.window.start, hour(-1.75))
        XCTAssertEqual(shape(try night(store)), expected)
    }

    /// Syncs every 10 min from `from` to `to`.
    private func syncs(_ scene: Scene, from: Double, to: Double, store: LocalStore, health: FakeHealth) async throws {
        for at in stride(from: from, through: to + 1e-9, by: 1.0 / 6) { try await syncAndFlush(scene, at: at, store: store, health: health) }
    }

    /// The night's own asleep minutes before `before` (local hours), in the store and in Health.
    private func nightAsleepMinutes(before: Double, _ store: LocalStore, _ health: FakeHealth) throws -> (store: Int, health: Int) {
        let row = try XCTUnwrap(try night(store))
        let span = DateInterval(start: hour(-12), end: hour(before))
        let stored = Self.covered(Self.asleepSpans(SleepHypnogramCodec.decode(row.hypnogramData)), in: span)
        let written = Self.covered(health.samples.filter { $0.owner == .night(row.night) && FakeHealth.isAsleep($0.stage) }
            .map { DateInterval(start: $0.start, end: $0.end) }, in: span)
        return (Int((stored / 60).rounded()), Int((written / 60).rounded()))
    }

    /// The wearer deletes the strap nap (through the store's nap delete, the one the app has) before the
    /// record arrives: the part never comes back inside the night, though later syncs still see its minutes.
    func testANapDeletedBeforeTheRecordArrivesNeverComesBackInsideTheNight() async throws {
        let store = try makeStore()
        let health = FakeHealth()
        try await syncs(stillGap, from: -5, to: -1, store: store, health: health)
        let nap = try XCTUnwrap(try napRows(store).first, "the part is a nap before the record")
        store.deleteNaps([nap], reason: "wearer")
        try await syncs(stillGap, from: -1 + 1.0 / 6, to: 12, store: store, health: health)
        try await syncAndFlush(stillGap, at: 13, store: store, health: health)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(try night(store)).inBedStart, hour(-2), "not joined (at most the lead-in)")
        XCTAssertEqual(try nightAsleepMinutes(before: -0.5, store, health).store, 0)
        XCTAssertEqual(try nightAsleepMinutes(before: -0.5, store, health).health, 0)
        XCTAssertFalse(HelioEveningMemory.read().parts.contains { $0.intersects(span(-3, -2)) })
    }

    /// The same delete after the record arrived, while its first hour is still pending: the night is
    /// then judged without it. (Once the night has joined the part there is no nap row left to delete.)
    func testANapDeletedWhileItsNightIsPendingNeverJoins() async throws {
        let store = try makeStore()
        let health = FakeHealth()
        try await syncs(stillGap, from: -5, to: 0.25, store: store, health: health)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(try night(store)).inBedStart, hour(-2), "pending: not judged yet (at most the lead-in)")
        XCTAssertEqual(try nightAsleepMinutes(before: -0.5, store, health).store, 0, "pending")
        let nap = try XCTUnwrap(try napRows(store).first, "still a nap while pending")
        store.deleteNaps([nap], reason: "wearer")
        try await syncs(stillGap, from: 0.25 + 1.0 / 6, to: 12, store: store, health: health)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(try night(store)).inBedStart, hour(-2), "not joined (at most the lead-in)")
        XCTAssertEqual(try nightAsleepMinutes(before: -0.5, store, health).store, 0)
        XCTAssertEqual(try nightAsleepMinutes(before: -0.5, store, health).health, 0)
    }

    /// The wearer edits the strap nap before the record arrives: the memory drops it, the night never
    /// joins it, and the edited nap stays as edited.
    func testAnEditedNapIsForgottenAndNeverJoins() async throws {
        let store = try makeStore()
        let health = FakeHealth()
        try await syncs(stillGap, from: -5, to: -1, store: store, health: health)
        XCTAssertTrue(HelioEveningMemory.read().parts.contains { $0.intersects(span(-3, -2)) }, "remembered")
        XCTAssertTrue(try store.editNap(originalStart: hour(-3), newStart: hour(-2.9), newEnd: hour(-2)))
        XCTAssertFalse(HelioEveningMemory.read().parts.contains { $0.intersects(span(-3, -2)) }, "forgotten")
        try await syncs(stillGap, from: -1 + 1.0 / 6, to: 12, store: store, health: health)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(try night(store)).inBedStart, hour(-2), "not joined (at most the lead-in to the edited nap)")
        let edited = try XCTUnwrap(try napRows(store).first)
        XCTAssertTrue(edited.isManuallyEdited)
        XCTAssertEqual(edited.editedStart, hour(-2.9))
        XCTAssertEqual(try nightAsleepMinutes(before: -0.5, store, health).store, 0)
    }

    // MARK: 136r: the refusal before the save, and only for the strap's nap

    private struct SaveStopped: Error {}

    /// The wearer deletes the strap nap before the record, and the app stops between the refusal and
    /// the delete's save (a save that fails): the nap is still there, the refusal is written, and the
    /// part never joins the night. It stays the nap it is, counted once.
    func testADeleteStoppedBeforeItsSaveLeavesTheRefusalAndThePartStaysANap() async throws {
        let store = try makeStore()
        let health = FakeHealth()
        try await syncs(stillGap, from: -5, to: -1, store: store, health: health)
        let nap = try XCTUnwrap(try napRows(store).first, "the part is a nap before the record")
        LocalStore.napWriteSave = { _ in throw SaveStopped() }
        defer { LocalStore.napWriteSave = { try $0.save() } }
        store.deleteNaps([nap], reason: "wearer")
        LocalStore.napWriteSave = { try $0.save() }
        XCTAssertEqual(try napRows(store).map { DateInterval(start: $0.start, end: $0.end) }, [span(-3, -2)], "the save stopped: the nap stays")
        XCTAssertTrue(HelioEveningMemory.read().refused.contains { $0.intersects(span(-3, -2)) }, "the refusal is already written")
        try await syncs(stillGap, from: -1 + 1.0 / 6, to: 12, store: store, health: health)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(try night(store)).inBedStart, hour(-2), "not joined (at most the lead-in)")
        XCTAssertEqual(try nightAsleepMinutes(before: -0.5, store, health).store, 0)
        XCTAssertEqual(try nightAsleepMinutes(before: -0.5, store, health).health, 0)
        XCTAssertEqual(try storeAsleepMinutes(in: span(-3, -2), store), 60, "the nap's sleep, once")
        XCTAssertEqual(try asleepInBothNightAndNap(store), 0)
        XCTAssertEqual(health.asleepInBothNightAndNap, 0)
    }

    /// The same stop between the refusal and an edit's save: the edit is not saved, the refusal is, and
    /// the part never joins.
    func testAnEditStoppedBeforeItsSaveLeavesTheRefusalAndThePartStaysANap() async throws {
        let store = try makeStore()
        let health = FakeHealth()
        try await syncs(stillGap, from: -5, to: -1, store: store, health: health)
        LocalStore.napWriteSave = { _ in throw SaveStopped() }
        defer { LocalStore.napWriteSave = { try $0.save() } }
        XCTAssertFalse(try store.editNap(originalStart: hour(-3), newStart: hour(-2.9), newEnd: hour(-2)))
        LocalStore.napWriteSave = { try $0.save() }
        let nap = try XCTUnwrap(try napRows(store).first)
        XCTAssertFalse(nap.isManuallyEdited, "the save stopped: not edited")
        XCTAssertTrue(HelioEveningMemory.read().refused.contains { $0.intersects(span(-3, -2)) }, "the refusal is already written")
        try await syncs(stillGap, from: -1 + 1.0 / 6, to: 12, store: store, health: health)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(try night(store)).inBedStart, hour(-2), "not joined (at most the lead-in)")
        XCTAssertEqual(try nightAsleepMinutes(before: -0.5, store, health).store, 0)
        XCTAssertEqual(try storeAsleepMinutes(in: span(-3, -2), store), 60, "the nap's sleep, once")
        XCTAssertEqual(try asleepInBothNightAndNap(store), 0)
    }

    /// A ring nap edited and another deleted, on a ring-only install and on an install that switched to
    /// the strap after the ring's nap: the evening memory's key is never written.
    func testARingNapEditedOrDeletedNeverWritesTheMemory() throws {
        let installs: [(String, DeviceOwnershipLog)] = [
            ("ring-only install", DeviceOwnershipLog()),
            ("the ring's time, strap later", DeviceOwnershipLog(entries: [.init(family: .ringConn, since: .distantPast),
                                                                          .init(family: .zeppOS, since: hour(-1))])),
        ]
        for (label, log) in installs {
            ownership.install(log)
            UserDefaults.standard.removeObject(forKey: HelioEveningMemory.key)
            let store = try makeStore()
            try store.saveNap(start: hour(-5), end: hour(-4), asleepMin: 60, isLongNap: false, family: .ringConn)
            try store.saveNap(start: hour(-3), end: hour(-2), asleepMin: 60, isLongNap: false, family: .ringConn)
            XCTAssertTrue(try store.editNap(originalStart: hour(-5), newStart: hour(-4.9), newEnd: hour(-4)), label)
            let second = try XCTUnwrap(try napRows(store).first { $0.start == hour(-3) }, label)
            store.deleteNaps([second], reason: "wearer")
            XCTAssertEqual(try napRows(store).count, 1, "\(label): deleted")
            XCTAssertNil(UserDefaults.standard.object(forKey: HelioEveningMemory.key), "\(label): never written")
        }
    }

    /// The ring owned the evening part (21:45 to 22:15, the strap again from 22:50): it is never
    /// remembered and never joins.
    func testAPartTheOtherDeviceOwnedIsNeverRemembered() async throws {
        ownership.install(DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: .distantPast),
                                                       .init(family: .ringConn, since: hour(-2.5)),
                                                       .init(family: .zeppOS, since: hour(-1.2))]))
        let store = try makeStore()
        let health = FakeHealth()
        try await syncs(shortGap, from: -5, to: 12, store: store, health: health)
        XCTAssertFalse(HelioEveningMemory.read().parts.contains { $0.intersects(span(-1.75, -1.25)) })
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(try night(store)).inBedStart, hour(-1.2))
    }

    /// "Reset sync state" clears the memory: a night still pending then stays as it is without 136 (no
    /// worse than before 136). A night already joined keeps the part through a reset (its own row holds
    /// it, 136e), on every later delivery.
    func testASyncResetClearsTheMemoryAndNeverUndoesAJoinedNight() async throws {
        let reset = SyncStateReset(defaults: .standard, syncRunning: { false }, workoutRunning: { false }, clearStrapBusyLatch: {})
        // A 36 min gap before a record from 00:30: once the night is stored (00:40) the strap's minutes of
        // the part are no longer fetched, and the night is pending until 01:30. The reset at 01:00 leaves
        // the remembered part as the only thing that could have joined it.
        let remembered = Scene(parts: [(-0.6, -0.1)], record: (0.5, 7.5))
        let pending = try makeStore()
        let health = FakeHealth()
        try await syncs(remembered, from: -5, to: 1, store: pending, health: health)
        // (Its in-bed start may already be 77's lead-in back over the part, awake in bed: no asleep minute.)
        XCTAssertEqual(try nightAsleepMinutes(before: 0.5, pending, health).store, 0, "pending: not judged yet")
        XCTAssertFalse(HelioEveningMemory.read().parts.isEmpty, "remembered while pending")
        XCTAssertEqual(reset.run(), .done)
        XCTAssertNil(UserDefaults.standard.object(forKey: HelioEveningMemory.key), "cleared by the reset")
        try await syncs(remembered, from: 1 + 1.0 / 6, to: 12, store: pending, health: health)
        XCTAssertEqual(try nightAsleepMinutes(before: 0.5, pending, health).store, 0, "pending through the reset: not joined")
        XCTAssertEqual(try nightAsleepMinutes(before: 0.5, pending, health).health, 0)

        clearOverlays()
        let joined = try makeStore()
        let joinedHealth = FakeHealth()
        try await syncs(shortGap, from: -5, to: 12, store: joined, health: joinedHealth)
        let before = shape(try night(joined))
        XCTAssertEqual(before?.window.start, hour(-1.75))
        XCTAssertEqual(reset.run(), .done)
        try await syncAndFlush(shortGap, at: 13, store: joined, health: joinedHealth)
        var extended = shortGap
        extended.record.1 += minutes(20)
        try await syncAndFlush(extended, at: 13.5, store: joined, health: joinedHealth)
        XCTAssertEqual(try night(joined)?.inBedStart, hour(-1.75), "the joined night survives the reset")
        XCTAssertEqual(try night(joined)?.asleepMin, (before?.asleepMin ?? 0) + 20)
    }

    /// The reset's inventory: the memory is the one sleep-derived key it clears; 127j's list stays.
    func testTheResetInventoryClearsTheMemoryAndKeepsTheKeptOutBlocks() {
        XCTAssertEqual(SyncStateReset.derivedSleepKeys, [HelioEveningMemory.key])
        let suite = "StrapEveningJoinTests.reset.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        HelioEveningMemory.write(.init(parts: [span(-2, -1.5)]), defaults)
        defaults.set([[1.0, 2.0]], forKey: LocalStore.helioKeptOutBlocksKey)
        var notes: [String] = []
        let reset = SyncStateReset(defaults: defaults, syncRunning: { false }, workoutRunning: { false }, clearStrapBusyLatch: {},
                                   note: { notes.append($0) })
        XCTAssertEqual(reset.run(), .done)
        XCTAssertNil(defaults.object(forKey: HelioEveningMemory.key))
        XCTAssertNotNil(defaults.object(forKey: LocalStore.helioKeptOutBlocksKey))
        XCTAssertTrue(notes.contains { $0.contains(HelioEveningMemory.key) })
    }

    /// Bounded: the oldest windows go past the limit; a window 30 days after it ended goes, one a minute
    /// younger stays; the same part derived longer replaces the shorter one.
    func testTheMemoryIsBoundedAndKeptThirtyDays() throws {
        let store = try makeStore()
        func sleep(_ from: Double, _ to: Double) -> HelioSleepSelection.Night {
            HelioSleepSelection.Night(segments: [SleepSegment(start: hour(from), end: hour(to), stage: .inBed)],
                                      window: span(from, to), strapScore: nil, recordedTimeZone: TimeZone(identifier: "America/New_York"))
        }
        // 130 short parts in one evening and night (3 min each, every 5 min from 18:00).
        let many = (0..<130).map { k in sleep(-6 + Double(k * 5) / 60, -6 + Double(k * 5 + 3) / 60) }
        store.rememberHelioEveningParts(many, now: hour(12))
        let kept = HelioEveningMemory.read().parts
        XCTAssertEqual(kept.count, HelioEveningMemory.limit)
        XCTAssertEqual(kept.first, span(-6 + 10.0 / 60, -6 + 13.0 / 60), "the two oldest went")

        HelioEveningMemory.clear()
        let old = sleep(-2, -1.5)
        let thirty = HelioEveningMemory.lifetime / 3600
        store.rememberHelioEveningParts([old], now: hour(-1.5))
        store.rememberHelioEveningParts([], now: hour(-1.5 + thirty))
        XCTAssertEqual(HelioEveningMemory.read().parts, [span(-2, -1.5)], "kept 30 days")
        store.rememberHelioEveningParts([], now: hour(-1.5 + thirty) + 60)
        XCTAssertEqual(HelioEveningMemory.read().parts, [], "gone a minute later")

        store.rememberHelioEveningParts([sleep(-2, -1.75)], now: hour(-1.7))
        store.rememberHelioEveningParts([sleep(-2, -1.5)], now: hour(-1.4))
        XCTAssertEqual(HelioEveningMemory.read().parts, [span(-2, -1.5)], "the same part, longer")
        // A daytime sleep (14:00) is never a part.
        store.rememberHelioEveningParts([sleep(-10, -9)], now: hour(-8))
        XCTAssertEqual(HelioEveningMemory.read().parts, [span(-2, -1.5)])
    }

    /// A value that doesn't decode, has another version or another type reads as empty, and the next
    /// sync writes a good one and still joins.
    func testACorruptOrUnknownMemoryReadsAsEmpty() async throws {
        let unknown = try JSONEncoder().encode(HelioEveningMemory.Value(version: 2, parts: [[1, 2]], refused: []))
        for bad: Any in [Data("not json".utf8), unknown, [[1.0, 2.0]], "text", Data()] {
            UserDefaults.standard.set(bad, forKey: HelioEveningMemory.key)
            XCTAssertEqual(HelioEveningMemory.read(), HelioEveningMemory.Contents(), "\(bad)")
        }
        let store = try makeStore()
        let health = FakeHealth()
        try await syncs(shortGap, from: -5, to: 12, store: store, health: health)
        XCTAssertEqual(try night(store)?.inBedStart, hour(-1.75), "joined after a corrupt value")
        XCTAssertFalse(HelioEveningMemory.read().parts.isEmpty)
    }
}
