import SwiftData
import XCTest
import OpenCircuitKit
@testable import OpenCircuit

/// Decision 109 (#438) end to end. `RingSession` needs a real `CBPeripheral`, so these tests drive
/// the same seam its notify handler calls (`EpochArchiveStore.arriveRingFrame`), then decode, bank
/// and persist the corrected frame the way the orphan path does; the source tripwire at the bottom
/// pins that the handler really goes through that seam before any decode.
@MainActor
final class RingClockOffsetAppTests: XCTestCase {

    /// 18:00 UTC on a fixed past day: rounded, wholly in the past.
    private let evening = Date(timeIntervalSince1970: 1_772_301_600)
    private let fourHours: TimeInterval = 4 * 3600
    private var containers: [ModelContainer] = []
    private var suites: [String] = []

    override func tearDown() {
        containers.removeAll()
        for s in suites { UserDefaults().removePersistentDomain(forName: s) }
        suites.removeAll()
        super.tearDown()
    }

    private func makeStore() throws -> LocalStore {
        let container = try ModelContainer(
            for: StoredSample.self, StoredCursor.self, StoredSleepSummary.self, StoredDaily.self, StoredNap.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        containers.append(container)
        return LocalStore(container.mainContext)
    }

    private func makeDefaults() -> UserDefaults {
        let name = "oc.test.ringclock.\(UUID().uuidString)"
        suites.append(name)
        return UserDefaults(suiteName: name)!
    }

    func testClockChangeMovesTheWarningHeadAndResetsItsEvidence() {
        let store = EpochArchiveStore(namespace: "ring-x", makeDefaults())
        store.noteEpochDrain(headAt: evening, completed: false)
        store.noteEpochDrain(headAt: nil, completed: true)
        XCTAssertEqual(store.unmovedCompletedDrains, 1)

        let correction = Int(fourHours)
        store.shiftHeldEpochs(by: correction)
        let corrected = evening.addingTimeInterval(fourHours)
        XCTAssertEqual(store.archiveHeadAt, corrected)
        XCTAssertEqual(store.unmovedCompletedDrains, 0)

        store.noteEpochDrain(headAt: corrected, completed: true)
        store.shiftHeldEpochs(by: -correction)
        XCTAssertEqual(store.archiveHeadAt, evening)
        XCTAssertEqual(store.unmovedCompletedDrains, 0)
    }

    // MARK: Fake ring (its clock is a parameter)

    private struct Ring {
        var behind: TimeInterval
        let pushLag: TimeInterval = 20

        func record(at t: Date, asleep: Bool) -> [UInt8] {
            var b = [UInt8](repeating: 0, count: BulkRecord.length)
            let c = UInt32(Int(t.timeIntervalSince1970 - behind) - Command.syncEpoch)
            b[0] = UInt8(c >> 24); b[1] = UInt8((c >> 16) & 0xFF); b[2] = UInt8((c >> 8) & 0xFF); b[3] = UInt8(c & 0xFF)
            b[4] = asleep ? 58 : 78
            b[5] = 45; b[6] = 0x0a; b[7] = 0x70
            b[8] = asleep ? 0x60 : 0x12
            b[9] = 0x0a
            let awake: [UInt8] = [0, 25, 30, 20, 25]
            for k in 0..<5 { b[10 + k] = asleep ? 1 : awake[k] }
            return b
        }

        /// One live `0x4c` page per epoch: (frame, phone receipt time, the epoch's true start).
        func live(from start: Date, epochs: Int, asleep: Bool) -> [(frame: [UInt8], at: Date, epoch: Date)] {
            (0..<epochs).map { k in
                let t = start.addingTimeInterval(TimeInterval(k * BulkRecord.epochSeconds))
                var f: [UInt8] = [0x4c, 0x00, 0x00] + record(at: t, asleep: asleep)
                f.append(Frame.xorTrailer(f))
                return (f, t.addingTimeInterval(TimeInterval(BulkRecord.epochSeconds) + pushLag), t)
            }
        }
    }

    /// `RingSession`'s orphan path after arrival, step for step: a shift marks what is already
    /// persisted (109h) and moves what is held; the page is decoded, banked, its samples persisted,
    /// and it waits in `held` (the session's `pendingAdoption`) for the next drain to adopt it.
    /// `corrected` false is master (raw frames, no estimator) for the byte-identical comparisons.
    @MainActor private struct Pipeline {
        let archive: EpochArchiveStore
        let defaults: UserDefaults
        let store: LocalStore
        var clock = RingClockOffset()
        var held: [BulkRecord] = []          // the session's pendingAdoption
        var persistedBeforeShift = PersistedBeforeShift()
        var shifts: [Int] = []
        var backlogPulling = false

        mutating func arrive(_ page: (frame: [UInt8], at: Date, epoch: Date), corrected: Bool = true) throws {
            var frame = page.frame
            if corrected {
                let arrival = archive.arriveRingFrame(page.frame, receivedAt: page.at,
                                                      backlogPulling: backlogPulling, clock: &clock)
                if let d = arrival.shift {
                    persistedBeforeShift.shift(by: d, persisted: PersistedBeforeShift.alreadyPersisted(
                        pendingAdoption: held, bulkRecords: [], bulkFinalized: false, adoptedRecordCount: 0))
                    held = RingClockOffset.shifted(held, by: d)
                    shifts.append(d)
                }
                frame = arrival.frame
            }
            let records = BulkSleep.records(fromPage: frame)
            held += records
            archive.merge(records)
            _ = try store.ingest(BulkSleep.samples(from: records, verdict: .noEvidence))
        }

        /// The next drain: adopt what is held (its sleep-commit credit), re-hydrate the archive's
        /// banked-but-unpersisted records, and persist the batch's samples as `commitDrainedRecords`
        /// does. Returns the drain's records and the adoption credit.
        mutating func drain() throws -> (records: [BulkRecord], adopted: Int) {
            var bulk = held
            held.removeAll()
            let adopted = bulk.count
            bulk += StrandedEpochLedger.select(archive: archive.load(), ledger: archive.loadUnpersistedCounters(),
                                               alreadyHeld: Set(bulk.map(\.counter)))
            _ = try store.ingest(BulkSleep.samples(from: persistedBeforeShift.unpersisted(bulk), verdict: .noEvidence))
            archive.clearUnpersisted(bulk.map(\.counter))
            return (bulk, adopted)
        }

        var archiveBytes: Data? { defaults.data(forKey: "sleep.epochArchive.ring-x") }
    }

    private func pipeline() throws -> Pipeline {
        let d = makeDefaults()
        return Pipeline(archive: EpochArchiveStore(namespace: "ring-x", d), defaults: d, store: try makeStore())
    }

    private func night(_ records: [BulkRecord]) -> [SleepSegment] {
        BulkSleep.sleepSegments(from: BulkSleep.latestNightRecords(from: records))
    }

    // MARK: Behaviour

    /// A ring 4 h behind sends live pages for an hour, then a night. Once the estimate is valid the
    /// staged night and the persisted heart rate sit at the phone's real times, and the archive
    /// holds one time base.
    func testARingFourHoursBehindStoresTheNightAtTheRealTimesOnceTheEstimateIsValid() throws {
        var p = try pipeline()
        let ring = Ring(behind: fourHours)
        let bedtime = evening.addingTimeInterval(5 * 3600)
        let awake = ring.live(from: bedtime.addingTimeInterval(-3600), epochs: 24, asleep: false)
        let sleep = ring.live(from: bedtime, epochs: 192, asleep: true)
        for page in awake + sleep { try p.arrive(page) }

        XCTAssertEqual(p.shifts, [Int(fourHours)], "engaged once, at the first valid estimate")
        XCTAssertEqual(p.archive.loadRingClock().correction, Int(fourHours))

        let archived = p.archive.load()
        XCTAssertEqual(archived.count, 24 + 192, "no epoch held twice")
        XCTAssertEqual(Set(archived.map(\.counter)).count, archived.count)
        XCTAssertEqual(archived.first?.date(), awake.first?.epoch, "the uncorrected hour was shifted with the rest")
        XCTAssertEqual(archived.last?.date(), sleep.last?.epoch)
        XCTAssertTrue(zip(archived, archived.dropFirst()).allSatisfy { $1.counter - $0.counter == 150 }, "one time base")

        let stages = night(archived).filter { $0.stage != .inBed && $0.stage != .awake }
        let first = try XCTUnwrap(stages.first), last = try XCTUnwrap(stages.last)
        XCTAssertEqual(first.start.timeIntervalSince(bedtime), 0, accuracy: 150)
        XCTAssertEqual(last.end.timeIntervalSince(sleep.last!.epoch.addingTimeInterval(150)), 0, accuracy: 300)

        let hr = try p.store.samples(kind: .heartRate, from: bedtime.addingTimeInterval(-60),
                                     to: bedtime.addingTimeInterval(9 * 3600))
        XCTAssertEqual(hr.count, sleep.count, "every night epoch's heart rate, once")
        for (sample, page) in zip(hr.sorted { $0.start < $1.start }, sleep) {
            XCTAssertEqual(sample.start.timeIntervalSince(page.epoch), 0, accuracy: 150)
        }
        // Where the night would sit uncorrected (and where no real epoch was): empty. Only the half
        // hour before the estimate was valid stays where it was stored, before that.
        let ghost = try p.store.samples(kind: .heartRate, from: bedtime.addingTimeInterval(-fourHours),
                                        to: bedtime.addingTimeInterval(-3600))
        XCTAssertEqual(ghost, [])
    }

    /// On time, 5 min and 14 min behind: archive bytes, stored samples and the staged night are
    /// identical to master.
    func testRingsUnderFifteenMinutesBehindAreIdenticalToMaster() throws {
        for behind: TimeInterval in [0, 5 * 60, 14 * 60] {
            var fixed = try pipeline(), master = try pipeline()
            let ring = Ring(behind: behind)
            let bedtime = evening.addingTimeInterval(5 * 3600)
            let pages = ring.live(from: bedtime.addingTimeInterval(-3600), epochs: 24, asleep: false)
                + ring.live(from: bedtime, epochs: 192, asleep: true)
            for page in pages {
                try fixed.arrive(page)
                try master.arrive(page, corrected: false)
                XCTAssertEqual(fixed.clock.corrected(frame: page.frame), page.frame)
            }
            XCTAssertNil(fixed.clock.correction, "\(behind) s")
            XCTAssertEqual(fixed.shifts, [])
            XCTAssertEqual(fixed.archiveBytes, master.archiveBytes, "archive bytes, \(behind) s")
            let window = (bedtime.addingTimeInterval(-2 * 3600), bedtime.addingTimeInterval(10 * 3600))
            for kind in [MetricKind.heartRate, .hrvSDNN, .spo2, .respiratoryRate] {
                XCTAssertEqual(try fixed.store.samples(kind: kind, from: window.0, to: window.1),
                               try master.store.samples(kind: kind, from: window.0, to: window.1), "\(kind), \(behind) s")
            }
            XCTAssertEqual(night(fixed.archive.load()), night(master.archive.load()))
        }
    }

    private static let kinds = [MetricKind.heartRate, .hrvSDNN, .spo2, .respiratoryRate]

    private func storedCounts(_ p: Pipeline, _ from: Date, _ to: Date) throws -> [MetricKind: Int] {
        var out: [MetricKind: Int] = [:]
        for kind in Self.kinds { out[kind] = try p.store.samples(kind: kind, from: from, to: to).count }
        return out
    }

    private func rawCounts(_ frames: [[UInt8]]) -> [MetricKind: Int] {
        let raw = BulkSleep.samples(from: frames.flatMap { BulkSleep.records(fromPage: $0) }, verdict: .noEvidence)
        var out: [MetricKind: Int] = [:]
        for kind in Self.kinds { out[kind] = raw.filter { $0.kind == kind }.count }
        return out
    }

    /// The clock is fixed mid-way: the first page that proves the correction too large removes it
    /// (109j(a)), before that page is corrected; the archive and its ledger shift back by the same
    /// delta; every epoch is stored once and nothing in the future.
    func testAClockFixedMidwayShiftsTheArchiveBackAndStoresNoEpochTwice() throws {
        var p = try pipeline()
        let bedtime = evening.addingTimeInterval(5 * 3600)
        let behind = Ring(behind: fourHours).live(from: bedtime.addingTimeInterval(-3600), epochs: 24 + 96, asleep: false)
        for page in behind { try p.arrive(page) }
        XCTAssertEqual(p.archive.loadRingClock().correction, Int(fourHours))
        let corrected = p.archive.load()
        p.archive.markUnpersisted(corrected.suffix(3).map(\.counter))

        let fixedStart = bedtime.addingTimeInterval(4 * 3600)
        let onTime = Ring(behind: 0).live(from: fixedStart, epochs: 96, asleep: true)
        try p.arrive(onTime[0])
        XCTAssertEqual(p.shifts, [Int(fourHours), -Int(fourHours)], "removed on the first fixed page, by the same delta")
        XCTAssertNil(p.archive.loadRingClock().correction)
        let firstFixed = BulkSleep.records(fromPage: onTime[0].frame)[0]
        XCTAssertEqual(p.archive.load().filter { $0.counter != firstFixed.counter },
                       RingClockOffset.shifted(corrected, by: -Int(fourHours)))
        XCTAssertTrue(p.archive.load().contains(firstFixed), "the proving page stored at its raw time")
        XCTAssertEqual(p.archive.loadUnpersistedCounters(),
                       Set(corrected.suffix(3).map { $0.counter - UInt32(fourHours) }), "the ledger moved with the archive")
        for page in onTime.dropFirst() { try p.arrive(page) }

        let archived = p.archive.load()
        XCTAssertEqual(archived.count, behind.count + onTime.count, "no epoch held twice")
        XCTAssertEqual(Set(archived.map(\.counter)).count, archived.count)
        XCTAssertEqual(archived.suffix(onTime.count).map { $0.date() }, onTime.map(\.epoch), "the fixed clock's epochs at their times")
        XCTAssertEqual(Set(p.held.map(\.counter)).count, p.held.count, "held records in one base, none twice")
        let window = (evening.addingTimeInterval(-fourHours - 3600), fixedStart.addingTimeInterval(10 * 3600))
        let all = try p.store.samples(kind: .heartRate, from: window.0, to: window.1)
        XCTAssertEqual(all.count, behind.count + onTime.count, "every epoch's heart rate stored once")
        XCTAssertEqual(Set(all.map(\.start)).count, all.count)
        XCTAssertEqual(try storedCounts(p, window.0, window.1), rawCounts((behind + onTime).map(\.frame)), "each kind once")
        for kind in Self.kinds {
            XCTAssertTrue(try p.store.samples(kind: kind, from: window.0, to: window.1).allSatisfy { $0.start <= onTime.last!.at },
                          "\(kind): nothing stored in the future")
        }
    }

    /// The round-2 review's removal-with-orphans probe, every parameter: engaged at 4 h, a drain, the
    /// clock fixed, 24 on-time orphans, an awake page, a drain, 120 more on-time pages, a drain. Each
    /// kind is stored exactly once, none of the fixed clock's samples 4 h late, and no hole after it.
    func testARemovalWithOrphansStoresEachKindOnceAndLeavesNoHole() throws {
        var p = try pipeline()
        let start = evening.addingTimeInterval(5 * 3600)
        let p1 = Ring(behind: fourHours).live(from: start, epochs: 30, asleep: false)
        for pg in p1 { try p.arrive(pg) }
        _ = try p.drain()
        let fixStart = start.addingTimeInterval(30 * 150 + 600)
        let onTime = Ring(behind: 0).live(from: fixStart, epochs: 24 + 1 + 120, asleep: true)
        for pg in onTime.prefix(24) { try p.arrive(pg) }
        var removal = onTime[24]
        removal.frame = Ring(behind: 0).live(from: removal.epoch, epochs: 1, asleep: false)[0].frame   // awake
        try p.arrive(removal)
        _ = try p.drain()
        XCTAssertEqual(p.shifts, [Int(fourHours), -Int(fourHours)])
        for pg in onTime.dropFirst(25) { try p.arrive(pg) }
        _ = try p.drain()
        let window = (start.addingTimeInterval(-2 * fourHours), start.addingTimeInterval(3 * fourHours))
        let frames = (p1 + onTime.prefix(24)).map(\.frame) + [removal.frame] + onTime.dropFirst(25).map(\.frame)
        XCTAssertEqual(try storedCounts(p, window.0, window.1), rawCounts(frames), "each kind once")
        let laterHR = try p.store.samples(kind: .heartRate, from: onTime[25].epoch, to: onTime.last!.epoch.addingTimeInterval(1))
        XCTAssertEqual(laterHR.map(\.start), onTime.dropFirst(25).map(\.epoch), "no hole after the fix: 120 of 120")
        let fixedHR = try p.store.samples(kind: .heartRate, from: fixStart, to: window.1)
        XCTAssertEqual(Set(fixedHR.map(\.start)), Set(onTime.map(\.epoch)), "every fixed-clock sample at its time, none 4 h late")
    }

    /// 109j(b), the documented limit, through the arrival seam: a correct ring handing over a backlog
    /// at real-time rate (the review's 300-s / 2-epoch shape) engages; the first near-now page removes
    /// it before that page is corrected, and from that page on nothing is stored in the future.
    func testARealTimeRateBacklogEngagesThenTheFirstNearNowPageUndoesIt() throws {
        var p = try pipeline()
        let ring = Ring(behind: 0)
        let now0 = evening.addingTimeInterval(30 * 3600)
        let backlogStart = now0.addingTimeInterval(-fourHours)
        var epochs: [Date] = []
        for k in 0..<30 {
            let e = backlogStart.addingTimeInterval(TimeInterval(k * 300))
            var f: [UInt8] = [0x4c, 0x00, 0x00] + ring.record(at: e, asleep: true) + ring.record(at: e.addingTimeInterval(150), asleep: true)
            f.append(Frame.xorTrailer(f))
            try p.arrive((frame: f, at: now0.addingTimeInterval(TimeInterval(k * 300)), epoch: e))
            epochs += [e, e.addingTimeInterval(150)]
        }
        let engaged = Int(fourHours) - 300
        XCTAssertEqual(p.shifts, [engaged], "the limit: indistinguishable on the wire, not observed")
        let near = ring.live(from: now0.addingTimeInterval(30 * 300 - 170 - 150), epochs: 6, asleep: true)
        try p.arrive(near[0])
        XCTAssertEqual(p.shifts, [engaged, -engaged], "undone by the first near-now page")
        XCTAssertNil(p.archive.loadRingClock().correction)
        for pg in near.dropFirst() { try p.arrive(pg) }
        XCTAssertEqual(p.archive.load().map { $0.date() }, epochs + near.map(\.epoch), "every archived epoch at its true time")
        let nearHR = try p.store.samples(kind: .heartRate, from: near[0].epoch, to: near.last!.at)
        XCTAssertEqual(nearHR.map(\.start), near.map(\.epoch), "from the near-now page on, stored at the raw time")
        let all = try p.store.samples(kind: .heartRate, from: backlogStart.addingTimeInterval(-3600), to: now0.addingTimeInterval(86_400))
        XCTAssertTrue(all.allSatisfy { $0.start <= near.last!.at }, "nothing stored in the future")
    }

    /// The correction engages mid-night with uncorrected epochs already in the archive: after the
    /// shift a re-stage from the archive is one continuous night with no duplicated span.
    func testAMidNightEngageRestagesOneContinuousNightFromTheArchive() throws {
        var p = try pipeline()
        let bedtime = evening.addingTimeInterval(5 * 3600)
        let sleep = Ring(behind: fourHours).live(from: bedtime, epochs: 192, asleep: true)
        var engagedAt: Int?
        for (k, page) in sleep.enumerated() {
            try p.arrive(page)
            if engagedAt == nil, !p.shifts.isEmpty { engagedAt = k }
        }
        XCTAssertEqual(engagedAt, 24, "engaged with 24 uncorrected night epochs already archived")
        let archived = p.archive.load()
        XCTAssertEqual(archived.count, 192)
        XCTAssertEqual(archived.map { $0.date() }, sleep.map(\.epoch), "one continuous night at the real times")
        let stages = night(archived).filter { $0.stage != .inBed }
        XCTAssertFalse(stages.isEmpty)
        XCTAssertTrue(zip(stages, stages.dropFirst()).allSatisfy { $1.start >= $0.end }, "no duplicated span")
        XCTAssertEqual(stages.first!.start.timeIntervalSince(bedtime), 0, accuracy: 150)
    }

    /// A ring 30 min ahead: nothing corrected, nothing shifted, and diagnostics says `ahead`.
    func testARingAheadIsNotCorrectedAndDiagnosticsSaysAhead() throws {
        var p = try pipeline(), master = try pipeline()
        let pages = Ring(behind: -1800 - 20).live(from: evening, epochs: 48, asleep: false)
        for page in pages { try p.arrive(page); try master.arrive(page, corrected: false) }
        XCTAssertEqual(p.shifts, [])
        XCTAssertEqual(p.archiveBytes, master.archiveBytes)
        XCTAssertEqual(DiagnosticsReport.ringClockLine(p.archive, now: pages.last!.at),
                       "ring clock: ahead 0h30m, not corrected")
    }

    // MARK: 109g — nothing sampled while a backlog is pending or pulled

    func testNothingIsSampledWhileABacklogIsPendingOrBeingPulled() throws {
        let pages = Ring(behind: fourHours).live(from: evening, epochs: 60, asleep: false)
        var pending = try pipeline()
        pending.archive.setBacklogPending(BacklogPending(newestEpoch: evening, setAt: evening))
        for page in pages { try pending.arrive(page) }
        XCTAssertEqual(pending.shifts, [])
        XCTAssertEqual(pending.archive.loadRingClock(), RingClockOffset(), "not one sample")
        var pulling = try pipeline()
        pulling.backlogPulling = true
        for page in pages { try pulling.arrive(page) }
        XCTAssertEqual(pulling.archive.loadRingClock(), RingClockOffset(), "not one sample")
        pulling.backlogPulling = false
        for page in Ring(behind: fourHours).live(from: evening.addingTimeInterval(60 * 150), epochs: 30, asleep: false) {
            try pulling.arrive(page)
        }
        XCTAssertEqual(pulling.shifts, [Int(fourHours)], "and sampled again once the pull is over")
    }

    /// The review's correct-ring daily trickle, through the arrival seam: nothing moves.
    func testACorrectRingDailyTrickleMovesNothing() throws {
        var p = try pipeline()
        let ring = Ring(behind: 0)
        let night = ring.live(from: evening.addingTimeInterval(-16 * 3600), epochs: 144, asleep: true)
        let drainAt = night.last!.at
        for (k, pg) in night.enumerated() {
            try p.arrive((frame: pg.frame, at: drainAt.addingTimeInterval(Double(k) * 0.1), epoch: pg.epoch))
        }
        let today = drainAt.addingTimeInterval(24 * 3600 + 300)
        let backlog = ring.live(from: today.addingTimeInterval(-4 * 3600 - 30 * 150), epochs: 46, asleep: true)
        for (k, pg) in backlog.prefix(30).enumerated() {
            try p.arrive((frame: pg.frame, at: today.addingTimeInterval(Double(k) * 0.1), epoch: pg.epoch))
        }
        for (k, pg) in backlog.dropFirst(30).enumerated() {
            try p.arrive((frame: pg.frame, at: today.addingTimeInterval(Double(k + 1) * 180), epoch: pg.epoch))
        }
        XCTAssertEqual(p.shifts, [])
        XCTAssertEqual(p.archive.load().map { $0.date() }, night.map(\.epoch) + backlog.map(\.epoch), "every epoch at its time")
        let hr = try p.store.samples(kind: .heartRate, from: today.addingTimeInterval(-8 * 3600), to: today.addingTimeInterval(8 * 3600))
        XCTAssertTrue(hr.allSatisfy { Set(backlog.map(\.epoch)).contains($0.start) })
    }

    // MARK: 109h — persisted once across an engage

    /// The review's sequence (orphans banked 4 h behind before the estimate is valid, the engaging
    /// page, then the next drain adopts them), lengthened to 109g's 60-min run: every kind is stored
    /// exactly once, and the adopted records keep their sleep-commit credit.
    func testOrphansBankedBeforeAnEngageAreStoredOnceAndKeepTheirCredit() throws {
        var p = try pipeline()
        let ring = Ring(behind: fourHours)
        let start = evening.addingTimeInterval(5 * 3600)
        let asleep = ring.live(from: start, epochs: 24, asleep: true)
        // An awake engaging page, as in the review: it carries no SpO₂, so it moves no SpO₂ watermark.
        let engaging = ring.live(from: start.addingTimeInterval(24 * 150), epochs: 1, asleep: false)
        for pg in asleep { try p.arrive(pg) }
        XCTAssertEqual(p.shifts, [])
        try p.arrive(engaging[0])
        XCTAssertEqual(p.shifts, [Int(fourHours)])
        let drained = try p.drain()
        XCTAssertEqual(drained.adopted, 25, "all 25 adopted: their sleep-commit credit stands")
        XCTAssertEqual(drained.records.map { $0.date() }, (asleep + engaging).map(\.epoch), "staged at the real times")
        let raw = BulkSleep.samples(from: (asleep + engaging).flatMap { BulkSleep.records(fromPage: $0.frame) },
                                    verdict: .noEvidence)
        let window = (start.addingTimeInterval(-fourHours - 3600), start.addingTimeInterval(fourHours + 3600))
        for kind in [MetricKind.heartRate, .hrvSDNN, .spo2, .respiratoryRate] {
            let stored = try p.store.samples(kind: kind, from: window.0, to: window.1)
            XCTAssertEqual(stored.count, raw.filter { $0.kind == kind }.count, "\(kind): each epoch once")
        }
    }

    /// 109i(c): a banked-but-unpersisted record re-hydrated after an engage is corrected once.
    func testARehydratedRecordIsCorrectedOnce() throws {
        var p = try pipeline()
        let pages = Ring(behind: fourHours).live(from: evening, epochs: 30, asleep: true)
        for pg in pages.prefix(10) { try p.arrive(pg) }
        let stranded = p.archive.load()
        p.archive.markUnpersisted(stranded.map(\.counter))
        p.held.removeAll()   // a session swap: only the archive and its ledger survive
        for pg in pages.dropFirst(10) { try p.arrive(pg) }
        XCTAssertEqual(p.shifts, [Int(fourHours)])
        let drained = try p.drain()
        let rehydrated = drained.records.filter { r in stranded.contains { $0.counter + UInt32(fourHours) == r.counter } }
        XCTAssertEqual(rehydrated.map { $0.date() }, pages.prefix(10).map(\.epoch), "at the real times: corrected once")
    }

    // MARK: 109e — the line reaches the diagnostics export

    func testTheRingClockLineReachesTheDiagnosticsBundle() throws {
        var p = try pipeline()
        XCTAssertEqual(DiagnosticsReport.ringClockLine(p.archive, now: evening), "ring clock: not enough samples")
        let pages = Ring(behind: fourHours + 3 * 60).live(from: evening, epochs: 200, asleep: false)
        for page in pages { try p.arrive(page) }
        XCTAssertEqual(DiagnosticsReport.ringClockLine(p.archive, now: pages.last!.at),
                       "ring clock: behind 4h03m (samples 200 over 8 h) correction=4h03m")
        // …and `build` (which needs a live session) prints it right under the archive report.
        let build = try XCTUnwrap(Self.body("build", in: "Diagnostics/DiagnosticsReport.swift"))
        let report = try XCTUnwrap(build.range(of: "s.append(EpochArchiveDiagnostics.report(archive, timeZone: timeZone))"))
        let line = try XCTUnwrap(build.range(of: "s.append(ringClockLine(session.epochArchiveStore, now: now))"))
        XCTAssertLessThan(report.upperBound, line.lowerBound)
    }

    // MARK: 109c tripwire — every decode in RingSession reads the corrected frame

    private static func source(_ file: String) throws -> String {
        PointerWalkTripwire.stripComments(
            try String(contentsOf: PointerWalkTripwire.appRoot.appendingPathComponent(file), encoding: .utf8))
    }

    private static func body(_ function: String, in file: String) -> String? {
        (try? source(file)).flatMap { PointerWalkTripwire.body(of: function, in: $0) }
    }

    /// The notify handler (`peripheral(_:didUpdateValueFor:error:)`; there are several `peripheral`s)
    /// out of comment-stripped RingSession source.
    private static func notifyHandler(in source: String) -> String? {
        let lines = source.components(separatedBy: "\n")
        guard let anchor = lines.firstIndex(where: { $0.contains("didUpdateValueFor characteristic: CBCharacteristic") }),
              let start = lines[..<anchor].lastIndex(where: { $0.contains("func peripheral(") }) else { return nil }
        var depth = 0, opened = false, out: [String] = []
        for line in lines[start...] {
            out.append(line)
            for ch in line { if ch == "{" { depth += 1; opened = true }; if ch == "}" { depth -= 1 } }
            if opened && depth <= 0 { break }
        }
        return out.joined(separator: "\n")
    }

    private static func count(_ needle: String, in haystack: String) -> Int {
        haystack.components(separatedBy: needle).count - 1
    }

    /// 109c / 109i(b,c): every way a frame could be decoded without the correction, or a held record
    /// corrected twice. Empty for a sound `RingSession`. A pure function of the comment-stripped
    /// source, so the probes below can prove it catches the review's bypasses.
    static func clockTripwireViolations(_ source: String) -> [String] {
        var out: [String] = []
        func expect(_ what: String, _ actual: Int, _ wanted: Int) {
            if actual != wanted { out.append("\(what): \(actual), expected \(wanted)") }
        }
        guard let handler = notifyHandler(in: source) else { return ["no notify handler"] }
        let lines = handler.components(separatedBy: "\n")
        let arrival = "let bytes = self.arriveRingFrame(wire, receivedAt: receivedAt)"
        guard let arrivalLine = lines.firstIndex(where: { $0.contains(arrival) }) else { return ["no arrival"] }
        expect("arrivals", lines.filter { $0.contains(arrival) }.count, 1)
        if !lines[arrivalLine + 1].contains("let data = Data(bytes)") { out.append("data not bound from the arrival") }
        // The raw value is read once; `bytes`/`data` are bound once, from the arrival.
        expect("characteristic.value in the handler", count("characteristic.value", in: handler), 1)
        // 109j(c): the raw value is read only to make `wire`, `wire` never gets another name, and
        // nothing in the handler builds a record itself.
        let valueLines = lines.filter { $0.range(of: #"\bvalue\b(?!:)"#, options: .regularExpression) != nil }
            .map { $0.trimmingCharacters(in: .whitespaces) }
        if valueLines != ["guard let value = characteristic.value else { return }", "let wire = [UInt8](value)"] {
            out.append("value read beyond making wire: \(valueLines)")
        }
        let pairedArchive = "Self.handlePairedHistoryPage(wire, receivedAt: receivedAt, context: context,"
        let wireAllowed = ["let wire = [UInt8](value)", "if let mac = RingAuth.macFromSystemID(wire, advertisedName: peripheral.name) {",
                           "ringLog.notice(\"System ID unparsed (\\(wire.count", "if let s = String(bytes: wire, encoding: .utf8)",
                           arrival, "self.lastFrame = wire.map", "self.recordDiagnosticFrameIfEnabled(wire)", pairedArchive]
        let wireLines = lines.filter { $0.range(of: #"\bwire\b"#, options: .regularExpression) != nil }
            .map { $0.trimmingCharacters(in: .whitespaces) }
        for line in wireLines where !wireAllowed.contains(where: { line.hasPrefix($0) }) {
            out.append("wire used or renamed: \(line)")
        }
        expect("BulkRecord( in the handler", count("BulkRecord(", in: handler), 0)
        let bindings = lines.filter { $0.range(of: #"\b(let|var) (bytes|data)\b"#, options: .regularExpression) != nil }
            .filter { !$0.contains("= try? JSONEncoder().encode(") }   // battery-history locals, not frames
            .map { $0.trimmingCharacters(in: .whitespaces) }
        if bindings != [arrival, "let data = Data(bytes)"] { out.append("frame rebound: \(bindings)") }
        if lines[..<arrivalLine].contains(where: { $0.range(of: #"\b(bytes|data)\b(?!:)"#, options: .regularExpression) != nil }) {
            out.append("a frame read before the arrival")
        }
        let rawAfter = lines[(arrivalLine + 1)...].filter { $0.range(of: #"\bwire\b"#, options: .regularExpression) != nil }
            .map { $0.components(separatedBy: " //")[0].trimmingCharacters(in: .whitespaces) }
        if rawAfter != ["self.lastFrame = wire.map { String(format: \"%02x\", $0) }.joined(separator: \" \")",
                        "self.recordDiagnosticFrameIfEnabled(wire)", pairedArchive] {
            out.append("raw frame read after the arrival: \(rawAfter)")
        }

        // Every decoder NAME in the handler, whatever it is given, then the corrected form.
        let names: [(String, Int)] = [
            ("BulkSleep.records(", 1), ("HistoricalSportFrame.decode", 1), ("SportFrame.decode", 2),
            ("RingEventLog", 0), ("EpochRecord.", 0), ("OSAWaveform", 0), ("appendActivityPage", 0),
            ("appendPPGPage", 0), ("syncSession.complete", 0), ("LiveHR.decode", 3), ("Frame.parse(", 2),
            ("handleActivityPage(", 1), ("handlePPGPage(", 1), ("logPPGTrend(", 1), ("handleEndOfHistory(", 1),
            ("recordRingActivityEvents(", 1), ("handleCalibrationPPGFrame(", 1),
        ]
        for (name, n) in names { expect("handler: \(name)", count(name, in: handler), n) }
        let corrected: [String] = [
            "BulkSleep.records(fromPage: bytes)", "HistoricalSportFrame.decode(bytes)", "= SportFrame.decode(bytes)",
            "self.handleActivityPage(data)", "self.handlePPGPage(data)", "self.logPPGTrend(bytes)",
            "self.handleEndOfHistory(data)", "self.recordRingActivityEvents(bytes)",
        ]
        for c in corrected { expect("handler: \(c)", count(c, in: handler), 1) }

        // Outside the handler a decoder appears only in the helpers the handler calls with the
        // corrected frame (and their declarations).
        let rest = source.replacingOccurrences(of: handler, with: "")
        let outside: [String: Int] = ["RingEventLog.decode": 1, "EpochRecord.parse": 1, "appendActivityPage(": 1,
                                      "appendPPGPage(": 1, "syncSession.complete(": 1, "handleActivityPage(": 1,
                                      "handlePPGPage(": 1, "logPPGTrend(": 1, "handleEndOfHistory(": 1,
                                      "recordRingActivityEvents(": 1, "OSAWaveform.": 2]
        for d in ["BulkSleep.records(fromPage", "HistoricalSportFrame.decode", "SportFrame.decode(",
                  "RingEventLog.decode", "EpochRecord.parse", "appendActivityPage(", "appendPPGPage(",
                  "syncSession.complete(", "handleActivityPage(", "handlePPGPage(", "logPPGTrend(",
                  "handleEndOfHistory(", "recordRingActivityEvents(", "OSAWaveform.", "EpochSyncSession(syncOpenCursor"] {
            expect("outside the handler: \(d)", count(d, in: rest), outside[d] ?? 0)
        }
        if let b = PointerWalkTripwire.body(of: "recordRingActivityEvents", in: source) {
            expect("recordRingActivityEvents decodes its corrected bytes", count("RingEventLog.decodeFrame(bytes)", in: b), 1)
        } else { out.append("no recordRingActivityEvents") }
        if let b = PointerWalkTripwire.body(of: "logPPGTrend", in: source) {
            expect("logPPGTrend decodes its corrected bytes", count("EpochRecord.parsePPGPage(Data(bytes))", in: b), 1)
        } else { out.append("no logPPGTrend") }

        // The one correction is the store's arrival; a held record moves only in `shiftHeldEpochs`
        // (corrected once: re-hydration and adoption take archive records as they are), and neither
        // writes to the ring.
        expect("store arrivals", count("epochArchiveStore.arriveRingFrame(", in: source), 1)
        expect("direct frame corrections", count("RingClockOffset.correctedFrame", in: source), 0)
        let shift = PointerWalkTripwire.body(of: "shiftHeldEpochs", in: source) ?? ""
        expect("RingClockOffset. outside shiftHeldEpochs",
               count("RingClockOffset.", in: source) - count("RingClockOffset.", in: shift), 0)
        expect(".shift(by: outside shiftHeldEpochs", count(".shift(by:", in: source) - count(".shift(by:", in: shift), 0)
        if let drain = PointerWalkTripwire.body(of: "performHistoryDrain", in: source) {
            expect("adoption as banked", count("bulkRecords = pendingAdoption", in: drain), 1)
            expect("re-hydration as archived", count("bulkRecords += stranded", in: drain), 1)
        } else { out.append("no performHistoryDrain") }
        for name in ["arriveRingFrame", "shiftHeldEpochs"] {
            if (PointerWalkTripwire.body(of: name, in: source) ?? "write(").contains("write(") {
                out.append("\(name) writes to the ring")
            }
        }
        return out
    }

    private static func ringSession() throws -> String { try source("BLE/RingSession.swift") }

    func testEveryFrameDecodeInRingSessionReadsTheCorrectedFrame() throws {
        XCTAssertEqual(Self.clockTripwireViolations(try Self.ringSession()), [])
    }

    /// 109i(b): the review's added bypass, a second decode of the raw value in the `0x4D` case.
    func testTheTripwireCatchesAnAddedDecodeOfTheRawValue() throws {
        let source = try Self.ringSession()
        let anchor = "            case 0x4D:\n"
        XCTAssertEqual(Self.count(anchor, in: source), 1)
        let probed = source.replacingOccurrences(
            of: anchor, with: anchor + "                _ = HistoricalSportFrame.decode([UInt8](characteristic.value ?? Data()))\n")
        let violations = Self.clockTripwireViolations(probed)
        XCTAssertTrue(violations.contains { $0.hasPrefix("characteristic.value in the handler") }, "\(violations)")
        XCTAssertTrue(violations.contains { $0.hasPrefix("handler: HistoricalSportFrame.decode:") }, "\(violations)")
    }

    /// 109j(c): the round-2 review's two passing bypasses.
    func testTheTripwireCatchesARecordBuiltFromTheRawValueOrAnAliasOfWire() throws {
        let source = try Self.ringSession()
        let anchor = "let pageRecords = BulkSleep.records(fromPage: bytes)\n"
        XCTAssertEqual(Self.count(anchor, in: source), 1)
        let fromValue = source.replacingOccurrences(of: anchor, with: anchor
            + "                if let r = BulkRecord(Array(value.dropFirst(3).prefix(BulkRecord.length))) { self.pendingAdoption.append(r) }\n")
        let v1 = Self.clockTripwireViolations(fromValue)
        XCTAssertTrue(v1.contains { $0.hasPrefix("BulkRecord( in the handler") }, "\(v1)")
        XCTAssertTrue(v1.contains { $0.hasPrefix("value read beyond making wire") }, "\(v1)")
        let arrival = "            let bytes = self.arriveRingFrame(wire, receivedAt: receivedAt)\n"
        XCTAssertEqual(Self.count(arrival, in: source), 1)
        let aliased = source
            .replacingOccurrences(of: arrival, with: "            let rawAlias = wire\n" + arrival)
            .replacingOccurrences(of: anchor, with: anchor + "                _ = BulkRecord(Array(rawAlias[3..<26]))\n")
        let v2 = Self.clockTripwireViolations(aliased)
        XCTAssertTrue(v2.contains { $0.hasPrefix("wire used or renamed: let rawAlias = wire") }, "\(v2)")
        XCTAssertTrue(v2.contains { $0.hasPrefix("BulkRecord( in the handler") }, "\(v2)")
    }

    /// 109i(c): the review's re-hydration mutant, stranded archive records shifted a second time.
    func testTheTripwireCatchesARehydrationCorrectedTwice() throws {
        let source = try Self.ringSession()
        let line = "bulkRecords += stranded"
        XCTAssertEqual(Self.count(line, in: source), 1)
        let probed = source.replacingOccurrences(
            of: line, with: "bulkRecords += RingClockOffset.shifted(stranded, by: ringClock.correction ?? 0)")
        let violations = Self.clockTripwireViolations(probed)
        XCTAssertTrue(violations.contains { $0.hasPrefix("RingClockOffset. outside shiftHeldEpochs") }, "\(violations)")
        XCTAssertTrue(violations.contains { $0.hasPrefix("re-hydration as archived") }, "\(violations)")
    }

    /// 109d in the session: when the correction moves, every record it holds moves with the archive.
    func testTheSessionShiftsEveryHeldRecordWithTheArchive() throws {
        let shift = try XCTUnwrap(Self.body("shiftHeldEpochs", in: "BLE/RingSession.swift"))
        for held in ["bulkRecords = RingClockOffset.shifted(bulkRecords, by: delta)",
                     "pendingAdoption = RingClockOffset.shifted(pendingAdoption, by: delta)",
                     "unattributedBuffer.shift(by: delta)",
                     "rehydratedCounters = RingClockOffset.shifted(rehydratedCounters, by: delta)",
                     "ledger.shift(ring: peripheral.identifier.uuidString, by: delta)"] {
            XCTAssertTrue(shift.contains(held), held)
        }
        // 109h: what was already persisted is marked BEFORE it moves, and the commit skips it.
        let mark = try XCTUnwrap(shift.range(of: "persistedBeforeShift.shift(by: delta, persisted: persisted)"))
        let move = try XCTUnwrap(shift.range(of: "pendingAdoption = RingClockOffset.shifted(pendingAdoption, by: delta)"))
        XCTAssertLessThan(mark.lowerBound, move.lowerBound)
        XCTAssertTrue(shift.contains("let persisted = PersistedBeforeShift.alreadyPersisted(pendingAdoption: pendingAdoption, bulkRecords: bulkRecords,"))
        XCTAssertTrue(shift.contains("bulkFinalized: bulkFinalized, adoptedRecordCount: adoptedRecordCount)"))
        let commit = try XCTUnwrap(Self.body("commitDrainedRecords", in: "BLE/RingSession.swift"))
        XCTAssertTrue(commit.contains("historySamples = BulkSleep.samples(from: persistedBeforeShift.unpersisted(bulkRecords), verdict: hrvVerdict)"))
        let arrive = try XCTUnwrap(Self.body("arriveRingFrame", in: "BLE/RingSession.swift"))
        XCTAssertTrue(arrive.contains("if let delta = arrival.shift { shiftHeldEpochs(by: delta) }"))
        XCTAssertTrue(arrive.contains("backlogPulling: backlogPulling, clock: &ringClock)"), "109g(1): no sample while a pull runs")
    }
}
