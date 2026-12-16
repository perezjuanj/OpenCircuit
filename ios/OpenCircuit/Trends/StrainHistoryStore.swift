// Strain history (#463, decision 115e): each COMPLETE day's final strain in
// `Application Support/StrainHistory.json`, the input to the suggested range (`TargetStrain`).
//
// Raw heart rate is trimmed after 30 days (`LocalStore.sampleRetentionDays`), so a day's strain is saved
// once it is complete and never computed again: a day whose readings were trimmed keeps its value. On
// load, the missing past days (up to `TargetStrain.backfillDays`) are worked out from stored heart rate,
// off the main actor, the way `TrendsData` works out today's strain. A day counts as complete only once
// a stored reading is past its end, so a day still waiting on a sync isn't frozen early.
//
// Each day is keyed by its `yyyy-MM-dd` Gregorian date in the time zone it was recorded in (decisions 114,
// 115h), whatever calendar the phone is set to: a time-zone change never splits, merges or shifts a
// stored day, so this file needs no re-keying.
//
// Today's typical day (decision 115h) is worked out once yesterday's final value is in the history and
// saved next to it (`StrainTypicalToday.json`), then reused for the rest of the day, so a sync later in
// the day can't move today's range. The Recovery tier is added to it the first time the range is shown
// that day (decisions 115i, 115j, `saveTier`), so a later re-score of last night can't move it either.
// A small Codable file, not a `@Model`: no SwiftData schema change, no Apple Health write, not in the
// export. Atomic write, capped. A corrupt or missing file reads as empty: the history starts again.

import Foundation
import SwiftData
import OpenCircuitKit

struct StrainHistoryEntry: Codable, Equatable, Sendable {
    /// `yyyy-MM-dd`, the Gregorian date in the time zone the day was recorded in (decisions 114, 115h).
    let day: String
    /// The day's strain, or nil when it couldn't be scored (no heart rate, too little, no resting HR).
    /// Stored anyway, so the day isn't computed again.
    let strain: Double?
}

/// The pure rules of the history file.
enum StrainHistory {
    static let cap = 400

    /// `existing` with `computed` added, oldest first. A day already stored is kept as it is.
    static func merging(_ existing: [StrainHistoryEntry], computed: [StrainHistoryEntry]) -> [StrainHistoryEntry] {
        var byDay: [String: StrainHistoryEntry] = [:]
        for e in existing { byDay[e.day] = e }
        for e in computed where byDay[e.day] == nil { byDay[e.day] = e }
        return Array(byDay.values.sorted { $0.day < $1.day }.suffix(cap))
    }

    /// Scored days only, as `TargetStrain.state` reads them.
    static func scored(_ entries: [StrainHistoryEntry]) -> [String: Double] {
        var out: [String: Double] = [:]
        for e in entries { if let s = e.strain, s.isFinite { out[e.day] = s } }
        return out
    }

    /// The heart rate a back-fill works from: readings and the device's own resting-HR records.
    struct HeartRate: Sendable {
        var hr: [QuantitySample]
        var restingReported: [QuantitySample] = []
    }

    /// Works out the missing complete days and returns the merged history plus the keys it computed.
    /// `fetch` is called at most once, from the earliest day that could be missing (less a few days, so
    /// that day can borrow an earlier resting HR) to `now`.
    static func backfill(stored: [StrainHistoryEntry], now: Date, calendar: Calendar, profile: UserProfile,
                         fetch: (DateInterval) -> HeartRate) -> (entries: [StrainHistoryEntry], computed: [String]) {
        let calendar = TargetStrain.gregorian(calendar)
        let storedKeys = Set(stored.map(\.day))
        guard let earliest = TargetStrain.missingKeys(storedKeys: storedKeys, now: now, calendar: calendar).first,
              let first = TargetStrain.interval(of: earliest, calendar: calendar) else { return (stored, []) }
        let from = calendar.date(byAdding: .day, value: -restingLookbackDays, to: first.start) ?? first.start
        guard from < now else { return (stored, []) }
        let input = fetch(DateInterval(start: from, end: now))
        let hr = input.hr.filter { $0.value > 0 }
        let pending = TargetStrain.pendingDays(storedKeys: storedKeys, now: now, calendar: calendar,
                                               newestReadingAt: hr.map(\.start).max())
        guard !pending.isEmpty else { return (stored, []) }
        let resting = TrendsData.restingHRDaily(hr, reported: input.restingReported, calendar: calendar)
        let computed = pending.map { day in
            StrainHistoryEntry(day: day.key, strain: strain(day.window, hr: hr, restingHR: resting, profile: profile))
        }
        return (merging(stored, computed: computed), computed.map(\.day))
    }

    /// Days before the earliest missing one fetched too, so it can use the newest earlier resting HR.
    static let restingLookbackDays = 3

