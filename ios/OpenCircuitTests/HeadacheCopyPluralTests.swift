import XCTest
@testable import OpenCircuit
import OpenCircuitKit

/// #397 step 2 (100a): the headache-signal counts that were a hand-rolled `n == 1 ? singular : plural`
/// are catalog plurals now. English reads exactly as master did ("1 headache", "2 mornings were",
/// "1234 days", never "1,234").
///
/// Pinned to English (decision 101c, #414 review N3): the plurals are read from the app's `en.lproj`
/// whatever language the test host runs in, so the suite passes under `-testLanguage de` and `es` too.
final class HeadacheCopyPluralTests: XCTestCase {
    private var english: Bundle {
        get throws {
            let path = try XCTUnwrap(Bundle.main.path(forResource: "en", ofType: "lproj"))
            return try XCTUnwrap(Bundle(path: path))
        }
    }

    private func check(_ f: (Int) -> String, one: String, two: String, many: String,
                       file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(f(1), one, file: file, line: line)
        XCTAssertEqual(f(2), two, file: file, line: line)
        XCTAssertEqual(f(1234), many, file: file, line: line)
    }

    func testTheHeadacheCountsKeepMastersEnglish() throws {
        let en = try english
        check({ PluralCopy.headaches($0, bundle: en) }, one: "1 headache", two: "2 headaches", many: "1234 headaches")
        check({ PluralCopy.mornings($0, bundle: en) }, one: "1 morning", two: "2 mornings", many: "1234 mornings")
        check({ PluralCopy.days($0, bundle: en) }, one: "1 day", two: "2 days", many: "1234 days")
    }

    /// The exclusion lines are whole sentences now (#397, decision 101a); the English is what the old
    /// count fragment plus the rest of the sentence printed.
    func testTheExclusionSentencesKeepMastersEnglish() throws {
        let en = try english
        check({ PluralCopy.headachesFellOnUnscoredDays($0, bundle: en) },
              one: "1 headache fell on a day OpenCircuit hadn't scored — from before you turned this on, imported from Apple Health, or a night your device wasn't worn or hadn't synced.",
              two: "2 headaches fell on a day OpenCircuit hadn't scored — from before you turned this on, imported from Apple Health, or a night your device wasn't worn or hadn't synced.",
              many: "1234 headaches fell on a day OpenCircuit hadn't scored — from before you turned this on, imported from Apple Health, or a night your device wasn't worn or hadn't synced.")
        check({ PluralCopy.morningsScoredDuringAHeadache($0, bundle: en) },
              one: "1 morning was scored while a headache was already under way. Those can't count either way — we didn't predict something that had already started.",
              two: "2 mornings were scored while a headache was already under way. Those can't count either way — we didn't predict something that had already started.",
              many: "1234 mornings were scored while a headache was already under way. Those can't count either way — we didn't predict something that had already started.")
        check({ PluralCopy.morningsRestagedAfterScoring($0, bundle: en) },
              one: "1 morning had their sleep stages recalculated after the score was saved, so the score no longer describes the night that was kept.",
              two: "2 mornings had their sleep stages recalculated after the score was saved, so the score no longer describes the night that was kept.",
              many: "1234 mornings had their sleep stages recalculated after the score was saved, so the score no longer describes the night that was kept.")
        check({ PluralCopy.scoredMorningsTooRecent($0, bundle: en) },
              one: "1 scored morning is still too recent — the day after them isn't over yet.",
              two: "2 scored mornings are still too recent — the day after them isn't over yet.",
              many: "1234 scored mornings are still too recent — the day after them isn't over yet.")
        check({ PluralCopy.scoresFromANewerVersion($0, bundle: en) },
              one: "1 score was written by a newer version of OpenCircuit and can't be read by this one.",
              two: "2 scores were written by a newer version of OpenCircuit and can't be read by this one.",
              many: "1234 scores were written by a newer version of OpenCircuit and can't be read by this one.")
    }

    /// These two read the host's own language, so they assert English only on an English host.
    func testTheProfileListAndTheQuickLogPhrasesKeepMastersEnglish() throws {
        try XCTSkipUnless(Bundle.main.preferredLocalizations.first == "en", "English copy, asserted on an English host")
        XCTAssertEqual(CaloriesReferenceLine.list(["age", "weight", "sex"]), "age, weight and sex")
        XCTAssertEqual(HeadacheSeverityChoice.severe.spokenHeadache, "severe headache")
        XCTAssertEqual(HeadacheSeverityChoice.mild.spokenAdjective, "mild")
    }
}
