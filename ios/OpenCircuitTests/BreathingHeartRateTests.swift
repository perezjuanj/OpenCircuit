import XCTest
@testable import OpenCircuit

/// A device whose Measure runs 90 s, driven by hand. Values are synthetic.
@MainActor
private final class FakeMeasure: BreathingHeartRateDriver {
    var now: TimeInterval = 0
    var endsAt: TimeInterval?
    /// Readings arrive.
    var delivers = true
    var canStart = true
    var canRestart = true
    private(set) var starts = 0
    private(set) var stops = 0

    var measuring: Bool { endsAt.map { now < $0 } ?? false }
    func start() { starts += 1; endsAt = now + 90 }
    func extend() -> Bool {
        guard measuring, delivers else { return false }
        endsAt = now + 90
        return true
    }
    func stop() { stops += 1; endsAt = nil }
}

@MainActor
final class BreathingHeartRateTests: XCTestCase {
    private let epoch = Date(timeIntervalSince1970: 1_789_862_400)
    private func date(_ t: TimeInterval) -> Date { epoch.addingTimeInterval(t) }

    /// Runs `keep` once a second over `range`; returns the seconds with no Measure running after it.
    private func run(_ keeper: BreathingHeartRateKeeper, _ device: FakeMeasure, _ range: ClosedRange<Int>) -> [Int] {
        range.filter { t in
            device.now = TimeInterval(t)
            keeper.keep(device, now: date(device.now))
            return !device.measuring
        }
    }

    func testAMeasureThatWasAlreadyRunningLastsTheWholeSession() {
        let device = FakeMeasure(), keeper = BreathingHeartRateKeeper()
        device.start()   // the one that starts when the app opens
        device.now = 20
        keeper.begin(device, now: date(20))
        XCTAssertEqual(run(keeper, device, 20...320), [], "no gap at 90 s or later")
        XCTAssertEqual(device.starts, 1, "kept going, not started again")
    }

    func testAMeasureTheSessionStartedLastsTheWholeSession() {
        let device = FakeMeasure(), keeper = BreathingHeartRateKeeper()
        keeper.begin(device, now: date(0))
        XCTAssertEqual(run(keeper, device, 0...300), [])
        XCTAssertEqual(device.starts, 1)
    }

    func testItStaysOnForOneMeasureLengthAfterTheSessionAndThenEndsByItself() {
        for openedBefore in [true, false] {
            let device = FakeMeasure(), keeper = BreathingHeartRateKeeper()
            if openedBefore { device.start() }
            keeper.begin(device, now: date(0))
            _ = run(keeper, device, 0...180)
            keeper.end(device)
            device.now = 180 + 89
            XCTAssertTrue(device.measuring)
            device.now = 180 + 90
            XCTAssertFalse(device.measuring)
            XCTAssertEqual(device.stops, 0)
        }
    }

    func testClosingTheEndScreenLaterDoesNotExtendItAgain() {
        let device = FakeMeasure(), keeper = BreathingHeartRateKeeper()
        keeper.begin(device, now: date(0))
        keeper.end(device)
        device.now = 60
        keeper.end(device)                    // Done
        keeper.keep(device, now: date(60))    // and the loop is over
        XCTAssertEqual(device.endsAt, 90)
    }

    func testClosingTheSetupScreenLeavesARunningMeasureAlone() {
        let device = FakeMeasure(), keeper = BreathingHeartRateKeeper()
        device.start()
        device.now = 30
        keeper.end(device)
        XCTAssertEqual(device.endsAt, 90)
        XCTAssertEqual(device.stops, 0)
    }

    func testASilentMeasureIsNotExtendedAndIsStartedAgainOnceItEnds() {
        let device = FakeMeasure(), keeper = BreathingHeartRateKeeper()
        keeper.begin(device, now: date(0))
        device.delivers = false
        _ = run(keeper, device, 0...89)
        XCTAssertEqual(device.starts, 1)
        _ = run(keeper, device, 90...90)
        XCTAssertEqual(device.starts, 2)
    }

    func testASilentMeasureIsStoppedAtTheEndOnlyIfTheSessionStartedIt() {
        let own = FakeMeasure(), keeper = BreathingHeartRateKeeper()
        own.delivers = false
        keeper.begin(own, now: date(0))
        keeper.end(own)
        XCTAssertEqual(own.stops, 1)

        let other = FakeMeasure(), second = BreathingHeartRateKeeper()
        other.delivers = false
        other.start()
        second.begin(other, now: date(0))
        second.end(other)
        XCTAssertEqual(other.stops, 0)
    }

    func testABusyDeviceStartsOnceItIsFreeAndARefusingOneIsNotHammered() {
        let device = FakeMeasure(), keeper = BreathingHeartRateKeeper()
        device.canStart = false
        device.canRestart = false
        keeper.begin(device, now: date(0))
        _ = run(keeper, device, 0...10)
        XCTAssertEqual(device.starts, 0, "a sync or a workout holds the link")
        device.canRestart = true
        _ = run(keeper, device, 11...11)
        XCTAssertEqual(device.starts, 1)
        device.endsAt = nil   // refused
        _ = run(keeper, device, 12...16)
        XCTAssertEqual(device.starts, 1)
        _ = run(keeper, device, 17...17)
        XCTAssertEqual(device.starts, 2)
    }

    func testNoDeviceIsFine() {
        let keeper = BreathingHeartRateKeeper()
        keeper.begin(nil, now: date(0))
        keeper.keep(nil, now: date(1))
        keeper.end(nil)
        XCTAssertFalse(keeper.active)
        XCTAssertNil(VitalMeasureSource().breathingDriver)
    }

    func testTheRingsMeasureIsExtendedOnlyWithASettledRecentReading() {
        let now = date(100)
        XCTAssertTrue(RingSession.heartRateMeasureMayExtend(settled: 62, at: date(98), now: now))
        XCTAssertTrue(RingSession.heartRateMeasureMayExtend(settled: 62, at: date(70), now: now))
        XCTAssertFalse(RingSession.heartRateMeasureMayExtend(settled: 62, at: date(69), now: now), "gone quiet")
        XCTAssertFalse(RingSession.heartRateMeasureMayExtend(settled: nil, at: date(98), now: now), "still warming up")
        XCTAssertFalse(RingSession.heartRateMeasureMayExtend(settled: 62, at: nil, now: now))
    }
}
