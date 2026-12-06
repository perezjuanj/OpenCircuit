import XCTest
@testable import OpenCircuitKit

/// Decision 111g: the watchdog's wake sequence, run against a fake clock. The driver, not the app,
/// owns the order of waits, the one probe, the flag and the breadcrumb.
@MainActor
final class RingStreamWatchdogDriverTests: XCTestCase {

    /// A virtual link: `sleep` advances the clock and then lets the scenario change the world.
    final class World {
        var time: TimeInterval = 0
        var subscribed = true
        var frameAt: TimeInterval?          // a data frame lands once the clock reaches this
        var busyUntil: TimeInterval = 0     // another owner holds the link until this time
        var activityUntil: TimeInterval = 0 // an open session of the ring that ends (by cap) at this time
        var maxSleeps = 12                  // the fake "cancels" the task after this many waits
        var sleeps: [TimeInterval] = []
        var probes: [TimeInterval] = []
        var flags: [TimeInterval] = []
        var quiets: [TimeInterval] = []
        var records: [RingStreamWatchdog.Outcome] = []
        var dataFrameSeen: Bool { frameAt.map { time >= $0 } ?? false }

        func hooks() -> RingStreamWatchdogDriver.Hooks {
            .init(sleep: { [unowned self] s in
                      sleeps.append(s)
                      guard sleeps.count <= maxSleeps else { return false }
                      time += s
                      return true
                  },
                  now: { [unowned self] in time },
                  subscribed: { [unowned self] in subscribed },
                  dataFrameSeen: { [unowned self] in dataFrameSeen },
                  linkBusy: { [unowned self] in time < busyUntil },
                  activityRemaining: { [unowned self] in time < activityUntil ? activityUntil - time : nil },
                  sendProbe: { [unowned self] in probes.append(time) },
                  setNotStreaming: { [unowned self] in flags.append(time) },
                  setActivityQuiet: { [unowned self] in quiets.append(time) },
                  record: { [unowned self] o in records.append(o) })
        }
    }

    private func driver(_ w: World) -> RingStreamWatchdogDriver { .init(hooks: w.hooks()) }

    func testASilentRingProbesAtTenSecondsAndIsFlaggedAtTwenty() async {
        let w = World()
        await driver(w).run()
        XCTAssertEqual(w.probes, [10])
        XCTAssertEqual(w.flags, [20])
        XCTAssertEqual(w.records, [.stillSilent])
        XCTAssertTrue(w.quiets.isEmpty)
    }

    func testADataFrameInTheFirstWindowMeansNoProbeAndNoBreadcrumb() async {
        let w = World()
        w.frameAt = 4
        await driver(w).run()
        XCTAssertTrue(w.probes.isEmpty)
        XCTAssertTrue(w.flags.isEmpty)
        XCTAssertTrue(w.records.isEmpty)
    }

    func testADataFrameAfterTheProbeEndsTheWatchWithProbeAnswered() async {
        let w = World()
        w.frameAt = 14
        await driver(w).run()
        XCTAssertEqual(w.probes, [10])
        XCTAssertTrue(w.flags.isEmpty)
        XCTAssertEqual(w.records, [.probeAnswered])
        XCTAssertEqual(w.sleeps.count, 2, "it stopped at the wake that saw the frame")
    }

    func testTheAppReportingADataFrameDirectlyAlsoRecordsProbeAnsweredOnce() async {
        let w = World()
        w.maxSleeps = 1                    // the task is cancelled right after the probe
        let d = driver(w)
        await d.run()
        XCTAssertEqual(w.probes, [10])
        d.noteDataFrame()
        d.noteDataFrame()
        XCTAssertEqual(w.records, [.probeAnswered])
    }

    func testADataFrameWithoutAProbeRecordsNothing() {
        let w = World()
        let d = driver(w)
        d.noteDataFrame()
        XCTAssertTrue(w.records.isEmpty)
    }

