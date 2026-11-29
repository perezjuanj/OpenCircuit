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
}
