// Today's scores card (#391, decision 93): Sleep, Recovery and Strain as three separate dials, pinned
// first under the date, then the synthesis sentence and an estimates footer that opens the sources.
//
// It replaces the Readiness card and the lone Strain tile. Every number has ONE source:
//   - Sleep is the stored score of the newest night, credited only when that night ended today
//     (`LastNight`, the same rule the Goals Sleep ring uses; the Sleep tab's badge reads the same
//     row through the same `LastNight.score`).
//   - Recovery is `WellnessBalance.recoveryScore` over that night's sleep score, overnight stress and
//     today's Vitals Status verdict when there is one for that same night (decisions 95a and 98; computed
//     once by `TodayVitalsRunner`, whatever the layout; no verdict, or one from another night, is the
//     two-factor score, never a 0). Recovery is
//     a placeholder until the first complete Vitals Status report, or until 6 s in a row on Today pass without one;
//     then it settles, on the two-factor score if no verdict has landed (a later verdict replaces it).
//     Leaving Today before then doesn't settle it. Computed here synchronously and handed up (`ReadinessReport`, for the sentence) and down (the
//     Recovery detail), so the ring, the sentence and the detail can never disagree.
//   - Strain is `TrendsData.todayStrain`, the reading the Strain detail shows. Under it, today's suggested
//     range (decision 115, `TargetStrain`) from the stored strain history and Recovery's own inputs, or what
//     the range is still waiting for.
//
// A missing value is an empty ring and a reason, never a 0. Only "No night yet" may lead anywhere near
// a sync, and the ring captions stay neutral: the sentence carries that advice. Copy names no device.

import SwiftUI
import SwiftData
import OpenCircuitKit

// MARK: - Last night (the shared predicate)

/// What counts as "last night" for Today, and what score it shows. Shared by the scores card, the
/// Goals Sleep ring and the Sleep card's badge, so they can never disagree about either.
enum LastNight {
    /// The newest stored night counts for today only when it ended today (#147). A missing wake
    /// (`inBedEnd` not after `inBedStart`, a legacy rollup) falls back to the night key.
    static func isCredited(nightKey: Date, inBedStart: Date, inBedEnd: Date,
                           now: Date = Date(), calendar: Calendar = .current) -> Bool {
        MissedNight.endedToday(inBedEnd: inBedEnd > inBedStart ? inBedEnd : nil, nightKey: nightKey,
                               now: now, calendar: calendar)
    }

    static func isCredited(_ row: StoredSleepSummary, now: Date = Date(), calendar: Calendar = .current) -> Bool {
        isCredited(nightKey: row.night, inBedStart: row.inBedStart, inBedEnd: row.inBedEnd,
                   now: now, calendar: calendar)
    }

    /// The night's sleep score, or nil when it has none: 0 is the app-wide "never computed" sentinel
    /// for this column (`TrendsEngine`'s filter, the backup restore).
    static func score(_ sleepScore: Int?) -> Int? {
        guard let sleepScore, sleepScore > 0 else { return nil }
        return sleepScore
    }
}

// MARK: - Model

/// The card's three scores, built by one pure function so a test can pin every state.
struct TodayScores: Equatable {

    /// The newest stored night, as plain values.
    struct Night: Equatable, Sendable {
        var nightKey: Date
        var inBedStart: Date
        var inBedEnd: Date
        /// 0 = never scored.
        var sleepScore: Int
        /// 0 = no overnight stress (no sleeping HRV).
        var stressScore: Int
        var asleepMin: Int

        init(nightKey: Date, inBedStart: Date, inBedEnd: Date, sleepScore: Int, stressScore: Int, asleepMin: Int) {
            self.nightKey = nightKey
            self.inBedStart = inBedStart
            self.inBedEnd = inBedEnd
            self.sleepScore = sleepScore
            self.stressScore = stressScore
            self.asleepMin = asleepMin
        }

        init(_ row: StoredSleepSummary) {
            self.init(nightKey: row.night, inBedStart: row.inBedStart, inBedEnd: row.inBedEnd,
                      sleepScore: row.sleepScore, stressScore: row.stressScore, asleepMin: row.asleepMin)
        }
    }

    enum Sleep: Equatable {
        case scored(score: Int, asleepMin: Int)
        /// No night that ended today is stored: a sync can fix this.
        case noNight
        /// Last night is stored without a score: a sync cannot fix this.
        case noScore
    }

