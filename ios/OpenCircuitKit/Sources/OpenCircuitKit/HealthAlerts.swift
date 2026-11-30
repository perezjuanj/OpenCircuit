// Local health-alert policy — the PURE decision layer shared by the high-HR / low-SpO2 /
// elevated-HR-while-inactive alerts (#73) AND the skin-temp / fever notifications (#85).
//
// The ring has NO vibration motor, so every alert is a phone notification (pp.txt:46223
// "App can receive the following notifications only when connected to the ring"). This file
// holds only the THRESHOLD + DE-DUPE + DND (quiet-hours) math — no Apple frameworks — so it
// unit-tests on the CLI. The `UNUserNotificationCenter` glue + UserDefaults persistence live
// in the app target (HealthNotificationCenter.swift), which routes BOTH tickets through this
// ONE engine (a single quiet-hours window, a single de-dupe namespace).
//
// Thresholds are user-configurable with sensible defaults — never a hardcoded reading of a
// person's data. Evidence: `highHrRemind`/`highHrRemindEnable`, `keyHeartRateReminderValue`;
// `lowSpo2Value`, `keyLowSpO2Detected` (SpO2 severity ≥95 / 90-95 / 75-90 / <75); 10-min
// sustained-while-non-exercising HR trigger (pp.txt:45915). Fever (0x14) + the four skin-temp
// flags (0x10–0x13) come from `SkinTempBaseline` (#69) and `VitalsBaseline` (#72).

import Foundation

/// Every user-facing health notification, across #73 (HR/SpO2), #85 (temp/fever),
/// #84 (reminders), and #86 (charging complete). One enum = one de-dupe namespace,
/// so the same condition can't re-fire from two code paths.
public enum HealthNotification: String, CaseIterable, Codable, Sendable {
    // #73 — heart rate & blood oxygen
    case highHR
    case lowSpO2
    case elevatedHRInactive
    // #85 — skin temperature (the four SkinTempBaseline flags) + fever
    case skinTempRise            // 0x12 skinTempAbnormalRise
    case skinTempDrop            // 0x13 skinTempAbnormalDrop
    case skinTempFluctuationRise // 0x10 skinTempFluctuationRise
    case skinTempFluctuationDrop // 0x11 skinTempFluctuationDrop
    case fever                   // 0x14 feverAbnormal (HR + temp cross-reference, #72)
    // #84 — app-side reminders
    case sedentaryReminder = "reminder.sedentary"
    case wearReminder      = "reminder.wear"
    case bedtimeReminder   = "reminder.bedtime"
    // #86 — battery charging complete
    case chargingComplete  = "battery.chargingComplete"
    // #183 — the once-a-morning overnight-signals verdict. APPENDED AT THE VERY END, NEVER
    // INSERTED: `NotificationGate.filter` returns survivors in `allCases` DECLARATION ORDER, so
    // appending leaves the relative order of every already-shipped pair byte-identical while an
    // insertion would silently reorder delivery for the four shipped families. The explicit String
    // rawValue keeps the persisted `alerts.health.lastFired` / `alerts.health.lastNight` ledger keys
    // stable. Pinned by `HealthNotificationOrderTests`.
    case headacheSigns     = "headache.signs"
    // Possible-illness signs (`IllnessSignals`): two or more overnight vitals moved the way they do
    // early in an infection. Appended after #183 under the same rule (append, explicit rawValue).
    // A per-NIGHT alert in the temp family: `TempFeverNotifications.notificationSet` holds it.
    case illnessSigns      = "illness.signs"
}

// MARK: - Quiet hours (shared DND window)

/// A single nightly quiet-hours window, shared by every alert. Minutes are since-midnight (the
/// same timezone-free convention as `SleepWindow`), so a window may wrap past midnight.
public struct QuietHours: Equatable, Sendable {
    public var enabled: Bool
    public var startMinutes: Int
    public var endMinutes: Int

    public init(enabled: Bool = false, startMinutes: Int = 22 * 60, endMinutes: Int = 7 * 60) {
        self.enabled = enabled
        self.startMinutes = startMinutes
        self.endMinutes = endMinutes
    }

    /// Whether `date` falls inside the quiet window. Disabled ⇒ never. Handles a window that wraps
    /// past midnight (e.g. 22:00 → 07:00). A zero-length window (start == end) is treated as empty.
    public func contains(_ date: Date, calendar: Calendar = .current) -> Bool {
        guard enabled, startMinutes != endMinutes else { return false }
        let c = calendar.dateComponents([.hour, .minute], from: date)
        let m = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        if startMinutes < endMinutes {           // same-day window
            return m >= startMinutes && m < endMinutes
        }
        return m >= startMinutes || m < endMinutes // wraps past midnight
    }
}

// MARK: - De-dupe / DND gate

/// Decides whether a notification may fire NOW given quiet hours + an anti-spam backoff. Pure so
/// the routing is fully testable; the app persists `lastFired` and posts the survivors.
public struct NotificationGate: Equatable, Sendable {
    /// Minimum spacing between repeats of the SAME notification (anti-spam backoff).
    public var renotifyInterval: TimeInterval
    public init(renotifyInterval: TimeInterval = 2 * 3600) {
        self.renotifyInterval = renotifyInterval
    }

    public func shouldFire(_ n: HealthNotification, now: Date,
                           lastFired: [HealthNotification: Date],
                           quietHours: QuietHours, calendar: Calendar = .current) -> Bool {
        if quietHours.contains(now, calendar: calendar) { return false }
        if let fired = lastFired[n], now.timeIntervalSince(fired) < renotifyInterval { return false }
        return true
    }

    /// The subset of `candidates` allowed to fire now, in stable `HealthNotification.allCases` order.
    public func filter(_ candidates: [HealthNotification], now: Date,
                       lastFired: [HealthNotification: Date],
                       quietHours: QuietHours, calendar: Calendar = .current) -> [HealthNotification] {
        let set = Set(candidates)
        return HealthNotification.allCases.filter {
            set.contains($0) && shouldFire($0, now: now, lastFired: lastFired,
                                           quietHours: quietHours, calendar: calendar)
        }
    }
}

// MARK: - #73 thresholds + evaluator

/// One blood-oxygen reading (percent) with its time. SpO2 is stored as a 0…1 fraction elsewhere;
/// callers convert to whole percent so the threshold reads in the same units the user configures.
public struct SpO2Reading: Equatable, Sendable {
    public let percent: Int
    public let time: Date
    public init(percent: Int, time: Date) { self.percent = percent; self.time = time }
}

