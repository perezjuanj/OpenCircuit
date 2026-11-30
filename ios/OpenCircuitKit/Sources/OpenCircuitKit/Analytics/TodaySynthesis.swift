// Today synthesis (#216) — the one plain-language sentence at the top of the Today tab.
//
// Deterministic templates over numbers the app already computes: Recovery (decision 93: exactly as
// Today's scores card produces it — this type never re-scores anything) and the
// tiles' `BaselineTrend` directions. No model, no randomness, no advice beyond "an easier day may
// help" / "take today gently" — and every missing input degrades to a sentence that SAYS it is
// missing rather than one that guesses around it.
//
// Rule order (first match wins, then clauses are composed):
//   1. no data at all               → say so, point at connect + sync
//   2. newest data older than 36 h  → say how old, point at sync
//   3. readiness states             → lead with Recovery (or why there is none), then the most
//                                     notable vitals clause: concerns first, then positives, then
//                                     "in your usual range"
// Possible fever signs are surfaced ahead of any other clause, but ONLY when Vitals Status itself
// flagged them (`Input.feverSuspected`, its `VitalsBaseline.Report.feverSuspected`: skin temp up
// ≥ 1.0 °C AND resting HR up ≥ 8 bpm against a 7+ day baseline). The tiles' own bands are looser
// (0.3 °C, 2 bpm, 4 days), so both tiles reading "above your usual" is not fever, and this line must
// never say "take today gently" on a screen whose Vitals Status card says nothing is wrong. Each tile
// direction still speaks for itself as an ordinary clause.

import Foundation

public enum TodaySynthesis {

    /// Recovery as Today's scores card ended up showing it (the type keeps its old name; every
    /// user-facing word says "Recovery", decision 93a).
    public enum Readiness: Equatable, Sendable {
        /// A score was computed. `factorCount` is how many sub-scores went into it (1 = sleep alone).
        case scored(score: Int, tier: WellnessBalance.Tier, factorCount: Int)
        /// No night that ended today is stored — a sync can fix this.
        case noNight
        /// Last night is stored but carries no sleep score — a sync cannot fix this.
        case noScore
        /// Not computed yet (first frame, or the card hasn't reported).
        case pending
    }

    public struct Input: Equatable, Sendable {
        public var readiness: Readiness
        public var hrv: BaselineTrend.Direction?
        public var restingHR: BaselineTrend.Direction?
        public var skinTemp: BaselineTrend.Direction?
        /// Vitals Status's own verdict: its report has `feverSuspected`. False while it hasn't reported.
        public var feverSuspected: Bool
        /// Last night's asleep minutes, when a night that ended today is stored.
        public var lastNightSleepMinutes: Int?
        /// Typical asleep minutes over recent nights, for the "short night" rule.
        public var usualSleepMinutes: Double?
        /// Time of the newest stored wearable data of any kind (either device's); nil when there is none.
        public var newestDataAt: Date?
        public var now: Date
        /// Recovery counted Vitals Status but no sleeping HRV (decision 95a): the low-confidence caveat
        /// names both inputs instead of "sleep alone".
        public var withoutSleepingHRV: Bool

        public init(readiness: Readiness = .pending,
                    hrv: BaselineTrend.Direction? = nil,
                    restingHR: BaselineTrend.Direction? = nil,
                    skinTemp: BaselineTrend.Direction? = nil,
                    feverSuspected: Bool = false,
                    lastNightSleepMinutes: Int? = nil,
                    usualSleepMinutes: Double? = nil,
                    newestDataAt: Date?,
                    now: Date,
                    withoutSleepingHRV: Bool = false) {
            self.readiness = readiness
            self.hrv = hrv
            self.restingHR = restingHR
            self.skinTemp = skinTemp
            self.feverSuspected = feverSuspected
            self.lastNightSleepMinutes = lastNightSleepMinutes
            self.usualSleepMinutes = usualSleepMinutes
            self.newestDataAt = newestDataAt
            self.now = now
            self.withoutSleepingHRV = withoutSleepingHRV
        }
    }

