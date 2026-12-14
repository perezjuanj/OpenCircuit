// The DECISION half of decision 114: after the phone's time zone changes, re-key the daily step
// rollups (`StoredDaily`) so every key is a local midnight in the calendar in force now and no two
// rows name the same local date. `LocalStore.reconcileDayKeysIfZoneChanged` is left with "fetch,
// apply these rows, save".
//
// WHY. Both step producers key a row by `startOfDay` at INGEST time, and every reader matches
// `day == startOfDay(now)` exactly. A zone change mid-day therefore starts a second row for the same
// date (one at the old zone's midnight, one at the new one's) and the readers see only one of them.
// Nothing is lost: every step is also a timestamped `StoredStepSample`, and the rollups are kept
// forever while the samples are kept for `LocalStore.sampleRetentionDays`.
//
// HOW (114c, amended by 114j(2) and 114k(1)), in one pass, or two (4):
//   1. Inside the retention window (local days whose whole span is after `now - retentionDays`), a
//      day's total is the sum of the samples whose LAST INSTANT falls in it — the attribution both
//      producers already use (the strap buckets a minute by its start, the ring by its arrival).
//      The window's FIRST local date is left out (move-only): its row can hold the hour between two
//      zones' midnights, and samples there may already be pruned.
//   2. Only when those samples account for every step in the rows being replaced: the rows of the
//      remaining window dates sum to exactly what the samples sum to, counted from the earliest of
//      those rows' own keys. A row a producer just wrote holds samples only from its key on, so for
//      such rows the hour between two midnights at the edge can't unbalance the check. A row an
//      EARLIER reconcile rewrote can hold samples from before its key (an east-to-west move puts its
//      key an hour after its first sample; an east-to-west recompute files the edge hour on the first
//      recomputed date). Then the sums usually disagree and the pass falls back. A wipe-restore
//      (rollups back, no samples) or any other gap fails a single pass the same way, and the window
//      falls back to 3. The check is a sum equality, so an exact coincidence (a deficit offset by an
//      equal excess) passes it; the re-plan in 4 counts the edge hour the first pass left out, so it
//      can accept such a coincidence. Conservation holds either way.
//   3. Every other row, or every row on a fallback, moves to the NEAREST local midnight with its
//      steps unchanged; rows that land on one key are summed.
//   4. 114k(1): a fallback changes the keys, and so the floor in 2. The plan runs ONCE more over its
//      own output and keeps that second pass only if it recomputes and conserves; otherwise the
//      first stands. Never more than two passes. This keeps plan(plan(x)) == plan(x) for the states a
//      fallback leaves.
// Conservation is the invariant everything else bends to: the grand total of steps is identical
// before and after. The plan refuses (changes nothing) rather than return a table that breaks it.

import Foundation

public enum DayKeyReconcile {

    /// The fields of a `StoredDaily` the re-key carries.
    public struct Row: Equatable, Sendable {
        public var day: Date
        public var steps: Int
        public var updatedAt: Date
        /// Frozen and superseded on the model; summed on a merge, never read.
        public var healthWrittenSteps: Int

        public init(day: Date, steps: Int, updatedAt: Date, healthWrittenSteps: Int = 0) {
            self.day = day
            self.steps = steps
            self.updatedAt = updatedAt
            self.healthWrittenSteps = healthWrittenSteps
        }
    }

    /// One `StoredStepSample`.
    public struct Sample: Equatable, Sendable {
        public let start: Date
        public let end: Date
        public let delta: Int

        public init(start: Date, end: Date, delta: Int) {
            self.start = start
            self.end = end
            self.delta = delta
        }

        /// The instant a sample is filed under: its last second, never before its start.
        public var lastInstant: Date { max(start, end.addingTimeInterval(-1)) }
    }

