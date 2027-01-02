import Foundation
import SwiftUI
import UserNotifications
import OpenCircuitKit
import os
#if canImport(AlarmKit)
import AlarmKit
#endif

#if canImport(AlarmKit)
@available(iOS 26.0, *)
private struct SmartAlarmMetadata: AlarmMetadata {}
#endif

/// Authorization state for the optional iOS 26+ AlarmKit phone alarm.
enum RingSystemAlarmAuthState: Equatable {
    case unsupported
    case notDetermined
    case authorized
    case denied
}

/// Abstracts immediate fallback notifications so outcome copy only claims a backup alert was sent
/// when notifications are actually allowed and delivered to the notification center.
@MainActor
protocol RingBackupNotificationPoster: AnyObject {
    func postImmediate(identifier: String, content: UNMutableNotificationContent) async -> Bool
}

private final class NoOpRingBackupNotificationPoster: RingBackupNotificationPoster {
    func postImmediate(identifier: String, content: UNMutableNotificationContent) async -> Bool { false }
}

private final class LiveRingBackupNotificationPoster: RingBackupNotificationPoster {
    func postImmediate(identifier: String, content: UNMutableNotificationContent) async -> Bool {
        let center = UNUserNotificationCenter.current()
        let status = await center.notificationSettings().authorizationStatus
        switch status {
        case .authorized, .provisional, .ephemeral:
            break
        case .notDetermined, .denied:
            return false
        @unknown default:
            return false
        }
        do {
            try await center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
            return true
        } catch {
            return false
        }
    }
}

/// Abstracts AlarmKit so `RingAlarmController` can be tested deterministically without OS prompts.
@MainActor
protocol RingSystemAlarmScheduler: AnyObject {
    var authorizationState: RingSystemAlarmAuthState { get }
    func requestAuthorization() async -> Bool
    func scheduleFixed(id: UUID, title: String, fireAt: Date) async throws
    func cancel(id: UUID)
    /// Returns the IDs AlarmKit currently holds, or `nil` if the query threw (so callers don't
    /// mistake a transient error for missing alarms).
    func scheduledAlarmIDs() -> Set<UUID>?
}

private final class NoOpRingSystemAlarmScheduler: RingSystemAlarmScheduler {
    var authorizationState: RingSystemAlarmAuthState { .unsupported }
    func requestAuthorization() async -> Bool { false }
    func scheduleFixed(id: UUID, title: String, fireAt: Date) async throws {}
    func cancel(id: UUID) {}
    func scheduledAlarmIDs() -> Set<UUID>? { [] }
}

private final class LiveRingSystemAlarmScheduler: RingSystemAlarmScheduler {
    var authorizationState: RingSystemAlarmAuthState {
#if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            switch AlarmManager.shared.authorizationState {
            case .authorized: return .authorized
            case .notDetermined: return .notDetermined
            case .denied: return .denied
            @unknown default: return .denied
            }
        }
#endif
        return .unsupported
    }

    func requestAuthorization() async -> Bool {
#if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            return (try? await AlarmManager.shared.requestAuthorization()) == .authorized
        }
#endif
        return false
    }

    func scheduleFixed(id: UUID, title: String, fireAt: Date) async throws {
#if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            let attributes = Self.makeAlarmAttributes(title: title)
            _ = try await AlarmManager.shared.schedule(id: id,
                                                         configuration: .alarm(schedule: .fixed(fireAt),
                                                                               attributes: attributes))
        }
#endif
    }

    func cancel(id: UUID) {
#if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            try? AlarmManager.shared.cancel(id: id)
        }
#endif
    }

    func scheduledAlarmIDs() -> Set<UUID>? {
#if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            guard let alarms = try? AlarmManager.shared.alarms else { return nil }
            return Set(alarms.map(\.id))
        }
#endif
        return []
    }

#if canImport(AlarmKit)
    @available(iOS 26.0, *)
    private static func makeAlarmAttributes(title: String) -> AlarmAttributes<SmartAlarmMetadata> {
        let alert: AlarmPresentation.Alert
        if #available(iOS 26.1, *) {
            alert = AlarmPresentation.Alert(title: LocalizedStringResource(stringLiteral: title))
        } else {
            alert = AlarmPresentation.Alert(
                title: LocalizedStringResource(stringLiteral: title),
                stopButton: AlarmButton(text: LocalizedStringResource(stringLiteral: String(localized: "Stop")), textColor: .white, systemImageName: "stop.fill")
            )
        }
        return AlarmAttributes<SmartAlarmMetadata>(
            presentation: AlarmPresentation(alert: alert),
            tintColor: .indigo
        )
    }
#endif
}

/// One confirmed AlarmKit deadline occurrence stored with its own unique UUID so scheduling
/// tomorrow's alarm never cancels an alarm that is currently ringing.
private struct ScheduledSystemAlarm: Codable, Equatable {
    let id: UUID
    let fireAt: Date
}

/// What the alarm needs from the ring to buzz it: `RingSession` in the app, a fake in the tests.
@MainActor
protocol RingAlarmBuzzer: AnyObject {
    var supportsVibration: Bool { get }
    var lastVibrationBlock: RingAlarmBlock? { get }
    func vibrateBurst(_ pattern: VibrationPattern, count: Int, spacing: TimeInterval) -> Bool
}

extension RingSession: RingAlarmBuzzer {}

/// `RingAlarmController.decide` / `decideSmart`: the Kit's decision, plus the one-shot's end (decision 52g).
enum RingAlarmStep: Equatable {
    case idle
    case monitoring(scheduled: Date)
    case fireEarly(scheduled: Date, earlyBy: TimeInterval, reason: RingSmartWakeReason)
    case fire(scheduled: Date, lateBy: TimeInterval)
    case missed(scheduled: Date)
    /// A one-shot whose occurrence was already handled: turn it off, no buzz.
    case expired
}

/// Owns the vibrating wake-up alarm: where it's stored, when it fires, and what to tell the user
/// when it doesn't.
///
/// ══ WHY THIS IS SHAPED THE WAY IT IS ══
///
/// iOS will not run our code at a wall-clock instant in the background — no surviving timer, and a
/// delivered local notification doesn't execute anything. See the header of `RingAlarm.swift` for
/// the full argument. The consequence for this file is a two-track design:
///
///   • The BUZZ is opportunistic. `evaluate` is called from every scrap of runtime the app gets —
///     the keepalive tick, a CoreBluetooth background wake, scene activation, the BGTask — and
///     fires on the first one at or after the alarm time. Accuracy is bounded by how often the
///     ring pushes a frame, not by a clock we own.
///   • The NOTIFICATION is guaranteed. `UNCalendarNotificationTrigger` is scheduled by the OS and
///     fires regardless of what our process is doing. It defaults ON because it is the only half
///     of this feature that can actually be promised to someone who needs to wake up.
///
/// State is UserDefaults, not SwiftData, and deliberately: this is one small struct with no
/// relationships and no queries, and every SwiftData schema change on this project owes a
/// migration rehearsal on real hardware (docs/RUNBOOK_SCHEMA_MIGRATION_REHEARSAL.md — a past build
/// deleted every raw history row on upgrade). An alarm clock is not worth that risk surface.
@MainActor
final class RingAlarmController {
    static let shared = RingAlarmController()

    private let log = Logger(subsystem: "com.standardsoftwaresolutions.opencircuit", category: "alarm")
    private let defaults: UserDefaults
    private let systemAlarmScheduler: any RingSystemAlarmScheduler
    private let backupNotificationPoster: any RingBackupNotificationPoster
    private let calendarProvider: () -> Calendar
    private let nowProvider: () -> Date
    private let notificationCenter: NotificationCenter
    private nonisolated(unsafe) var timeZoneObserver: (any NSObjectProtocol)?

