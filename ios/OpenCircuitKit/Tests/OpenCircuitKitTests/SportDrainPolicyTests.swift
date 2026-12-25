import XCTest
@testable import OpenCircuitKit

final class SportDrainPolicyTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_797_000_000)
    private func at(_ seconds: TimeInterval) -> Date { now.addingTimeInterval(seconds) }

    private func trace(_ exit: HistoryChannelExitReason?, pages: Int = 0,
                       ackedEmpty: Bool = false) -> HistoryChannelTrace {
        trace(HistoryDrainPlan.sportStep, exit, pages: pages, ackedEmpty: ackedEmpty)
    }

    private func trace(_ step: HistoryDrainPlan.Step, _ exit: HistoryChannelExitReason?,
                       pages: Int = 0, ackedEmpty: Bool = false) -> HistoryChannelTrace {
        var t = HistoryChannelTrace(label: step.label, channel: step.channel)
        t.exitReason = exit
        t.page4DCount = pages
        t.sawEmptyHistorySignal = ackedEmpty
        return t
    }

    // MARK: Background time

    func testAPassNeedsTheWorstCaseEmptyCheck() {
        let need = SportDrainPolicy.minBackgroundSeconds
        XCTAssertTrue(SportDrainPolicy.mayOpenInBackground(secondsRemaining: need, sleepBacklogPending: false))
        XCTAssertFalse(SportDrainPolicy.mayOpenInBackground(secondsRemaining: need - 0.1, sleepBacklogPending: false))
        XCTAssertGreaterThan(need, 13, "a silent ring takes ~1 s of writes plus the 12 s no-page cut")
    }

    func testAPendingNightKeepsTheRingOnItsChannel() {
        XCTAssertFalse(SportDrainPolicy.mayOpenInBackground(secondsRemaining: 600, sleepBacklogPending: true))
    }

    func testALongChannelStopsBeforeIOSEndsTheBackgroundTime() {
        let stop = SportDrainPolicy.stopBackgroundSeconds
        XCTAssertFalse(SportDrainPolicy.mustStop(inBackground: true, secondsRemaining: stop))
        XCTAssertTrue(SportDrainPolicy.mustStop(inBackground: true, secondsRemaining: stop - 0.1))
        XCTAssertFalse(SportDrainPolicy.mustStop(inBackground: false, secondsRemaining: 0), "the app came to the front")
        XCTAssertLessThan(stop, SportDrainPolicy.minBackgroundSeconds)
    }

    // MARK: Emptied

    func testOnlyTheRingsOwnWordCountsAsEmptied() {
        XCTAssertTrue(SportDrainPolicy.emptied([trace(.endMarker)]))
        XCTAssertTrue(SportDrainPolicy.emptied([trace(.endMarker, pages: 4)]))
        XCTAssertTrue(SportDrainPolicy.emptied([trace(.quietAfterPages, ackedEmpty: true)]))
    }

    /// A dropped link, or a ring that hands over one chunk per open, stops after some pages.
    func testPagesThatStopWithoutAnEndMarkerAreNotEmptied() {
        XCTAssertFalse(SportDrainPolicy.emptied([trace(.quietAfterPages, pages: 2)]))
        XCTAssertFalse(SportDrainPolicy.emptied([trace(.quietAfterPages, pages: 2, ackedEmpty: true)]))
    }

    func testASilentCutOrUnopenedChannelIsNotEmptied() {
        for exit in [.quietNoPages, .hardTimeout, .cancelled, .linkUnusable, nil] as [HistoryChannelExitReason?] {
            XCTAssertFalse(SportDrainPolicy.emptied([trace(exit)]), "\(String(describing: exit))")
        }
        XCTAssertFalse(SportDrainPolicy.emptied([]))
        XCTAssertFalse(SportDrainPolicy.emptied([trace(HistoryDrainPlan.sleepStep, .endMarker),
                                                 trace(HistoryDrainPlan.allDayStep, .endMarker)]))
    }

    // MARK: When a pass ends

    private func exit(_ frames: [[UInt8]], tick: Int, quiet: Int, linkUp: Bool = true, background: Bool = true,
                      left: TimeInterval = 20) -> HistoryChannelExitReason? {
        var t = trace(nil)
        for frame in frames { t.note(frame: frame) }
        return SportDrainPolicy.passExit(t, tick: tick, quietTicks: quiet, linkUp: linkUp,
                                         inBackground: background, secondsRemaining: left)
    }
    private let ack: [UInt8] = [0x82, 0x00, 0x00], ackEmpty: [UInt8] = [0x82, 0xff, 0x00, 0x7d]
    private let page: [UInt8] = [0x4d, 0x00], end: [UInt8] = [0x50, 0x00]

    func testAPassEndsOnTheRingsEndMarkerAtOnce() {
        XCTAssertEqual(exit([ack, end], tick: 1, quiet: 1), .endMarker)
        XCTAssertEqual(exit([ack, page, end], tick: 1, quiet: 0, linkUp: false, left: 0), .endMarker)
    }

    func testAPassWaitsForASilentRingThenGivesUp() {
        XCTAssertNil(exit([ack], tick: 11, quiet: 11))
        XCTAssertEqual(exit([ack], tick: 12, quiet: 12), .quietNoPages)
    }

    func testAPassWaitsThreeQuietSecondsAfterPagesOrAnEmptyAck() {
        XCTAssertNil(exit([ack, page], tick: 40, quiet: 2))
        XCTAssertEqual(exit([ack, page], tick: 40, quiet: 3), .quietAfterPages)
        XCTAssertNil(exit([ackEmpty], tick: 2, quiet: 2))
        XCTAssertEqual(exit([ackEmpty], tick: 3, quiet: 3), .quietAfterPages)
    }

    func testAStreamingPassIsBoundedByTheLinkTheBackgroundTimeAndACeiling() {
        XCTAssertEqual(exit([ack, page], tick: 5, quiet: 0, linkUp: false), .linkUnusable)
        XCTAssertEqual(exit([ack, page], tick: 5, quiet: 0, left: 4), .cancelled)
        XCTAssertNil(exit([ack, page], tick: 5, quiet: 0, background: false, left: 4))
        XCTAssertNil(exit([ack, page], tick: 179, quiet: 0))
        XCTAssertEqual(exit([ack, page], tick: 180, quiet: 0), .hardTimeout)
    }

    /// The drain before a pass can end late; that `0x50` says nothing about the sport channel.
    func testAnEndMarkerBeforeThePassesOwnAckIsNotItsOwn() {
        var t = trace(nil)
        t.notePass(frame: end)
        t.notePass(frame: ack)
        XCTAssertEqual(t.endMarkerCount, 0)
        XCTAssertNil(SportDrainPolicy.passExit(t, tick: 2, quietTicks: 2, linkUp: true, inBackground: true, secondsRemaining: 20))
        t.notePass(frame: end)
        XCTAssertEqual(t.endMarkerCount, 1)
    }

    // MARK: The stream a stopped pass leaves behind

    private func channel(_ step: HistoryDrainPlan.Step, _ frames: [[UInt8]] = []) -> HistoryChannelTrace {
        var t = trace(step, nil)
        for frame in frames { t.note(frame: frame) }
        return t
    }
    private func stray(_ frames: [[UInt8]]) -> StraySportStream {
        StraySportStream(pass: channel(HistoryDrainPlan.sportStep, frames), now: now)
    }

    /// A sync took the ring mid-stream: neither the pages nor the end belong to the channel it opened.
    func testAStoppedPassesStreamNeverCountsForTheNextChannel() {
        var s = stray([ack, page])
        let sleep = channel(HistoryDrainPlan.sleepStep)
        XCTAssertTrue(s.claims(frame: page, channel: sleep, now: at(0.3)))
        XCTAssertTrue(s.claims(frame: end, channel: sleep, now: at(0.6)))
        XCTAssertTrue(s.isOver(now: at(0.6)))
        XCTAssertFalse(s.claims(frame: ack, channel: sleep, now: at(0.7)))
        let acked = channel(HistoryDrainPlan.sleepStep, [ack])
        XCTAssertFalse(s.claims(frame: end, channel: acked, now: at(0.9)), "the channel's own end")
    }

    func testTheOpenChannelsOwnFramesAreNeverClaimed() {
        var s = stray([ack, page])
        let acked = channel(HistoryDrainPlan.allDayStep, [ack])
        for frame in [[0x4c, 0], [0x47, 0], ack, ackEmpty, end] as [[UInt8]] {
            XCTAssertFalse(s.claims(frame: frame, channel: acked, now: at(1)), "\(frame)")
        }
        XCTAssertFalse(s.claims(frame: page, channel: channel(HistoryDrainPlan.sportStep, [ack]), now: at(1)))
    }

    /// Stopped in the gap before the ring answered the pass's open: that answer isn't the next channel's.
    func testAnAckOwedToThePassIsClaimedOnce() {
        var s = stray([])
        let sleep = channel(HistoryDrainPlan.sleepStep)
        XCTAssertTrue(s.claims(frame: ackEmpty, channel: sleep, now: at(0.5)))
        XCTAssertFalse(s.claims(frame: ack, channel: sleep, now: at(1)))
    }

    /// The ring took more than three seconds to answer the pass's open: that is not silence yet.
    func testAnUnansweredOpenKeepsTheNextDrainWaitingForTheWholeCap() {
        var s = stray([])
        XCTAssertFalse(s.isOver(now: at(9.9)))
        XCTAssertTrue(s.isOver(now: at(10)))
        XCTAssertTrue(s.claims(frame: ack, channel: nil, now: at(4)))
        XCTAssertFalse(s.isOver(now: at(6.9)))
        XCTAssertTrue(s.isOver(now: at(7)), "answered: three quiet seconds again")
    }

    func testAPassThatHadAlreadyEndedLeavesNothingToWaitFor() {
        XCTAssertTrue(stray([ack, page, end]).isOver(now: now))
        XCTAssertFalse(stray([ack, page]).isOver(now: now))
    }

    func testAStrayStreamIsOverAfterThreeQuietSeconds() {
        var s = stray([ack])
        XCTAssertFalse(s.isOver(now: at(2.9)))
        XCTAssertTrue(s.isOver(now: at(3)))
        XCTAssertTrue(s.isOver(now: at(-86_400)), "a clock moved back doesn't hold a sync")
        _ = s.claims(frame: page, channel: nil, now: at(2.5))
        XCTAssertFalse(s.isOver(now: at(5)))
        XCTAssertTrue(s.isOver(now: at(5.5)))
    }

    /// iOS paused the app mid-stream: the next page still isn't the open channel's, but an end or an
    /// answer after that long is.
    func testAfterAPauseOnlyTheSportPagesAreStillStray() {
        let sleep = channel(HistoryDrainPlan.sleepStep)
        var s = stray([])
        XCTAssertFalse(s.claims(frame: ack, channel: sleep, now: at(600)))
        XCTAssertFalse(s.claims(frame: end, channel: sleep, now: at(600)))
        XCTAssertTrue(s.claims(frame: page, channel: sleep, now: at(600)))
    }

    // MARK: Ledger

    /// With an overflowed event log, the wake 10 minutes later proves the workout is over; the next
    /// hourly drain would be an hour later.
    func testAnUnreadableEventLogAsksOnceMoreAfterNewRecords() {
        var ledger = SportDrainLedger()
        ledger.noteNewRecords(now: now)
        ledger.noteDrain([trace(.endMarker)], activity: .unknown, now: at(2))
        XCTAssertTrue(ledger.owed)
        ledger.noteDrain([trace(.endMarker)], activity: .unknown, now: at(600))
        XCTAssertFalse(ledger.owed)
        XCTAssertTrue(AutomaticWorkoutAnnouncement.isSettled(end: at(-60), activity: .unknown,
                                                             newRecordsAt: ledger.newRecordsAt,
                                                             emptiedAt: ledger.emptiedAt, now: at(600)))
        ledger.noteNewRecords(now: at(700))
        ledger.noteDrain([trace(.endMarker)], activity: .closed, now: at(702))
        XCTAssertFalse(ledger.owed, "a closed session needs no second read")
    }

    /// The ring can hold its records back until its own activity session ends (decision 110).
    func testAnEmptyChannelDuringAnOpenSessionStaysOwed() {
        var ledger = SportDrainLedger()
        ledger.noteDrain([trace(.endMarker)], activity: .open, now: now)
        XCTAssertTrue(ledger.owed)
        XCTAssertEqual(ledger.emptiedAt, now)
        ledger.noteDrain([trace(.endMarker)], activity: .closed, now: at(600))
        XCTAssertFalse(ledger.owed)
    }

    private var vitalsOnly: [HistoryChannelTrace] {
        [trace(HistoryDrainPlan.allDayStep, .endMarker), trace(HistoryDrainPlan.sleepStep, .endMarker)]
    }

    func testABackgroundDrainLeavesTheChannelOwedAndAPassThatEmptiesItClearsThat() {
        var ledger = SportDrainLedger()
        XCTAssertFalse(ledger.wantsPass(afterDrain: true, now: now), "nothing owed before the first drain")
        ledger.noteDrain(vitalsOnly, activity: .closed, now: now)
        XCTAssertTrue(ledger.owed)
        XCTAssertNil(ledger.emptiedAt)
        XCTAssertTrue(ledger.wantsPass(afterDrain: true, now: now))
        ledger.noteDrain([trace(.endMarker)], activity: .closed, now: at(8))
        XCTAssertFalse(ledger.owed)
        XCTAssertEqual(ledger.emptiedAt, at(8))
        XCTAssertFalse(ledger.wantsPass(afterDrain: true, now: at(9)))
        XCTAssertFalse(ledger.wantsPass(afterDrain: false, now: at(9)))
    }

    func testAnUnfinishedPassKeepsTheLastProofAndStaysOwed() {
        var ledger = SportDrainLedger()
        ledger.noteDrain([trace(.endMarker)], activity: .closed, now: now)
        ledger.noteDrain([trace(.quietAfterPages, pages: 3)], activity: .closed, now: at(3600))
        XCTAssertTrue(ledger.owed)
        XCTAssertEqual(ledger.emptiedAt, now)
    }

    func testALaterWakeRetriesAnOwedChannelButNotOnEveryWake() {
        var ledger = SportDrainLedger()
        ledger.noteDrain(vitalsOnly, activity: .closed, now: now)
        XCTAssertTrue(ledger.wantsPass(afterDrain: false, now: now), "skipped after the drain: the next wake tries")
        ledger.notePassStarted(now: now)
        let retry = SportDrainPolicy.retryInterval
        XCTAssertFalse(ledger.wantsPass(afterDrain: false, now: at(retry - 1)))
        XCTAssertTrue(ledger.wantsPass(afterDrain: false, now: at(retry)))
        XCTAssertTrue(ledger.wantsPass(afterDrain: true, now: at(1)), "a new drain always gets its pass")
        XCTAssertTrue(ledger.wantsPass(afterDrain: false, now: at(-86_400)), "a clock moved back doesn't hold it")
    }

    func testTheLedgerSurvivesARelaunch() throws {
        var ledger = SportDrainLedger()
        ledger.noteDrain(vitalsOnly, activity: .closed, now: now)
        ledger.noteNewRecords(now: at(1))
        ledger.notePassStarted(now: at(2))
        _ = ledger.openIsThrottled(drainThrottled: true, now: at(3), interval: 300)
        XCTAssertEqual(try JSONDecoder().decode(SportDrainLedger.self, from: JSONEncoder().encode(ledger)), ledger)
    }

    // MARK: App-open throttle

    func testAnOpenAfterADrainThatLeftWorkoutsSyncsOncePerInterval() {
        var ledger = SportDrainLedger()
        ledger.noteDrain(vitalsOnly, activity: .closed, now: now)
        XCTAssertFalse(ledger.openIsThrottled(drainThrottled: true, now: now, interval: 300))
        XCTAssertTrue(ledger.openIsThrottled(drainThrottled: true, now: at(299), interval: 300),
                      "a flapping ring can't sync on every reconnect")
        XCTAssertFalse(ledger.openIsThrottled(drainThrottled: true, now: at(300), interval: 300))
        XCTAssertFalse(ledger.openIsThrottled(drainThrottled: true, now: at(-86_400), interval: 300))
    }

    func testNothingOwedKeepsTheOpenThrottleAsItWas() {
        var ledger = SportDrainLedger()
        ledger.noteDrain([trace(.endMarker)], activity: .closed, now: now)
        let before = ledger
        XCTAssertTrue(ledger.openIsThrottled(drainThrottled: true, now: now, interval: 300))
        XCTAssertFalse(ledger.openIsThrottled(drainThrottled: false, now: now, interval: 300))
        XCTAssertEqual(ledger, before, "and records nothing")
    }
}

