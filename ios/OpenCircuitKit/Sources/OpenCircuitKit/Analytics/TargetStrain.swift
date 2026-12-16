// Suggested strain range for today (#463, decision 115): how hard today could be, from the person's own
// typical day and this morning's Recovery tier.
//
// Basis: HRV-guided training, harder on well-recovered days and easier when recovery is low (Kiviniemi
// et al. 2007, doi:10.1007/s00421-007-0552-2; Vesterinen et al. 2016, doi:10.1249/MSS.0000000000000910).
// OpenCircuit uses its own Recovery tier in place of a raw HRV reading.
//
//   typical T = median of the `DailyStrain` value (0…21) of the last 14 COMPLETE local days, today
//               excluded; a day counts only when it has a strain. Needs 7 counted days.
//   range     = excellent [T, T + 2], good [T − 1, T + 1], needs improvement [T − 3, T − 1], both ends
//               clamped to 0…21. The offsets are OpenCircuit assumptions, not published figures.
//
// The range is settled for the day (decisions 115d, 115h, 115i): the typical day is worked out only once
// yesterday's final value is in the history (scored, or stored as having none), then kept for the rest of
// the day (`basis`). Before that the state waits for yesterday. The tier comes from Recovery's inputs with
// the day's Activity factor dropped, and is saved with the typical day the first time the range is shown
// that day (`tierToSave`, decision 115j), so a later re-score of last night can't move the range either. A basis saved for
// another day is never drawn as today's: today waits until its own exists.
//
// History days are `yyyy-MM-dd` Gregorian dates in the time zone the day was recorded in (decisions 114,
// 115h), whatever calendar the phone is set to: a time-zone change never splits, merges or shifts a
// stored day. Day arithmetic on keys is calendar arithmetic on the date alone, so it can't depend on the
// zone either.
//
// Pure value-type math (no HealthKit / device / SwiftUI types) so it unit-tests on macOS.

import Foundation

public enum TargetStrain {

    /// Complete days the typical strain looks back over (today excluded).
    public static let windowDays = 14
    /// Counted days the typical strain needs before there is a range.
    public static let minDays = 7
    /// Past days the history back-fills from stored heart rate (raw samples are kept 30 days).
    public static let backfillDays = 29

    /// Where the range sits around the typical day, per Recovery tier. OpenCircuit assumptions.
    public static func offsets(_ tier: WellnessBalance.Tier) -> (low: Double, high: Double) {
        switch tier {
        case .excellent:        return (0, 2)
        case .good:             return (-1, 1)
        case .needsImprovement: return (-3, -1)
        }
    }

    /// Today's suggested range.
    public struct Range: Equatable, Sendable {
        public let low: Double
        public let high: Double
        /// The typical day it is built around.
        public let typical: Double
        /// The Recovery tier that placed it.
        public let tier: WellnessBalance.Tier
        /// Days the typical strain was the median of.
        public let days: Int

        public init(low: Double, high: Double, typical: Double, tier: WellnessBalance.Tier, days: Int) {
            self.low = low
            self.high = high
            self.typical = typical
            self.tier = tier
            self.days = days
        }

        /// Where `strain` sits against the range (the comparison uses the one-decimal values shown).
        public func position(of strain: Double) -> Position {
            let s = rounded1(strain), lo = rounded1(low), hi = rounded1(high)
            if s < lo { return .below }
            if s > hi { return .above }
            return .within
        }
    }

    public enum Position: Equatable, Sendable { case below, within, above }

    public enum State: Equatable, Sendable {
        case range(Range)
        /// Fewer than `need` complete days with a strain in the window.
        case needsDays(have: Int, need: Int)
        /// No Recovery result for today yet.
        case waitingForRecovery
        /// Yesterday's final strain isn't in the history yet (it still waits on a sync): no range until it is,
        /// so the range never moves once shown (decision 115h).
        case waitingForYesterday
    }

    // MARK: - Settled for the day (decision 115h)

    /// Today's typical day, worked out once yesterday is in the history and then kept all day.
    public struct Typical: Codable, Equatable, Sendable {
        /// The day it is for (`dayKey`).
        public let day: String
        /// The median, or nil when no day in the window has a strain.
        public let value: Double?
        /// Days counted.
        public let days: Int
        /// The tier the range was first placed by today (decision 115i), kept all day; nil until Recovery exists.
        public let tier: WellnessBalance.Tier?

        public init(day: String, value: Double?, days: Int, tier: WellnessBalance.Tier? = nil) {
            self.day = day
            self.value = value
            self.days = days
            self.tier = tier
        }
    }

    /// What today's range rests on.
    public enum Basis: Equatable, Sendable {
        /// Yesterday is in: the typical day for today, fixed for the rest of the day.
        case settled(Typical)
        /// Yesterday's final value isn't stored yet; `have` counts the days already in the window.
        case waitingForYesterday(have: Int)