/// User-configurable thresholds for the HR/SpO2 alerts (#73). Defaults are conservative and
/// documented; each rule has its own enable flag so a user can opt out per-rule.
public struct HealthAlertThresholds: Equatable, Sendable {
    public var highHREnabled: Bool
    public var highHRBpm: Int
    public var lowSpO2Enabled: Bool
    public var lowSpO2Percent: Int
    /// How many readings at/below `lowSpO2Percent` must land inside `lowSpO2Window` before the
    /// alert may fire. See `lowSpO2` for why a single reading is not enough. `1` restores the
    /// pre-persistence behaviour byte-for-byte (the kill-switch).
    public var lowSpO2MinReadings: Int
    /// The span the qualifying readings must fall inside.
    public var lowSpO2Window: TimeInterval
    /// Largest allowed spacing between two CONSECUTIVE qualifying readings still counted as the
    /// same desaturation. Wider than the ~5-min SpO2 duty cycle so one skipped slot doesn't break
    /// a real run, narrower than the window so two unrelated dips can't pair up.
    public var lowSpO2MaxGap: TimeInterval
    public var elevatedHREnabled: Bool
    public var elevatedHRBpm: Int
    public var elevatedSustained: TimeInterval
    /// Max gap between consecutive readings still counted as one continuous elevated run (so a
    /// lone spike hours apart isn't "sustained").
    public var elevatedMaxGap: TimeInterval

    public init(highHREnabled: Bool = true,
                highHRBpm: Int = 120,
                lowSpO2Enabled: Bool = true,
                lowSpO2Percent: Int = 90,
                lowSpO2MinReadings: Int = 2,
                lowSpO2Window: TimeInterval = 30 * 60,
                lowSpO2MaxGap: TimeInterval = 20 * 60,
                elevatedHREnabled: Bool = true,
                elevatedHRBpm: Int = 100,
                elevatedSustained: TimeInterval = 10 * 60,
                elevatedMaxGap: TimeInterval = 5 * 60) {
        self.highHREnabled = highHREnabled
        self.highHRBpm = highHRBpm
        self.lowSpO2Enabled = lowSpO2Enabled
        self.lowSpO2Percent = lowSpO2Percent
        self.lowSpO2MinReadings = lowSpO2MinReadings
        self.lowSpO2Window = lowSpO2Window
        self.lowSpO2MaxGap = lowSpO2MaxGap
        self.elevatedHREnabled = elevatedHREnabled
        self.elevatedHRBpm = elevatedHRBpm
        self.elevatedSustained = elevatedSustained
        self.elevatedMaxGap = elevatedMaxGap
    }
}

/// One step-count snapshot's observation window + delta, carrying the device's own timestamps.
/// A pure value type so the #144 activity-gate math is testable off the app's SwiftData
/// `StoredStepSample` model (which is app-target-only). The app maps each `StoredStepSample` to one
/// of these before handing them to `activeStepIntervals`.
public struct StepWindow: Equatable, Sendable {
    public let start: Date
    public let end: Date
    public let delta: Int
    public init(start: Date, end: Date, delta: Int) {
        self.start = start; self.end = end; self.delta = delta
    }
}

/// One fired alert with the reading that triggered it (for the "… detected at [time]" copy).
public struct HealthAlertHit: Equatable, Sendable {
    public let notification: HealthNotification
    public let value: Double   // bpm for HR alerts, percent for SpO2
    public let time: Date
    public init(notification: HealthNotification, value: Double, time: Date) {
        self.notification = notification; self.value = value; self.time = time
    }
}

// NOTE: the evaluator below is the THRESHOLD layer and is deliberately age-blind. Whether a crossing
// may notify — only while its reading is fresh, at most once — is decided on top of it by
// `LiveHealthAlerts` (decision 32, #234), which is what the app calls.

public enum HealthAlertEvaluator {

    /// The worst (highest) HR reading at/above the threshold, or nil. "High heart rate detected at
    /// [time]" (pp.txt:48405) — an instantaneous crossing.
    public static func highHR(_ samples: [HRSample], thresholdBpm: Int) -> HRSample? {
        samples.filter { $0.bpm >= thresholdBpm }.max { $0.bpm < $1.bpm }
    }

    /// The worst (lowest) reading across every PERSISTENT low-SpO2 run, or nil. "Low blood oxygen
    /// detected at [time]" (pp.txt:48398).
    ///
    /// ══ WHY A SINGLE READING IS NOT ENOUGH ══
    ///
    /// 🟢 MEASURED on a tester's own 2026-08-11 night, decoded from the `0x4c` bytes in their
    /// diagnostics export: 141 SpO2 epochs across the night, of which EXACTLY ONE sat at/below the
    /// default 90 % threshold — 89 % at 07:04 — and its four nearest SpO2 neighbours read
    /// 97 / 96 / **89** / 95 / 96. One epoch, 8 points below its own immediate neighbourhood, is a
    /// perfusion/motion artifact, not a desaturation; the ring's own high-fidelity path already
    /// median-filters exactly this shape away before taking extremes (`OSASpO2.medianFilter`, "used
    /// to reject single-window spikes"). The un-gated rule fired a full "Low blood oxygen detected"
    /// alert on it, and did so most nights — which is what drove testers to report that the alert
    /// "loses its importance because it doesn't seem accurate". An alert that is wrong most times it
    /// fires trains people to ignore the time it is right, so the persistence gate is a SAFETY
    /// change, not merely a UX one.
    ///
    /// THE RULE. Fire only when `minReadings` readings at/below the threshold fall inside one
    /// `window`-long span AND no two CONSECUTIVE qualifying readings are more than `maxGap` apart.
    /// The gap term is what stops two unrelated single-epoch artifacts 28 minutes apart from
    /// pairing up into a fake "run"; the window term is what stops a slow all-night drift from
    /// accumulating one. A genuine desaturation — apnea is cyclic, and altitude/illness is
    /// sustained — produces many qualifying readings inside one window and is unaffected.
    ///
    /// Returns the WORST (lowest) reading across every qualifying run. That is identical to the old
    /// rule's value and time whenever the night's deepest reading belongs to a qualifying run —
    /// which is every night the gate was designed to keep. It deliberately DIFFERS when the deepest
    /// reading is an isolated artifact the gate just decided to ignore: for
    /// [70 %@01:00, 89 %@04:00, 88 %@04:05] the old rule said 70 % and this says 88 %, because
    /// reporting a depth we have already classified as noise would undo the whole point.
    /// (`testLowSpO2IgnoresDepthFromNonQualifyingRuns` pins exactly that case.)
    ///
    /// ⚠️ THE OBVIOUS IMPLEMENTATION IS WRONG, AND IT IS WRONG IN THE UNSAFE DIRECTION. Returning as
    /// soon as `minReadings` is satisfied reports the minimum of the first qualifying WINDOW — a
    /// PREFIX of the run, not its nadir. Adversarial review measured both failure shapes:
    ///   • [90 %@03:00, 90 %@03:05, 79 %@03:10, 82 %@03:15] reported "90 % at 03:00" where the old
    ///     rule reported 79 % — understating the depth AND misplacing the time;
    ///   • a shallow 90/90 pair at 01:00 followed by a genuine 78/76/74 run at 04:00 reported the
    ///     01:00 pair and never named the 74 %.
    /// The depth is the entire payload of the copy, and understating a desaturation is the unsafe
    /// direction. So the sweep below classifies EVERY run first and only then takes the minimum.
    ///
    /// `minReadings <= 1` restores the pre-persistence behaviour exactly: `lowSpO2Runs` then makes
    /// every reading its own run, which is the old "worst reading at/below threshold" over the whole
    /// series. That is the
    /// kill-switch — `HealthAlertThresholds.lowSpO2MinReadings` is the one knob to turn.
    ///
    /// `since` is the recency cut (the last time this notification fired). It is applied HERE, after
    /// the runs are built, rather than by the caller pre-filtering the series — because pre-filtering
    /// SPLITS a run. A desaturation straddling a previous fire would lose its earlier readings, drop
    /// below `minReadings`, and vanish entirely, where the pre-persistence rule still reported it.
    /// Runs are therefore classified on the FULL series and a run survives if it carries at least one
    /// reading strictly newer than `since` — so the depth reported is the real run's, and an
    /// already-finished run cannot re-alert.
    public static func lowSpO2(_ readings: [SpO2Reading], thresholdPercent: Int,
                               minReadings: Int = 2,
                               window: TimeInterval = 30 * 60,
                               maxGap: TimeInterval = 20 * 60,
                               since: Date? = nil) -> SpO2Reading? {
        let cut = since ?? .distantPast
        // A run must both QUALIFY and carry something new since the last fire. Depth is then taken
        // over the whole surviving run — including readings older than `cut` — because the number
        // shown must be the desaturation's real nadir, not the nadir of whatever part of it happens
        // to postdate the previous notification.
        let live = lowSpO2Runs(readings, thresholdPercent: thresholdPercent, minReadings: minReadings,
                               window: window, maxGap: maxGap)
            .filter { $0.contains { $0.time > cut } }
        return lowest(live.flatMap { $0 })
    }

