import Foundation
import OpenCircuitKit
import SwiftData
import ZeppKit

// Three versioned defaults values for decision 136, each in its own key. A value that doesn't decode, or
// carries another version, reads as empty. Each is bounded (`HelioEveningMemory.limit`, oldest first) and
// kept 30 days after its window ended (`HelioFetchPlan.maxLookback`: no night can be re-delivered later).
// None is ever shown, counted, exported or written to Apple Health.
//
// 1. The remembered evening parts (`HelioEveningMemory`, 136l). A night is judged once it is over (136t). By
//    then no sync fetches the evening's activity minutes again (the activity round starts at the session
//    nights' end), and a part within an hour of the record was never a nap (76j), so nothing stored would
//    hold it. So every strap-owned sleep a sync sees that could be an earlier part
//    (`HelioEveningMemory.couldBeEveningPart`) is remembered here, window only, and the evening step
//    (`judgeHelioEveningNights`) reads it after the stored naps.
//    - Replaced when a later sync derives the same one longer (an overlapping window: the union).
//    - Dropped, and refused for 30 days, when the wearer edits or deletes the nap made from it
//      (`refuseHelioEveningPart(of:)` from `editNap` and `deleteNaps`), so a deleted nap never comes back
//      inside a night, from any source.
//    - A stretch the other device owns is never remembered.
//    - Cleared by "Reset sync state" (`SyncStateReset`), forgetting the strap, and the store wipe.
// 2. The kept answers (`HelioEveningVerdicts`, 136w): the window each night was judged on and the parts that
//    joined it, each with its segments and its gap's stage, or none ("not joined"). Every later delivery of
//    the night applies it and never judges again; it is matched by overlap alone (136ad). The same edit or
//    delete takes a part, and every part joined through it, out of an answer whose night doesn't hold it yet
//    (136aa). Cleared by the store wipe only (136ab).
// 3. The stored strap nights' recorded zones (`HelioNightZones`, 136ad), in which the step judges 18:00 and
//    the night's key. Cleared by the store wipe only.

enum HelioEveningMemory {

    /// Standard-defaults key. Cleared by `SyncStateReset` (`derivedSleepKeys`), `HelioConnection.forgetStrap`
    /// and the store wipe.
    static let key = "sleep.strapEveningParts.v1"

    static let version = 1

    /// How long a window is kept after it ended (the fetch plan's whole reach).
    static let lifetime: TimeInterval = HelioFetchPlan.maxLookback

    /// The most entries kept in each list. One evening holds a few; 30 days of evenings, under a hundred.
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

    static func span(_ pair: [Double]) -> DateInterval? {
        guard pair.count == 2, pair[0].isFinite, pair[1].isFinite, pair[1] > pair[0] else { return nil }
        return DateInterval(start: Date(timeIntervalSince1970: pair[0]), end: Date(timeIntervalSince1970: pair[1]))
    }

