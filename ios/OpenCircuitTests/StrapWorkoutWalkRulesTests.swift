import UserNotifications
import XCTest
import OpenCircuitKit
import ZeppKit
@testable import OpenCircuit

// Decision 125's pure rules (#226): the walk's budget after a background run's flush, the owed walk and
// the activation throttle it lifts, the announcement re-ask and the notification permission rule. Every
// time is synthetic.

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }
private let timelineA = SyncDeviceID.timeline(for: .zeppOS(model: "Helio Strap"), identityID: "5B1E4C2A-0000-4000-8000-000000125A01")
private let timelineB = SyncDeviceID.timeline(for: .zeppOS(model: "Helio Strap"), identityID: "5B1E4C2A-0000-4000-8000-000000125A02")

@MainActor
final class StrapWorkoutWalkRulesTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUp() {
        super.setUp()
        suite = "strap-walk-rules-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    // MARK: 125b: budget

    func testTheDeadlineIsTheRunsOwnTimeoutFromItsStart() {
        XCTAssertEqual(StrapWorkoutWalkBudget.deadline(runStart: t0, timeout: 28), at(28))
        XCTAssertEqual(StrapWorkoutWalkBudget.deadline(runStart: t0, timeout: 150), at(150))
        XCTAssertEqual(StrapWorkoutWalkBudget.deadline(runStart: t0, timeout: -3), t0, "never before the start")
    }

    func testTheWalkStartsOnlyWithTheMinimumLeftAndStopsAtTheDeadline() {
        let deadline = at(28)
        XCTAssertEqual(StrapWorkoutWalkBudget.minimumToStart, 5)
        XCTAssertTrue(StrapWorkoutWalkBudget.mayStart(now: at(23), deadline: deadline), "exactly the minimum left")
        XCTAssertFalse(StrapWorkoutWalkBudget.mayStart(now: at(23.5), deadline: deadline))
        XCTAssertFalse(StrapWorkoutWalkBudget.mayStart(now: at(30), deadline: deadline))
        XCTAssertFalse(StrapWorkoutWalkBudget.mustStop(now: at(27.9), deadline: deadline))
        XCTAssertTrue(StrapWorkoutWalkBudget.mustStop(now: at(28), deadline: deadline))
    }

    // MARK: 125d: the owed walk

    func testTheOwedMarkIsPerStrapAndPersisted() {
        let owed = StrapWorkoutWalkOwed(defaults)
        XCTAssertFalse(owed.isOwed(timelineA))
        owed.mark(timelineA, now: t0)
        XCTAssertTrue(StrapWorkoutWalkOwed(defaults).isOwed(timelineA), "a fresh reader (a relaunch) sees it")
        XCTAssertFalse(owed.isOwed(timelineB))
        owed.recordLift(timelineA, now: at(10))
        owed.clear(timelineA)
        XCTAssertFalse(owed.isOwed(timelineA))
        XCTAssertEqual(owed.lastLift(timelineA), at(10), "the lift time outlives the mark (once per interval)")
    }

    func testOnlyAFinishedWalkClearsTheMark() {
        XCTAssertTrue(StrapWorkoutWalkOwed.clears(after: .noMoreRecords))
        XCTAssertTrue(StrapWorkoutWalkOwed.clears(after: .reachedNow))
        XCTAssertTrue(StrapWorkoutWalkOwed.clears(after: .refused))
        XCTAssertTrue(StrapWorkoutWalkOwed.clears(after: .storeFailed))
        XCTAssertFalse(StrapWorkoutWalkOwed.clears(after: .stopped), "a stopped walk still owes the rest")
        XCTAssertFalse(StrapWorkoutWalkOwed.clears(after: .cap), "forty records read, more on the strap")
    }

    func testAnOwedWalkLiftsTheThrottleAtMostOncePerInterval() {
        XCTAssertFalse(StrapWalkOwedThrottle.lifts(owed: false, lastLift: nil, now: t0), "nothing owed lifts nothing")
        XCTAssertTrue(StrapWalkOwedThrottle.lifts(owed: true, lastLift: nil, now: t0))
        XCTAssertFalse(StrapWalkOwedThrottle.lifts(owed: true, lastLift: at(-299), now: t0))
        XCTAssertTrue(StrapWalkOwedThrottle.lifts(owed: true, lastLift: at(-300), now: t0))
        XCTAssertTrue(StrapWalkOwedThrottle.lifts(owed: true, lastLift: at(60), now: t0), "a clock that went back")
    }

