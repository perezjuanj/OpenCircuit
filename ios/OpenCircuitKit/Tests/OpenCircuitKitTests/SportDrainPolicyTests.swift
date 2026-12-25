import XCTest
@testable import OpenCircuitKit

final class SportDrainPolicyTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_797_000_000)

    private func trace(_ step: HistoryDrainPlan.Step, _ exit: HistoryChannelExitReason?) -> HistoryChannelTrace {
        var t = HistoryChannelTrace(label: step.label, channel: step.channel)
        t.exitReason = exit
        return t
    }

    // MARK: Background budget

    func testBackgroundOpenNeedsTheWorstCaseEmptyCheck() {
        let need = SportDrainPolicy.minBackgroundSeconds
        XCTAssertTrue(SportDrainPolicy.mayOpenInBackground(secondsRemaining: need, sleepBacklogPending: false))
        XCTAssertFalse(SportDrainPolicy.mayOpenInBackground(secondsRemaining: need - 0.1, sleepBacklogPending: false))
        XCTAssertGreaterThan(need, 13, "a silent ring takes ~1 s of writes plus the 12 s no-page cut")
    }

    func testAPendingNightKeepsTheRingOnItsChannel() {
        XCTAssertFalse(SportDrainPolicy.mayOpenInBackground(secondsRemaining: 600, sleepBacklogPending: true))
    }

    // MARK: Completed

    func testOnlyAnEmptiedSportChannelCounts() {
        let done: [HistoryChannelExitReason] = [.endMarker, .quietAfterPages]
        let notDone: [HistoryChannelExitReason?] = [.quietNoPages, .hardTimeout, .cancelled, .linkUnusable, nil]
        for e in done { XCTAssertTrue(SportDrainPolicy.completed([trace(HistoryDrainPlan.sportStep, e)]), "\(e)") }
        for e in notDone {
            XCTAssertFalse(SportDrainPolicy.completed([trace(HistoryDrainPlan.sportStep, e)]), "\(String(describing: e))")
        }
    }

    func testAnotherChannelsEndMarkerDoesNotCount() {
        XCTAssertFalse(SportDrainPolicy.completed([]))
        XCTAssertFalse(SportDrainPolicy.completed([trace(HistoryDrainPlan.sleepStep, .endMarker),
                                                   trace(HistoryDrainPlan.allDayStep, .endMarker)]))
    }

    // MARK: App-open throttle

    private func throttled(_ drain: Bool, owed: Bool, lastOwedOpen: TimeInterval? = nil) -> Bool {
        SportDrainPolicy.openIsThrottled(drainThrottled: drain, sportOwed: owed,
                                         lastOwedOpenAt: lastOwedOpen.map { now.addingTimeInterval($0) },
                                         now: now, interval: 300)
    }

    func testAnOpenAfterADrainThatSkippedWorkoutsStillSyncs() {
        XCTAssertFalse(throttled(true, owed: true))
        XCTAssertFalse(throttled(true, owed: true, lastOwedOpen: -300))
    }

    func testNothingOwedKeepsTheThrottleAsItWas() {
        XCTAssertTrue(throttled(true, owed: false))
        XCTAssertFalse(throttled(false, owed: false))
        XCTAssertFalse(throttled(false, owed: true, lastOwedOpen: -10))
    }

    func testARingThatNeverAnswersCannotSyncOnEveryReconnect() {
        XCTAssertTrue(throttled(true, owed: true, lastOwedOpen: -299))
    }

    func testAClockMovedFarBackDoesNotHoldTheOpen() {
        XCTAssertFalse(throttled(true, owed: true, lastOwedOpen: 86_400))
    }
}

/// A background sync can land mid-workout, and a bout is announced only once.
final class AutomaticWorkoutSettledTests: XCTestCase {

    private let end = Date(timeIntervalSince1970: 1_797_000_000)
    private let settle = AutomaticWorkoutAnnouncement.settle

    private func settled(_ activity: RingActivityDrain.Activity, now: TimeInterval, drained: TimeInterval?) -> Bool {
        AutomaticWorkoutAnnouncement.isSettled(end: end, activity: activity,
                                               lastSportDrainAt: drained.map { end.addingTimeInterval($0) },
                                               now: end.addingTimeInterval(now))
    }

    func testASyncMidWorkoutIsNotAnnounced() {
        for activity in RingActivityDrain.Activity.allCases {
            XCTAssertFalse(settled(activity, now: 8, drained: 8), activity.rawValue)
        }
    }

    /// No drain since the mid-workout one: an open session's bout is still growing on the ring.
    func testAnOpenOrUnknownSessionWaitsForALaterDrain() {
        XCTAssertFalse(settled(.open, now: 1800, drained: 8))
        XCTAssertFalse(settled(.unknown, now: 1800, drained: 8))
        XCTAssertTrue(settled(.open, now: 1800, drained: settle))
        XCTAssertTrue(settled(.unknown, now: 1800, drained: settle))
    }

    func testAClosedSessionIsAnnouncedFiveMinutesAfterItsLastRecord() {
        XCTAssertFalse(settled(.closed, now: settle - 1, drained: 8))
        XCTAssertTrue(settled(.closed, now: settle, drained: 8))
        XCTAssertTrue(settled(.closed, now: settle, drained: nil))
    }
}
