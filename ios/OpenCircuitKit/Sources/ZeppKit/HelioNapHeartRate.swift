import Foundation
import OpenCircuitKit

// MARK: - A standalone run of still minutes is a nap only near sleeping heart rate (decision 127, #497)

/// Decision 127 (#497): the strap marks lying or sitting still as kind-sleep minutes (`0x78`,
/// ZEPP_PROTOCOL.md §6.5) whether or not the wearer sleeps, and an activity sleep block that stands
/// alone (decision 76a) was stored as a nap on that alone (decision 76), so quiet evenings reached Apple
/// Health as sleep. Asleep, heart rate falls toward the night's level; resting awake it stays above it.
///
/// This judges ONE nap candidate made of activity blocks alone (no `0x48` session in it, 127a), after
/// every other nap rule has passed: its level (127b) against the strap's recent sleeping level (127c).
/// More than `marginBPM` above is no nap (127d). Missing evidence changes nothing (127e): too few
/// readings, or too few nights, keep the candidate exactly as before.
///
/// Pure: the caller (`LocalStore`) gathers the inputs, the candidate's minutes from the sync and each
/// night's stored heart rate, already the strap's own (device id and ownership).
public enum HelioNapHeartRate {

    // MARK: 127's constants

    /// 127d, 129a: a candidate whose level is more than this many bpm above the sleeping level is no nap;
    /// exactly this many above still is.
    ///
    /// PROVISIONAL: from ONE wearer's data (#497, 36 naps with a watch worn, each measured as this rule
    /// measures it and rounded to 0.5 bpm). The two naps the watch confirmed were 6 and 12 above, so the
    /// first cutoff, 5, dropped both. 12.5 keeps both whatever the rounding, and still drops 13 of the
    /// other 34. The two groups overlap, so no cutoff separates them: the looser one is chosen because a
    /// real nap that is dropped is lost. Deliberately NOT `HelioInBedLeadIn.heartRateMarginBPM` (15):
    /// that one bounds lying in bed awake before a night, a different question.
    public static let marginBPM: Double = 12.5

    /// 127b: the candidate's level needs a reading in at least this share of its kind-sleep minutes.
    public static let minReadingShare: Double = 0.5

    /// 127c: the sleeping level needs at least this many nights with a usable level.
    public static let minNights = 3

    /// 127c: the nights read are the strap's nights stored within this long before the candidate.
    public static let nightLookBack: TimeInterval = 14 * 86_400

    /// The stages that are sleep in a night's hypnogram: never `.inBed` (the envelope, a lead-in's
    /// span) or `.awake` (a lead-in, decision 74's awake fill, the strap's own awake stage).
    public static let asleepStages: Set<SleepStage> = [.asleepCore, .asleepDeep, .asleepREM]

    /// What 127 made of one candidate.
    public enum Verdict: Equatable, Sendable {
        /// Level at most `marginBPM` above the sleeping level: still a nap.
        case nearSleepingLevel
        /// 127d: more than `marginBPM` above: no nap, not stored.
        case aboveSleepingLevel
        /// 127e: a reading in fewer than `minReadingShare` of its kind-sleep minutes: not judged.
        case tooFewReadings
        /// 127e: fewer than `minNights` nights with a usable level: not judged.
        case tooFewNights

        /// Whether the candidate is stored as before. Only `aboveSleepingLevel` keeps it out.
        public var keepsNap: Bool { self != .aboveSleepingLevel }
    }

    // MARK: 127b: the candidate's level

    /// 127b: one entry per kind-sleep minute of `nap` (its bpm, or nil for no reading), oldest first.
    /// The candidate's own kind-sleep minutes are the `minutes` of kind sleep inside its asleep
    /// segments; for an activity block those are exactly the minutes it was built from (73b). A minute
    /// delivered twice counts once, with its reading when either copy has one.
    public static func napMinuteReadings(_ nap: HelioSleepSelection.Night, minutes: [ZeppActivityMinute]) -> [Int?] {
        let spans = asleepSpans(of: nap.segments)
        var byTime: [Date: Int?] = [:]
        for minute in minutes where minute.kind == ZeppActivityMinute.kindSleep
            && spans.contains(where: { $0.start <= minute.time && minute.time < $0.end }) {
            if let kept = byTime[minute.time], kept != nil { continue }
            byTime[minute.time] = minute.heartRate
        }
        return byTime.keys.sorted().map { byTime[$0] ?? nil }
    }

    /// 127b: the median of the readings, or nil when fewer than `minReadingShare` of the minutes have
    /// one (or there are none).
    public static func napLevel(_ readings: [Int?]) -> Double? {
        let values = readings.compactMap { $0 }.map(Double.init)
        guard !readings.isEmpty, Double(values.count) >= minReadingShare * Double(readings.count) else { return nil }
        return HelioInBedLeadIn.median(values)
    }

    // MARK: 127c: the sleeping level

    /// 127c: one night's level: the median of `heartRate` (the strap's own stored samples, any span of
    /// the night) inside the night's asleep segments (`asleepStages`), never its lead-in or awake time.
    /// nil when no sample lies in them.
    public static func nightLevel(segments: [SleepSegment], heartRate: [HelioInBedLeadIn.HeartRateMinute]) -> Double? {
        let spans = asleepSpans(of: segments)
        return HelioInBedLeadIn.median(heartRate.filter { sample in
            spans.contains { $0.start <= sample.time && sample.time < $0.end }
        }.map(\.bpm))
    }

    /// 127c: the median of the nights' usable levels, or nil when fewer than `minNights` are usable.
    public static func sleepingLevel(nightLevels: [Double?]) -> Double? {
        let usable = nightLevels.compactMap { $0 }
        guard usable.count >= minNights else { return nil }
        return HelioInBedLeadIn.median(usable)
    }

    // MARK: 127d/127e: the rule

    /// 127d/127e: the verdict on a candidate with `napReadings` (`napMinuteReadings`) against the
    /// `nightLevels` (`nightLevel`, one per night). `marginBPM` is a parameter only so the margin's cost
    /// can be tabled; production uses the constant.
    public static func verdict(napReadings: [Int?], nightLevels: [Double?], marginBPM: Double = marginBPM) -> Verdict {
        guard let napLevel = napLevel(napReadings) else { return .tooFewReadings }
        guard let sleeping = sleepingLevel(nightLevels: nightLevels) else { return .tooFewNights }
        return napLevel - sleeping > marginBPM ? .aboveSleepingLevel : .nearSleepingLevel
    }

    /// The spans of `segments` in `asleepStages`.
    static func asleepSpans(of segments: [SleepSegment]) -> [DateInterval] {
        segments.filter { asleepStages.contains($0.stage) && $0.end > $0.start }
            .map { DateInterval(start: $0.start, end: $0.end) }
    }
}
