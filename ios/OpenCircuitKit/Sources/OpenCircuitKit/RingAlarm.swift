// Vibrating wake-up alarm driven by the Gen 3 motor (`RingVibration`).
//
// ══ READ THIS BEFORE TRUSTING THE ALARM ══
//
// iOS cannot run our code at a wall-clock instant in the background. There is no timer that
// survives suspension, `BGTaskScheduler` is explicitly opportunistic (the system decides when,
// and "when" can be hours off or never), and a delivered local notification does NOT wake the
// app to execute anything. So a ring buzz at exactly 06:30 is not something this platform can
// promise, and no amount of engineering on our side changes that.
//
// What we DO have is `bluetooth-central` background execution plus CoreBluetooth state
// restoration (RingScanner): while the ring is connected, every frame it pushes hands the app a
// slice of runtime in the background. Overnight the ring is heard from regularly, so the design
// is "fire on the first breath of runtime at or after the alarm time", and the honest accuracy
// claim is *bounded by frame cadence*, not by a clock we control.
//
// Two consequences we own rather than hide:
//
//  1. The buzz can be LATE. `grace` bounds how late is still useful — past it the alarm is
//     recorded `.missed` and deliberately NOT delivered, because a wake-up buzz 40 minutes after
//     the user is already up is worse than none. The miss is surfaced, never swallowed.
//  2. The buzz can be MISSED ENTIRELY (ring on the charger, link down, app terminated by the
//     user — a force-quit stops CoreBluetooth relaunch, see the steps-undercount finding). This
//     is exactly why `RingAlarm.backupNotification` exists and defaults ON: a
//     `UNCalendarNotificationTrigger` is scheduled by the OS itself and fires whatever our
//     process is doing. The ring buzz is the nice version; the notification is the one that is
//     actually guaranteed to wake someone.
//
// A native firmware alarm — where the ring keeps its own clock and buzzes with the phone out of
// the picture — would sidestep all of this. We have no evidence one exists: the official app's
// Vibration settings screen lists reminder toggles and a do-not-disturb window and no alarm, and
// `0x0b` is the only motor opcode ever seen on the wire. 🔴 Unknown, not ruled out. If a capture
// ever turns one up, this whole file becomes a scheduling shim over it.
//
// Pure Foundation (no UserNotifications, no CoreBluetooth) so every rule below unit-tests on the CLI.

import Foundation

// MARK: - The alarm

/// How the wake-up alarm alerts you when it triggers.
public enum RingWakeMode: String, Codable, CaseIterable, Equatable, Sendable {
    /// Ring vibration only.
    case buzz
    /// Loud iPhone AlarmKit alarm only (no ring buzz).
    case alarm
    /// Ring buzz first, followed by the iPhone AlarmKit alarm after `alarmDelayMinutes`.
    case both
}

public struct RingAlarm: Codable, Equatable, Sendable {
    public var isEnabled: Bool
    /// Local wall-clock hour, 0–23.
    public var hour: Int
    /// Local wall-clock minute, 0–59.
    public var minute: Int
    /// `Calendar` weekday numbers (1 = Sunday … 7 = Saturday) the alarm repeats on.
    /// EMPTY MEANS EVERY DAY — see `repeats(onWeekday:)`. There is no one-shot mode: an alarm you
    /// have to re-arm each night is a worse product than one you switch off.
    public var weekdays: Set<Int>
    public var pattern: VibrationPattern
    /// How many times to buzz, spaced `burstSpacing` apart. One buzz is easy to sleep through.
    public var burstCount: Int
    /// Seconds between bursts.
    public var burstSpacing: TimeInterval
    /// Also schedule an OS-level local notification at the same time. Defaults ON: it is the only
    /// part of this feature the platform actually guarantees (see the header note).
    public var backupNotification: Bool
    /// Optional dynamic light-sleep wake window in minutes before the alarm time (`0` = fixed alarm,
    /// otherwise clamped to 5–90 min). Defaults to `0` so existing alarms behave identically.
    public var smartWindowMinutes: Int
    /// Whether the alarm triggers ring vibration, the iPhone alarm, or both (buzz first, alarm delayed).
    public var wakeMode: RingWakeMode
    /// Minutes to wait after the ring buzz before firing the iPhone alarm in `.both` mode (`0–15`).
    public var alarmDelayMinutes: Int

