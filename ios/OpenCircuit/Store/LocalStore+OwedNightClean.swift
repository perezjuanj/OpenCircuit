import Foundation
import OpenCircuitKit
import SwiftData

/// Decision 126 (#498): the delete of a night's previous copy that did not succeed, still owed.
///
/// `mirrorSettledNight` writes the new staging first and then deletes the old copy. Until 126 a delete
/// that threw was swallowed and the signature recorded anyway, so nothing retried it until the staging
/// changed again, and the old copy stayed in Apple Health beside the new one. Why the delete fails is
/// NOT known (a locked phone is one guess); the breadcrumbs (`NightHealthCleanBreadcrumbs`) are there
/// to settle it.
///
/// One entry per stored night key: the clean span the failed delete was asked for, the UUIDs of the
/// samples that write saved (never deleted by a retry), the signature recorded with them (a retry runs
/// only while the night's mirror record still carries it), and when it was first owed (126e's bound).
struct OwedNightClean: Codable, Equatable {
    /// The stored night key (`StoredSleepSummary.night`) the mirror record is filed under.
    var night: Date
    var spanStart: Date
    var spanEnd: Date
    /// The UUIDs of the samples the owing write saved: the night as Health should hold it.
    var keep: [String]
    /// The signature recorded with `keep` (`HealthKitWriter.sleepSignature`).
    var signature: String
    var firstOwedAt: Date
    /// Retries whose delete threw again since it was first owed (diagnostics only).
    var failedRetries: Int = 0

    var span: DateInterval { DateInterval(start: spanStart, end: max(spanStart, spanEnd)) }
}

/// One owed clean a retry may run now: the span and the kept UUIDs from the entry, and the windows the
/// delete must not touch, recomputed from the store for this retry (126c).
struct OwedNightCleanWork: Equatable {
    var clean: OwedNightClean
    /// Every other stored night (recorded, edited and mirrored span), the other device's kept nights and
    /// every stored nap (its window and what it wrote), each widened by one second on both sides.
    var excluded: [DateInterval]

    var span: DateInterval { clean.span }
    var keep: [String] { clean.keep }
}

extension LocalStore {
    /// Standard-defaults key of the owed cleans (JSON `[OwedNightClean]`). Kept by Reset sync state: it
    /// is a sleep-to-Health ledger (an obligation toward samples already in Apple Health), not a gate.
    static let owedNightCleansKey = "sleep.mirror.owedCleans.v1"

    /// 126e: how long an owed clean is retried before it is dropped (the pruned naps' lifetime, its own
    /// constant so the two can't move together by accident).
    static let owedNightCleanLifetime: TimeInterval = 14 * 86_400

    /// 126e: at most this many owed cleans; past it the one first owed longest ago is dropped. One entry
    /// per night and 14 days of life make 15 the most a real phone can hold; this only bounds bad cases.
    static let owedNightCleanLimit = 32

    func owedNightCleans() -> [OwedNightClean] {
        guard let data = UserDefaults.standard.data(forKey: Self.owedNightCleansKey) else { return [] }
        return (try? JSONDecoder().decode([OwedNightClean].self, from: data)) ?? []
    }

    /// The owed clean of the night keyed `night` (any key in the same calendar day, as the mirror
    /// record's own key), or nil.
    func owedNightClean(night: Date) -> OwedNightClean? {
        owedNightCleans().first { Calendar.current.isDate($0.night, inSameDayAs: night) }
    }

    /// Remember `clean`, replacing the same night's earlier one. Returns how many were dropped to keep
    /// the list within `owedNightCleanLimit`.
    @discardableResult
    func oweNightClean(_ clean: OwedNightClean) -> Int {
        var list = owedNightCleans().filter { !Calendar.current.isDate($0.night, inSameDayAs: clean.night) }
        list.append(clean)
        var dropped = 0
        while list.count > Self.owedNightCleanLimit,
              let oldest = list.indices.min(by: { list[$0].firstOwedAt < list[$1].firstOwedAt }) {
            list.remove(at: oldest)
            dropped += 1
        }
        saveOwedNightCleans(list)
        return dropped
    }

    /// Forget the night's owed clean (its delete succeeded, or the night's next write cleaned the span).
    func forgetOwedNightClean(night: Date) {
        let list = owedNightCleans()
        let left = list.filter { !Calendar.current.isDate($0.night, inSameDayAs: night) }
        if left.count != list.count { saveOwedNightCleans(left) }
    }