/// A background sync can land mid-workout, and a bout is announced only once.
final class AutomaticWorkoutSettledTests: XCTestCase {

    private let end = Date(timeIntervalSince1970: 1_797_000_000)
    private let settle = AutomaticWorkoutAnnouncement.settle

    /// Times are seconds after the bout's last record as an on-time ring stamps it. `behind`: how slow
    /// the ring's clock runs, so its stamp reads that much earlier.
    private func settled(_ activity: RingActivityDrain.Activity, now: TimeInterval, arrived: TimeInterval? = 8,
                         emptied: TimeInterval?, behind: TimeInterval = 0) -> Bool {
        AutomaticWorkoutAnnouncement.isSettled(
            end: end.addingTimeInterval(-behind), activity: activity,
            newRecordsAt: arrived.map { end.addingTimeInterval($0) },
            emptiedAt: emptied.map { end.addingTimeInterval($0) }, now: end.addingTimeInterval(now))
    }

    func testASyncMidWorkoutIsNotAnnounced() {
        for activity in RingActivityDrain.Activity.allCases {
            XCTAssertFalse(settled(activity, now: 8, emptied: 8), activity.rawValue)
        }
    }

    /// The ring's clock may run up to 15 min slow uncorrected (decision 109).
    func testASlowRingClockDoesNotSettleAWorkoutThatIsStillGoing() {
        for minutes in [5.0, 6, 10, 14] {
            for activity in RingActivityDrain.Activity.allCases {
                XCTAssertFalse(settled(activity, now: 8, emptied: 8, behind: minutes * 60), "\(minutes) \(activity)")
                XCTAssertFalse(settled(activity, now: settle, emptied: 8, behind: minutes * 60), "\(minutes) \(activity)")
            }
            XCTAssertTrue(settled(.closed, now: settle + 8, emptied: 8, behind: minutes * 60))
        }
    }