    enum CodingKeys: String, CodingKey {
        case isEnabled, hour, minute, weekdays, pattern, burstCount, burstSpacing, backupNotification
        case smartWindowMinutes, wakeMode, alarmDelayMinutes
    }

    public init(isEnabled: Bool = false,
                hour: Int = 7,
                minute: Int = 0,
                weekdays: Set<Int> = [],
                pattern: VibrationPattern = .notification,
                burstCount: Int = 3,
                burstSpacing: TimeInterval = 4,
                backupNotification: Bool = true,
                smartWindowMinutes: Int = 0,
                wakeMode: RingWakeMode = .buzz,
                alarmDelayMinutes: Int = 5) {
        self.isEnabled = isEnabled
        self.hour = hour
        self.minute = minute
        self.weekdays = weekdays
        self.pattern = pattern
        self.burstCount = burstCount
        self.burstSpacing = burstSpacing
        self.backupNotification = backupNotification
        self.smartWindowMinutes = smartWindowMinutes
        self.wakeMode = wakeMode
        self.alarmDelayMinutes = alarmDelayMinutes
    }

    /// Upgrade-safe decode: JSON written by older builds omits `smartWindowMinutes`, `wakeMode`, and
    /// `alarmDelayMinutes`, which default to `0`, `.buzz`, and `5` respectively so existing alarms
    /// never silently opt in to a loud phone alarm or an AlarmKit permission prompt.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.isEnabled = try c.decode(Bool.self, forKey: .isEnabled)
        self.hour = try c.decode(Int.self, forKey: .hour)
        self.minute = try c.decode(Int.self, forKey: .minute)
        self.weekdays = try c.decode(Set<Int>.self, forKey: .weekdays)
        self.pattern = try c.decode(VibrationPattern.self, forKey: .pattern)
        self.burstCount = try c.decode(Int.self, forKey: .burstCount)
        self.burstSpacing = try c.decode(TimeInterval.self, forKey: .burstSpacing)
        self.backupNotification = try c.decode(Bool.self, forKey: .backupNotification)
        self.smartWindowMinutes = try c.decodeIfPresent(Int.self, forKey: .smartWindowMinutes) ?? 0
        self.wakeMode = try c.decodeIfPresent(RingWakeMode.self, forKey: .wakeMode) ?? .buzz
        self.alarmDelayMinutes = try c.decodeIfPresent(Int.self, forKey: .alarmDelayMinutes) ?? 5
    }

    /// Empty `weekdays` = every day. Any other set is taken literally.
    public func repeats(onWeekday weekday: Int) -> Bool {
        weekdays.isEmpty || weekdays.contains(weekday)
    }

    /// Bursts, clamped to something a motor and a sleeping human can both survive.
    public var clampedBurstCount: Int { min(max(burstCount, 1), 10) }
    public var clampedBurstSpacing: TimeInterval { min(max(burstSpacing, 2), 30) }

    public static let minSmartWindowMinutes = 5
    public static let maxSmartWindowMinutes = 90

    /// Smart wake window in minutes: `0` when disabled, otherwise clamped to 5–90 minutes.
    public var clampedSmartWindowMinutes: Int {
        smartWindowMinutes <= 0 ? 0 : min(max(smartWindowMinutes, Self.minSmartWindowMinutes), Self.maxSmartWindowMinutes)
    }

    /// Smart wake window duration in seconds (`0` when disabled).
    public var smartWindow: TimeInterval {
        TimeInterval(clampedSmartWindowMinutes * 60)
    }

    public static let minAlarmDelayMinutes = 0
    public static let maxAlarmDelayMinutes = 15

    /// Delay in minutes before the iPhone alarm follows the ring buzz in `.both` mode (`0...15`).
    public var clampedAlarmDelayMinutes: Int {
        min(max(alarmDelayMinutes, Self.minAlarmDelayMinutes), Self.maxAlarmDelayMinutes)
    }

    /// Delay in seconds before the iPhone alarm follows the ring buzz in `.both` mode.
    public var alarmDelay: TimeInterval {
        TimeInterval(clampedAlarmDelayMinutes * 60)
    }

    /// Wall-clock start `(hour, minute)` of the smart wake window, wrapping cleanly across midnight.
    public var smartWindowStartComponents: (hour: Int, minute: Int) {
        let endMins = hour * 60 + minute
        let startMins = (endMins - clampedSmartWindowMinutes + 1440) % 1440
        return (startMins / 60, startMins % 60)
    }

    /// Adjust the start of the smart wake range while keeping `End` fixed whenever the resulting
    /// span stays within `5...90` minutes. Closer than 5 min nudges `End` forward; wider or equal
    /// shifts the whole range preserving the current width.
    public mutating func setSmartWindowStart(hour newHour: Int, minute newMinute: Int) {
        let currentW = clampedSmartWindowMinutes > 0 ? clampedSmartWindowMinutes : 30
        let newStart = ((newHour * 60 + newMinute) % 1440 + 1440) % 1440
        let endMins = hour * 60 + minute
        let diff = (endMins - newStart + 1440) % 1440
        if (Self.minSmartWindowMinutes...Self.maxSmartWindowMinutes).contains(diff) {
            smartWindowMinutes = diff
        } else if diff > 0 && diff < Self.minSmartWindowMinutes {
            let newEnd = (newStart + Self.minSmartWindowMinutes) % 1440
            hour = newEnd / 60
            minute = newEnd % 60
            smartWindowMinutes = Self.minSmartWindowMinutes
        } else {
            let newEnd = (newStart + currentW) % 1440
            hour = newEnd / 60
            minute = newEnd % 60
            smartWindowMinutes = currentW
        }
    }

    /// Adjust the end of the smart wake range while keeping `Start` fixed whenever the resulting
    /// span stays within `5...90` minutes. Closer than 5 min clamps to 5 min; wider or equal
    /// shifts `Start` along with `End`, preserving the current width.
    public mutating func setSmartWindowEnd(hour newHour: Int, minute newMinute: Int) {
        let currentW = clampedSmartWindowMinutes > 0 ? clampedSmartWindowMinutes : 30
        let oldStart = smartWindowStartComponents
        let oldStartMins = oldStart.hour * 60 + oldStart.minute
        let newEnd = ((newHour * 60 + newMinute) % 1440 + 1440) % 1440
        let diff = (newEnd - oldStartMins + 1440) % 1440
        hour = newEnd / 60
        minute = newEnd % 60
        if (Self.minSmartWindowMinutes...Self.maxSmartWindowMinutes).contains(diff) {
            smartWindowMinutes = diff
        } else if diff > 0 && diff < Self.minSmartWindowMinutes {
            smartWindowMinutes = Self.minSmartWindowMinutes
        } else {
            smartWindowMinutes = currentW
        }
    }
}

