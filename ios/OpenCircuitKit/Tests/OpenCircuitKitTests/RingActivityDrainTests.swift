import XCTest
@testable import OpenCircuitKit

/// Decision 110 (#441): the activity-session retry's decision, its once-per-marker limit, the session
/// reader, the breadcrumb fields and the foreground boundary read. Every fixture is synthetic: rounded
/// times on a past October day, UTC.
final class RingActivityDrainTests: XCTestCase {

    private let ring = "RING-A"

    /// `"HH:mm"` on 2026-10-14, UTC.
    private func at(_ hhmm: String) -> Date {
        ISO8601DateFormatter().date(from: "2026-10-14T\(hhmm):00Z")!
    }

    private func cursor(_ date: Date) -> UInt32 { UInt32(Int(date.timeIntervalSince1970) - Command.syncEpoch) }
    private func start(_ hhmm: String) -> RingEvent { RingEvent(type: 0x10, value: 0x0f, cursor: cursor(at(hhmm))) }
    private func end(_ hhmm: String) -> RingEvent { RingEvent(type: 0x10, value: 0x0a, cursor: cursor(at(hhmm))) }

    /// A finished all-day round with the given outcome.
    private func allDay(_ outcome: HistoryChannelOutcome, added: Int = 0) -> HistoryChannelTrace {
        var t = HistoryChannelTrace(label: "all-day", channel: Command.syncChannelAllDay, startedAt: at("12:00"))
        switch outcome {
        case .empty: t.sawSyncAck = true; t.endMarkerCount = 1; t.exitReason = .endMarker
        case .complete: t.sawSyncAck = true; t.page4CCount = 2; t.endMarkerCount = 1; t.exitReason = .endMarker
        case .noAck: t.exitReason = .quietNoPages
        default: break
        }
        t.recordsAtEnd = added
        return t
    }

    /// The decision with every input on "retry", one changed per test. `newestEpoch` and `pointerQuiet`
    /// count how often they were asked.
    private var newestAsked = 0
    private var quietAsked = 0

    private func decide(automatic: Bool = true,
                        outcome: HistoryChannelOutcome? = .empty,
                        events: [RingEvent]? = nil,
                        mode: UInt8? = 0x03,
                        ledger: RingActivityRetryLedger = .init(),
                        correction: Int? = nil,
                        background: TimeInterval? = nil,
                        now: String = "12:00",
                        newest: Date? = nil,
                        pointerQuiet: Bool = false) -> RingActivityDrain.Decision {
        let openStart = RingActivityDrain.openSessionStart(events ?? [start("10:00")], now: at(now))
        return RingActivityDrain.decide(
            automatic: automatic, allDayOutcome: outcome, openStart: openStart, descriptorMode: mode,
            correction: correction, isSpent: { ledger.isSpent(ring: self.ring, key: $0, now: self.at(now)) },
            backgroundSecondsRemaining: background, now: at(now),
            newestEpoch: { self.newestAsked += 1; return newest ?? self.at("10:00") },
            pointerQuiet: { self.quietAsked += 1; return pointerQuiet })
    }

    private func key(_ hhmm: String) -> RingActivityDrain.RetryKey {
        .init(id: "start:\(cursor(at(hhmm)))", sessionStart: at(hhmm))
    }
    private var openKey: RingActivityDrain.RetryKey { key("10:00") }
    private let modeKey = RingActivityDrain.RetryKey(id: "mode", sessionStart: nil)

    /// A ledger with `key` spent at `hhmm`.
    private func spentLedger(_ spent: RingActivityDrain.RetryKey, at hhmm: String) -> RingActivityRetryLedger {
        var ledger = RingActivityRetryLedger()
        ledger.noteRetry(ring: ring, key: spent, delivered: false, now: at(hhmm))
        return ledger
    }

    // MARK: 110b rows

