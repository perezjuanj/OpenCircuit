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
    // The interrupted ring workout's readings sentence, whole (#397, decision 101a); the leading space
    // joins it to the sentence before.
    static func recoveredReadingsLost(_ n: Int, bundle: Bundle = .main) -> String {
        CountText.format(NSLocalizedString(" Its %lld heart-rate readings were lost with the app, so only the time can be saved.", bundle: bundle, comment: "Interrupted ring workout; leading space joins the previous sentence"), n)
    }
    static func recoveredReadingsLostWithCalories(_ n: Int, bundle: Bundle = .main) -> String {
        CountText.format(NSLocalizedString(" Its %lld heart-rate readings were lost with the app, so only the time and an estimated calorie total can be saved.", bundle: bundle, comment: "Interrupted ring workout; leading space joins the previous sentence"), n)
    }
    static func naps(_ n: Int) -> String {
        CountText.format(NSLocalizedString(", %lld naps", comment: "Health import summary suffix"), n)
    }
    static func restlessPeriods(_ n: Int) -> String {
        CountText.format(NSLocalizedString("%lld restless periods", comment: "Sleep movement summary"), n)
    }
    static func moreNightsToLearn(_ n: Int) -> String {
        CountText.format(NSLocalizedString("Learning your normal — %lld more nights", comment: "Headache signals status"), n)
    }
    // Whole sentence (#397, decision 101a).
    static func healthReadingsRemoved(_ n: Int, bundle: Bundle = .main) -> String {
        CountText.format(NSLocalizedString("The workout was deleted, but Apple Health also removed %lld heart-rate or step readings saved with it, and they couldn't be saved back. They are still in OpenCircuit.", bundle: bundle, comment: "Workout deletion: readings Apple Health removed"), n)
    }
    static func minutes(_ n: Int) -> String {
        CountText.format(NSLocalizedString("%lld minutes", comment: "Spoken duration"), n)
    }
    static func hours(_ n: Int) -> String {
        CountText.format(NSLocalizedString("%lld hours", comment: "Spoken duration"), n)
    }
    static func timesBuzzed(_ n: Int) -> String {
        CountText.format(NSLocalizedString("%lld times buzzed", comment: "Ring alarm result; English one: 'once', other: '%lld times'"), n)
    }
    static func smartWakeSamples(_ n: Int) -> String {
        CountText.format(NSLocalizedString("%lld samples", comment: "Smart wake sensor sample count"), n)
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
    // Whole sentences that start with the count (#397, decision 101a). They used to be a count
    // fragment ("%lld mornings were") with the rest of the sentence appended, so the verb, pronoun and
    // case could not follow the count in Spanish or German. `bundle` is `.main`, or an `.lproj` bundle
    // in the tests that render each language.
    static func headachesFellOnUnscoredDays(_ n: Int, bundle: Bundle = .main) -> String {
        CountText.format(NSLocalizedString("%lld headaches fell on a day OpenCircuit hadn't scored — from before you turned this on, imported from Apple Health, or a night your device wasn't worn or hadn't synced.", bundle: bundle, comment: "Headache signals: logged headaches with no score to pair with"), n)
    }
    static func morningsScoredDuringAHeadache(_ n: Int, bundle: Bundle = .main) -> String {
        CountText.format(NSLocalizedString("%lld mornings were scored while a headache was already under way. Those can't count either way — we didn't predict something that had already started.", bundle: bundle, comment: "Headache signals: excluded mornings"), n)
    }
    static func morningsRestagedAfterScoring(_ n: Int, bundle: Bundle = .main) -> String {
        CountText.format(NSLocalizedString("%lld mornings had their sleep stages recalculated after the score was saved, so the score no longer describes the night that was kept.", bundle: bundle, comment: "Headache signals: excluded mornings"), n)
    }
    static func scoredMorningsTooRecent(_ n: Int, bundle: Bundle = .main) -> String {
        CountText.format(NSLocalizedString("%lld scored mornings are still too recent — the day after them isn't over yet.", bundle: bundle, comment: "Headache signals: excluded mornings"), n)
    }
    static func scoresFromANewerVersion(_ n: Int, bundle: Bundle = .main) -> String {
        CountText.format(NSLocalizedString("%lld scores were written by a newer version of OpenCircuit and can't be read by this one.", bundle: bundle, comment: "Headache signals: excluded scores"), n)
    }
}
