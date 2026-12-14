import Foundation
import os
import OpenCircuitKit
import SwiftData
import SwiftUI

// Decision 114: day keys follow the phone's time zone.
//
// Both step writers key a `StoredDaily` row by `Calendar.current.startOfDay` at INGEST time, and every
// reader matches `day == startOfDay(now)` exactly. After a time-zone change mid-day the same date had
// two rows (the old zone's midnight and the new one's), and the Steps tile read only the newer part.
// The fix keeps the keys right rather than making each reader fuzzy (114a): every key is a local
// midnight in the calendar in force now, and no two rows name the same local date.
//
// The pure half (which rows go where, the coverage check, nearest midnight, conservation) is
// `DayKeyReconcile` in the Kit. This file is the trigger and the thin SwiftData apply.
//
// WHEN (114b). The zone identifier the keys were last reconciled in is persisted. Equal: one defaults
// read and nothing else, so a DST change (same identifier) never reconciles; two zones with equal
// offsets reconcile to a no-op. No identifier yet (first launch of this build): reconcile once, so a
// store already carrying split rows from a past trip is repaired. Different: reconcile, and record the
// new identifier only after the save succeeded, so a failed save is retried by the next call.
// Called from: the launch task in `ContentView` (BEFORE `StrapStepSentinelRepair`, see there), the top
// of both step-ingest paths (`addDailySteps`, `ingestHelioStepMinutes`) so a process that only ever
// runs in the background reconciles before it writes a row, the `NSSystemTimeZoneDidChange` observer
// in `ContentView`, `BodyAgeLoader.load` so the body-age history is re-keyed before new days merge,
// and `TrendsData.loadAsync` so the Today tiles never read rows the reconcile is about to merge
// (114j(1)). The launch and observer calls reload the trends when they changed something.

enum DayKeyDefaults {
    /// The `TimeZone.identifier` the day keys were last reconciled in.
    static let timeZoneIdentifierKey = "dayKeys.timeZoneIdentifier"
}

extension LocalStore {

    /// The `ObservabilityStore` metric-log source of the 114f breadcrumb.
    static let dayKeyBreadcrumbSource = "day-keys"

    /// Where the trigger keeps its identifier and breadcrumb when a caller passes none (the ingest
    /// paths, the trends load). Replaceable only by tests (the test host stubs it, decision 114j(3)).
    static var dayKeyDefaults: @MainActor () -> UserDefaults = { .standard }
    /// The body-age history the trigger re-keys when a caller passes none. Read only after the zone
    /// guard, so the per-write fast path never builds it (114j(4)). Replaceable only by tests.
    static var dayKeyBodyAgeHistory: @MainActor () -> BodyAgeHistoryStore = { .standard }

    enum DayKeyReconcileOutcome: Equatable {
        /// The keys were last reconciled in this zone: nothing was read or written.
        case sameZone
        /// Reconciled and the zone recorded. `changed`: rows or body-age entries were rewritten.
        case reconciled(changed: Bool)
        /// A fetch or a save failed: nothing kept, the zone not recorded, so the next call retries.
        case failed
    }

