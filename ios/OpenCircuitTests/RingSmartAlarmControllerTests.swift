import XCTest
import UserNotifications
import OpenCircuitKit
@testable import OpenCircuit

// End-to-end integration tests for `RingAlarmController`'s smart wake window and AlarmKit lifecycle.
// Uses an isolated `UserDefaults` suite and injectable `FakeSystemAlarmScheduler` so no OS prompts
// are triggered, and synthetic future dates so `store(_:oneShot:)`'s `lastHandled` stamp never interferes.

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
private final class FakeSystemAlarmScheduler: RingSystemAlarmScheduler {
    enum Event: Equatable {
        case authRequest
        case schedule(UUID, Date)
        case cancel(UUID)
    }

    struct ScheduleFailure: Error {}

    var authorizationState: RingSystemAlarmAuthState
    var failNextSchedule = false
    var failAllSchedules = false
    var suspendScheduleHandler: ((UUID, Date) async throws -> Void)?
    private(set) var events: [Event] = []
    private(set) var scheduled: [UUID: Date] = [:]
    private(set) var scheduledAlarmIDsQueryCount = 0

    init(authorizationState: RingSystemAlarmAuthState = .authorized) {
        self.authorizationState = authorizationState
    }

    func resetEvents() {
        events.removeAll()
        scheduledAlarmIDsQueryCount = 0
    }

    func clearScheduledWithoutEvents() {
        scheduled.removeAll()
    }

    func requestAuthorization() async -> Bool {
        events.append(.authRequest)
        return authorizationState == .authorized
    }

    func scheduleFixed(id: UUID, title: String, fireAt: Date) async throws {
        if let handler = suspendScheduleHandler {
            try await handler(id, fireAt)
        }
        if failAllSchedules {
            throw ScheduleFailure()
        }
        if failNextSchedule {
            failNextSchedule = false
            throw ScheduleFailure()
        }
        events.append(.schedule(id, fireAt))
        scheduled[id] = fireAt
    }

    func cancel(id: UUID) {
        events.append(.cancel(id))
        scheduled.removeValue(forKey: id)
    }

    func scheduledAlarmIDs() -> Set<UUID>? {
        scheduledAlarmIDsQueryCount += 1
        return Set(scheduled.keys)
    }
}

@MainActor
private final class FakeBackupNotificationPoster: RingBackupNotificationPoster {
    var allowed: Bool
    private(set) var posted: [(id: String, title: String, body: String)] = []

    init(allowed: Bool = true) {
        self.allowed = allowed
    }

    func postImmediate(identifier: String, content: UNMutableNotificationContent) async -> Bool {
        guard allowed else { return false }
        posted.append((identifier, content.title, content.body))
        return true
    }
}

@MainActor
final class RingSmartAlarmControllerTests: XCTestCase {
    private let suite = "test.RingSmartAlarmControllerTests"
    private var defaults: UserDefaults!
    private var scheduler: FakeSystemAlarmScheduler!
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
        scheduler = FakeSystemAlarmScheduler(authorizationState: .authorized)
        controller = RingAlarmController(defaults: defaults, systemAlarmScheduler: scheduler)
        controller.alarm = RingAlarm(
            isEnabled: true,
            hour: 7,
            minute: 0,
            weekdays: [],
            pattern: .notification,
            burstCount: 3,
            burstSpacing: 4,
            backupNotification: false,
            smartWindowMinutes: 30,
            wakeMode: .buzz
        )
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func testLegacySavedAlarmWithoutNewKeysDecodesAsBuzzAndNeverTouchesAlarmKit() async throws {
        let legacyJSON = #"{"isEnabled":true,"hour":7,"minute":0,"weekdays":[],"pattern":1,"burstCount":3,"burstSpacing":4,"backupNotification":true}"#
        let legacyDefaults = UserDefaults(suiteName: suite + ".legacy")!
        legacyDefaults.removePersistentDomain(forName: suite + ".legacy")
        defer { legacyDefaults.removePersistentDomain(forName: suite + ".legacy") }

        legacyDefaults.set(Data(legacyJSON.utf8), forKey: RingAlarmController.Key.alarm)
        let spy = FakeSystemAlarmScheduler(authorizationState: .notDetermined)
        let legacyController = RingAlarmController(defaults: legacyDefaults, systemAlarmScheduler: spy)

        XCTAssertEqual(legacyController.alarm.wakeMode, .buzz)
        XCTAssertEqual(legacyController.alarm.smartWindowMinutes, 0)
        XCTAssertFalse(legacyController.requiresBackupNotification())

        let buzzer = FakeSmartBuzzer()
        legacyController.evaluate(session: buzzer, deepHRBaseline: 52, now: at(1, 7, 1))
        await legacyController.flushSystemAlarmTasksForTesting()

        XCTAssertEqual(buzzer.bursts, [3])
        XCTAssertTrue(spy.events.isEmpty, "legacy .buzz alarm must never call AlarmKit: \(spy.events)")
        XCTAssertNil(legacyController.scheduledDeadlineAlarmDate(now: at(1, 7, 1)))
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

        controller.recordSmartWakeObservation(hr: 52, stepDelta: 0, at: at(1, 6, 35))
        controller.recordSmartWakeObservation(hr: 58, stepDelta: 0, at: at(1, 6, 38))
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: at(1, 6, 38))
        XCTAssertEqual(buzzer.bursts, [])
        XCTAssertFalse(controller.isHandled(target))

