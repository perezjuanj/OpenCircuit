import Foundation
import OpenCircuitKit
import SwiftData
import ZeppKit

// Decision 136l: the evening part is remembered.
//
// A night is judged only once its whole first hour is stored (136k). By then a later sync no longer
// fetches the evening's activity minutes (the activity round starts at the session nights' end), and a
// part within an hour of the record was never a nap (76j), so nothing stored would hold it. So every
// strap-owned sleep a sync sees that could be an earlier part (`HelioEveningMemory.couldBeEveningPart`)
// is remembered here, window only, and `helioEveningJoin` reads it after this sync's sleeps and the
// stored naps.
//
// - Replaced when a later sync derives the same one longer (an overlapping window: the union).
// - Bounded (`limit` windows, oldest first) and kept 30 days after it ended (`HelioFetchPlan.maxLookback`:
//   no night can be re-delivered later).
// - Never shown, counted, exported or written to Apple Health by itself.
// - Dropped, and refused for the same 30 days, when the wearer edits or deletes the nap made from it
//   (`forgetHelioEveningParts(overlapping:)` from `editNap` and `deleteNaps`), so a deleted nap never comes
//   back inside a night, from any source.
// - Cleared by "Reset sync state" (`SyncStateReset`), forgetting the strap, and the store wipe.
// - A stretch the other device owns is never remembered.
//
// The value is versioned. A value that doesn't decode, or carries another version, reads as empty.

enum HelioEveningMemory {

    /// Standard-defaults key. Cleared by `SyncStateReset` (`derivedSleepKeys`), `HelioConnection.forgetStrap`
    /// and the store wipe.
    static let key = "sleep.strapEveningParts.v1"

    static let version = 1

    /// How long a window is kept after it ended (the fetch plan's whole reach).
    static let lifetime: TimeInterval = HelioFetchPlan.maxLookback

    /// The most windows kept in each list. One evening holds a few; 30 days of evenings, under a hundred.
    static let limit = 128

    struct Value: Codable, Equatable {
        var version: Int
        /// Remembered parts, `[start, end]` in seconds since 1970.
        var parts: [[Double]]
        /// Windows of naps the wearer edited or deleted: never joined, from any source.
        var refused: [[Double]]
    }

    struct Contents: Equatable {
        var parts: [DateInterval] = []
        var refused: [DateInterval] = []
    }

    static func read(_ defaults: UserDefaults = .standard) -> Contents {
        guard let data = defaults.data(forKey: key),
              let value = try? JSONDecoder().decode(Value.self, from: data), value.version == version else { return Contents() }
        func spans(_ raw: [[Double]]) -> [DateInterval] {
            raw.compactMap { pair in
                guard pair.count == 2, pair[0].isFinite, pair[1].isFinite, pair[1] > pair[0] else { return nil }
                return DateInterval(start: Date(timeIntervalSince1970: pair[0]), end: Date(timeIntervalSince1970: pair[1]))
            }
        }
        return Contents(parts: spans(value.parts), refused: spans(value.refused))
    }

    static func write(_ contents: Contents, _ defaults: UserDefaults = .standard) {
        guard !(contents.parts.isEmpty && contents.refused.isEmpty) else {
            defaults.removeObject(forKey: key)
            return
        }
        func raw(_ spans: [DateInterval]) -> [[Double]] { spans.map { [$0.start.timeIntervalSince1970, $0.end.timeIntervalSince1970] } }
        let value = Value(version: version, parts: raw(contents.parts), refused: raw(contents.refused))
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }

