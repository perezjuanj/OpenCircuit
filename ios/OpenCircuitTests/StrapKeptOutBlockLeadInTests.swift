import SwiftData
import XCTest
import OpenCircuitKit
import ZeppKit
@testable import OpenCircuit

// Decision 127j/127k (#497, review B-1): a block decision 127 keeps out must leave every NIGHT exactly
// as the nap row it would have been left it. Before 127 that row stopped the night's in-bed lead-in at
// the block's end on every later derivation (77c); a later sync re-delivers the night without the
// block's minutes, so without the row the lead-in grew over the kept-out minutes.
//
// Each case runs twice through the production path (`HelioSession` → `HelioStoreSink`, fake strap):
// - the CONTROL keeps the nap row, as before 127: the earlier nights' heart rate is stored under the
//   ring's id, so 127 has no sleeping level (127e) and the block is stored as a nap, exactly as master
//   stores it;
// - the KEPT-OUT run stores the same rows with the strap's id, so 127 keeps the block out.
// The night after every sync must be the same in both: window, hypnogram, and what the flush offers
// Apple Health. Every key, id, minute, night and heart rate is synthetic, rounded, and in the past.

// MARK: - Fixtures

private let kMidnight: TimeInterval = 1_789_862_400          // 2026-09-20T00:00:00Z
private let kNow = Date(timeIntervalSince1970: kMidnight + 12 * 3600)
private let kKeyHex = "00112233445566778899aabbccddeeff"
/// Local hour `h` of the test day (fixed zone); negative is the evening before.
private func hour(_ h: Double) -> Date { Calendar.current.startOfDay(for: kNow).addingTimeInterval(h * 3600) }
private func span(_ from: Double, _ to: Double) -> DateInterval { DateInterval(start: hour(from), end: hour(to)) }

private func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xff), UInt8(v >> 8)] }
private func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * UInt32($0))) & 0xff) } }
private func stamp(_ t: TimeInterval) -> [UInt8] {
    ZeppFetchTimestamp.encode(Date(timeIntervalSince1970: t), timeZone: TimeZone(identifier: "UTC")!)
}

private let light: UInt8 = 0x04
private let asleepKind = ZeppActivityMinute.kindSleep, upKind: UInt8 = 0x01, stillKind: UInt8 = 0x50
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

/// The night's record, 23:00–07:00.
private let theNight: [(Double, Double, UInt8)] = [(-1, 7, light)]

/// Activity minutes: local hours `from ..< to`, kind, steps per minute, heart-rate byte by minute index.
private struct Span {
    let from: Double, to: Double, kind: UInt8, steps: UInt8
    let hr: (Int) -> UInt8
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
    func load() -> ZeppAuthKey? { HelioKeyText.parse(kKeyHex) }
    func save(pasted text: String) throws -> Bool { true }
    func forget() {}
    func markRejected() {}
}

/// What a night is, for the comparison: its stored window and hypnogram.
private struct NightState: Equatable, CustomStringConvertible {
    let inBedStart: Date
    let inBedEnd: Date
    let hypnogram: [SleepSegment]
    var description: String { "\(inBedStart)…\(inBedEnd) \(hypnogram.map { "\($0.stage)@\($0.start)-\($0.end)" })" }
}

// MARK: - Tests

@MainActor
final class StrapKeptOutBlockLeadInTests: XCTestCase {
    private var containers: [ModelContainer] = []
    private var clock = kNow
    private let ownership = OwnershipOverride()
    private let strapID = "5B1E4C2A-0000-4000-8000-00000000127B"
    private var observabilitySuite = ""
    private var observability = ObservabilityStore()
    private var storeFiles: [URL] = []

    override func setUp() {
        super.setUp()
        UserDefaults.standard.removeObject(forKey: LocalStore.prunedNapHealthSpansKey)
        UserDefaults.standard.removeObject(forKey: LocalStore.helioKeptOutBlocksKey)
        observabilitySuite = "StrapKeptOutBlockLeadInTests.observability.\(UUID().uuidString)"
        observability = ObservabilityStore(UserDefaults(suiteName: observabilitySuite)!)
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: LocalStore.prunedNapHealthSpansKey)
        UserDefaults.standard.removeObject(forKey: LocalStore.helioKeptOutBlocksKey)
        UserDefaults().removePersistentDomain(forName: observabilitySuite)
        ownership.restore()
        containers.removeAll()
        for url in storeFiles { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        super.tearDown()
    }

