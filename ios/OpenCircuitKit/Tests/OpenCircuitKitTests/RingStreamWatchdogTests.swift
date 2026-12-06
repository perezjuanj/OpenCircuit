import XCTest
@testable import OpenCircuitKit

/// Decision 111 (#442): a quiet ring is probed once before it is called "not streaming", and a ring
/// with its own activity session open is quiet, not broken. Every fixture is synthetic.
final class RingStreamWatchdogTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: TimeInterval(Command.syncEpoch) + 400_000_000)
    private let ring = "ring-a"

    private func verdict(frame: Bool = false, probe: Bool = false, t: TimeInterval, activity: Bool = false)
        -> RingStreamWatchdog.Verdict {
        RingStreamWatchdog.verdict(dataFrameSeen: frame, probeSent: probe, sinceSubscribe: t, activityOpen: activity)
    }

    private func cursor(minutesAgo: Double) -> UInt32 {
        UInt32(now.addingTimeInterval(-minutesAgo * 60).timeIntervalSince(Date(timeIntervalSince1970: TimeInterval(Command.syncEpoch))))
    }

    private func marker(_ value: UInt8, minutesAgo: Double) -> RingEvent {
        RingEvent(type: RingEventLog.activityType, value: value, cursor: cursor(minutesAgo: minutesAgo))
    }

    private func ledger(_ events: [RingEvent], ring: String? = nil) -> RingActivityEventLedger {
        RingActivityEventLedger(events: [ring ?? self.ring: events])
    }

    // MARK: - The verdict table

    func testADataFrameInTheFirstWindowIsStreamingWithNoProbe() {
        XCTAssertEqual(verdict(frame: true, t: 3), .streaming)
        XCTAssertEqual(verdict(frame: true, t: 10), .streaming)
        XCTAssertEqual(verdict(frame: true, t: 60, activity: true), .streaming)
    }

    func testBeforeTheFirstTimeoutTheWaitIsQuiet() {
        XCTAssertEqual(verdict(t: 0), .streaming)
        XCTAssertEqual(verdict(t: 9.9), .streaming)
    }

    func testTheFirstTimeoutWithoutADataFrameProbes() {
        XCTAssertEqual(verdict(t: 10), .probe)
        XCTAssertEqual(verdict(t: 14), .probe)
    }

    func testAnOpenActivitySessionStillProbesOnce() {
        XCTAssertEqual(verdict(t: 10, activity: true), .probe)
    }

    func testAProbeInFlightIsStillWaitingUntilTheSecondTimeout() {
        XCTAssertEqual(verdict(probe: true, t: 10), .streaming)
        XCTAssertEqual(verdict(probe: true, t: 19.9), .streaming)
    }

    func testSilenceThroughTheProbeWindowIsNotStreaming() {
        XCTAssertEqual(verdict(probe: true, t: 20), .notStreaming)
        XCTAssertEqual(verdict(probe: true, t: 45), .notStreaming)
    }

    func testSilenceThroughTheProbeWindowWithAnOpenActivitySessionIsActivityQuiet() {
        XCTAssertEqual(verdict(probe: true, t: 20, activity: true), .activityQuiet)
    }

    func testALateTimerStillProbesBeforeItFlags() {
        // The timer woke after the second timeout without ever probing (a suspended app): one probe
        // goes out first, the flag waits.
        XCTAssertEqual(verdict(probe: false, t: 40), .probe)
    }

    func testTheBreadcrumbIsTheOutcomeWordOnly() {
        XCTAssertEqual(RingStreamWatchdog.breadcrumb(.probeAnswered), "probe-answered")
        XCTAssertEqual(RingStreamWatchdog.breadcrumb(.stillSilent), "still-silent")
        XCTAssertEqual(RingStreamWatchdog.breadcrumb(.suppressedActivity), "suppressed-activity")
        XCTAssertEqual(RingStreamWatchdog.breadcrumbSource, "stream-watchdog")
    }

    // MARK: - The ledger question

    func testAStartWithNoEndInsideTheCapIsOpenForThatRing() {
        let l = ledger([marker(RingEventLog.activityStart, minutesAgo: 25)])
        XCTAssertTrue(RingStreamWatchdog.activitySessionOpen(ledger: l, ring: ring, now: now))
    }

    func testASessionOpenForADifferentRingDoesNotSuppress() {
        let l = ledger([marker(RingEventLog.activityStart, minutesAgo: 25)], ring: "ring-b")
        XCTAssertFalse(RingStreamWatchdog.activitySessionOpen(ledger: l, ring: ring, now: now))
    }

    func testASessionPastTheOpenSessionCapDoesNotSuppress() {
        let past = (RingEventLog.openSessionCap / 60) + 5
        let l = ledger([marker(RingEventLog.activityStart, minutesAgo: past)])
        XCTAssertFalse(RingStreamWatchdog.activitySessionOpen(ledger: l, ring: ring, now: now))
        let inside = (RingEventLog.openSessionCap / 60) - 5
        XCTAssertTrue(RingStreamWatchdog.activitySessionOpen(
            ledger: ledger([marker(RingEventLog.activityStart, minutesAgo: inside)]), ring: ring, now: now))
    }

    func testAClosedSessionDoesNotSuppress() {
        let l = ledger([marker(RingEventLog.activityStart, minutesAgo: 40), marker(RingEventLog.activityEnd, minutesAgo: 20)])
        XCTAssertFalse(RingStreamWatchdog.activitySessionOpen(ledger: l, ring: ring, now: now))
    }

    func testANewSessionAfterAClosedOneIsOpen() {
        let l = ledger([marker(RingEventLog.activityStart, minutesAgo: 90), marker(RingEventLog.activityEnd, minutesAgo: 60),
                        marker(RingEventLog.activityStart, minutesAgo: 10)])
        XCTAssertTrue(RingStreamWatchdog.activitySessionOpen(ledger: l, ring: ring, now: now))
    }

    func testNoMarkersAndNonActivityMarkersAreNotOpen() {
        XCTAssertFalse(RingStreamWatchdog.activitySessionOpen(ledger: .init(), ring: ring, now: now))
        let other = RingEvent(type: 0x17, value: RingEventLog.activityStart, cursor: cursor(minutesAgo: 5))
        XCTAssertFalse(RingStreamWatchdog.activitySessionOpen(ledger: ledger([other]), ring: ring, now: now))
    }

    func testAStartInTheFutureIsNotOpen() {
        let l = ledger([marker(RingEventLog.activityStart, minutesAgo: -30)])
        XCTAssertFalse(RingStreamWatchdog.activitySessionOpen(ledger: l, ring: ring, now: now))
    }

    func testTheRemainingTimeOfAnOpenSessionIsWhatIsLeftOfTheCap() {
        let l = ledger([marker(RingEventLog.activityStart, minutesAgo: 60)])
        let left = RingStreamWatchdog.activitySessionRemaining(ledger: l, ring: ring, now: now)
        XCTAssertEqual(left ?? -1, RingEventLog.openSessionCap - 3_600, accuracy: 1)
        XCTAssertNil(RingStreamWatchdog.activitySessionRemaining(ledger: .init(), ring: ring, now: now))
        XCTAssertNil(RingStreamWatchdog.activitySessionRemaining(ledger: l, ring: "ring-b", now: now))
    }
}