        /// This basis, keeping the tier `current` already saved for the same day (decision 115j): a load that
        /// read the saved day before its tier was written must not drop the tier, even for one frame.
        public func keepingTier(of current: Basis?) -> Basis {
            guard case let .settled(new) = self, new.tier == nil,
                  case let .settled(old)? = current, old.day == new.day, old.tier != nil else { return self }
            return .settled(old)
        }
    }

    /// Today's basis. `saved` (the typical day already worked out today) is reused as it is. Otherwise the
    /// typical day is worked out only when yesterday has an entry in the history (`storedKeys`, scored or
    /// not); before that, today waits for it.
    public static func basis(scored: [String: Double], storedKeys: Set<String>, todayKey: String,
                             saved: Typical?) -> Basis {
        if let saved, saved.day == todayKey { return .settled(saved) }
        let t = typical(history: scored, todayKey: todayKey)
        guard let yesterday = keys(before: todayKey, count: 1).first, storedKeys.contains(yesterday) else {
            return .waitingForYesterday(have: t.days)
        }
        return .settled(Typical(day: todayKey, value: t.value, days: t.days))
    }

    /// Today's state from its basis and Recovery's inputs (nil: no Recovery yet). While yesterday is still
    /// missing, a window that can't reach `minDays` even with it says how many days it has; any other waits.
    /// A saved tier places the range; without one, Recovery's tier does.
    public static func state(basis: Basis, recovery: WellnessBalance.Input?) -> State {
        switch basis {
        case let .waitingForYesterday(have):
            return have + 1 < minDays ? .needsDays(have: have, need: minDays) : .waitingForYesterday
        case let .settled(t):
            guard let value = t.value, t.days >= minDays else { return .needsDays(have: t.days, need: minDays) }
            guard let tier = t.tier ?? settledTier(recovery) else { return .waitingForRecovery }
            return .range(range(typical: value, tier: tier, days: t.days))
        }
    }

    /// Today's state, as above, for the day `todayKey` names (decision 115i): a basis settled for another
    /// day (the last load before midnight, still on screen) is never drawn as today's range; today waits
    /// for yesterday's final value until its own basis exists, or says how many days it has when even that
    /// can't reach `minDays` (decision 115j; its count is the window ending the day before, near enough).
    public static func state(basis: Basis, todayKey: String, recovery: WellnessBalance.Input?) -> State {
        if case let .settled(t) = basis, t.day != todayKey {
            return state(basis: .waitingForYesterday(have: t.days), recovery: recovery)
        }
        return state(basis: basis, recovery: recovery)
    }

    /// The typical day to save the first time the range is shown today (decisions 115i, 115j): today's
    /// settled typical day with no tier yet, carrying the tier the range is placed by now. Nil when there is nothing to
    /// save: no settled basis for today, a tier already saved, no range to place, or no Recovery yet.
    public static func tierToSave(basis: Basis, todayKey: String, recovery: WellnessBalance.Input?) -> Typical? {
        guard case let .settled(t) = basis, t.day == todayKey, t.tier == nil,
              t.value != nil, t.days >= minDays, let tier = settledTier(recovery) else { return nil }
        return Typical(day: t.day, value: t.value, days: t.days, tier: tier)
    }

    // MARK: - Rule

    /// Today's state from the stored history (`dayKey` → that day's strain, scored days only) and the
    /// inputs today's Recovery was computed from (nil: no Recovery yet).
    public static func state(history: [String: Double], todayKey: String,
                             recovery: WellnessBalance.Input?) -> State {
        let t = typical(history: history, todayKey: todayKey)
        guard let value = t.value, t.days >= minDays else { return .needsDays(have: t.days, need: minDays) }
        guard let tier = settledTier(recovery) else { return .waitingForRecovery }
        return .range(range(typical: value, tier: tier, days: t.days))
    }

    /// The median strain of the `windowDays` complete days before `todayKey`, and how many it counted.
    public static func typical(history: [String: Double], todayKey: String) -> (value: Double?, days: Int) {
        let values = keys(before: todayKey, count: windowDays).compactMap { history[$0] }.filter(\.isFinite)
        return (median(values), values.count)
    }

    /// The range for a typical day and a tier, clamped to the 0…21 scale with low ≤ high.
    public static func range(typical: Double, tier: WellnessBalance.Tier, days: Int) -> Range {
        let o = offsets(tier)
        let lo = clamp(typical + o.low), hi = clamp(typical + o.high)
        return Range(low: min(lo, hi), high: max(lo, hi), typical: typical, tier: tier, days: days)
    }

    /// The tier the range uses: Recovery over the same inputs with the Activity factor dropped (the
    /// composite renormalises over the factors present), so nothing today does can move it. nil without
    /// a sleep score, the same anchor Recovery has.
    public static func settledTier(_ recovery: WellnessBalance.Input?) -> WellnessBalance.Tier? {
        guard var input = recovery else { return nil }
        input.activityScore = nil
        return WellnessBalance.anchoredScore(input)?.tier
    }

