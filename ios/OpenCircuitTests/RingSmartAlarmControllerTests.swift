import XCTest
import OpenCircuitKit
@testable import OpenCircuit

// End-to-end integration tests for `RingAlarmController`'s smart wake window.
// Uses an isolated `UserDefaults` suite (so `AlarmKit` prompts are bypassed),
// `backupNotification: false` (so `UNUserNotificationCenter` is untouched),
// and synthetic future dates so `store(_:oneShot:)`'s `lastHandled` stamp never interferes.

@MainActor
private final class FakeSmartBuzzer: RingAlarmBuzzer {
    var supportsVibration = true
    var lastVibrationBlock: RingAlarmBlock?
    var refusal: RingAlarmBlock?
    private(set) var bursts: [Int] = []

    func vibrateBurst(_ pattern: VibrationPattern, count: Int, spacing: TimeInterval) -> Bool {
        if let refusal {
            lastVibrationBlock = refusal
            return false
        }
        lastVibrationBlock = nil
        bursts.append(count)
        return true
    }
}

@MainActor
final class RingSmartAlarmControllerTests: XCTestCase {
    private let suite = "test.RingSmartAlarmControllerTests"
    private var defaults: UserDefaults!
    private var controller: RingAlarmController!
    private let calendar = Calendar.current

    private lazy var baseDay = calendar.startOfDay(for: Date().addingTimeInterval(2 * 86_400))
    private lazy var noon = at(0, 12, 0)

