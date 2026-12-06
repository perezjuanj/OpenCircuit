import XCTest
@testable import OpenCircuitKit

/// A busy link at the moment the quiet session crosses its cap must not restart the whole quiet
/// wait (decision 111g(b)): the warning follows shortly after the link frees.
@MainActor
final class RingStreamWatchdogBusyAtCapTests: XCTestCase {
    typealias World = RingStreamWatchdogDriverTests.World

    func testABusyLinkAtTheCapWakeFlagsSoonAfterTheLinkFrees() async {
        let w = World()
        w.activityUntil = 20 + 3_600
        w.maxSleeps = 40
        var hooks = w.hooks()
        hooks.linkBusy = { [unowned w] in w.time >= 3_615 && w.time < 3_630 }
        await RingStreamWatchdogDriver(hooks: hooks).run()
        XCTAssertEqual(w.flags.count, 1)
        XCTAssertEqual(w.flags.first ?? -1, 3_631, accuracy: 15)
    }

    func testABusyLinkAtTheRealCapNeverDoublesTheQuietTime() async {
        let w = World()
        let cap = RingEventLog.openSessionCap
        w.activityUntil = cap - 60
        w.maxSleeps = 40
        var hooks = w.hooks()
        hooks.linkBusy = { [unowned w] in w.time >= cap - 70 && w.time < cap - 40 }
        await RingStreamWatchdogDriver(hooks: hooks).run()
        XCTAssertEqual(w.flags.count, 1)
        XCTAssertLessThan(w.flags.first ?? .infinity, cap + 60)
    }

    func testAShortSessionBusyAtItsCapFlagsWithinOneTimeout() async {
        let w = World()
        w.activityUntil = 20 + 60
        w.maxSleeps = 40
        var hooks = w.hooks()
        hooks.linkBusy = { [unowned w] in w.time >= 75 && w.time < 90 }
        await RingStreamWatchdogDriver(hooks: hooks).run()
        XCTAssertEqual(w.flags.count, 1)
        XCTAssertEqual(w.flags.first ?? -1, 91, accuracy: 15)
    }
}
