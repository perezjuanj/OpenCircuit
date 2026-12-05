import XCTest
@testable import OpenCircuitKit

/// A synthetic ring whose own clock runs `behind` seconds behind the phone (negative = ahead). It
/// records one epoch every 150 s and pushes each finished epoch as a live `0x4c` page a little after
/// the epoch ends, the way the orphan pages in a tester's export arrived all night. Times are
/// rounded and wholly in the past.
struct FakeClockRing {
    var behind: TimeInterval
    /// Seconds between an epoch's end and the phone receiving its page.
    var pushLag: TimeInterval = 20

    /// The raw counter this ring writes for an epoch that truly starts at `t`.
    func counter(at t: Date) -> UInt32 {
        UInt32(Int(t.timeIntervalSince1970 - behind) - Command.syncEpoch)
    }

    func record(at t: Date, asleep: Bool, hr: UInt8 = 58) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: BulkRecord.length)
        let c = counter(at: t)
        b[0] = UInt8(c >> 24); b[1] = UInt8((c >> 16) & 0xFF); b[2] = UInt8((c >> 8) & 0xFF); b[3] = UInt8(c & 0xFF)
        b[4] = asleep ? hr : hr &+ 20
        b[5] = 45
        b[6] = 0x0a
        b[7] = 0x70
        b[8] = asleep ? 0x60 : 0x12
        b[9] = 0x0a
        let awake: [UInt8] = [0, 25, 30, 20, 25]
        for k in 0..<5 { b[10 + k] = asleep ? 1 : awake[k] }
        return b
    }

    static func page(_ records: [[UInt8]], countdown: UInt8 = 0) -> [UInt8] {
        var f: [UInt8] = [0x4c, 0x00, countdown] + records.flatMap { $0 }
        f.append(Frame.xorTrailer(f))
        return f
    }

    /// One live page per epoch from `start` for `epochs` epochs: (frame, phone receipt time, true start).
    func livePages(from start: Date, epochs: Int, asleep: Bool) -> [(frame: [UInt8], at: Date, epoch: Date)] {
        (0..<epochs).map { k in
            let t = start.addingTimeInterval(TimeInterval(k * BulkRecord.epochSeconds))
            let at = t.addingTimeInterval(TimeInterval(BulkRecord.epochSeconds) + pushLag)
            return (Self.page([record(at: t, asleep: asleep)]), at, t)
        }
    }
}

final class RingClockOffsetTests: XCTestCase {

    /// 18:00 UTC on a fixed past day: a rounded, past anchor.
    let evening = Date(timeIntervalSince1970: 1_772_301_600)
    let fourHours: TimeInterval = 4 * 3600

    private func feed(_ clock: inout RingClockOffset, _ pages: [(frame: [UInt8], at: Date, epoch: Date)]) -> [Int] {
        pages.compactMap { clock.observe(rawFrame: $0.frame, receivedAt: $0.at) }
    }

    // MARK: 109a — the estimator

    func testOneSampleIsReceiptMinusTheNewestRawRecordEnd() {
        let ring = FakeClockRing(behind: fourHours)
        let t = evening
        let page = FakeClockRing.page([ring.record(at: t, asleep: false),
                                       ring.record(at: t.addingTimeInterval(150), asleep: false)])
        let at = t.addingTimeInterval(300 + 20)
        XCTAssertEqual(RingClockOffset.sample(rawPage: page, receivedAt: at), Int(fourHours) + 20)
    }

    func testOnlyAPageWithRecordsIsASample() {
        let at = evening
        XCTAssertNil(RingClockOffset.sample(rawPage: FakeClockRing.page([]), receivedAt: at))
        XCTAssertNil(RingClockOffset.sample(rawPage: [0x50, 0x00, 0x00], receivedAt: at))
        var corrupt = FakeClockRing.page([FakeClockRing(behind: 0).record(at: at, asleep: true)])
        corrupt[corrupt.count - 1] ^= 0xFF
        XCTAssertNil(RingClockOffset.sample(rawPage: corrupt, receivedAt: at))
    }

