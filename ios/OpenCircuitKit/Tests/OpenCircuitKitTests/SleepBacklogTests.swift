import XCTest
@testable import OpenCircuitKit

// Decision 103: a morning backlog the ring trickles out is pulled to the end, never skipped by a new
// open. These drive `SleepBacklogDriver`, the drain loop `RingSession.performHistoryDrain` runs, against
// a fake ring that does what a tester's export showed (in our own words): it still holds the rest of
// the night, ends a drain early with `0x50`, answers each bare `07 00 00` with the next one or two
// sequential epochs, and (per test) answers a fresh open by jumping to `now - 35 min`. Every fixture
// is synthetic: rounded clock times on a past October day, UTC.

private let utc: Calendar = {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "UTC")!
    return c
}()

/// `"MM-dd HH:mm"` in October 2026, UTC.
private func at(_ s: String) -> Date {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(identifier: "UTC")
    f.dateFormat = "yyyy-MM-dd HH:mm"
    return f.date(from: "2026-\(s)")!
}

private func record(at date: Date) -> BulkRecord {
    let c = UInt32(Int(date.timeIntervalSince1970) - Command.syncEpoch)
    var raw = [UInt8](repeating: 0, count: BulkRecord.length)
    raw[0] = UInt8(c >> 24); raw[1] = UInt8((c >> 16) & 0xff); raw[2] = UInt8((c >> 8) & 0xff); raw[3] = UInt8(c & 0xff)
    return BulkRecord(raw)!
}

/// The ring the tester's export describes. Time only moves when the ring is asked something.
@MainActor
final class TrickleRing: SleepBacklogLink {
    static let epoch = TimeInterval(BulkRecord.epochSeconds)

    var clock: Date
    /// Epochs recorded and not yet handed over, oldest first.
    private(set) var held: [Date] = []
    /// The ring records an epoch every 150 s while worn.
    var worn = true
    private var nextRecordAt: Date

    /// A fresh sleep open hands over this many epochs, then sends `0x50`. nil = the whole backlog.
    var openDelivers: Int?
    /// A fresh open keeps the two oldest epochs, then skips to `now - 35 min` (observed, cause unknown).
    var jumpsOnOpen = false
    /// Epochs each bare `07` hands over, in turn.
    var perAsk = [1, 2]
    private var askTurn = 0

    var background: TimeInterval?
    var floor: (Date) -> Bool = { _ in false }
    var cancelled = false

    /// What went on the wire, in order: "open sleep", "open all-day", "07", "held".
    private(set) var wire: [String] = []
    /// Every epoch the phone has received in this test (the drain buffer + the orphan bank).
    private(set) var phone: Set<UInt32> = []
    /// This sync's drain buffer, as `bulkRecords` holds it.
    private(set) var drainBuffer: [BulkRecord] = []
    private(set) var breadcrumbs: [String] = []
    var pending: BacklogPending?

    init(nightFrom start: Date, now: Date) {
        clock = now
        nextRecordAt = start
        recordUpToNow()
    }

    private func recordUpToNow() {
        while worn, nextRecordAt <= clock {
            held.append(nextRecordAt)
            nextRecordAt += Self.epoch
        }
        if !worn { nextRecordAt = max(nextRecordAt, clock) }
    }

    private func pass(_ seconds: TimeInterval) {
        clock += seconds
        recordUpToNow()
    }

    private func hand(_ count: Int) -> [BulkRecord] {
        let n = min(count, held.count)
        let out = held.prefix(n).map(record(at:))
        held.removeFirst(n)
        for r in out { phone.insert(r.counter) }
        return out
    }

    /// A new sync: the drain buffer starts empty, like `bulkRecords`.
    func newSync() { drainBuffer = [] }

    // MARK: SleepBacklogLink

    var now: Date { clock }
    var isCancelled: Bool { cancelled }
    var backgroundSecondsRemaining: TimeInterval? { background }
    func archivedCounters() -> Set<UInt32> { phone }
    func drainCounters() -> Set<UInt32> { Set(drainBuffer.map(\.counter)) }

