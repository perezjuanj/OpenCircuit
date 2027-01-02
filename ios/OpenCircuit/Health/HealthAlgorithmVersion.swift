import Foundation
import HealthKit

/// The ONE registry of algorithm versions OpenCircuit stamps on the Apple Health samples it DERIVES or
/// ESTIMATES (#466, decision 118). Each sample carries `HKMetadataKeyAlgorithmVersion` (iOS 15+, an
/// `NSNumber` holding an `NSInteger`: "the version of the algorithm used to generate the sample"), so
/// values from different calculation revisions can be told apart and a later migration can find the
/// samples an older revision wrote.
///
/// - Only derived or estimated values carry it. A value the wearable reported (decoded or unit-converted
///   only) and anything the person entered (`HKMetadataKeyWasUserEntered`) never do.
/// - Every existing metadata key stays as it was; the version is added beside them.
/// - Samples already in Health are never rewritten.
///
/// RULE (docs/HEALTHKIT_MAPPING.md, 118f): any change to an algorithm's OUTPUT bumps its number here in
/// the same PR. A refactor that leaves every output identical does not. Numbers only go up; a case is
/// never reused for another algorithm. Every write site is classified in HEALTHKIT_MAPPING.md and pinned
/// by `HealthAlgorithmVersionSourceScanTests`.
enum HealthAlgorithmVersion: CaseIterable {
    /// On-device sleep staging of the ring's nights and naps (`SleepStaging`, `NapDetection`). The
    /// strap's nights are its own staging (decision 13) and carry no version.
    case sleepStaging
    /// The derived daily resting heart rate (`RestingHR`: sleep mean, then the low-activity floor).
    /// A day the strap reported its own value for (decision 92) carries none.
    case restingHeartRate
    /// Hourly basal energy: the profile's BMR, nudged by the day's resting heart rate.
    case basalEnergy
    /// The daily active-energy estimate (elevated-heart-rate minutes, Keytel; steps × distance).
    case activeEnergy
    /// A workout's active energy estimated by OpenCircuit (heart rate or distance). The strap's own
    /// kcal on a workout the strap detected is the strap's and carries none.
    case workoutActiveEnergy
    /// The daily walking and running distance: steps × a per-step constant (`DistanceEstimate`).
    case distanceEstimate
    /// An indoor run or walk's distance from its steps (#339). A distance the person typed carries none.
    case indoorWorkoutDistance
    /// An indoor run's per-minute running speed and stride length (decision 84f).
    case indoorRunSpeedAndStride
    /// An outdoor workout's distance from the phone's GPS track: filtered fixes, fitted to the total
    /// and cut into about 15-second samples (#365, `WorkoutSplits`).
    case workoutGPSDistance
    /// The VO₂ max estimate (ACSM running equation + Swain %HRR, docs/TRAINING_METRICS.md).
    /// 2: a max HR typed in Heart Rate Zones replaces Tanaka's age formula (decision 137).
    case vo2Max
    /// Cardio Recovery: the one-minute heart-rate drop after a workout (decision 82).
    case cardioRecovery
    /// The blood-pressure estimate from the ring's PPG calibration.
    case bloodPressure

    /// The version of each algorithm. Starts at 1; bump it when the algorithm's output changes.
    var version: Int {
        switch self {
        case .sleepStaging: return 1
        case .restingHeartRate: return 1
        case .basalEnergy: return 1
        case .activeEnergy: return 1
        case .workoutActiveEnergy: return 1
        case .distanceEstimate: return 1
        case .indoorWorkoutDistance: return 1
        case .indoorRunSpeedAndStride: return 1
        case .workoutGPSDistance: return 1
        case .vo2Max: return 2
        case .cardioRecovery: return 1
        case .bloodPressure: return 1
        }
    }

    /// The metadata value: an `NSNumber` holding an `NSInteger`, the type HealthKit documents.
    var metadataValue: NSNumber { NSNumber(value: version) }

    /// `base` with this algorithm's version added. Every key already in `base` is kept as it is.
    func tagging(_ base: [String: Any]? = nil) -> [String: Any] {
        var metadata = base ?? [:]
        metadata[HKMetadataKeyAlgorithmVersion] = metadataValue
        return metadata
    }

    /// `base` tagged with `algorithm`, or `base` exactly as it was (nil stays nil) when there is no
    /// algorithm: a reported or entered value is written byte-for-byte as before.
    static func tagging(_ base: [String: Any]?, with algorithm: HealthAlgorithmVersion?) -> [String: Any]? {
        guard let algorithm else { return base }
        return algorithm.tagging(base)
    }

    /// The distance an indoor run or walk writes to its workout (#339, decision 84f, 84j): one the
    /// person typed from the treadmill is user-entered and carries no version; the step estimate does.
    static func indoorDistanceMetadata(typed: Bool) -> [String: Any] {
        typed
            ? [HKMetadataKeyWasUserEntered: true]
            : HealthAlgorithmVersion.indoorWorkoutDistance.tagging([HKMetadataKeyWasUserEntered: false,
                                                                    IndoorRunMetadata.estimatedKey: true])
    }
}
