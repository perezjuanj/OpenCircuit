// PeriodQuickLogRule.swift — what a one-tap / Siri "log my period" and "my period ended" do to the
// logged periods. Pure date math over `CyclePredictor.PeriodEntry`, so every branch is covered by the
// Kit suite; the app's intents (`PeriodLogIntent.swift`) only apply the decision through the one
// existing write path, `LocalStore.savePeriodEntry`.
//
// The shortcut never asks for dates, so it must never create a second row for a period that is
// already logged, and it must never assert more bleeding days to Apple Health than the user said.
// The rules below are written around those two constraints.

import Foundation

public enum PeriodQuickLogRule {

    /// What "Log Period" does today.
    public enum LogDecision: Equatable, Sendable {
        /// No logged period covers today or ended yesterday: start a new OPEN period on `day`
        /// (start of today). An open period is what the in-app sheet saves with "Log end date" off,
        /// so it auto-extends to Apple Health the same way, up to the existing cap.
        case start(day: Date)
        /// Today is already inside the logged period that starts on `start`. Nothing new is
        /// created; the caller may still update the flow if the user stated one.
        case alreadyLogged(start: Date)
        /// The period that starts on `start` last covered YESTERDAY, so today continues it: set its
        /// end to `toDay` (start of today) rather than opening a second, adjacent period.
        case extend(start: Date, toDay: Date)
    }

    /// What "End Period" does today.
    public enum EndDecision: Equatable, Sendable {
        /// Set the last day of the period that starts on `start` to `onDay` (start of today).
        case end(start: Date, onDay: Date)
        /// The period that starts on `start` already has today as its last day.
        case alreadyEnded(start: Date)
        /// The newest period is OPEN but started longer ago than the app auto-extends an open
        /// period (`CyclePredictor.maxAutoExtendPeriodDays`). Ending it today would assert every
        /// day since its start to Apple Health, which the user never said; they set the end in the
        /// app instead.
        case openTooLong(start: Date)
        /// No period is in progress today.
        case nothingToEnd
    }

    /// The last day `entry` covers as of `today`. A logged end is taken as is (even a future one:
    /// the user stated it). An open period covers through today, capped exactly as the Apple
    /// Health mirror caps it, so "covered" means the same here as it does in Health.
    static func lastCoveredDay(of entry: CyclePredictor.PeriodEntry, today: Date,
                               calendar: Calendar) -> Date {
        if let end = entry.end { return calendar.startOfDay(for: end) }
        return CyclePredictor.openPeriodAutoExtendLastDay(start: entry.start, today: today,
                                                          calendar: calendar)
    }

    /// Entries that started on or before today, newest start first. A period logged with a future
    /// start is never touched by a shortcut run today.
    private static func startedByToday(_ entries: [CyclePredictor.PeriodEntry], todayDay: Date,
                                       calendar: Calendar) -> [CyclePredictor.PeriodEntry] {
        entries
            .filter { calendar.startOfDay(for: $0.start) <= todayDay }
            .sorted { $0.start > $1.start }
    }

    public static func logDecision(now: Date, entries: [CyclePredictor.PeriodEntry],
                                   calendar: Calendar = .current) -> LogDecision {
        let todayDay = calendar.startOfDay(for: now)
        let candidates = startedByToday(entries, todayDay: todayDay, calendar: calendar)

        // Already covered: the newest period whose span includes today.
        if let covering = candidates.first(where: {
            lastCoveredDay(of: $0, today: now, calendar: calendar) >= todayDay
        }) {
            return .alreadyLogged(start: covering.start)
        }

        // Continues the newest period when that one's last covered day was yesterday.
        if let newest = candidates.first,
           let yesterday = calendar.date(byAdding: .day, value: -1, to: todayDay),
           lastCoveredDay(of: newest, today: now, calendar: calendar) == yesterday {
            return .extend(start: newest.start, toDay: todayDay)
        }

        return .start(day: todayDay)
    }

    public static func endDecision(now: Date, entries: [CyclePredictor.PeriodEntry],
                                   calendar: Calendar = .current) -> EndDecision {
        let todayDay = calendar.startOfDay(for: now)
        guard let newest = startedByToday(entries, todayDay: todayDay, calendar: calendar).first else {
            return .nothingToEnd
        }
        guard let end = newest.end else {
            // Open. Ending it is only safe while today is within the span the app already
            // auto-extends to; past that, the user picks the real last day in the app.
            let capDay = CyclePredictor.openPeriodAutoExtendLastDay(
                start: newest.start, today: .distantFuture, calendar: calendar)
            return todayDay <= capDay ? .end(start: newest.start, onDay: todayDay)
                                      : .openTooLong(start: newest.start)
        }
        let endDay = calendar.startOfDay(for: end)
        if endDay == todayDay { return .alreadyEnded(start: newest.start) }
        // A logged end still in the future: the period stopped early, so shorten it to today.
        if endDay > todayDay { return .end(start: newest.start, onDay: todayDay) }
        return .nothingToEnd
    }
}
