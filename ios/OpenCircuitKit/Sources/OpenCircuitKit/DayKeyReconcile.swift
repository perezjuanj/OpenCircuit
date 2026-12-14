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
// HOW (114c), in one pass:
//   1. Inside the retention window (local days whose whole span is after `now - retentionDays`), a
//      day's total is the sum of the samples whose LAST INSTANT falls in it — the attribution both
//      producers already use (the strap buckets a minute by its start, the ring by its arrival).
//   2. Only when those samples account for every step in the rows being replaced: the rows inside
//      the window sum to exactly what the samples inside it sum to. A wipe-restore (rollups back,
//      no samples) or any other gap fails this, and the window falls back to 3.
//   3. Every other row, or every row on a fallback, moves to the NEAREST local midnight with its
//      steps unchanged; rows that land on one key are summed.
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

    /// The local midnight nearest `key` in `calendar`. A key written in another zone is a midnight
    /// there, at most 14 hours from this zone's midnight of the same date, so this names the same date.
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
        let input = rows.sorted { $0.day < $1.day }
        let unchanged = Plan(rows: input, rowsBefore: input.count, recomputedDays: 0, movedRows: 0,
                             fallback: false, changed: false)
        guard !input.isEmpty else { return unchanged }

        let window = windowStart(now: now, retentionDays: retentionDays, calendar: calendar)
        let windowSamples = samples.filter { $0.lastInstant >= window }
        let inWindow: (Row) -> Bool = { nearestMidnight(to: $0.day, calendar: calendar) >= window }
        let rowsInWindowTotal = input.filter(inWindow).reduce(0) { $0 + $1.steps }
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
            for row in input where inWindow(row) {
                let key = nearestMidnight(to: row.day, calendar: calendar)
                let carried = days[key]
                days[key] = Row(day: key, steps: 0,
                                updatedAt: max(carried?.updatedAt ?? .distantPast, row.updatedAt),
                                healthWrittenSteps: (carried?.healthWrittenSteps ?? 0) + row.healthWrittenSteps)
            }
            var lastEnd: [Date: Date] = [:]
            for sample in windowSamples {
                let key = calendar.startOfDay(for: sample.lastInstant)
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