// MARK: - Smart wake (dynamic light-sleep window)

/// One physiological observation captured inside a smart wake window.
public struct RingSmartWakeSample: Equatable, Sendable {
    public let at: Date
    public let hr: Int?
    public let stepDelta: Int

    public init(at: Date, hr: Int? = nil, stepDelta: Int = 0) {
        self.at = at
        self.hr = hr
        self.stepDelta = stepDelta
    }
}

/// Which signal triggered an early light-sleep wake inside the smart wake window.
public enum RingSmartWakeReason: String, Codable, Equatable, Sendable {
    case motionStir
    case heartRateRise
}

/// Outcome of evaluating a smart wake alarm inside or after its window.
public enum RingSmartWakeDecision: Equatable, Sendable {
    /// Movement or heart-rate rise detected inside `[scheduled - smartWindow, scheduled)`.
    case fireEarly(scheduled: Date, earlyBy: TimeInterval, reason: RingSmartWakeReason)
    /// Deadline reached without an earlier trigger (falls back to fixed alarm semantics).
    case fire(scheduled: Date, lateBy: TimeInterval)
    /// Deadline passed past `grace` with no runtime.
    case missed(scheduled: Date)
    /// Inside the smart wake window, still waiting for movement or heart-rate evidence.
    case monitoring(scheduled: Date)
    /// Nothing to do (disabled, already handled, or outside window/grace).
    case idle
}