    func testAnOpenSessionWithAStaleArchiveRetriesOnceAfterAnEmptyAutomaticAllDay() {
        XCTAssertEqual(decide(), .retry(key: openKey))
        XCTAssertEqual(newestAsked, 1)
        XCTAssertEqual(quietAsked, 1)
    }

    func testNoOpenSessionAndAnIdleDescriptorNeverRetryAndNeverReadTheArchiveOrTheGate() {
        XCTAssertEqual(decide(events: [], mode: 0x02), .skip(.noSession))
        XCTAssertEqual(decide(events: [], mode: 0x03), .skip(.noSession))
        XCTAssertEqual(decide(events: [], mode: nil), .skip(.noSession))
        XCTAssertEqual(newestAsked, 0, "a ring with no session pays for no archive read")
        XCTAssertEqual(quietAsked, 0, "and records no pointer-quiet breadcrumb")
    }

    func testASessionClosedByItsEndMarkerIsClosed() {
        XCTAssertEqual(decide(events: [start("10:00"), end("10:40")]), .skip(.noSession))
    }

    func testASessionPastTheOpenCapIsClosed() {
        // 4 h is `RingEventLog.openSessionCap`; one second short of it is still open.
        XCTAssertEqual(decide(events: [start("08:00")], now: "12:00"), .skip(.noSession))
        let justInside = at("12:00").addingTimeInterval(-RingEventLog.openSessionCap + 60)
        XCTAssertNotNil(RingActivityDrain.openSessionStart(
            [RingEvent(type: 0x10, value: 0x0f, cursor: cursor(justInside))], now: at("12:00")))
    }

    func testAFreshArchiveNeverRetries() {
        XCTAssertEqual(decide(newest: at("11:55")), .skip(.fresh), "5 min old")
        XCTAssertEqual(decide(newest: at("11:50")), .skip(.fresh), "exactly 10 min is not MORE than 10 min")
        XCTAssertEqual(decide(newest: at("11:49")), .retry(key: openKey))
        XCTAssertEqual(quietAsked, 1, "a fresh archive is decided before the gate is asked")
    }

    func testAnEmptyArchiveCountsAsStale() {
        let d = RingActivityDrain.decide(automatic: true, allDayOutcome: .empty,
                                         openStart: start("10:00"), descriptorMode: 0x03, correction: nil,
                                         isSpent: { _ in false }, backgroundSecondsRemaining: nil, now: at("12:00"),
                                         newestEpoch: { nil }, pointerQuiet: { false })
        XCTAssertEqual(d, .retry(key: openKey))
    }

    func testPointerQuietHoldsTheRetry() {
        XCTAssertEqual(decide(pointerQuiet: true), .skip(.pointerQuiet))
    }

    func testANonIdleDescriptorWithNoLedgerSessionRetriesUnderTheSameRule() {
        XCTAssertEqual(decide(events: [], mode: 0x06), .retry(key: modeKey))
        XCTAssertEqual(decide(events: [], mode: 0x06, newest: at("11:58")), .skip(.fresh))
        XCTAssertEqual(decide(events: [], mode: 0x06, pointerQuiet: true), .skip(.pointerQuiet))
        XCTAssertEqual(decide(events: [], mode: 0x06, ledger: spentLedger(modeKey, at: "11:00")), .skip(.spent))
    }

    /// Decision 110g(a): a docked ring (`0x04`) never triggers a retry on its descriptor alone.
    func testAnOnChargerDescriptorWithNoLedgerSessionNeverRetries() {
        XCTAssertEqual(decide(events: [], mode: 0x04), .skip(.noSession))
        XCTAssertFalse(RingActivityDrain.isBusyMode(0x04))
        XCTAssertEqual(newestAsked, 0)
        XCTAssertEqual(quietAsked, 0)
    }