    /// The QUALIFYING low-SpO2 runs of `readings`, each in time order — the classification half of
    /// `lowSpO2`, shared with `LiveHealthAlerts`. With `minReadings <= 1` (the kill-switch) every
    /// reading at/below the threshold is its own run.
    public static func lowSpO2Runs(_ readings: [SpO2Reading], thresholdPercent: Int,
                                   minReadings: Int = 2,
                                   window: TimeInterval = 30 * 60,
                                   maxGap: TimeInterval = 20 * 60) -> [[SpO2Reading]] {
        // `percent > 0` drops the "no reading" sentinel; the decoder's own 70…100 plausibility
        // guard (`BulkRecord.spo2Percent`) has already rejected impossible bytes upstream.
        let low = readings.filter { $0.percent > 0 && $0.percent <= thresholdPercent }
            .sorted { $0.time < $1.time }
        guard !low.isEmpty else { return [] }
        guard minReadings > 1 else { return low.map { [$0] } }

        // Split into runs of readings joined by <= maxGap. The gap term is what stops two unrelated
        // single-epoch artifacts far apart from pairing into a fake run.
        var runs: [[SpO2Reading]] = []
        var current: [SpO2Reading] = [low[0]]
        for i in 1 ..< low.count {
            if low[i].time.timeIntervalSince(low[i - 1].time) > maxGap {
                runs.append(current)
                current = []
            }
            current.append(low[i])
        }
        runs.append(current)

        // A run QUALIFIES when `minReadings` of its readings fall inside one `window`-long span.
        // Checking a sliding span inside the run (rather than requiring the whole run to fit the
        // window) is what lets a long, genuinely sustained desaturation qualify instead of being
        // disqualified for lasting too long.
        func qualifies(_ run: [SpO2Reading]) -> Bool {
            guard run.count >= minReadings else { return false }
            var first = 0
            for i in run.indices {
                while run[i].time.timeIntervalSince(run[first].time) > window { first += 1 }
                if i - first + 1 >= minReadings { return true }
            }
            return false
        }
        return runs.filter(qualifies)
    }

    /// Lowest reading, ties broken by the EARLIEST time so the same series always words itself the
    /// same way. nil for an empty series.
    static func lowest(_ readings: [SpO2Reading]) -> SpO2Reading? {
        readings.min { a, b in a.percent == b.percent ? a.time < b.time : a.percent < b.percent }
    }

    /// The reading that COMPLETES a continuous run of HR ≥ threshold spanning ≥ `minDuration`,
    /// or nil. Mirrors the APK's "HR exceeds the set maximum for a continuous 10 minutes while in a
    /// non-exercising state" (pp.txt:45915). The caller is responsible for passing only inactive /
    /// non-exercising samples (#61 sharpens that gate); the sustained-window math is here.
    public static func elevatedHRInactive(_ samples: [HRSample], thresholdBpm: Int,
                                          minDuration: TimeInterval,
                                          maxGap: TimeInterval = 5 * 60) -> HRSample? {
        elevatedHRInactiveReadings(samples, thresholdBpm: thresholdBpm, minDuration: minDuration,
                                   maxGap: maxGap).first
    }

    /// EVERY reading at which a continuous run of HR ≥ threshold has lasted ≥ `minDuration`, in time
    /// order: the one that completes a run and each one that continues it. `elevatedHRInactive` is
    /// the first of these; `LiveHealthAlerts` needs the rest, because a run that completed over 30
    /// minutes ago but is still going is live now.
    public static func elevatedHRInactiveReadings(_ samples: [HRSample], thresholdBpm: Int,
                                                  minDuration: TimeInterval,
                                                  maxGap: TimeInterval = 5 * 60) -> [HRSample] {
        let sorted = samples.sorted { $0.start < $1.start }
        var out: [HRSample] = []
        var runStart: Date?
        var prev: Date?
        for s in sorted {
            guard s.bpm >= thresholdBpm else { runStart = nil; prev = nil; continue }
            if let p = prev, s.start.timeIntervalSince(p) > maxGap {
                runStart = s.start            // gap too big — start a fresh run here
            } else if runStart == nil {
                runStart = s.start
            }
            prev = s.start
            if let rs = runStart, s.start.timeIntervalSince(rs) >= minDuration { out.append(s) }
        }
        return out
    }

    /// Default cap on a step snapshot's window width still treated as a discrete activity burst
    /// (#144). Normal per-reading step windows are the gap between two step readings — seconds on the
    /// live poll, up to a few minutes across a background drain — comfortably under this. A window
    /// WIDER than this is the day-wide `[startOfDay, sampleDate]` FALLBACK that `StoredStepSample`
    /// records on a fresh baseline / day rollover (no prior same-day reading to anchor to); those run
    /// to multiple hours and must be excluded from the gate (see `activeStepIntervals`). Chosen short
    /// on purpose: it cleanly excludes every hours-long fallback, and erring short only risks
    /// under-gating (an occasional post-workout false alarm) — never the catastrophic direction of
    /// suppressing a real cardiac crossing.
    public static let maxActivityWindow: TimeInterval = 30 * 60

    /// Build the concurrent-activity intervals for the HR gate (#144) from step snapshots, dropping:
    ///  - zero/negative-`delta` windows (no actual movement), and
    ///  - windows WIDER than `maxActivityWindow` — the day-wide `[startOfDay, sampleDate]` FALLBACK
    ///    `StoredStepSample` records on a fresh baseline / day rollover. This exclusion is
    ///    SAFETY-CRITICAL: feeding a multi-hour fallback window into `nonExercising` would suppress
    ///    EVERY HR crossing since midnight — including a genuine resting tachycardia — a health-safety
    ///    false negative, the worst outcome. Excluding it costs at most an occasional missed gate (a
    ///    post-workout false alarm), which is the far safer failure direction.
    public static func activeStepIntervals(_ steps: [StepWindow],
                                           maxActivityWindow: TimeInterval = maxActivityWindow)
    -> [(Date, Date)] {
        steps.filter { $0.delta > 0 && $0.end.timeIntervalSince($0.start) <= maxActivityWindow }
             .map { ($0.start, $0.end) }
    }