    func testTheEstimateIsTheMinimumNotTheNewestSample() {
        var clock = RingClockOffset()
        let ring = FakeClockRing(behind: fourHours)
        // An hour of live pages (lag 4 h 00 m 20 s), then a late page whose newest record is an hour
        // older: the newest sample is the LARGEST, and must not become the estimate.
        _ = feed(&clock, ring.livePages(from: evening, epochs: 24, asleep: false))
        let lateAt = evening.addingTimeInterval(2 * 3600)
        let old = FakeClockRing.page([ring.record(at: evening.addingTimeInterval(1800), asleep: false)])
        clock.observe(rawFrame: old, receivedAt: lateAt)
        XCTAssertEqual(clock.estimate(now: lateAt)?.seconds, Int(fourHours) + 20)
        XCTAssertEqual(clock.correction, Int(fourHours))
    }

    func testFewerThanSixSamplesNeverCorrect() {
        var clock = RingClockOffset()
        let ring = FakeClockRing(behind: fourHours)
        // Five pages, an hour apart: plenty of span, too few samples.
        for k in 0..<5 {
            let t = evening.addingTimeInterval(TimeInterval(k * 3600))
            XCTAssertNil(clock.observe(rawFrame: FakeClockRing.page([ring.record(at: t, asleep: false)]),
                                       receivedAt: t.addingTimeInterval(170)))
        }
        XCTAssertNil(clock.correction)
        XCTAssertNil(clock.estimate(now: evening.addingTimeInterval(5 * 3600)))
    }

    func testSamplesSpanningUnderThirtyMinutesNeverCorrect() {
        var clock = RingClockOffset()
        let ring = FakeClockRing(behind: fourHours)
        // Eleven live pages = 25 min of receipts.
        XCTAssertEqual(feed(&clock, ring.livePages(from: evening, epochs: 11, asleep: false)), [])
        XCTAssertNil(clock.correction)
        // A drain burst of many pages in seconds adds samples but no span.
        let burst = (0..<40).map { k in
            (FakeClockRing.page([ring.record(at: evening.addingTimeInterval(TimeInterval(k * 150)), asleep: false)]),
             evening.addingTimeInterval(1700 + Double(k) * 0.05), evening)
        }
        _ = feed(&clock, burst)
        XCTAssertNil(clock.correction, "samples spanning under 30 min never engage")
        XCTAssertEqual(clock.diagnosticsLine(now: evening.addingTimeInterval(1800)), "ring clock: not enough samples")
    }

    func testSamplesOlderThanADayLeaveTheEstimate() {
        var clock = RingClockOffset()
        _ = feed(&clock, FakeClockRing(behind: fourHours).livePages(from: evening, epochs: 24, asleep: false))
        XCTAssertNotNil(clock.estimate(now: evening.addingTimeInterval(4 * 3600)))
        XCTAssertNil(clock.estimate(now: evening.addingTimeInterval(26 * 3600)), "a day later the samples are gone")
    }

    // MARK: 109b — behind only, with hysteresis

    func testAFourHourBehindRingEngagesTheEstimateRoundedToTheMinute() {
        var clock = RingClockOffset()
        let pages = FakeClockRing(behind: fourHours).livePages(from: evening, epochs: 24, asleep: false)
        let deltas = feed(&clock, pages)
        XCTAssertEqual(deltas, [Int(fourHours)], "engages once")
        XCTAssertEqual(clock.correction, Int(fourHours), "4 h 00 m 20 s rounds to 4 h 00 m")
        // It engaged at the first VALID estimate: the 6th sample was 12.5 min in, the span reached
        // 30 min at the 13th.
        var probe = RingClockOffset()
        for (k, p) in pages.enumerated() {
            probe.observe(rawFrame: p.frame, receivedAt: p.at)
            XCTAssertEqual(probe.correction != nil, k >= 12, "page \(k)")
        }
    }

    func testRingsOnTimeOrUnderFifteenMinutesBehindAreNeverCorrectedAndFramesAreUntouched() {
        for behind: TimeInterval in [0, 5 * 60, 14 * 60] {
            var clock = RingClockOffset()
            let ring = FakeClockRing(behind: behind)
            for p in ring.livePages(from: evening, epochs: 200, asleep: false) {
                XCTAssertNil(clock.observe(rawFrame: p.frame, receivedAt: p.at))
                XCTAssertEqual(clock.corrected(frame: p.frame), p.frame, "byte-identical, \(behind) s behind")
            }
            XCTAssertNil(clock.correction, "\(behind) s behind")
        }
    }