    /// Decision 110g(a): nor does a ring settling after startup (`0x01`).
    func testAStartupSettleDescriptorWithNoLedgerSessionNeverRetries() {
        XCTAssertEqual(decide(events: [], mode: 0x01), .skip(.noSession))
        XCTAssertFalse(RingActivityDrain.isBusyMode(0x01))
        XCTAssertEqual(newestAsked, 0)
        XCTAssertEqual(quietAsked, 0)
    }

    /// An open ledger session still retries whatever the descriptor reads, docked or settling included.
    func testAnOpenLedgerSessionRetriesWhateverTheDescriptorReads() {
        for mode: UInt8? in [nil, 0x01, 0x02, 0x03, 0x04, 0x06] {
            XCTAssertEqual(decide(mode: mode), .retry(key: openKey), "\(String(describing: mode))")
        }
    }

    func testOnlyAnEmptyAckedAllDayQualifies() {
        for outcome: HistoryChannelOutcome? in [nil, .complete, .partial, .ppgOnly, .sportOnly, .noAck, .linkDown, .cancelled] {
            XCTAssertEqual(decide(outcome: outcome), .skip(.notEmpty), "\(String(describing: outcome))")
        }
    }

    func testOnlyAutomaticDrainsRetry() {
        XCTAssertEqual(decide(automatic: false), .skip(.notAutomatic))
    }

    func testTheBackgroundBudgetBoundsTheRetry() {
        XCTAssertEqual(decide(background: RingActivityDrain.minBackgroundSeconds - 1), .skip(.noBudget))
        XCTAssertEqual(decide(background: RingActivityDrain.minBackgroundSeconds), .retry(key: openKey))
        XCTAssertEqual(decide(background: nil), .retry(key: openKey), "the foreground has no window to fit")
    }

    func testTheBudgetCoversTheRetrysWorstEmptyCase() {
        // One ask with no page (6 s) + the open's writes (~1 s) + an empty channel's cut (12 s).
        XCTAssertGreaterThanOrEqual(RingActivityDrain.minBackgroundSeconds, 6 + 1 + 12)
    }

    // MARK: once per marker

    func testASecondEmptyResultEndsItUntilANewStartMarker() {
        var ledger = RingActivityRetryLedger()
        guard case .retry(let first) = decide(ledger: ledger) else { return XCTFail("first retry") }
        ledger.noteRetry(ring: ring, key: first, delivered: false, now: at("12:00"))

        XCTAssertEqual(decide(ledger: ledger), .skip(.spent), "the same marker never retries twice")
        XCTAssertEqual(decide(ledger: ledger, now: "13:00"), .skip(.spent), "nor an hour later")

        // A new `0f` marker is a new session: one retry again.
        XCTAssertEqual(decide(events: [start("10:00"), start("12:30")], ledger: ledger, now: "13:00"),
                       .retry(key: key("12:30")))
    }

    func testADrainThatDeliversReArmsTheRetry() {
        var ledger = spentLedger(openKey, at: "11:00")
        ledger.noteDrain(ring: ring, allDayOutcome: .empty)
        XCTAssertEqual(decide(ledger: ledger), .skip(.spent), "an empty drain re-arms nothing")
        ledger.noteDrain(ring: ring, allDayOutcome: .complete)
        XCTAssertEqual(decide(ledger: ledger), .retry(key: openKey))
    }

    func testARetryThatDeliversLeavesTheRetryArmed() {
        var ledger = spentLedger(openKey, at: "11:00")
        ledger.noteRetry(ring: ring, key: openKey, delivered: true, now: at("11:30"))
        XCTAssertEqual(decide(ledger: ledger), .retry(key: openKey))
    }