    /// How far BEFORE the ring's own activity-start marker its session is treated as exercise.
    /// The ring stamps the start when it has RECOGNISED the activity, not when it began: the
    /// official 4.2.1 UI requires ≥ 10 min of continuous activity before a workout is recognised
    /// (see `AutomaticWorkoutDetection.swift`), and 🟡 the one labelled bout we have — a walk that
    /// began 10:40 — was stamped 10:52:05. Without this lead, a bout whose HR is elevated from its
    /// first minute leaves up to that lag un-gated — itself a "sustained ≥ 10 min" elevated run.
    public static let ringActivityLead: TimeInterval = 10 * 60

    /// The ring's own activity sessions (`RingEventLog.activitySessions`) as activity intervals
    /// for `nonExercising`, each widened back by `lead`. The trailing recovery tail is added by
    /// `nonExercising`'s own `pad`, exactly as for step windows.
    ///
    /// WHY THE STEP GATE ALONE CANNOT DO THIS (2026-09-27, phone-log-proven): while the ring
    /// considers the wearer active it stops pushing to the phone with the link still up, so a
    /// suspended app records NO steps for the bout and receives its HR only afterwards as history.
    /// The step gate then has no positive evidence and every such walk alarms.
    public static func ringActivityIntervals(_ sessions: [(Date, Date)],
                                             lead: TimeInterval = ringActivityLead) -> [(Date, Date)] {
        sessions.map { ($0.0.addingTimeInterval(-lead), $0.1) }
    }

    /// Drop HR samples that overlap concurrent step activity (or its `pad`-long recovery tail), so
    /// exercise heart rate can't trip the resting high-HR / elevated-while-inactive alarms (#144).
    /// A sample is EXCLUDED when its device timestamp `start` lies inside any `activeIntervals`
    /// window `[from, to]` — or within `pad` after `to`, covering the post-exercise HR recovery
    /// tail. Match is by the DEVICE timestamps carried on BOTH series (never wall-clock arrival):
    /// all-day HR and steps ride in on the same ~hourly background drains with timestamps 30–60+
    /// min old, so only their device times line up.
    ///
    /// KEY SAFETY PROPERTY: this only ever SUPPRESSES on positive evidence of concurrent activity.
    /// An empty `activeIntervals` (no step data synced for the window) returns the series unchanged,
    /// so a genuine resting tachycardia with no steps still fires and missing step data can never
    /// silence a real alert. It never narrows the lookback window — it filters by activity overlap,
    /// not recency.
    public static func nonExercising(_ hr: [HRSample], activeIntervals: [(Date, Date)],
                                     pad: TimeInterval = 10 * 60) -> [HRSample] {
        guard !activeIntervals.isEmpty else { return hr }
        return hr.filter { sample in
            !activeIntervals.contains { interval in
                sample.start >= interval.0 && sample.start <= interval.1.addingTimeInterval(pad)
            }
        }
    }

    /// Evaluate all three #73 rules and return the hits (disabled rules are skipped). `inactiveHR`
    /// is the HR series for the sustained-while-inactive rule; the instantaneous rules use `hr`.
    public static func evaluate(hr: [HRSample], spo2: [SpO2Reading], inactiveHR: [HRSample],
                                thresholds: HealthAlertThresholds,
                                lastFired: [HealthNotification: Date] = [:]) -> [HealthAlertHit] {
        var hits: [HealthAlertHit] = []
        let freshHR = hr.filter { $0.start > (lastFired[.highHR] ?? .distantPast) }
        let freshInactiveHR = inactiveHR.filter {
            $0.start > (lastFired[.elevatedHRInactive] ?? .distantPast)
        }
        // NOTE the asymmetry, and do NOT "tidy" it into a third pre-filter. `highHR` is a per-reading
        // max and `elevatedHRInactive` re-derives its own runs from whatever it is given, so trimming
        // their inputs is safe. `lowSpO2` classifies RUNS, and trimming its input mid-run splits one —
        // dropping a straddling desaturation below `minReadings` and losing it entirely. It therefore
        // takes the cut as a parameter and applies it after the runs exist.

        if thresholds.highHREnabled, let s = highHR(freshHR, thresholdBpm: thresholds.highHRBpm) {
            hits.append(HealthAlertHit(notification: .highHR, value: Double(s.bpm), time: s.start))
        }
        if thresholds.lowSpO2Enabled,
           let s = lowSpO2(spo2, thresholdPercent: thresholds.lowSpO2Percent,
                           minReadings: thresholds.lowSpO2MinReadings,
                           window: thresholds.lowSpO2Window,
                           maxGap: thresholds.lowSpO2MaxGap,
                           since: lastFired[.lowSpO2]) {
            hits.append(HealthAlertHit(notification: .lowSpO2, value: Double(s.percent), time: s.time))
        }
        if thresholds.elevatedHREnabled,
           let s = elevatedHRInactive(freshInactiveHR, thresholdBpm: thresholds.elevatedHRBpm,
                                      minDuration: thresholds.elevatedSustained,
                                      maxGap: thresholds.elevatedMaxGap) {
            hits.append(HealthAlertHit(notification: .elevatedHRInactive, value: Double(s.bpm), time: s.start))
        }
        return hits
    }
}

// MARK: - Live instant alerts (decision 32, #234)

/// One instant alert that may notify now, and the watermark it claims if it does.
public struct LiveHealthAlert: Equatable, Sendable {
    public let hit: HealthAlertHit
    /// The end of the latest reading this alert covers, clamped to the evaluation's `now`. Persist it
    /// as the kind's watermark when the alert notifies, so none of those readings can notify again.
    public let watermark: Date
    public init(hit: HealthAlertHit, watermark: Date) {
        self.hit = hit; self.watermark = watermark
    }
}