    func testARingOnTimeOffFingerForFiveHoursNeverEngages() {
        var clock = RingClockOffset()
        let ring = FakeClockRing(behind: 0)
        _ = feed(&clock, ring.livePages(from: evening, epochs: 48, asleep: false))   // 2 h live
        // Off finger / charging for 5 h: no pages. Then the drain at reconnect hands over the gap in
        // pages whose newest records lag receipt by hours, then live pages again.
        let back = evening.addingTimeInterval(7 * 3600)
        let gapStart = evening.addingTimeInterval(2 * 3600)
        for k in 0..<10 {
            let recs = (0..<12).map { ring.record(at: gapStart.addingTimeInterval(TimeInterval((k * 12 + $0) * 150)), asleep: false) }
            XCTAssertNil(clock.observe(rawFrame: FakeClockRing.page(recs), receivedAt: back.addingTimeInterval(Double(k))))
        }
        XCTAssertEqual(feed(&clock, ring.livePages(from: back, epochs: 48, asleep: false)), [])
        XCTAssertNil(clock.correction)
        XCTAssertLessThan(clock.estimate(now: back.addingTimeInterval(3 * 3600))?.seconds ?? .max, 60,
                          "the minimum over 24 h stays small")
    }

    func testAnEstimateWobblingUnderTenMinutesNeverMovesTheCorrection() {
        var clock = RingClockOffset()
        // Engages at 4 h 08 m…
        _ = feed(&clock, FakeClockRing(behind: fourHours + 8 * 60 - 20).livePages(from: evening, epochs: 24, asleep: false))
        XCTAssertEqual(clock.correction, Int(fourHours) + 8 * 60)
        // …then the ring's samples wobble between 4 h 00 m and 4 h 08 m for a whole day and more.
        var t = evening.addingTimeInterval(3600)
        for k in 0..<400 {
            let behind = k % 2 == 0 ? fourHours - 20 : fourHours + 8 * 60 - 20
            let p = FakeClockRing(behind: behind).livePages(from: t, epochs: 1, asleep: false)[0]
            XCTAssertNil(clock.observe(rawFrame: p.frame, receivedAt: p.at), "wobble \(k)")
            t = t.addingTimeInterval(300)
        }
        XCTAssertEqual(clock.correction, Int(fourHours) + 8 * 60)
    }

    func testATwelveMinuteMoveChangesTheCorrection() {
        var clock = RingClockOffset()
        _ = feed(&clock, FakeClockRing(behind: fourHours - 20).livePages(from: evening, epochs: 24, asleep: false))
        XCTAssertEqual(clock.correction, Int(fourHours))
        let p = FakeClockRing(behind: fourHours - 12 * 60 - 20).livePages(from: evening.addingTimeInterval(3600), epochs: 1, asleep: false)[0]
        XCTAssertEqual(clock.observe(rawFrame: p.frame, receivedAt: p.at), -12 * 60)
        XCTAssertEqual(clock.correction, Int(fourHours) - 12 * 60)
    }

    func testTheRuleTable() {
        XCTAssertNil(RingClockOffset.nextCorrection(current: nil, estimate: nil))
        XCTAssertEqual(RingClockOffset.nextCorrection(current: 14_400, estimate: nil), 14_400, "no valid estimate changes nothing")
        XCTAssertNil(RingClockOffset.nextCorrection(current: nil, estimate: 899))
        XCTAssertEqual(RingClockOffset.nextCorrection(current: nil, estimate: 900), 900)
        XCTAssertEqual(RingClockOffset.nextCorrection(current: nil, estimate: 14_431), 14_460)
        XCTAssertNil(RingClockOffset.nextCorrection(current: nil, estimate: -1800), "ahead: never")
        XCTAssertNil(RingClockOffset.nextCorrection(current: 14_400, estimate: -1800), "ahead removes")
        XCTAssertNil(RingClockOffset.nextCorrection(current: 14_400, estimate: 899), "under 15 min removes")
        XCTAssertEqual(RingClockOffset.nextCorrection(current: 14_400, estimate: 14_400 + 599), 14_400)
        XCTAssertEqual(RingClockOffset.nextCorrection(current: 14_400, estimate: 14_400 - 599), 14_400)
        XCTAssertEqual(RingClockOffset.nextCorrection(current: 14_400, estimate: 14_400 + 600), 15_000)
    }