    enum Recovery: Equatable {
        case scored(WellnessBalance.Result)
        case noNight
        case noScore
        /// Last night is scored, but Today's Vitals Status check hasn't finished: a placeholder, not a
        /// two-factor number that would change a moment later.
        case pending

        var result: WellnessBalance.Result? {
            if case let .scored(r) = self { return r }
            return nil
        }
        /// No sleeping HRV: the ring's track is dashed. Vitals never lift confidence on their own (decision
        /// 95a): a solid ring needs sleep plus sleeping HRV, as before.
        var isLowConfidence: Bool {
            guard let result else { return false }
            return result.factors[.recovery] == nil
        }
        /// Low confidence, but the vitals were counted: the caveat names sleep and vitals.
        var isSleepAndVitalsOnly: Bool { isLowConfidence && result?.factors[.vitals] != nil }
    }

    enum Strain: Equatable {
        /// Before the first trends load: a redacted placeholder.
        case loading
        case scored(DailyStrain.Reading)
        case noHeartRate
        /// Under the 10 minutes `Strain` needs; whole minutes so far.
        case needsMinutes(soFar: Int)
        case needsRestingHR
    }

    let sleep: Sleep
    let recovery: Recovery
    let strain: Strain
    /// What the sentence speaks about: the same Recovery the ring shows.
    let report: ReadinessReport
    /// The Vitals Status report Recovery counted (decision 95a), for the detail's Vitals row. Nil when
    /// Recovery didn't count one: no verdict yet, one from another night, or no scored night.
    var vitals: VitalsBaseline.Report? = nil
    /// Why a verdict that exists was left out of a scored Recovery (decision 98); nil when it was counted,
    /// or when there is none.
    var vitalsLeftOut: RecoveryVitalsAge.Match? = nil
    /// Today's suggested strain range (decision 115), or what it waits for. Nil before the first trends
    /// load, or when the caller has no strain history or basis.
    var target: TargetStrain.State? = nil
    /// Today's typical day with the tier the range was just placed by, when none is saved yet (decision
    /// 115i): the caller saves it (`StrainHistoryStore.saveTier`) so the range keeps that tier all day.
    var tierToSave: TargetStrain.Typical? = nil