/// The instant alerts (high heart rate, low blood oxygen, elevated heart rate while inactive) are
/// LIVE OR NOT AT ALL — decision 32, #234 (Juan, 2026-10-01: "alerts should come live when they
/// happen").
///
/// The rule, in full:
///  - FRESH ONLY. An alert notifies only for a reading that ended at most `maxReadingAge` (90 min,
///    decision 37) before the evaluation's `now`. A crossing that arrives later than that (a link
///    that dropped all evening, a catch-up after hours) or that happened inside quiet hours never
///    notifies. It stays in the charts.
///  - THE READING'S OWN TIME. Freshness is measured from the sample's end, never from when it
///    synced. An end after `now` (clock skew) is clamped to `now`; a reading that has not even
///    STARTED by `now` is dropped, as the app always has.
///  - QUIET HOURS. A reading taken inside the quiet window never notifies, even once the window
///    ends and the reading is still fresh — it is suppressed, never delivered later. (The gate
///    separately holds everything while `now` is inside the window, as before.)
///  - AT MOST ONCE. Freshness plus the 2 h backoff already give this today: by the time the backoff
///    lets a kind through again, every reading that notified is older than `maxReadingAge`. The
///    WATERMARK keeps it true where that argument breaks — if the backoff is ever made no longer than
///    `maxReadingAge`, or for a reading whose end was clamped to `now` (a clock-skewed future end,
///    which stays "fresh" until real time passes it). A reading is NEW only if it started after the
///    kind's watermark: the end of the latest reading that already notified, clamped to `now`. The
///    caller persists `LiveHealthAlert.watermark` synchronously, before its first `await`,
///    alongside the gate's `lastFired`.
///
/// What this covers, and what it gives up (decision 37): by day a crossing reaches the phone on the
/// first regular background sync after it — the ring drains about hourly (`HistoryDrainCadence`,
/// day arm) and the strap syncs about hourly — and 90 minutes is one such sync plus 30 minutes of
/// wake-timing slack, so those crossings notify, on the ring and the strap alike. A catch-up after a
/// long gap (overnight, the app closed for hours) brings readings too old to notify; that is the
/// decision. KNOWN LIMIT, documented and not changed: a ring in battery saver drains every 3 h by
/// day, so some of its crossings still arrive too old. The strap's "about hourly" depends on its
/// wakes (#225: reconnect, idle-link traffic, BGTasks, the iPhone's step-count delivery); while the
/// wearer is sedentary with the phone set down, step delivery may not fire, so an
/// elevated-while-inactive crossing can age past the limit before a sync (unmeasured; build 60's
/// `helio-link` breadcrumbs will show it). For a truly live heart-rate alert the strap also buzzes
/// on its own thresholds (#230).
///
/// Night-level notifications (skin temperature, fever, headache signs, the morning summary),
/// reminders and battery are NOT instant alerts and are untouched by this: they describe a night or
/// a schedule, not a moment.
public enum LiveHealthAlerts {

    /// How old a reading may be and still notify: its end at most this long before `now`,
    /// INCLUSIVE (a reading exactly 90 minutes old still notifies — the decision says "at most").
    /// Decision 32 (#234), widened from 30 to 90 minutes by decision 37: one hourly background sync
    /// plus 30 minutes of slack, the same for every device. The one number to change if the rule
    /// ever moves.
    public static let maxReadingAge: TimeInterval = 90 * 60

    /// How far back the caller fetches readings. NOT a delivery window: nothing older than
    /// `maxReadingAge` can notify. It exists so a rule that needs a run has the run's earlier
    /// readings — an elevated stretch that began before the freshness limit and is still going, or a
    /// low-SpO2 run whose first qualifying reading predates the fresh one.
    ///
    /// INVARIANT: at least `maxReadingAge` plus the longest rule window (the 30-minute low-SpO2
    /// window). Below that, the oldest fresh reading's run loses its early readings and silently
    /// fails to qualify. Pinned by `testTheContextWindowCoversTheFreshnessLimitPlusTheLongestRuleWindow`.
    public static let contextWindow: TimeInterval = 2 * 3600

    /// The kinds this rule governs. Disjoint from the night-level and reminder families by design.
    public static let notificationSet: Set<HealthNotification> = [.highHR, .lowSpO2, .elevatedHRInactive]

    /// A reading's time for freshness: its end, clamped to `now`.
    public static func readingTime(end: Date, now: Date) -> Date { min(end, now) }

    /// Whether a reading that ended at `end` is fresh enough to notify at `now`.
    public static func isFresh(end: Date, now: Date) -> Bool {
        now.timeIntervalSince(readingTime(end: end, now: now)) <= maxReadingAge
    }

    /// The instant alerts that may notify at `now`, before the shared gate (backoff, and `now`
    /// inside quiet hours) — the caller still routes them through `NotificationGate`.
    ///
    /// Each rule reads its whole series for context (runs need their earlier readings) but only
    /// ever REPORTS a reading that is fresh, new since the watermark, and outside quiet hours. For
    /// low SpO2 that means the depth shown is the lowest FRESH reading of a qualifying run, not the
    /// run's all-time nadir: an older, deeper reading is exactly the late news this rule refuses to
    /// send.
    public static func evaluate(hr: [HRSample], spo2: [SpO2Reading], inactiveHR: [HRSample],
                                thresholds: HealthAlertThresholds,
                                watermark: [HealthNotification: Date],
                                quietHours: QuietHours,
                                now: Date,
                                calendar: Calendar = .current) -> [LiveHealthAlert] {
        func isNew(_ start: Date, _ n: HealthNotification) -> Bool {
            start <= now && start > (watermark[n] ?? .distantPast)
        }
        func live(end: Date) -> Bool {
            isFresh(end: end, now: now)
                && !quietHours.contains(readingTime(end: end, now: now), calendar: calendar)
        }
        var out: [LiveHealthAlert] = []

        if thresholds.highHREnabled {
            let eligible = hr.filter {
                $0.bpm >= thresholds.highHRBpm && isNew($0.start, .highHR) && live(end: $0.end)
            }
            if let s = HealthAlertEvaluator.highHR(eligible, thresholdBpm: thresholds.highHRBpm),
               let mark = eligible.map({ readingTime(end: $0.end, now: now) }).max() {
                out.append(LiveHealthAlert(
                    hit: HealthAlertHit(notification: .highHR, value: Double(s.bpm), time: s.start),
                    watermark: mark))
            }
        }

        if thresholds.lowSpO2Enabled {
            // Runs are classified on the FULL series, never a pre-trimmed one: trimming splits a run
            // and can drop it below `minReadings` (see `HealthAlertEvaluator.lowSpO2`). An SpO2
            // reading carries one time, its start, which is used as its end here — conservative by
            // at most one epoch.
            let runs = HealthAlertEvaluator.lowSpO2Runs(
                spo2.filter { $0.time <= now }, thresholdPercent: thresholds.lowSpO2Percent,
                minReadings: thresholds.lowSpO2MinReadings, window: thresholds.lowSpO2Window,
                maxGap: thresholds.lowSpO2MaxGap)
            let eligible = runs.joined().filter { isNew($0.time, .lowSpO2) && live(end: $0.time) }
            if let s = HealthAlertEvaluator.lowest(eligible),
               let mark = eligible.map({ readingTime(end: $0.time, now: now) }).max() {
                out.append(LiveHealthAlert(
                    hit: HealthAlertHit(notification: .lowSpO2, value: Double(s.percent), time: s.time),
                    watermark: mark))
            }
        }

        if thresholds.elevatedHREnabled {
            // Readings at or before the watermark are cut BEFORE the runs are built, as the
            // `lastFired` cut always was: a run that already notified has to re-accumulate its
            // sustained span from new readings before it can notify again.
            let series = inactiveHR.filter { isNew($0.start, .elevatedHRInactive) }
            let eligible = HealthAlertEvaluator.elevatedHRInactiveReadings(
                series, thresholdBpm: thresholds.elevatedHRBpm,
                minDuration: thresholds.elevatedSustained, maxGap: thresholds.elevatedMaxGap)
                .filter { live(end: $0.end) }
            if let s = eligible.last,
               let mark = eligible.map({ readingTime(end: $0.end, now: now) }).max() {
                out.append(LiveHealthAlert(
                    hit: HealthAlertHit(notification: .elevatedHRInactive, value: Double(s.bpm),
                                        time: s.start),
                    watermark: mark))
            }
        }
        return out
    }