    func testARingThirtyMinutesAheadIsNotCorrectedAndSaysAhead() {
        var clock = RingClockOffset()
        let pages = FakeClockRing(behind: -1800 - 20).livePages(from: evening, epochs: 48, asleep: false)
        XCTAssertEqual(feed(&clock, pages), [])
        XCTAssertNil(clock.correction)
        for p in pages { XCTAssertEqual(clock.corrected(frame: p.frame), p.frame) }
        XCTAssertEqual(clock.diagnosticsLine(now: pages.last!.at), "ring clock: ahead 0h30m, not corrected")
    }

    func testAClockFixedMidwayRemovesTheCorrectionAtTheFirstValidEstimateUnderFifteenMinutes() {
        var clock = RingClockOffset()
        _ = feed(&clock, FakeClockRing(behind: fourHours - 20).livePages(from: evening, epochs: 24, asleep: false))
        XCTAssertEqual(clock.correction, Int(fourHours))
        let fixed = FakeClockRing(behind: 0).livePages(from: evening.addingTimeInterval(3600), epochs: 4, asleep: false)
        XCTAssertEqual(clock.observe(rawFrame: fixed[0].frame, receivedAt: fixed[0].at), -Int(fourHours),
                       "removed at the first valid estimate under 15 min, by the same delta")
        XCTAssertNil(clock.correction)
        XCTAssertEqual(clock.corrected(frame: fixed[1].frame), fixed[1].frame)
    }

    // MARK: 109c — every counter-bearing frame, by the same amount

    private let d = 4 * 3600 + 3 * 60

    private func be32(_ f: [UInt8], _ i: Int) -> UInt32 {
        UInt32(f[i]) << 24 | UInt32(f[i + 1]) << 16 | UInt32(f[i + 2]) << 8 | UInt32(f[i + 3])
    }

    func testA0x4cPageIsCorrectedRecordByRecordAndStaysValid() {
        let ring = FakeClockRing(behind: 0)
        let page = FakeClockRing.page([ring.record(at: evening, asleep: true),
                                       ring.record(at: evening.addingTimeInterval(150), asleep: true)], countdown: 5)
        let fixed = RingClockOffset.correctedFrame(page, by: d)
        XCTAssertTrue(Frame.isValid(fixed))
        XCTAssertEqual(BulkSleep.records(fromPage: fixed).map(\.counter),
                       BulkSleep.records(fromPage: page).map { $0.counter + UInt32(d) })
        XCTAssertEqual(BulkSleep.records(fromPage: fixed).map { Array($0.raw[4...]) },
                       BulkSleep.records(fromPage: page).map { Array($0.raw[4...]) }, "only the counter moves")
        XCTAssertEqual(Array(fixed[0..<3]), Array(page[0..<3]))
    }

    func testA0x47PageIsCorrectedByTheSameAmount() {
        var rec = [UInt8](repeating: 0x21, count: EpochRecord.ppgRecordSize)
        let c: UInt32 = 0x0c22_0000
        rec[0] = 0x0c; rec[1] = 0x22; rec[2] = 0x00; rec[3] = 0x00
        var rec2 = rec; rec2[3] = 0x84; rec2[2] = 0x03
        var page: [UInt8] = [0x47, 0x00, 0x00] + rec + rec2
        page.append(Frame.xorTrailer(page))
        let fixed = RingClockOffset.correctedFrame(page, by: d)
        XCTAssertTrue(Frame.isValid(fixed))
        XCTAssertEqual(be32(fixed, 3), c + UInt32(d))
        XCTAssertEqual(be32(fixed, 3 + EpochRecord.ppgRecordSize), c + 0x384 + UInt32(d))
        let before = EpochRecord.parsePPGPage(Data(page), streamHighByte: 0x0c).map(\.timestamp)
        let after = EpochRecord.parsePPGPage(Data(fixed), streamHighByte: 0x0c).map(\.timestamp)
        XCTAssertEqual(after, before.map { $0.addingTimeInterval(TimeInterval(d)) })
    }