    func drainRound(_ step: HistoryDrainPlan.Step, round: Int,
                    allowContinuation: Bool) async -> SleepBacklogRound {
        wire.append("open \(step.label)")
        guard step.channel == Command.syncChannelSleep else {
            pass(2)
            return SleepBacklogRound(exitReason: .endMarker, delivered: [])
        }
        if jumpsOnOpen, round == 0, held.count > 2 {
            let cut = clock - 35 * 60
            let head = held.prefix(2)
            held = Array(head) + held.dropFirst(2).filter { $0 >= cut }
        }
        let delivered = hand(openDelivers ?? held.count)
        drainBuffer += delivered
        pass(2 + Double(delivered.count) / 2)
        return SleepBacklogRound(exitReason: delivered.isEmpty ? .quietNoPages : .endMarker, delivered: delivered)
    }

    func ask(inDrain: Bool) async -> [BulkRecord]? {
        wire.append("07")
        let n = perAsk[askTurn % perAsk.count]
        askTurn += 1
        let delivered = hand(n)
        if inDrain { drainBuffer += delivered }
        pass(delivered.isEmpty ? 6 : 4)
        return delivered
    }

    func holdsAutomaticAsk() -> Bool {
        let held = floor(clock)
        if held { wire.append("held") }
        return held
    }

    func noteBacklog(_ detail: String) { breadcrumbs.append(detail) }

    // MARK: Test helpers

    /// Epoch slots between `from` and `to` the phone never received.
    func holes(from: Date, to: Date) -> [Date] {
        var out: [Date] = []
        var t = from
        while t <= to {
            if !phone.contains(record(at: t).counter) { out.append(t) }
            t += Self.epoch
        }
        return out
    }

    /// The phone already has everything recorded before `before` (or everything, when nil).
    func handOverEverything(before: Date? = nil) {
        let n = before.map { b in held.prefix { $0 < b }.count } ?? held.count
        _ = hand(n)
    }

    var asks: Int { wire.filter { $0 == "07" }.count }
    var opens: Int { wire.filter { $0.hasPrefix("open") }.count }
}

/// The overnight clock floor, as #418 resolves it: 21:00-07:00 always, 07:00-11:00 until a walk.
private func floor(walkAt: Date?) -> (Date) -> Bool {
    { now in
        PointerWalkGate.holds(inSleepWindow: false,
                              clockQuiet: OvernightQuiet.suppressAutomaticHistoryOpen(now: now, morningWalkAt: walkAt,
                                                                                      calendar: utc))
    }
}

/// One sync as `performHistoryDrain` runs it: the pending pull, then (if it may open) the plan, then
/// settle the pending state.
@MainActor
private func sync(_ ring: TrickleRing, automatic: Bool, pullFirst: Bool = true,
                  plan: [HistoryDrainPlan.Step] = [HistoryDrainPlan.sleepStep, HistoryDrainPlan.allDayStep]) async {
    ring.newSync()
    let driver = SleepBacklogDriver(link: ring, automatic: automatic, timeZone: TimeZone(identifier: "UTC")!)
    let mayOpen = pullFirst ? await driver.pullBeforeOpen() : true
    if mayOpen {
        for step in plan {
            await driver.drainStep(step, continuationAllowed: step.channel != Command.syncChannelSport)
        }
    }
    driver.finish()
}

@MainActor
final class SleepBacklogDriverTests: XCTestCase {

    /// A night from 23:00; a manual sync at 06:10 whose open ends early on `0x50` near 02:00.
    private func morningRing() -> TrickleRing {
        let ring = TrickleRing(nightFrom: at("10-13 23:00"), now: at("10-14 06:10"))
        ring.openDelivers = 75   // 23:00 .. ~02:05, then 0x50
        return ring
    }

    // MARK: 103a

    func testAnEarlyEndMarkerKeepsAskingUntilTheBacklogIsCaughtUpWithinTheBudget() async {
        let ring = morningRing()
        let start = ring.clock
        await sync(ring, automatic: false)

        XCTAssertGreaterThan(ring.asks, 40, "the rest of the night came one ask at a time")
        XCTAssertLessThanOrEqual(ring.clock.timeIntervalSince(start), SleepBacklog.foregroundWallBudget + 60)
        XCTAssertEqual(ring.holes(from: at("10-13 23:00"), to: ring.clock - SleepBacklog.lagThreshold), [],
                       "the archive has no hole")
        XCTAssertNil(ring.pending, "caught up: nothing left pending")
        XCTAssertEqual(ring.wire.first, "open sleep")
        XCTAssertEqual(ring.wire.last, "open all-day", "the asks run inside the sleep step, before the next channel")
        XCTAssertTrue(ring.breadcrumbs.contains { $0.hasPrefix("continue asks=") && $0.contains("stop=caught-up") },
                      "\(ring.breadcrumbs)")
    }