/// Pure wake-cue heuristic over live observations collected during the smart wake window.
///
/// The ring does not stream real-time hypnogram labels, so this uses conservative physiological
/// cues rather than claiming a sleep stage:
///   1. Meaningful observed step movement (`stepDelta >= minMotionStepDelta`).
///   2. Sustained heart-rate elevation above either the wearer's personal deep-sleep HR baseline
///      or (when fewer than 3 prior nights exist) the window's own earlier minimum HR.
public enum RingSmartWakeDetector {
    public static let validHRRange = 35...160
    /// Minimum real step delta in one descriptor to count as a wake stir (avoids tiny hand twitches).
    public static let minMotionStepDelta = 5

    public static func detectLightSleep(samples: [RingSmartWakeSample],
                                        windowStart: Date,
                                        deepHRBaseline: Double?) -> RingSmartWakeReason? {
        let inWindow = samples
            .filter { $0.at >= windowStart }
            .sorted { $0.at < $1.at }

        // Signal 1: Motion stir (meaningful step increment inside the wake window).
        if inWindow.contains(where: { $0.stepDelta >= minMotionStepDelta }) {
            return .motionStir
        }

        // Signal 2: Heart-rate rise / exit from deep trough.
        let hrSamples = inWindow.compactMap { sample -> (at: Date, hr: Int)? in
            guard let hr = sample.hr, validHRRange.contains(hr) else { return nil }
            return (sample.at, hr)
        }

        if let deepHRBaseline {
            guard hrSamples.count >= 2 else { return nil }
            let last = hrSamples[hrSamples.count - 1]
            let prev = hrSamples[hrSamples.count - 2]
            guard last.at.timeIntervalSince(prev.at) >= 60 else { return nil }

            // Require BOTH of the last two readings (spaced >= 60 s) to be elevated so one noisy
            // optical sample can't wake the wearer early.
            if Double(prev.hr) >= deepHRBaseline + 5.0 && Double(last.hr) >= deepHRBaseline + 5.0 {
                return .heartRateRise
            }
            if hrSamples.count >= 3,
               let earlierMin = hrSamples.dropLast(2).map(\.hr).min(),
               prev.hr >= earlierMin + 4,
               last.hr >= earlierMin + 4,
               Double(last.hr) >= deepHRBaseline + 3.0 {
                return .heartRateRise
            }
            return nil
        }

        // Cold start (<3 prior nights): require 3 valid samples spanning >= 120 s.
        guard hrSamples.count >= 3,
              let first = hrSamples.first,
              let last = hrSamples.last,
              last.at.timeIntervalSince(first.at) >= 120 else {
            return nil
        }
        let prev = hrSamples[hrSamples.count - 2]
        if let earlierMin = hrSamples.dropLast().map(\.hr).min(),
           last.hr >= earlierMin + 5 {
            return .heartRateRise
        }
        if let prePairMin = hrSamples.dropLast(2).map(\.hr).min(),
           prev.hr >= prePairMin + 4,
           last.hr >= prePairMin + 4 {
            return .heartRateRise
        }
        return nil
    }
}

// MARK: - What the scheduler decided, and why