    static func clear(_ defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key)
    }

    /// Whether `sleep` could be an earlier part of some night (136a): it starts at or after 18:00 or
    /// before noon in its recorded zone (a part starts after 18:00 the evening before its night's key and
    /// ends before that night, which ends before noon).
    static func couldBeEveningPart(_ sleep: HelioSleepSelection.Night) -> Bool {
        guard sleep.window.duration > 0 else { return false }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = sleep.recordedTimeZone ?? .current
        let hour = calendar.component(.hour, from: sleep.window.start)
        return hour >= HelioEveningJoin.earliestStartHour || hour < 12
    }

    /// `entries` with `window` added: an overlapping entry is replaced by the union (the same part
    /// derived again, longer), entries that ended more than `lifetime` before `now` go, then the oldest
    /// past `limit`.
    static func adding(_ window: DateInterval, to entries: [DateInterval], now: Date) -> [DateInterval] {
        pruned(merging(window, into: entries), now: now)
    }

    /// `entries` with `window` merged in: an overlapping entry is replaced by the union. Sorted, at most
    /// `limit` (oldest go first); nothing is aged out here. Windows that only touch stay apart: a part
    /// that ends exactly where the night's record starts is not the record (136n, 136p).
    static func merging(_ window: DateInterval, into entries: [DateInterval]) -> [DateInterval] {
        var merged = window
        var kept: [DateInterval] = []
        for entry in entries {
            if entry.start < merged.end && merged.start < entry.end {
                merged = DateInterval(start: min(entry.start, merged.start), end: max(entry.end, merged.end))
            } else {
                kept.append(entry)
            }
        }
        var out = (kept + [merged]).sorted { $0.start < $1.start }
        if out.count > limit { out.removeFirst(out.count - limit) }
        return out
    }

    /// `entries` without those that ended more than `lifetime` before `now`, sorted, at most `limit`.
    static func pruned(_ entries: [DateInterval], now: Date) -> [DateInterval] {
        let oldest = now.addingTimeInterval(-lifetime)
        var out = entries.filter { $0.end >= oldest }.sorted { $0.start < $1.start }
        if out.count > limit { out.removeFirst(out.count - limit) }
        return out
    }
}

extension LocalStore {

    /// 136l: remember this sync's strap-owned sleeps that could be an earlier part. Never a window the
    /// strap does not wholly own, never one the wearer refused.
    func rememberHelioEveningParts(_ sleeps: [HelioSleepSelection.Night], now: Date) {
        let log = Self.ownershipLog()
        let candidates = sleeps.filter {
            HelioEveningMemory.couldBeEveningPart($0) && log.ownsWholly(.zeppOS, from: $0.window.start, to: $0.window.end)
        }
        var contents = HelioEveningMemory.read()
        let before = contents
        contents.refused = HelioEveningMemory.pruned(contents.refused, now: now)
        contents.parts = HelioEveningMemory.pruned(contents.parts, now: now)
        for sleep in candidates where !contents.refused.contains(where: { $0.start < sleep.window.end && sleep.window.start < $0.end }) {
            contents.parts = HelioEveningMemory.adding(sleep.window, to: contents.parts, now: now)
        }
        if contents != before { HelioEveningMemory.write(contents) }
    }

    /// 136l: the remembered parts and the refused windows that overlap `[from, to)`.
    func helioEveningMemory(from: Date, to: Date) -> HelioEveningMemory.Contents {
        let contents = HelioEveningMemory.read()
        func near(_ span: DateInterval) -> Bool { span.end > from && span.start < to }
        return HelioEveningMemory.Contents(parts: contents.parts.filter(near), refused: contents.refused.filter(near))
    }

    /// 136l: the wearer edited or deleted a nap over `window`: every remembered part overlapping it goes,
    /// and the window is refused for `lifetime` (aged out by a later sync's clock, never the wall clock
    /// here: a nap's window is judged against the sync that reads it), so the part never comes back inside
    /// a night.
    /// Decision 136r: the wearer is editing or deleting `row`. Called BEFORE that write is saved, so a stop
    /// between the two leaves the refusal (the part stays the nap it is) and never a remembered part
    /// without its nap. Only for a nap wholly the strap's: a ring nap, or any nap on a ring-only install,
    /// never writes the key.
    static func refuseHelioEveningPart(of row: StoredNap) {
        let window = DateInterval(start: min(row.start, row.effectiveStart), end: max(row.end, row.effectiveEnd, row.start))
        guard window.duration > 0, ownershipLog().ownsWholly(.zeppOS, from: window.start, to: window.end) else { return }
        forgetHelioEveningParts(overlapping: window)
    }

    static func forgetHelioEveningParts(overlapping window: DateInterval) {
        guard window.duration > 0 else { return }
        var contents = HelioEveningMemory.read()
        contents.parts.removeAll { $0.start < window.end && window.start < $0.end }
        contents.refused = HelioEveningMemory.merging(window, into: contents.refused)
        HelioEveningMemory.write(contents)
    }
}