    func testTheActivationThrottleIsLiftedByAnOwedWalkOnceAndThenHolds() {
        var gate = HelioActivationSync()
        // Not throttled: a plain sync, no lift spent.
        XCTAssertEqual(gate.decide(phase: .ready, syncing: false, finding: false, liveHeartRate: false,
                                   lastCompletedSync: at(-600), now: t0, walkOwed: true), .sync(liftedForOwedWalk: false))
        // Throttled (a background sync completed a minute ago) and nothing owed: skipped, as before.
        var plain = HelioActivationSync()
        XCTAssertEqual(plain.decide(phase: .ready, syncing: false, finding: false, liveHeartRate: false,
                                    lastCompletedSync: at(-60), now: t0), .skip)
        XCTAssertFalse(plain.shouldSync(phase: .ready, syncing: false, finding: false, liveHeartRate: false,
                                        lastCompletedSync: at(-60), now: t0))
        // Throttled and owed: lifted.
        var owedGate = HelioActivationSync()
        XCTAssertEqual(owedGate.decide(phase: .ready, syncing: false, finding: false, liveHeartRate: false,
                                       lastCompletedSync: at(-60), now: t0, walkOwed: true, lastOwedLift: nil),
                       .sync(liftedForOwedWalk: true))
        // The next open inside the interval, still owed, with that lift recorded: held.
        var next = HelioActivationSync()
        XCTAssertEqual(next.decide(phase: .ready, syncing: false, finding: false, liveHeartRate: false,
                                   lastCompletedSync: at(-60), now: at(120), walkOwed: true, lastOwedLift: t0), .skip)
        // Never past the other guards.
        XCTAssertEqual(next.decide(phase: .ready, syncing: true, finding: false, liveHeartRate: false,
                                   lastCompletedSync: nil, now: at(900), walkOwed: true), .skip)
        XCTAssertEqual(next.decide(phase: .ready, syncing: false, finding: false, liveHeartRate: false,
                                   lastCompletedSync: at(890), now: at(900), workoutHoldsStrap: true, walkOwed: true), .skip)
    }

    // MARK: 125e, 125f

    private func item(start: Date, minutes: Int = 30) throws -> StrapDetectedWorkout {
        let summary = ZeppWorkoutSummary(start: start, durationSeconds: minutes * 60, kilocalories: 120,
                                         averageHeartRate: 120, maximumHeartRate: 150, minimumHeartRate: 90,
                                         sportCode: 0xdf, raw2_13: 1)
        return StrapDetectedWorkout(ZeppWorkoutRecord(summary: summary, heartRate: []), timeline: timelineA)
    }

    func testAReaskIsOwedOnlyForAKeptRecordStillDueItsNotification() throws {
        let fresh = try item(start: at(-3600))   // ended 30 min ago
        XCTAssertTrue(StrapAnnouncementReaskRule.isOwed(items: [fresh], announced: [], now: t0))
        XCTAssertFalse(StrapAnnouncementReaskRule.isOwed(items: [fresh], announced: [fresh.start], now: t0), "never twice")
        XCTAssertFalse(StrapAnnouncementReaskRule.isOwed(items: [], announced: [], now: t0))
        let old = try item(start: at(-26 * 3600))   // ended 25.5 h ago
        XCTAssertFalse(StrapAnnouncementReaskRule.isOwed(items: [old], announced: [], now: t0), "never after 24 h")
    }

    func testABackgroundDetectionNeverAsksForPermission() {
        XCTAssertEqual(StrapAnnouncementPermission.action(status: .notDetermined, appIsActive: false), .retryLater)
        XCTAssertEqual(StrapAnnouncementPermission.action(status: .notDetermined, appIsActive: true), .askThenPost)
        XCTAssertEqual(StrapAnnouncementPermission.action(status: .authorized, appIsActive: false), .post)
        XCTAssertEqual(StrapAnnouncementPermission.action(status: .provisional, appIsActive: false), .post)
        XCTAssertEqual(StrapAnnouncementPermission.action(status: .denied, appIsActive: true), .settledWithoutPosting)
    }

    // MARK: 125d: SyncStateReset keeps the owed walk

    func testTheSyncStateResetKeepsTheOwedWalk() {
        StrapWorkoutWalkOwed(defaults).mark(timelineA, now: t0)
        XCTAssertFalse(SyncStateReset.clearedKeys.contains(StrapWorkoutWalkOwed.key))
        XCTAssertFalse(SyncStateReset.staleOnlyKeys.contains(StrapWorkoutWalkOwed.key))
        let reset = SyncStateReset(defaults: defaults, syncRunning: { false }, workoutRunning: { false },
                                   clearStrapBusyLatch: {})
        XCTAssertEqual(reset.run(), .done)
        XCTAssertTrue(StrapWorkoutWalkOwed(defaults).isOwed(timelineA))
    }
}