/// The outcome of one evaluation. `.skip` carries a reason so the UI can tell the user what
/// happened instead of leaving them to guess why the ring stayed quiet — a silent alarm with no
/// explanation is the single worst failure this feature has.
public enum RingAlarmDecision: Equatable, Sendable {
    /// Buzz now. `scheduled` is the wall-clock time the alarm was set for; `lateBy` is how far
    /// past it we actually got runtime. Report `lateBy` rather than implying we hit the mark.
    case fire(scheduled: Date, lateBy: TimeInterval)
    /// The alarm's moment passed without us ever getting runtime inside `grace`. Recorded, not
    /// delivered — and worth showing the user, because it means the mechanism failed, not the clock.
    case missed(scheduled: Date)
    /// Nothing to do (disabled, already handled, or the time simply hasn't come).
    case idle
}

/// Why a due alarm was not delivered to the motor. Distinct from `.missed`: these are conditions
/// we can see and explain right now.
public enum RingAlarmBlock: String, Equatable, Sendable {
    case ringOnCharger
    case ringUnsupported
    case linkNotReady
    case ringBusy
}

// MARK: - Scheduling

public enum RingAlarmSchedule {
    /// How late a wake-up buzz is still worth delivering. Past this the alarm is `.missed`.
    ///
    /// 15 minutes is a judgement call, not a measurement: long enough to absorb a quiet overnight
    /// link (the night keepalive is 60 s and the ring's own pushes are intermittent — a couple of
    /// minutes of silence is ordinary), short enough that the buzz still lands inside the window
    /// where being woken is the point.
    public static let defaultGrace: TimeInterval = 15 * 60

    /// How long before the alarm to start holding the link open. See `warmUpTarget`.
    ///
    /// 5 minutes against a ring that pushes something roughly every 2.5 minutes gives us about two
    /// chances to catch an opening — enough to make catching one likely without burning radio for
    /// any longer than the problem needs.
    public static let defaultWarmUp: TimeInterval = 5 * 60

    /// The upcoming occurrence if `now` is inside its warm-up window, else nil.
    ///
    /// ══ WHY A WARM-UP EXISTS ══
    ///
    /// A suspended app cannot start a BLE write — the ring has to hand us the first slice of
    /// runtime, and it does that on its own ~2.5 min beat. That bounds how late the buzz can be if
    /// we simply wait. But once we ARE running, a request/response chain renews itself: every
    /// write we send comes back as a CoreBluetooth callback, and every callback is another slice.
    /// This project already depends on exactly that — the overnight history drain runs to
    /// completion while suspended because its own page acks keep renewing the window.
    ///
    /// So: take the first opening in the last few minutes before the alarm and hold the link from
    /// there through the alarm time, and the buzz goes out in seconds instead of on the ring's
    /// next spontaneous beat. It cannot make the alarm certain — we still need ONE opening inside
    /// the window to start from — but it converts "late by up to the push cadence" into "late by
    /// the poll interval", which is the difference between minutes and seconds.
    public static func warmUpTarget(alarm: RingAlarm,
                                    now: Date,
                                    warmUp: TimeInterval = defaultWarmUp,
                                    calendar: Calendar = .current) -> Date? {
        guard alarm.isEnabled, warmUp > 0 else { return nil }
        guard let next = nextOccurrence(after: now, alarm: alarm, calendar: calendar) else { return nil }
        return next.timeIntervalSince(now) <= warmUp ? next : nil
    }

    /// The most recent moment this alarm was scheduled to go off at or before `now`, or nil if
    /// there wasn't one in the last week (which only happens for a sparse `weekdays` set).
    ///
    /// Walks back day by day rather than doing calendar arithmetic on a fixed 86 400 s day, so a
    /// DST transition can't shift the alarm by an hour. `date(bySettingHour:)` resolves the times
    /// that don't exist on a spring-forward morning to the next valid instant.
    public static func mostRecentOccurrence(onOrBefore now: Date,
                                            alarm: RingAlarm,
                                            calendar: Calendar = .current) -> Date? {
        for dayOffset in 0...7 {
            guard let day = calendar.date(byAdding: .day, value: -dayOffset, to: now),
                  let candidate = calendar.date(bySettingHour: alarm.hour, minute: alarm.minute,
                                                second: 0, of: day) else { continue }
            guard candidate <= now else { continue }
            let weekday = calendar.component(.weekday, from: candidate)
            if alarm.repeats(onWeekday: weekday) { return candidate }
        }
        return nil
    }

