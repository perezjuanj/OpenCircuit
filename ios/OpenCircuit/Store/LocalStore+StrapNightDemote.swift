import Foundation
import OpenCircuitKit
import SwiftData
import ZeppKit

// Decision 104 (#278, reopened on build 110): the later, bigger sleep of a night becomes the night even
// after the short first part reached Apple Health.
//
// The measured mechanism (104e's first step): the strap kept ONE sleep-session record per night and,
// once the later sleep began, delivered that record as the later sleep alone, so no sync's round held
// the two sleeps together for decision 71b to join. The incoming sleep was then disjoint from the span
// already written, 58b's `strapNightExtends` was false on every sync, and the `continue` in
// `HelioStoreSink.storeNights` stored it as neither a night nor a nap. A relaunch's sync builds the same
// plan from the same persisted watermarks (`HelioFetchPlan.plan`) through a sink with no state carried
// between syncs, so it re-derives exactly what the incremental sync does: nothing in the app tells the
// two apart.
//
// 104a re-judges the night at that point (28f's "the longer one ending in the wake window is the night",
// applied once the shorter one is in Health), 104b moves the written sleep to an ordinary nap, 104c
// reconciles Apple Health through the pruned-nap clean, and 104e re-fetches a night's records once
// (a bounded, ledgered rewind of the sleep-session watermark) so a night stranded before this build, or
// one 104a could not judge yet, is judged again with no user action.
//
// 104p (Juan's call on 104l): once 104a's rule holds, the later sleep is the night whether or not the
// written sleep can be a nap. One that can't (104b's test fails) is dropped: stored nowhere, and its
// Apple Health span reconciled out through the same clean, after the new night's write.
//
// No model change (104d): rows move between two existing tables (`StoredSleepSummary` → `StoredNap`),
// and the new state (the demoted span and the re-derivation ledger) is in the standard defaults.

/// Decision 104a: what a promotion moves, as `HelioStoreSink.storeNights` applies it.
struct StrapNightPromotion {
    /// The incoming sleep as it becomes the night: awake-filled (74), with a lead-in that stops at the
    /// written span's end (77c: it never covers the nap the written sleep becomes).
    var night: HelioSleepSelection.Night
    /// The written sleep as the nap it becomes: the stored hypnogram without its lead-in or awake fill,
    /// over its sleep window. nil when it can't be a nap (104b's test fails): decision 104p drops it.
    var nap: HelioSleepSelection.Night?
    /// The stored night key both carry (the stored row's), and the span Apple Health holds for it.
    var storedNight: Date
    var written: DateInterval
}

extension LocalStore {