    /// `vitals` is Today's Vitals Status report (nil: no verdict) and `vitalsNights` the nights its values
    /// come from; it counts only when they are all the night's (decision 98, `RecoveryVitalsAge.match`), so an
    /// undated verdict never counts. `vitalsPending` while its first complete check hasn't finished, when a
    /// scored night's Recovery waits rather than show a number that changes.
    static func build(night: Night?, strain reading: DailyStrain.Reading?, trendsLoaded: Bool,
                      vitals: VitalsBaseline.Report? = nil, vitalsNights: VitalsVerdictNights? = nil,
                      vitalsPending: Bool = false, strainHistory: [String: Double]? = nil,
                      strainBasis: TargetStrain.Basis? = nil,
                      now: Date = Date(), calendar: Calendar = .current) -> TodayScores {
        let credited = night.map {
            LastNight.isCredited(nightKey: $0.nightKey, inBedStart: $0.inBedStart, inBedEnd: $0.inBedEnd,
                                 now: now, calendar: calendar)
        } ?? false
        let asleep: Int? = credited ? night.flatMap { $0.asleepMin > 0 ? $0.asleepMin : nil } : nil

        let sleep: Sleep
        let recovery: Recovery
        let report: ReadinessReport
        var leftOut: RecoveryVitalsAge.Match?
        /// The inputs Recovery was scored from, for the suggested range's tier; nil without a Recovery.
        var recoveryInput: WellnessBalance.Input?
        if let night, credited {
            if let score = LastNight.score(night.sleepScore), vitalsPending {
                sleep = .scored(score: score, asleepMin: night.asleepMin)
                recovery = .pending
                report = ReadinessReport(readiness: .pending, lastNightAsleepMin: asleep)
            } else if let score = LastNight.score(night.sleepScore) {
                sleep = .scored(score: score, asleepMin: night.asleepMin)
                let age = vitals.map { _ in RecoveryVitalsAge.match(vitalsNights, sleepNightKey: night.nightKey,
                                                                    calendar: calendar) }
                leftOut = age?.isCounted == false ? age : nil
                let r = WellnessBalance.recoveryScore(sleepScore: score,
                                                      overnightStress: night.stressScore > 0 ? night.stressScore : nil,
                                                      vitalsStatus: age?.isCounted == true ? vitals?.status : nil)
                recoveryInput = r == nil ? nil
                    : WellnessBalance.Input(sleepScore: score,
                                            overnightStress: night.stressScore > 0 ? night.stressScore : nil,
                                            vitalsStatus: age?.isCounted == true ? vitals?.status : nil)
                // Never nil with a sleep score; the fallback only keeps the type honest.
                recovery = r.map(Recovery.scored) ?? .noScore
                report = ReadinessReport(readiness: r.map { .scored(score: $0.score, tier: $0.tier,
                                                                    factorCount: $0.factors.count) } ?? .noScore,
                                         lastNightAsleepMin: asleep,
                                         withoutSleepingHRV: recovery.isSleepAndVitalsOnly)
            } else {
                sleep = .noScore
                recovery = .noScore
                report = ReadinessReport(readiness: .noScore, lastNightAsleepMin: asleep)
            }
        } else {
            sleep = .noNight
            recovery = .noNight
            report = ReadinessReport(readiness: .noNight, lastNightAsleepMin: nil)
        }

        // Decision 115h: the app passes `strainBasis` (today's typical day, settled once yesterday is in and
        // kept all day); `strainHistory` alone is the unsettled rule over a history, for callers without one.
        // Decision 115i: a basis for another day waits, and the first tier of the day is handed back to save.
        let target: TargetStrain.State?
        var tierToSave: TargetStrain.Typical?
        let todayKey = TargetStrain.dayKey(now, calendar: calendar)
        if !trendsLoaded {
            target = nil
        } else if let strainBasis {
            target = TargetStrain.state(basis: strainBasis, todayKey: todayKey, recovery: recoveryInput)
            tierToSave = TargetStrain.tierToSave(basis: strainBasis, todayKey: todayKey, recovery: recoveryInput)
        } else {
            target = strainHistory.map {
                TargetStrain.state(history: $0, todayKey: todayKey, recovery: recoveryInput)
            }
        }
        return TodayScores(sleep: sleep, recovery: recovery,
                           strain: strainState(reading, trendsLoaded: trendsLoaded), report: report,
                           vitals: recovery.result?.factors[.vitals] == nil ? nil : vitals,
                           vitalsLeftOut: recovery.result == nil ? nil : leftOut,
                           target: target, tierToSave: tierToSave)
    }

    /// The same order of reasons as `StrainTileText.status`.
    static func strainState(_ reading: DailyStrain.Reading?, trendsLoaded: Bool) -> Strain {
        guard trendsLoaded else { return .loading }
        guard let reading, !reading.hasNoData else { return .noHeartRate }
        if reading.strain != nil { return .scored(reading) }
        if reading.coveredSeconds < DailyStrain.minCoveredSeconds {
            return .needsMinutes(soFar: reading.coveredSeconds / 60)
        }
        return .needsRestingHR
    }
}

// MARK: - Copy

/// Every word the card shows or speaks (SCOPE §4.3), kept out of the views so a test pins each one.
enum TodayScoresCopy {
    /// The ring's centre for a missing value: a dash, never a 0.
    static let missing = TodayScoresWords.missing

    // Shared with the widget (`ScoresShared/`), so both say the same words.
    static let sleepLabel = TodayScoresWords.sleepLabel
    static let recoveryLabel = TodayScoresWords.recoveryLabel
    static let strainLabel = TodayScoresWords.strainLabel
    static let footer = TodayScoresWords.footer
    static let footerAccessibility = String(localized: "On-device estimates, not medical advice. Sources and methods")

    static let sleepHint = String(localized: "Opens Sleep")
    static let recoveryHint = String(localized: "Shows what went into recovery")
    static let strainHint = String(localized: "Shows today's strain")

    static func tier(_ t: WellnessBalance.Tier) -> String {
        switch t {
        case .excellent:        return String(localized: "Excellent")
        case .good:             return String(localized: "Good")
        case .needsImprovement: return String(localized: "Needs improvement")
        }
    }

    // Sleep
    static func sleepValue(_ s: TodayScores.Sleep) -> String {
        if case let .scored(score, _) = s { return "\(score)" }
        return missing
    }