    func testARingThatHandsOverTheWholeNightInOnePassSeesNoExtraAsk() async {
        let ring = TrickleRing(nightFrom: at("10-13 23:00"), now: at("10-14 06:10"))
        ring.openDelivers = nil
        await sync(ring, automatic: true)
        XCTAssertEqual(ring.wire, ["open sleep", "open all-day"], "the asks master makes, and nothing else")
        XCTAssertEqual(ring.breadcrumbs, [], "no backlog line")
        XCTAssertNil(ring.pending)
    }

    func testANightWithinTwentyMinutesOfNowIsNotContinuedPastItsEndMarker() async {
        let ring = TrickleRing(nightFrom: at("10-13 23:00"), now: at("10-14 06:10"))
        ring.openDelivers = ring.held.count - 7   // stops 17.5 min short of now
        await sync(ring, automatic: false)
        XCTAssertEqual(ring.asks, 0)
        XCTAssertEqual(ring.breadcrumbs, [])
    }

    func testARingNotWornSinceTheNightStopsAfterOneEmptyAsk() async {
        let ring = TrickleRing(nightFrom: at("10-13 23:00"), now: at("10-14 04:00"))
        ring.worn = false
        ring.clock = at("10-14 09:00")
        ring.openDelivers = nil
        await sync(ring, automatic: true)
        XCTAssertEqual(ring.asks, 1, "the lag stays, the first ask yields nothing, it stops at once")
        XCTAssertNil(ring.pending)
        XCTAssertEqual(ring.wire, ["open sleep", "07", "open all-day"])
    }

    func testAnEmptySleepChannelIsNotAsked() async {
        let ring = TrickleRing(nightFrom: at("10-13 23:00"), now: at("10-14 04:00"))
        ring.worn = false
        ring.clock = at("10-14 09:00")
        ring.openDelivers = 0
        await sync(ring, automatic: true)
        XCTAssertEqual(ring.wire, ["open sleep", "open all-day"])
    }

    func testTheAllDayAndSportChannelsAreNeverContinuedPastTheirEndMarker() async {
        let ring = morningRing()
        await sync(ring, automatic: true, plan: [HistoryDrainPlan.allDayStep, HistoryDrainPlan.sportStep])
        XCTAssertEqual(ring.wire, ["open all-day", "open sport"])
        XCTAssertNil(ring.pending, "the sleep channel was not drained: nothing to judge")
    }

    // MARK: 103b

    /// A seven-hour backlog cannot be pulled in five minutes.
    private func budgetRing() -> TrickleRing {
        let ring = TrickleRing(nightFrom: at("10-14 03:00"), now: at("10-14 10:00"))
        ring.openDelivers = 20
        return ring
    }

    func testTheBudgetRunningOutWhileYieldingLeavesTheBacklogPending() async throws {
        let ring = budgetRing()
        let start = ring.clock
        await sync(ring, automatic: false)
        let elapsed = ring.clock.timeIntervalSince(start)
        XCTAssertGreaterThanOrEqual(elapsed, SleepBacklog.foregroundWallBudget)
        XCTAssertLessThan(elapsed, SleepBacklog.foregroundWallBudget + 60, "stops at the budget")
        let pending = try XCTUnwrap(ring.pending)
        XCTAssertEqual(pending.setAt.timeIntervalSince1970, ring.clock.timeIntervalSince1970, accuracy: 60)
        XCTAssertTrue(SleepBacklog.lags(newestEpoch: pending.newestEpoch, now: ring.clock))
        XCTAssertTrue(ring.breadcrumbs.contains { $0.hasPrefix("set lag=") && $0.hasSuffix("reason=budget") },
                      "\(ring.breadcrumbs)")
    }