    func testAStreamingVerdictMidWindowKeepsWaitingInsteadOfStopping() async {
        // A re-subscribe on a connection that already probed: at 10 s the verdict is `.streaming`
        // (probe out, second window still running). The loop waits again and flags at 20 s.
        let w = World()
        w.maxSleeps = 1
        let d = driver(w)
        await d.run()                      // first subscription: probe, then cancelled
        XCTAssertEqual(w.probes, [10])
        w.maxSleeps = 13
        w.sleeps = []
        w.time = 0
        await d.run()                      // re-subscribe, same connection
        XCTAssertEqual(w.probes, [10], "still one probe for the connection")
        XCTAssertEqual(w.flags, [20])
        XCTAssertEqual(w.records, [.stillSilent])
    }

    func testExactlyOneProbePerConnectionAcrossResubscribes() async {
        let w = World()
        w.maxSleeps = 1
        let d = driver(w)
        for _ in 0..<3 {
            w.sleeps = []
            w.time = 0
            await d.run()
        }
        XCTAssertEqual(w.probes.count, 1)
        XCTAssertTrue(d.probeSent)
    }

    func testAnEndedSubscriptionStopsTheWatchWithNoEffect() async {
        let w = World()
        w.subscribed = false
        await driver(w).run()
        XCTAssertTrue(w.probes.isEmpty && w.flags.isEmpty && w.records.isEmpty)
    }

    // MARK: 111g(b): quiet is not a latch

    func testAnOpenSessionIsQuietThenFlaggedWhenItCrossesItsCap() async {
        let w = World()
        w.activityUntil = 20 + 3_600        // the session crosses the cap an hour after the flag point
        await driver(w).run()
        XCTAssertEqual(w.probes, [10])
        XCTAssertEqual(w.quiets, [20])
        XCTAssertEqual(w.sleeps.suffix(1), [3_601], "one timer: the remaining cap plus a second")
        XCTAssertEqual(w.flags, [3_621], "recomputed once the session crossed the cap")
        XCTAssertEqual(w.records, [.suppressedActivity, .stillSilent])
    }

    func testADataFrameWhileQuietEndsItWithoutAFlag() async {
        let w = World()
        w.activityUntil = 20 + 3_600
        w.frameAt = 1_000
        await driver(w).run()
        XCTAssertEqual(w.quiets, [20])
        XCTAssertTrue(w.flags.isEmpty)
        XCTAssertEqual(w.records, [.suppressedActivity], "the probe-answered line is not added after another outcome")
    }

    func testANewSessionAtTheCapKeepsItQuietAndBreadcrumbsOnce() async {
        let w = World()
        w.activityUntil = 20 + 3_600
        // The session is replaced by a fresh one just as the first crosses its cap.
        var swapped = false
        var hooks = w.hooks()
        let base = hooks.activityRemaining
        hooks.activityRemaining = { [unowned w] in
            if w.time >= 3_620, !swapped { swapped = true; w.activityUntil = w.time + 100 }
            return base()
        }
        await RingStreamWatchdogDriver(hooks: hooks).run()
        XCTAssertEqual(w.quiets, [20], "setActivityQuiet once")
        XCTAssertEqual(w.records.filter { $0 == .suppressedActivity }.count, 1)
        XCTAssertEqual(w.flags, [3_722], "the replacement session's own cap, then the flag")
    }

    // MARK: 111g(c): a busy link

    func testABusyLinkGetsNeitherAProbeNorAFlagAndTheProbeFollowsOnceItIsFree() async {
        let w = World()
        w.busyUntil = 25
        await driver(w).run()
        XCTAssertEqual(w.probes, [30], "skipped at 10 and 20 while another owner held the link")
        XCTAssertEqual(w.flags, [40])
        XCTAssertEqual(w.records, [.stillSilent])
    }

    func testALinkThatBecomesBusyAfterTheProbeHoldsTheFlagBack() async {
        let w = World()
        w.busyUntil = 55                    // busy from the start; frees after the 50 s wake
        await driver(w).run()
        XCTAssertEqual(w.probes, [60])
        XCTAssertEqual(w.flags, [70])
    }

    func testABusyLinkThatDeliversDataNeverFlags() async {
        let w = World()
        w.busyUntil = 1_000
        w.frameAt = 35
        await driver(w).run()
        XCTAssertTrue(w.probes.isEmpty && w.flags.isEmpty)
        XCTAssertTrue(w.records.isEmpty)
    }
}