    public struct Plan: Equatable, Sendable {
        /// The whole table after the reconcile, oldest first.
        public let rows: [Row]
        public let rowsBefore: Int
        /// Window days whose total is now different (rebuilt from the samples).
        public let recomputedDays: Int
        /// Rows whose key moved to the nearest local midnight.
        public let movedRows: Int
        /// The samples didn't account for the window's rows, so the window was moved, not recomputed.
        public let fallback: Bool
        /// False: `rows` is the input table exactly; nothing to write.
        public let changed: Bool

        public var rowsAfter: Int { rows.count }
    }

    /// The local midnight nearest `key` in `calendar`: the day the old key's day overlaps most. For two
    /// zones less than 12 hours apart that is the same date; further apart it can be the date before
    /// or after (a UTC+14 key moves to the previous date in UTC-11).
    public static func nearestMidnight(to key: Date, calendar: Calendar) -> Date {
        calendar.startOfDay(for: key.addingTimeInterval(12 * 3_600))
    }

    /// The start of the first local day whose whole span is after `now - retentionDays` (the cutoff
    /// `LocalStore.pruneExpiredSamples` deletes before).
    public static func windowStart(now: Date, retentionDays: Int, calendar: Calendar) -> Date {
        let cutoff = calendar.date(byAdding: .day, value: -retentionDays, to: now)
            ?? now.addingTimeInterval(-Double(retentionDays) * 86_400)
        let start = calendar.startOfDay(for: cutoff)
        return start == cutoff ? start : DayRollover.nextDayStart(after: cutoff, calendar: calendar)
    }

    public static func plan(rows: [Row], samples: [Sample], now: Date, retentionDays: Int,
                            calendar: Calendar) -> Plan {
        let first = pass(rows: rows, samples: samples, now: now, retentionDays: retentionDays, calendar: calendar)
        guard first.changed, first.fallback else { return first }
        // 114k(1): re-plan once over the fallback's own output. Kept only if it recomputes and the
        // grand total is still the input's (the same guard every pass runs); otherwise the first stands.
        let second = pass(rows: first.rows, samples: samples, now: now, retentionDays: retentionDays,
                          calendar: calendar)
        let total: ([Row]) -> Int = { $0.reduce(0) { $0 + $1.steps } }
        guard second.changed, !second.fallback, total(second.rows) == total(rows) else { return first }
        let input = rows.sorted { $0.day < $1.day }
        let before = Dictionary(input.map { ($0.day, $0.steps) }, uniquingKeysWith: +)
        let window = DayRollover.nextDayStart(
            after: windowStart(now: now, retentionDays: retentionDays, calendar: calendar), calendar: calendar)
        let recomputed = second.rows.filter { $0.day >= window && $0.steps != before[$0.day] }.count
        return Plan(rows: second.rows, rowsBefore: input.count, recomputedDays: recomputed,
                    movedRows: first.movedRows, fallback: false, changed: second.rows != input)
    }

