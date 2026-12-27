import Foundation
import HealthKit
import OpenCircuitKit

extension HealthKitWriter {
    /// Steps 1-3 of `mirrorSettledNight`, once every bail has passed: write the night, then delete the
    /// prior copy, then record the signature. Static with the two HealthKit effects passed in (the
    /// `mirrorNap` / `cleanPrunedNaps` shape), so the order, the spans and a delete that throws are
    /// testable without a live `HKHealthStore`. `delete` gets the clean span, the windows it must not
    /// touch (Health-written naps, the other device's kept nights) and the UUIDs just written.
    ///
    /// Decision 126 (#498): a delete that throws leaves the clean OWED (`LocalStore.oweNightClean`: the
    /// night key, the span, the UUIDs just written, the signature recorded with them, when it was first
    /// owed), and every flush retries it (`retryOwedNightCleans`). The signature is still recorded, so
    /// the night is never rewritten for this.
    ///
    /// The order is what keeps a killed process safe (126a). The owed clean is remembered BEFORE the
    /// signature, so a kill between the two leaves the old record, which fences the new owed clean
    /// (master's state: the night's next write cleans the span), never a new record without it. A later
    /// write of a night that already owes one forgets it BEFORE its own delete: its union span holds the
    /// owed span (that span is the mirror record's, which the union includes), and a stale owed clean
    /// that outlived a delete that succeeded would match the old record and delete the night's only
    /// copy. If that delete throws, its own owed clean replaces it. A delete that succeeds with nothing
    /// owed is exactly as before: same writes, same delete, same record, nothing remembered.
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
        // Record the signature whatever the delete did: the correct night is already in Health
        // (write-first), so recording avoids re-writing it every flush. A delete that threw is owed
        // instead (decision 126), and retried on every flush until it succeeds.
        let owedBefore = local.owedNightClean(night: night)
        if owedBefore != nil { local.forgetOwedNightClean(night: night) }
        do {
            try await delete(DateInterval(start: cleanStart, end: cleanEnd), napWindows, fresh)
            if owedBefore != nil { note(.doneByRewrite(nightsOwed: local.owedNightCleans().count)) }
        } catch {
            let overLimit = local.oweNightClean(OwedNightClean(
                night: night, spanStart: cleanStart, spanEnd: cleanEnd, keep: fresh, signature: signature,
                firstOwedAt: owedBefore?.firstOwedAt ?? now))
            let nsError = error as NSError
            note(.owed(errorDomain: nsError.domain, errorCode: nsError.code, replaced: owedBefore != nil,
                       nightsOwed: local.owedNightCleans().count))
            if overLimit > 0 { note(.dropped(expired: 0, overLimit: overLimit, nightsOwed: local.owedNightCleans().count)) }
        }
        local.setMirroredNight(night: night, signature: signature, spanStart: cleanStart, spanEnd: cleanEnd)
        try? local.forceSleepCursorAtLeast(end)
        try? local.markSleepEditHealthCovered(by: segments)
        return .wrote(segments.count)
    }

    /// Decision 126b: try every owed clean a retry may run now (`LocalStore.owedNightCleanWork`: its
    /// cuts read from the store at this call; one first owed more than 14 days ago is dropped). A retry
    /// only deletes, through `delete`; it never writes a sample. An owed clean is forgotten only when its
    /// delete succeeded; one that threw again stays, counted. Called by every `flushToHealth`, whether or
    /// not the sync carried a night. Nothing owed: one defaults key read, nothing done.
    static func retryOwedNightCleans(store: LocalStore, now: Date,
                                     delete: (OwedNightCleanWork) async throws -> Void,
                                     note: (NightHealthCleanEvent) -> Void = { _ in }) async {
        let (work, expired) = store.owedNightCleanWork(now: now)
        if expired > 0 { note(.dropped(expired: expired, overLimit: 0, nightsOwed: store.owedNightCleans().count)) }
        for item in work {
            do {
                try await delete(item)
            } catch {
                store.noteOwedNightCleanRetryFailed(night: item.clean.night)
                continue
            }
            store.forgetOwedNightClean(night: item.clean.night)
            note(.doneOnRetry(failedRetries: item.clean.failedRetries, nightsOwed: store.owedNightCleans().count))
        }
    }

    /// Decision 126c: what a retry asks HealthKit to delete. Only samples wholly inside the owed span
    /// (strict at both ends), never one of the kept UUIDs, never one touching an excluded window (every
    /// other stored night, the other device's nights, every stored nap: `OwedNightCleanWork.excluded`).
    /// `deleteObjects` itself removes only this app's samples.
    static func owedNightCleanPredicate(_ work: OwedNightCleanWork) -> NSPredicate {
        var subs: [NSPredicate] = [
            HKQuery.predicateForSamples(withStart: work.span.start, end: work.span.end,
                                        options: [.strictStartDate, .strictEndDate]),
        ]
        let keep = Set(work.keep.compactMap { UUID(uuidString: $0) })
        if !keep.isEmpty {
            subs.append(NSCompoundPredicate(notPredicateWithSubpredicate: HKQuery.predicateForObjects(with: keep)))
        }
        for window in work.excluded {
            subs.append(NSCompoundPredicate(notPredicateWithSubpredicate:
                HKQuery.predicateForSamples(withStart: window.start, end: window.end, options: [])))
        }
        return NSCompoundPredicate(andPredicateWithSubpredicates: subs)
    }
}