    /// During its own activity session a ring can answer "empty" while it holds records back (decision 110).
    func testAnOpenSessionIsNeverSettledByAnEmptyChannel() {
        XCTAssertFalse(settled(.open, now: 3600, emptied: 3600))
    }

    func testAnUnreadableEventLogWaitsForALaterEmptyChannel() {
        XCTAssertFalse(settled(.unknown, now: 3600, emptied: 8))
        XCTAssertTrue(settled(.unknown, now: 3600, emptied: 3600))
        XCTAssertFalse(settled(.unknown, now: 3600, emptied: nil))
    }

    func testAClosedSessionIsAnnouncedFiveMinutesAfterItsRecordsArrived() {
        XCTAssertFalse(settled(.closed, now: settle + 7, emptied: 8))
        XCTAssertTrue(settled(.closed, now: settle + 8, emptied: 8))
        XCTAssertTrue(settled(.closed, now: settle, arrived: nil, emptied: nil), "records kept from an older build")
    }

    func testRecordsThatArriveLateRestartTheWait() {
        XCTAssertFalse(settled(.closed, now: 3600 + settle - 1, arrived: 3600, emptied: 3600))
        XCTAssertTrue(settled(.closed, now: 3600 + settle, arrived: 3600, emptied: 3600))
    }
}