    static func sleepStatus(_ s: TodayScores.Sleep) -> String {
        switch s {
        // A scored night always has time asleep; the fallback never prints "0m" for a missing one.
        case let .scored(_, asleep): return asleep > 0 ? StageDuration.label(minutes: asleep) : String(localized: "Last night")
        case .noNight:               return String(localized: "No night yet")
        case .noScore:               return String(localized: "No score")
        }
    }

    static func sleepAccessibility(_ s: TodayScores.Sleep) -> String {
        switch s {
        case let .scored(score, asleep):
            return String(localized: "Sleep score, \(String(score)) out of 100")
                + (asleep > 0 ? String(localized: ", \(StageDuration.spoken(minutes: asleep)) asleep") : "")
        case .noNight: return String(localized: "Sleep score unavailable. Last night hasn't synced yet.")
        case .noScore: return String(localized: "Sleep score unavailable. Last night has no score.")
        }
    }

    // Recovery
    static func recoveryValue(_ r: TodayScores.Recovery) -> String {
        r.result.map { "\($0.score)" } ?? missing
    }

    static func recoveryStatus(_ r: TodayScores.Recovery) -> String {
        switch r {
        case let .scored(result): return tier(result.tier)
        case .noNight:            return String(localized: "No night yet")
        case .noScore:            return String(localized: "No score")
        case .pending:            return " "
        }
    }

    static func recoveryAccessibility(_ r: TodayScores.Recovery) -> String {
        switch r {
        case let .scored(result):
            return String(localized: "Recovery, estimate, \(String(result.score)) out of 100, \(tier(result.tier))")
                + (r.isSleepAndVitalsOnly ? String(localized: ", based on last night's sleep and vitals alone, no sleeping HRV")
                    : r.isLowConfidence ? String(localized: ", based on last night's sleep alone") : "")
        case .noNight: return String(localized: "Recovery unavailable. Last night hasn't synced yet.")
        case .noScore: return String(localized: "Recovery unavailable. Last night has no score.")
        case .pending: return String(localized: "Recovery, loading")
        }
    }

    // Strain
    static func strainValue(_ s: TodayScores.Strain) -> String {
        if case let .scored(reading) = s, let v = StrainTileText.value(reading) { return v }
        return missing
    }

    static func strainStatus(_ s: TodayScores.Strain) -> String {
        switch s {
        case .loading:                return " "
        case let .scored(reading):    return reading.band.map { String(localized: "\($0.label) · so far") } ?? " "
        case .noHeartRate:            return String(localized: "No HR yet")
        case let .needsMinutes(soFar): return String(localized: "\(String(soFar)) of \(String(DailyStrain.minCoveredSeconds / 60)) min")
        case .needsRestingHR:         return String(localized: "Needs resting HR")
        }
    }

    static func strainAccessibility(_ s: TodayScores.Strain) -> String {
        switch s {
        case .loading:             return String(localized: "Strain, loading")
        case let .scored(reading): return StrainTileText.accessibilityLabel(reading)
        case .noHeartRate:         return String(localized: "Strain unavailable. No heart rate yet today.")
        case let .needsMinutes(soFar):
            return String(localized: "Strain needs \(String(DailyStrain.minCoveredSeconds / 60)) minutes of heart rate, \(String(soFar)) so far.")
        case .needsRestingHR:      return String(localized: "Strain needs a resting heart rate first.")
        }
    }

    // Suggested strain range (decision 115): "Suggested", never a target to hit.

    /// "10.5–13.0", one decimal each end.
    static func targetRangeText(_ r: TargetStrain.Range) -> String {
        OnScreenFormat.string(format: "%.1f–%.1f", r.low, r.high)
    }

    /// `text` with the range's dash joined to the numbers either side (U+2060 WORD JOINER), so a narrow
    /// column wraps before the range rather than inside it ("Vorschlag: 10,5–" / "13,0"). Display only:
    /// the copy and VoiceOver keep the plain text.
    static func keepingRangeTogether(_ text: String) -> String {
        text.replacingOccurrences(of: "–", with: "\u{2060}–\u{2060}")
    }

