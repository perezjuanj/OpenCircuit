// HeartRateRecoveryText.swift — heart rate recovery in words (#337, decision 82d), for the strap
// workout's summary and the workout detail. Pure: an outcome in, sentences out. A value that wasn't
// measured says so, with the reason; nothing is filled in.

import Foundation
import OpenCircuitKit

enum HeartRateRecoveryText {

    /// "1 min -N bpm, 2 min -M bpm", with "not measured" in place of a missing value; "Not measured"
    /// when neither was.
    static func values(_ outcome: HeartRateRecovery.Outcome) -> String {
        if outcome.oneMinute.drop == nil, outcome.twoMinutes.drop == nil { return String(localized: "Not measured") }
        return String(localized: "1 min \(oneMinuteValue(outcome.oneMinute)), 2 min \(value(outcome.twoMinutes))")
    }

    /// The 1-minute value. One that did not fall (the heart rate rose, or held) says so in words: it is
    /// not a recovery value and is not saved to Apple Health as Cardio Recovery (85b, 85e).
    private static func oneMinuteValue(_ value: HeartRateRecovery.Value) -> String {
        if let drop = value.drop, drop <= 0 { return String(localized: "heart rate rose") }
        return Self.value(value)
    }

    /// The summary's line: "Heart rate recovery: 1 min -N bpm, 2 min -M bpm".
    static func headline(_ outcome: HeartRateRecovery.Outcome) -> String {
        // Decided on the outcome, not on the (localized) words of `values` (#397).
        let neither = outcome.oneMinute.drop == nil && outcome.twoMinutes.drop == nil
        return String(localized: "Heart rate recovery: ") + (neither ? String(localized: "not measured") : values(outcome))
    }

    /// A drop is how far heart rate fell from the peak: "-N bpm". One that rose says "+N bpm".
    private static func value(_ value: HeartRateRecovery.Value) -> String {
        guard let drop = value.drop else { return String(localized: "not measured") }
        return drop > 0 ? String(localized: "-\(String(drop)) bpm") : drop == 0 ? String(localized: "0 bpm") : String(localized: "+\(String(-drop)) bpm")
    }

    /// Why each missing value is missing, in words; empty when both were measured. `closedBy` (the
    /// summary knows it, the detail doesn't) says what ended the recording early.
    static func reasons(_ outcome: HeartRateRecovery.Outcome, closedBy: RecoveryWindowClose? = nil) -> [String] {
        switch outcome.oneMinute {
        case .notMeasured(.noWorkoutHeartRate):
            return [String(localized: "Not measured: no heart rate was recorded during the workout.")]
        case .notMeasured(.peakBelowZoneFour(let peak, let bound)):
            return [String(localized: "Not measured: heart rate peaked at \(String(peak)) bpm, below zone 4 (from \(String(bound)) bpm). Recovery is measured after workouts that reach zone 4.")]
        default:
            break
        }
        var reasons: [String] = []
        if let drop = outcome.oneMinute.drop, drop <= 0 {
            reasons.append(String(localized: "1 min: heart rate rose, so it isn't saved to Apple Health as Cardio Recovery."))
        }
        if case .notMeasured(.noReadingNearMark) = outcome.oneMinute { reasons.append(missing(String(localized: "1 min"), String(localized: "1 minute"), closedBy)) }
        if case .notMeasured(.noReadingNearMark) = outcome.twoMinutes { reasons.append(missing(String(localized: "2 min"), String(localized: "2 minutes"), closedBy)) }
        return reasons
    }

    private static func missing(_ label: String, _ mark: String, _ closedBy: RecoveryWindowClose?) -> String {
        let base = String(localized: "\(label) not measured: no heart-rate reading within 10 seconds of \(mark) after End")
        switch closedBy {
        case .skipped: return base + String(localized: " (recording was skipped).")
        case .linkLost: return base + String(localized: " (the strap disconnected).")
        case .newWorkout: return base + String(localized: " (a new workout started).")
        case .complete, nil: return base + "."
        }
    }
}