    /// The watermarks to persist for the alerts that the gate let through. Call it with the gate's
    /// output, before the first `await`.
    public static func watermarks(fired: [HealthNotification],
                                  from alerts: [LiveHealthAlert]) -> [HealthNotification: Date] {
        var out: [HealthNotification: Date] = [:]
        for a in alerts where fired.contains(a.hit.notification) { out[a.hit.notification] = a.watermark }
        return out
    }
}

// MARK: - #85 routing (temp flags + fever → notifications)

public enum TempFeverNotifications {
    /// The #85 skin-temp/fever notifications — the ones that de-dupe per night. Single source of
    /// truth so every classifier (`notifications` routing, the app-side `isTempFever` filter, and
    /// the disclaimer logic) stays in lock-step; adding a skin-temp case means adding it here once.
    public static let notificationSet: Set<HealthNotification> = [
        .skinTempRise, .skinTempDrop, .skinTempFluctuationRise, .skinTempFluctuationDrop, .fever,
        .illnessSigns,
    ]

    /// Timezone-stable `yyyymmdd` day key for a night's start-of-day. Used as the per-night ledger
    /// key instead of a raw instant: an instant (`timeIntervalSince1970`) shifts under westward
    /// travel between two syncs of the same night, which could re-fire the duplicate; the calendar
    /// day components do not.
    public static func dayKey(for night: Date, calendar: Calendar = .current) -> Int {
        let c = calendar.dateComponents([.year, .month, .day], from: night)
        return (c.year ?? 0) * 10_000 + (c.month ?? 0) * 100 + (c.day ?? 0)
    }

    /// Map the four `SkinTempBaseline` anomaly flags (#69) + the suspected-fever flag (#72) to the
    /// notifications they should raise. Pure flag→notification routing; the de-dupe/DND gate and
    /// posting happen in the shared app-side center. (#85)
    ///
    /// `illness` (`IllnessSignals`): when it is suspected and fever is NOT, `.illnessSigns` is added
    /// and replaces the plain skin-temperature RISE alerts whenever its own copy already names the
    /// temperature rise, so one night doesn't send "skin temperature jumped" and "possible illness
    /// signs" back to back. Fever wins over it: fever is the more specific, more actionable alert.
    public static func notifications(flags: SkinTempBaseline.AnomalyFlags,
                                     feverSuspected: Bool,
                                     illness: IllnessSignals.Assessment? = nil) -> [HealthNotification] {
        let illnessFires = !feverSuspected && (illness?.isSuspected ?? false)
        let illnessNamesTemp = illnessFires && (illness?.signals.contains(.skinTempRise) ?? false)
        var out: [HealthNotification] = []
        if flags.abnormalRise && !illnessNamesTemp { out.append(.skinTempRise) }
        if flags.abnormalDrop { out.append(.skinTempDrop) }
        if flags.fluctuationRise && !illnessNamesTemp { out.append(.skinTempFluctuationRise) }
        if flags.fluctuationDrop { out.append(.skinTempFluctuationDrop) }
        if feverSuspected { out.append(.fever) }
        if illnessFires { out.append(.illnessSigns) }
        return out
    }

    /// Per-NIGHT de-dupe for the skin-temp/fever notifications. Each of these flags pertains to ONE
    /// overnight summary, so once we've notified for a given night it must NOT re-fire on later
    /// syncs of the same night — the 2h anti-spam backoff alone would re-raise the same night's flag
    /// every couple hours all day (the user sees the same "skin temperature dropped" alert after
    /// every sync). Keeps only the flags whose night is strictly newer than the last night already
    /// notified for that flag; a fresh night's summary re-arms it. `night` and the map values are
    /// timezone-stable `yyyymmdd` day keys (see `dayKey(for:)`).
    public static func freshForNight(_ candidates: [HealthNotification], night: Int,
                                     lastNotifiedNight: [HealthNotification: Int]) -> [HealthNotification] {
        candidates.filter { n in
            guard let last = lastNotifiedNight[n] else { return true }
            return night > last
        }
    }
}

// MARK: - #183 routing (overnight-signals verdict → the morning notification)

/// The once-a-morning "last night was unusual for you" notification (#183).
///
/// ══ READ THE COPY RULE BEFORE YOU TOUCH ANY STRING IN HERE ══
///
/// This notification reports WHAT WE MEASURED. It never states, implies, or numerically hints that
/// a headache is coming, and the word "headache" appears nowhere in its title or body.
///
/// The arithmetic behind that rule is in `HeadacheSignals.swift` §1: the published ceiling for
/// physiology-only headache forecasting is AUC ≈ 0.62–0.68, and at this feature's operating point
/// (flag the top 10 % of the user's OWN days) that is ~26 % precision — about three in four flagged
/// mornings do not become a headache. A FORECAST at that precision is wrong three times in four. A
/// MEASUREMENT at that precision is true every single time, because the thing being asserted is the
/// deviation itself, which we actually observed. That is the entire difference, and it is why the
/// notification exists at all rather than waiting on proof that may never arrive.
///
/// The user opted into a feature called "Headache signals", so the context is already theirs.
/// Putting the word into the alert converts a true statement ("these signals drifted") into a false
/// one ("you are about to get a headache") without adding one bit of information.
///
/// Consequences, so nobody has to re-derive them:
///  - NO probability, percentage, score, "risk", "early warning", "likely" or "may get" phrasing;
///  - NO actions on the notification — see the category registration in `AppDelegate.swift` for the
///    label-bias reason. Quick-reply buttons that appear only on flagged mornings would collect
///    ground-truth labels conditioned on our own flag and permanently inflate every later precision
///    number by construction;
///  - it fires AT MOST ONCE PER CALENDAR DAY (`freshForDay`), never on the rolling 2 h backoff.
public enum HeadacheSignsNotifications {

    /// Membership, as its own set rather than a case added to `TempFeverNotifications`. That
    /// separation is load-bearing: the temp family's set also drives the per-NIGHT ledger filter and
    /// the disclaimer branch, and widening it by accident would put this notification on the wrong
    /// ledger convention.
    public static let notificationSet: Set<HealthNotification> = [.headacheSigns]

    /// The `UNNotificationCategory` identifier, so the registration site (`AppDelegate`) and the
    /// posting site (`HealthNotificationCenter.post`) read ONE constant. The category carries no
    /// actions — deliberately; see the type comment above.
    public static let categoryIdentifier = "headache.signs"

    // MARK: Delivery window

