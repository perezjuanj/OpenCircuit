import Foundation
import OpenCircuitKit

extension HealthKitWriter {
    /// Steps 1-3 of `mirrorSettledNight`, once every bail has passed: write the night, then delete the
    /// prior copy, then record the signature. Static with the two HealthKit effects passed in (the
    /// `mirrorNap` / `cleanPrunedNaps` shape), so the order, the spans and a delete that throws are
    /// testable without a live `HKHealthStore`. `delete` gets the clean span, the windows it must not
    /// touch (Health-written naps, the other device's kept nights) and the UUIDs just written.
    static func writeNightThenClean(local: LocalStore, segments: [SleepSegment], night: Date, signature: String,
                                    start: Date, end: Date, last: MirroredNightRecord?, row: StoredSleepSummary?,
                                    family: DeviceOwnershipLog.Family, now: Date = Date(),
                                    write: ([SleepSegment]) async throws -> [String],
                                    delete: (DateInterval, [DateInterval], [String]) async throws -> Void,
                                    note: (NightHealthCleanEvent) -> Void = { _ in }) async -> MirrorOutcome {
        // 1. WRITE the current staging FIRST. A throw here leaves the prior night intact → no loss.
        let fresh: [String]
        do { fresh = try await write(segments) }
        catch { return .failed }

        // 1b. An edit could have landed DURING the write's await (both run on the main actor). If the
        //     night is now edited, don't delete or record — leave the raw samples we just wrote for the
        //     edit reconcile's recorded-span cleanup to replace, so the user's edit wins.
        if (try? local.sleepSummary(night: night))?.isManuallyEdited == true { return .unchanged }

        // 2. DELETE the prior copy across the UNION of the last-mirrored, current, and RECORDED in-bed
        //    spans (so a re-stage that SHRANK the night, or a wider pre-overlay write, is still
        //    cleared), nap-safe and excluding the fresh write.
        let cleanStart = min(start, last?.spanStart ?? start, row?.inBedStart ?? start)
        let cleanEnd = max(end, last?.spanEnd ?? end, row?.inBedEnd ?? end)
        // The other device's kept nights are excluded like naps (decision 28a): the union span can reach
        // past this night (a prior mirror record, the recorded span), never into theirs. Empty log: none.
        let napWindows = local.healthWrittenNapWindows(overlapping: cleanStart, to: cleanEnd)
            + local.otherDevicesNightWindows(family, overlapping: cleanStart, to: cleanEnd)
        // Record the signature regardless of the delete's outcome: the correct night is already in
        // Health (write-first), so recording avoids re-writing it every flush. A delete failure leaves
        // a duplicate that Health de-overlaps in the asleep total and that the next re-stage's union
        // delete removes; retrying the whole write would only pile up more duplicates.
        do {
            try await delete(DateInterval(start: cleanStart, end: cleanEnd), napWindows, fresh)
        } catch {
            // best-effort; see note above
        }
        local.setMirroredNight(night: night, signature: signature, spanStart: cleanStart, spanEnd: cleanEnd)
        try? local.forceSleepCursorAtLeast(end)
        try? local.markSleepEditHealthCovered(by: segments)
        return .wrote(segments.count)
    }

    /// Decision 126b: retry the owed cleans. (Skeleton: not yet wired.)
    static func retryOwedNightCleans(store: LocalStore, now: Date,
                                     delete: (OwedNightCleanWork) async throws -> Void,
                                     note: (NightHealthCleanEvent) -> Void = { _ in }) async {
    }

    /// Decision 126c: the retry's delete predicate. (Skeleton.)
    static func owedNightCleanPredicate(_ work: OwedNightCleanWork) -> NSPredicate {
        NSPredicate(value: false)
    }
}