    /// Decision 104a/104b: the promotion of `incoming` (a stitched, awake-filled strap sleep this sync
    /// offered as a night, without a lead-in) over the night already in Apple Health for its key
    /// (`written`, its mirror record's span), or nil when 58b keeps it out as before. All of these hold:
    /// - the stored row Health holds is a strap night (decision 28a: a night the ring keeps is never
    ///   demoted), the strap owns it, the written span and `incoming` wholly (28), it is not edited
    ///   (13: a manual edit is never demoted), it has a hypnogram, and its window is inside `written`;
    /// - the pure rule holds (`HelioSleepSelection.promotion`: disjoint, same key, ends in the wake
    ///   window, longer asleep), and the phone's calendar files `incoming` under that row's key too, so
    ///   the save replaces that row rather than storing a second night beside it;
    ///
    /// The written sleep becomes `nap` only when it would be stored as an ordinary nap (104b): 20 min or
    /// longer, settled, more than 60 min from every main sleep the store keeps once `incoming` replaces
    /// it (the night's SLEEP window, the one 76l's prune measures, 77j), wholly the strap's, and
    /// overlapping no other nap. Otherwise `nap` is nil and the promotion still stands (decision 104p):
    /// the written sleep is dropped rather than left as the night in place of a longer real one.
    ///
    /// Decision 104r: a drop is permanent, so it never rests on the incoming record's own jitter. The
    /// gap to `incoming` is judged with `incoming`'s near edge `strapNightExtensionMinimum` further
    /// away (the strap's re-staging jitter, 58b): a written sleep whose only failure is a gap in
    /// (`napGap` - 10 min, `napGap`] is still `nap`. Every other failure (its own length, another
    /// stored night, ownership, another nap) is judged exactly as 104b judges it.
    ///
    /// `sleeps` clamp the promoted night's lead-in as in `storeNights` (77c, 77j); the written span is
    /// added to them, so the lead-in stops where the nap ends.
    func helioPromotion(of incoming: HelioSleepSelection.Night, written: DateInterval, sleeps: [DateInterval],
                        family: DeviceOwnershipLog.Family, device: SyncDeviceID, now: Date) -> StrapNightPromotion? {
        let log = Self.ownershipLog()
        guard !log.isEmpty, let row = try? sleepSummaryOverlapping(start: written.start, end: written.end),
              !row.isManuallyEdited, row.inBedEnd > row.inBedStart,
              row.inBedStart >= written.start.addingTimeInterval(-1), row.inBedEnd <= written.end.addingTimeInterval(1),
              log.owner(ofNightFrom: row.inBedStart, to: row.inBedEnd) == family,
              log.ownsWholly(family, from: written.start, to: written.end),
              log.ownsWholly(family, from: incoming.window.start, to: incoming.window.end) else { return nil }
        let stored = SleepHypnogramCodec.decode(row.hypnogramData)
        guard !stored.isEmpty else { return nil }
        let writtenNight = HelioSleepSelection.Night(segments: stored, window: written, strapScore: nil,
                                                     recordedTimeZone: incoming.recordedTimeZone)
        guard HelioSleepSelection.promotion(of: incoming, over: writtenNight) == .promote,
              SleepNightKey.night(inBedStart: incoming.window.start, inBedEnd: incoming.window.end) == row.night else { return nil }

        let rowWindow = DateInterval(start: row.inBedStart, end: row.inBedEnd)
        let napSegments = HelioSleepSelection.withoutAwakeFill(HelioSleepSelection.withoutLeadIn(stored))
        var nap: HelioSleepSelection.Night?
        if let napStart = napSegments.map(\.start).min(), let napEnd = napSegments.map(\.end).max(), napEnd > napStart {
            let candidate = HelioSleepSelection.Night(segments: napSegments, window: DateInterval(start: napStart, end: napEnd),
                                                      strapScore: nil, recordedTimeZone: incoming.recordedTimeZone)
            let incomingSleep = HelioSleepSelection.windowWithoutLeadIn(incoming.segments, window: incoming.window)
            let jitter = Self.strapNightExtensionMinimum
            var farEdge = incomingSleep
            if incomingSleep.duration > jitter {
                if candidate.window.end <= incomingSleep.start {
                    farEdge = DateInterval(start: incomingSleep.start.addingTimeInterval(jitter), end: incomingSleep.end)
                } else if incomingSleep.end <= candidate.window.start {
                    farEdge = DateInterval(start: incomingSleep.start, end: incomingSleep.end.addingTimeInterval(-jitter))
                }
            }
            let mains = storedNightWindows(from: candidate.window.start, to: incoming.window.end)
                .filter { !($0.start < rowWindow.end && rowWindow.start < $0.end) } + [farEdge]
            if HelioSleepSelection.naps(from: [candidate], mainSleeps: mains, now: now).naps == [candidate],
               log.ownsWholly(family, from: candidate.window.start, to: candidate.window.end),
               !otherNapOverlaps(candidate.window) {
                nap = candidate
            }
        }

        var night = helioWithLeadIn(incoming, sleeps: sleeps + [written], device: device)
        if night.window.start < written.end { night = incoming }
        return StrapNightPromotion(night: night, nap: nap, storedNight: row.night, written: written)
    }