    func testTheNextAutomaticRunPullsBeforeAnyOpenAndAJumpingOpenLeavesNoHole() async throws {
        let ring = budgetRing()
        await sync(ring, automatic: false)
        XCTAssertNotNil(ring.pending)
        let wireBefore = ring.wire.count

        ring.jumpsOnOpen = true
        ring.openDelivers = nil
        ring.clock += 20 * 60
        await sync(ring, automatic: true)
        let second = Array(ring.wire[wireBefore...])
        let firstOpen = try XCTUnwrap(second.firstIndex { $0.hasPrefix("open") })
        XCTAssertGreaterThan(firstOpen, 0)
        XCTAssertEqual(Set(second[..<firstOpen]), ["07"], "only bare 07 asks before any open")
        XCTAssertNil(ring.pending)
        XCTAssertEqual(ring.holes(from: at("10-14 03:00"), to: ring.clock - 3 * 60), [], "no hole, even with a jumping open")
    }

    func testAPullStillYieldingAtTheBudgetNeverOpens() async {
        let ring = TrickleRing(nightFrom: at("10-13 23:00"), now: at("10-14 12:00"))
        ring.pending = BacklogPending(newestEpoch: at("10-13 23:00"), setAt: at("10-14 11:00"))
        ring.jumpsOnOpen = true
        await sync(ring, automatic: true)
        XCTAssertEqual(ring.opens, 0, "still yielding: no open")
        XCTAssertGreaterThan(ring.asks, 40)
        XCTAssertNotNil(ring.pending)
        XCTAssertEqual(ring.pending?.setAt, at("10-14 11:00"), "an update keeps when it was first set")
        XCTAssertTrue(ring.breadcrumbs.contains { $0.hasPrefix("pull asks=") && $0.contains("stop=budget") },
                      "\(ring.breadcrumbs)")
    }

    func testABackgroundRunAsksOnlyWhileIOSLeavesTime() async {
        let ring = morningRing()
        ring.background = 10
        await sync(ring, automatic: false)
        XCTAssertEqual(ring.asks, 0, "under the 15 s background floor nothing more is asked")
        XCTAssertNotNil(ring.pending, "the lag rule is still true: pending")
        XCTAssertTrue(ring.breadcrumbs.contains { $0.hasSuffix("reason=background") }, "\(ring.breadcrumbs)")
    }

    func testAManualSyncWhilePendingRunsThePullFirst() async throws {
        let ring = TrickleRing(nightFrom: at("10-14 02:00"), now: at("10-14 05:00"))
        ring.handOverEverything(before: at("10-14 03:00"))
        ring.pending = BacklogPending(newestEpoch: at("10-14 02:57"), setAt: at("10-14 04:50"))
        await sync(ring, automatic: false)
        XCTAssertEqual(ring.wire.first, "07", "the pull runs before any open, even at 05:00 for a manual sync")
        let firstOpen = try XCTUnwrap(ring.wire.firstIndex(of: "open sleep"))
        XCTAssertEqual(Set(ring.wire[..<firstOpen]), ["07"])
        XCTAssertNil(ring.pending)
    }

    // MARK: 103c, the floor

    private func pendingRing(now: String, walkAt: Date?) -> TrickleRing {
        // Two and a half hours the ring still holds, pending since half an hour in.
        let start = at(now) - 150 * 60
        let ring = TrickleRing(nightFrom: start, now: at(now))
        ring.pending = BacklogPending(newestEpoch: start, setAt: start + 30 * 60)
        ring.floor = floor(walkAt: walkAt)
        ring.jumpsOnOpen = true
        return ring
    }

    func testAtThreeNothingIsAsked() async {
        let ring = pendingRing(now: "10-14 03:00", walkAt: nil)
        await sync(ring, automatic: true)
        XCTAssertEqual(ring.asks, 0)
        XCTAssertEqual(ring.opens, 0, "held while pending: no open either")
        XCTAssertNotNil(ring.pending)
    }

    func testInTheLieInWithoutAWalkNothingIsAsked() async {
        let ring = pendingRing(now: "10-14 07:30", walkAt: nil)
        await sync(ring, automatic: true)
        XCTAssertEqual(ring.asks, 0)
        XCTAssertEqual(ring.opens, 0)
        XCTAssertNotNil(ring.pending)
    }