    func testTheLimitIsPerRingAndSurvivesASave() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "RingActivityDrainTests"))
        defaults.removePersistentDomain(forName: "RingActivityDrainTests")
        defer { defaults.removePersistentDomain(forName: "RingActivityDrainTests") }
        spentLedger(openKey, at: "11:00").save(defaults)
        let loaded = RingActivityRetryLedger.load(defaults)
        XCTAssertTrue(loaded.isSpent(ring: ring, key: openKey, now: at("12:00")))
        XCTAssertFalse(loaded.isSpent(ring: "RING-B", key: openKey, now: at("12:00")))
    }

    // MARK: 110h(b) the same physical session, whatever shape its key takes

    /// A decision-109 correction move shifts the ledger's markers; the raw-cursor key does not move, so
    /// the session already spent stays spent.
    func testAShiftedLedgerDoesNotReArmTheSameSession() {
        let raw = RingEvent(type: 0x10, value: 0x0f, cursor: cursor(at("10:00")))
        var events = RingActivityEventLedger()
        events.merge(.init(hiddenCount: 0, events: [raw]), ring: ring, now: at("11:00"))
        let before = RingActivityDrain.openSessionStart(events.events[ring] ?? [], now: at("12:00"))
        let keyBefore = RingActivityDrain.retryKey(openStart: before, descriptorMode: 0x03, correction: nil)!
        var retries = RingActivityRetryLedger()
        retries.noteRetry(ring: ring, key: keyBefore, delivered: false, now: at("11:00"))

        // The correction engages at 10 min: every held marker moves 600 s, and so does the base.
        events.shift(ring: ring, by: 600)
        XCTAssertEqual(decide(events: events.events[ring], ledger: retries, correction: 600), .skip(.spent))
        let after = RingActivityDrain.openSessionStart(events.events[ring] ?? [], now: at("12:00"))
        XCTAssertEqual(RingActivityDrain.retryKey(openStart: after, descriptorMode: 0x03, correction: 600)?.id, keyBefore.id)
        XCTAssertNotEqual(after?.cursor, before?.cursor, "the marker itself did move")
    }

    /// An overflow hides the ledger session (`act=unknown`), so a busy descriptor keys `mode`: still the
    /// same session, still spent; and so is the flip back once the log clears.
    func testAnOverflowFlipDoesNotReArmTheSameSession() {
        let spentAsStart = spentLedger(openKey, at: "11:00")
        XCTAssertEqual(decide(events: [], mode: 0x06, ledger: spentAsStart, now: "11:30"), .skip(.spent), "start → mode")
        XCTAssertEqual(decide(ledger: spentAsStart, now: "11:45"), .skip(.spent), "→ start again")

        let spentAsMode = spentLedger(modeKey, at: "11:00")
        XCTAssertEqual(decide(ledger: spentAsMode, now: "11:30"), .skip(.spent),
                       "mode → start: the session began before the mode retry, so that retry was its one")
        XCTAssertEqual(decide(events: [start("11:20")], ledger: spentAsMode, now: "11:30"), .retry(key: key("11:20")),
                       "a session that began after the mode retry is a new one")
    }

    func testASpentKeyAgesOutAfterTheOpenCap() {
        let ledger = spentLedger(modeKey, at: "07:00")
        XCTAssertTrue(ledger.isSpent(ring: ring, key: modeKey, now: at("10:59")))
        XCTAssertFalse(ledger.isSpent(ring: ring, key: modeKey, now: at("11:00")), "4 h after it was spent")
    }

    func testTheSpentSetKeepsSeveralKeysAndStaysBounded() {
        var ledger = RingActivityRetryLedger()
        ledger.noteRetry(ring: ring, key: key("10:00"), delivered: false, now: at("10:10"))
        ledger.noteRetry(ring: ring, key: key("10:30"), delivered: false, now: at("10:40"))
        XCTAssertTrue(ledger.isSpent(ring: ring, key: key("10:00"), now: at("10:50")), "the first is still held")
        XCTAssertTrue(ledger.isSpent(ring: ring, key: key("10:30"), now: at("10:50")))
        for (i, hhmm) in ["11:00", "11:10", "11:20", "11:30", "11:40"].enumerated() {
            ledger.noteRetry(ring: ring, key: key(hhmm), delivered: false, now: at(hhmm).addingTimeInterval(TimeInterval(i)))
        }
        XCTAssertEqual(ledger.spent[ring]?.count, RingActivityRetryLedger.maxPerRing)
    }

    // MARK: 110h(a) the ask only after an all-day open

    /// The channel each plan order opens last decides whether the retry may ask before its open.
    func testTheRetryAsksOnlyWhenTheDrainLastOpenedAllDay() {
        let noon = at("12:00")
        let nightEnd = at("07:00")
        func lastOpened(inBackground: Bool, sport: Bool, now: Date) -> UInt8? {
            HistoryDrainPlan.steps(inBackground: inBackground, allDayOnly: false, sportEnabled: sport,
                                   now: now, nightWindowEnd: nightEnd).last?.channel
        }
        // Background daytime: [all-day, sleep] → the sleep pointer was the last asked: no ask.
        XCTAssertFalse(RingActivityDrain.retryAsks(afterLastOpened: lastOpened(inBackground: true, sport: false, now: noon)))
        // Morning catch-up (within 3 h of the night's end): [sleep, all-day] → ask.
        XCTAssertTrue(RingActivityDrain.retryAsks(afterLastOpened: lastOpened(inBackground: true, sport: false, now: at("08:00"))))
        // Foreground: [sleep, all-day] → ask; with automatic workouts on, sport is last → no ask.
        XCTAssertTrue(RingActivityDrain.retryAsks(afterLastOpened: lastOpened(inBackground: false, sport: false, now: noon)))
        XCTAssertFalse(RingActivityDrain.retryAsks(afterLastOpened: lastOpened(inBackground: false, sport: true, now: noon)))
        XCTAssertFalse(RingActivityDrain.retryAsks(afterLastOpened: Command.syncChannelSleep))
        XCTAssertFalse(RingActivityDrain.retryAsks(afterLastOpened: nil))
    }

    // MARK: the all-day outcome of one drain

    func testTheAllDayOutcomeReadsEveryRoundOfTheDrain() {
        XCTAssertNil(RingActivityDrain.allDayOutcome([]))
        XCTAssertEqual(RingActivityDrain.allDayOutcome([allDay(.empty)]), .empty)
        XCTAssertEqual(RingActivityDrain.allDayOutcome([allDay(.complete, added: 9), allDay(.empty)]), .complete,
                       "a reopened channel whose last round came back empty still delivered")
        let sleep = HistoryChannelTrace(label: "sleep", channel: Command.syncChannelSleep, startedAt: at("12:00"))
        XCTAssertNil(RingActivityDrain.allDayOutcome([sleep]), "the sleep channel's outcome is never read")
        XCTAssertEqual(RingActivityDrain.allDayOutcome([allDay(.noAck)]), .noAck)
    }

    // MARK: 110d breadcrumb fields

    func testTheBreadcrumbFieldsAreShapeWordsOnly() {
        XCTAssertEqual(RingActivityDrain.breadcrumbFields(activity: .open, mode: 0x06), "act=open mode=0x06")
        XCTAssertEqual(RingActivityDrain.breadcrumbFields(activity: .closed, mode: 0x03), "act=closed mode=0x03")
        XCTAssertEqual(RingActivityDrain.breadcrumbFields(activity: .unknown, mode: nil), "act=unknown mode=-")
        XCTAssertEqual(RingActivityDrain.breadcrumbFields(activity: .closed, mode: 0xab), "act=closed mode=0xab")
    }

    func testTheActivityWordReadsThisRingsLedgerAndItsOverflow() {
        var ledger = RingActivityEventLedger()
        XCTAssertEqual(RingActivityDrain.activity(ledger, ring: ring, now: at("12:00")), .closed)
        ledger.merge(.init(hiddenCount: 0, events: [start("11:00")]), ring: ring, now: at("12:00"))
        XCTAssertEqual(RingActivityDrain.activity(ledger, ring: ring, now: at("12:00")), .open)
        XCTAssertEqual(RingActivityDrain.activity(ledger, ring: "RING-B", now: at("12:00")), .closed,
                       "another ring's open session is not this ring's")
        ledger.merge(.init(hiddenCount: 4, events: [start("11:00")]), ring: ring, now: at("12:00"))
        XCTAssertEqual(RingActivityDrain.activity(ledger, ring: ring, now: at("12:00")), .unknown)
    }

    func testAStartAfterAStartIsTheOpenOne() {
        XCTAssertEqual(RingActivityDrain.openSessionStart([start("10:00"), start("11:00")], now: at("12:00")), start("11:00"))
        XCTAssertNil(RingActivityDrain.openSessionStart([end("11:00")], now: at("12:00")), "an end alone opens nothing")
        XCTAssertNil(RingActivityDrain.openSessionStart([start("12:30")], now: at("12:00")), "nor a start in the future")
        XCTAssertNil(RingActivityDrain.openSessionStart([RingEvent(type: 0x10, value: 0x07, cursor: cursor(at("11:00")))],
                                                        now: at("12:00")), "nor the overnight 07 marker")
    }

    // MARK: 110c the foreground boundary read

    func testTheNextRollIsTheRingsQuarterHourInPhoneTime() {
        XCTAssertEqual(RingActivityDrain.nextQuarterRoll(after: at("12:07"), correction: nil), at("12:15"))
        XCTAssertEqual(RingActivityDrain.nextQuarterRoll(after: at("12:15"), correction: nil), at("12:30"))
        // A ring 5 min behind (corrected = raw + 300) reads 12:02 at 12:07 and rolls at its 12:15 = 12:20 phone.
        XCTAssertEqual(RingActivityDrain.nextQuarterRoll(after: at("12:07"), correction: 300), at("12:20"))
    }

    private func due(now: Date, last: Date?, open: Bool = true, foreground: Bool = true,
                     inSleepWindow: Bool = false, idle: Bool = true) -> Bool {
        RingActivityDrain.boundaryReadDue(now: now, nextRoll: at("12:15"), lastDescriptorAt: last,
                                          sessionOpen: open, foreground: foreground,
                                          inSleepWindow: inSleepWindow, linkIdle: idle)
    }

    func testTheBoundaryReadGoesOutOnlyInTheLastMinuteWithNoReadInIt() {
        let check = at("12:15").addingTimeInterval(-RingActivityDrain.boundaryCheckBefore)
        XCTAssertTrue(due(now: check, last: at("12:12")), "last read 3 min before the roll")
        XCTAssertTrue(due(now: check, last: nil))
        XCTAssertFalse(due(now: check, last: at("12:14").addingTimeInterval(30)), "a read already inside the window")
        XCTAssertFalse(due(now: at("12:13"), last: at("12:10")), "too early: two minutes out")
        XCTAssertFalse(due(now: at("12:15"), last: at("12:10")), "the roll itself is too late")
    }

    func testTheBoundaryReadIsForegroundDaytimeIdleAndSessionOnly() {
        let check = at("12:15").addingTimeInterval(-RingActivityDrain.boundaryCheckBefore)
        XCTAssertFalse(due(now: check, last: at("12:10"), open: false))
        XCTAssertFalse(due(now: check, last: at("12:10"), foreground: false), "background: nothing is added")
        XCTAssertFalse(due(now: check, last: at("12:10"), inSleepWindow: true))
        XCTAssertFalse(due(now: check, last: at("12:10"), idle: false))
    }

    func testTheBoundaryLoopLooksFortySecondsBeforeEachRoll() {
        let before = at("12:15").addingTimeInterval(-RingActivityDrain.boundaryCheckBefore)
        XCTAssertEqual(RingActivityDrain.nextBoundaryCheck(after: at("12:07"), correction: nil), before)
        XCTAssertEqual(RingActivityDrain.nextBoundaryCheck(after: before, correction: nil),
                       before.addingTimeInterval(RingActivityDrain.quarter))
    }
}
