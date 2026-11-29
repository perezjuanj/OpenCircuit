import XCTest
@testable import OpenCircuit
import OpenCircuitKit

/// #397 step 2 (100a): the headache-signal counts that were a hand-rolled `n == 1 ? singular : plural`
/// are catalog plurals now. English reads exactly as master did ("1 headache", "2 mornings were",
/// "1234 days", never "1,234").
final class HeadacheCopyPluralTests: XCTestCase {
    private func check(_ f: (Int) -> String, one: String, two: String, many: String,
                       file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(f(1), one, file: file, line: line)
        XCTAssertEqual(f(2), two, file: file, line: line)
        XCTAssertEqual(f(1234), many, file: file, line: line)
    }

    func testTheHeadacheCountsKeepMastersEnglish() {
        check(PluralCopy.headaches, one: "1 headache", two: "2 headaches", many: "1234 headaches")
        check(PluralCopy.mornings, one: "1 morning", two: "2 mornings", many: "1234 mornings")
        check(PluralCopy.days, one: "1 day", two: "2 days", many: "1234 days")
        check(PluralCopy.morningsWere, one: "1 morning was", two: "2 mornings were", many: "1234 mornings were")
        check(PluralCopy.scoredMorningsAre, one: "1 scored morning is", two: "2 scored mornings are",
              many: "1234 scored mornings are")
        check(PluralCopy.scoresWere, one: "1 score was", two: "2 scores were", many: "1234 scores were")
    }

    func testTheProfileListAndTheQuickLogPhrasesKeepMastersEnglish() {
        XCTAssertEqual(CaloriesReferenceLine.list(["age", "weight", "sex"]), "age, weight and sex")
        XCTAssertEqual(HeadacheSeverityChoice.severe.spokenHeadache, "severe headache")
        XCTAssertEqual(HeadacheSeverityChoice.mild.spokenAdjective, "mild")
    }
}
