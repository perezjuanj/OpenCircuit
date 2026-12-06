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

    /// A one-record page received at `at` whose newest record lags receipt by exactly `lag` seconds
    /// (the sample it makes), whatever the ring's clock: for scenarios shaped by their lags.
    static func lagPage(lag: Int, at: Date, asleep: Bool = false) -> (frame: [UInt8], at: Date, epoch: Date) {
        let start = at.addingTimeInterval(-TimeInterval(lag + BulkRecord.epochSeconds))
        return (page([FakeClockRing(behind: 0).record(at: start, asleep: asleep)]), at, start)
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
        // 75 min of live pages whose push lag wanders 20-139 s (the run's minimum is the first page,
        // 4 h 00 m 20 s, its newest is larger), then a late page whose newest record is an hour
        // older: neither the newest sample of the run nor the late one may become the estimate.
        let run = (0..<30).map { k in
            FakeClockRing.lagPage(lag: Int(fourHours) + 20 + (k * 37) % 120,
                                  at: evening.addingTimeInterval(TimeInterval(k * 150 + 170)))
        }
        _ = feed(&clock, run)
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
        _ = feed(&clock, FakeClockRing(behind: fourHours).livePages(from: evening, epochs: 30, asleep: false))
        XCTAssertNotNil(clock.estimate(now: evening.addingTimeInterval(4 * 3600)))
        XCTAssertNil(clock.estimate(now: evening.addingTimeInterval(26 * 3600)), "a day later the samples are gone")
    }

    // MARK: 109b — behind only, with hysteresis

    func testAFourHourBehindRingEngagesTheEstimateRoundedToTheMinute() {
        var clock = RingClockOffset()
        let pages = FakeClockRing(behind: fourHours).livePages(from: evening, epochs: 30, asleep: false)
        let deltas = feed(&clock, pages)
        XCTAssertEqual(deltas, [Int(fourHours)], "engages once")
        XCTAssertEqual(clock.correction, Int(fourHours), "4 h 00 m 20 s rounds to 4 h 00 m")
        // It engaged at the first VALID estimate: the steady run reached 60 min at the 25th page.
        var probe = RingClockOffset()
        for (k, p) in pages.enumerated() {
            probe.observe(rawFrame: p.frame, receivedAt: p.at)
            XCTAssertEqual(probe.correction != nil, k >= 24, "page \(k)")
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
        _ = feed(&clock, FakeClockRing(behind: fourHours + 8 * 60 - 20).livePages(from: evening, epochs: 30, asleep: false))
        XCTAssertEqual(clock.correction, Int(fourHours) + 8 * 60)
        // …then the ring's steady runs wobble between 4 h 00 m and 4 h 08 m for a whole day and more.
        var t = evening.addingTimeInterval(30 * 150)
        for k in 0..<14 {
            let behind = k % 2 == 0 ? fourHours - 20 : fourHours + 8 * 60 - 20
            for p in FakeClockRing(behind: behind).livePages(from: t, epochs: 30, asleep: false) {
                XCTAssertNil(clock.observe(rawFrame: p.frame, receivedAt: p.at), "wobble \(k)")
            }
            XCTAssertNotNil(clock.estimate(now: t.addingTimeInterval(30 * 150)), "run \(k) is a valid estimate")
            t = t.addingTimeInterval(30 * 150)
        }
        XCTAssertEqual(clock.correction, Int(fourHours) + 8 * 60)
    }

    func testATwelveMinuteMoveChangesTheCorrection() {
        var clock = RingClockOffset()
        _ = feed(&clock, FakeClockRing(behind: fourHours - 20).livePages(from: evening, epochs: 30, asleep: false))
        XCTAssertEqual(clock.correction, Int(fourHours))
        // Up 12 min: the change path.
        let up = FakeClockRing(behind: fourHours + 12 * 60 - 20).livePages(from: evening.addingTimeInterval(30 * 150), epochs: 30, asleep: false)
        XCTAssertEqual(feed(&clock, up), [12 * 60])
        XCTAssertEqual(clock.correction, Int(fourHours) + 12 * 60)
        // Down 24 min (12 below where it started): 109j(a) removes it on the first page that proves it
        // too large, and the new steady run re-engages at the new value.
        let moved = FakeClockRing(behind: fourHours - 12 * 60 - 20).livePages(from: evening.addingTimeInterval(60 * 150), epochs: 30, asleep: false)
        XCTAssertEqual(feed(&clock, moved), [-(Int(fourHours) + 12 * 60), Int(fourHours) - 12 * 60])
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
        XCTAssertEqual(RingClockOffset.nextCorrection(current: 14_400, estimate: 899), 900,
                       "a 10-min-or-more move (a run that low has already removed it in `observe`, 109j(a))")
        XCTAssertNil(RingClockOffset.nextCorrection(current: 14_400, estimate: 599), "a move under 15 min reads as none (109b)")
        XCTAssertNil(RingClockOffset.nextCorrection(current: 900, estimate: 300), "never a correction under 15 min")
        XCTAssertNil(RingClockOffset.nextCorrection(current: 960, estimate: 360), "never a correction under 15 min")
        XCTAssertNil(RingClockOffset.nextCorrection(current: 1200, estimate: 600), "never a correction under 15 min")
        XCTAssertEqual(RingClockOffset.nextCorrection(current: 900, estimate: 599), 900)
        XCTAssertNil(RingClockOffset.nextCorrection(current: 900, estimate: 0), "a move to zero reads as none")
        XCTAssertEqual(RingClockOffset.nextCorrection(current: 900, estimate: 600), 900, "10 min keeps a 15-min correction")
        XCTAssertNil(RingClockOffset.nextCorrection(current: nil, estimate: 600), "10 min never engages")
        XCTAssertEqual(RingClockOffset.nextCorrection(current: 14_400, estimate: 14_400 + 599), 14_400)
        XCTAssertEqual(RingClockOffset.nextCorrection(current: 14_400, estimate: 14_400 - 599), 14_400)
        XCTAssertEqual(RingClockOffset.nextCorrection(current: 14_400, estimate: 14_400 + 600), 15_000)
    }

    /// A steady run at EXACTLY correction - 10 min is not proof (proof is strict), but it is a 10-min
    /// move: it must never leave a correction under the 15-min engage threshold.
    func testARunExactlyTenMinutesBelowNeverLeavesACorrectionUnderFifteenMinutes() {
        for (engaged, run) in [(900, 300), (960, 360), (1200, 600)] {
            var clock = RingClockOffset()
            _ = feed(&clock, (0..<30).map { FakeClockRing.lagPage(lag: engaged, at: evening.addingTimeInterval(TimeInterval($0 * 150))) })
            XCTAssertEqual(clock.correction, engaged)
            let t = evening.addingTimeInterval(30 * 150)
            _ = feed(&clock, (0..<30).map { FakeClockRing.lagPage(lag: run, at: t.addingTimeInterval(TimeInterval($0 * 150))) })
            XCTAssertNil(clock.correction, "engaged \(engaged) s, run at \(run) s")
        }
    }

    /// The proving sample may sit inside a run already in progress (one that moved too little to change
    /// the correction). Proof drops that run too, so nothing re-engages until a NEW 60-min steady run.
    func testAProofThatWouldExtendTheRunInProgressDoesNotReEngageAtOnce() {
        var clock = RingClockOffset()
        _ = feed(&clock, (0..<30).map { FakeClockRing.lagPage(lag: Int(fourHours), at: evening.addingTimeInterval(TimeInterval($0 * 150))) })
        XCTAssertEqual(clock.correction, Int(fourHours))
        let t = evening.addingTimeInterval(30 * 150)
        // a later steady run 9m59s-8m59s below: not proof, and too small a move to change it
        _ = feed(&clock, (0..<30).map { FakeClockRing.lagPage(lag: Int(fourHours) - 599 + ($0 % 2) * 60, at: t.addingTimeInterval(TimeInterval($0 * 150))) })
        XCTAssertEqual(clock.correction, Int(fourHours))
        let t2 = t.addingTimeInterval(30 * 150)
        // 11 min below: proof, and within the run's 3-min step and 5-min band
        let deltas = feed(&clock, (0..<3).map { FakeClockRing.lagPage(lag: Int(fourHours) - 660, at: t2.addingTimeInterval(TimeInterval($0 * 150))) })
        XCTAssertEqual(deltas, [-Int(fourHours)], "removed once, never re-engaged inside the next three pages")
        XCTAssertNil(clock.correction)
    }

    func testARingThirtyMinutesAheadIsNotCorrectedAndSaysAhead() {
        var clock = RingClockOffset()
        let pages = FakeClockRing(behind: -1800 - 20).livePages(from: evening, epochs: 48, asleep: false)
        XCTAssertEqual(feed(&clock, pages), [])
        XCTAssertNil(clock.correction)
        for p in pages { XCTAssertEqual(clock.corrected(frame: p.frame), p.frame) }
        XCTAssertEqual(clock.diagnosticsLine(now: pages.last!.at), "ring clock: ahead 0h30m, not corrected")
    }

    func testAClockFixedMidwayRemovesTheCorrectionOnTheFirstPageThatProvesItTooLarge() {
        var clock = RingClockOffset()
        _ = feed(&clock, FakeClockRing(behind: fourHours - 20).livePages(from: evening, epochs: 30, asleep: false))
        XCTAssertEqual(clock.correction, Int(fourHours))
        let fixed = FakeClockRing(behind: 0).livePages(from: evening.addingTimeInterval(30 * 150), epochs: 30, asleep: false)
        var removedAt: Int?
        for (k, p) in fixed.enumerated() {
            if let delta = clock.observe(rawFrame: p.frame, receivedAt: p.at) {
                XCTAssertEqual(delta, -Int(fourHours), "removed by the same delta")
                removedAt = k
            }
        }
        XCTAssertEqual(removedAt, 0, "109j(a): on the first page, not after a 60-min run")
        XCTAssertNil(clock.correction)
        XCTAssertEqual(clock.corrected(frame: fixed[29].frame), fixed[29].frame)
        // The removing page itself is not corrected: the caller corrects after `observe`.
        var again = RingClockOffset()
        _ = feed(&again, FakeClockRing(behind: fourHours - 20).livePages(from: evening, epochs: 30, asleep: false))
        XCTAssertEqual(again.observe(rawFrame: fixed[0].frame, receivedAt: fixed[0].at), -Int(fourHours))
        XCTAssertEqual(again.corrected(frame: fixed[0].frame), fixed[0].frame)
    }

    // MARK: 109g — only a steady live run counts

    /// 18:00 UTC, the day after `evening`: the review's anchor.
    let morning = Date(timeIntervalSince1970: 1_772_352_000)

    /// The review's daily-sync user, with every parameter of its probe: a CORRECT ring, yesterday's
    /// one complete drain, then a little over 24 h later a drain that ends about 4 h behind on `0x50`
    /// and the decision-103 trickle of one next-sequential page every 3 min for 48 min.
    func testACorrectRingWhoseDailyDrainEndsEarlyThenTricklesNeverEngages() {
        let ring = FakeClockRing(behind: 0)
        var clock = RingClockOffset()
        let yesterday = morning.addingTimeInterval(-24 * 3600 - 5 * 60)
        for k in 0..<20 {
            let recs = (0..<10).map { ring.record(at: yesterday.addingTimeInterval(TimeInterval((k * 10 + $0) * 150) - 30_000), asleep: false) }
            _ = clock.observe(rawFrame: FakeClockRing.page(recs), receivedAt: yesterday.addingTimeInterval(Double(k)))
        }
        XCTAssertNil(clock.correction)
        let drainedTo = morning.addingTimeInterval(-4 * 3600)
        var deltas: [Int] = []
        for k in 0..<3 {
            let recs = (0..<10).map { ring.record(at: drainedTo.addingTimeInterval(TimeInterval((k * 10 + $0 - 30) * 150)), asleep: true) }
            if let d = clock.observe(rawFrame: FakeClockRing.page(recs), receivedAt: morning.addingTimeInterval(Double(k))) { deltas.append(d) }
        }
        for k in 0..<16 {
            let rec = ring.record(at: drainedTo.addingTimeInterval(TimeInterval(k * 150)), asleep: true)
            if let d = clock.observe(rawFrame: FakeClockRing.page([rec]), receivedAt: morning.addingTimeInterval(TimeInterval(180 * (k + 1)))) { deltas.append(d) }
        }
        XCTAssertEqual(deltas, [])
        XCTAssertNil(clock.correction, "a correct ring never engages")
        XCTAssertEqual(clock.diagnosticsLine(now: morning.addingTimeInterval(3000)), "ring clock: not enough samples")
    }

    /// The same trickle kept up for 90 min: its lag drifts 30 s per page, so no run ever stays steady.
    func testABacklogTrickleDriftingThirtySecondsPerPageNeverEngages() {
        var clock = RingClockOffset()
        let pages = (0..<31).map { k in
            FakeClockRing.lagPage(lag: Int(fourHours) + 30 * k, at: morning.addingTimeInterval(TimeInterval(180 * k)))
        }
        XCTAssertEqual(feed(&clock, pages), [])
        XCTAssertNil(clock.correction)
        XCTAssertNil(clock.steady)
    }

    /// The review's first-day probe, every parameter: no near-now page yet, and a ring that releases
    /// one old page per open, an open every 5 min for 35 min.
    func testAFirstDayOfOldPagesOnePerOpenNeverEngages() {
        let ring = FakeClockRing(behind: 0)
        var clock = RingClockOffset()
        let backlog = morning.addingTimeInterval(-2 * 86400)
        var deltas: [Int] = []
        for open in 0..<8 {
            let recs = (0..<10).map { ring.record(at: backlog.addingTimeInterval(TimeInterval((open * 10 + $0) * 150)), asleep: false) }
            if let d = clock.observe(rawFrame: FakeClockRing.page(recs), receivedAt: morning.addingTimeInterval(TimeInterval(open * 300))) { deltas.append(d) }
        }
        XCTAssertEqual(deltas, [])
        XCTAssertNil(clock.correction)
    }

    /// The review's controls: one complete burst after 30 h away, and the phone's clock moved back 2 h
    /// mid-stream. Neither engages.
    func testABurstAfterADayAwayOrAPhoneClockMovedBackNeverEngages() {
        let ring = FakeClockRing(behind: 0)
        var burst = RingClockOffset()
        let gap = morning.addingTimeInterval(-30 * 3600)
        for k in 0..<72 {
            let recs = (0..<10).map { ring.record(at: gap.addingTimeInterval(TimeInterval((k * 10 + $0) * 150)), asleep: false) }
            _ = burst.observe(rawFrame: FakeClockRing.page(recs), receivedAt: morning.addingTimeInterval(Double(k) * 0.5))
        }
        XCTAssertNil(burst.correction)
        var back = RingClockOffset()
        for k in 0..<60 {
            let t = morning.addingTimeInterval(TimeInterval(k * 150))
            let at = t.addingTimeInterval(k < 24 ? 170 : 170 - 7200)
            XCTAssertNil(back.observe(rawFrame: FakeClockRing.page([ring.record(at: t, asleep: false)]), receivedAt: at))
        }
        XCTAssertNil(back.correction)
    }

    /// Shaped like the tester's real night: pages every 3-25 min over 3 h, every lag within a 3-min
    /// band, on a ring 4 h behind. It engages.
    func testATesterShapedRingFourHoursBehindEngages() {
        var clock = RingClockOffset()
        let gaps = [180, 600, 1500, 240, 900, 360, 1200, 180, 720, 1440, 300, 1080, 420, 1500, 660, 180]
        var at = morning
        var pages: [(frame: [UInt8], at: Date, epoch: Date)] = []
        for (k, gap) in gaps.enumerated() {
            pages.append(FakeClockRing.lagPage(lag: Int(fourHours) + 20 + (k * 53) % 160, at: at))
            at = at.addingTimeInterval(TimeInterval(gap))
        }
        XCTAssertGreaterThanOrEqual(pages.last!.at.timeIntervalSince(pages[0].at), 3 * 3600)
        XCTAssertEqual(feed(&clock, pages), [Int(fourHours)])
        XCTAssertEqual(clock.correction, Int(fourHours))
    }

    func testFiftyNineMinutesOfSteadySamplesNeverEngage() {
        var clock = RingClockOffset()
        let pages = (0..<60).map { FakeClockRing.lagPage(lag: Int(fourHours), at: morning.addingTimeInterval(TimeInterval($0 * 60))) }
        XCTAssertEqual(feed(&clock, Array(pages.prefix(59))), [], "59 samples over 58 min")
        XCTAssertEqual(feed(&clock, [pages[59]]) , [], "60 samples over 59 min")
        XCTAssertEqual(feed(&clock, [FakeClockRing.lagPage(lag: Int(fourHours), at: morning.addingTimeInterval(3600))]),
                       [Int(fourHours)], "61 samples over 60 min")
    }

    func testAGapOverThirtyMinutesEndsARun() {
        var clock = RingClockOffset()
        let first = (0..<4).map { FakeClockRing.lagPage(lag: Int(fourHours), at: morning.addingTimeInterval(TimeInterval($0 * 900))) }
        let second = (0..<4).map { FakeClockRing.lagPage(lag: Int(fourHours), at: morning.addingTimeInterval(TimeInterval(2700 + 1801 + $0 * 900))) }
        XCTAssertEqual(feed(&clock, first + second), [], "two 45-min runs, 30 min 1 s apart")
        XCTAssertNil(clock.steady)
    }

    func testTheEstimateIsTheNewestSteadyRunNotTheSmallest() {
        var clock = RingClockOffset()
        _ = feed(&clock, FakeClockRing(behind: fourHours - 20).livePages(from: evening, epochs: 30, asleep: false))
        _ = feed(&clock, FakeClockRing(behind: fourHours + 30 * 60 - 20).livePages(from: evening.addingTimeInterval(30 * 150), epochs: 30, asleep: false))
        XCTAssertEqual(clock.estimate(now: evening.addingTimeInterval(4 * 3600))?.seconds, Int(fourHours) + 30 * 60)
        XCTAssertEqual(clock.correction, Int(fourHours) + 30 * 60)
    }

    func testNothingIsSampledWhileABacklogIsPendingOrPulled() {
        var clock = RingClockOffset()
        for p in FakeClockRing(behind: fourHours).livePages(from: evening, epochs: 60, asleep: false) {
            XCTAssertNil(clock.observe(rawFrame: p.frame, receivedAt: p.at, sampling: false))
        }
        XCTAssertEqual(clock, RingClockOffset(), "not one sample taken")
    }

    func testAnEstimateOverFourteenHoursIsIgnoredAndSaysImplausible() {
        var clock = RingClockOffset()
        let pages = (0..<30).map { FakeClockRing.lagPage(lag: 16 * 3600, at: morning.addingTimeInterval(TimeInterval($0 * 150))) }
        XCTAssertEqual(feed(&clock, pages), [])
        XCTAssertNil(clock.correction)
        XCTAssertEqual(clock.diagnosticsLine(now: pages.last!.at),
                       "ring clock: implausible behind 16h00m (samples 30 over 1 h), ignored correction=none")
        // And with a correction engaged, an implausible run leaves it as it is.
        var engaged = RingClockOffset()
        _ = feed(&engaged, FakeClockRing(behind: fourHours - 20).livePages(from: evening, epochs: 30, asleep: false))
        let far = (0..<30).map { FakeClockRing.lagPage(lag: -15 * 3600, at: evening.addingTimeInterval(TimeInterval(4800 + $0 * 150))) }
        XCTAssertEqual(feed(&engaged, far), [])
        XCTAssertEqual(engaged.correction, Int(fourHours))
        XCTAssertEqual(engaged.diagnosticsLine(now: far.last!.at),
                       "ring clock: implausible ahead 15h00m (samples 30 over 1 h), ignored correction=4h00m")
    }

    func testNoValidEstimateLeavesAnEngagedCorrectionUnchanged() {
        var clock = RingClockOffset()
        _ = feed(&clock, FakeClockRing(behind: fourHours - 20).livePages(from: evening, epochs: 30, asleep: false))
        // Two days of pages that never form a steady run (a drifting trickle), so the steady run ages out.
        let drifting = (0..<600).map { k in
            FakeClockRing.lagPage(lag: Int(fourHours) + (k % 12) * 30, at: evening.addingTimeInterval(TimeInterval(4800 + k * 300)))
        }
        XCTAssertEqual(feed(&clock, drifting), [])
        XCTAssertNil(clock.estimate(now: drifting.last!.at))
        XCTAssertEqual(clock.correction, Int(fourHours))
    }

    /// Engaged at 15 min, steady runs wobbling 11-16 min never remove it (109i(a), kept by 109j(a)).
    func testAnEstimateWobblingElevenToSixteenMinutesNeverRemovesAFifteenMinuteCorrection() {
        var clock = RingClockOffset()
        _ = feed(&clock, (0..<30).map { FakeClockRing.lagPage(lag: 15 * 60, at: evening.addingTimeInterval(TimeInterval($0 * 150))) })
        XCTAssertEqual(clock.correction, 15 * 60)
        var at = evening.addingTimeInterval(30 * 150)
        for (k, minutes) in [11, 16, 12, 16, 11, 16, 13, 11].enumerated() {
            for _ in 0..<30 {
                XCTAssertNil(clock.observe(rawFrame: FakeClockRing.lagPage(lag: minutes * 60, at: at).frame, receivedAt: at), "run \(k)")
                at = at.addingTimeInterval(150)
            }
            XCTAssertEqual(clock.estimate(now: at)?.seconds, minutes * 60)
        }
        XCTAssertEqual(clock.correction, 15 * 60)
        // 9 min is not proof against 15 (109j(a) needs a lag under 15 − 10 = 5 min)…
        _ = feed(&clock, (0..<30).map { FakeClockRing.lagPage(lag: 9 * 60, at: at.addingTimeInterval(TimeInterval($0 * 150))) })
        XCTAssertEqual(clock.correction, 15 * 60)
        // …a page at 4 min 59 s is, and removes it at once.
        XCTAssertEqual(clock.observe(rawFrame: FakeClockRing.lagPage(lag: 299, at: at.addingTimeInterval(30 * 150)).frame,
                                     receivedAt: at.addingTimeInterval(30 * 150)), -15 * 60)
        XCTAssertNil(clock.correction)
    }

    // MARK: 109j(a) — removal on proof

    func testOneNearNowPageRemovesAnEngagedCorrectionAndTheOldRunCannotReEngage() {
        var clock = RingClockOffset()
        _ = feed(&clock, FakeClockRing(behind: fourHours - 20).livePages(from: evening, epochs: 30, asleep: false))
        let at = evening.addingTimeInterval(30 * 150 + 170)
        let near = FakeClockRing.lagPage(lag: 170, at: at)
        XCTAssertEqual(clock.observe(rawFrame: near.frame, receivedAt: at), -Int(fourHours))
        XCTAssertNil(clock.steady, "the run it was engaged from is proven wrong")
        XCTAssertNil(clock.estimate(now: at))
        // Later pages back at 4 h start a new run: re-engaging needs its own 60 min.
        let back = FakeClockRing(behind: fourHours - 20).livePages(from: at, epochs: 30, asleep: false)
        var deltas: [Int] = []
        for (k, p) in back.enumerated() {
            if let d = clock.observe(rawFrame: p.frame, receivedAt: p.at) { deltas.append(d); XCTAssertEqual(k, 24) }
        }
        XCTAssertEqual(deltas, [Int(fourHours)])
    }

    func testAPageExactlyTenMinutesUnderIsNotProof() {
        var clock = RingClockOffset()
        _ = feed(&clock, FakeClockRing(behind: fourHours - 20).livePages(from: evening, epochs: 30, asleep: false))
        let at = evening.addingTimeInterval(10 * 3600)
        XCTAssertNil(clock.observe(rawFrame: FakeClockRing.lagPage(lag: Int(fourHours) - 600, at: at).frame, receivedAt: at))
        XCTAssertEqual(clock.correction, Int(fourHours))
        XCTAssertEqual(clock.observe(rawFrame: FakeClockRing.lagPage(lag: Int(fourHours) - 601, at: at.addingTimeInterval(150)).frame,
                                     receivedAt: at.addingTimeInterval(150)), -Int(fourHours))
    }

    func testProofCountsEvenWhileABacklogIsPendingButNothingIsSampled() {
        var clock = RingClockOffset()
        _ = feed(&clock, FakeClockRing(behind: fourHours - 20).livePages(from: evening, epochs: 30, asleep: false))
        let at = evening.addingTimeInterval(30 * 150 + 170)
        XCTAssertEqual(clock.observe(rawFrame: FakeClockRing.lagPage(lag: 170, at: at).frame, receivedAt: at, sampling: false),
                       -Int(fourHours))
        // Proof drops every run held (109j round 4); with sampling off the proving page must not
        // start a new one either.
        XCTAssertNil(clock.current, "the proving page was not taken as a sample")
    }

    func testAnImplausiblePageProvesNothing() {
        var clock = RingClockOffset()
        _ = feed(&clock, FakeClockRing(behind: fourHours - 20).livePages(from: evening, epochs: 30, asleep: false))
        let at = evening.addingTimeInterval(30 * 150 + 170)
        XCTAssertNil(clock.observe(rawFrame: FakeClockRing.lagPage(lag: -15 * 3600, at: at).frame, receivedAt: at))
        XCTAssertEqual(clock.correction, Int(fourHours))
    }

    /// 109j(b), the documented limit: a correct ring handing over a backlog at real-time rate (the
    /// review's shape: 2 epochs per 300-s ask, newest lagging a flat 3 h 55 min) engages; the first
    /// near-now page removes it before that page is corrected.
    func testARealTimeRateBacklogEngagesThenTheFirstNearNowPageRemovesIt() {
        let ring = FakeClockRing(behind: 0)
        var clock = RingClockOffset()
        let now0 = evening.addingTimeInterval(30 * 3600)
        let backlogStart = now0.addingTimeInterval(-fourHours)
        var deltas: [Int] = []
        for k in 0..<30 {
            let e = backlogStart.addingTimeInterval(TimeInterval(k * 300))
            let f = FakeClockRing.page([ring.record(at: e, asleep: true), ring.record(at: e.addingTimeInterval(150), asleep: true)])
            if let d = clock.observe(rawFrame: f, receivedAt: now0.addingTimeInterval(TimeInterval(k * 300))) { deltas.append(d) }
        }
        XCTAssertEqual(deltas, [Int(fourHours) - 300], "engaged: indistinguishable on the wire, not observed")
        let at = now0.addingTimeInterval(30 * 300)
        let near = FakeClockRing.page([ring.record(at: at.addingTimeInterval(-320), asleep: true)])
        XCTAssertEqual(clock.observe(rawFrame: near, receivedAt: at), -(Int(fourHours) - 300))
        XCTAssertEqual(clock.corrected(frame: near), near, "the near-now page itself is stored at its raw time")
    }

    // MARK: 109h — persisted once

    /// 109j(d): what a shift marks as already persisted, by behaviour.
    func testWhatIsAlreadyPersistedWhenTheCorrectionMoves() {
        let ring = FakeClockRing(behind: 0)
        let r = (0..<8).map { BulkRecord(ring.record(at: evening.addingTimeInterval(Double($0 * 150)), asleep: true))! }
        let pending = Array(r[0..<2]), adopted = Array(r[2..<4]), rest = Array(r[4..<8])
        // Between drains: only the banked orphans.
        XCTAssertEqual(PersistedBeforeShift.alreadyPersisted(pendingAdoption: pending, bulkRecords: [],
                                                             bulkFinalized: false, adoptedRecordCount: 0), pending)
        // Mid-drain: the adopted head, not the re-hydrated or wire records after it.
        XCTAssertEqual(PersistedBeforeShift.alreadyPersisted(pendingAdoption: [], bulkRecords: adopted + rest,
                                                             bulkFinalized: false, adoptedRecordCount: 2), adopted)
        // Committed: the whole buffer, plus orphans banked since.
        XCTAssertEqual(PersistedBeforeShift.alreadyPersisted(pendingAdoption: pending, bulkRecords: adopted + rest,
                                                             bulkFinalized: true, adoptedRecordCount: 0), pending + adopted + rest)
        // Through a shift and the commit's filter: the adopted head is skipped, the rest is persisted.
        var ledger = PersistedBeforeShift()
        ledger.shift(by: d, persisted: PersistedBeforeShift.alreadyPersisted(pendingAdoption: [], bulkRecords: adopted + rest,
                                                                             bulkFinalized: false, adoptedRecordCount: 2))
        XCTAssertEqual(ledger.unpersisted(RingClockOffset.shifted(adopted + rest, by: d)), RingClockOffset.shifted(rest, by: d))
    }

    func testRecordsPersistedBeforeAShiftAreNotPersistedAgain() {
        let ring = FakeClockRing(behind: 0)
        let recs = (0..<5).map { BulkRecord(ring.record(at: evening.addingTimeInterval(Double($0 * 150)), asleep: true))! }
        var none = PersistedBeforeShift()
        XCTAssertEqual(none.unpersisted(recs), recs, "without a shift nothing is held back")
        var ledger = PersistedBeforeShift()
        ledger.shift(by: d, persisted: Array(recs.prefix(3)))
        let shifted = RingClockOffset.shifted(recs, by: d)
        XCTAssertEqual(ledger.unpersisted(shifted), Array(shifted.suffix(2)))
        XCTAssertEqual(ledger.unpersisted(shifted), shifted, "the marks are spent once used")
        var twice = PersistedBeforeShift()
        twice.shift(by: d, persisted: Array(recs.prefix(2)))
        twice.shift(by: -d, persisted: [])
        XCTAssertEqual(twice.unpersisted(recs), Array(recs.suffix(3)), "marks move with every shift")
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
        // Before the night: 30 min awake (not yet valid), then an 8 h night pushed live; the run turns
        // steady 60 min in, twelve epochs into the night.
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
        XCTAssertEqual(engagedAt, 24, "engaged mid-stream, with uncorrected epochs already archived")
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
        _ = feed(&onTime, FakeClockRing(behind: 0).livePages(from: evening, epochs: 30, asleep: false))
        XCTAssertEqual(onTime.diagnosticsLine(now: evening.addingTimeInterval(3 * 3600)),
                       "ring clock: behind 0h00m (samples 30 over 1 h) correction=none")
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

    func testADrainBurstNeverMakesASteadyRun() {
        var clock = RingClockOffset()
        let ring = FakeClockRing(behind: 0)
        for k in 0..<300 {
            let page = FakeClockRing.page([ring.record(at: evening.addingTimeInterval(Double(k * 150)), asleep: false)])
            clock.observe(rawFrame: page, receivedAt: evening.addingTimeInterval(12 * 3600 + Double(k) * 0.1))
        }
        XCTAssertNil(clock.steady)
        XCTAssertNil(clock.estimate(now: evening.addingTimeInterval(13 * 3600)))
        XCTAssertLessThanOrEqual(clock.current?.count ?? 0, 3, "a catching-up burst keeps breaking its run")
    }
}