    static func read(_ defaults: UserDefaults = .standard) -> Contents {
        guard let data = defaults.data(forKey: key),
              let value = try? JSONDecoder().decode(Value.self, from: data), value.version == version else { return Contents() }
        return Contents(parts: value.parts.compactMap(span), refused: value.refused.compactMap(span))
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

/// Decision 136w: the kept answers, one per judged strap night, in their own versioned key.
///
/// - Kept 30 days after the night ended (`HelioEveningMemory.lifetime`), at most `HelioEveningMemory.limit`.
/// - NOT cleared by "Reset sync state", nor by forgetting the strap: an answer that joined parts describes a
///   stored row (the parts' naps are gone, and Health holds the joined night), so without it a later
///   extension of that night would store and write it without its parts. Cleared with the store, by the
///   store wipe. A value that doesn't decode, or carries another version, reads as empty.
/// - Only ever read for a strap night (`storeNights` and the evening step run for the strap alone), so an
///   answer never applies to the other device's night.
enum HelioEveningVerdicts {

    static let key = "sleep.strapEveningVerdicts.v1"

    static let version = 1

    struct Value: Codable, Equatable {
        var version: Int
        var verdicts: [Verdict]
    }

    /// One night's answer.
    struct Verdict: Codable, Equatable {
        /// The window the night was judged on (without its parts, lead-in and awake fill), seconds since 1970.
        var record: [Double]
        /// The parts that joined, nearest first. Empty: not joined.
        var parts: [Part]
        /// How many earlier parts did not join (136i's count).
        var notJoined: Int

        struct Part: Codable, Equatable {
            var window: [Double]
            var segments: [SleepSegment]
            var gapAsleep: Bool
        }

        var recordWindow: DateInterval? { HelioEveningMemory.span(record) }

        /// Whether this is the answer for a night over `window`: the windows overlap. Overlap alone (136ad): two
        /// stored nights never overlap, and a night key made in another zone must not orphan an answer.
        func matches(_ window: DateInterval) -> Bool {
            guard let judged = recordWindow else { return false }
            return judged.start < window.end && window.start < judged.end
        }

        func joinedParts(zone: TimeZone?) -> [HelioEveningJoin.JoinedPart] {
            parts.compactMap { part in
                guard let window = HelioEveningMemory.span(part.window) else { return nil }
                return HelioEveningJoin.JoinedPart(
                    part: HelioSleepSelection.Night(segments: part.segments, window: window, strapScore: nil, recordedTimeZone: zone),
                    gap: part.gapAsleep ? .asleep : .awake)
            }
        }

        var counts: HelioEveningJoin.Counts {
            HelioEveningJoin.Counts(joinedAsleep: parts.filter(\.gapAsleep).count, joinedAwake: parts.filter { !$0.gapAsleep }.count,
                                    notJoined: notJoined)
        }
    }


    static func read(_ defaults: UserDefaults = .standard) -> [Verdict] {
        guard let data = defaults.data(forKey: key),
              let value = try? JSONDecoder().decode(Value.self, from: data), value.version == version else { return [] }
        return value.verdicts.filter { $0.recordWindow != nil }
    }

    static func write(_ verdicts: [Verdict], _ defaults: UserDefaults = .standard) {
        guard !verdicts.isEmpty else {
            defaults.removeObject(forKey: key)
            return
        }
        if let data = try? JSONEncoder().encode(Value(version: version, verdicts: verdicts)) { defaults.set(data, forKey: key) }
    }

    static func clear(_ defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key)
    }
}

/// Decision 136ad: the zone each stored strap night was recorded in, which its row doesn't hold. The step
/// judges 136a's 18:00 and the night's key in it; a night with none is judged in the phone's zone.
///
/// - Kept by the sync whenever it stores a strap night (`storeNights`), the identifier of the strap record's
///   zone with the stored window; an entry overlapping it is replaced.
/// - The memory's bounds: 30 days after the night ended, at most `HelioEveningMemory.limit`.
/// - Like the answers, it describes stored rows: cleared by the store wipe only, never by "Reset sync state"
///   or forgetting the strap (the rows stay, and would be judged in the phone's zone). A value that doesn't
///   decode, or carries another version, reads as empty.
enum HelioNightZones {

    static let key = "sleep.strapNightZones.v1"

    static let version = 1

    struct Value: Codable, Equatable {
        var version: Int
        var nights: [Entry]
    }

    struct Entry: Codable, Equatable {
        /// The stored night's window, seconds since 1970.
        var window: [Double]
        /// `TimeZone.identifier` of the zone the strap recorded it in.
        var zone: String
    }

    static func read(_ defaults: UserDefaults = .standard) -> [Entry] {
        guard let data = defaults.data(forKey: key),
              let value = try? JSONDecoder().decode(Value.self, from: data), value.version == version else { return [] }
        return value.nights.filter { HelioEveningMemory.span($0.window) != nil }
    }

    static func write(_ nights: [Entry], _ defaults: UserDefaults = .standard) {
        guard !nights.isEmpty else {
            defaults.removeObject(forKey: key)
            return
        }
        if let data = try? JSONEncoder().encode(Value(version: version, nights: nights)) { defaults.set(data, forKey: key) }
    }

    static func clear(_ defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key)
    }
}

extension LocalStore {

    /// 136ad: keep `zone` for the strap night stored over `window`.
    static func keepHelioNightZone(_ zone: TimeZone, window: DateInterval, now: Date) {
        guard window.duration > 0 else { return }
        let oldest = now.addingTimeInterval(-HelioEveningMemory.lifetime)
        var nights = HelioNightZones.read().filter { entry in
            guard let span = HelioEveningMemory.span(entry.window) else { return false }
            return span.end >= oldest && !(span.start < window.end && window.start < span.end)
        }
        nights.append(HelioNightZones.Entry(window: [window.start.timeIntervalSince1970, window.end.timeIntervalSince1970],
                                            zone: zone.identifier))
        nights.sort { $0.window[0] < $1.window[0] }
        if nights.count > HelioEveningMemory.limit { nights.removeFirst(nights.count - HelioEveningMemory.limit) }
        HelioNightZones.write(nights)
    }