    /// One pass of 1–3.
    private static func pass(rows: [Row], samples: [Sample], now: Date, retentionDays: Int,
                             calendar: Calendar) -> Plan {
        let input = rows.sorted { $0.day < $1.day }
        let unchanged = Plan(rows: input, rowsBefore: input.count, recomputedDays: 0, movedRows: 0,
                             fallback: false, changed: false)
        guard !input.isEmpty else { return unchanged }

        // 114j(2): the window's first date is move-only; the check and the recompute start a day later.
        let window = DayRollover.nextDayStart(
            after: windowStart(now: now, retentionDays: retentionDays, calendar: calendar), calendar: calendar)
        let inWindow: (Row) -> Bool = { nearestMidnight(to: $0.day, calendar: calendar) >= window }
        let windowRows = input.filter(inWindow)
        // A row a producer wrote holds only samples from its own key on, so the window's rows were
        // built from the samples from the earliest of their keys: an old zone's midnight, up to half a
        // day either side of `window`. Samples before it belong to the move-only date and stay in its
        // row. A row an earlier reconcile rewrote can hold samples from before its key; the sums then
        // disagree and this pass falls back (fails safe), and `plan` re-plans once (114k(1)).
        let sampleFloor = windowRows.map(\.day).min() ?? window
        let windowSamples = samples.filter { $0.lastInstant >= sampleFloor }
        let rowsInWindowTotal = windowRows.reduce(0) { $0 + $1.steps }
        let samplesInWindowTotal = windowSamples.reduce(0) { $0 + $1.delta }
        let recompute = rowsInWindowTotal == samplesInWindowTotal

        var out: [Date: Row] = [:]
        var moved = 0
        // 3: moved rows, steps unchanged, summed on a shared key.
        for row in input where !(recompute && inWindow(row)) {
            let key = nearestMidnight(to: row.day, calendar: calendar)
            if key != row.day { moved += 1 }
            merge(Row(day: key, steps: row.steps, updatedAt: row.updatedAt,
                      healthWrittenSteps: row.healthWrittenSteps), into: &out)
        }
        // 1: the window rebuilt from its samples. A moved row lands before `window` and a rebuilt day
        // on or after it, so the two never share a key.
        var recomputed = 0
        if recompute {
            var days: [Date: Row] = [:]
            for row in windowRows {
                let key = nearestMidnight(to: row.day, calendar: calendar)
                let carried = days[key]
                days[key] = Row(day: key, steps: 0,
                                updatedAt: max(carried?.updatedAt ?? .distantPast, row.updatedAt),
                                healthWrittenSteps: (carried?.healthWrittenSteps ?? 0) + row.healthWrittenSteps)
            }
            var lastEnd: [Date: Date] = [:]
            for sample in windowSamples {
                // A sample between an earlier floor and `window` (east to west) goes to the first
                // recomputed day, so the move-only date takes nothing beyond its own row.
                let key = max(window, calendar.startOfDay(for: sample.lastInstant))
                days[key, default: Row(day: key, steps: 0, updatedAt: .distantPast)].steps += sample.delta
                lastEnd[key] = max(lastEnd[key] ?? .distantPast, sample.end)
            }
            let before = Dictionary(input.map { ($0.day, $0.steps) }, uniquingKeysWith: +)
            for (key, var row) in days {
                // A day no row named (the minutes between two midnights): stamped by its latest sample.
                if row.updatedAt == .distantPast { row.updatedAt = lastEnd[key] ?? now }
                if row.steps != before[key] { recomputed += 1 }
                out[key] = row
            }
        }

        let after = out.values.sorted { $0.day < $1.day }
        let total: ([Row]) -> Int = { $0.reduce(0) { $0 + $1.steps } }
        guard total(after) == total(input) else { return unchanged }
        guard after != input else { return unchanged }
        return Plan(rows: after, rowsBefore: input.count, recomputedDays: recomputed, movedRows: moved,
                    fallback: !recompute, changed: true)
    }

    /// Decision 114f: one line of counts when a reconcile changed something, never a step value.
    /// `bodyAgeEntriesMoved` (114d, the body-age history re-keyed on the same trigger) is appended only
    /// when it is not zero.
    public static func breadcrumb(_ plan: Plan, bodyAgeEntriesMoved: Int = 0) -> String? {
        guard plan.changed || bodyAgeEntriesMoved > 0 else { return nil }
        return "day-keys: zone change rows=\(plan.rowsBefore)->\(plan.rowsAfter) "
            + "recomputed=\(plan.recomputedDays) moved=\(plan.movedRows) fallback=\(plan.fallback ? "yes" : "no")"
            + (bodyAgeEntriesMoved > 0 ? " body-age=\(bodyAgeEntriesMoved)" : "")
    }

    private static func merge(_ row: Row, into out: inout [Date: Row]) {
        guard let existing = out[row.day] else { out[row.day] = row; return }
        out[row.day] = Row(day: row.day, steps: existing.steps + row.steps,
                           updatedAt: max(existing.updatedAt, row.updatedAt),
                           healthWrittenSteps: existing.healthWrittenSteps + row.healthWrittenSteps)
    }
}
