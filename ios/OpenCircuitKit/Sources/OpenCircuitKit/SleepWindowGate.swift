// The session's sleep-window read for the overnight-quiet drain gate — `RingSession.isInSleepWindow`'s
// decision, moved here unchanged so the ways it can read "awake" mid-sleep are unit-testable (#280).
// The rationale for each rule lives on `RingSession.isInSleepWindow` and its stored properties; this
// file only holds the arithmetic. `OvernightQuiet` is the clock floor that every automatic
// pointer walker adds on top (`HistoryDrainCadence` for drains, `PointerWalkGate` for the rest).

import Foundation

public enum SleepWindowGate {

    /// The learned (generous skin-temp) window ends at wake + `SleepWindow.habitualInterval`'s 1.5 h
    /// `wakeMargin`; the drain gate trims that back off to the learned wake ("earliest wake").
    public static let drainWakeMarginTrim: TimeInterval = 5400
    /// Fail-safe ceiling: overnight-quiet never holds longer than this past the earliest wake.
    public static let maxQuietPastLearnedWake: TimeInterval = 6 * 3600

    /// Which rule decided the read (decision 102d's `sleep-window:` breadcrumb). The raw value is the
    /// breadcrumb's name for it.
    public enum Branch: String, Sendable {
        case explicitIn = "explicit-in"
        case explicitOut = "explicit-out"
        case learnedTrimmedAway = "learned-trimmed-away"
        case learnedBeforeStart = "learned-before-start"
        case learnedCeiling = "learned-ceiling"
        case learnedDeepNight = "learned-deep-night"
        case learnedWalkLatch = "learned-walk-latch"
        case learnedPastEarliestWakeHeld = "learned-past-earliest-wake-held"
        case fallbackIn = "fallback-in"
        case fallbackOut = "fallback-out"
        case noWindow = "no-window"

        public var isInWindow: Bool {
            switch self {
            case .explicitIn, .learnedDeepNight, .learnedPastEarliestWakeHeld, .fallbackIn: return true
            case .explicitOut, .learnedTrimmedAway, .learnedBeforeStart, .learnedCeiling, .learnedWalkLatch,
                 .fallbackOut, .noWindow: return false
            }
        }
    }

    /// The read with the rule that decided it and the window it was judged against (the session's
    /// window, else the fallback's; nil for `.noWindow`).
    public struct Resolution: Equatable, Sendable {
        public let branch: Branch
        public let window: DateInterval?
        public var isInWindow: Bool { branch.isInWindow }

        /// `in=1 branch=learned-deep-night window=22:30-08:00`: the bounds as clock times in
        /// `timeZone`, machine text (`MachineFormat`), no health value.
        public func breadcrumb(timeZone: TimeZone? = nil) -> String {
            let bounds: String
            if let window {
                let f = MachineFormat.dateFormatter("HH:mm", timeZone: timeZone)
                bounds = "\(f.string(from: window.start))-\(f.string(from: window.end))"
            } else {
                bounds = "none"
            }
            return "in=\(isInWindow ? 1 : 0) branch=\(branch.rawValue) window=\(bounds)"
        }
    }

    /// Whether `now` is inside the sleep window, as `RingSession` resolves it.
    ///
    /// - Parameters:
    ///   - nightWindow: the resolved window, or nil before `refreshNightWindowIfNeeded` has run.
    ///   - isExplicit: `nightWindow` is an explicit schedule (iOS Sleep / manual), trusted as-is.
    ///   - morningWakeConfirmedAt: the walking latch past the earliest wake (learned windows only).
    ///   - fallback: the stored bed/wake schedule's window, consulted only when `nightWindow` is nil.
    public static func isInSleepWindow(now: Date,
                                       nightWindow: DateInterval?,
                                       isExplicit: Bool,
                                       morningWakeConfirmedAt: Date?,
                                       fallback: () -> DateInterval?) -> Bool {
        resolve(now: now, nightWindow: nightWindow, isExplicit: isExplicit,
                morningWakeConfirmedAt: morningWakeConfirmedAt, fallback: fallback).isInWindow
    }

    /// `isInSleepWindow` with the branch that decided it. The same arithmetic, rule for rule.
    public static func resolve(now: Date,
                               nightWindow: DateInterval?,
                               isExplicit: Bool,
                               morningWakeConfirmedAt: Date?,
                               fallback: () -> DateInterval?) -> Resolution {
        if let w = nightWindow {
            func r(_ b: Branch) -> Resolution { Resolution(branch: b, window: w) }
            if isExplicit { return r(w.contains(now) ? .explicitIn : .explicitOut) }
            let earliestWake = w.end.addingTimeInterval(-drainWakeMarginTrim)
            guard earliestWake > w.start else { return r(.learnedTrimmedAway) }  // trimmed away → treat as awake
            if now < w.start { return r(.learnedBeforeStart) }                   // before tonight's bedtime
            let ceiling = earliestWake.addingTimeInterval(maxQuietPastLearnedWake)
            if now >= ceiling { return r(.learnedCeiling) }                      // fail-safe: force the one morning drain
            if now < earliestWake { return r(.learnedDeepNight) }                // deep night, before any plausible wake
            // Past the learned wake: quiet until a walk is seen THIS night (a latch from before
            // `w.start` belongs to an earlier night and is ignored).
            if let confirmed = morningWakeConfirmedAt, confirmed >= w.start, confirmed <= now { return r(.learnedWalkLatch) }
            return r(.learnedPastEarliestWakeHeld)
        }
        guard let w = fallback() else { return Resolution(branch: .noWindow, window: nil) }
        return Resolution(branch: w.contains(now) ? .fallbackIn : .fallbackOut, window: w)
    }
}