    /// The next moment this alarm will go off strictly after `now`. Used for the settings screen's
    /// "next alarm" line and to place the backup notification.
    public static func nextOccurrence(after now: Date,
                                      alarm: RingAlarm,
                                      calendar: Calendar = .current) -> Date? {
        for dayOffset in 0...7 {
            guard let day = calendar.date(byAdding: .day, value: dayOffset, to: now),
                  let candidate = calendar.date(bySettingHour: alarm.hour, minute: alarm.minute,
                                                second: 0, of: day) else { continue }
            guard candidate > now else { continue }
            let weekday = calendar.component(.weekday, from: candidate)
            if alarm.repeats(onWeekday: weekday) { return candidate }
        }
        return nil
    }

    /// Decide what to do with `alarm` right now.
    ///
    /// - Parameters:
    ///   - lastHandledAt: the scheduled time of the last occurrence we already acted on (fired OR
    ///     recorded missed). NOT the time we acted — storing the OCCURRENCE is what makes this
    ///     idempotent across the many wake-ups a single morning produces. nil = never handled.
    ///   - grace: how late a buzz is still worth delivering.
    ///
    /// Called on every scrap of background runtime, so it must be cheap and must never fire twice
    /// for one morning.
    public static func decide(alarm: RingAlarm,
                              now: Date,
                              lastHandledAt: Date?,
                              grace: TimeInterval = defaultGrace,
                              calendar: Calendar = .current) -> RingAlarmDecision {
        guard alarm.isEnabled else { return .idle }
        guard let scheduled = mostRecentOccurrence(onOrBefore: now, alarm: alarm,
                                                   calendar: calendar) else { return .idle }
        // Already dealt with this occurrence (or a later one — a clock change can walk `scheduled`
        // backwards, and re-firing an alarm the user has already been woken by is unforgivable).
        if let lastHandledAt, lastHandledAt >= scheduled { return .idle }
        let lateBy = now.timeIntervalSince(scheduled)
        if lateBy <= grace { return .fire(scheduled: scheduled, lateBy: lateBy) }
        return .missed(scheduled: scheduled)
    }

    /// The upcoming occurrence if `now` is inside its smart wake window `[next - smartWindow, next)`,
    /// else `nil`.
    public static func smartWindowTarget(alarm: RingAlarm,
                                         now: Date,
                                         calendar: Calendar = .current) -> Date? {
        guard alarm.isEnabled, alarm.smartWindow > 0 else { return nil }
        guard let next = nextOccurrence(after: now, alarm: alarm, calendar: calendar) else { return nil }
        let remaining = next.timeIntervalSince(now)
        return (remaining > 0 && remaining <= alarm.smartWindow) ? next : nil
    }

    /// Up to `count` consecutive upcoming occurrences strictly after `now` (used to pre-arm
    /// multiple days of AlarmKit deadlines so repeating phone alarms survive the app staying closed).
    public static func upcomingOccurrences(after now: Date,
                                           alarm: RingAlarm,
                                           count: Int,
                                           calendar: Calendar = .current) -> [Date] {
        guard alarm.isEnabled, count > 0 else { return [] }
        var out: [Date] = []
        var cursor = now
        while out.count < count,
              let next = nextOccurrence(after: cursor, alarm: alarm, calendar: calendar) {
            out.append(next)
            cursor = next
        }
        return out
    }