    /// 136ad: the zone the strap night over `window` was recorded in, if one was kept.
    func helioRecordedZone(overlapping window: DateInterval) -> TimeZone? {
        HelioNightZones.read().last { entry in
            HelioEveningMemory.span(entry.window).map { $0.start < window.end && window.start < $0.end } ?? false
        }.flatMap { TimeZone(identifier: $0.zone) }
    }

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

    /// 136w: the kept answer for a night over `window`, if any.
    func helioEveningVerdict(for window: DateInterval) -> HelioEveningVerdicts.Verdict? {
        HelioEveningVerdicts.read().last { $0.matches(window) }
    }

    /// 136w: keep `verdict`, replacing any answer for the same night; answers for nights that ended more than
    /// `lifetime` before `now` go, then the oldest past `limit`.
    static func keepHelioEveningVerdict(_ verdict: HelioEveningVerdicts.Verdict, now: Date) {
        guard let window = verdict.recordWindow else { return }
        let oldest = now.addingTimeInterval(-HelioEveningMemory.lifetime)
        var verdicts = HelioEveningVerdicts.read()
        verdicts.removeAll { $0.matches(window) || ($0.recordWindow?.end ?? .distantPast) < oldest }
        verdicts.append(verdict)
        if verdicts.count > HelioEveningMemory.limit { verdicts.removeFirst(verdicts.count - HelioEveningMemory.limit) }
        HelioEveningVerdicts.write(verdicts)
    }

    /// 136l: the remembered parts and the refused windows that overlap `[from, to)`.
    func helioEveningMemory(from: Date, to: Date) -> HelioEveningMemory.Contents {
        let contents = HelioEveningMemory.read()
        func near(_ span: DateInterval) -> Bool { span.end > from && span.start < to }
        return HelioEveningMemory.Contents(parts: contents.parts.filter(near), refused: contents.refused.filter(near))
    }

    /// Decision 136r: the wearer is editing or deleting `row`. Called BEFORE that write is saved, so a stop
    /// between the two leaves the refusal (the part stays the nap it is) and never a remembered part
    /// without its nap. Only for a nap wholly the strap's: a ring nap, or any nap on a ring-only install,
    /// never writes the key. 136aa: a kept answer that joins the nap's part loses it here too.
    func refuseHelioEveningPart(of row: StoredNap) {
        let window = DateInterval(start: min(row.start, row.effectiveStart), end: max(row.end, row.effectiveEnd, row.start))
        guard window.duration > 0, Self.ownershipLog().ownsWholly(.zeppOS, from: window.start, to: window.end) else { return }
        Self.forgetHelioEveningParts(overlapping: window)
        dropRefusedHelioEveningParts(overlapping: window)
    }

    /// Decision 136aa: a kept answer that joins a part overlapping the refused `window` loses that part and
    /// every part joined through it (the parts run nearest first, the chain from the night outward). Only
    /// while the part is not in its stored night yet (a join whose save stopped, 136x): a part the row already
    /// holds stays.
    private func dropRefusedHelioEveningParts(overlapping window: DateInterval) {
        var verdicts = HelioEveningVerdicts.read()
        var changed = false
        for index in verdicts.indices {
            let parts = verdicts[index].parts
            guard let first = parts.firstIndex(where: { part in
                HelioEveningMemory.span(part.window).map { $0.start < window.end && window.start < $0.end } ?? false
            }), let part = HelioEveningMemory.span(parts[first].window), let record = verdicts[index].recordWindow else { continue }
            if let row = try? sleepSummaryOverlapping(start: record.start, end: record.end), row.inBedStart <= part.start { continue }
            verdicts[index].notJoined += parts.count - first
            verdicts[index].parts.removeSubrange(first...)
            changed = true
        }
        if changed { HelioEveningVerdicts.write(verdicts) }
    }

    /// 136l: the wearer edited or deleted a nap over `window`: every remembered part overlapping it goes,
    /// and the window is refused for `lifetime` (aged out by a later sync's clock, never the wall clock
    /// here: a nap's window is judged against the sync that reads it), so the part never comes back inside
    /// a night.
    static func forgetHelioEveningParts(overlapping window: DateInterval) {
        guard window.duration > 0 else { return }
        var contents = HelioEveningMemory.read()
        contents.parts.removeAll { $0.start < window.end && window.start < $0.end }
        contents.refused = HelioEveningMemory.merging(window, into: contents.refused)
        HelioEveningMemory.write(contents)
    }
}