    /// Posted on `notificationCenter` whenever persisted alarm/deadline/sensor state changes
    /// asynchronously or externally, so open views refresh without polling.
    static let stateDidChangeNotification = Notification.Name("RingAlarmController.stateDidChange")

    enum Key {
        static let alarm = "alarm.ring.config"
        /// The SCHEDULED time of the last occurrence we acted on — fired or recorded missed. Storing
        /// the occurrence (not the moment we acted) is what makes firing idempotent across the many
        /// wake-ups one morning produces.
        static let lastHandled = "alarm.ring.lastHandledOccurrence"
        static let lastOutcome = "alarm.ring.lastOutcome"
        static let lastOutcomeAt = "alarm.ring.lastOutcomeAt"
        /// Mirror app notifications onto the ring's motor. OFF by default — this is an opt-in
        /// haptic, and a ring that starts buzzing after an update is a support ticket.
        static let buzzAlerts = "vibration.buzzAlerts"
        /// A Shortcuts "Once" alarm (#260, decision 52g): the one occurrence it fires for. Absent for
        /// every repeating alarm, so an alarm set on the screen behaves exactly as before.
        static let oneShot = "alarm.ring.oneShotOccurrence.v1"
        /// Legacy single deadline slot from earlier builds (cleaned up on refresh if strictly future).
        static let systemDeadlineAlarmID = "alarm.ring.system.deadlineID"
        static let systemDeadlineAlarmAt = "alarm.ring.system.deadlineAt"
        /// Multi-occurrence AlarmKit deadlines (each occurrence owns its own UUID).
        static let systemDeadlines = "alarm.ring.system.deadlines.v2"
        static let systemEarlyAlarmID = "alarm.ring.system.earlyID"
        static let systemEarlyAlarmAt = "alarm.ring.system.earlyAt"
        static let smartSampleTarget = "alarm.ring.smart.sampleTarget"
        static let smartLastHR = "alarm.ring.smart.lastHR"
        static let smartLastHRAt = "alarm.ring.smart.lastHRAt"
        static let smartLastStepDelta = "alarm.ring.smart.lastStepDelta"
        static let smartLastStepAt = "alarm.ring.smart.lastStepAt"
    }

    /// Identifier for the OS-scheduled backup alert.
    private static let notificationID = "alarm.ring.backup"
    /// Identifier for the immediate notification posted when smart wake fires early or AlarmKit fails.
    private static let smartNotificationID = "alarm.ring.smart"
    /// How many upcoming deadline occurrences to pre-arm in AlarmKit for repeating alarms.
    private static let deadlineHorizonCount = 7
    /// The backup alert's text (held to `NotificationBudget` by `AllNotificationsFitTests`).
    nonisolated static let backupCopy = (title: String(localized: "Alarm"), body: String(localized: "Time to wake up."))
    /// Title used for early AlarmKit smart wake alarms.
    nonisolated static let smartWakeTitle = String(localized: "Smart Alarm")

    /// Copy for immediate fallback notifications when AlarmKit isn't confirmed (held to `NotificationBudget`).
    nonisolated static func smartWakeNotificationCopy(for reason: RingSmartWakeReason?) -> (title: String, body: String) {
        switch reason {
        case .motionStir:
            return (smartWakeTitle, String(localized: "You moved — time to wake up."))
        case .heartRateRise:
            return (smartWakeTitle, String(localized: "Your heart rate rose — time to wake up."))
        case nil:
            return (smartWakeTitle, String(localized: "Time to wake up."))
        }
    }

    /// In-memory physiological observations collected during the current smart wake window.
    private var smartSamples: [RingSmartWakeSample] = []
    private var smartSampleTarget: Date?
    private static let maxSmartSamples = 60

    /// Tracks async AlarmKit calls so tests can await completion deterministically.
    private var systemAlarmTasks: [UUID: Task<Void, Never>] = [:]
    /// Monotonic token so stale async deadline refreshes never cancel or persist obsolete state.
    private var deadlineRefreshGeneration = 0
    /// True after an AlarmKit schedule attempt fails until a subsequent schedule succeeds.
    private var lastSystemAlarmScheduleFailed = false