    func testAfterTheWalkReleasesTheFloorItPulls() async {
        let ring = pendingRing(now: "10-14 07:30", walkAt: at("10-14 07:20"))
        await sync(ring, automatic: true)
        XCTAssertGreaterThan(ring.asks, 10)
        XCTAssertNil(ring.pending)
        XCTAssertEqual(ring.holes(from: at("10-14 05:00"), to: ring.clock - 3 * 60), [], "07:30 less 2.5 h")
    }

    func testTheFloorHoldsAnAutomaticDrainsContinuationButNotAManualOne() async {
        let automatic = morningRing()
        automatic.floor = floor(walkAt: nil)
        await sync(automatic, automatic: true)
        XCTAssertEqual(automatic.asks, 0, "06:10: an automatic continuation is held")
        XCTAssertTrue(automatic.breadcrumbs.contains { $0.hasSuffix("reason=floor") }, "\(automatic.breadcrumbs)")

        let manual = morningRing()
        manual.floor = floor(walkAt: nil)
        await sync(manual, automatic: false)
        XCTAssertGreaterThan(manual.asks, 0, "a manual Sync's own continuation is not floored, as on master")
        XCTAssertFalse(manual.wire.contains("held"), "a manual Sync never asks the floor")
    }

    // MARK: Clear rules

    func testThePendingBacklogClearsWhenTheLagClears() async {
        let ring = TrickleRing(nightFrom: at("10-14 08:00"), now: at("10-14 09:00"))
        ring.pending = BacklogPending(newestEpoch: at("10-14 07:57"), setAt: at("10-14 08:50"))
        await sync(ring, automatic: true, plan: [])
        XCTAssertNil(ring.pending)
        XCTAssertTrue(ring.breadcrumbs.contains { $0.hasPrefix("clear lag=") && $0.hasSuffix("reason=caught-up") },
                      "\(ring.breadcrumbs)")
    }

    func testThePendingBacklogClearsOnAnEmptyAsk() async {
        let ring = TrickleRing(nightFrom: at("10-14 01:00"), now: at("10-14 02:00"))
        ring.worn = false
        ring.handOverEverything()
        ring.clock = at("10-14 12:00")
        ring.pending = BacklogPending(newestEpoch: at("10-14 02:00"), setAt: at("10-14 11:00"))
        let mayOpen = await SleepBacklogDriver(link: ring, automatic: true, timeZone: TimeZone(identifier: "UTC")!)
            .pullBeforeOpen()
        XCTAssertTrue(mayOpen, "an empty ask settles the pull: the sync may open")
        XCTAssertNil(ring.pending)
        XCTAssertEqual(ring.asks, 1)
        XCTAssertTrue(ring.breadcrumbs.contains { $0.hasPrefix("clear lag=") && $0.hasSuffix("reason=dry") },
                      "\(ring.breadcrumbs)")
    }

    func testThePendingBacklogExpiresAfterThirtyHoursWithoutAnAsk() async {
        let ring = TrickleRing(nightFrom: at("10-14 01:00"), now: at("10-15 12:00"))
        ring.pending = BacklogPending(newestEpoch: at("10-14 01:00"), setAt: at("10-14 06:00"))
        let mayOpen = await SleepBacklogDriver(link: ring, automatic: true, timeZone: TimeZone(identifier: "UTC")!)
            .pullBeforeOpen()
        XCTAssertTrue(mayOpen)
        XCTAssertEqual(ring.asks, 0)
        XCTAssertNil(ring.pending)
        XCTAssertTrue(ring.breadcrumbs.contains { $0.hasSuffix("reason=expired") }, "\(ring.breadcrumbs)")
    }

    func testAPendingBacklogJustUnderThirtyHoursStillPulls() async {
        let ring = TrickleRing(nightFrom: at("10-14 01:00"), now: at("10-15 11:50"))
        ring.pending = BacklogPending(newestEpoch: at("10-14 01:00"), setAt: at("10-14 06:00"))
        _ = await SleepBacklogDriver(link: ring, automatic: true, timeZone: TimeZone(identifier: "UTC")!).pullBeforeOpen()
        XCTAssertGreaterThan(ring.asks, 0)
    }

