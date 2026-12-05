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

    /// The orphan path after arrival: decode the page, bank it, persist its samples. `corrected`
    /// false is master (raw frames, no estimator) for the byte-identical comparisons.
    @MainActor private struct Pipeline {
        let archive: EpochArchiveStore
        let defaults: UserDefaults
        let store: LocalStore
        var clock = RingClockOffset()
        var held: [BulkRecord] = []          // stands in for the session's held records
        var shifts: [Int] = []

        mutating func arrive(_ page: (frame: [UInt8], at: Date, epoch: Date), corrected: Bool = true) throws {
            var frame = page.frame
            if corrected {
                let arrival = archive.arriveRingFrame(page.frame, receivedAt: page.at, clock: &clock)
                if let d = arrival.shift { held = RingClockOffset.shifted(held, by: d); shifts.append(d) }
                frame = arrival.frame
            }
            let records = BulkSleep.records(fromPage: frame)
            held += records
            archive.merge(records)
            _ = try store.ingest(BulkSleep.samples(from: records, verdict: .noEvidence))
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

    /// The clock is fixed mid-way: the correction is removed at the first valid estimate under
    /// 15 min, the archive and its ledger shift back by the same delta, and no epoch is stored twice.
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
        XCTAssertEqual(p.shifts, [Int(fourHours), -Int(fourHours)], "removed by the same delta")
        XCTAssertNil(p.archive.loadRingClock().correction)
        let shiftedBack = p.archive.load().filter { $0.counter != BulkSleep.records(fromPage: onTime[0].frame)[0].counter }
        XCTAssertEqual(shiftedBack, RingClockOffset.shifted(corrected, by: -Int(fourHours)))
        XCTAssertEqual(p.archive.loadUnpersistedCounters(),
                       Set(corrected.suffix(3).map { $0.counter - UInt32(fourHours) }), "the ledger moved with the archive")
        for page in onTime.dropFirst() { try p.arrive(page) }

        let archived = p.archive.load()
        XCTAssertEqual(archived.count, behind.count + onTime.count, "no epoch held twice")
        XCTAssertEqual(Set(archived.map(\.counter)).count, archived.count)
        XCTAssertEqual(Set(p.held.map(\.counter)).count, p.held.count, "held records in one base, none twice")
        let all = try p.store.samples(kind: .heartRate, from: evening.addingTimeInterval(-fourHours - 3600),
                                      to: fixedStart.addingTimeInterval(10 * 3600))
        XCTAssertEqual(all.count, behind.count + onTime.count, "every epoch's heart rate stored once")
        XCTAssertEqual(Set(all.map(\.start)).count, all.count)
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
        XCTAssertEqual(engagedAt, 12, "engaged with twelve uncorrected night epochs already archived")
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

    /// The notify handler (`peripheral(_:didUpdateValueFor:error:)`; there are several `peripheral`s).
    private static func notifyHandler() throws -> String {
        let lines = try source("BLE/RingSession.swift").components(separatedBy: "\n")
        let anchor = try XCTUnwrap(lines.firstIndex { $0.contains("didUpdateValueFor characteristic: CBCharacteristic") })
        let start = try XCTUnwrap(lines[..<anchor].lastIndex { $0.contains("func peripheral(") })
        var depth = 0, opened = false, out: [String] = []
        for line in lines[start...] {
            out.append(line)
            for ch in line { if ch == "{" { depth += 1; opened = true }; if ch == "}" { depth -= 1 } }
            if opened && depth <= 0 { break }
        }
        return out.joined(separator: "\n")
    }

    func testEveryFrameDecodeInRingSessionReadsTheCorrectedFrame() throws {
        let handler = try Self.notifyHandler()
        let lines = handler.components(separatedBy: "\n")
        let arrival = "let bytes = self.arriveRingFrame(wire, receivedAt: receivedAt)"
        let arrivalLine = try XCTUnwrap(lines.firstIndex { $0.contains(arrival) })
        XCTAssertEqual(lines.filter { $0.contains(arrival) }.count, 1, "one arrival per frame")
        XCTAssertTrue(lines[arrivalLine + 1].contains("let data = Data(bytes)"))
        // `bytes`/`data` are bound once, from the arrival; nothing rebinds them.
        let bindings = lines.filter { $0.range(of: #"\b(let|var) (bytes|data)\b"#, options: .regularExpression) != nil }
            .filter { !$0.contains("= try? JSONEncoder().encode(") }   // battery-history locals, not frames
        XCTAssertEqual(bindings.map { $0.trimmingCharacters(in: .whitespaces) },
                       [arrival, "let data = Data(bytes)"])
        XCTAssertFalse(lines[..<arrivalLine].contains { $0.range(of: #"\b(bytes|data)\b(?!:)"#, options: .regularExpression) != nil },
                       "nothing reads a frame before the arrival")
        // After the arrival the raw frame only feeds the raw captures.
        let rawAfter = lines[(arrivalLine + 1)...].filter { $0.range(of: #"\bwire\b"#, options: .regularExpression) != nil }
            .map { $0.components(separatedBy: " //")[0].trimmingCharacters(in: .whitespaces) }
        XCTAssertEqual(rawAfter, ["self.lastFrame = wire.map { String(format: \"%02x\", $0) }.joined(separator: \" \")",
                                  "self.recordDiagnosticFrameIfEnabled(wire)"])

        // Every counter decoder in the file, where it sits, and what it reads.
        let source = try Self.source("BLE/RingSession.swift")
        let expected: [(call: String, count: Int)] = [
            ("BulkSleep.records(fromPage: bytes)", 1),            // 0x4c
            ("HistoricalSportFrame.decode(bytes)", 1),            // 0x4d
            ("= SportFrame.decode(bytes)", 1),                    // 0x4e
            ("self.handleActivityPage(data)", 1),                 // 0x4c Layer A
            ("self.handlePPGPage(data)", 1),                      // 0x47 Layer A
            ("self.logPPGTrend(bytes)", 1),                       // 0x47 trend
            ("self.handleEndOfHistory(data)", 1),                 // 0x50
            ("self.recordRingActivityEvents(bytes)", 1),          // 0x50 event log
        ]
        for e in expected {
            XCTAssertEqual(handler.components(separatedBy: e.call).count - 1, e.count, "handler: \(e.call)")
        }
        let decoders = ["BulkSleep.records(fromPage", "HistoricalSportFrame.decode", "SportFrame.decode(",
                        "RingEventLog.decode", "EpochRecord.parse", "appendActivityPage(", "appendPPGPage(",
                        "syncSession.complete(", "handleActivityPage(", "handlePPGPage(", "logPPGTrend(",
                        "handleEndOfHistory(", "recordRingActivityEvents(", "OSAWaveform.", "EpochSyncSession(syncOpenCursor"]
        // Outside the handler a decoder may appear only in the one-line helpers the handler calls
        // with the corrected frame (and their declarations).
        let outside: [String: Int] = ["RingEventLog.decode": 1, "EpochRecord.parse": 1, "appendActivityPage(": 1,
                                      "appendPPGPage(": 1, "syncSession.complete(": 1, "handleActivityPage(": 1,
                                      "handlePPGPage(": 1, "logPPGTrend(": 1, "handleEndOfHistory(": 1,
                                      "recordRingActivityEvents(": 1, "OSAWaveform.": 2]
        let rest = source.replacingOccurrences(of: handler, with: "")
        for d in decoders {
            XCTAssertEqual(rest.components(separatedBy: d).count - 1, outside[d] ?? 0, "outside the handler: \(d)")
        }
        XCTAssertEqual(try XCTUnwrap(PointerWalkTripwire.body(of: "recordRingActivityEvents", in: source))
            .components(separatedBy: "RingEventLog.decodeFrame(bytes)").count - 1, 1)
        XCTAssertEqual(try XCTUnwrap(PointerWalkTripwire.body(of: "logPPGTrend", in: source))
            .components(separatedBy: "EpochRecord.parsePPGPage(Data(bytes))").count - 1, 1)

        // The arrival is the one correction, and it never writes to the ring.
        for name in ["arriveRingFrame", "shiftHeldEpochs"] {
            let body = try XCTUnwrap(PointerWalkTripwire.body(of: name, in: source))
            XCTAssertFalse(body.contains("write("), "\(name) writes nothing to the ring")
        }
        XCTAssertEqual(source.components(separatedBy: "epochArchiveStore.arriveRingFrame(").count - 1, 1)
        XCTAssertEqual(source.components(separatedBy: "RingClockOffset.correctedFrame").count - 1, 0,
                       "the session corrects only through the store's arrival")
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
        let arrive = try XCTUnwrap(Self.body("arriveRingFrame", in: "BLE/RingSession.swift"))
        XCTAssertTrue(arrive.contains("if let delta = arrival.shift { shiftHeldEpochs(by: delta) }"))
    }
}