    /// The line under the Strain dial: the range, or what it is still waiting for. Nil: no line.
    static func strainTarget(_ t: TargetStrain.State?) -> String? {
        switch t {
        case nil:                       return nil
        case let .range(r)?:            return String(localized: "Suggested \(targetRangeText(r))")
        case let .needsDays(have, need)?:
            return String(localized: "Suggested range: \(String(have)) of \(String(need)) days")
        case .waitingForRecovery?:      return String(localized: "Waiting for last night's recovery")
        case .waitingForYesterday?:     return String(localized: "Waiting for yesterday's final strain")
        }
    }

    static func strainTargetAccessibility(_ t: TargetStrain.State?) -> String? {
        switch t {
        case nil: return nil
        case let .range(r)?:
            return String(localized: "Suggested range today, \(OnScreenFormat.string(format: "%.1f", r.low)) to \(OnScreenFormat.string(format: "%.1f", r.high))")
        case let .needsDays(have, need)?:
            return String(localized: "Suggested range needs \(String(need)) days of strain, \(String(have)) so far")
        case .waitingForRecovery?:
            return String(localized: "Suggested range is waiting for last night's recovery")
        case .waitingForYesterday?:
            return String(localized: "Suggested range is waiting for yesterday's final strain")
        }
    }

    // Recovery detail
    static let detailBasis = String(localized: "From last night's sleep")
    static let detailBasisWithVitals = String(localized: "From last night's sleep and your vitals")
    static let detailSleepFactor = String(localized: "Sleep score")
    static let detailHRVFactor = String(localized: "Sleeping HRV vs your usual")
    static let detailVitalsFactor = String(localized: "Vitals vs your range")
    static let detailSleepAlone = String(localized: "Based on last night's sleep alone: no sleeping HRV was recorded.")
    static let detailSleepAndVitals = String(localized: "Based on last night's sleep and vitals alone: no sleeping HRV was recorded.")
    static let detailNoVitals = String(localized: "Vitals Status has no verdict yet, so your vitals aren't counted.")
    static let detailVitalsEarlier = String(localized: "Vitals are from an earlier night, so they aren't counted.")
    static let detailVitalsPartlyEarlier = String(localized: "Some vitals are from an earlier night, so they aren't counted.")
    static let detailVitalsOtherNight = String(localized: "Vitals aren't from last night, so they aren't counted.")
    static let detailMethod = String(localized: "An OpenCircuit estimate from last night's sleep score, your sleeping HRV against your usual, and your vitals against your own range when Vitals Status has a verdict for that same night. Overnight HRV informs two of these inputs: sleeping HRV and Vitals Status. Not your device app's own score, and not medical advice.")

    /// The detail's line where the Vitals row would be, when Recovery didn't count a verdict: an older
    /// one is never called "no verdict yet" (decision 98).
    static func detailVitalsGap(_ leftOut: RecoveryVitalsAge.Match?) -> String {
        switch leftOut {
        case .earlierNight?:       return detailVitalsEarlier
        case .partlyEarlierNight?: return detailVitalsPartlyEarlier
        case .otherNight?:         return detailVitalsOtherNight
        case .sameNight?, nil:     return detailNoVitals
        }
    }

    /// The hero's caption: what the score rests on.
    static func detailBasis(_ r: TodayScores.Recovery) -> String {
        r.result?.factors[.vitals] == nil ? detailBasis : detailBasisWithVitals
    }

    /// "Sleep score counts 62%, sleeping HRV 38%." from the Kit's weights, never typed.
    static func detailShares(_ shares: WellnessBalance.RecoveryShares = WellnessBalance.recoveryShares) -> String {
        String(localized: "Sleep score counts \(String(shares.sleep))%, sleeping HRV \(String(shares.hrv))%.")
    }

    /// "Sleep score counts 47%, sleeping HRV 29%, vitals 24%." from the Kit's weights, never typed.
    static func detailVitalsShares(_ shares: WellnessBalance.RecoveryVitalsShares = WellnessBalance.recoveryVitalsShares) -> String {
        String(localized: "Sleep score counts \(String(shares.sleep))%, sleeping HRV \(String(shares.hrv))%, vitals \(String(shares.vitals))%.")
    }

    /// The note under the factor bars: the shares that applied, or what was missing.
    static func detailFactorNote(_ r: TodayScores.Recovery) -> String? {
        guard let result = r.result else { return nil }
        switch (result.factors[.recovery] != nil, result.factors[.vitals] != nil) {
        case (true, true):   return detailVitalsShares()
        case (true, false):  return detailShares()
        case (false, true):  return detailSleepAndVitals
        case (false, false): return detailSleepAlone
        }
    }