    public static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let s = values.sorted(), mid = s.count / 2
        return s.count % 2 == 1 ? s[mid] : (s[mid - 1] + s[mid]) / 2
    }

    // MARK: - Day keys

    /// The Gregorian calendar in `calendar`'s time zone: the one every key and day window is worked out in,
    /// whatever calendar the phone is set to (Hebrew, Islamic, Persian, Buddhist… would name other dates).
    public static func gregorian(_ calendar: Calendar) -> Calendar {
        var g = Calendar(identifier: .gregorian)
        g.timeZone = calendar.timeZone
        return g
    }

    /// `yyyy-MM-dd`, the Gregorian date of `date` in `calendar`'s time zone (the zone the day is recorded in).
    public static func dayKey(_ date: Date, calendar: Calendar) -> String {
        let c = gregorian(calendar).dateComponents([.year, .month, .day], from: date)
        return key(year: c.year ?? 0, month: c.month ?? 0, day: c.day ?? 0)
    }

    /// The `count` day keys before `todayKey`, newest first. Date-only arithmetic: no zone involved.
    public static func keys(before todayKey: String, count: Int) -> [String] {
        guard count > 0, let today = keyDate(todayKey) else { return [] }
        return (1...count).compactMap { n in
            dateOnly.date(byAdding: .day, value: -n, to: today).map { dayKey($0, calendar: dateOnly) }
        }
    }

    /// The local day `key` names in `calendar`'s time zone, from its first moment to the next day's (23 or
    /// 25 h on a DST change). The real day's bounds (decision 115k): where a DST change skips midnight the
    /// day starts at 01:00, and adding a day to that would run an hour into the next one.
    public static func interval(of key: String, calendar: Calendar) -> DateInterval? {
        let calendar = gregorian(calendar)
        guard let p = parts(key),
              let start = calendar.date(from: DateComponents(year: p.year, month: p.month, day: p.day)),
              let day = calendar.dateInterval(of: .day, for: start), day.duration > 0
        else { return nil }
        return day
    }

    // MARK: - Back-fill plan

    /// A complete past day still missing from the history, and the local window it covers.
    public struct PendingDay: Equatable, Sendable {
        public let key: String
        public let window: DateInterval
    }

    /// Which past days to compute now: the `backfillDays` days before today that the history has no
    /// entry for, oldest first, and only those that are COMPLETE, meaning the newest stored reading
    /// (`newestReadingAt`) is past the day's end, so a day still waiting on a sync isn't frozen early.
    /// A stored day is never computed again, so a day whose raw readings were trimmed keeps its value.
    public static func pendingDays(storedKeys: Set<String>, now: Date, calendar: Calendar,
                                   newestReadingAt: Date?, backfillDays: Int = backfillDays) -> [PendingDay] {
        guard let newest = newestReadingAt else { return [] }
        let todayKey = dayKey(now, calendar: calendar)
        return keys(before: todayKey, count: backfillDays).reversed().compactMap { key in
            guard !storedKeys.contains(key), let window = interval(of: key, calendar: calendar),
                  window.end <= newest else { return nil }
            return PendingDay(key: key, window: window)
        }
    }

    /// The day keys the back-fill could still want before `now` (stored or not), oldest first, to size
    /// a fetch before the newest reading is known.
    public static func missingKeys(storedKeys: Set<String>, now: Date, calendar: Calendar,
                                   backfillDays: Int = backfillDays) -> [String] {
        keys(before: dayKey(now, calendar: calendar), count: backfillDays).reversed().filter { !storedKeys.contains($0) }
    }

    // MARK: - Private

    /// A zone-free Gregorian calendar for date-only arithmetic on keys.
    private static let dateOnly: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC") ?? TimeZone(secondsFromGMT: 0)!
        return c
    }()

    private static func key(year: Int, month: Int, day: Int) -> String {
        func pad(_ n: Int, _ width: Int) -> String {
            let s = String(n)
            return String(repeating: "0", count: max(0, width - s.count)) + s
        }
        return "\(pad(year, 4))-\(pad(month, 2))-\(pad(day, 2))"
    }

    private static func parts(_ key: String) -> (year: Int, month: Int, day: Int)? {
        let f = key.split(separator: "-")
        guard f.count == 3, let y = Int(f[0]), let m = Int(f[1]), let d = Int(f[2]),
              (1...12).contains(m), (1...31).contains(d) else { return nil }
        return (y, m, d)
    }

    private static func keyDate(_ key: String) -> Date? {
        parts(key).flatMap { dateOnly.date(from: DateComponents(year: $0.year, month: $0.month, day: $0.day)) }
    }

    private static func clamp(_ x: Double) -> Double { min(max(x, 0), DailyStrain.scaleMax) }
}

private func rounded1(_ x: Double) -> Double { (x * 10).rounded() / 10 }