    /// Decision 104e (i): the stored night a 58b keep-out of `incoming` (disjoint or not) leaves shorter
    /// than the kept-out sleep, asleep time against asleep time, when that night is the strap's and not
    /// edited: its key, for one re-derivation. nil otherwise.
    func helioStrandedNightKey(keptOut incoming: HelioSleepSelection.Night, written: DateInterval,
                               family: DeviceOwnershipLog.Family) -> Date? {
        let log = Self.ownershipLog()
        guard !log.isEmpty, let row = try? sleepSummaryOverlapping(start: written.start, end: written.end),
              !row.isManuallyEdited, log.owner(ofNightFrom: row.inBedStart, to: row.inBedEnd) == family,
              SleepStaging.totalAsleep(incoming.segments) > TimeInterval(row.asleepMin) * 60 else { return nil }
        return row.night
    }

    /// Whether a stored nap starts at `start` (the demoted sleep's, 104b: `saveNap` stores silently or
    /// refuses silently, so the caller checks).
    func napStored(at start: Date) -> Bool {
        let rows = (try? context.fetch(FetchDescriptor<StoredNap>(predicate: #Predicate { $0.start == start }))) ?? []
        return !rows.isEmpty
    }

    // MARK: 104e: the bounded re-derivation

    /// What one re-derivation was for.
    enum StrapRehealTrigger: String, Codable {
        /// (i) a sleep kept out by 58b, longer than the stored night of its key.
        case detected
        /// (ii) a background sync wake: a night this build never judged (stored before it ran).
        case opportunistic
    }

    /// Decision 104e: before a strap sync's plan, rewind the sleep-session watermark once so the strap
    /// re-delivers nights that need judging again, and record each in the ledger
    /// (`StrapSleepRehealLedger`) in the same step, so no night is re-derived twice and a night that
    /// still cannot be healed is not re-derived on every wake. The nights:
    /// - (i) `detected`: those a 58b keep-out noted (`noteStrandedNight`), on any sync;
    /// - (ii) `opportunistic`, only when `background` (the background sync wakes that already exist):
    ///   the strap's own written nights that began within `HelioFetchPlan.firstSyncLookback` and ENDED
    ///   before this build's first sleep judging on this timeline (the ledger's `firstRun`), so no night
    ///   this build already judged on its own re-deliveries is fetched again.
    ///
    /// The rewind is `HelioFetchPlan.sleepRehealCursor`: never more than the plan's own reach, never
    /// before the strap's current ownership start (`notBefore`), and none when the plan starts there
    /// already (the nights come anyway; they count as re-derived). A night out of reach is dropped from
    /// the ledger's pending list and left as it is. The re-delivered records go through the ordinary
    /// sleep round (`storeNights`), the same from-scratch derivation every sync runs.
    ///
    /// Returns the nights re-derived, with their trigger, for the `sleep-reheal` breadcrumbs. Nothing
    /// at all with an empty ownership log (a ring-only install): no query, no defaults read.
    func applyHelioSleepRehealIfNeeded(device: SyncDeviceID, now: Date, notBefore: Date?,
                                       background: Bool) -> [(night: Date, trigger: StrapRehealTrigger)] {
        let log = Self.ownershipLog()
        guard !log.isEmpty else { return [] }
        let stored = StrapSleepRehealLedger.load(device: device)
        var ledger = stored
        if ledger.firstRun == nil { ledger.firstRun = now }
        ledger.prune(now: now)
        var due: [Date: StrapRehealTrigger] = [:]
        for (night, trigger) in ledger.pending where !ledger.done.contains(night) { due[night] = trigger }
        if background, let firstRun = ledger.firstRun {
            let family = DeviceOwnershipLog.Family(timeline: device)
            let since = now.addingTimeInterval(-HelioFetchPlan.firstSyncLookback)
            let descriptor = FetchDescriptor<StoredSleepSummary>(predicate: #Predicate { $0.inBedStart >= since && $0.inBedEnd < firstRun })
            for row in (try? context.fetch(descriptor)) ?? []
            where row.inBedEnd > row.inBedStart && !row.isManuallyEdited && due[row.night] == nil && !ledger.done.contains(row.night)
                && log.owner(ofNightFrom: row.inBedStart, to: row.inBedEnd) == family
                && MirroredNightOverlay.hasRecord(storedNight: row.night) {
                due[row.night] = .opportunistic
            }
        }
        guard !due.isEmpty else {
            if ledger != stored { ledger.save(device: device) }
            return []
        }
        let cursors = helioFetchCursors(device: device)
        let planned = HelioFetchPlan.plan(cursors: cursors, now: now, notBefore: notBefore)
            .first { $0.type == .sleepSession }?.since ?? now
        if let target = HelioFetchPlan.sleepRehealCursor(nightKeys: Array(due.keys), plannedSince: planned, now: now, notBefore: notBefore) {
            stageHelioCursor(HelioFetchPlan.cursorName(for: .sleepSession), to: target, device: device)
            do { try context.save() } catch {
                context.rollback()
                return []
            }
        }
        // Re-derived: the plan (rewound or not) starts the sleep fetch where the night's records are.
        let start = HelioFetchPlan.plan(cursors: helioFetchCursors(device: device), now: now, notBefore: notBefore)
            .first { $0.type == .sleepSession }?.since ?? now
        var rederived: [(night: Date, trigger: StrapRehealTrigger)] = []
        for (night, trigger) in due.sorted(by: { $0.key < $1.key }) {
            ledger.done.insert(night)
            ledger.pending[night] = nil
            if let needed = HelioFetchPlan.sleepRehealStart(nightKey: night, now: now, notBefore: notBefore), start <= needed {
                rederived.append((night, trigger))
            }
        }
        ledger.save(device: device)
        return rederived
    }

    /// Decision 104e (i): note `night` (a stored key) for one re-derivation on the next sync, unless it
    /// was re-derived already. Nothing with an empty ownership log.
    func noteStrandedNight(_ night: Date, device: SyncDeviceID) {
        guard !Self.ownershipLog().isEmpty else { return }
        var ledger = StrapSleepRehealLedger.load(device: device)
        guard !ledger.done.contains(night), ledger.pending[night] == nil else { return }
        ledger.pending[night] = .detected
        ledger.save(device: device)
    }
}

/// Decision 104e: the per-timeline ledger of the bounded re-derivation, in the standard defaults (no
/// model change, 104d). `done` holds every night key re-derived once (never again); `pending` the keys
/// a 58b keep-out noted; `firstRun` the first time this build judged the timeline's sleep, which
/// separates the nights it judged itself from those an earlier build left. Keys older than the plan's
/// own reach are dropped, as nothing can re-fetch them.
struct StrapSleepRehealLedger: Codable, Equatable {
    var firstRun: Date?
    var done: Set<Date> = []
    var pending: [Date: LocalStore.StrapRehealTrigger] = [:]

    static func key(device: SyncDeviceID) -> String { "helio.sleepReheal.v1.\(device.rawValue)" }

    static func load(device: SyncDeviceID) -> StrapSleepRehealLedger {
        guard let data = UserDefaults.standard.data(forKey: key(device: device)),
              let ledger = try? JSONDecoder().decode(StrapSleepRehealLedger.self, from: data) else { return StrapSleepRehealLedger() }
        return ledger
    }

    func save(device: SyncDeviceID) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        UserDefaults.standard.set(data, forKey: Self.key(device: device))
    }

    mutating func prune(now: Date) {
        let oldest = now.addingTimeInterval(-HelioFetchPlan.maxLookback - 2 * 86_400)
        done = done.filter { $0 >= oldest }
        pending = pending.filter { $0.key >= oldest }
    }
}