    // Vitals row (decision 95a): the verdict Recovery counted, with the values behind it.

    /// The Vitals Status card's own words for a verdict.
    static func vitalsVerdict(_ status: VitalsBaseline.Status) -> String {
        switch status {
        case .normal:  return String(localized: "Normal")
        case .watch:   return String(localized: "Watch")
        case .anomaly: return String(localized: "Anomaly")
        }
    }

    /// One line per value behind the verdict, no trailing stop. A normal verdict has none outside its
    /// range, so it says so.
    static func vitalsValues(_ report: VitalsBaseline.Report, tempUnit: TemperatureUnit) -> [String] {
        var lines: [String] = []
        if report.feverSuspected { lines.append(String(localized: "Possible fever signs")) }
        for signal in report.signals {
            lines.append(vitalsValue(signal, tempUnit: tempUnit))
        }
        if lines.isEmpty { lines.append(String(localized: "All tracked vitals within your range")) }
        return lines
    }

    static func vitalsValue(_ signal: VitalsBaseline.Signal, tempUnit: TemperatureUnit) -> String {
        if signal.isTemperature {
            return String(localized: "Skin temperature \(UnitsFormatter.temperatureDelta(signal.delta, unit: tempUnit)) vs your usual")
        }
        let name: String, unit: String
        switch signal.vital {
        case .restingHR:     (name, unit) = (String(localized: "Resting heart rate"), String(localized: " bpm"))
        case .overnightSpO2: (name, unit) = (String(localized: "Overnight SpO₂"), "%")
        case .overnightHRV:  (name, unit) = (String(localized: "Overnight HRV"), String(localized: " ms"))
        case .none:          return String(localized: "A vital outside your usual range")
        }
        guard let base = signal.baselineMean else { return String(localized: "\(name) outside your usual range") }
        return OnScreenFormat.string(format: String(localized: "%@ %+.0f%@ vs your usual %.0f%@"), name, signal.delta, unit, base, unit)
    }

    /// The Vitals row for VoiceOver: the factor, the verdict, then each value.
    static func vitalsAccessibility(_ report: VitalsBaseline.Report, tempUnit: TemperatureUnit) -> String {
        "\(detailVitalsFactor), \(vitalsVerdict(report.status)). "
            + vitalsValues(report, tempUnit: tempUnit).joined(separator: ", ") + "."
    }

    /// The Recovery detail's hero for VoiceOver: the dial's label, then the empty state in full.
    static func detailAccessibility(_ r: TodayScores.Recovery) -> String {
        [recoveryAccessibility(r), detailGap(r)].compactMap { $0 }.joined(separator: " ")
    }

    /// The detail's empty state, in full. Only the no-night case advises a sync.
    static func detailGap(_ r: TodayScores.Recovery) -> String? {
        switch r {
        case .scored:  return nil
        case .noNight: return String(localized: "Sync last night's sleep to see today's recovery.")
        case .noScore: return String(localized: "Last night doesn't have a sleep score, so there's no recovery to show today.")
        case .pending: return String(localized: "Checking your vitals against your range.")
        }
    }
}

// MARK: - Source

/// Builds `TodayScores` from the newest stored night and today's strain. Follows the calendar day
/// (#297), so "last night" is re-judged after midnight. Its content gets the one model.
struct TodayScoresSource<Content: View>: View {
    let strain: DailyStrain.Reading?
    let trendsLoaded: Bool
    /// Today's one Vitals Status check (decision 95a). Callers without a runner pass none: no verdict.
    var vitals: TodayVitals = .noVerdict
    /// What the suggested range rests on (`TrendsData.strainBasis`, decision 115h); nil: no range line.
    var strainBasis: TargetStrain.Basis? = nil
    /// Decision 115i: called with today's basis once the first tier of the day is saved
    /// (`StrainHistoryStore.saveTier`), for the caller to keep. Nil: nothing is saved.
    var onStrainBasis: ((TargetStrain.Basis) -> Void)? = nil
    @ViewBuilder let content: (TodayScores) -> Content