    func testA0x4dSportHistoryPageIsCorrectedByTheSameAmount() {
        var page: [UInt8] = [0x4d, 0x00, 0x00]
        for k in 0..<3 {
            let c = UInt32(0x0c22_0000 + 10 * k)
            page += [UInt8(c >> 24), UInt8((c >> 16) & 0xFF), UInt8((c >> 8) & 0xFF), UInt8(c & 0xFF), 110, 12,
                     1, 2, 3, 4, 5]
        }
        page.append(Frame.xorTrailer(page))
        let fixed = RingClockOffset.correctedFrame(page, by: d)
        let before = HistoricalSportFrame.decode(page)!
        let after = HistoricalSportFrame.decode(fixed)!
        XCTAssertEqual(after.map(\.cursor), before.map { $0.cursor + UInt32(d) })
        XCTAssertEqual(after.map(\.heartRate), before.map(\.heartRate))
        XCTAssertEqual(after.map(\.steps), before.map(\.steps))
    }

    func testA0x4eLiveSportFrameIsCorrectedByTheSameAmount() {
        var frame: [UInt8] = [0x4e, 0x0c, 0x22, 0x00, 0x10, 120, 14, 0, 0, 0, 0, 0]
        frame.append(Frame.xorTrailer(frame))
        let fixed = RingClockOffset.correctedFrame(frame, by: d)
        let before = SportFrame.decode(frame)!
        let after = SportFrame.decode(fixed)!
        XCTAssertEqual(after.cursor, before.cursor + UInt32(d))
        XCTAssertEqual(after.hr, before.hr)
        XCTAssertEqual(after.steps, before.steps)
    }

    func testA0x50EventLogIsCorrectedEntryByEntry() {
        let a: UInt32 = 0x0c22_0000, b: UInt32 = 0x0c22_0700
        let frame: [UInt8] = [0x50, 0x00, 0x00,
                              0x10, 0x0f, UInt8(a >> 24), UInt8((a >> 16) & 0xFF), UInt8((a >> 8) & 0xFF), UInt8(a & 0xFF),
                              0x10, 0x0a, UInt8(b >> 24), UInt8((b >> 16) & 0xFF), UInt8((b >> 8) & 0xFF), UInt8(b & 0xFF)]
        let fixed = RingClockOffset.correctedFrame(frame, by: d)
        XCTAssertEqual(RingEventLog.decode(fixed)?.map(\.cursor), [a + UInt32(d), b + UInt32(d)])
        XCTAssertEqual(RingEventLog.decode(fixed)?.map(\.type), RingEventLog.decode(frame)?.map(\.type))
        // The single-entry end-of-history shape reads the same cursor both ways.
        let eoh: [UInt8] = [0x50, 0x00, 0x00, 0x15, 0x12] + Array(frame[5..<9])
        XCTAssertEqual(EpochRecord.parseEndOfHistory(Data(RingClockOffset.correctedFrame(eoh, by: d)))?.cursorTo,
                       a + UInt32(d))
    }