    /// Decision 114b/114c/114d: re-key `StoredDaily` (and the body-age history) to `calendar`'s local
    /// midnights when its zone is not the one the keys were last reconciled in. `save` is the store's
    /// save (a test makes it throw).
    @discardableResult
    func reconcileDayKeysIfZoneChanged(now: Date = Date(), calendar: Calendar = .current,
                                       defaults: UserDefaults? = nil,
                                       bodyAgeHistory: BodyAgeHistoryStore? = nil,
                                       save: ((ModelContext) throws -> Void)? = nil) -> DayKeyReconcileOutcome {
        let defaults = defaults ?? Self.dayKeyDefaults()
        let zone = calendar.timeZone.identifier
        guard defaults.string(forKey: DayKeyDefaults.timeZoneIdentifierKey) != zone else { return .sameZone }

        let window = DayKeyReconcile.windowStart(now: now, retentionDays: Self.sampleRetentionDays, calendar: calendar)
        let dailies: [StoredDaily]
        let samples: [StoredStepSample]
        do {
            dailies = try context.fetch(FetchDescriptor<StoredDaily>())
            samples = try context.fetch(FetchDescriptor<StoredStepSample>(
                predicate: #Predicate { $0.start >= window || $0.end >= window }))
        } catch {
            ringLog.error("day-keys: fetch failed, retried next call")
            return .failed
        }
        let plan = DayKeyReconcile.plan(
            rows: dailies.map { DayKeyReconcile.Row(day: $0.day, steps: $0.steps, updatedAt: $0.updatedAt,
                                                    healthWrittenSteps: $0.healthWrittenSteps) },
            samples: samples.map { DayKeyReconcile.Sample(start: $0.start, end: $0.end, delta: $0.delta) },
            now: now, retentionDays: Self.sampleRetentionDays, calendar: calendar)

        if plan.changed {
            // Reuse the live row already on a planned key; never delete a row and insert another on the
            // same unique key in one save (that silently drops a row, `rekeySleepNightsToWakeDay`).
            var live: [Date: StoredDaily] = [:]
            var surplus: [StoredDaily] = []
            for row in dailies {
                if live[row.day] == nil { live[row.day] = row } else { surplus.append(row) }
            }
            for planned in plan.rows {
                if let row = live.removeValue(forKey: planned.day) {
                    if row.steps != planned.steps { row.steps = planned.steps }
                    if row.updatedAt != planned.updatedAt { row.updatedAt = planned.updatedAt }
                    if row.healthWrittenSteps != planned.healthWrittenSteps {
                        row.healthWrittenSteps = planned.healthWrittenSteps
                    }
                } else {
                    context.insert(StoredDaily(day: planned.day, steps: planned.steps, updatedAt: planned.updatedAt,
                                               healthWrittenSteps: planned.healthWrittenSteps))
                }
            }
            for row in Array(live.values) + surplus { context.delete(row) }
            do {
                if let save { try save(context) } else { try context.save() }
            } catch {
                context.rollback()
                ringLog.error("day-keys: save failed, retried next call")
                return .failed
            }
        }

        // 114d: the body-age history, same trigger, same nearest-midnight rule.
        let history = bodyAgeHistory ?? Self.dayKeyBodyAgeHistory()
        let entries = history.load()
        let rekeyed = BodyAgeHistory.rekeyed(entries, calendar: calendar)
        let bodyAgeMoved = rekeyed == entries ? 0
            : entries.filter { DayKeyReconcile.nearestMidnight(to: $0.date, calendar: calendar) != $0.date }.count
        if rekeyed != entries {
            do { try history.save(rekeyed) } catch {
                ringLog.error("day-keys: body-age history write failed, retried next call")
                return .failed
            }
        }

        if let line = DayKeyReconcile.breadcrumb(plan, bodyAgeEntriesMoved: bodyAgeMoved) {
            ObservabilityStore(defaults).recordMetricEvent(source: Self.dayKeyBreadcrumbSource,
                                                           detail: String(line.dropFirst("day-keys: ".count)), at: now)
            ringLog.notice("\(line, privacy: .public)")
        }
        defaults.set(zone, forKey: DayKeyDefaults.timeZoneIdentifierKey)
        return .reconciled(changed: plan.changed || rekeyed != entries)
    }
}

/// Decision 114b (3): a time-zone change while the app runs re-keys the day rows at once, then asks
/// every `CurrentDayView` to look at the day again so the Steps tile reads the merged row. 114j(1):
/// when the reconcile changed anything, `reloadTrends` runs too, since the Today tiles read a trends
/// snapshot that a save doesn't refresh.
struct DayKeyZoneChangeObserver: ViewModifier {
    let reloadTrends: () -> Void
    @Environment(\.modelContext) private var modelContext

    func body(content: Content) -> some View {
        content.onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
            let outcome = LocalStore(modelContext).reconcileDayKeysIfZoneChanged()
            NotificationCenter.default.post(name: .currentDayMayHaveChanged, object: nil)
            if outcome == .reconciled(changed: true) { reloadTrends() }
        }
    }
}