    private static let models: [any PersistentModel.Type] = [
        StoredSample.self, StoredCursor.self, StoredSleepSummary.self, StoredDaily.self, StoredNap.self,
        StoredPeriodEntry.self, StoredDaytimeTemp.self, StoredStepSample.self,
    ]

    /// An in-memory store, or one on disk at `file` (a relaunch reopens it).
    private func makeStore(file: URL? = nil) throws -> LocalStore {
        let configuration = file.map { ModelConfiguration(url: $0) } ?? ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: Schema(Self.models), configurations: configuration)
        containers.append(container)
        return LocalStore(container.mainContext)
    }

    private func newStoreFile() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kept-out-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("store.sqlite")
        storeFiles.append(url)
        return url
    }

    private var timeline: SyncDeviceID { SyncDeviceID.timeline(for: .zeppOS(model: ""), identityID: strapID) }

    private func clearMirrors() {
        for day in -5...2 {
            let key = Calendar.current.startOfDay(for: hour(Double(day) * 24)).timeIntervalSince1970
            UserDefaults.standard.removeObject(forKey: "sleep.mirror.night.\(key)")
            UserDefaults.standard.removeObject(forKey: "sleep.strap.declined.night.\(key)")
        }
    }

    /// Runs `body` with local times in a fixed zone (New York), clearing mirror records and the
    /// kept-out list before and after.
    private func inFixedZone(_ body: () async throws -> Void) async throws {
        let saved = NSTimeZone.default
        NSTimeZone.default = TimeZone(identifier: "America/New_York")!
        clearMirrors()
        UserDefaults.standard.removeObject(forKey: LocalStore.helioKeptOutBlocksKey)
        defer {
            clearMirrors()
            UserDefaults.standard.removeObject(forKey: LocalStore.helioKeptOutBlocksKey)
            NSTimeZone.default = saved
        }
        try await body()
    }

    /// One strap sync at local hour `now` delivering `sessions` and the activity `spans`, through the
    /// production path.
    @discardableResult
    private func sync(_ sessions: [[(Double, Double, UInt8)]] = [theNight], spans: [Span], at now: Double,
                      store: LocalStore) throws -> HelioSyncResult {
        clock = hour(now)
        let device = FakeZeppDevice(authKey: ZeppHex.bytes(kKeyHex)!, privateKey: Array(UInt8(0x81)...UInt8(0x98)),
                                    random: Array(UInt8(0xf0)...UInt8(0xff)), writeLength: 244)
        device.services = services
        device.deviceInfoReply = deviceInfoReply
        device.dataPacketLength = 200
        device.fetchData = [.sleepSession: (stamp(hour(0).timeIntervalSince1970 - 86_400), sessions.flatMap(sessionRecord))]
        if let first = spans.first {
            let bytes = spans.flatMap { s in
                (0..<Int(((s.to - s.from) * 60).rounded())).flatMap { i -> [UInt8] in [s.kind, 0x08, s.steps, s.hr(i), 0, 0, 0, 0] }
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

    /// Three earlier strap nights (23:00–07:00, 1–3 days back) at the sleeping level. `keptOut`: their
    /// heart rate carries the strap's id (127 has a sleeping level of 55); else the ring's (no level: the
    /// control, where the block is stored as a nap exactly as before 127).
    private func seedNights(_ store: LocalStore, keptOut: Bool) throws {
        for daysBack in [3, 2, 1] {
            let offset = -24 * Double(daysBack)
            let night = HelioSleepSelection.Night(
                segments: [SleepSegment(start: hour(offset - 1), end: hour(offset + 7), stage: .inBed),
                           SleepSegment(start: hour(offset - 1), end: hour(offset + 7), stage: .asleepCore)],
                window: span(offset - 1, offset + 7), strapScore: 80, recordedTimeZone: TimeZone(identifier: "America/New_York"))
            XCTAssertEqual(try store.saveHelioNight(night, device: timeline), .inserted)
            var beats: [QuantitySample] = []
            var t = hour(offset - 1)
            while t < hour(offset + 7) {
                beats.append(QuantitySample(kind: .heartRate, start: t, value: Double(sleepingBPM)))
                t = t.addingTimeInterval(60)
            }
            _ = try store.ingest(beats, device: keptOut ? timeline : .ringConn)
        }
    }

    /// The evening and night of review PROBE1, with the block ending `minutesBeforeSleep` before 23:00:
    /// up (30 steps a minute) until the block; the block, 90 min of kind-sleep minutes (72 bpm, its last
    /// 20 at 62: level 72, 17 above sleep, kept out; a lead-in walk passes its last 20 minutes and stops
    /// at the 72s); still minutes (not kind sleep, no steps, 62 bpm) to 23:00; asleep 23:00–07:00 at 55;
    /// up after 07:00 until `until`. `sparseFirstHour` (decision 136k): no heart rate from 23:15 to 00:00,
    /// so the night's first hour is covered for 15 of its 60 minutes and 136 never judges the night.
    private func evening(minutesBeforeSleep: Double = 90, until: Double = 7 + 5.0 / 60, sparseFirstHour: Bool = false) -> [Span] {
        let blockEnd = -1 - minutesBeforeSleep / 60, blockStart = blockEnd - 1.5
        return [Span(from: blockStart - 1, to: blockStart, kind: upKind, steps: 30, hr: { _ in 85 }),
                Span(from: blockStart, to: blockEnd, kind: asleepKind, steps: 0, hr: { $0 < 70 ? 72 : 62 }),
                Span(from: blockEnd, to: -1, kind: stillKind, steps: 0, hr: { _ in 62 }),
                Span(from: -1, to: 7, kind: asleepKind, steps: 0, hr: { sparseFirstHour && (15..<60).contains($0) ? 0 : sleepingBPM }),
                Span(from: 7, to: until, kind: upKind, steps: 30, hr: { _ in 85 })]
    }

    /// A later sync's activity: only from 07:00 (the production round starts at the session nights' end).
    private func morning(until: Double) -> [Span] {
        [Span(from: 7, to: until, kind: upKind, steps: 30, hr: { _ in 85 })]
    }

    private func nightState(_ store: LocalStore) throws -> NightState {
        let row = try XCTUnwrap(try store.context.fetch(FetchDescriptor<StoredSleepSummary>()).first { $0.inBedEnd == hour(7) },
                                "the night is stored")
        return NightState(inBedStart: row.inBedStart, inBedEnd: row.inBedEnd, hypnogram: SleepHypnogramCodec.decode(row.hypnogramData))
    }

    private func napWindows(_ store: LocalStore) throws -> [DateInterval] {
        try store.context.fetch(FetchDescriptor<StoredNap>(sortBy: [SortDescriptor(\.start)])).map { DateInterval(start: $0.start, end: $0.end) }
    }

    /// Runs `steps` once as the control and once kept out, each on a fresh store and an empty kept-out
    /// list; each run returns its night after every step it chose to record. Checks the control stored
    /// the block as a nap and the kept-out run did not.
    private func compare(_ label: String, block: DateInterval, controlKeepsNap: Bool = true,
                         file: StaticString = #filePath, line: UInt = #line,
                         _ steps: (_ store: LocalStore, _ keptOut: Bool) async throws -> [NightState]) async throws {
        var results: [Bool: [NightState]] = [:]
        for keptOut in [false, true] {
            UserDefaults.standard.removeObject(forKey: LocalStore.helioKeptOutBlocksKey)
            clearMirrors()
            let store = try makeStore()
            try seedNights(store, keptOut: keptOut)
            results[keptOut] = try await steps(store, keptOut)
            if keptOut {
                XCTAssertFalse(try napWindows(store).contains(block), "\(label): kept out", file: file, line: line)
            } else if controlKeepsNap {
                XCTAssertTrue(try napWindows(store).contains(block), "\(label): the control stores the nap", file: file, line: line)
            }
        }
        let control = results[false] ?? [], keptOut = results[true] ?? []
        XCTAssertEqual(control.count, keptOut.count, label, file: file, line: line)
        for (i, (c, k)) in zip(control, keptOut).enumerated() {
            XCTAssertEqual(k, c, "\(label): the night after step \(i + 1) is not master's", file: file, line: line)
        }
    }

    // MARK: 127k: PROBE1 and its variants

    /// Review PROBE1, kept: sync A at 07:05 fetches everything (the block is kept out, the night's lead-in
    /// stops at its end, 21:30); sync B at 07:10 re-delivers the night with activity from 07:00 only.
    /// The night after B is master's (the lead-in still stops at 21:30), not 21:10.
    func testAReDeliveryWithoutTheBlocksMinutesLeavesTheNightAsTheNapRowDid() async throws {
        try await inFixedZone {
            ownership.install(.strapOwnsAllTime)
            try await compare("PROBE1", block: span(-4, -2.5)) { store, keptOut in
                try sync(spans: evening(sparseFirstHour: true), at: 7 + 5.0 / 60, store: store)
                let a = try nightState(store)
                XCTAssertEqual(a.inBedStart, hour(-2.5), "the lead-in stops at the block's end")
                if keptOut { XCTAssertEqual(try napWindows(store), []) } else { XCTAssertEqual(try napWindows(store), [span(-4, -2.5)]) }
                try sync(spans: morning(until: 7 + 10.0 / 60), at: 7 + 10.0 / 60, store: store)
                let b = try nightState(store)
                XCTAssertEqual(b.inBedStart, hour(-2.5), "after the re-delivery too")
                return [a, b]
            }
        }
    }

    /// A third sync, an hour later, still leaves the night as master does.
    func testAThirdSyncStillLeavesTheNightAsTheNapRowDid() async throws {
        try await inFixedZone {
            ownership.install(.strapOwnsAllTime)
            try await compare("third sync", block: span(-4, -2.5)) { store, _ in
                try sync(spans: evening(sparseFirstHour: true), at: 7 + 5.0 / 60, store: store)
                let a = try nightState(store)
                try sync(spans: morning(until: 7 + 10.0 / 60), at: 7 + 10.0 / 60, store: store)
                let b = try nightState(store)
                try sync(spans: morning(until: 8.25), at: 8.25, store: store)
                return [a, b, try nightState(store)]
            }
        }
    }

    /// The night already written to Apple Health between the syncs (a flush through
    /// `HelioConnection.flushStrap`, then the mirror record a successful write leaves): what the flush
    /// offers, the samples it would write, and the night after the re-delivery are master's.
    func testWithTheNightWrittenToHealthTheReDeliveryLeavesItAsTheNapRowDid() async throws {
        try await inFixedZone {
            ownership.install(.strapOwnsAllTime)
            var offered: [Bool: [[SleepSegment]]] = [:]
            var written: [Bool: [String]] = [:]
            var offeredAfter: [Bool: [[SleepSegment]]] = [:]
            try await compare("written", block: span(-4, -2.5)) { store, keptOut in
                let first = try sync(spans: evening(sparseFirstHour: true), at: 7 + 5.0 / 60, store: store)
                let a = try nightState(store)
                let at = hour(7.5)
                let input = HelioConnection.strapNights(first.nights.map(\.segments), store: store, timeline: timeline, now: at)
                offered[keptOut] = input
                written[keptOut] = input.flatMap { HealthKitWriter.sleepSamples($0, device: nil, site: "test") }
                    .map { "\($0.value)@\($0.startDate)-\($0.endDate)" }
                _ = await HelioConnection.flushStrap(HealthKitWriter(), store: store, timeline: timeline,
                                                     nights: first.nights.map(\.segments), now: at)
                let row = try XCTUnwrap(try store.context.fetch(FetchDescriptor<StoredSleepSummary>()).first { $0.inBedEnd == hour(7) })
                store.setMirroredNight(night: row.night, signature: HealthKitWriter.sleepSignature(a.hypnogram),
                                       spanStart: row.inBedStart, spanEnd: row.inBedEnd)
                let second = try sync(spans: morning(until: 7.75), at: 7.75, store: store)
                let b = try nightState(store)
                offeredAfter[keptOut] = HelioConnection.strapNights(second.nights.map(\.segments), store: store,
                                                                    timeline: timeline, now: hour(8))
                return [a, b]
            }
            XCTAssertEqual(offered[true], offered[false], "the flush offers master's night")
            XCTAssertFalse(written[false]?.isEmpty ?? true)
            XCTAssertEqual(written[true], written[false], "the samples it writes are master's")
            XCTAssertEqual(offeredAfter[true], offeredAfter[false], "after the re-delivery the flush offers what master's does")
        }
    }

    /// A relaunch between the syncs (the store reopened from disk, a new sink): the kept-out window was
    /// persisted when it was kept out, and the night after the re-delivery is master's.
    func testARelaunchBetweenTheSyncsLeavesTheNightAsTheNapRowDid() async throws {
        try await inFixedZone {
            ownership.install(.strapOwnsAllTime)
            var results: [Bool: [NightState]] = [:]
            for keptOut in [false, true] {
                UserDefaults.standard.removeObject(forKey: LocalStore.helioKeptOutBlocksKey)
                clearMirrors()
                let file = try newStoreFile()
                var store: LocalStore? = try makeStore(file: file)
                try seedNights(store!, keptOut: keptOut)
                try sync(spans: evening(sparseFirstHour: true), at: 7 + 5.0 / 60, store: store!)
                let a = try nightState(store!)
                if keptOut {
                    let saved = UserDefaults.standard.array(forKey: LocalStore.helioKeptOutBlocksKey) as? [[Double]]
                    XCTAssertEqual(saved, [[hour(-4).timeIntervalSince1970, hour(-2.5).timeIntervalSince1970]],
                                   "persisted the moment it was kept out")
                }
                store = nil
                containers.removeAll()
                let reopened = try makeStore(file: file)
                try sync(spans: morning(until: 7 + 10.0 / 60), at: 7 + 10.0 / 60, store: reopened)
                results[keptOut] = [a, try nightState(reopened)]
            }
            XCTAssertEqual(results[true], results[false])
        }
    }

    /// The sweep: the block's end from 61 to 180 min before the night's sleep, a minute at a time. After
    /// sync A and the re-delivery B, the night is master's for every one: inside the lead-in's reach
    /// (120 min) it stops at the block's end, and beyond it nothing changes.
    func testTheSweepOfTheBlocksEndLeavesEveryNightAsTheNapRowDid() async throws {
        try await inFixedZone {
            ownership.install(.strapOwnsAllTime)
            for minutes in 61...180 {
                let blockEnd = -1 - Double(minutes) / 60
                try await compare("block ends \(minutes) min before sleep", block: span(blockEnd - 1.5, blockEnd)) { store, _ in
                    try sync(spans: evening(minutesBeforeSleep: Double(minutes), sparseFirstHour: true), at: 7 + 5.0 / 60, store: store)
                    let a = try nightState(store)
                    try sync(spans: morning(until: 7 + 10.0 / 60), at: 7 + 10.0 / 60, store: store)
                    return [a, try nightState(store)]
                }
            }
        }
    }

    /// 127j: the window stops counting when master's row would have been pruned. Sync B re-delivers the
    /// night with its record starting at 22:00, 30 min after the block: its store prunes the row (76l).
    /// Sync C re-derives the night with neither the row nor the block's minutes: the lead-in no longer
    /// stops at 21:30, in both runs (it walks into the block, and past the two-hour cap gives none).
    func testAfterANightThatWouldHavePrunedTheNapTheWindowNoLongerCounts() async throws {
        try await inFixedZone {
            ownership.install(.strapOwnsAllTime)
            let earlier: [(Double, Double, UInt8)] = [(-2, 7, light)]
            try await compare("pruned", block: span(-4, -2.5), controlKeepsNap: false) { store, keptOut in
                try sync(spans: evening(), at: 7 + 5.0 / 60, store: store)
                let a = try nightState(store)
                try sync([earlier], spans: morning(until: 7 + 10.0 / 60), at: 7 + 10.0 / 60, store: store)
                let b = try nightState(store)
                XCTAssertEqual(try napWindows(store), [], "the row is pruned, or never was")
                try sync([earlier], spans: morning(until: 7 + 20.0 / 60), at: 7 + 20.0 / 60, store: store)
                let c = try nightState(store)
                XCTAssertNotEqual(c.inBedStart, hour(-2.5), "the lead-in no longer stops at the block's end")
                if keptOut { XCTAssertNil(UserDefaults.standard.array(forKey: LocalStore.helioKeptOutBlocksKey), "dropped") }
                return [a, b, c]
            }
        }
    }

    // MARK: 127j: the list itself

    /// Remembered, replaced by a longer derivation of the same block, never doubled by an overlapping
    /// one under another start, dropped 30 days after it ended, and bounded.
    func testTheListKeepsTheLongerSameBlockRefusesAnOverlapAndIsBounded() throws {
        ownership.install(.strapOwnsAllTime)
        let store = try makeStore()
        let now = hour(12)
        store.rememberHelioKeptOutBlock(span(-4, -3), now: now)
        store.rememberHelioKeptOutBlock(span(-4, -2.5), now: now)
        store.rememberHelioKeptOutBlock(span(-4, -3.5), now: now)
        store.rememberHelioKeptOutBlock(span(-3, -2), now: now)
        XCTAssertEqual(store.helioKeptOutBlockSpans(from: hour(-48), to: hour(12)), [span(-4, -2.5)])

        store.rememberHelioKeptOutBlock(span(-24 * 31, -24 * 31 + 1), now: now)
        store.rememberHelioKeptOutBlock(span(13, 14), now: now)
        XCTAssertEqual(store.helioKeptOutBlockSpans(from: hour(-24 * 40), to: hour(24)), [span(-4, -2.5), span(13, 14)],
                       "older than 30 days is not kept")

        UserDefaults.standard.removeObject(forKey: LocalStore.helioKeptOutBlocksKey)
        for day in 0..<(LocalStore.helioKeptOutBlockLimit + 10) {
            store.rememberHelioKeptOutBlock(span(Double(day) * 0.5 - 24, Double(day) * 0.5 - 23.9), now: hour(48))
        }
        let all = UserDefaults.standard.array(forKey: LocalStore.helioKeptOutBlocksKey) as? [[Double]] ?? []
        XCTAssertEqual(all.count, LocalStore.helioKeptOutBlockLimit)
        XCTAssertEqual(all.first?.first, hour(10 * 0.5 - 24).timeIntervalSince1970, "the oldest go first")
    }

    /// Dropped once the block is stored as a nap after all (an auto nap covering it), or a night is stored
    /// over it; kept beside a nap that does not cover it and a night more than 60 min away.
    func testTheWindowIsDroppedOnceAStoredNapCoversItOrANightIsOverIt() throws {
        ownership.install(.strapOwnsAllTime)
        let store = try makeStore()
        store.rememberHelioKeptOutBlock(span(13, 14), now: hour(16))
        try store.saveNap(start: hour(13.25), end: hour(13.75), asleepMin: 30, isLongNap: false, family: .zeppOS)
        XCTAssertEqual(store.helioKeptOutBlockSpans(from: hour(0), to: hour(24)), [span(13, 14)], "a narrower nap: kept")
        try store.saveNap(start: hour(13), end: hour(14), asleepMin: 60, isLongNap: false, family: .zeppOS)
        XCTAssertEqual(store.helioKeptOutBlockSpans(from: hour(0), to: hour(24)), [], "covered: dropped")
        XCTAssertNil(UserDefaults.standard.array(forKey: LocalStore.helioKeptOutBlocksKey))

        for (start, kept) in [(19 + 5.0 / 60, true), (18.5, false), (17.5, false)] {
            UserDefaults.standard.removeObject(forKey: LocalStore.helioKeptOutBlocksKey)
            let nights = try makeStore()
            nights.rememberHelioKeptOutBlock(span(17, 18), now: hour(20))
            let night = HelioSleepSelection.Night(
                segments: [SleepSegment(start: hour(start), end: hour(26), stage: .inBed),
                           SleepSegment(start: hour(start), end: hour(26), stage: .asleepCore)],
                window: span(start, 26), strapScore: 80)
            XCTAssertEqual(try nights.saveHelioNight(night, device: timeline), .inserted)
            XCTAssertEqual(nights.helioKeptOutBlockSpans(from: hour(0), to: hour(24)), kept ? [span(17, 18)] : [],
                           "a night from \(start): \(kept ? "65 min away, kept" : "near or over it, dropped")")
        }
    }

    /// Nothing remembered: nothing read from the store, nothing written.
    func testWithNothingRememberedNothingIsWritten() throws {
        let store = try makeStore()
        XCTAssertEqual(store.helioKeptOutBlockSpans(from: hour(-48), to: hour(48)), [])
        XCTAssertNil(UserDefaults.standard.object(forKey: LocalStore.helioKeptOutBlocksKey))
    }

    /// 127j: `SyncStateReset` keeps the list. It decides what a night's lead-in is, not when a sync
    /// runs; cleared, the next re-delivery would grow the night over the kept-out minutes (B-1).
    func testSyncStateResetKeepsTheList() {
        let suite = "StrapKeptOutBlockLeadInTests.reset.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set([[1.0, 2.0]], forKey: LocalStore.helioKeptOutBlocksKey)
        let reset = SyncStateReset(defaults: defaults, syncRunning: { false }, workoutRunning: { false }, clearStrapBusyLatch: {})
        XCTAssertEqual(reset.run(), .done)
        XCTAssertEqual(defaults.array(forKey: LocalStore.helioKeptOutBlocksKey) as? [[Double]], [[1.0, 2.0]])
        XCTAssertFalse(SyncStateReset.clearedKeys.contains(LocalStore.helioKeptOutBlocksKey))
        XCTAssertFalse(SyncStateReset.staleOnlyKeys.contains(LocalStore.helioKeptOutBlocksKey))
    }
}