    /// Data older than this reads as stale rather than "today".
    public static let staleAfter: TimeInterval = 36 * 3600
    /// A night shorter than this is "short" regardless of the user's usual.
    public static let shortNightMinutes = 360
    /// …or this much shorter than their usual.
    public static let shortVsUsualMinutes = 60.0

    public static func sentence(_ input: Input) -> String {
        sentence(input, in: .module)
    }

    /// `bundle` is the seam `TodaySynthesisTranslationTests` uses to render the German and Spanish
    /// sentences whatever language the test host runs in (#397, #415 review S2).
    static func sentence(_ input: Input, in bundle: Bundle = .module) -> String {
        guard let newest = input.newestDataAt else {
            return String(localized: "There's no data from your device yet, so connect and sync it to see today's summary.", bundle: bundle)
        }
        let age = input.now.timeIntervalSince(newest)
        if age > staleAfter {
            let days = Int(age / 86_400)
            // The app only looks back two weeks, so it can't honestly name an age past that.
            let howOld = days <= 1 ? String(localized: "over a day old", bundle: bundle) : days >= 14 ? String(localized: "more than two weeks old", bundle: bundle) : String(localized: "\(String(days)) days old", bundle: bundle)
            return String(localized: "Your newest data is \(howOld), so sync your device to bring today's summary up to date.", bundle: bundle)
        }

        let concerns = concernClauses(input, bundle)
        let positives = positiveClauses(input, bundle)
        let steady = steadyClause(input)
        let feverPair = input.feverSuspected
        let feverClause = String(localized: "skin temperature and resting heart rate are both above your usual", bundle: bundle)

        switch input.readiness {
        case let .scored(score, tier, factorCount):
            // One whole clause per tier and basis (#397, decision 101a): the basis used to be appended
            // to the tier's clause as a separate fragment.
            let basis: Basis = factorCount <= 1 ? .sleepAlone : input.withoutSleepingHRV ? .sleepAndVitals : .full
            let lead = leadClause(tier: tier, score: String(score), basis: basis, bundle: bundle)
            if feverPair { return String(localized: "\(lead), but \(feverClause), so take today gently.", bundle: bundle) }
            switch tier {
            case .excellent, .good:
                if let c = concerns.first { return String(localized: "\(lead), though \(c).", bundle: bundle) }
                if let p = positives.first { return String(localized: "\(lead), and \(p).", bundle: bundle) }
                if let s = steady { return withSteady(lead, s, bundle) }
                return "\(lead)."
            case .needsImprovement:
                if let c = concerns.first { return String(localized: "\(lead), and \(c), so an easier day may help.", bundle: bundle) }
                return String(localized: "\(lead), so an easier day may help.", bundle: bundle)
            }

        case .noNight, .noScore:
            let lead = input.readiness == .noNight
                ? String(localized: "Last night's sleep hasn't synced yet, so there's no recovery score", bundle: bundle)
                : String(localized: "Last night has no sleep score, so there's no recovery today", bundle: bundle)
            if feverPair { return String(localized: "\(lead), but \(feverClause).", bundle: bundle) }
            if let c = concerns.first ?? positives.first { return String(localized: "\(lead), but \(c).", bundle: bundle) }
            if let s = steady { return butSteady(lead, s, bundle) }
            return "\(lead)."

        case .pending:
            if feverPair {
                return String(localized: "Skin temperature and resting heart rate are both above your usual, so take today gently.", bundle: bundle)
            }
            if let c = concerns.first ?? positives.first { return capitalized(c) + "." }
            if let s = steady { return steadySentence(s, bundle) }
            return String(localized: "Working out today's recovery.", bundle: bundle)
        }
    }

    // MARK: - Clauses

    private static func sleepWasShort(_ i: Input) -> Bool {
        guard let last = i.lastNightSleepMinutes, last > 0 else { return false }
        if last < shortNightMinutes { return true }
        if let usual = i.usualSleepMinutes, usual > 0, Double(last) < usual - shortVsUsualMinutes { return true }
        return false
    }