    init(defaults: UserDefaults = .standard,
         systemAlarmScheduler: (any RingSystemAlarmScheduler)? = nil,
         backupNotificationPoster: (any RingBackupNotificationPoster)? = nil,
         calendarProvider: @escaping () -> Calendar = { .autoupdatingCurrent },
         nowProvider: @escaping () -> Date = { Date() },
         notificationCenter: NotificationCenter = .default) {
        self.defaults = defaults
        self.calendarProvider = calendarProvider
        self.nowProvider = nowProvider
        self.notificationCenter = notificationCenter
        if let systemAlarmScheduler {
            self.systemAlarmScheduler = systemAlarmScheduler
        } else if defaults === UserDefaults.standard {
            self.systemAlarmScheduler = LiveRingSystemAlarmScheduler()
        } else {
            self.systemAlarmScheduler = NoOpRingSystemAlarmScheduler()
        }
        if let backupNotificationPoster {
            self.backupNotificationPoster = backupNotificationPoster
        } else if defaults === UserDefaults.standard {
            self.backupNotificationPoster = LiveRingBackupNotificationPoster()
        } else {
            self.backupNotificationPoster = NoOpRingBackupNotificationPoster()
        }
        self.timeZoneObserver = notificationCenter.addObserver(
            forName: NSNotification.Name.NSSystemTimeZoneDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleTimeZoneChange()
            }
        }
    }

    deinit {
        if let timeZoneObserver {
            notificationCenter.removeObserver(timeZoneObserver)
        }
    }

    /// Current AlarmKit authorization state.
    var systemAlarmAuthState: RingSystemAlarmAuthState {
        systemAlarmScheduler.authorizationState
    }

    /// Runtime wake mode: honors saved `wakeMode` only while AlarmKit is `.authorized`, otherwise
    /// falls back to `.buzz` without overwriting the saved mode so `requiresBackupNotification`
    /// keeps forcing the OS backup alert on until permission returns.
    func effectiveWakeMode(for alarm: RingAlarm? = nil) -> RingWakeMode {
        let a = alarm ?? self.alarm
        return systemAlarmAuthState == .authorized ? a.wakeMode : .buzz
    }

    private func notifyStateChanged() {
        notificationCenter.post(name: Self.stateDidChangeNotification, object: self)
    }

    private func setLastSystemAlarmScheduleFailed(_ failed: Bool) {
        guard lastSystemAlarmScheduleFailed != failed else { return }
        lastSystemAlarmScheduleFailed = failed
        notifyStateChanged()
    }

    /// Explicitly request AlarmKit permission (only invoked by user tap in UI, never automatically).
    func requestSystemAlarmAuthorization() async -> Bool {
        let granted = await systemAlarmScheduler.requestAuthorization()
        refreshBackupNotification(for: alarm)
        if granted {
            let now = nowProvider()
            refreshSystemAlarm(for: alarm, oneShot: oneShotOccurrence, after: now, preserveEarlyAlarm: true, now: now)
        }
        notifyStateChanged()
        return granted
    }

    /// Awaits all in-flight AlarmKit scheduling tasks (used by unit tests).
    func flushSystemAlarmTasksForTesting() async {
        while !systemAlarmTasks.isEmpty {
            let pending = Array(systemAlarmTasks.values)
            for task in pending {
                await task.value
            }
        }
    }

    // MARK: - Stored configuration

    var alarm: RingAlarm {
        get {
            guard let data = defaults.data(forKey: Key.alarm),
                  let decoded = try? JSONDecoder().decode(RingAlarm.self, from: data) else {
                return RingAlarm()
            }
            return decoded
        }
        set {
            // A one-shot stays one only while its time, days and on/off are untouched: a pattern or
            // backup-alert change keeps it, a schedule edit makes it an ordinary alarm.
            let old = alarm
            let keep = oneShotOccurrence.flatMap { occurrence in
                (old.hour, old.minute, old.weekdays, old.isEnabled)
                    == (newValue.hour, newValue.minute, newValue.weekdays, newValue.isEnabled) ? occurrence : nil
            }
            store(newValue, oneShot: keep)
        }
    }

    /// Stores the alarm and its one-shot occurrence (nil: repeating), then re-places the backup alert.
    private func store(_ newValue: RingAlarm, oneShot: Date?, preservePendingPhoneAlarm: Bool = false) {
        guard let data = try? JSONEncoder().encode(newValue) else { return }
        defaults.set(data, forKey: Key.alarm)
        if let oneShot {
            defaults.set(oneShot.timeIntervalSince1970, forKey: Key.oneShot)
        } else {
            defaults.removeObject(forKey: Key.oneShot)
        }
        // Changing the time must not leave the OLD occurrence looking unhandled (which would
        // fire the moment the user finished editing) nor the new one looking handled.
        let now = nowProvider()
        defaults.set(now.timeIntervalSince1970, forKey: Key.lastHandled)
        smartSamples.removeAll()
        smartSampleTarget = nil
        if newValue.wakeMode == .buzz || !newValue.isEnabled {
            setLastSystemAlarmScheduleFailed(false)
        }
        let schedulingAsync = refreshSystemAlarm(for: newValue, oneShot: oneShot, after: now, preserveEarlyAlarm: preservePendingPhoneAlarm, now: now)
        if newValue.backupNotification || !schedulingAsync {
            refreshBackupNotification(for: newValue)
        }
    }

    /// The one occurrence a Shortcuts "Once" alarm fires for; nil for a repeating alarm.
    var oneShotOccurrence: Date? {
        let t = defaults.double(forKey: Key.oneShot)
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }

    /// Shortcuts' Set Wake Alarm (#260, decision 52g): the time, days and on, keeping the person's
    /// pattern, burst and backup-alert settings. `once`: fire for the first occurrence after `now` only
    /// (`oneShotOccurrence`), then turn off; the days are that occurrence's weekday.
    /// Returns the alarm as stored and its one-shot occurrence.
    @discardableResult
    func setFromShortcut(hour: Int, minute: Int, weekdays: Set<Int>, once: Bool, now: Date = Date(),
                         calendar: Calendar = .current) -> (alarm: RingAlarm, oneShot: Date?) {
        var next = alarm
        next.isEnabled = true
        next.hour = hour
        next.minute = minute
        var oneShot: Date?
        if once, let occurrence = Self.oneShotOccurrence(hour: hour, minute: minute, after: now, calendar: calendar) {
            oneShot = occurrence
            next.weekdays = [calendar.component(.weekday, from: occurrence)]
        } else {
            next.weekdays = weekdays
        }
        store(next, oneShot: oneShot)
        return (next, oneShot)
    }

    /// Turns the alarm off (Shortcuts' Clear, or a one-shot that is done), keeping everything else.
    func turnOff(preservePendingPhoneAlarm: Bool = false) {
        var off = alarm
        off.isEnabled = false
        store(off, oneShot: nil, preservePendingPhoneAlarm: preservePendingPhoneAlarm)
    }

    /// The first `hour:minute` strictly after `now` (decision 52g: "the first at or after the moment it was
    /// set"; the minute's own start, 07:00:00, is before a moment like 07:00:20). The strap's request does
    /// the same (`Calendar.nextDate(after:)`, `StrapWakeAlarmPlanner.isExpired`), so a Once set inside its own
    /// minute goes to the next day on both devices (review-261b S-B: it was stored for this minute and,
    /// with `lastHandled` stamped at the set, expired unbuzzed).
    static func oneShotOccurrence(hour: Int, minute: Int, after now: Date, calendar: Calendar) -> Date? {
        guard let today = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: now) else { return nil }
        if today > now { return today }
        guard let tomorrow = calendar.date(byAdding: .day, value: 1, to: now) else { return nil }
        return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: tomorrow)
    }

    /// The Kit's `RingAlarmSchedule.decide` for a repeating alarm, unchanged. A one-shot fires for its
    /// one occurrence only, within the same grace, and never for a later one (decision 52g, after 52e):
    /// past the grace it is missed, and once handled it is expired. Either way it then turns off.
    static func decide(alarm: RingAlarm, oneShot: Date?, now: Date, lastHandledAt: Date?,
                       grace: TimeInterval = RingAlarmSchedule.defaultGrace,
                       calendar: Calendar = .current) -> RingAlarmStep {
        guard let oneShot else {
            switch RingAlarmSchedule.decide(alarm: alarm, now: now, lastHandledAt: lastHandledAt, grace: grace,
                                            calendar: calendar) {
            case .idle: return .idle
            case .fire(let scheduled, let lateBy): return .fire(scheduled: scheduled, lateBy: lateBy)
            case .missed(let scheduled): return .missed(scheduled: scheduled)
            }
        }
        guard alarm.isEnabled, now >= oneShot else { return .idle }
        if let lastHandledAt, lastHandledAt >= oneShot { return .expired }
        let lateBy = now.timeIntervalSince(oneShot)
        return lateBy <= grace ? .fire(scheduled: oneShot, lateBy: lateBy) : .missed(scheduled: oneShot)
    }

    /// Smart-wake-aware decision matching `decide(...)` at and past the deadline, while checking
    /// `RingSmartWakeDetector` inside `[scheduled - smartWindow, scheduled)`.
    static func decideSmart(alarm: RingAlarm,
                            oneShot: Date?,
                            now: Date,
                            lastHandledAt: Date?,
                            samples: [RingSmartWakeSample],
                            deepHRBaseline: Double?,
                            grace: TimeInterval = RingAlarmSchedule.defaultGrace,
                            calendar: Calendar = .current) -> RingAlarmStep {
        guard let oneShot else {
            switch RingAlarmSchedule.decideSmart(alarm: alarm,
                                                 now: now,
                                                 lastHandledAt: lastHandledAt,
                                                 samples: samples,
                                                 deepHRBaseline: deepHRBaseline,
                                                 grace: grace,
                                                 calendar: calendar) {
            case .idle: return .idle
            case .monitoring(let scheduled): return .monitoring(scheduled: scheduled)
            case .fireEarly(let scheduled, let earlyBy, let reason):
                return .fireEarly(scheduled: scheduled, earlyBy: earlyBy, reason: reason)
            case .fire(let scheduled, let lateBy): return .fire(scheduled: scheduled, lateBy: lateBy)
            case .missed(let scheduled): return .missed(scheduled: scheduled)
            }
        }
        guard alarm.isEnabled else { return .idle }
        if now >= oneShot {
            if let lastHandledAt, lastHandledAt >= oneShot { return .expired }
            let lateBy = now.timeIntervalSince(oneShot)
            return lateBy <= grace ? .fire(scheduled: oneShot, lateBy: lateBy) : .missed(scheduled: oneShot)
        }
        guard alarm.smartWindow > 0 else { return .idle }
        if let lastHandledAt, lastHandledAt >= oneShot { return .idle }
        let remaining = oneShot.timeIntervalSince(now)
        guard remaining > 0, remaining <= alarm.smartWindow else { return .idle }
        let windowStart = oneShot.addingTimeInterval(-alarm.smartWindow)
        if let reason = RingSmartWakeDetector.detectLightSleep(samples: samples,
                                                               windowStart: windowStart,
                                                               deepHRBaseline: deepHRBaseline) {
            return .fireEarly(scheduled: oneShot, earlyBy: remaining, reason: reason)
        }
        return .monitoring(scheduled: oneShot)
    }

    private var lastHandledOccurrence: Date? {
        let t = defaults.double(forKey: Key.lastHandled)
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }

    private func markHandled(_ occurrence: Date) {
        defaults.set(occurrence.timeIntervalSince1970, forKey: Key.lastHandled)
    }

    /// A one-line, plain-language account of what the alarm last did — including the failures.
    /// Shown in settings; a wake-up alarm that stays silent without explanation is the worst
    /// outcome this feature has, so the explanation is part of the feature.
    var lastOutcome: String? { defaults.string(forKey: Key.lastOutcome) }

    private func setOutcome(_ text: String) {
        defaults.set(text, forKey: Key.lastOutcome)
        defaults.set(Date().timeIntervalSince1970, forKey: Key.lastOutcomeAt)
        notifyStateChanged()
    }

    var lastOutcomeAt: Date? {
        let t = defaults.double(forKey: Key.lastOutcomeAt)
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }

    private func effectiveDeadlineReference(now: Date) -> Date {
        guard let lastHandled = lastHandledOccurrence else { return now }
        // If early replacement failed (or is still in flight), today's deadline remains in
        // trackedDeadlines as the safety net — keep `reference = now` so reconciliation never cancels it.
        if lastHandled > now, hasConfirmedDeadline(for: lastHandled) {
            return now
        }
        return max(now, lastHandled)
    }

    /// Reconciles persisted AlarmKit deadlines against what AlarmKit actually holds and what the
    /// current alarm + time zone expect, re-arming any missing future occurrences (e.g. after a
    /// scheduling failure followed by restart, a permission re-grant in Settings, or a time zone change).
    func reconcileSystemAlarms(now: Date = Date()) {
        let a = alarm
        let tracked = loadTrackedDeadlines()
        let hasLegacy = defaults.string(forKey: Key.systemDeadlineAlarmID) != nil
        if (!a.isEnabled || a.wakeMode == .buzz) && tracked.isEmpty && !hasLegacy {
            return
        }
        let oneShot = oneShotOccurrence
        let reference = effectiveDeadlineReference(now: now)
        let recentCutoff = now.addingTimeInterval(-RingAlarmSchedule.defaultGrace)
        if let liveIDs = systemAlarmScheduler.scheduledAlarmIDs() {
            let pruned = tracked.filter { ($0.fireAt <= now && $0.fireAt > recentCutoff) || liveIDs.contains($0.id) }
            if pruned.count != tracked.count {
                saveTrackedDeadlines(pruned, now: now)
            }
        }
        refreshSystemAlarm(for: a, oneShot: oneShot, after: reference, preserveEarlyAlarm: true, now: now)
    }

    /// App-open reconciliation: re-arms missing phone alarms and refreshes the OS backup alert.
    func reconcileOnAppOpen(now: Date = Date()) {
        reconcileSystemAlarms(now: now)
        refreshBackupNotification()
    }

    /// Time-zone reconciliation: moves `.fixed` phone alarms to the new local wall clock.
    func handleTimeZoneChange(now: Date = Date()) {
        reconcileSystemAlarms(now: now)
        refreshBackupNotification()
    }

    /// The next time the alarm is set to go off, for the settings screen.
    func nextFireDate(now: Date = Date()) -> Date? {
        let a = alarm
        guard a.isEnabled else { return nil }
        if let oneShot = oneShotOccurrence { return oneShot > now ? oneShot : nil }
        return RingAlarmSchedule.nextOccurrence(after: now, alarm: a, calendar: calendarProvider())
    }

    // MARK: - Firing

    /// Decide and act. Cheap, idempotent, and safe to call from anywhere that has runtime — that
    /// is the whole strategy: we can't pick the moment, so we take every moment offered.
    func evaluate(session: (any RingAlarmBuzzer)?,
                  deepHRBaseline: Double? = nil,
                  now: Date = Date()) {
        let a = alarm
        let oneShot = oneShotOccurrence
        switch Self.decideSmart(alarm: a,
                                oneShot: oneShot,
                                now: now,
                                lastHandledAt: lastHandledOccurrence,
                                samples: smartSamples,
                                deepHRBaseline: deepHRBaseline,
                                calendar: calendarProvider()) {
        case .idle, .monitoring:
            return

        case .expired:
            turnOff()
            log.notice("one-shot alarm already handled; turned off")

        case .missed(let scheduled):
            markHandled(scheduled)
            smartSamples.removeAll()
            smartSampleTarget = nil
            setOutcome(String(localized: "Missed the \(Self.clock(scheduled)) alarm — the app got no chance to run near that time, so the ring was never told to buzz."))
            log.notice("alarm MISSED for \(scheduled, privacy: .public) — no runtime inside the grace window")
            if oneShot != nil {
                turnOff()   // a one-shot never fires for a later occurrence (52g)
            } else if a.wakeMode != .buzz {
                refreshSystemAlarm(for: a, oneShot: nil, after: scheduled, preserveEarlyAlarm: true, now: now)
            }

        case .fireEarly(let scheduled, let earlyBy, let reason):
            let mode = effectiveWakeMode(for: a)
            let buzz = mode != .alarm
            let ringPhone = mode != .buzz
            if buzz {
                guard let session, session.supportsVibration else {
                    setOutcome(String(localized: "Waiting to buzz the \(Self.clock(scheduled)) alarm — no Gen 3 ring connected yet."))
                    return
                }
                guard session.vibrateBurst(a.pattern,
                                           count: a.clampedBurstCount,
                                           spacing: a.clampedBurstSpacing) else {
                    setOutcome(Self.blockedMessage(session.lastVibrationBlock, scheduled: scheduled))
                    log.notice("smart alarm blocked (\(session.lastVibrationBlock?.rawValue ?? "unknown", privacy: .public)) — will retry")
                    return
                }
            }
            markHandled(scheduled)
            smartSamples.removeAll()
            smartSampleTarget = nil
            let rawDelay = (mode == .both) ? a.alarmDelay : 0
            let effectiveDelay = min(rawDelay, max(0, scheduled.timeIntervalSince(now)))
            let shownDelayMinutes = effectiveDelay >= 60 ? Int((effectiveDelay / 60).rounded()) : 0
            if !ringPhone {
                setOutcome(Self.earlyFiredMessage(scheduled: scheduled,
                                                  earlyBy: earlyBy,
                                                  reason: reason,
                                                  bursts: a.clampedBurstCount,
                                                  mode: .buzz,
                                                  delayMinutes: 0))
                log.notice("smart alarm FIRED early for \(scheduled, privacy: .public), \(Int(earlyBy), privacy: .public)s early (\(reason.rawValue, privacy: .public), mode=buzz, saved=\(a.wakeMode.rawValue, privacy: .public))")
                if oneShot != nil {
                    turnOff()
                }
                return
            }

            let buzzConfirmedOutcome = Self.earlyFiredMessage(scheduled: scheduled,
                                                              earlyBy: earlyBy,
                                                              reason: reason,
                                                              bursts: a.clampedBurstCount,
                                                              mode: .buzz,
                                                              delayMinutes: 0)
            // Honest synchronous state before AlarmKit confirms scheduling.
            if mode == .both {
                setOutcome(buzzConfirmedOutcome)
            } else {
                setOutcome(String(localized: "Scheduling phone alarm…"))
            }
            log.notice("smart alarm FIRED early for \(scheduled, privacy: .public), \(Int(earlyBy), privacy: .public)s early (\(reason.rawValue, privacy: .public), mode=\(mode.rawValue, privacy: .public), delay=\(Int(effectiveDelay), privacy: .public)s)")
            scheduleEarlyPhoneAlarm(for: a,
                                    mode: mode,
                                    scheduled: scheduled,
                                    earlyBy: earlyBy,
                                    reason: reason,
                                    delay: effectiveDelay,
                                    shownDelayMinutes: shownDelayMinutes,
                                    isOneShot: oneShot != nil,
                                    buzzConfirmedOutcome: buzzConfirmedOutcome,
                                    referenceNow: now)
            // Keep a one-shot alarm enabled until `scheduleEarlyPhoneAlarm` confirms the follow-up;
            // turning it off here would cancel the original deadline before the replacement exists.

        case .fire(let scheduled, let lateBy):
            let mode = effectiveWakeMode(for: a)
            let buzz = mode != .alarm
            let phoneConfirmed = hasConfirmedDeadline(for: scheduled)
            if buzz {
                guard let session, session.supportsVibration else {
                    // Don't mark handled: a ring may reconnect inside the grace window and still make it.
                    setOutcome(String(localized: "Waiting to buzz the \(Self.clock(scheduled)) alarm — no Gen 3 ring connected yet."))
                    return
                }
                guard session.vibrateBurst(a.pattern,
                                           count: a.clampedBurstCount,
                                           spacing: a.clampedBurstSpacing) else {
                    // Transient: stay unhandled and retry on the next scrap of runtime. If the whole
                    // grace window passes this way, `decide` returns `.missed` and it gets recorded.
                    setOutcome(Self.blockedMessage(session.lastVibrationBlock, scheduled: scheduled))
                    log.notice("alarm blocked (\(session.lastVibrationBlock?.rawValue ?? "unknown", privacy: .public)) — will retry inside the grace window")
                    return
                }
            }
            markHandled(scheduled)
            smartSamples.removeAll()
            smartSampleTarget = nil
            if mode == .alarm {
                if phoneConfirmed {
                    setOutcome(Self.firedMessage(scheduled: scheduled,
                                                 lateBy: lateBy,
                                                 bursts: a.clampedBurstCount,
                                                 mode: .alarm,
                                                 delayMinutes: 0))
                } else {
                    setOutcome(String(localized: "Scheduling phone alarm…"))
                    trackSystemAlarmTask { [weak self] in
                        guard let self else { return }
                        let sentBackup = await self.postSmartWakeNotification(reason: nil)
                        if sentBackup {
                            self.setOutcome(String(localized: "Couldn't confirm the \(Self.clock(scheduled)) phone alarm — sent a backup alert instead."))
                        } else {
                            self.setOutcome(String(localized: "Couldn't confirm the \(Self.clock(scheduled)) phone alarm, and notifications are off."))
                        }
                    }
                }
            } else {
                setOutcome(Self.firedMessage(scheduled: scheduled,
                                             lateBy: lateBy,
                                             bursts: a.clampedBurstCount,
                                             mode: .buzz,
                                             delayMinutes: 0))
            }
            log.notice("alarm FIRED for \(scheduled, privacy: .public), \(Int(lateBy), privacy: .public)s late (mode=\(mode.rawValue, privacy: .public), saved=\(a.wakeMode.rawValue, privacy: .public), phoneConfirmed=\(phoneConfirmed, privacy: .public))")
            if oneShot != nil {
                turnOff()
            } else if a.wakeMode != .buzz {
                refreshSystemAlarm(for: a, oneShot: nil, after: scheduled, preserveEarlyAlarm: true, now: now)
            }
        }
    }

    /// The upcoming alarm if we are inside its smart wake window (respecting one-shot scoping).
    func smartWindowTarget(now: Date = Date()) -> Date? {
        let target = RingAlarmSchedule.smartWindowTarget(alarm: alarm, now: now, calendar: calendarProvider())
        if let oneShot = oneShotOccurrence, target != oneShot { return nil }
        return target
    }

    /// Record a live physiological observation inside the current smart wake window.
    func recordSmartWakeObservation(hr: Int?, stepDelta: Int, at now: Date = Date()) {
        guard let target = smartWindowTarget(now: now), !isHandled(target) else { return }
        if smartSampleTarget != target {
            smartSamples.removeAll()
            smartSampleTarget = target
        }
        let persistedTarget = defaults.double(forKey: Key.smartSampleTarget)
        if abs(persistedTarget - target.timeIntervalSince1970) >= 1 {
            defaults.removeObject(forKey: Key.smartLastHR)
            defaults.removeObject(forKey: Key.smartLastHRAt)
            defaults.removeObject(forKey: Key.smartLastStepDelta)
            defaults.removeObject(forKey: Key.smartLastStepAt)
            defaults.set(target.timeIntervalSince1970, forKey: Key.smartSampleTarget)
        }
        smartSamples.append(RingSmartWakeSample(at: now, hr: hr, stepDelta: stepDelta))
        if smartSamples.count > Self.maxSmartSamples {
            smartSamples.removeFirst(smartSamples.count - Self.maxSmartSamples)
        }
        if let hr {
            defaults.set(hr, forKey: Key.smartLastHR)
            defaults.set(now.timeIntervalSince1970, forKey: Key.smartLastHRAt)
        }
        if stepDelta > 0 {
            defaults.set(stepDelta, forKey: Key.smartLastStepDelta)
            defaults.set(now.timeIntervalSince1970, forKey: Key.smartLastStepAt)
        }
        notifyStateChanged()
    }

    /// Plain summary of the latest live smart-wake sensor readings captured in the wake window.
    var smartSensorSummary: String? {
        var parts: [String] = []
        let hr = defaults.integer(forKey: Key.smartLastHR)
        let hrAt = defaults.double(forKey: Key.smartLastHRAt)
        if hr > 0, hrAt > 0 {
            parts.append(String(localized: "HR \(String(hr)) bpm (\(Self.clock(Date(timeIntervalSince1970: hrAt))))"))
        }
        let steps = defaults.integer(forKey: Key.smartLastStepDelta)
        let stepAt = defaults.double(forKey: Key.smartLastStepAt)
        if steps > 0, stepAt > 0 {
            parts.append(String(localized: "+\(String(steps)) steps (\(Self.clock(Date(timeIntervalSince1970: stepAt))))"))
        }
        guard !parts.isEmpty else { return nil }
        let sampleLabel = PluralCopy.smartWakeSamples(smartSamples.count)
        return parts.joined(separator: " · ") + " · \(sampleLabel)"
    }

    /// The upcoming alarm if we are inside its warm-up window — the cue for `RingSession` to start
    /// holding the link open. nil at every other moment, including when the alarm is off.
    func warmUpTarget(now: Date = Date()) -> Date? {
        let target = RingAlarmSchedule.warmUpTarget(alarm: alarm, now: now, calendar: calendarProvider())
        // A one-shot warms up for its own occurrence only.
        if let oneShot = oneShotOccurrence, target != oneShot { return nil }
        return target
    }

    /// Whether this occurrence has already been fired or written off, so the warm-up can stop
    /// polling the instant its job is done instead of running out a fixed tail.
    func isHandled(_ occurrence: Date) -> Bool {
        guard let last = lastHandledOccurrence else { return false }
        return last >= occurrence
    }

    /// Whether app notifications should also buzz the ring.
    var buzzAlertsEnabled: Bool {
        get { defaults.bool(forKey: Key.buzzAlerts) }
        set { defaults.set(newValue, forKey: Key.buzzAlerts) }
    }

    /// Mirror a notification the app has just decided to post onto the ring's motor.
    ///
    /// Deliberately downstream of every gate that decides WHETHER to notify — quiet hours, the
    /// anti-spam backoff, the per-reminder toggles — so this can only ever add a haptic to a
    /// notification the user was already going to get. It never introduces one. Silent no-op on
    /// any ring without a motor, and `vibrate` itself declines while the ring is charging or the
    /// link is busy: a missed buzz on a notification is not worth contending the BLE link for.
    func buzzForAlert() {
        // Ring only: with the Helio Strap active the ring is not touched (decision 1, #215).
        guard buzzAlertsEnabled, ActiveDeviceChoiceStore.persisted() == .ringConn else { return }
        RingScanner.shared.session?.vibrate(.notification)
    }

    /// Buzz right now so the user can feel the pattern they picked. Returns nil on success, or a
    /// user-facing reason it didn't happen.
    func testBuzz(session: RingSession?) -> String? {
        guard let session else { return String(localized: "No ring connected.") }
        guard session.supportsVibration else {
            return String(localized: "This ring doesn't have a vibration motor that OpenCircuit can drive.")
        }
        guard session.vibrate(alarm.pattern) else {
            return Self.blockedMessage(session.lastVibrationBlock, scheduled: nil)
        }
        return nil
    }

    // MARK: - The guaranteed half: an OS-scheduled backup alert

    /// True whenever the alarm asks for an iPhone alarm that cannot currently be confirmed
    /// (AlarmKit unsupported/not authorized/denied, a scheduling failure, or no confirmed next
    /// occurrence persisted on disk), so the OS backup notification stays forced ON even across
    /// app restarts until a phone alarm is actually armed.
    func requiresBackupNotification(for alarm: RingAlarm? = nil, now: Date = Date()) -> Bool {
        let a = alarm ?? self.alarm
        guard a.isEnabled, a.wakeMode != .buzz else { return false }
        if systemAlarmAuthState != .authorized { return true }
        if lastSystemAlarmScheduleFailed { return true }
        let oneShot = (alarm == nil || alarm == self.alarm) ? oneShotOccurrence : nil
        let reference = effectiveDeadlineReference(now: now)
        if let nextExpected = Self.nextSystemDeadlineDates(alarm: a,
                                                           oneShot: oneShot,
                                                           after: reference,
                                                           count: 1,
                                                           calendar: calendarProvider()).first,
           !hasConfirmedDeadline(for: nextExpected),
           pendingPhoneAlarmDate(now: now) == nil {
            return true
        }
        return false
    }

    /// Ask for notification permission and (re)place the backup alert. Called whenever the alarm
    /// changes and once at launch, because a `UNCalendarNotificationTrigger` is the only part of
    /// this feature that survives the app being suspended, killed, or force-quit.
    func refreshBackupNotification(for alarm: RingAlarm? = nil) {
        let a = alarm ?? self.alarm
        let center = UNUserNotificationCenter.current()
        // Clear BOTH shapes (the every-day single request and the per-weekday set) before placing
        // anything, so switching between them can't leave an orphan firing on a day the user
        // removed. Identifiers are stable, so this is exact rather than a best-effort sweep.
        center.removePendingNotificationRequests(
            withIdentifiers: [Self.notificationID] + (1...7).map { "\(Self.notificationID).\($0)" })
        guard a.isEnabled, (a.backupNotification || requiresBackupNotification(for: a)) else { return }
        // A one-shot's backup alert is one non-repeating notification at its one occurrence (52g).
        let oneShot = alarm == nil || alarm == self.alarm ? oneShotOccurrence : nil

        let triggers = Self.backupTriggers(alarm: a, oneShot: oneShot, calendar: calendarProvider())

        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = Self.makeNotificationContent(title: Self.backupCopy.title, body: Self.backupCopy.body)
            for trigger in triggers {
                center.add(UNNotificationRequest(
                    identifier: trigger.identifier,
                    content: content,
                    trigger: UNCalendarNotificationTrigger(dateMatching: trigger.components, repeats: trigger.repeats)))
            }
        }
    }

    /// Shared notification builder so the file keeps one posting site (`AllNotificationsFitTests`).
    private nonisolated static func makeNotificationContent(title: String, body: String) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        return content
    }

    private func postSmartWakeNotification(reason: RingSmartWakeReason?) async -> Bool {
        let copy = Self.smartWakeNotificationCopy(for: reason)
        let content = Self.makeNotificationContent(title: copy.title, body: copy.body)
        return await backupNotificationPoster.postImmediate(identifier: Self.smartNotificationID, content: content)
    }

    // MARK: - Real system alarm (AlarmKit, iOS 26+)

    private func loadTrackedDeadlines() -> [ScheduledSystemAlarm] {
        guard let data = defaults.data(forKey: Key.systemDeadlines),
              let decoded = try? JSONDecoder().decode([ScheduledSystemAlarm].self, from: data) else {
            return []
        }
        return decoded
    }

    private func saveTrackedDeadlines(_ entries: [ScheduledSystemAlarm], now: Date = Date()) {
        let previous = loadTrackedDeadlines()
        if entries.isEmpty {
            defaults.removeObject(forKey: Key.systemDeadlines)
        } else if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: Key.systemDeadlines)
        }
        if let earliest = entries.map(\.fireAt).filter({ $0 > now }).min() {
            defaults.set(earliest.timeIntervalSince1970, forKey: Key.systemDeadlineAlarmAt)
        } else {
            defaults.removeObject(forKey: Key.systemDeadlineAlarmAt)
        }
        if previous != entries {
            notifyStateChanged()
        }
    }

    private func hasConfirmedDeadline(for scheduled: Date) -> Bool {
        loadTrackedDeadlines().contains { abs($0.fireAt.timeIntervalSince(scheduled)) < 1 }
    }

    /// Cancels a legacy single-slot deadline ID from earlier builds only if it is strictly in the future.
    private func cleanupLegacyDeadlineIfFuture(now: Date) {
        guard let raw = defaults.string(forKey: Key.systemDeadlineAlarmID),
              let legacyID = UUID(uuidString: raw) else { return }
        let legacyAt = defaults.double(forKey: Key.systemDeadlineAlarmAt)
        if legacyAt > now.timeIntervalSince1970 {
            systemAlarmScheduler.cancel(id: legacyID)
        }
        defaults.removeObject(forKey: Key.systemDeadlineAlarmID)
    }

    /// Upcoming AlarmKit deadline times strictly after `reference`,
    /// or `[]` when disabled, `.buzz`-only, or a one-shot already in the past.
    static func nextSystemDeadlineDates(alarm: RingAlarm,
                                        oneShot: Date?,
                                        after reference: Date,
                                        count: Int = deadlineHorizonCount,
                                        calendar: Calendar = .current) -> [Date] {
        guard alarm.isEnabled, alarm.wakeMode != .buzz else { return [] }
        if let oneShot {
            return oneShot > reference ? [oneShot] : []
        }
        return RingAlarmSchedule.upcomingOccurrences(after: reference, alarm: alarm, count: count, calendar: calendar)
    }

    /// Next scheduled AlarmKit deadline time strictly after `reference`,
    /// or `nil` when disabled, `.buzz`-only, or a one-shot already in the past.
    static func nextSystemDeadlineDate(alarm: RingAlarm,
                                       oneShot: Date?,
                                       after reference: Date,
                                       calendar: Calendar = .current) -> Date? {
        nextSystemDeadlineDates(alarm: alarm, oneShot: oneShot, after: reference, count: 1, calendar: calendar).first
    }

    /// Persisted timestamp of the earliest upcoming confirmed AlarmKit deadline alarm, if still in the future.
    func scheduledDeadlineAlarmDate(now: Date = Date()) -> Date? {
        if let earliest = loadTrackedDeadlines().map(\.fireAt).filter({ $0 > now }).min() {
            return earliest
        }
        let t = defaults.double(forKey: Key.systemDeadlineAlarmAt)
        guard t > 0 else { return nil }
        let date = Date(timeIntervalSince1970: t)
        return date > now ? date : nil
    }

    /// Confirmed IDs and dates of tracked future AlarmKit deadline alarms (for tests/diagnostics).
    func scheduledDeadlineAlarmCount(now: Date = Date()) -> Int {
        loadTrackedDeadlines().filter { $0.fireAt > now }.count
    }

    /// Fire time of a confirmed delayed iPhone follow-up alarm (in `.both` mode) if still pending.
    func pendingPhoneAlarmDate(now: Date = Date()) -> Date? {
        let t = defaults.double(forKey: Key.systemEarlyAlarmAt)
        guard t > 0 else { return nil }
        let date = Date(timeIntervalSince1970: t)
        return date > now ? date : nil
    }

    var pendingPhoneAlarmAt: Date? { pendingPhoneAlarmDate() }

    /// Cancel a pending delayed iPhone alarm (e.g. when the ring buzz already woke you up).
    /// Leaves upcoming deadline alarms armed.
    func cancelPendingPhoneAlarm() {
        defaults.removeObject(forKey: Key.systemEarlyAlarmAt)
        if let raw = defaults.string(forKey: Key.systemEarlyAlarmID), let id = UUID(uuidString: raw) {
            systemAlarmScheduler.cancel(id: id)
        }
        defaults.removeObject(forKey: Key.systemEarlyAlarmID)
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.smartNotificationID])
        notifyStateChanged()
    }

    private func cancelPendingEarlyAlarmIfFuture(now: Date) {
        let earlyAt = defaults.double(forKey: Key.systemEarlyAlarmAt)
        let rawID = defaults.string(forKey: Key.systemEarlyAlarmID)
        let hadEarly = earlyAt > 0 || rawID != nil
        if earlyAt > now.timeIntervalSince1970,
           let raw = rawID,
           let earlyID = UUID(uuidString: raw) {
            systemAlarmScheduler.cancel(id: earlyID)
        }
        defaults.removeObject(forKey: Key.systemEarlyAlarmID)
        defaults.removeObject(forKey: Key.systemEarlyAlarmAt)
        if hadEarly {
            notifyStateChanged()
        }
    }

    private func trackSystemAlarmTask(_ block: @escaping @MainActor () async -> Void) {
        let token = UUID()
        let task = Task { @MainActor [weak self] in
            defer { self?.systemAlarmTasks.removeValue(forKey: token) }
            await block()
        }
        systemAlarmTasks[token] = task
    }

    @discardableResult
    private func refreshSystemAlarm(for alarm: RingAlarm,
                                    oneShot: Date?,
                                    after reference: Date = Date(),
                                    preserveEarlyAlarm: Bool = false,
                                    now: Date = Date()) -> Bool {
        deadlineRefreshGeneration += 1
        let generation = deadlineRefreshGeneration
        let existing = loadTrackedDeadlines()
        cleanupLegacyDeadlineIfFuture(now: now)

        // Never cancel past/ringing alarms (`fireAt <= now`) — Apple's `cancel(id:)` deletes a ringing alarm.
        let futureExisting = existing.filter { $0.fireAt > now }
        let recentCutoff = now.addingTimeInterval(-RingAlarmSchedule.defaultGrace)
        let recentPast = existing.filter { $0.fireAt <= now && $0.fireAt > recentCutoff }

        let desiredDates = Self.nextSystemDeadlineDates(alarm: alarm,
                                                        oneShot: oneShot,
                                                        after: reference,
                                                        calendar: calendarProvider())
        if desiredDates.isEmpty {
            for entry in futureExisting {
                systemAlarmScheduler.cancel(id: entry.id)
            }
            if !preserveEarlyAlarm {
                cancelPendingEarlyAlarmIfFuture(now: now)
            }
            saveTrackedDeadlines(recentPast, now: now)
            return false
        }

        if !preserveEarlyAlarm {
            cancelPendingEarlyAlarmIfFuture(now: now)
        }

        // Cancel only future tracked entries that no longer belong to the schedule; keep matching ones intact.
        var kept: [ScheduledSystemAlarm] = []
        for entry in futureExisting {
            if desiredDates.contains(where: { abs($0.timeIntervalSince(entry.fireAt)) < 1 }) {
                kept.append(entry)
            } else {
                systemAlarmScheduler.cancel(id: entry.id)
            }
        }
        saveTrackedDeadlines(recentPast + kept, now: now)

        // Never prompt for AlarmKit authorization from background or refresh paths; wait for explicit user opt-in.
        guard systemAlarmScheduler.authorizationState == .authorized else {
            refreshBackupNotification(for: alarm)
            return false
        }

        let missingDates = desiredDates.filter { target in
            target > now && !kept.contains(where: { abs($0.fireAt.timeIntervalSince(target)) < 1 })
        }
        guard !missingDates.isEmpty else { return false }

        trackSystemAlarmTask { [weak self] in
            guard let self else { return }
            var failed = false
            var confirmed = self.loadTrackedDeadlines().filter { $0.fireAt > recentCutoff }
            for target in missingDates {
                guard self.deadlineRefreshGeneration == generation else { return }
                let newID = UUID()
                do {
                    try await self.systemAlarmScheduler.scheduleFixed(id: newID,
                                                                      title: Self.backupCopy.title,
                                                                      fireAt: target)
                    if self.deadlineRefreshGeneration != generation {
                        // Schedule was edited or disabled mid-flight; clean up this obsolete future alarm.
                        self.systemAlarmScheduler.cancel(id: newID)
                        return
                    }
                    confirmed.append(ScheduledSystemAlarm(id: newID, fireAt: target))
                    self.saveTrackedDeadlines(confirmed, now: now)
                    self.log.notice("AlarmKit deadline scheduled for \(target, privacy: .public) (mode=\(alarm.wakeMode.rawValue, privacy: .public))")
                } catch {
                    failed = true
                    self.log.error("AlarmKit deadline schedule failed: \(error.localizedDescription, privacy: .public)")
                }
            }
            guard self.deadlineRefreshGeneration == generation else { return }
            self.setLastSystemAlarmScheduleFailed(failed)
            self.refreshBackupNotification(for: self.alarm)
        }
        return true
    }

    /// Dual wake: schedules a real loud iPhone alarm (via AlarmKit on iOS 26+) FIRST, and only on
    /// confirmed success cancels today's future deadline UUID so a scheduling failure never leaves
    /// the wearer with no alarm.
    private func scheduleEarlyPhoneAlarm(for alarm: RingAlarm,
                                         mode: RingWakeMode,
                                         scheduled: Date,
                                         earlyBy: TimeInterval,
                                         reason: RingSmartWakeReason,
                                         delay: TimeInterval,
                                         shownDelayMinutes: Int,
                                         isOneShot: Bool,
                                         buzzConfirmedOutcome: String,
                                         referenceNow: Date) {
        deadlineRefreshGeneration += 1
        let generation = deadlineRefreshGeneration
        let clampedDelay = max(0, delay)
        let earlyID = UUID()
        let fireAt = scheduled > referenceNow
            ? min(scheduled, referenceNow.addingTimeInterval(max(2, clampedDelay)))
            : referenceNow.addingTimeInterval(max(2, clampedDelay))
        let title = Self.smartWakeTitle

        trackSystemAlarmTask { [weak self] in
            guard let self else { return }
            do {
                try await self.systemAlarmScheduler.scheduleFixed(id: earlyID, title: title, fireAt: fireAt)
            } catch {
                guard self.deadlineRefreshGeneration == generation else { return }
                self.setLastSystemAlarmScheduleFailed(true)
                self.defaults.removeObject(forKey: Key.systemEarlyAlarmAt)
                self.defaults.removeObject(forKey: Key.systemEarlyAlarmID)
                let sentBackup = await self.postSmartWakeNotification(reason: reason)
                guard self.deadlineRefreshGeneration == generation else { return }
                if mode == .alarm {
                    if sentBackup {
                        self.setOutcome(String(localized: "Couldn't schedule the phone alarm — sent a backup alert instead."))
                    } else {
                        self.setOutcome(String(localized: "Couldn't schedule the phone alarm, and notifications are off."))
                    }
                } else {
                    if sentBackup {
                        self.setOutcome("\(buzzConfirmedOutcome) \(String(localized: "Couldn't schedule the follow-up phone alarm — backup alert sent."))")
                    } else {
                        self.setOutcome("\(buzzConfirmedOutcome) \(String(localized: "Couldn't schedule the follow-up phone alarm, and notifications are off."))")
                    }
                }
                self.refreshBackupNotification(for: self.alarm)
                self.log.error("AlarmKit early schedule failed: \(error.localizedDescription, privacy: .public) (sentBackup=\(sentBackup, privacy: .public))")
                return
            }

            if self.deadlineRefreshGeneration != generation {
                // Schedule was edited or disabled mid-flight; clean up this obsolete future alarm.
                self.systemAlarmScheduler.cancel(id: earlyID)
                return
            }

            // Schedule succeeded — NOW cancel today's future deadline UUID (never if already <= now).
            self.setLastSystemAlarmScheduleFailed(false)
            var tracked = self.loadTrackedDeadlines()
            var remaining: [ScheduledSystemAlarm] = []
            for entry in tracked {
                if abs(entry.fireAt.timeIntervalSince(scheduled)) < 1 {
                    if entry.fireAt > referenceNow {
                        self.systemAlarmScheduler.cancel(id: entry.id)
                    }
                } else {
                    remaining.append(entry)
                }
            }
            tracked = remaining
            self.saveTrackedDeadlines(tracked, now: referenceNow)

            // Replace any prior pending follow-up alarm ID after the new one is safely scheduled.
            let oldEarlyAt = self.defaults.double(forKey: Key.systemEarlyAlarmAt)
            if oldEarlyAt > referenceNow.timeIntervalSince1970,
               let oldRaw = self.defaults.string(forKey: Key.systemEarlyAlarmID),
               let oldID = UUID(uuidString: oldRaw),
               oldID != earlyID {
                self.systemAlarmScheduler.cancel(id: oldID)
            }
            self.defaults.set(earlyID.uuidString, forKey: Key.systemEarlyAlarmID)
            if clampedDelay > 0 {
                self.defaults.set(fireAt.timeIntervalSince1970, forKey: Key.systemEarlyAlarmAt)
            } else {
                self.defaults.removeObject(forKey: Key.systemEarlyAlarmAt)
            }

            self.setOutcome(Self.earlyFiredMessage(scheduled: scheduled,
                                                   earlyBy: earlyBy,
                                                   reason: reason,
                                                   bursts: alarm.clampedBurstCount,
                                                   mode: mode,
                                                   delayMinutes: shownDelayMinutes))
            self.log.notice("AlarmKit early smart alarm scheduled for \(fireAt, privacy: .public) (\(reason.rawValue, privacy: .public))")
            if isOneShot {
                self.turnOff(preservePendingPhoneAlarm: true)
            } else {
                self.refreshSystemAlarm(for: self.alarm, oneShot: nil, after: scheduled, preserveEarlyAlarm: true, now: referenceNow)
            }
            self.refreshBackupNotification(for: self.alarm)
        }
    }

    /// The backup alert's calendar triggers. A one-shot (decision 52g): ONE non-repeating trigger at its
    /// one occurrence. Otherwise repeating, one per weekday the alarm runs on; an empty `weekdays` set
    /// means every day, which is a single hour/minute trigger with no weekday component.
    static func backupTriggers(alarm a: RingAlarm, oneShot: Date?,
                               calendar: Calendar = .current) -> [(identifier: String, components: DateComponents, repeats: Bool)] {
        if let oneShot {
            return [(notificationID, calendar.dateComponents([.year, .month, .day, .hour, .minute], from: oneShot), false)]
        }
        if a.weekdays.isEmpty {
            return [(notificationID, DateComponents(hour: a.hour, minute: a.minute), true)]
        }
        return a.weekdays.sorted().map { weekday in
            ("\(notificationID).\(weekday)", DateComponents(hour: a.hour, minute: a.minute, weekday: weekday), true)
        }
    }

    // MARK: - Copy

    private static func clock(_ date: Date) -> String {
        let f = DateFormatter()
        f.timeStyle = .short
        f.dateStyle = .none
        return f.string(from: date)
    }

    private static func firedMessage(scheduled: Date,
                                     lateBy: TimeInterval,
                                     bursts: Int,
                                     mode: RingWakeMode = .buzz,
                                     delayMinutes: Int = 0) -> String {
        let times = PluralCopy.timesBuzzed(bursts)
        if mode == .alarm {
            return String(localized: "Phone alarm triggered for the \(clock(scheduled)) alarm.")
        }
        // Report the lateness rather than implying we hit the mark — the buzz rides on whatever
        // runtime iOS handed us, and pretending otherwise would make a real delay look like a
        // ring fault the next time someone investigates one.
        let base: String
        if lateBy < 60 {
            base = String(localized: "Buzzed \(times) at the \(clock(scheduled)) alarm.")
        } else {
            let minutes = Int((lateBy / 60).rounded())
            base = String(localized: "Buzzed \(times) for the \(clock(scheduled)) alarm, about \(String(minutes)) min late — the ring wasn't heard from any sooner.")
        }
        if mode == .both, delayMinutes > 0 {
            return String(localized: "\(base) Phone alarm follows in \(String(delayMinutes)) min.")
        }
        return base
    }

    private static func earlyFiredMessage(scheduled: Date,
                                          earlyBy: TimeInterval,
                                          reason: RingSmartWakeReason,
                                          bursts: Int,
                                          mode: RingWakeMode = .buzz,
                                          delayMinutes: Int = 0) -> String {
        let times = PluralCopy.timesBuzzed(bursts)
        let minutes = max(1, Int((earlyBy / 60).rounded()))
        if mode == .alarm {
            switch reason {
            case .motionStir:
                return String(localized: "Phone alarm triggered about \(String(minutes)) min before your \(clock(scheduled)) alarm (movement detected).")
            case .heartRateRise:
                return String(localized: "Phone alarm triggered about \(String(minutes)) min before your \(clock(scheduled)) alarm (heart rate rose).")
            }
        }
        let base: String
        switch reason {
        case .motionStir:
            base = String(localized: "Buzzed \(times) about \(String(minutes)) min before your \(clock(scheduled)) alarm (movement detected).")
        case .heartRateRise:
            base = String(localized: "Buzzed \(times) about \(String(minutes)) min before your \(clock(scheduled)) alarm (heart rate rose).")
        }
        if mode == .both, delayMinutes > 0 {
            return String(localized: "\(base) Phone alarm follows in \(String(delayMinutes)) min.")
        }
        return base
    }

    private static func blockedMessage(_ block: RingAlarmBlock?, scheduled: Date?) -> String {
        // One whole sentence per subject (#397, decision 101a): German declines "the alarm" after
        // "waiting on", so the subject can't be a separately translated fragment.
        guard let scheduled else {
            switch block {
            case .ringOnCharger:
                return String(localized: "Skipped the buzz — the ring is in its charging case.")
            case .ringUnsupported:
                return String(localized: "Skipped the buzz — this ring has no vibration motor OpenCircuit can drive.")
            case .linkNotReady:
                return String(localized: "Waiting on the buzz — the ring isn't connected right now.")
            case .ringBusy, .none:
                return String(localized: "Waiting on the buzz — the ring is busy syncing; it'll retry shortly.")
            }
        }
        let time = clock(scheduled)
        switch block {
        case .ringOnCharger:
            return String(localized: "Skipped the \(time) alarm — the ring is in its charging case.")
        case .ringUnsupported:
            return String(localized: "Skipped the \(time) alarm — this ring has no vibration motor OpenCircuit can drive.")
        case .linkNotReady:
            return String(localized: "Waiting on the \(time) alarm — the ring isn't connected right now.")
        case .ringBusy, .none:
            return String(localized: "Waiting on the \(time) alarm — the ring is busy syncing; it'll retry shortly.")
        }
    }
}