    /// Decide what to do with a smart wake alarm right now.
    ///
    /// At or past the deadline, this delegates straight to `decide(...)` so fixed-alarm fallback
    /// and grace semantics stay identical. Inside `[target - smartWindow, target)`, it fires early
    /// as soon as `RingSmartWakeDetector` spots movement or a sustained heart-rate rise.
    public static func decideSmart(alarm: RingAlarm,
                                   now: Date,
                                   lastHandledAt: Date?,
                                   samples: [RingSmartWakeSample],
                                   deepHRBaseline: Double?,
                                   grace: TimeInterval = defaultGrace,
                                   calendar: Calendar = .current) -> RingSmartWakeDecision {
        let base = decide(alarm: alarm, now: now, lastHandledAt: lastHandledAt, grace: grace, calendar: calendar)
        if case .fire(let scheduled, let lateBy) = base {
            return .fire(scheduled: scheduled, lateBy: lateBy)
        }
        // Prioritize an active upcoming smart wake window over a stale prior-day `.missed` so
        // yesterday's unhandled occurrence never swallows today's monitoring window.
        if let target = smartWindowTarget(alarm: alarm, now: now, calendar: calendar),
           lastHandledAt == nil || lastHandledAt! < target {
            let windowStart = target.addingTimeInterval(-alarm.smartWindow)
            if let reason = RingSmartWakeDetector.detectLightSleep(samples: samples,
                                                                   windowStart: windowStart,
                                                                   deepHRBaseline: deepHRBaseline) {
                return .fireEarly(scheduled: target, earlyBy: target.timeIntervalSince(now), reason: reason)
            }
            return .monitoring(scheduled: target)
        }
        if case .missed(let scheduled) = base {
            return .missed(scheduled: scheduled)
        }
        return .idle
    }
}

// MARK: - Smart wake HR probe gate

/// Pure decision for whether an automatic smart-wake live heart-rate probe may start right now.
///
/// Mirrors `PointerWalkGate`'s pure-function style so the full decision (including delegating to
/// `PointerWalkGate.autoMeasureMayStart` so overnight-quiet is never bypassed) is unit-testable
/// without CoreBluetooth or a live `RingSession`.
public enum RingSmartWakeProbeGate {
    public enum Decision: Equatable, Sendable {
        case start
        case skipProbeRunning
        case skipOutsideWindow
        case skipAlreadyHandled
        case skipCooldown
        case skipNotSubscribed
        case skipCharging
        case skipLinkNotReady
        case skipLinkBusy
        case skipPointerQuiet
    }

    /// Non-pointer, non-link preconditions checked before asking `RingPointerQuiet` so a held
    /// probe is only recorded when a probe would genuinely have started.
    public static func preconditionsMet(probeRunning: Bool,
                                        inSmartWindow: Bool,
                                        alreadyHandled: Bool,
                                        lastProbeAt: Date?,
                                        now: Date,
                                        cooldown: TimeInterval,
                                        notifySubscribed: Bool,
                                        charging: Bool) -> Bool {
        guard !probeRunning, inSmartWindow, !alreadyHandled else { return false }
        if let lastProbeAt, now.timeIntervalSince(lastProbeAt) < cooldown { return false }
        return notifySubscribed && !charging
    }

    public static func decide(probeRunning: Bool,
                              inSmartWindow: Bool,
                              alreadyHandled: Bool,
                              lastProbeAt: Date?,
                              now: Date,
                              cooldown: TimeInterval,
                              notifySubscribed: Bool,
                              charging: Bool,
                              link: PointerWalkGate.LinkState,
                              inSleepWindow: @autoclosure () -> Bool,
                              clockQuiet: @autoclosure () -> Bool) -> Decision {
        if probeRunning { return .skipProbeRunning }
        if !inSmartWindow { return .skipOutsideWindow }
        if alreadyHandled { return .skipAlreadyHandled }
        if let lastProbeAt, now.timeIntervalSince(lastProbeAt) < cooldown { return .skipCooldown }
        if !notifySubscribed { return .skipNotSubscribed }
        if charging { return .skipCharging }
        if !link.ready { return .skipLinkNotReady }
        if link.busy { return .skipLinkBusy }
        guard PointerWalkGate.autoMeasureMayStart(link: link,
                                                  inSleepWindow: inSleepWindow(),
                                                  clockQuiet: clockQuiet()) else {
            return .skipPointerQuiet
        }
        return .start
    }
}