        controller.recordSmartWakeObservation(hr: 59, stepDelta: 0, at: at(1, 6, 40))
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: at(1, 6, 40))
        XCTAssertEqual(buzzer.bursts, [3])
        XCTAssertTrue(controller.isHandled(target))
        XCTAssertTrue(controller.lastOutcome?.contains("heart rate rose") == true, controller.lastOutcome ?? "nil")

        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: at(1, 6, 45))
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: at(1, 7, 1))
        XCTAssertEqual(buzzer.bursts, [3])
    }

    func testHandledAlarmIgnoresSubsequentSmartWakeObservations() {
        let target = at(1, 7, 0)
        let buzzer = FakeSmartBuzzer()

        controller.recordSmartWakeObservation(hr: 52, stepDelta: 0, at: at(1, 6, 35))
        controller.recordSmartWakeObservation(hr: nil, stepDelta: 5, at: at(1, 6, 40))
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: at(1, 6, 40))
        XCTAssertTrue(controller.isHandled(target))
        XCTAssertEqual(buzzer.bursts, [3])

        // Post-handling observations must be ignored: buffer stays empty and persisted summary doesn't update.
        controller.recordSmartWakeObservation(hr: 88, stepDelta: 25, at: at(1, 6, 45))
        let summary = controller.smartSensorSummary ?? ""
        XCTAssertFalse(summary.contains("HR 88 bpm"), summary)
        XCTAssertFalse(summary.contains("+25 steps"), summary)
        XCTAssertTrue(summary.contains("0 samples"), summary)

        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: at(1, 6, 45))
        XCTAssertEqual(buzzer.bursts, [3])
    }

    func testEarlyFireOnMotionStirAndIdempotentAfterward() {
        let target = at(1, 7, 0)
        let buzzer = FakeSmartBuzzer()

        controller.recordSmartWakeObservation(hr: nil, stepDelta: 4, at: at(1, 6, 42))
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: at(1, 6, 42))
        XCTAssertEqual(buzzer.bursts, [])

        controller.recordSmartWakeObservation(hr: nil, stepDelta: 5, at: at(1, 6, 44))
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: at(1, 6, 44))
        XCTAssertEqual(buzzer.bursts, [3])
        XCTAssertTrue(controller.isHandled(target))
        XCTAssertTrue(controller.lastOutcome?.contains("movement detected") == true, controller.lastOutcome ?? "nil")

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

        controller.recordSmartWakeObservation(hr: nil, stepDelta: 5, at: at(1, 6, 45))
        XCTAssertTrue(controller.smartSensorSummary?.contains("1 sample") == true)

        var moved = controller.alarm
        moved.hour = 8
        moved.minute = 0
        controller.alarm = moved

        XCTAssertTrue(controller.smartSensorSummary?.contains("0 samples") == true, controller.smartSensorSummary ?? "nil")

        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: at(1, 7, 35))
        XCTAssertEqual(buzzer.bursts, [])

        controller.recordSmartWakeObservation(hr: 52, stepDelta: 0, at: at(1, 7, 35))
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: at(1, 7, 35))
        XCTAssertEqual(buzzer.bursts, [])
        XCTAssertTrue(controller.smartSensorSummary?.contains("1 sample") == true, controller.smartSensorSummary ?? "nil")
    }

    func testWakeModeBuzzOnlyDoesNotScheduleFollowUpPhoneAlarm() async {
        var config = controller.alarm
        config.wakeMode = .buzz
        config.alarmDelayMinutes = 5
        controller.alarm = config
        await controller.flushSystemAlarmTasksForTesting()

        let buzzer = FakeSmartBuzzer()
        let fireAt = at(1, 6, 45)
        controller.recordSmartWakeObservation(hr: nil, stepDelta: 5, at: fireAt)
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: fireAt)
        await controller.flushSystemAlarmTasksForTesting()

        XCTAssertEqual(buzzer.bursts, [3])
        XCTAssertNil(controller.pendingPhoneAlarmDate(now: fireAt))
        XCTAssertFalse(controller.lastOutcome?.contains("Phone alarm") == true, controller.lastOutcome ?? "nil")
        XCTAssertTrue(scheduler.scheduled.isEmpty)
    }

    func testWakeModeAlarmOnlyFiresWithoutConnectedRingWhenAuthorized() async {
        let target = at(1, 7, 0)
        var config = controller.alarm
        config.wakeMode = .alarm
        controller.alarm = config
        await controller.flushSystemAlarmTasksForTesting()

        let fireAt = at(1, 6, 45)
        controller.recordSmartWakeObservation(hr: nil, stepDelta: 5, at: fireAt)
        controller.evaluate(session: nil, deepHRBaseline: 52, now: fireAt)
        await controller.flushSystemAlarmTasksForTesting()

        XCTAssertTrue(controller.isHandled(target))
        XCTAssertNil(controller.pendingPhoneAlarmDate(now: fireAt))
        XCTAssertTrue(controller.lastOutcome?.contains("Phone alarm triggered") == true, controller.lastOutcome ?? "nil")
    }

    func testAlarmModeFallsBackToRingBuzzWhenPermissionIsLostOrUnsupported() async {
        let cases: [(auth: RingSystemAlarmAuthState, early: Bool, label: String)] = [
            (.denied, false, "denied at deadline"),
            (.notDetermined, false, "notDetermined at deadline"),
            (.unsupported, false, "unsupported at deadline"),
            (.denied, true, "denied at early movement wake"),
        ]
        for (idx, tc) in cases.enumerated() {
            let tcSuite = suite + ".fallback.\(idx)"
            let tcDefaults = UserDefaults(suiteName: tcSuite)!
            tcDefaults.removePersistentDomain(forName: tcSuite)
            defer { tcDefaults.removePersistentDomain(forName: tcSuite) }

            let tcScheduler = FakeSystemAlarmScheduler(authorizationState: tc.auth)
            let tcPoster = FakeBackupNotificationPoster(allowed: false)
            let c = RingAlarmController(defaults: tcDefaults,
                                        systemAlarmScheduler: tcScheduler,
                                        backupNotificationPoster: tcPoster)
            c.alarm = RingAlarm(
                isEnabled: true,
                hour: 7,
                minute: 0,
                backupNotification: false,
                smartWindowMinutes: 30,
                wakeMode: .alarm
            )
            await c.flushSystemAlarmTasksForTesting()

            XCTAssertEqual(c.alarm.wakeMode, .alarm, "saved mode must stay .alarm (\(tc.label))")
            XCTAssertEqual(c.effectiveWakeMode(), .buzz, tc.label)
            XCTAssertTrue(c.requiresBackupNotification(), "backup alert must stay forced on (\(tc.label))")
            XCTAssertTrue(tcScheduler.scheduled.isEmpty, tc.label)

            let buzzer = FakeSmartBuzzer()
            if tc.early {
                let fireAt = at(1, 6, 45)
                c.recordSmartWakeObservation(hr: nil, stepDelta: 5, at: fireAt)
                c.evaluate(session: buzzer, deepHRBaseline: 52, now: fireAt)
            } else {
                c.evaluate(session: buzzer, deepHRBaseline: 52, now: at(1, 7, 1))
            }
            await c.flushSystemAlarmTasksForTesting()

            XCTAssertEqual(buzzer.bursts, [3], "ring must buzz when AlarmKit permission is gone (\(tc.label))")
            XCTAssertEqual(c.alarm.wakeMode, .alarm, "saved mode must not be overwritten (\(tc.label))")
            XCTAssertTrue(c.requiresBackupNotification(), "backup alert stays forced on (\(tc.label))")
            XCTAssertTrue(tcPoster.posted.isEmpty, tc.label)
            XCTAssertFalse(c.lastOutcome?.contains("backup alert") == true, "\(tc.label): \(c.lastOutcome ?? "nil")")
        }
    }

    func testBackupAlertOutcomeOnlyClaimsSentWhenNotificationsAreAllowed() async {
        // 1. Authorized AlarmKit fails early schedule in .alarm mode: notifications ON vs OFF.
        for allowed in [true, false] {
            let tcSuite = suite + ".notif.early.\(allowed)"
            let tcDefaults = UserDefaults(suiteName: tcSuite)!
            tcDefaults.removePersistentDomain(forName: tcSuite)
            defer { tcDefaults.removePersistentDomain(forName: tcSuite) }

            let tcScheduler = FakeSystemAlarmScheduler(authorizationState: .authorized)
            let tcPoster = FakeBackupNotificationPoster(allowed: allowed)
            let c = RingAlarmController(defaults: tcDefaults,
                                        systemAlarmScheduler: tcScheduler,
                                        backupNotificationPoster: tcPoster)
            c.alarm = RingAlarm(
                isEnabled: true,
                hour: 7,
                minute: 0,
                backupNotification: false,
                smartWindowMinutes: 30,
                wakeMode: .alarm
            )
            await c.flushSystemAlarmTasksForTesting()

            let target = RingAlarmSchedule.nextOccurrence(after: Date(), alarm: c.alarm)!
            let fireAt = target.addingTimeInterval(-15 * 60)
            tcScheduler.failNextSchedule = true
            c.recordSmartWakeObservation(hr: nil, stepDelta: 5, at: fireAt)
            c.evaluate(session: nil, deepHRBaseline: 52, now: fireAt)
            await c.flushSystemAlarmTasksForTesting()

            XCTAssertEqual(tcPoster.posted.count, allowed ? 1 : 0)
            if allowed {
                XCTAssertTrue(c.lastOutcome?.contains("sent a backup alert") == true, c.lastOutcome ?? "nil")
            } else {
                XCTAssertTrue(c.lastOutcome?.contains("notifications are off") == true, c.lastOutcome ?? "nil")
                XCTAssertFalse(c.lastOutcome?.contains("sent a backup alert") == true, c.lastOutcome ?? "nil")
            }
        }

        // 2. Authorized AlarmKit unconfirmed deadline in .alarm mode: notifications ON vs OFF.
        for allowed in [true, false] {
            let tcSuite = suite + ".notif.deadline.\(allowed)"
            let tcDefaults = UserDefaults(suiteName: tcSuite)!
            tcDefaults.removePersistentDomain(forName: tcSuite)
            defer { tcDefaults.removePersistentDomain(forName: tcSuite) }

            let tcScheduler = FakeSystemAlarmScheduler(authorizationState: .authorized)
            let tcPoster = FakeBackupNotificationPoster(allowed: allowed)
            let c = RingAlarmController(defaults: tcDefaults,
                                        systemAlarmScheduler: tcScheduler,
                                        backupNotificationPoster: tcPoster)
            c.alarm = RingAlarm(
                isEnabled: true,
                hour: 7,
                minute: 0,
                backupNotification: false,
                smartWindowMinutes: 0,
                wakeMode: .alarm
            )
            await c.flushSystemAlarmTasksForTesting()

            // Force an unconfirmed occurrence far beyond the initial 7-day horizon.
            c.evaluate(session: nil, deepHRBaseline: nil, now: at(10, 7, 1))
            await c.flushSystemAlarmTasksForTesting()

            XCTAssertEqual(tcPoster.posted.count, allowed ? 1 : 0)
            if allowed {
                XCTAssertTrue(c.lastOutcome?.contains("sent a backup alert") == true, c.lastOutcome ?? "nil")
            } else {
                XCTAssertTrue(c.lastOutcome?.contains("notifications are off") == true, c.lastOutcome ?? "nil")
                XCTAssertFalse(c.lastOutcome?.contains("sent a backup alert") == true, c.lastOutcome ?? "nil")
            }
        }
    }

    func testMissedRepeatingAlarmRearmsNextOccurrenceWithoutCancellingPastID() async throws {
        var config = controller.alarm
        config.wakeMode = .both
        config.alarmDelayMinutes = 5
        controller.alarm = config
        await controller.flushSystemAlarmTasksForTesting()

        let initialIDs = Set(scheduler.scheduled.keys)
        XCTAssertEqual(initialIDs.count, 7)
        let firstTarget = RingAlarmSchedule.nextOccurrence(after: Date(), alarm: config)!
        let missedID = try XCTUnwrap(scheduler.scheduled.first { abs($0.value.timeIntervalSince(firstTarget)) < 1 }?.key)
        scheduler.resetEvents()

        let missedAt = firstTarget.addingTimeInterval(20 * 60) // past 15-min grace
        controller.evaluate(session: FakeSmartBuzzer(), deepHRBaseline: 52, now: missedAt)
        await controller.flushSystemAlarmTasksForTesting()

        XCTAssertTrue(controller.lastOutcome?.contains("Missed") == true, controller.lastOutcome ?? "nil")
        XCTAssertFalse(scheduler.events.contains(.cancel(missedID)), "past missed alarm ID must not be cancelled")
        let newlyScheduled = scheduler.events.compactMap { event -> (UUID, Date)? in
            if case .schedule(let id, let date) = event { return (id, date) }
            return nil
        }
        XCTAssertFalse(newlyScheduled.isEmpty, "missed repeating alarm must re-arm the horizon")
        XCTAssertTrue(initialIDs.isDisjoint(with: Set(newlyScheduled.map(\.0))), "re-armed occurrence must use a fresh UUID")
        XCTAssertEqual(controller.scheduledDeadlineAlarmCount(now: missedAt), 7)
    }

    func testRepeatingModePreArmsMultipleUpcomingOccurrences() async {
        var config = controller.alarm
        config.wakeMode = .both
        config.alarmDelayMinutes = 5
        controller.alarm = config
        await controller.flushSystemAlarmTasksForTesting()

        XCTAssertEqual(controller.scheduledDeadlineAlarmCount(), 7)
        XCTAssertEqual(scheduler.scheduled.count, 7)
        XCTAssertEqual(Set(scheduler.scheduled.keys).count, 7, "each occurrence needs a unique UUID")
    }

    func testEarlyWakeSchedulesFollowUpBeforeCancellingTodaysDeadline() async {
        var config = controller.alarm
        config.wakeMode = .both
        config.alarmDelayMinutes = 5
        controller.alarm = config
        await controller.flushSystemAlarmTasksForTesting()

        // Wait — find the scheduled deadline ID for the upcoming occurrence after `now`.
        let now = Date()
        let nextTarget = RingAlarmSchedule.nextOccurrence(after: now, alarm: config)!
        let todayDeadlineID = try! XCTUnwrap(scheduler.scheduled.first { abs($0.value.timeIntervalSince(nextTarget)) < 1 }?.key)
        scheduler.resetEvents()

        let fireAt = nextTarget.addingTimeInterval(-15 * 60)
        let buzzer = FakeSmartBuzzer()
        controller.recordSmartWakeObservation(hr: nil, stepDelta: 5, at: fireAt)
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: fireAt)
        await controller.flushSystemAlarmTasksForTesting()

        let scheduleIdx = scheduler.events.firstIndex {
            if case .schedule = $0 { return true }
            return false
        }
        let cancelIdx = scheduler.events.firstIndex {
            if case .cancel(let id) = $0 { return id == todayDeadlineID }
            return false
        }
        XCTAssertNotNil(scheduleIdx, "follow-up AlarmKit alarm must be scheduled")
        XCTAssertNotNil(cancelIdx, "today's future deadline should be cancelled after follow-up succeeds")
        XCTAssertLessThan(scheduleIdx!, cancelIdx!, "follow-up must be scheduled BEFORE cancelling today's deadline")
        XCTAssertEqual(controller.pendingPhoneAlarmDate(now: fireAt), fireAt.addingTimeInterval(300))
        XCTAssertTrue(controller.lastOutcome?.contains("Phone alarm follows in 5 min") == true, controller.lastOutcome ?? "nil")

        // Cancelling today's follow-up keeps tomorrow's deadline armed.
        let tomorrowTarget = RingAlarmSchedule.nextOccurrence(after: nextTarget, alarm: config)!
        controller.cancelPendingPhoneAlarm()
        XCTAssertNil(controller.pendingPhoneAlarmDate(now: fireAt))
        XCTAssertEqual(controller.scheduledDeadlineAlarmDate(now: fireAt), tomorrowTarget)
    }

    func testEarlyWakeFailureKeepsTodaysDeadlineArmedAndReportsBackup() async {
        var config = controller.alarm
        config.wakeMode = .both
        config.alarmDelayMinutes = 5
        controller.alarm = config
        await controller.flushSystemAlarmTasksForTesting()

        let nextTarget = RingAlarmSchedule.nextOccurrence(after: Date(), alarm: config)!
        let todayDeadlineID = try! XCTUnwrap(scheduler.scheduled.first { abs($0.value.timeIntervalSince(nextTarget)) < 1 }?.key)
        scheduler.resetEvents()
        scheduler.failNextSchedule = true

        let fireAt = nextTarget.addingTimeInterval(-15 * 60)
        let buzzer = FakeSmartBuzzer()
        controller.recordSmartWakeObservation(hr: nil, stepDelta: 5, at: fireAt)
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: fireAt)
        await controller.flushSystemAlarmTasksForTesting()

        XCTAssertFalse(scheduler.events.contains(.cancel(todayDeadlineID)),
                       "today's deadline must stay armed when follow-up schedule throws")
        XCTAssertNotNil(scheduler.scheduled[todayDeadlineID])
        XCTAssertNil(controller.pendingPhoneAlarmDate(now: fireAt))
        XCTAssertTrue(controller.requiresBackupNotification())
        XCTAssertTrue(controller.lastOutcome?.contains("Couldn't schedule") == true, controller.lastOutcome ?? "nil")
    }

    func testDeadlineFireNeverCancelsRingingAlarmAndUsesNewIDForNextOccurrence() async {
        var config = controller.alarm
        config.wakeMode = .both
        config.alarmDelayMinutes = 5
        controller.alarm = config
        await controller.flushSystemAlarmTasksForTesting()

        let initialIDs = Set(scheduler.scheduled.keys)
        let firstTarget = RingAlarmSchedule.nextOccurrence(after: Date(), alarm: config)!
        let ringingID = try! XCTUnwrap(scheduler.scheduled.first { abs($0.value.timeIntervalSince(firstTarget)) < 1 }?.key)
        scheduler.resetEvents()

        let buzzer = FakeSmartBuzzer()
        let deadlineFireAt = firstTarget.addingTimeInterval(60)
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: deadlineFireAt)
        await controller.flushSystemAlarmTasksForTesting()

        XCTAssertEqual(buzzer.bursts, [3])
        XCTAssertFalse(scheduler.events.contains(.cancel(ringingID)),
                       "ringing deadline UUID must NEVER be cancelled when refreshing tomorrow's horizon")
        let newlyScheduledIDs = scheduler.events.compactMap { event -> UUID? in
            if case .schedule(let id, _) = event { return id }
            return nil
        }
        XCTAssertFalse(newlyScheduledIDs.isEmpty, "next occurrence beyond horizon must be pre-armed")
        XCTAssertTrue(initialIDs.isDisjoint(with: newlyScheduledIDs), "new occurrences must use fresh UUIDs")
    }

    func testWakeModeBothDelaysFollowUpAlarmSurvivesOneShotTurnOffAndCancels() async {
        var config = controller.alarm
        config.wakeMode = .both
        config.alarmDelayMinutes = 5
        controller.alarm = config
        _ = controller.setFromShortcut(hour: 7, minute: 0, weekdays: [], once: true, now: noon)
        await controller.flushSystemAlarmTasksForTesting()

        let buzzer = FakeSmartBuzzer()
        let fireAt = at(1, 6, 45)
        controller.recordSmartWakeObservation(hr: nil, stepDelta: 5, at: fireAt)
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: fireAt)
        await controller.flushSystemAlarmTasksForTesting()

        XCTAssertEqual(buzzer.bursts, [3])
        XCTAssertFalse(controller.alarm.isEnabled)
        XCTAssertEqual(controller.pendingPhoneAlarmDate(now: fireAt), fireAt.addingTimeInterval(300))
        XCTAssertTrue(controller.lastOutcome?.contains("Phone alarm follows in 5 min") == true, controller.lastOutcome ?? "nil")

        controller.cancelPendingPhoneAlarm()
        XCTAssertNil(controller.pendingPhoneAlarmDate(now: fireAt))
    }

    func testEarlyFollowUpAlarmIsCappedAtHardDeadline() async {
        var config = controller.alarm
        config.wakeMode = .both
        config.alarmDelayMinutes = 5
        controller.alarm = config
        await controller.flushSystemAlarmTasksForTesting()

        let target = RingAlarmSchedule.nextOccurrence(after: Date(), alarm: config)!
        let fireAt = target.addingTimeInterval(-2 * 60)
        let buzzer = FakeSmartBuzzer()
        controller.recordSmartWakeObservation(hr: nil, stepDelta: 5, at: fireAt)
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: fireAt)
        await controller.flushSystemAlarmTasksForTesting()

        XCTAssertEqual(buzzer.bursts, [3])
        XCTAssertEqual(controller.pendingPhoneAlarmDate(now: fireAt), target)
        XCTAssertTrue(controller.lastOutcome?.contains("Phone alarm follows in 2 min") == true, controller.lastOutcome ?? "nil")
    }

    func testOneShotEarlyWakeFailureKeepsTodaysDeadlineArmedAndReportsBackup() async throws {
        var config = controller.alarm
        config.wakeMode = .both
        config.alarmDelayMinutes = 5
        controller.alarm = config
        let stored = controller.setFromShortcut(hour: 7, minute: 0, weekdays: [], once: true, now: noon)
        await controller.flushSystemAlarmTasksForTesting()

        let target = try XCTUnwrap(stored.oneShot)
        let deadlineID = try XCTUnwrap(scheduler.scheduled.first { abs($0.value.timeIntervalSince(target)) < 1 }?.key)
        scheduler.resetEvents()
        scheduler.failNextSchedule = true

        let fireAt = target.addingTimeInterval(-15 * 60)
        let buzzer = FakeSmartBuzzer()
        controller.recordSmartWakeObservation(hr: nil, stepDelta: 5, at: fireAt)
        controller.evaluate(session: buzzer, deepHRBaseline: 52, now: fireAt)
        await controller.flushSystemAlarmTasksForTesting()

        XCTAssertEqual(buzzer.bursts, [3])
        XCTAssertFalse(scheduler.events.contains(.cancel(deadlineID)),
                       "one-shot deadline must stay armed when follow-up schedule throws")
        XCTAssertNotNil(scheduler.scheduled[deadlineID])
        XCTAssertTrue(controller.alarm.isEnabled, "one-shot must stay enabled until follow-up confirms")
        XCTAssertNil(controller.pendingPhoneAlarmDate(now: fireAt))
        XCTAssertTrue(controller.requiresBackupNotification())
        XCTAssertTrue(controller.lastOutcome?.contains("Couldn't schedule") == true, controller.lastOutcome ?? "nil")
    }

    func testTimeZoneChangeMovesFixedPhoneAlarmsToNewLocalWallClock() async {
        let tzSuite = suite + ".tz"
        let tzDefaults = UserDefaults(suiteName: tzSuite)!
        tzDefaults.removePersistentDomain(forName: tzSuite)
        defer { tzDefaults.removePersistentDomain(forName: tzSuite) }

        var nyCal = Calendar(identifier: .gregorian)
        nyCal.timeZone = TimeZone(identifier: "America/New_York")!
        var londonCal = Calendar(identifier: .gregorian)
        londonCal.timeZone = TimeZone(identifier: "Europe/London")!

        var activeCal = nyCal
        let tzCenter = NotificationCenter()
        let tzScheduler = FakeSystemAlarmScheduler(authorizationState: .authorized)
        let c = RingAlarmController(defaults: tzDefaults,
                                    systemAlarmScheduler: tzScheduler,
                                    calendarProvider: { activeCal },
                                    notificationCenter: tzCenter)
        c.alarm = RingAlarm(
            isEnabled: true,
            hour: 7,
            minute: 0,
            weekdays: [],
            backupNotification: false,
            smartWindowMinutes: 30,
            wakeMode: .both
        )
        await c.flushSystemAlarmTasksForTesting()

        XCTAssertEqual(tzScheduler.scheduled.count, 7)
        let nyIDs = Set(tzScheduler.scheduled.keys)
        for fireAt in tzScheduler.scheduled.values {
            let parts = nyCal.dateComponents([.hour, .minute], from: fireAt)
            XCTAssertEqual(parts.hour, 7)
            XCTAssertEqual(parts.minute, 0)
        }

        // Switch device time zone to London and fire NSSystemTimeZoneDidChange.
        activeCal = londonCal
        tzScheduler.resetEvents()
        tzCenter.post(name: NSNotification.Name.NSSystemTimeZoneDidChange, object: nil)
        await c.flushSystemAlarmTasksForTesting()

        for oldID in nyIDs {
            XCTAssertTrue(tzScheduler.events.contains(.cancel(oldID)), "NY-time deadline should be cancelled")
        }
        XCTAssertEqual(tzScheduler.scheduled.count, 7)
        for fireAt in tzScheduler.scheduled.values {
            let parts = londonCal.dateComponents([.hour, .minute], from: fireAt)
            XCTAssertEqual(parts.hour, 7, "London alarm must fire at 07:00 London, not 12:00 London")
            XCTAssertEqual(parts.minute, 0)
        }
    }

    func testAppOpenRearmsMissingPhoneAlarmsAfterRestartFollowingFailure() async {
        let rSuite = suite + ".restart"
        let rDefaults = UserDefaults(suiteName: rSuite)!
        rDefaults.removePersistentDomain(forName: rSuite)
        defer { rDefaults.removePersistentDomain(forName: rSuite) }

        let rScheduler = FakeSystemAlarmScheduler(authorizationState: .authorized)
        rScheduler.failAllSchedules = true
        let first = RingAlarmController(defaults: rDefaults, systemAlarmScheduler: rScheduler)
        first.alarm = RingAlarm(
            isEnabled: true,
            hour: 7,
            minute: 0,
            backupNotification: false,
            smartWindowMinutes: 0,
            wakeMode: .alarm
        )
        await first.flushSystemAlarmTasksForTesting()
        XCTAssertEqual(rScheduler.scheduled.count, 0)

        // Simulate fresh app launch: in-memory failure flag is reset to false.
        let restarted = RingAlarmController(defaults: rDefaults, systemAlarmScheduler: rScheduler)
        XCTAssertTrue(restarted.requiresBackupNotification(),
                      "backup alert must remain forced on after restart when no deadline is confirmed")

        rScheduler.failAllSchedules = false
        restarted.reconcileOnAppOpen()
        await restarted.flushSystemAlarmTasksForTesting()

        XCTAssertEqual(rScheduler.scheduled.count, 7)
        XCTAssertFalse(restarted.requiresBackupNotification())
    }

    func testAppOpenRearmsMissingPhoneAlarmsAfterPermissionRegrantedInSettings() async {
        let pSuite = suite + ".regrant"
        let pDefaults = UserDefaults(suiteName: pSuite)!
        pDefaults.removePersistentDomain(forName: pSuite)
        defer { pDefaults.removePersistentDomain(forName: pSuite) }

        let pScheduler = FakeSystemAlarmScheduler(authorizationState: .denied)
        let c = RingAlarmController(defaults: pDefaults, systemAlarmScheduler: pScheduler)
        c.alarm = RingAlarm(
            isEnabled: true,
            hour: 7,
            minute: 0,
            backupNotification: false,
            smartWindowMinutes: 0,
            wakeMode: .alarm
        )
        await c.flushSystemAlarmTasksForTesting()
        XCTAssertEqual(pScheduler.scheduled.count, 0)
        XCTAssertTrue(c.requiresBackupNotification())

        // User re-enables Alarms in Settings and opens the app.
        pScheduler.authorizationState = .authorized
        c.reconcileOnAppOpen()
        await c.flushSystemAlarmTasksForTesting()

        XCTAssertEqual(pScheduler.scheduled.count, 7)
        XCTAssertFalse(c.requiresBackupNotification())
    }

    func testAppOpenDoesNotRearmAlreadyHandledTodayDeadlineAfterEarlyWake() async throws {
        var config = controller.alarm
        config.wakeMode = .both
        config.alarmDelayMinutes = 5
        controller.alarm = config
        await controller.flushSystemAlarmTasksForTesting()

        let nextTarget = RingAlarmSchedule.nextOccurrence(after: Date(), alarm: config)!
        let fireAt = nextTarget.addingTimeInterval(-15 * 60)
        controller.recordSmartWakeObservation(hr: nil, stepDelta: 5, at: fireAt)
        controller.evaluate(session: FakeSmartBuzzer(), deepHRBaseline: 52, now: fireAt)
        await controller.flushSystemAlarmTasksForTesting()

        scheduler.resetEvents()
        controller.reconcileOnAppOpen(now: fireAt.addingTimeInterval(60))
        await controller.flushSystemAlarmTasksForTesting()

        let rearmedToday = scheduler.events.contains { event in
            if case .schedule(_, let date) = event {
                return abs(date.timeIntervalSince(nextTarget)) < 1
            }
            return false
        }
        XCTAssertFalse(rearmedToday, "already-handled occurrence must not be re-armed on app open")
    }

    func testEarlyScheduleEditedMidFlightCancelsOrphanedAlarmAndDoesNotOverwriteNewSchedule() async throws {
        var config = controller.alarm
        config.wakeMode = .both
        config.alarmDelayMinutes = 5
        controller.alarm = config
        await controller.flushSystemAlarmTasksForTesting()

        let nextTarget = try XCTUnwrap(RingAlarmSchedule.nextOccurrence(after: Date(), alarm: config))
        let fireAt = nextTarget.addingTimeInterval(-15 * 60)
        var capturedEarlyID: UUID?
        var resumeSchedule: CheckedContinuation<Void, Never>?
        var didEnterSchedule: CheckedContinuation<Void, Never>?
        scheduler.resetEvents()
        scheduler.suspendScheduleHandler = { id, _ in
            capturedEarlyID = id
            didEnterSchedule?.resume()
            didEnterSchedule = nil
            await withCheckedContinuation { cont in
                resumeSchedule = cont
            }
        }

        let buzzer = FakeSmartBuzzer()
        controller.recordSmartWakeObservation(hr: nil, stepDelta: 5, at: fireAt)
        let entered = Task { @MainActor in
            await withCheckedContinuation { cont in
                didEnterSchedule = cont
                controller.evaluate(session: buzzer, deepHRBaseline: 52, now: fireAt)
            }
        }
        await entered.value
        let earlyID = try XCTUnwrap(capturedEarlyID)

        // User edits & disables the alarm while AlarmKit scheduleFixed is still suspended.
        scheduler.suspendScheduleHandler = nil
        var edited = controller.alarm
        edited.isEnabled = false
        edited.hour = 8
        controller.alarm = edited

        resumeSchedule?.resume()
        resumeSchedule = nil
        await controller.flushSystemAlarmTasksForTesting()

        XCTAssertTrue(scheduler.events.contains(.cancel(earlyID)),
                      "orphaned early alarm must be cancelled when edited/disabled mid-flight")
        XCTAssertNil(scheduler.scheduled[earlyID])
        XCTAssertFalse(controller.alarm.isEnabled)
        XCTAssertEqual(controller.alarm.hour, 8)
        XCTAssertNil(controller.pendingPhoneAlarmDate(now: fireAt))
    }

    func testReconcileOnAppOpenPreservesTodaysDeadlineAfterEarlyScheduleFailure() async throws {
        // Repeating alarm: early follow-up fails at T-15m, app opens at T-10m -> keep today's safety-net deadline.
        var config = controller.alarm
        config.wakeMode = .both
        config.alarmDelayMinutes = 5
        controller.alarm = config
        await controller.flushSystemAlarmTasksForTesting()

        let nextTarget = try XCTUnwrap(RingAlarmSchedule.nextOccurrence(after: Date(), alarm: config))
        let todayDeadlineID = try XCTUnwrap(scheduler.scheduled.first { abs($0.value.timeIntervalSince(nextTarget)) < 1 }?.key)
        scheduler.resetEvents()
        scheduler.failNextSchedule = true

        let fireAt = nextTarget.addingTimeInterval(-15 * 60)
        controller.recordSmartWakeObservation(hr: nil, stepDelta: 5, at: fireAt)
        controller.evaluate(session: FakeSmartBuzzer(), deepHRBaseline: 52, now: fireAt)
        await controller.flushSystemAlarmTasksForTesting()

        XCTAssertNotNil(scheduler.scheduled[todayDeadlineID])
        scheduler.resetEvents()
        controller.reconcileOnAppOpen(now: nextTarget.addingTimeInterval(-10 * 60))
        await controller.flushSystemAlarmTasksForTesting()

        XCTAssertFalse(scheduler.events.contains(.cancel(todayDeadlineID)),
                       "repeating safety-net deadline must stay armed across reconcile after early failure")
        XCTAssertNotNil(scheduler.scheduled[todayDeadlineID])

        // One-shot alarm: early follow-up fails at T-15m, app opens at T-10m -> keep one-shot deadline.
        let oneShotSuite = suite + ".oneshot-reconcile"
        let oneShotDefaults = UserDefaults(suiteName: oneShotSuite)!
        oneShotDefaults.removePersistentDomain(forName: oneShotSuite)
        defer { oneShotDefaults.removePersistentDomain(forName: oneShotSuite) }

        let osScheduler = FakeSystemAlarmScheduler(authorizationState: .authorized)
        let osController = RingAlarmController(defaults: oneShotDefaults, systemAlarmScheduler: osScheduler)
        osController.alarm = RingAlarm(
            isEnabled: true, hour: 7, minute: 0, backupNotification: false, smartWindowMinutes: 30, wakeMode: .both
        )
        let stored = osController.setFromShortcut(hour: 7, minute: 0, weekdays: [], once: true, now: noon)
        await osController.flushSystemAlarmTasksForTesting()

        let osTarget = try XCTUnwrap(stored.oneShot)
        let osDeadlineID = try XCTUnwrap(osScheduler.scheduled.first { abs($0.value.timeIntervalSince(osTarget)) < 1 }?.key)
        osScheduler.resetEvents()
        osScheduler.failNextSchedule = true

        let osFireAt = osTarget.addingTimeInterval(-15 * 60)
        osController.recordSmartWakeObservation(hr: nil, stepDelta: 5, at: osFireAt)
        osController.evaluate(session: FakeSmartBuzzer(), deepHRBaseline: 52, now: osFireAt)
        await osController.flushSystemAlarmTasksForTesting()

        XCTAssertNotNil(osScheduler.scheduled[osDeadlineID])
        osScheduler.resetEvents()
        osController.reconcileOnAppOpen(now: osTarget.addingTimeInterval(-10 * 60))
        await osController.flushSystemAlarmTasksForTesting()

        XCTAssertFalse(osScheduler.events.contains(.cancel(osDeadlineID)),
                       "one-shot safety-net deadline must stay armed across reconcile after early failure")
        XCTAssertNotNil(osScheduler.scheduled[osDeadlineID])
    }

    func testGraceWindowReconcileDoesNotLoseConfirmedDeadlineConfirmation() async throws {
        let gSuite = suite + ".grace"
        let gDefaults = UserDefaults(suiteName: gSuite)!
        gDefaults.removePersistentDomain(forName: gSuite)
        defer { gDefaults.removePersistentDomain(forName: gSuite) }

        let gScheduler = FakeSystemAlarmScheduler(authorizationState: .authorized)
        let gPoster = FakeBackupNotificationPoster(allowed: true)
        let c = RingAlarmController(defaults: gDefaults,
                                    systemAlarmScheduler: gScheduler,
                                    backupNotificationPoster: gPoster)
        c.alarm = RingAlarm(
            isEnabled: true, hour: 7, minute: 0, backupNotification: false, smartWindowMinutes: 0, wakeMode: .alarm
        )
        await c.flushSystemAlarmTasksForTesting()

        let target = try XCTUnwrap(RingAlarmSchedule.nextOccurrence(after: Date(), alarm: c.alarm))
        // Simulate AlarmKit no longer listing the just-fired deadline when the app opens at T+5s.
        if let entry = gScheduler.scheduled.first(where: { abs($0.value.timeIntervalSince(target)) < 1 }) {
            gScheduler.cancel(id: entry.key)
        }
        c.reconcileOnAppOpen(now: target.addingTimeInterval(5))
        await c.flushSystemAlarmTasksForTesting()

        c.evaluate(session: FakeSmartBuzzer(), now: target.addingTimeInterval(10))
        await c.flushSystemAlarmTasksForTesting()

        XCTAssertTrue(gPoster.posted.isEmpty, "must not send bogus fallback notification inside grace window")
        XCTAssertTrue(c.lastOutcome?.contains("Phone alarm triggered") == true, c.lastOutcome ?? "nil")
    }

    func testEarlyFollowUpWithinTwoSecondsOfDeadlineNeverSchedulesPastDeadline() async throws {
        var config = controller.alarm
        config.wakeMode = .both
        config.alarmDelayMinutes = 5
        controller.alarm = config
        await controller.flushSystemAlarmTasksForTesting()

        let target = try XCTUnwrap(RingAlarmSchedule.nextOccurrence(after: Date(), alarm: config))
        let fireAt = target.addingTimeInterval(-1)
        scheduler.resetEvents()

        controller.recordSmartWakeObservation(hr: nil, stepDelta: 5, at: fireAt)
        controller.evaluate(session: FakeSmartBuzzer(), deepHRBaseline: 52, now: fireAt)
        await controller.flushSystemAlarmTasksForTesting()

        let scheduledEarly = scheduler.events.compactMap { event -> Date? in
            if case .schedule(_, let date) = event { return date }
            return nil
        }.first
        let actual = try XCTUnwrap(scheduledEarly)
        XCTAssertLessThanOrEqual(actual, target, "early follow-up must never schedule past the hard deadline")
    }

    func testNewMorningSmartWindowClearsPriorDaySensorSummary() throws {
        // Day 1: record both HR and steps.
        controller.recordSmartWakeObservation(hr: 58, stepDelta: 2, at: at(1, 6, 40))
        let day1 = try XCTUnwrap(controller.smartSensorSummary)
        XCTAssertTrue(day1.contains("HR 58 bpm"), day1)
        XCTAssertTrue(day1.contains("+2 steps"), day1)

        // Day 2: new wake window receives steps only -> Day 1's stale HR must be cleared.
        controller.recordSmartWakeObservation(hr: nil, stepDelta: 1, at: at(2, 6, 35))
        let day2 = try XCTUnwrap(controller.smartSensorSummary)
        XCTAssertFalse(day2.contains("HR 58 bpm"), "prior day's stale HR must be cleared: \(day2)")
        XCTAssertTrue(day2.contains("+1 steps"), day2)
        XCTAssertTrue(day2.contains("1 sample"), day2)
    }

    func testStateDidChangeNotificationFiresWhenAsyncDeadlineScheduleCompletes() async {
        let nSuite = suite + ".notify"
        let nDefaults = UserDefaults(suiteName: nSuite)!
        nDefaults.removePersistentDomain(forName: nSuite)
        defer { nDefaults.removePersistentDomain(forName: nSuite) }

        let nCenter = NotificationCenter()
        let nScheduler = FakeSystemAlarmScheduler(authorizationState: .authorized)
        var firedCount = 0
        let token = nCenter.addObserver(forName: RingAlarmController.stateDidChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                firedCount += 1
            }
        }
        defer { nCenter.removeObserver(token) }

        let c = RingAlarmController(defaults: nDefaults,
                                    systemAlarmScheduler: nScheduler,
                                    notificationCenter: nCenter)
        c.alarm = RingAlarm(
            isEnabled: true, hour: 7, minute: 0, backupNotification: false, smartWindowMinutes: 0, wakeMode: .alarm
        )
        await c.flushSystemAlarmTasksForTesting()

        XCTAssertGreaterThan(firedCount, 0, "stateDidChangeNotification must fire when async deadline scheduling completes")
        XCTAssertFalse(c.requiresBackupNotification())
    }

    func testConfirmedFollowUpAlarmCancelledOnTurnOffTimeEditAndShortcutsClear() async throws {
        enum Action: String, CaseIterable { case turnOff, changeTime, shortcutsClear }
        for action in Action.allCases {
            let aSuite = "\(suite).followup.\(action.rawValue)"
            let aDefaults = UserDefaults(suiteName: aSuite)!
            aDefaults.removePersistentDomain(forName: aSuite)
            defer { aDefaults.removePersistentDomain(forName: aSuite) }

            var now = noon
            let aScheduler = FakeSystemAlarmScheduler(authorizationState: .authorized)
            let c = RingAlarmController(defaults: aDefaults,
                                        systemAlarmScheduler: aScheduler,
                                        nowProvider: { now })
            c.alarm = RingAlarm(
                isEnabled: true, hour: 7, minute: 0, backupNotification: false, smartWindowMinutes: 30, wakeMode: .both, alarmDelayMinutes: 5
            )
            await c.flushSystemAlarmTasksForTesting()

            let target = at(1, 7, 0)
            let fireAt = at(1, 6, 45)
            now = fireAt
            c.recordSmartWakeObservation(hr: nil, stepDelta: 5, at: fireAt)
            c.evaluate(session: FakeSmartBuzzer(), deepHRBaseline: 52, now: fireAt)
            await c.flushSystemAlarmTasksForTesting()

            let followUpAt = try XCTUnwrap(c.pendingPhoneAlarmDate(now: fireAt))
            XCTAssertEqual(followUpAt, fireAt.addingTimeInterval(300))
            let earlyID = try XCTUnwrap(aScheduler.scheduled.first { abs($0.value.timeIntervalSince(followUpAt)) < 1 }?.key)
            XCTAssertTrue(followUpAt < target)

            // Advance to 1 minute after early buzz (follow-up is still 4 min in the future).
            now = fireAt.addingTimeInterval(60)
            aScheduler.resetEvents()

            switch action {
            case .turnOff:
                var edited = c.alarm
                edited.isEnabled = false
                c.alarm = edited
            case .changeTime:
                var edited = c.alarm
                edited.hour = 8
                c.alarm = edited
            case .shortcutsClear:
                c.turnOff()
            }
            await c.flushSystemAlarmTasksForTesting()

            XCTAssertTrue(aScheduler.events.contains(.cancel(earlyID)),
                          "\(action.rawValue): confirmed future follow-up alarm must be cancelled in AlarmKit")
            XCTAssertNil(aScheduler.scheduled[earlyID],
                         "\(action.rawValue): follow-up alarm must no longer be scheduled")
            XCTAssertNil(c.pendingPhoneAlarmDate(now: now),
                         "\(action.rawValue): pending follow-up banner state must be cleared")
            XCTAssertNil(aDefaults.string(forKey: RingAlarmController.Key.systemEarlyAlarmID),
                         "\(action.rawValue): stored early alarm ID must be cleared")
        }
    }

    func testPastFollowUpAlarmIsNotCancelledWhenTurningOffOrEditing() async throws {
        let pSuite = suite + ".past-followup"
        let pDefaults = UserDefaults(suiteName: pSuite)!
        pDefaults.removePersistentDomain(forName: pSuite)
        defer { pDefaults.removePersistentDomain(forName: pSuite) }

        var now = noon
        let pScheduler = FakeSystemAlarmScheduler(authorizationState: .authorized)
        let c = RingAlarmController(defaults: pDefaults,
                                    systemAlarmScheduler: pScheduler,
                                    nowProvider: { now })
        c.alarm = RingAlarm(
            isEnabled: true, hour: 7, minute: 0, backupNotification: false, smartWindowMinutes: 30, wakeMode: .both, alarmDelayMinutes: 5
        )
        await c.flushSystemAlarmTasksForTesting()

        let fireAt = at(1, 6, 45)
        now = fireAt
        c.recordSmartWakeObservation(hr: nil, stepDelta: 5, at: fireAt)
        c.evaluate(session: FakeSmartBuzzer(), deepHRBaseline: 52, now: fireAt)
        await c.flushSystemAlarmTasksForTesting()

        let followUpAt = try XCTUnwrap(c.pendingPhoneAlarmDate(now: fireAt))
        let earlyID = try XCTUnwrap(pScheduler.scheduled.first { abs($0.value.timeIntervalSince(followUpAt)) < 1 }?.key)

        // Advance past the follow-up fire time (alarm is already ringing / past).
        now = followUpAt.addingTimeInterval(60)
        pScheduler.resetEvents()

        var off = c.alarm
        off.isEnabled = false
        c.alarm = off
        await c.flushSystemAlarmTasksForTesting()

        XCTAssertFalse(pScheduler.events.contains(.cancel(earlyID)),
                       "past/ringing follow-up alarm must NEVER be cancelled")
        XCTAssertNotNil(pScheduler.scheduled[earlyID])
        XCTAssertNil(pDefaults.string(forKey: RingAlarmController.Key.systemEarlyAlarmID))
    }

    func testAppOpenOrderAllowsEarlyWakeInAlarmAndBothModes() async throws {
        for mode: RingWakeMode in [.alarm, .both] {
            let mSuite = "\(suite).appopen.\(mode.rawValue)"
            let mDefaults = UserDefaults(suiteName: mSuite)!
            mDefaults.removePersistentDomain(forName: mSuite)
            defer { mDefaults.removePersistentDomain(forName: mSuite) }

            let mScheduler = FakeSystemAlarmScheduler(authorizationState: .authorized)
            var now = noon
            let c = RingAlarmController(defaults: mDefaults,
                                        systemAlarmScheduler: mScheduler,
                                        nowProvider: { now })
            c.alarm = RingAlarm(
                isEnabled: true, hour: 7, minute: 0, backupNotification: false, smartWindowMinutes: 30, wakeMode: mode, alarmDelayMinutes: 5
            )
            await c.flushSystemAlarmTasksForTesting()

            let target = at(1, 7, 0)
            let fireAt = at(1, 6, 45)
            now = fireAt
            c.recordSmartWakeObservation(hr: nil, stepDelta: 5, at: fireAt)
            mScheduler.resetEvents()

            // Exact App.swift .active order: reconcile -> evaluate -> refreshBackupNotification.
            c.reconcileSystemAlarms(now: fireAt)
            c.evaluate(session: FakeSmartBuzzer(), deepHRBaseline: 52, now: fireAt)
            c.refreshBackupNotification()
            await c.flushSystemAlarmTasksForTesting()

            let expectedFireAt = mode == .alarm ? fireAt.addingTimeInterval(2) : fireAt.addingTimeInterval(300)
            let scheduledEarly = mScheduler.scheduled.first { abs($0.value.timeIntervalSince(expectedFireAt)) < 1 }
            XCTAssertNotNil(scheduledEarly, "\(mode.rawValue): early phone alarm must fire at \(expectedFireAt), not deadline \(target)")
            XCTAssertNotEqual(c.lastOutcome, "Scheduling phone alarm…", "\(mode.rawValue): outcome must not stall on scheduling")
            if mode == .both {
                XCTAssertEqual(c.pendingPhoneAlarmDate(now: fireAt), expectedFireAt)
                XCTAssertTrue(c.lastOutcome?.contains("Phone alarm follows in 5 min") == true, c.lastOutcome ?? "nil")
            } else {
                XCTAssertTrue(c.lastOutcome?.contains("Phone alarm triggered") == true, c.lastOutcome ?? "nil")
            }
        }
    }

    func testReconcileSkipsAlarmKitQueriesWhenOffOrBuzzWithNothingTracked() {
        for config in [
            RingAlarm(isEnabled: false, hour: 7, minute: 0, wakeMode: .alarm),
            RingAlarm(isEnabled: true, hour: 7, minute: 0, wakeMode: .buzz),
        ] {
            let qSuite = "\(suite).query.\(config.isEnabled).\(config.wakeMode.rawValue)"
            let qDefaults = UserDefaults(suiteName: qSuite)!
            qDefaults.removePersistentDomain(forName: qSuite)
            defer { qDefaults.removePersistentDomain(forName: qSuite) }

            let qCenter = NotificationCenter()
            let qScheduler = FakeSystemAlarmScheduler(authorizationState: .authorized)
            let c = RingAlarmController(defaults: qDefaults,
                                        systemAlarmScheduler: qScheduler,
                                        notificationCenter: qCenter)
            c.alarm = config
            qScheduler.resetEvents()

            c.reconcileSystemAlarms()
            c.reconcileOnAppOpen()
            qCenter.post(name: NSNotification.Name.NSSystemTimeZoneDidChange, object: nil)

            XCTAssertEqual(qScheduler.scheduledAlarmIDsQueryCount, 0,
                           "must not query AlarmKit when alarm is off or .buzz with nothing tracked")
            XCTAssertTrue(qScheduler.events.isEmpty)
        }
    }

    func testReconcilePrunesStaleTrackedIDsAfterRestoreToNewPhone() async {
        let rSuite = suite + ".restore-prune"
        let rDefaults = UserDefaults(suiteName: rSuite)!
        rDefaults.removePersistentDomain(forName: rSuite)
        defer { rDefaults.removePersistentDomain(forName: rSuite) }

        let rScheduler = FakeSystemAlarmScheduler(authorizationState: .authorized)
        let c = RingAlarmController(defaults: rDefaults, systemAlarmScheduler: rScheduler)
        c.alarm = RingAlarm(
            isEnabled: true, hour: 7, minute: 0, backupNotification: false, smartWindowMinutes: 0, wakeMode: .alarm
        )
        await c.flushSystemAlarmTasksForTesting()
        XCTAssertEqual(c.scheduledDeadlineAlarmCount(), 7)
        XCTAssertFalse(c.requiresBackupNotification())

        // Simulate restore onto a new phone: UserDefaults keeps 7 tracked IDs while AlarmKit holds 0.
        rScheduler.clearScheduledWithoutEvents()
        rScheduler.failAllSchedules = true
        c.reconcileOnAppOpen()
        await c.flushSystemAlarmTasksForTesting()

        XCTAssertEqual(c.scheduledDeadlineAlarmCount(), 0, "stale tracked IDs missing from AlarmKit must be pruned")
        XCTAssertTrue(c.requiresBackupNotification(), "backup alert must be forced on when restored phone has 0 alarms")

        rScheduler.failAllSchedules = false
        c.reconcileOnAppOpen()
        await c.flushSystemAlarmTasksForTesting()

        XCTAssertEqual(rScheduler.scheduled.count, 7)
        XCTAssertFalse(c.requiresBackupNotification())
    }

    func testEarlyScheduleFailureAfterMidFlightEditIgnoresStaleCatch() async throws {
        let eSuite = suite + ".stale-catch"
        let eDefaults = UserDefaults(suiteName: eSuite)!
        eDefaults.removePersistentDomain(forName: eSuite)
        defer { eDefaults.removePersistentDomain(forName: eSuite) }

        let eScheduler = FakeSystemAlarmScheduler(authorizationState: .authorized)
        let ePoster = FakeBackupNotificationPoster(allowed: true)
        var now = noon
        let c = RingAlarmController(defaults: eDefaults,
                                    systemAlarmScheduler: eScheduler,
                                    backupNotificationPoster: ePoster,
                                    nowProvider: { now })
        c.alarm = RingAlarm(
            isEnabled: true, hour: 7, minute: 0, backupNotification: false, smartWindowMinutes: 30, wakeMode: .both, alarmDelayMinutes: 5
        )
        await c.flushSystemAlarmTasksForTesting()

        let fireAt = at(1, 6, 45)
        now = fireAt
        var resumeFailure: CheckedContinuation<Void, Never>?
        var didEnterSchedule: CheckedContinuation<Void, Never>?
        eScheduler.suspendScheduleHandler = { _, _ in
            didEnterSchedule?.resume()
            didEnterSchedule = nil
            await withCheckedContinuation { cont in
                resumeFailure = cont
            }
            throw FakeSystemAlarmScheduler.ScheduleFailure()
        }

        let buzzer = FakeSmartBuzzer()
        c.recordSmartWakeObservation(hr: nil, stepDelta: 5, at: fireAt)
        let entered = Task { @MainActor in
            await withCheckedContinuation { cont in
                didEnterSchedule = cont
                c.evaluate(session: buzzer, deepHRBaseline: 52, now: fireAt)
            }
        }
        await entered.value

        // Edit the alarm to 8:00 while the 7:00 early AlarmKit schedule is still in flight.
        eScheduler.suspendScheduleHandler = nil
        var edited = c.alarm
        edited.hour = 8
        c.alarm = edited
        for _ in 0..<200 where eScheduler.scheduled.count < 7 {
            try await Task.sleep(for: .milliseconds(5))
        }
        await Task.yield()
        XCTAssertEqual(eScheduler.scheduled.count, 7)
        let outcomeBefore = c.lastOutcome
        XCTAssertFalse(c.requiresBackupNotification(now: now))

        // Now let the stale 7:00 early schedule throw.
        resumeFailure?.resume()
        resumeFailure = nil
        await c.flushSystemAlarmTasksForTesting()

        XCTAssertTrue(ePoster.posted.isEmpty, "stale catch must not post a fallback notification")
        XCTAssertEqual(c.lastOutcome, outcomeBefore, "stale catch must not overwrite outcome")
        XCTAssertFalse(c.requiresBackupNotification(now: now), "stale catch must not flip failure flag for the new schedule")
    }
}