    /// Hard never-fire window, in minutes since local midnight, enforced INDEPENDENTLY of the user's
    /// quiet-hours toggle. 🔴 PROVISIONAL.
    ///
    /// This window is deliberately INDEPENDENT of the quiet-hours setting, and stays that way now
    /// that `HealthAlertDefaults` registers `quietEnabled: true` (22:00–07:00) — quiet hours are a
    /// user PREFERENCE they may switch off, whereas this notification must never fire at 04:00 for
    /// anyone. `QuietHours.init` still defaults `enabled: false`, so a caller constructing one
    /// directly gets no protection either. Every other family in this file is a reading the user
    /// asked to hear about; this one is a summary of a night that is already over. Holding it until
    /// morning costs nothing, while a 04:00 buzz costs sleep — one of the very inputs being
    /// measured. A verdict computed before the window simply waits: the day ledger is still fresh,
    /// so the next evaluate pass inside the window delivers it.
    public static let earliestMinutes = 7 * 60
    public static let latestMinutes = 21 * 60

    /// Whether `date`'s local time-of-day is inside the hard delivery window.
    public static func withinDeliveryWindow(_ date: Date, calendar: Calendar = .current) -> Bool {
        let c = calendar.dateComponents([.hour, .minute], from: date)
        let m = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        return m >= earliestMinutes && m < latestMinutes
    }

    // MARK: Per-DAY ledger

    /// Timezone-stable `yyyymmdd` key for a calendar day. Forwards to `TempFeverNotifications` so
    /// there is exactly ONE implementation of the day-key math in the codebase — an instant would
    /// shift under westward travel between two syncs of the same morning and re-fire the duplicate;
    /// calendar day components do not.
    public static func dayKey(for day: Date, calendar: Calendar = .current) -> Int {
        TempFeverNotifications.dayKey(for: day, calendar: calendar)
    }

    /// Per-DAY de-dupe. The verdict describes ONE night, so once a day has been notified it must not
    /// re-fire on any later sync that day.
    ///
    /// This must NOT be left to the shared 2 h anti-spam backoff. That is exactly the bug the #85
    /// temp flags hit and documented in `freshForNight` above: with a 2 h backoff the same morning's
    /// verdict re-appears after every sync, all day. The rule is identical to `freshForNight` —
    /// keep only candidates whose key is strictly newer than the one already notified — so it
    /// forwards rather than re-implementing it; the separate NAME exists so a reader at the call
    /// site sees "day", and the separate `notificationSet` keeps the temp family's night ledger and
    /// disclaimer branch from being widened by accident.
    public static func freshForDay(_ candidates: [HealthNotification], day: Int,
                                   lastNotifiedDay: [HealthNotification: Int]) -> [HealthNotification] {
        TempFeverNotifications.freshForNight(candidates, night: day, lastNotifiedNight: lastNotifiedDay)
    }

    // MARK: The decision

    /// Whether this morning's frozen verdict may be raised as a notification candidate NOW.
    ///
    /// UNLOCK — `frozenDayCount >= tuning.minDaysForBanding` (21). This is the NATURAL floor, not a
    /// proof gate: below it `HeadacheSignals.band` cannot produce a band at all, so there is
    /// literally nothing to report. It deliberately replaces the plan-of-record's
    /// "no alert until this user's own logged headaches show the detector beats chance", which for a
    /// typical episodic user is ~10 months (§1.1) — an unshippable wait for a notification that only
    /// ever claims to have measured something. Those per-user statistics are still computed; they
    /// now drive `retired` below (fire, measure, and switch it OFF for users it demonstrably does
    /// not help) instead of gating the first fire. Same statistics, inverted polarity.
    ///
    /// `frozenDayCount` must be counted over the SAME trailing `bandWindowDays` window the band was
    /// taken against — a lifetime count would unlock a user who has 21 rows spread over two years
    /// and whose percentile budget is therefore built on almost nothing.
    ///
    /// `band` is the FROZEN band of record, never a live recompute: re-deriving it at notify time
    /// would let the alert disagree with the card the user opens two seconds later.
    ///
    /// `suppressedBy` withholds only the NOTIFICATION — the score is still computed, stored and
    /// shown (`HeadacheSignals.assess` gates 5/6). Fever wins because HRV↓ + RHR↑ + temp↑ IS the
    /// fever signature and the existing fever alert is the more actionable one; "already logged one
    /// today" wins because telling someone their morning was unusual while they are already in it
    /// is noise.
    public static func candidates(enabled: Bool,
                                  band: HeadacheSignals.Band?,
                                  suppressedBy: HeadacheSignals.Suppression?,
                                  frozenDayCount: Int,
                                  retired: Bool,
                                  now: Date,
                                  lastNotifiedDay: [HealthNotification: Int],
                                  tuning: HeadacheSignals.Tuning = HeadacheSignals.Tuning(),
                                  calendar: Calendar = .current) -> [HealthNotification] {
        guard enabled,
              // The auto-retire QUALITY MONITOR has switched this off for this user, because their
              // own logged headaches show the flag is not helping them. A retired user keeps the
              // card and the log; they just stop being interrupted.
              !retired,
              band == .flagged,
              suppressedBy == nil,
              frozenDayCount >= tuning.minDaysForBanding,
              withinDeliveryWindow(now, calendar: calendar)
        else { return [] }
        return freshForDay([.headacheSigns], day: dayKey(for: now, calendar: calendar),
                           lastNotifiedDay: lastNotifiedDay)
    }

    // MARK: Copy

    /// Plain words for one feature, for the "what drifted" sentence. Lower-case; the copy builder
    /// capitalises the first one.
    ///
    /// These name the OBSERVABLE, not the analytic term. "Arousal let-down" and "schedule shift" are
    /// our vocabulary, not the user's, and a notification is the worst place to teach it.
    public static func plainName(_ feature: HeadacheSignals.Feature) -> String {
        plainName(feature, in: .module)
    }

    /// `bundle` is the Kit's own, or one of its `.lproj` bundles: the tests render the German and
    /// Spanish notification through it whatever language the test host runs in.
    static func plainName(_ feature: HeadacheSignals.Feature, in bundle: Bundle = .module) -> String {
        switch feature {
        case .sleepEfficiencyDrop:    return String(localized: "sleep efficiency", bundle: bundle)
        case .arousalLetdown:         return String(localized: "daytime heart rate", bundle: bundle)
        case .hrvDeviation:           return String(localized: "heart rate variability", bundle: bundle)
        case .restingHRDeviation:     return String(localized: "resting heart rate", bundle: bundle)
        case .sleepFragmentation:     return String(localized: "time awake in bed", bundle: bundle)
        case .sleepDurationDeviation: return String(localized: "sleep duration", bundle: bundle)
        case .scheduleShift:          return String(localized: "bedtime", bundle: bundle,
                                                            comment: "A headache signal's name, lower-case, inserted into 'X drifted furthest from your usual range'")
        case .skinTempDeviation:      return String(localized: "skin temperature", bundle: bundle)
        case .perimenstrual:          return String(localized: "cycle phase", bundle: bundle)
        }
    }