    var body: some View {
        CurrentDayView("todayScores") { _ in
            TodayScoresQuery(strain: strain, trendsLoaded: trendsLoaded, vitals: vitals,
                             strainBasis: strainBasis, onStrainBasis: onStrainBasis, content: content)
        }
    }
}

private struct TodayScoresQuery<Content: View>: View {
    let strain: DailyStrain.Reading?
    let trendsLoaded: Bool
    let vitals: TodayVitals
    let strainBasis: TargetStrain.Basis?
    let onStrainBasis: ((TargetStrain.Basis) -> Void)?
    let content: (TodayScores) -> Content

    @Query private var latestSleep: [StoredSleepSummary]
    @Environment(\.dayClock) private var clock

    init(strain: DailyStrain.Reading?, trendsLoaded: Bool, vitals: TodayVitals, strainBasis: TargetStrain.Basis?,
         onStrainBasis: ((TargetStrain.Basis) -> Void)?, content: @escaping (TodayScores) -> Content) {
        self.strain = strain
        self.trendsLoaded = trendsLoaded
        self.vitals = vitals
        self.strainBasis = strainBasis
        self.onStrainBasis = onStrainBasis
        self.content = content
        var d = FetchDescriptor<StoredSleepSummary>(sortBy: [SortDescriptor(\.night, order: .reverse)])
        d.fetchLimit = 1
        _latestSleep = Query(d)
    }

    var body: some View {
        let scores = TodayScores.build(night: latestSleep.first.map(TodayScores.Night.init), strain: strain,
                                       trendsLoaded: trendsLoaded, vitals: vitals.report, vitalsNights: vitals.nights,
                                       vitalsPending: !vitals.settled, strainBasis: strainBasis,
                                       now: clock.now(), calendar: clock.calendar())
        content(scores)
            .task(id: scores.tierToSave) {
                // Decision 115i: the first tier of the day is saved with the typical day; a tier already saved
                // for today wins, and the caller keeps whichever it is.
                guard let typical = scores.tierToSave, let onStrainBasis else { return }
                let saved = await Task.detached { StrainHistoryStore.standard.saveTier(typical) }.value
                onStrainBasis(.settled(saved))
            }
    }
}

// MARK: - Card

struct TodayScoresCard: View {
    let scores: TodayScores
    let sentence: String
    /// Facts for the on-device brief (`TodayBriefSentence`); nil keeps the fixed sentence.
    var briefFacts: SleepRecap.Facts? = nil
    var onSleep: () -> Void = {}
    var onRecovery: () -> Void = {}
    var onStrain: () -> Void = {}

    @State private var showSources = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            let stacked = dynamicTypeSize.isAccessibilitySize
            let layout = stacked
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 14))
                : AnyLayout(HStackLayout(alignment: .top, spacing: 8))
            layout {
                column(stacked: stacked, label: TodayScoresCopy.sleepLabel,
                       value: TodayScoresCopy.sleepValue(scores.sleep),
                       status: TodayScoresCopy.sleepStatus(scores.sleep),
                       progress: sleepProgress, tint: Theme.sleep, lowConfidence: false,
                       accessibility: TodayScoresCopy.sleepAccessibility(scores.sleep),
                       hint: TodayScoresCopy.sleepHint, action: onSleep)
                column(stacked: stacked, label: TodayScoresCopy.recoveryLabel,
                       value: TodayScoresCopy.recoveryValue(scores.recovery),
                       status: TodayScoresCopy.recoveryStatus(scores.recovery),
                       progress: scores.recoveryFill,
                       tint: scores.recovery.result?.tier.ringColor ?? Theme.readiness,
                       lowConfidence: scores.recovery.isLowConfidence,
                       accessibility: TodayScoresCopy.recoveryAccessibility(scores.recovery),
                       hint: TodayScoresCopy.recoveryHint, action: onRecovery)
                    .redacted(reason: scores.recovery == .pending ? .placeholder : [])
                column(stacked: stacked, label: TodayScoresCopy.strainLabel,
                       value: TodayScoresCopy.strainValue(scores.strain),
                       status: TodayScoresCopy.strainStatus(scores.strain),
                       note: TodayScoresCopy.strainTarget(scores.target).map(TodayScoresCopy.keepingRangeTogether),
                       progress: strainProgress, tint: Theme.energy, lowConfidence: false,
                       accessibility: [TodayScoresCopy.strainAccessibility(scores.strain),
                                       TodayScoresCopy.strainTargetAccessibility(scores.target)]
                                        .compactMap { $0 }.joined(separator: ". "),
                       hint: TodayScoresCopy.strainHint, action: onStrain)
                    .redacted(reason: scores.strain == .loading ? .placeholder : [])
            }

            Divider()

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                KeylineGlyph(.sparkles, size: 16, relativeTo: .callout)
                    .foregroundStyle(Theme.accent)
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 3 }
                    .accessibilityHidden(true)
                TodayBriefSentence(sentence: sentence, briefFacts: briefFacts)
            }

            Button { showSources = true } label: {
                HStack(spacing: 6) {
                    Text(TodayScoresCopy.footer)
                        .font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    KeylineGlyph(.info, size: 14, relativeTo: .caption2).foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, -10)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(TodayScoresCopy.footerAccessibility)
            .accessibilityHint("Opens how these numbers are worked out")
            .accessibilityAddTraits(.isButton)
        }
        .ocCardSurface()
        .sheet(isPresented: $showSources) {
            NavigationStack {
                HealthSourcesView()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close") { showSources = false }
                        }
                    }
            }
        }
    }

    private var sleepProgress: Double? { scores.sleepFill }

    private var strainProgress: Double? { scores.strainFill }

    private func column(stacked: Bool, label: String, value: String, status: String, note: String? = nil,
                        progress: Double?, tint: Color, lowConfidence: Bool,
                        accessibility: String, hint: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ScoreDial(stacked: stacked, label: label, value: value, status: status, note: note,
                      progress: progress, tint: tint, lowConfidence: lowConfidence)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibility)
        .accessibilityHint(hint)
        .accessibilityAddTraits(.isButton)
    }
}

