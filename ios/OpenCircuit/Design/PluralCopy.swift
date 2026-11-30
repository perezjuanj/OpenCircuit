import Foundation
import OpenCircuitKit

/// Every count-with-a-plural phrase the app shows (#397). Each one is a catalog plural (`one`/`other`
/// in Localizable.xcstrings, written by `ios/scripts/l10n_plurals.py`) filled through `CountText`, so
/// English reads exactly as before: "1 night", "2 nights", "1234 nights" (never "1,234").
enum PluralCopy {
    static func restagedNights(_ n: Int) -> String {
        CountText.format(NSLocalizedString(" Re-staged %lld nights.", comment: "Device Info repair result; leading space joins the previous sentence"), n)
    }
    static func sessionsReadyToExport(_ n: Int) -> String {
        CountText.format(NSLocalizedString("%lld sessions ready to export.", comment: "Export screen"), n)
    }
    static func workoutsWithoutHeartRate(_ n: Int) -> String {
        CountText.format(NSLocalizedString(" · %lld workouts without heart rate not counted", comment: "Training load trend line suffix"), n)
    }
    static func recoveredReadingsLost(_ n: Int) -> String {
        CountText.format(NSLocalizedString(" Its %lld heart-rate readings were lost with the app, so only the time", comment: "Interrupted ring workout; sentence continues"), n)
    }
    static func naps(_ n: Int) -> String {
        CountText.format(NSLocalizedString(", %lld naps", comment: "Health import summary suffix"), n)
    }
    static func restlessPeriods(_ n: Int) -> String {
        CountText.format(NSLocalizedString("%lld restless periods", comment: "Sleep movement summary"), n)
    }
    static func timesPaused(_ n: Int) -> String {
        CountText.format(NSLocalizedString("%lld times paused", comment: "Strap workout: how many times it was paused; English one: '%lld time', other: '%lld times'"), n)
    }
    static func moreNightsToLearn(_ n: Int) -> String {
        CountText.format(NSLocalizedString("Learning your normal — %lld more nights", comment: "Headache signals status"), n)
    }
    static func healthReadingsRemoved(_ n: Int) -> String {
        CountText.format(NSLocalizedString("%lld heart-rate or step readings", comment: "Workout deletion: readings Apple Health removed"), n)
    }
    static func heartRateReadings(_ n: Int) -> String {
        CountText.format(NSLocalizedString("%lld heart-rate readings", comment: "Recovered strap workout"), n)
    }
    static func minutes(_ n: Int) -> String {
        CountText.format(NSLocalizedString("%lld minutes", comment: "Spoken duration"), n)
    }
    static func hours(_ n: Int) -> String {
        CountText.format(NSLocalizedString("%lld hours", comment: "Spoken duration"), n)
    }
    static func sleepSessions(_ n: Int) -> String {
        CountText.format(NSLocalizedString("%lld sleep sessions", comment: "Export Shortcut dialog"), n)
    }
    static func timesBuzzed(_ n: Int) -> String {
        CountText.format(NSLocalizedString("%lld times buzzed", comment: "Ring alarm result; English one: 'once', other: '%lld times'"), n)
    }
    // Headache signals (#183), counts inside a sentence. Before #397 step 2 these were a hand-rolled
    // `n == 1 ? singular : plural` in HeadacheMonitorCopy.
    static func headaches(_ n: Int, bundle: Bundle = .main) -> String {
        CountText.format(NSLocalizedString("%lld headaches", bundle: bundle, comment: "Headache signals: a count inside a sentence"), n)
    }
    static func mornings(_ n: Int, bundle: Bundle = .main) -> String {
        CountText.format(NSLocalizedString("%lld mornings", bundle: bundle, comment: "Headache signals: a count inside a sentence"), n)
    }
    static func days(_ n: Int, bundle: Bundle = .main) -> String {
        CountText.format(NSLocalizedString("%lld days", bundle: bundle, comment: "Headache signals: a count inside a sentence"), n)
    }
    static func morningsWere(_ n: Int, bundle: Bundle = .main) -> String {
        CountText.format(NSLocalizedString("%lld mornings were", bundle: bundle, comment: "Headache signals: starts a sentence that continues 'scored while a headache was already under way'"), n)
    }
    static func scoredMorningsAre(_ n: Int, bundle: Bundle = .main) -> String {
        CountText.format(NSLocalizedString("%lld scored mornings are", bundle: bundle, comment: "Headache signals: starts a sentence that continues 'still too recent'"), n)
    }
    static func scoresWere(_ n: Int, bundle: Bundle = .main) -> String {
        CountText.format(NSLocalizedString("%lld scores were", bundle: bundle, comment: "Headache signals: starts a sentence that continues 'written by a newer version of OpenCircuit'"), n)
    }
}