    private static func concernClauses(_ i: Input, _ bundle: Bundle) -> [String] {
        var out: [String] = []
        if sleepWasShort(i) { out.append(String(localized: "last night's sleep was short", bundle: bundle)) }
        if i.hrv == .below { out.append(String(localized: "HRV is below your usual", bundle: bundle)) }
        if i.restingHR == .above { out.append(String(localized: "resting heart rate is above your usual", bundle: bundle)) }
        if i.skinTemp == .above { out.append(String(localized: "skin temperature is above your usual", bundle: bundle)) }
        return out
    }

    private static func positiveClauses(_ i: Input, _ bundle: Bundle) -> [String] {
        var out: [String] = []
        if i.hrv == .above { out.append(String(localized: "HRV is above your usual", bundle: bundle)) }
        if i.restingHR == .below { out.append(String(localized: "resting heart rate is below your usual", bundle: bundle)) }
        return out
    }

    private enum Basis { case full, sleepAlone, sleepAndVitals }

    /// "Recovery is good at 72", with the basis it was scored on when that was less than everything.
    private static func leadClause(tier: WellnessBalance.Tier, score: String, basis: Basis, bundle: Bundle) -> String {
        switch (tier, basis) {
        case (.excellent, .full):
            return String(localized: "Recovery is excellent at \(score)", bundle: bundle)
        case (.excellent, .sleepAlone):
            return String(localized: "Recovery is excellent at \(score) based on last night's sleep alone", bundle: bundle)
        case (.excellent, .sleepAndVitals):
            return String(localized: "Recovery is excellent at \(score) based on last night's sleep and vitals alone", bundle: bundle)
        case (.good, .full):
            return String(localized: "Recovery is good at \(score)", bundle: bundle)
        case (.good, .sleepAlone):
            return String(localized: "Recovery is good at \(score) based on last night's sleep alone", bundle: bundle)
        case (.good, .sleepAndVitals):
            return String(localized: "Recovery is good at \(score) based on last night's sleep and vitals alone", bundle: bundle)
        case (.needsImprovement, .full):
            return String(localized: "Recovery needs improvement at \(score)", bundle: bundle)
        case (.needsImprovement, .sleepAlone):
            return String(localized: "Recovery needs improvement at \(score) based on last night's sleep alone", bundle: bundle)
        case (.needsImprovement, .sleepAndVitals):
            return String(localized: "Recovery needs improvement at \(score) based on last night's sleep and vitals alone", bundle: bundle)
        }
    }

    /// The metrics that are known AND within their usual range. Each is its own whole sentence below,
    /// because the verb agrees with one or two subjects (#397, decision 101a).
    private enum Steady { case both, hrv, restingHR }

    private static func steadyClause(_ i: Input) -> Steady? {
        switch (i.hrv == .within, i.restingHR == .within) {
        case (true, true):  return .both
        case (true, false): return .hrv
        case (false, true): return .restingHR
        default:            return nil
        }
    }

    private static func withSteady(_ lead: String, _ s: Steady, _ bundle: Bundle) -> String {
        switch s {
        case .both:      return String(localized: "\(lead), with HRV and resting heart rate in your usual range.", bundle: bundle)
        case .hrv:       return String(localized: "\(lead), with HRV in your usual range.", bundle: bundle)
        case .restingHR: return String(localized: "\(lead), with resting heart rate in your usual range.", bundle: bundle)
        }
    }

    private static func butSteady(_ lead: String, _ s: Steady, _ bundle: Bundle) -> String {
        switch s {
        case .both:      return String(localized: "\(lead), but HRV and resting heart rate are in your usual range.", bundle: bundle)
        case .hrv:       return String(localized: "\(lead), but HRV is in your usual range.", bundle: bundle)
        case .restingHR: return String(localized: "\(lead), but resting heart rate is in your usual range.", bundle: bundle)
        }
    }

    private static func steadySentence(_ s: Steady, _ bundle: Bundle) -> String {
        switch s {
        case .both:      return String(localized: "HRV and resting heart rate are in your usual range.", bundle: bundle)
        case .hrv:       return String(localized: "HRV is in your usual range.", bundle: bundle)
        case .restingHR: return String(localized: "Resting heart rate is in your usual range.", bundle: bundle)
        }
    }

    private static func capitalized(_ s: String) -> String {
        guard let first = s.first else { return s }
        return first.uppercased() + s.dropFirst()
    }
}
