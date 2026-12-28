import Foundation
import OpenCircuitKit
import SwiftData
import ZeppKit

// Decision 127j (#497, review B-1): a block decision 127 keeps out leaves every night exactly as the
// nap row it would have been left it.
//
// Before decision 127 such a block was a stored nap, and a stored nap stops a strap night's in-bed
// lead-in at its end (77c, `helioLatestSleepEnd`) on EVERY later derivation of that night. The sync
// that keeps the block out still stops the lead-in there (77j: its own blocks are `sleeps`), but a
// later sync re-delivers the night without re-fetching the block's minutes (the activity round starts
// at the session nights' end), and with no row the lead-in walked back over the kept-out minutes.
//
// So the kept-out window is remembered here and counts in `helioLatestSleepEnd` exactly as that row
// would have, for as long as that row would have existed:
// - remembered the moment 127 keeps the block out, before the round's nights can be derived again
//   (UserDefaults has no rollback, and the store has nothing to save); a kill before it leaves
//   master's state for that sync, which re-fetches the block on the next sync and judges it again;
// - replaced when a later sync derives the same block (same start) longer, as `saveNap` would have
//   updated the row; a block overlapping a remembered one under another start is not added, as
//   `otherNapOverlaps` would have refused the row;
// - no longer counted, and dropped, once a stored night would have pruned the row (`pruneAutoNaps`:
//   a night over it, or a strap night within `strapNapProximity` of its sleep, 76l/77j; an edited
//   night's window over it), or once a stored auto nap covers it (the block stored as a nap after all);
// - dropped 30 days after it ended (`HelioFetchPlan.maxLookback`: no night can be re-delivered later),
//   and the list never holds more than `helioKeptOutBlockLimit` windows (oldest go first).
//
// Never shown, exported or written to Apple Health: it only stops a lead-in. With nothing remembered,
// `helioKeptOutBlockSpans` reads one defaults key and fetches nothing.

extension LocalStore {

    /// Standard-defaults key: the windows of the blocks decision 127 kept out, `[start, end]` in seconds
    /// since 1970. `SyncStateReset` KEEPS it (see there).
    static let helioKeptOutBlocksKey = "nap.strapKeptOutBlocks.v1"

    /// 127j: how long a kept-out window is remembered after it ended (the plan's whole reach).
    static let helioKeptOutBlockLifetime: TimeInterval = HelioFetchPlan.maxLookback

    /// 127j: the most windows remembered. A wearer with a kept-out block every evening holds about 30.
    static let helioKeptOutBlockLimit = 128

    /// 127j: remember `window`, a block decision 127 kept out of this sync's naps, at `now` (the sync's).
    func rememberHelioKeptOutBlock(_ window: DateInterval, now: Date) {
        let oldest = now.addingTimeInterval(-Self.helioKeptOutBlockLifetime).timeIntervalSince1970
        var entries = Self.helioKeptOutBlockEntries().filter { $0.end.timeIntervalSince1970 >= oldest }
        if let same = entries.firstIndex(where: { $0.start == window.start }) {
            // The same block derived again: the row would have kept the longer window (76d / `saveNap`).
            entries[same] = DateInterval(start: window.start, end: max(entries[same].end, window.end))
        } else if !entries.contains(where: { $0.start < window.end && window.start < $0.end }) {
            entries.append(window)
        }
        entries.sort { $0.start < $1.start }
        if entries.count > Self.helioKeptOutBlockLimit { entries.removeFirst(entries.count - Self.helioKeptOutBlockLimit) }
        Self.storeHelioKeptOutBlocks(entries)
    }

    /// 127j: the kept-out windows that start in `[from, to)`, as `helioLatestSleepEnd` reads stored naps
    /// (`naps(from:to:)`), each only while the nap row it stands for would still exist. A window a stored
    /// night would have pruned, or a stored auto nap covers, is dropped for good here.
    func helioKeptOutBlockSpans(from: Date, to: Date) -> [DateInterval] {
        let entries = Self.helioKeptOutBlockEntries()
        guard !entries.isEmpty else { return [] }
        let candidates = entries.filter { $0.start >= from && $0.start < to }
        guard !candidates.isEmpty else { return [] }
        let gone = candidates.filter { helioKeptOutBlockIsGone($0) }
        if !gone.isEmpty { Self.storeHelioKeptOutBlocks(entries.filter { !gone.contains($0) }) }
        return candidates.filter { !gone.contains($0) }
    }

    /// Whether the nap row `window` stands for would no longer exist: a stored night would have pruned
    /// it, or a stored auto nap covers it. Decision 129 asks the same of a settling nap's window.
    func helioKeptOutBlockIsGone(_ window: DateInterval) -> Bool {
        let proximity = Self.strapNapProximity
        let lo = window.start.addingTimeInterval(-2 * 86_400), hi = window.end.addingTimeInterval(2 * 86_400)
        let nights = (try? context.fetch(FetchDescriptor<StoredSleepSummary>(
            predicate: #Predicate { $0.inBedEnd > lo && $0.inBedStart < hi }))) ?? []
        let log = Self.ownershipLog()
        let strapOwnsIt = log.ownsWholly(.zeppOS, from: window.start, to: window.end)
        for night in nights where night.inBedEnd > night.inBedStart {
            // `saveSleepSummary`'s prune: overlap with the night (a strap night judged from its SLEEP,
            // 77j), and for a strap night also within `strapNapProximity` (76l).
            let strap = night.isStrapNight(log: log)
            let start = strap ? Self.sleepStartForNearness(hypnogram: SleepHypnogramCodec.decode(night.hypnogramData),
                                                           inBedStart: night.inBedStart, inBedEnd: night.inBedEnd)
                              : night.inBedStart
            if window.start < night.inBedEnd && window.end > start { return true }
            if strap, strapOwnsIt, window.start <= night.inBedEnd.addingTimeInterval(proximity),
               window.end >= start.addingTimeInterval(-proximity) { return true }
            // The edited-night reconcile sweeps the auto naps its edited window absorbed.
            if night.isManuallyEdited, night.editedInBedEnd > night.editedInBedStart,
               window.start < night.editedInBedEnd && window.end > night.editedInBedStart { return true }
        }
        let naps = (try? naps(from: lo, to: hi)) ?? []
        return naps.contains { nap in
            !nap.isManuallyAdded && !nap.isManuallyEdited && nap.start <= window.start && nap.end >= window.end
        }
    }

    private static func helioKeptOutBlockEntries() -> [DateInterval] {
        let raw = UserDefaults.standard.array(forKey: helioKeptOutBlocksKey) as? [[Double]] ?? []
        return raw.compactMap { pair in
            guard pair.count == 2, pair[1] > pair[0] else { return nil }
            return DateInterval(start: Date(timeIntervalSince1970: pair[0]), end: Date(timeIntervalSince1970: pair[1]))
        }
    }

    private static func storeHelioKeptOutBlocks(_ entries: [DateInterval]) {
        if entries.isEmpty {
            UserDefaults.standard.removeObject(forKey: helioKeptOutBlocksKey)
        } else {
            UserDefaults.standard.set(entries.map { [$0.start.timeIntervalSince1970, $0.end.timeIntervalSince1970] },
                                      forKey: helioKeptOutBlocksKey)
        }
    }
}