    func testACancelledSyncAsksNothingMore() async {
        let ring = morningRing()
        ring.cancelled = true
        await sync(ring, automatic: false)
        XCTAssertEqual(ring.asks, 0)
    }
}

/// The pure rule and the breadcrumb text.
final class SleepBacklogRuleTests: XCTestCase {

    func testTheLagThresholdIsTwentyMinutes() {
        let now = at("10-14 08:00")
        XCTAssertFalse(SleepBacklog.lags(newestEpoch: at("10-14 07:40"), now: now), "exactly 20 min: not lagging")
        XCTAssertTrue(SleepBacklog.lags(newestEpoch: at("10-14 07:39"), now: now))
        XCTAssertFalse(SleepBacklog.lags(newestEpoch: nil, now: now))
    }

    func testTheVerdictAsksOnlyWhileLaggingYieldingAndInsideTheBounds() {
        let now = at("10-14 08:00")
        let old = at("10-14 05:00")
        func v(_ yielded: Bool, _ newest: Date?, started: Date? = nil, bg: TimeInterval? = nil, floor: Bool = false) -> SleepBacklog.Verdict {
            SleepBacklog.verdict(lastAskYielded: yielded, newestEpoch: newest, now: now, budgetStartedAt: started,
                                 backgroundSecondsRemaining: bg, floorHolds: { floor })
        }
        XCTAssertEqual(v(true, old), .ask)
        XCTAssertEqual(v(false, old), .dry)
        XCTAssertEqual(v(true, at("10-14 07:50")), .caughtUp)
        XCTAssertEqual(v(true, old, started: now - 299), .ask)
        XCTAssertEqual(v(true, old, started: now - 300), .halted(.budget))
        XCTAssertEqual(v(true, old, bg: 15), .ask)
        XCTAssertEqual(v(true, old, bg: 14), .halted(.background))
        XCTAssertEqual(v(true, old, floor: true), .halted(.floor))
    }

    func testTheFloorIsOnlyConsultedWhenAnAskWouldGoOut() {
        var consulted = 0
        let now = at("10-14 08:00")
        _ = SleepBacklog.verdict(lastAskYielded: false, newestEpoch: at("10-14 05:00"), now: now, budgetStartedAt: nil,
                                 backgroundSecondsRemaining: nil, floorHolds: { consulted += 1; return true })
        _ = SleepBacklog.verdict(lastAskYielded: true, newestEpoch: at("10-14 07:59"), now: now, budgetStartedAt: nil,
                                 backgroundSecondsRemaining: nil, floorHolds: { consulted += 1; return true })
        XCTAssertEqual(consulted, 0, "a pointer-quiet line is never written for an ask that would not be sent")
    }

    func testTheDeliveredSpanNamesFirstLastAndTheLargestJump() {
        let tz = TimeZone(identifier: "UTC")!
        let span = [at("10-14 02:00"), at("10-14 02:02"), at("10-14 02:05"), at("10-14 06:40"), at("10-14 06:42")]
        XCTAssertEqual(SleepBacklog.span(span.shuffled(), timeZone: tz), "first=02:00 last=06:42 jump=02:05>06:40")
        XCTAssertEqual(SleepBacklog.span([at("10-14 02:00"), at("10-14 02:05")], timeZone: tz),
                       "first=02:00 last=02:05 jump=-", "a 5 min gap is not a jump")
        XCTAssertEqual(SleepBacklog.span([at("10-14 02:00"), at("10-14 02:07")], timeZone: tz),
                       "first=02:00 last=02:07 jump=02:00>02:07")
        XCTAssertEqual(SleepBacklog.span([], timeZone: tz), "first=- last=- jump=-")
    }

    func testThePendingStateRoundTripsAndExpires() throws {
        let p = BacklogPending(newestEpoch: at("10-14 02:00"), setAt: at("10-14 06:00"))
        XCTAssertEqual(try JSONDecoder().decode(BacklogPending.self, from: JSONEncoder().encode(p)), p)
        XCTAssertFalse(p.isExpired(now: at("10-15 11:59")))
        XCTAssertTrue(p.isExpired(now: at("10-15 12:00")))
        XCTAssertEqual(p.lagMinutes(now: at("10-14 06:00")), 240)
    }
}
