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

    func testTheSentenceStartCountsKeepMastersEnglish() throws {
        let en = try english
        check({ PluralCopy.morningsWere($0, bundle: en) }, one: "1 morning was", two: "2 mornings were", many: "1234 mornings were")
        check({ PluralCopy.scoredMorningsAre($0, bundle: en) }, one: "1 scored morning is", two: "2 scored mornings are",
              many: "1234 scored mornings are")
        check({ PluralCopy.scoresWere($0, bundle: en) }, one: "1 score was", two: "2 scores were", many: "1234 scores were")
    }

    /// These two read the host's own language, so they assert English only on an English host.
    func testTheProfileListAndTheQuickLogPhrasesKeepMastersEnglish() throws {
        try XCTSkipUnless(Bundle.main.preferredLocalizations.first == "en", "English copy, asserted on an English host")
        XCTAssertEqual(CaloriesReferenceLine.list(["age", "weight", "sex"]), "age, weight and sex")
        XCTAssertEqual(HeadacheSeverityChoice.severe.spokenHeadache, "severe headache")
        XCTAssertEqual(HeadacheSeverityChoice.mild.spokenAdjective, "mild")
    }
}