    /// The RING-DERIVED features that drifted furthest, largest first, at most `limit`.
    ///
    /// `weighted` maps a feature to its WEIGHTED contribution (effective weight × ramp position) —
    /// the share of the index that feature actually supplied. Ranking on the ramp alone would let a
    /// 0.08-weight feature outrank a 0.18-weight one that moved the number more.
    ///
    /// `perimenstrual` is EXCLUDED even though it can carry weight: it is a calendar lookup, and it
    /// did not "drift from your usual range" — saying so would misdescribe a date as a measurement.
    /// Ties break by `Feature.allCases` declaration order, so the same morning always words itself
    /// the same way.
    public static func topSignals(_ weighted: [HeadacheSignals.Feature: Double],
                                  limit: Int = 2) -> [HeadacheSignals.Feature] {
        let order = Dictionary(uniqueKeysWithValues:
            HeadacheSignals.Feature.allCases.enumerated().map { ($0.element, $0.offset) })
        return weighted
            .filter { $0.key.isRingDerived && $0.value > 0 }
            .sorted {
                $0.value == $1.value ? (order[$0.key] ?? 0) < (order[$1.key] ?? 0) : $0.value > $1.value
            }
            .prefix(max(0, limit))
            .map(\.key)
    }

    /// The period a named feature was actually MEASURED over, as a trailing phrase.
    ///
    /// Eight of the nine features are nightly; `arousalLetdown` is the exception, and the whole
    /// reason this exists. It compares yesterday's WAKING heart rate with the day before's
    /// (`HeadacheSignals.assess`, the let-down term), so the blanket "last night" this copy used to
    /// append to whatever it named asserted a measurement of a night that term never looks at. The
    /// one sentence this entire design rests on being LITERALLY TRUE cannot carry a timeframe that
    /// is sometimes wrong. The app-side `HeadacheSignalCopy.unreadClause` solved the same problem
    /// for the missing-input sentence; this mirrors its approach.
    /// The one phrase that means "overnight". Extracted so the TITLE can ask whether every named
    /// signal is nightly without re-encoding the answer — a second copy of the string is how the
    /// title and the body drift apart, which is the exact defect this pair of functions exists to
    /// prevent.
    static let nightlyPhrase = String(localized: "last night", bundle: .module)

    public static func timeframe(_ feature: HeadacheSignals.Feature) -> String {
        isDaytime(feature) ? String(localized: "over the past two days", bundle: .module) : nightlyPhrase
    }

    /// Whether `timeframe` is the daytime phrase. The copy below picks its whole sentence by this, so
    /// the timeframe and the sentence can't disagree.
    static func isDaytime(_ feature: HeadacheSignals.Feature) -> Bool { feature == .arousalLetdown }

    /// The notification copy. A MEASUREMENT, never a forecast — see the type comment.
    ///
    /// The timeframe FOLLOWS the signals that were named rather than being a constant suffix. Two
    /// signals measured over the same period share one trailing phrase — the common all-nightly
    /// case, which keeps the compact sentence it always had; only a mixed pair pays the extra words
    /// to spell both out. A notification body that wraps past the expanded-notification budget is its own failure.
    ///
    /// Each case is ONE whole sentence in the catalog (#397, decision 101a): German and Spanish
    /// inflect the verb for one or two subjects and put the timeframe elsewhere, so a sentence glued
    /// from name + verb phrase + timeframe was ungrammatical in both. Only the signal names are
    /// inserted. Pinned by `HealthAlertsHeadacheTests.testCopyIsAMeasurementNeverAForecast`: no
    /// "headache", no percentage, no probability, no "risk"/"warning"/"likely"/"predict"/"will"; by
    /// `testTheTimeframeFollowsTheNamedSignals` for the daytime term; and by
    /// `HeadacheNotificationTranslationTests` for the German and Spanish sentences.
    public static func copy(topSignals: [HeadacheSignals.Feature]) -> (title: String, body: String) {
        copy(topSignals: topSignals, in: .module)
    }

    static func copy(topSignals: [HeadacheSignals.Feature], in bundle: Bundle = .module) -> (title: String, body: String) {
        // Tail kept short (was "That is what we measured — it is not a forecast."): the longest
        // mixed-timeframe pair plus the disclaimer wrapped past the expanded-notification budget
        // `NotificationBudget` sets (`AllNotificationsFitTests`). Same claim.
        let body: String
        switch topSignals.count {
        case 0:
            // The frozen row carried no legible per-feature detail (an older row, or a decode
            // miss). Still true, still a measurement — just less specific. Naming a feature we
            // cannot actually evidence would be the one thing worse than being vague. Nothing
            // daytime can be named here, so the nightly phrase is the correct one.
            body = String(localized: "Several of your overnight signals drifted furthest from your usual range last night (estimate). A measurement, not a forecast.", bundle: bundle, comment: "Headache-signal notification body, no signal named")
        case 1:
            let name = sentenceCased(plainName(topSignals[0], in: bundle))
            body = isDaytime(topSignals[0])
                ? String(localized: "\(name) drifted furthest from your usual range over the past two days (estimate). A measurement, not a forecast.", bundle: bundle, comment: "Headache-signal notification body; %@ is one signal's name, e.g. 'Daytime heart rate'")
                : String(localized: "\(name) drifted furthest from your usual range last night (estimate). A measurement, not a forecast.", bundle: bundle, comment: "Headache-signal notification body; %@ is one signal's name, e.g. 'Resting heart rate'")
        default:
            let (first, second) = (topSignals[0], topSignals[1])
            let a = sentenceCased(plainName(first, in: bundle)), b = plainName(second, in: bundle)
            switch (isDaytime(first), isDaytime(second)) {
            case (false, false):
                body = String(localized: "\(a) and \(b) drifted furthest from your usual range last night (estimate). A measurement, not a forecast.", bundle: bundle, comment: "Headache-signal notification body; two signal names, both measured overnight")
            case (true, true):
                body = String(localized: "\(a) and \(b) drifted furthest from your usual range over the past two days (estimate). A measurement, not a forecast.", bundle: bundle, comment: "Headache-signal notification body; two signal names, both measured over the past two days")
            case (false, true):
                body = String(localized: "\(a) last night and \(b) over the past two days drifted furthest from your usual range (estimate). A measurement, not a forecast.", bundle: bundle, comment: "Headache-signal notification body; first name measured overnight, second over the past two days")
            case (true, false):
                body = String(localized: "\(a) over the past two days and \(b) last night drifted furthest from your usual range (estimate). A measurement, not a forecast.", bundle: bundle, comment: "Headache-signal notification body; first name measured over the past two days, second overnight")
            }
        }
        // The TITLE has to follow the signals too, for the same reason the body does. When the only
        // named driver is the daytime let-down term (a D−2 → D−1 comparison), "last night" asserts a
        // timeframe nothing was measured over — the title would contradict the body directly beneath
        // it. Reachable, if uncommon: gate 4 requires a nightly anchor to be PRESENT, not to
        // CONTRIBUTE, so a day can score entirely on the daytime term.
        let allDaytime = !topSignals.isEmpty && topSignals.allSatisfy(isDaytime)
        let title = allDaytime ? String(localized: "Your recent signals stood out", bundle: bundle)
            : String(localized: "Last night was unusual for you", bundle: bundle)
        return (title, body)
    }

    private static func sentenceCased(_ s: String) -> String {
        guard let first = s.first else { return s }
        return String(first).uppercased() + s.dropFirst()
    }
}