    private func at(_ dayOffset: Int, _ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
        let day = calendar.date(byAdding: .day, value: dayOffset, to: baseDay)!
        return calendar.date(bySettingHour: hour, minute: minute, second: second, of: day)!
    }

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
        controller = RingAlarmController(defaults: defaults)
        controller.alarm = RingAlarm(
            isEnabled: true,
            hour: 7,
            minute: 0,
            weekdays: [],
            pattern: .notification,
            burstCount: 3,
            burstSpacing: 4,
            backupNotification: false,
            smartWindowMinutes: 30
        )
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func testObservationsOutsideWindowIgnoredAndInsideWindowBuffered() throws {
        let target = at(1, 7, 0)
        let buzzer = FakeSmartBuzzer()

        // Outside the 30-minute window [06:30, 07:00): ignored entirely.
        XCTAssertNil(controller.smartWindowTarget(now: at(1, 6, 0)))
        controller.recordSmartWakeObservation(hr: 70, stepDelta: 12, at: at(1, 6, 0))
        XCTAssertNil(controller.smartSensorSummary)

        // Inside the window with deep-sleep HR and a small twitch (< 5 steps): kept, no trigger.
        XCTAssertEqual(controller.smartWindowTarget(now: at(1, 6, 35)), target)
        controller.recordSmartWakeObservation(hr: 51, stepDelta: 0, at: at(1, 6, 35))
        controller.recordSmartWakeObservation(hr: 52, stepDelta: 2, at: at(1, 6, 40))

        let summary = try XCTUnwrap(controller.smartSensorSummary)
        XCTAssertTrue(summary.contains("HR 52 bpm"), summary)
        XCTAssertTrue(summary.contains("+2 steps"), summary)
        XCTAssertTrue(summary.contains("2 samples"), summary)

        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: at(1, 6, 40))
        XCTAssertEqual(buzzer.bursts, [])
        XCTAssertFalse(controller.isHandled(target))
    }

    func testEarlyFireOnSustainedHeartRateRiseAndIdempotentAfterward() {
        let target = at(1, 7, 0)
        let buzzer = FakeSmartBuzzer()

        // Baseline sample plus a single noisy spike: must not fire yet.
        controller.recordSmartWakeObservation(hr: 52, stepDelta: 0, at: at(1, 6, 35))
        controller.recordSmartWakeObservation(hr: 58, stepDelta: 0, at: at(1, 6, 38))
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: at(1, 6, 38))
        XCTAssertEqual(buzzer.bursts, [])
        XCTAssertFalse(controller.isHandled(target))

        // Second elevated reading >= 60 s later: fires early.
        controller.recordSmartWakeObservation(hr: 59, stepDelta: 0, at: at(1, 6, 40))
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: at(1, 6, 40))
        XCTAssertEqual(buzzer.bursts, [3])
        XCTAssertTrue(controller.isHandled(target))
        XCTAssertTrue(controller.lastOutcome?.contains("heart rate rose") == true, controller.lastOutcome ?? "nil")

        // Repeated evaluations later in the window or at the deadline must not buzz again.
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: at(1, 6, 45))
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: at(1, 7, 1))
        XCTAssertEqual(buzzer.bursts, [3])
    }

    func testEarlyFireOnMotionStirAndIdempotentAfterward() {
        let target = at(1, 7, 0)
        let buzzer = FakeSmartBuzzer()

        // Just below threshold (minMotionStepDelta == 5): stays monitoring.
        controller.recordSmartWakeObservation(hr: nil, stepDelta: 4, at: at(1, 6, 42))
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: at(1, 6, 42))
        XCTAssertEqual(buzzer.bursts, [])

        // At threshold (5 steps): fires early with movement outcome.
        controller.recordSmartWakeObservation(hr: nil, stepDelta: 5, at: at(1, 6, 44))
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: at(1, 6, 44))
        XCTAssertEqual(buzzer.bursts, [3])
        XCTAssertTrue(controller.isHandled(target))
        XCTAssertTrue(controller.lastOutcome?.contains("movement detected") == true, controller.lastOutcome ?? "nil")

        // Idempotent afterward.
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: at(1, 6, 50))
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: at(1, 7, 1))
        XCTAssertEqual(buzzer.bursts, [3])
    }

    func testTransientBlocksStayUnhandledAndRetryUntilClear() {
        let target = at(1, 7, 0)
        let buzzer = FakeSmartBuzzer()

        controller.recordSmartWakeObservation(hr: nil, stepDelta: 5, at: at(1, 6, 45))

        buzzer.refusal = .ringBusy
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: at(1, 6, 45))
        XCTAssertEqual(buzzer.bursts, [])
        XCTAssertFalse(controller.isHandled(target))
        XCTAssertTrue(controller.lastOutcome?.contains("busy syncing") == true, controller.lastOutcome ?? "nil")

        buzzer.refusal = .ringOnCharger
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: at(1, 6, 47))
        XCTAssertEqual(buzzer.bursts, [])
        XCTAssertFalse(controller.isHandled(target))
        XCTAssertTrue(controller.lastOutcome?.contains("charging case") == true, controller.lastOutcome ?? "nil")

        buzzer.refusal = nil
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: at(1, 6, 48))
        XCTAssertEqual(buzzer.bursts, [3])
        XCTAssertTrue(controller.isHandled(target))
        XCTAssertTrue(controller.lastOutcome?.contains("movement detected") == true, controller.lastOutcome ?? "nil")
    }

    func testOneShotSmartAlarmFiresEarlyTurnsOffAndNeverRepeats() {
        let target = at(1, 7, 0)
        let stored = controller.setFromShortcut(hour: 7, minute: 0, weekdays: [], once: true, now: noon)
        XCTAssertEqual(stored.oneShot, target)
        XCTAssertEqual(controller.oneShotOccurrence, target)
        XCTAssertEqual(controller.alarm.smartWindowMinutes, 30)

        let buzzer = FakeSmartBuzzer()
        controller.recordSmartWakeObservation(hr: nil, stepDelta: 5, at: at(1, 6, 45))
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: at(1, 6, 45))

        XCTAssertEqual(buzzer.bursts, [3])
        XCTAssertFalse(controller.alarm.isEnabled)
        XCTAssertNil(controller.oneShotOccurrence)
        XCTAssertTrue(controller.lastOutcome?.contains("movement detected") == true, controller.lastOutcome ?? "nil")

        // Must never fire at deadline or on subsequent days.
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: at(1, 7, 1))
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: at(2, 7, 1))
        XCTAssertEqual(buzzer.bursts, [3])
    }

    func testQuietNightFallsBackToDeadlineBuzz() {
        let target = at(1, 7, 0)
        let buzzer = FakeSmartBuzzer()

        for (minute, hr) in [(32, 51), (38, 52), (45, 51), (52, 52)] {
            let t = at(1, 6, minute)
            controller.recordSmartWakeObservation(hr: hr, stepDelta: 0, at: t)
            controller.evaluate(session: buzzer, deepHRBaseline: 52, now: t)
        }
        XCTAssertEqual(buzzer.bursts, [])
        XCTAssertFalse(controller.isHandled(target))

        // Deadline fallback fires at 07:01.
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: at(1, 7, 1))
        XCTAssertEqual(buzzer.bursts, [3])
        XCTAssertTrue(controller.isHandled(target))
        XCTAssertTrue(controller.lastOutcome?.contains("Buzzed") == true, controller.lastOutcome ?? "nil")
        XCTAssertFalse(controller.lastOutcome?.contains("before your") == true, controller.lastOutcome ?? "nil")

        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: at(1, 7, 5))
        XCTAssertEqual(buzzer.bursts, [3])
    }

    func testEditingAlarmClearsBufferedObservationsForNewWindow() {
        let buzzer = FakeSmartBuzzer()

        // Buffer a wake-triggering observation in the 07:00 window.
        controller.recordSmartWakeObservation(hr: nil, stepDelta: 5, at: at(1, 6, 45))
        XCTAssertTrue(controller.smartSensorSummary?.contains("1 sample") == true)

        // Move the alarm to 08:00 — `store(_:oneShot:)` must clear the in-memory sample buffer.
        var moved = controller.alarm
        moved.hour = 8
        moved.minute = 0
        controller.alarm = moved

        XCTAssertTrue(controller.smartSensorSummary?.contains("0 samples") == true, controller.smartSensorSummary ?? "nil")

        // Entering the new 08:00 window must not fire from the stale 07:00 motion sample.
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: at(1, 7, 35))
        XCTAssertEqual(buzzer.bursts, [])

        controller.recordSmartWakeObservation(hr: 52, stepDelta: 0, at: at(1, 7, 35))
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: at(1, 7, 35))
        XCTAssertEqual(buzzer.bursts, [])
        XCTAssertTrue(controller.smartSensorSummary?.contains("1 sample") == true, controller.smartSensorSummary ?? "nil")
    }

    func testWakeModeBuzzOnlyDoesNotScheduleFollowUpPhoneAlarm() {
        var config = controller.alarm
        config.wakeMode = .buzz
        config.alarmDelayMinutes = 5
        controller.alarm = config

        let buzzer = FakeSmartBuzzer()
        let fireAt = at(1, 6, 45)
        controller.recordSmartWakeObservation(hr: nil, stepDelta: 5, at: fireAt)
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: fireAt)

        XCTAssertEqual(buzzer.bursts, [3])
        XCTAssertNil(controller.pendingPhoneAlarmDate(now: fireAt))
        XCTAssertFalse(controller.lastOutcome?.contains("Phone alarm") == true, controller.lastOutcome ?? "nil")
    }

    func testWakeModeAlarmOnlyFiresWithoutConnectedRing() {
        let target = at(1, 7, 0)
        var config = controller.alarm
        config.wakeMode = .alarm
        controller.alarm = config

        let fireAt = at(1, 6, 45)
        controller.recordSmartWakeObservation(hr: nil, stepDelta: 5, at: fireAt)
        controller.evaluate(session: nil, deepHRBaseline: 52, now: fireAt)

        XCTAssertTrue(controller.isHandled(target))
        XCTAssertNil(controller.pendingPhoneAlarmDate(now: fireAt))
        XCTAssertTrue(controller.lastOutcome?.contains("Phone alarm triggered") == true, controller.lastOutcome ?? "nil")
    }

    func testWakeModeBothDelaysFollowUpAlarmSurvivesOneShotTurnOffAndCancels() {
        var config = controller.alarm
        config.wakeMode = .both
        config.alarmDelayMinutes = 5
        controller.alarm = config
        _ = controller.setFromShortcut(hour: 7, minute: 0, weekdays: [], once: true, now: noon)

        let buzzer = FakeSmartBuzzer()
        let fireAt = at(1, 6, 45)
        controller.recordSmartWakeObservation(hr: nil, stepDelta: 5, at: fireAt)
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: fireAt)

        XCTAssertEqual(buzzer.bursts, [3])
        XCTAssertFalse(controller.alarm.isEnabled)
        XCTAssertEqual(controller.pendingPhoneAlarmDate(now: fireAt), fireAt.addingTimeInterval(300))
        XCTAssertTrue(controller.lastOutcome?.contains("Phone alarm follows in 5 min") == true, controller.lastOutcome ?? "nil")

        controller.cancelPendingPhoneAlarm()
        XCTAssertNil(controller.pendingPhoneAlarmDate(now: fireAt))
    }

    func testRepeatingBothModeRearmsNextDayDeadlineAfterEarlyFireAndCancel() {
        var config = controller.alarm
        config.wakeMode = .both
        config.alarmDelayMinutes = 5
        controller.alarm = config

        let buzzer = FakeSmartBuzzer()
        let fireAt = at(1, 6, 45)
        controller.recordSmartWakeObservation(hr: nil, stepDelta: 5, at: fireAt)
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: fireAt)

        XCTAssertEqual(buzzer.bursts, [3])
        XCTAssertEqual(controller.pendingPhoneAlarmDate(now: fireAt), at(1, 6, 50))
        XCTAssertEqual(controller.scheduledDeadlineAlarmDate(now: fireAt), at(2, 7, 5))

        // Cancelling today's follow-up alarm must keep tomorrow's deadline armed.
        controller.cancelPendingPhoneAlarm()
        XCTAssertNil(controller.pendingPhoneAlarmDate(now: fireAt))
        XCTAssertEqual(controller.scheduledDeadlineAlarmDate(now: fireAt), at(2, 7, 5))
    }

    func testRepeatingBothModeRearmsNextDayDeadlineAfterDeadlineFireAndMissed() {
        var config = controller.alarm
        config.wakeMode = .both
        config.alarmDelayMinutes = 5
        controller.alarm = config

        let buzzer = FakeSmartBuzzer()
        let deadlineFireAt = at(1, 7, 1)
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: deadlineFireAt)

        XCTAssertEqual(buzzer.bursts, [3])
        XCTAssertEqual(controller.pendingPhoneAlarmDate(now: deadlineFireAt), at(1, 7, 5))
        XCTAssertEqual(controller.scheduledDeadlineAlarmDate(now: deadlineFireAt), at(2, 7, 5))

        // Simulate missing Day 2 past the 15-minute grace window: Day 3 must re-arm.
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: at(2, 7, 20))
        XCTAssertEqual(controller.scheduledDeadlineAlarmDate(now: at(2, 7, 20)), at(3, 7, 5))
    }

    func testTestPhoneAlarmSchedulesAndCancelsWithoutTouchingDeadline() {
        var config = controller.alarm
        config.wakeMode = .both
        config.alarmDelayMinutes = 5
        controller.alarm = config

        let expectedDeadline = controller.scheduledDeadlineAlarmDate()
        XCTAssertNotNil(expectedDeadline)

        let now = at(1, 6, 0)
        controller.testPhoneAlarm(delay: 10, now: now)
        XCTAssertEqual(controller.pendingPhoneAlarmDate(now: now), now.addingTimeInterval(10))
        XCTAssertEqual(controller.scheduledDeadlineAlarmDate(), expectedDeadline)

        controller.cancelPendingPhoneAlarm()
        XCTAssertNil(controller.pendingPhoneAlarmDate(now: now))
        XCTAssertEqual(controller.scheduledDeadlineAlarmDate(), expectedDeadline)
    }
}
