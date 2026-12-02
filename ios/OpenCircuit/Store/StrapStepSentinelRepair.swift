import Foundation
import HealthKit
import SwiftData

// One-time repair of the strap's `ff` "no reading" step minutes stored as 255 real steps.
//
// Until `ZeppActivityMinute.stepCount`, the activity mapping took the raw steps byte, and `ff` —
// the strap's "no reading" sentinel for minutes on the charger or off the wrist, the same
// convention as its HR byte — became 255 real steps: one `StoredStepSample` per sentinel minute,
// added to the day's `StoredDaily.steps` and mirrored to Apple Health (a tester's ten-minute
// charging break added exactly 2,550 steps). The mapping fix stops NEW sentinel rows; this repairs
// what existing installs already stored. Runs from ContentView's launch task, BEFORE the Health
// flush, so a sentinel row still pending its mirror is removed rather than written.
//
// Order, and why (the fail-safe rule: a failed Health delete must be retryable, and a retry must
// never subtract from a day twice):
//   1. Find the bug's stored shape: `StoredStepSample` rows of exactly one minute-aligned minute
//      with delta 255. Ring rows never look like that — `addDailySteps` stamps `end` with the
//      arrival `Date()`, so their spans aren't whole minutes on whole-minute starts — and the
//      at-most-one strap row a device switch clamped (decision 28b) loses the shape and is left
//      alone on purpose: better to miss one minute at a switch than to touch a real row.
//   2. Persist the minutes of the rows already mirrored to Apple Health (UserDefaults) BEFORE
//      anything is deleted, so a crash or a failed save re-finds the same rows and re-persists the
//      same minutes next launch.
//   3. In ONE save: subtract each row from its day's `StoredDaily.steps` (floored at 0, exactly
//      what `ingestHelioStepMinutes` added) and delete the row. The all-or-nothing save plus the
//      done-flag make the subtraction exactly-once.
//   4. Drain the persisted Health deletes: OUR source only, the row's exact minute (strict start
//      AND end), value exactly 255 — never a wide time window. A failure keeps the remaining
//      minutes persisted for next launch; a minute already gone matches nothing and counts as
//      done, so retrying is idempotent.
//
// Derived values (the PR states this): the walking-distance estimate never read strap rows
// (`HealthKitWriter.distanceRows` keeps ring-owned rows only), so distance needs no repair. The
// daily active-energy estimate re-reads the store every flush, so it is correct from the repair
// on; energy a PAST day already put in Apple Health is a day-keyed delta ledger with no per-row
// identity and is deliberately not touched — at worst today's already-written kcal sits above the
// corrected estimate, the `delta >= 1` guard writes nothing more, and tomorrow starts clean.

enum StrapStepSentinelRepairDefaults {
    /// The local repair ran (rows deleted, dailies corrected). Latched even while a Health delete
    /// still retries — those drain on their own key below.
    static let doneKey = "repair.strapStepFF.done.v1"
    /// Minute starts (`timeIntervalSince1970`) of deleted rows whose Apple Health sample still
    /// needs deleting. Written before the local delete, drained after; removed when empty.
    static let pendingHealthKey = "repair.strapStepFF.pendingHealth.v1"

    static func register(_ defaults: UserDefaults = .standard) {
        defaults.register(defaults: [doneKey: false])
    }
}

/// The Apple Health side of the repair. `StrapStepSentinelHealthStore` in the app, a fake in tests.
@MainActor
protocol StrapStepSentinelHealthDeleting {
    /// Delete THIS APP's stepCount sample(s) spanning exactly `[start, end]` with value exactly
    /// 255. true = none remain (deleted, or nothing matched — an earlier attempt already got it);
    /// false = HealthKit failed or can't be asked right now, retry next launch.
    func deleteSentinelStepSample(start: Date, end: Date) async -> Bool
}

@MainActor
struct StrapStepSentinelRepair {
    /// The strap's "no reading" steps byte (`ZeppActivityMinute.stepsNoReading`), as the old
    /// mapping stored it. A real strap minute now tops out at 254 (`stepCount`), so nothing the
    /// fixed mapping writes can ever match this.
    static let sentinelDelta = 255
    /// A strap step row spans exactly its minute (`ingestHelioStepMinutes`).
    static let minuteSpan: TimeInterval = 60

    let store: LocalStore
    let health: any StrapStepSentinelHealthDeleting
    var defaults: UserDefaults = .standard

    struct Outcome: Equatable {
        /// Rows deleted from the local store this run.
        var rowsDeleted = 0
        /// Health deletes still owed after this run (retried next launch).
        var healthDeletesPending = 0
    }

    /// The strap's per-minute shape: exactly one minute, on the minute grid (the strap's rows come
    /// off the device's whole-second minute grid). Ring rows are written with the arrival `Date()`
    /// as `end` (`addDailySteps`), so they never carry whole-minute spans on whole-minute starts.
    static func isStrapMinuteShape(start: Date, end: Date) -> Bool {
        end.timeIntervalSince(start) == minuteSpan
            && start.timeIntervalSince1970.truncatingRemainder(dividingBy: minuteSpan) == 0
    }