/// One score: a dial with its value inside, then the label and a status line. Side by side at
/// accessibility text sizes (a 64 pt dial with the words beside it), else centred in a column.
private struct ScoreDial: View {
    let stacked: Bool
    let label: String
    let value: String
    let status: String
    /// One more line under the status (the Strain dial's suggested range), or nil.
    var note: String? = nil
    let progress: Double?
    let tint: Color
    let lowConfidence: Bool

    @ScaledMetric(relativeTo: .title) private var ringSize: CGFloat = 92

    private var isMissing: Bool { value == TodayScoresCopy.missing }

    var body: some View {
        if stacked {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 14) {
                    dial(size: 64)
                    VStack(alignment: .leading, spacing: 4) {
                        labelText
                        Text(status).font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                // The card's full width, not the column beside the dial: a long word ("yesterday's",
                // "endgültige") would break mid-word there.
                if let note {
                    Text(note).font(.callout.weight(.medium)).foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        } else {
            VStack(spacing: 0) {
                dial(size: ringSize)
                labelText.padding(.top, 9)
                Text(status)
                    .font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2, reservesSpace: true)
                    .minimumScaleFactor(0.8)
                    .padding(.top, 4)
                if let note {
                    Text(note)
                        .font(.caption.weight(.medium)).foregroundStyle(.primary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var labelText: some View {
        Text(label)
            .font(.caption2.weight(.semibold)).tracking(0.6)
            .foregroundStyle(.secondary)
            .lineLimit(1).minimumScaleFactor(0.7)
    }

    private func dial(size: CGFloat) -> some View {
        ReadinessRing(progress: progress, tint: tint, lowConfidence: lowConfidence,
                      lineWidth: size < 80 ? 7 : 9) {
            Text(value)
                .font(.system(size: size * 0.29, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(isMissing ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary))
                .contentTransition(.numericText())
                .lineLimit(1).minimumScaleFactor(0.6)
                .padding(.horizontal, 2)
        }
        .modifier(DialFrame(size: size, fixed: stacked))
    }
}

/// Side by side the dial is a fixed square, so a long status line beside it can never squeeze it (and
/// truncate its value). In a column it may shrink to the column's width, as a square.
private struct DialFrame: ViewModifier {
    let size: CGFloat
    let fixed: Bool

    func body(content: Content) -> some View {
        if fixed {
            content.frame(width: size, height: size).fixedSize()
        } else {
            content.frame(maxWidth: size, maxHeight: size).aspectRatio(1, contentMode: .fit)
        }
    }
}