    func testThe0x50EndOfHistoryShapesAreCorrected() {
        let from: UInt32 = 0x0c22_0000, to: UInt32 = 0x0c22_0096
        func be(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
        let twelve: [UInt8] = [0x50, 0x00, 0x00, 0x12] + be(from) + be(to)
        let eight: [UInt8] = [0x50, 0x00, 0x00, 0x12] + be(to)
        let p12 = EpochRecord.parseEndOfHistory(Data(RingClockOffset.correctedFrame(twelve, by: d)))
        XCTAssertEqual(p12?.cursorFrom, from + UInt32(d))
        XCTAssertEqual(p12?.cursorTo, to + UInt32(d))
        XCTAssertEqual(EpochRecord.parseEndOfHistory(Data(RingClockOffset.correctedFrame(eight, by: d)))?.cursorTo,
                       to + UInt32(d))
    }

    func testFramesWithoutRingTimeAreNeverTouched() {
        let frames: [[UInt8]] = [[0x10, 0x00, 0x02, 0x00, 0x10, 0x20, 0x30], [0x11, 0x00, 0x03, 0x55],
                                 [0x15, 0x00, 0x48, 0x0a, 0xb0], [0x48] + [UInt8](repeating: 7, count: 196),
                                 [0x12] + [UInt8](repeating: 9, count: 134), [0x82, 0x00, 0x00, 0x82]]
        for f in frames { XCTAssertEqual(RingClockOffset.correctedFrame(f, by: d), f) }
    }

    func testNoCorrectionReturnsTheFrameUnchanged() {
        let page = FakeClockRing.page([FakeClockRing(behind: 0).record(at: evening, asleep: true)])
        XCTAssertEqual(RingClockOffset.correctedFrame(page, by: nil), page)
        XCTAssertEqual(RingClockOffset.correctedFrame(page, by: 0), page)
    }

    func testACorruptPageStaysCorrupt() {
        var page = FakeClockRing.page([FakeClockRing(behind: 0).record(at: evening, asleep: true)])
        page[page.count - 1] ^= 0x5a
        XCTAssertFalse(Frame.isValid(RingClockOffset.correctedFrame(page, by: d)))
    }

    func testSentinelCountersAreLeftAlone() {
        XCTAssertEqual(RingClockOffset.corrected(0, by: d), 0)
        XCTAssertEqual(RingClockOffset.corrected(.max, by: d), .max)
        XCTAssertEqual(RingClockOffset.corrected(10, by: -d), 10, "never below zero")
        XCTAssertEqual(RingClockOffset.corrected(0x0c22_0000, by: d), 0x0c22_0000 + UInt32(d))
    }

    // MARK: 109d — one time base

    func testAShiftAndItsUndoAreExact() {
        let ring = FakeClockRing(behind: 0)
        let recs = (0..<10).map { BulkRecord(ring.record(at: evening.addingTimeInterval(Double($0 * 150)), asleep: true))! }
        XCTAssertEqual(RingClockOffset.shifted(RingClockOffset.shifted(recs, by: d), by: -d), recs)
        let counters = Set(recs.map(\.counter))
        XCTAssertEqual(RingClockOffset.shifted(RingClockOffset.shifted(counters, by: d), by: -d), counters)
    }

    /// The correction first engages mid-night with uncorrected epochs already archived: after the
    /// shift, a re-stage from the archive is one continuous night with no duplicated span.
    func testAMidNightEngageGivesOneContinuousNightAfterTheShift() {
        var clock = RingClockOffset()
        var archive: [BulkRecord] = []
        let ring = FakeClockRing(behind: fourHours)   // samples 4 h 00 m 20 s → correction 4 h 00 m
        let bedtime = evening.addingTimeInterval(5 * 3600)   // 23:00
        // Before the night: 30 min awake (not yet valid), then an 8 h night pushed live.
        let awake = ring.livePages(from: bedtime.addingTimeInterval(-1800), epochs: 12, asleep: false)
        let night = ring.livePages(from: bedtime, epochs: 192, asleep: true)
        var engagedAt: Int?
        for (k, p) in (awake + night).enumerated() {
            if let delta = clock.observe(rawFrame: p.frame, receivedAt: p.at) {
                archive = EpochArchive.merge(existing: [], incoming: RingClockOffset.shifted(archive, by: delta))
                engagedAt = k
            }
            archive = EpochArchive.merge(existing: archive,
                                         incoming: BulkSleep.records(fromPage: clock.corrected(frame: p.frame)))
        }
        XCTAssertEqual(engagedAt, 12, "engaged mid-stream, with uncorrected epochs already archived")
        XCTAssertEqual(archive.count, 12 + 192, "no epoch held twice")
        let dates = archive.map { $0.date() }
        XCTAssertEqual(dates.first, bedtime.addingTimeInterval(-1800))
        XCTAssertEqual(dates.last, bedtime.addingTimeInterval(191 * 150))
        XCTAssertTrue(zip(dates, dates.dropFirst()).allSatisfy { $1.timeIntervalSince($0) == 150 }, "continuous")
        let segments = BulkSleep.sleepSegments(from: BulkSleep.latestNightRecords(from: archive))
        XCTAssertFalse(segments.isEmpty)
        let asleep = segments.filter { $0.stage != .awake && $0.stage != .inBed }
        XCTAssertEqual(asleep.first!.start.timeIntervalSince(bedtime), 0, accuracy: 150)
        XCTAssertEqual(asleep.last!.end.timeIntervalSince(bedtime.addingTimeInterval(192 * 150)), 0, accuracy: 300)
        let stages = segments.filter { $0.stage != .inBed }   // in-bed spans the night by design
        XCTAssertTrue(zip(stages, stages.dropFirst()).allSatisfy { $1.start >= $0.end }, "no duplicated span")
    }

    /// The ring re-sends the same event window on every drain: after the correction engages and the
    /// ledger is shifted with it, the re-sent (now corrected) frame adds nothing.
    func testTheEventLedgerHoldsEachMarkerOnceAcrossAnEngage() {
        let a: UInt32 = 0x0c22_0000, b: UInt32 = 0x0c22_0700
        let frame: [UInt8] = [0x50, 0x00, 0x00,
                              0x10, 0x0f, UInt8(a >> 24), UInt8((a >> 16) & 0xFF), UInt8((a >> 8) & 0xFF), UInt8(a & 0xFF),
                              0x10, 0x0a, UInt8(b >> 24), UInt8((b >> 16) & 0xFF), UInt8((b >> 8) & 0xFF), UInt8(b & 0xFF)]
        let now = Date(timeIntervalSince1970: TimeInterval(Int(b) + Command.syncEpoch + d + 3600))
        var ledger = RingActivityEventLedger()
        ledger.merge(RingEventLog.decodeFrame(frame)!, ring: "r", now: now)
        ledger.shift(ring: "r", by: d)
        ledger.merge(RingEventLog.decodeFrame(RingClockOffset.correctedFrame(frame, by: d))!, ring: "r", now: now)
        XCTAssertEqual(ledger.events["r"]?.map(\.cursor), [a + UInt32(d), b + UInt32(d)])
        ledger.shift(ring: "other", by: d)
        XCTAssertEqual(ledger.events["r"]?.count, 2)
    }

    // MARK: 109e — diagnostics

    func testTheDiagnosticsLineNamesDurationsAndCountsOnly() {
        var clock = RingClockOffset()
        XCTAssertEqual(clock.diagnosticsLine(now: evening), "ring clock: not enough samples")
        let pages = FakeClockRing(behind: fourHours + 3 * 60 - 20).livePages(from: evening, epochs: 200, asleep: false)
        _ = feed(&clock, pages)
        XCTAssertEqual(clock.diagnosticsLine(now: pages.last!.at),
                       "ring clock: behind 4h03m (samples 200 over 8 h) correction=4h03m")
        var onTime = RingClockOffset()
        _ = feed(&onTime, FakeClockRing(behind: 0).livePages(from: evening, epochs: 24, asleep: false))
        XCTAssertEqual(onTime.diagnosticsLine(now: evening.addingTimeInterval(3600)),
                       "ring clock: behind 0h00m (samples 24 over 0 h) correction=none")
        XCTAssertEqual(clock.diagnosticsLine(now: pages.last!.at.addingTimeInterval(2 * 86_400)),
                       "ring clock: not enough samples correction=4h03m", "an engaged correction is never hidden")
    }

    func testTheStateSurvivesItsEncoding() {
        var clock = RingClockOffset()
        _ = feed(&clock, FakeClockRing(behind: fourHours).livePages(from: evening, epochs: 60, asleep: false))
        XCTAssertEqual(RingClockOffset.decoded(clock.encoded()), clock)
        XCTAssertEqual(RingClockOffset.decoded(RingClockOffset().encoded()), RingClockOffset())
        XCTAssertEqual(RingClockOffset.decoded(Data([1, 2, 3])), RingClockOffset())
    }

    func testADrainBurstIsKeptAsOneBucketPerMinute() {
        var clock = RingClockOffset()
        let ring = FakeClockRing(behind: 0)
        for k in 0..<300 {
            let page = FakeClockRing.page([ring.record(at: evening.addingTimeInterval(Double(k * 150)), asleep: false)])
            clock.observe(rawFrame: page, receivedAt: evening.addingTimeInterval(12 * 3600 + Double(k) * 0.1))
        }
        XCTAssertEqual(clock.buckets.count, 1)
        XCTAssertEqual(clock.buckets[0].count, 300)
    }
}
