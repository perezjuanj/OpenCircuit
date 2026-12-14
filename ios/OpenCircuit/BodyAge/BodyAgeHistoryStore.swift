// Body age history (#426, decision 105d): one entry per day in `Application Support/BodyAgeHistory.json`.
//
// Resting HR is worked out from raw samples, which are trimmed after 30 days
// (`LocalStore.sampleRetentionDays`), so a day's value can't be rebuilt later: the 90-day chart needs it
// saved when it is computed. A small Codable file, not a `@Model`: no SwiftData schema change, no Apple
// Health write, not in the export. Atomic write, cap 400 entries (oldest dropped). A corrupt or missing
// file reads as empty, so the worst case is a history that starts again.

import Foundation
import OpenCircuitKit

struct BodyAgeHistoryEntry: Codable, Equatable, Sendable {
    /// Start of the day the estimate is for.
    let date: Date
    let rawEstimate: Double
    /// The smoothed, clamped value the app shows.
    let shown: Double
    let rhr: Double
    let pa: Double
    let sex: BiologicalSex
    let age: Int
}

/// One day's computed inputs, handed to `BodyAgeHistory.merging`.
struct BodyAgeComputedDay: Equatable, Sendable {
    let date: Date
    let result: BodyAge.DayResult
    let sex: BiologicalSex
    let age: Int
}

/// The pure rules of the history: what is kept, what is recomputed, how the shown value chains.
enum BodyAgeHistory {
    static let cap = 400

    /// `existing` with `computed` folded in, oldest first. A day already stored with the same rhr, pa
    /// and sex is kept as it is (never recomputed), even when the profile age has changed since: re-stamping
    /// the stored window with a new age would shift every raw estimate by the age change at once. Any other computed day replaces or adds its entry,
    /// and every entry after the first change has its shown value chained again from its stored estimate.
    /// The shown value restarts from the estimate only when the sex differs from the entry before it (the
    /// coefficient set changes). An age change keeps the chain (decision 105g), so a birthday or an age edit
    /// still moves the number at most 12% of the gap a day.
    static func merging(_ existing: [BodyAgeHistoryEntry], computed: [BodyAgeComputedDay]) -> [BodyAgeHistoryEntry] {
        var byDay: [Date: BodyAgeHistoryEntry] = [:]
        for e in existing { byDay[e.date] = e }
        var firstChange: Date?
        for day in computed.sorted(by: { $0.date < $1.date }) {
            if let stored = byDay[day.date], sameInputs(stored, day) { continue }
            byDay[day.date] = BodyAgeHistoryEntry(date: day.date, rawEstimate: day.result.rawEstimate, shown: 0,
                                                  rhr: day.result.rhr, pa: day.result.pa, sex: day.sex, age: day.age)
            firstChange = min(firstChange ?? day.date, day.date)
        }
        var entries = byDay.values.sorted { $0.date < $1.date }
        if let firstChange { rechain(&entries, from: firstChange) }
        return Array(entries.suffix(cap))
    }

    /// Decision 114d: `entries` after a time-zone change, each moved to the NEAREST local midnight in
    /// `calendar` (the step rollups' rule, `DayKeyReconcile.nearestMidnight`), so a day computed in the
    /// new zone finds the entry the old zone stored for the same date instead of adding a second one
    /// (which would step the 12%-a-day chain twice in one day). On a collision the entry computed in
    /// the CURRENT zone is kept (its key was already a midnight here); if neither was, the later key.
    /// The chain is worked again from the first collision, so it steps once per date. No collision:
    /// keys move, values stay.
    static func rekeyed(_ entries: [BodyAgeHistoryEntry], calendar: Calendar) -> [BodyAgeHistoryEntry] {
        var byDay: [Date: (original: Date, entry: BodyAgeHistoryEntry)] = [:]
        var firstCollision: Date?
        for e in entries.sorted(by: { $0.date < $1.date }) {
            let key = DayKeyReconcile.nearestMidnight(to: e.date, calendar: calendar)
            let moved = BodyAgeHistoryEntry(date: key, rawEstimate: e.rawEstimate, shown: e.shown,
                                            rhr: e.rhr, pa: e.pa, sex: e.sex, age: e.age)
            if let held = byDay[key] {
                firstCollision = min(firstCollision ?? key, key)
                // Sorted ascending, so `e` has the later key. The held entry stays only when it was
                // already this zone's midnight (then `e` can't be: two entries never share a date).
                if held.original == key { continue }
            }
            byDay[key] = (e.date, moved)
        }
        var out = byDay.values.map(\.entry).sorted { $0.date < $1.date }
        if let firstCollision { rechain(&out, from: firstCollision) }
        return out
    }

    /// Works the shown value again for every entry from `date` on: each from the entry before it, and
    /// from its own estimate when the sex differs from that entry's.
    private static func rechain(_ entries: inout [BodyAgeHistoryEntry], from date: Date) {
        guard let start = entries.firstIndex(where: { $0.date >= date }) else { return }
        for i in start..<entries.count {
            let e = entries[i]
            let prev = i > 0 ? entries[i - 1] : nil
            let previous = prev?.sex == e.sex ? prev?.shown : nil
            entries[i] = BodyAgeHistoryEntry(date: e.date, rawEstimate: e.rawEstimate,
                                             shown: BodyAge.smoothed(previous: previous, raw: e.rawEstimate, age: e.age),
                                             rhr: e.rhr, pa: e.pa, sex: e.sex, age: e.age)
        }
    }

    static func sameInputs(_ e: BodyAgeHistoryEntry, _ d: BodyAgeComputedDay) -> Bool {
        abs(e.rhr - d.result.rhr) < 1e-9 && abs(e.pa - d.result.pa) < 1e-9 && e.sex == d.sex
    }
}

/// The file. `url` is injectable so tests use a temporary directory.
struct BodyAgeHistoryStore: Sendable {
    let url: URL

    static let fileName = "BodyAgeHistory.json"

    static var standard: BodyAgeHistoryStore {
        let dir = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        return BodyAgeHistoryStore(url: dir.appendingPathComponent(fileName))
    }

    /// The stored entries, oldest first. Missing or unreadable: empty.
    func load() -> [BodyAgeHistoryEntry] {
        guard let data = try? Data(contentsOf: url),
              let entries = try? JSONDecoder().decode([BodyAgeHistoryEntry].self, from: data) else { return [] }
        return entries.sorted { $0.date < $1.date }
    }

    /// Writes `entries` (capped) atomically: a reader sees the old file or the new one, never half.
    func save(_ entries: [BodyAgeHistoryEntry]) throws {
        let capped = Array(entries.sorted { $0.date < $1.date }.suffix(BodyAgeHistory.cap))
        let data = try JSONEncoder().encode(capped)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    /// Loads, merges `computed`, and writes only when something changed. Returns the merged entries.
    @discardableResult
    func update(with computed: [BodyAgeComputedDay]) -> [BodyAgeHistoryEntry] {
        let existing = load()
        let merged = BodyAgeHistory.merging(existing, computed: computed)
        if merged != existing { try? save(merged) }
        return merged
    }
}