    /// A retry's delete threw again: counted, nothing else changes.
    func noteOwedNightCleanRetryFailed(night: Date) {
        var list = owedNightCleans()
        guard let index = list.firstIndex(where: { Calendar.current.isDate($0.night, inSameDayAs: night) }) else { return }
        list[index].failedRetries += 1
        saveOwedNightCleans(list)
    }

    /// 126b-126e: drop every owed clean first owed more than `owedNightCleanLifetime` before `now`
    /// (`expired` counts them), and return the ones a retry may run now, each with its cuts read from
    /// the store at this call, never kept from when it was owed.
    ///
    /// A clean runs only while (126d) the night's mirror record still carries the signature it was owed
    /// with (a later write of the night, a demotion or a drop (decision 104) or a re-key has changed or
    /// cleared it: that path owns the night's Health copy now), the night is still stored, and it is not
    /// manually edited (the edit reconcile owns it, and a retry must never delete what the edit wrote).
    /// One that can't run now stays as it is until it can, or until it expires.
    func owedNightCleanWork(now: Date) -> (work: [OwedNightCleanWork], expired: Int) {
        let all = owedNightCleans()
        guard !all.isEmpty else { return ([], 0) }
        let live = all.filter { now.timeIntervalSince($0.firstOwedAt) <= Self.owedNightCleanLifetime }
        if live.count != all.count { saveOwedNightCleans(live) }
        let work = live.compactMap { clean -> OwedNightCleanWork? in
            guard clean.spanEnd > clean.spanStart,
                  let record = MirroredNightOverlay.record(storedNight: clean.night),
                  record.signature == clean.signature,
                  let own = try? sleepSummary(night: clean.night),
                  !own.isManuallyEdited else { return nil }
            return OwedNightCleanWork(clean: clean, excluded: owedNightCleanCuts(clean.span, own: own))
        }
        return (work, all.count - live.count)
    }

    /// 126c: what an owed clean of the night `own` over `span` must not touch, widened by one second on
    /// each side (touching counts, as in `subtracting`): every OTHER stored night near the span (its
    /// recorded and edited window and what its mirror record covers), the other device's kept nights
    /// (decision 28a, the write's own exclusion) and every stored nap near it (its window, written or
    /// not, and the span it wrote).
    private func owedNightCleanCuts(_ span: DateInterval, own: StoredSleepSummary) -> [DateInterval] {
        var cuts: [DateInterval] = []
        let lo = Calendar.current.date(byAdding: .day, value: -2, to: span.start) ?? span.start
        let hi = Calendar.current.date(byAdding: .day, value: 2, to: span.end) ?? span.end
        let nights = (try? context.fetch(FetchDescriptor<StoredSleepSummary>(
            predicate: #Predicate { $0.night >= lo && $0.night <= hi }))) ?? []
        for row in nights where row !== own {
            if row.inBedEnd > row.inBedStart { cuts.append(DateInterval(start: row.inBedStart, end: row.inBedEnd)) }
            if row.isManuallyEdited, row.editedInBedEnd > row.editedInBedStart {
                cuts.append(DateInterval(start: row.editedInBedStart, end: row.editedInBedEnd))
            }
            if let mirrored = MirroredNightOverlay.record(storedNight: row.night), mirrored.spanEnd > mirrored.spanStart {
                cuts.append(DateInterval(start: mirrored.spanStart, end: mirrored.spanEnd))
            }
        }
        let family = Self.ownershipLog().owner(ofNightFrom: own.inBedStart, to: own.inBedEnd)
        cuts += otherDevicesNightWindows(family, overlapping: span.start, to: span.end)
        let napLo = span.start.addingTimeInterval(-86_400), napHi = span.end.addingTimeInterval(86_400)
        let naps = (try? context.fetch(FetchDescriptor<StoredNap>(
            predicate: #Predicate { $0.start > napLo && $0.start < napHi }))) ?? []
        for nap in naps {
            let napStart = min(nap.start, nap.effectiveStart), napEnd = max(nap.end, nap.effectiveEnd)
            if napEnd > napStart { cuts.append(DateInterval(start: napStart, end: napEnd)) }
            if let written = Self.napMirroredSpan(nap) { cuts.append(written) }
        }
        cuts += healthWrittenNapWindows(overlapping: span.start, to: span.end)
        return cuts.map { DateInterval(start: $0.start.addingTimeInterval(-1), end: $0.end.addingTimeInterval(1)) }
    }

    private func saveOwedNightCleans(_ list: [OwedNightClean]) {
        if list.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.owedNightCleansKey)
        } else if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: Self.owedNightCleansKey)
        }
    }
}