    @discardableResult
    func run() async -> Outcome {
        StrapStepSentinelRepairDefaults.register(defaults)
        var outcome = Outcome()
        var pending = Set(loadPending())

        if !defaults.bool(forKey: StrapStepSentinelRepairDefaults.doneKey) {
            // A fetch error leaves the flag unset: everything is retried next launch.
            if let rows = try? store.strapSentinelStepRows() {
                pending.formUnion(rows.filter(\.healthWritten).map { $0.start.timeIntervalSince1970 })
                savePending(pending)
                do {
                    try store.removeStrapSentinelStepRows(rows)
                    outcome.rowsDeleted = rows.count
                    defaults.set(true, forKey: StrapStepSentinelRepairDefaults.doneKey)
                } catch {
                    // Rolled back: rows and dailies untouched, flag unset — retried next launch.
                    // The pending minutes stay persisted; re-finding the same rows re-adds the
                    // same values, so nothing is lost or doubled.
                }
            }
        }

        // Drain what Apple Health still holds, oldest first. The first failure keeps the rest for
        // next launch: one denied authorization must not cost a query per minute every launch.
        var remaining = pending.sorted()
        while let first = remaining.first {
            let start = Date(timeIntervalSince1970: first)
            let gone = await health.deleteSentinelStepSample(start: start,
                                                             end: start.addingTimeInterval(Self.minuteSpan))
            guard gone else { break }
            remaining.removeFirst()
        }
        savePending(Set(remaining))
        outcome.healthDeletesPending = remaining.count
        return outcome
    }

    private func loadPending() -> [TimeInterval] {
        defaults.array(forKey: StrapStepSentinelRepairDefaults.pendingHealthKey) as? [TimeInterval] ?? []
    }

    private func savePending(_ pending: Set<TimeInterval>) {
        if pending.isEmpty {
            defaults.removeObject(forKey: StrapStepSentinelRepairDefaults.pendingHealthKey)
        } else {
            defaults.set(pending.sorted(), forKey: StrapStepSentinelRepairDefaults.pendingHealthKey)
        }
    }
}

extension LocalStore {

    /// The stored shape of the bug: strap-minute rows (`isStrapMinuteShape`) holding the sentinel
    /// 255. Oldest first, so the Health-delete queue drains in time order.
    func strapSentinelStepRows() throws -> [StoredStepSample] {
        let sentinel = StrapStepSentinelRepair.sentinelDelta
        let descriptor = FetchDescriptor<StoredStepSample>(
            predicate: #Predicate { $0.delta == sentinel },
            sortBy: [SortDescriptor(\.start, order: .forward)])
        return try context.fetch(descriptor)
            .filter { StrapStepSentinelRepair.isStrapMinuteShape(start: $0.start, end: $0.end) }
    }

    /// ONE save: each row leaves its day's `StoredDaily.steps` (exactly what
    /// `ingestHelioStepMinutes` added, floored at 0) and is deleted. All-or-nothing so a failure
    /// is retried whole, never double-subtracted.
    func removeStrapSentinelStepRows(_ rows: [StoredStepSample]) throws {
        guard !rows.isEmpty else { return }
        let now = Date()
        for row in rows {
            let day = Calendar.current.startOfDay(for: row.start)
            let descriptor = FetchDescriptor<StoredDaily>(predicate: #Predicate { $0.day == day })
            if let daily = try context.fetch(descriptor).first {
                daily.steps = max(0, daily.steps - row.delta)
                daily.updatedAt = now
            }
            context.delete(row)
        }
        do { try context.save() } catch { context.rollback(); throw error }
    }
}

/// The production Health delete: query-then-delete, so "nothing matched" is cleanly an answer
/// (`HealthKitWorkoutStore`'s pattern), with the three-way predicate — OUR source, the EXACT
/// minute (strict start and end), value EXACTLY 255 — so nothing broader than the bug's own
/// samples can ever match. Never a wide time window (the 85d rule).
@MainActor
final class StrapStepSentinelHealthStore: StrapStepSentinelHealthDeleting {
    private let store = HKHealthStore()

    func deleteSentinelStepSample(start: Date, end: Date) async -> Bool {
        // No Health store on this device: nothing was ever mirrored, nothing to delete.
        guard HKHealthStore.isHealthDataAvailable() else { return true }
        let type = HKQuantityType(.stepCount)
        // Deleting needs the share grant, and without it the query would HIDE this app's own
        // samples (share-only visibility covers exactly what we could delete). Not authorized
        // right now: keep the minute pending rather than mistake "hidden" for "gone".
        guard store.authorizationStatus(for: type) == .sharingAuthorized else { return false }
        let predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForObjects(from: .default()),
            HKQuery.predicateForSamples(withStart: start, end: end,
                                        options: [.strictStartDate, .strictEndDate]),
            HKQuery.predicateForQuantitySamples(
                with: .equalTo,
                quantity: HKQuantity(unit: .count(),
                                     doubleValue: Double(StrapStepSentinelRepair.sentinelDelta))),
        ])
        do {
            let found = try await samples(of: type, predicate: predicate)
            guard !found.isEmpty else { return true }
            try await store.delete(found)
            return true
        } catch {
            return false
        }
    }

    private func samples(of type: HKSampleType, predicate: NSPredicate) async throws -> [HKSample] {
        try await withCheckedThrowingContinuation { cont in
            let query = HKSampleQuery(sampleType: type, predicate: predicate,
                                      limit: HKObjectQueryNoLimit, sortDescriptors: nil) { _, samples, error in
                // "No data" is an answer (nothing matched), not a failure.
                if let error, samples == nil, (error as? HKError)?.code != .errorNoData {
                    cont.resume(throwing: error)
                } else {
                    cont.resume(returning: samples ?? [])
                }
            }
            store.execute(query)
        }
    }
}