    /// The day's strain, as the Strain dial would have shown it at the end of that day: the day's heart
    /// rate against the day's resting HR, or the newest earlier day's (`TrendsData.computeTodayStrain`).
    static func strain(_ window: DateInterval, hr: [QuantitySample], restingHR: [RestingHR.DailyValue],
                                   profile: UserProfile) -> Double? {
        let samples = hr.filter { window.contains($0.start) }
            .map { HRSample(bpm: Int($0.value), start: $0.start, end: $0.end) }
        let rhr = restingHR.first { $0.day == window.start }?.bpm
            ?? restingHR.filter { $0.day < window.start }.max { $0.day < $1.day }?.bpm
        return DailyStrain.reading(hr: samples, window: window, age: profile.age, restingHR: rhr,
                                   manualMaxHR: profile.manualMaxHR).strain
    }
}

/// The file. `url` is injectable so tests use a temporary directory.
struct StrainHistoryStore: Sendable {
    let url: URL

    static let fileName = "StrainHistory.json"
    static let typicalFileName = "StrainTypicalToday.json"

    /// Today's saved typical day, beside the history file.
    var typicalURL: URL { url.deletingLastPathComponent().appendingPathComponent(Self.typicalFileName) }

    static var standard: StrainHistoryStore {
        let dir = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        return StrainHistoryStore(url: dir.appendingPathComponent(fileName))
    }

    /// The stored entries, oldest first. Missing or unreadable: empty.
    func load() -> [StrainHistoryEntry] {
        guard let data = try? Data(contentsOf: url),
              let entries = try? JSONDecoder().decode([StrainHistoryEntry].self, from: data) else { return [] }
        return entries.sorted { $0.day < $1.day }
    }

    /// Writes `entries` (capped) atomically: a reader sees the old file or the new one, never half.
    func save(_ entries: [StrainHistoryEntry]) throws {
        let capped = Array(entries.sorted { $0.day < $1.day }.suffix(StrainHistory.cap))
        let data = try JSONEncoder().encode(capped)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    /// Today's basis for the suggested range (decision 115h): the typical day saved for today if there is
    /// one, else worked out from `entries` once yesterday has an entry and saved for the rest of the day.
    func todayBasis(entries: [StrainHistoryEntry], now: Date = Date(),
                    calendar: Calendar = .current) -> TargetStrain.Basis {
        let saved = savedTypical()
        let basis = TargetStrain.basis(scored: StrainHistory.scored(entries), storedKeys: Set(entries.map(\.day)),
                                       todayKey: TargetStrain.dayKey(now, calendar: calendar), saved: saved)
        if case let .settled(typical) = basis, typical != saved, let data = try? JSONEncoder().encode(typical) {
            try? FileManager.default.createDirectory(at: typicalURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: typicalURL, options: .atomic)
        }
        return basis
    }

    /// Today's saved typical day, or nil when there is none or it can't be read.
    func savedTypical() -> TargetStrain.Typical? {
        (try? Data(contentsOf: typicalURL)).flatMap { try? JSONDecoder().decode(TargetStrain.Typical.self, from: $0) }
    }

    /// Saves `typical` (today's typical day with the tier Recovery first gave it, `TargetStrain.tierToSave`)
    /// unless a tier is already saved for that day, and returns what is saved: the first tier of the day wins.
    @discardableResult
    func saveTier(_ typical: TargetStrain.Typical) -> TargetStrain.Typical {
        if let saved = savedTypical(), saved.day == typical.day, saved.tier != nil { return saved }
        if let data = try? JSONEncoder().encode(typical) {
            try? FileManager.default.createDirectory(at: typicalURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: typicalURL, options: .atomic)
        }
        return typical
    }

    /// Loads, back-fills the missing complete days from `container`'s stored heart rate, and writes only
    /// when something was added. Runs wherever it is called: call it off the main actor.
    func refresh(container: ModelContainer, profile: UserProfile, ownership: DeviceOwnershipLog,
                             now: Date = Date(), calendar: Calendar = .current) -> [StrainHistoryEntry] {
        let stored = load()
        let result = StrainHistory.backfill(stored: stored, now: now, calendar: calendar, profile: profile) { range in
            let context = ModelContext(container)
            // Decision 29, as `TrendsData.fetchInputs`: a reading counts only for the device that
            // measured it during its own time. Empty log: every row.
            func samples(_ kind: MetricKind) -> [QuantitySample] {
                let rows = (try? context.fetch(LocalStore.samplesDescriptor(kind: kind, from: range.start, to: range.end))) ?? []
                guard !ownership.isEmpty else { return rows.compactMap(\.sample) }
                return rows.filter {
                    ownership.isOwn(recordedBy: SyncDeviceID(rawValue: $0.deviceID), at: $0.start, by: ownership.owner(at: $0.start))
                }.compactMap(\.sample)
            }
            return StrainHistory.HeartRate(hr: samples(.heartRate), restingReported: samples(.restingHeartRate))
        }
        if !result.computed.isEmpty { try? save(result.entries) }
        return result.entries
    }
}
