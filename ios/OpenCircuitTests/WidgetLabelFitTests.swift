import UIKit
import XCTest
@testable import OpenCircuit

/// #397 polish (decision 101b, #414 review S2): the small Scores widget's dial labels fit their column
/// in every widget state, in every shipped language.
///
/// The width is measured, not counted: each label is rendered in the column's own font (9 pt semibold,
/// tracking 0.4) and held to the width of "ERHOLUNG", the widest label the review's shots show whole in
/// the narrowest state (the small widget's "no night yet, strain needs minutes" row, where two-line
/// statuses squeeze the columns; `reports/review-l10n-shots/de-default-widgets.png`). "BELASTUNG",
/// 60.6 pt against 55.6, is the one that truncated there; Spanish "ESFUERZO" (52.5) sat whole in the
/// same strain column. The label's `minimumScaleFactor` is not counted on: it did not save "BELASTUNG".
final class WidgetLabelFitTests: XCTestCase {
    private let keys = ["widgetDial.sleep", "widgetDial.recovery", "widgetDial.strain"]

    private func width(_ s: String) -> CGFloat {
        NSAttributedString(string: s, attributes: [.font: UIFont.systemFont(ofSize: 9, weight: .semibold), .kern: 0.4])
            .size().width
    }

    private func lproj(_ bundle: Bundle, _ lang: String) throws -> Bundle {
        let path = try XCTUnwrap(bundle.path(forResource: lang, ofType: "lproj"), "\(bundle.bundleURL.lastPathComponent) has no \(lang).lproj")
        return try XCTUnwrap(Bundle(path: path))
    }

    private var widget: Bundle {
        get throws {
            let url = try XCTUnwrap(Bundle.main.builtInPlugInsURL?.appendingPathComponent("ScoresWidget.appex"))
            return try XCTUnwrap(Bundle(url: url))
        }
    }

    func testEveryDialLabelFitsTheNarrowestColumn() throws {
        let limit = width("ERHOLUNG")
        XCTAssertGreaterThan(width("BELASTUNG"), limit, "the budget must reject the label that truncated")
        // The shipped widget's catalog and the app's (the in-app widget gallery draws with it).
        for (name, bundle) in [("ScoresWidget", try widget), ("app", Bundle.main)] {
            for lang in CatalogSource.languages {
                let b = try lproj(bundle, lang)
                for key in keys {
                    let label = b.localizedString(forKey: key, value: "\u{1}missing", table: nil)
                    XCTAssertFalse(label.hasPrefix("\u{1}"), "\(name) \(lang) has no \(key)")
                    XCTAssertLessThanOrEqual(width(label), limit, "\(name) \(lang) \(key) \"\(label)\" is wider than the column")
                }
            }
        }
        // English ships as the call site's default value (the widget has no en.lproj): the catalog's.
        let catalog = try CatalogSource.strings("ScoresWidget/Localizable.xcstrings")
        for key in keys {
            let english = CatalogSource.english(try XCTUnwrap(catalog[key], key), key: key, form: "")
            XCTAssertLessThanOrEqual(width(english), limit, "en \(key) \"\(english)\"")
        }
    }

    /// English is the Today card's own words, through the real call on an English host.
    func testTheEnglishLabelsAreTheCardsWords() throws {
        try XCTSkipUnless(Bundle.main.preferredLocalizations.first == "en", "English copy, asserted on an English host")
        XCTAssertEqual(ScoresWidgetDial.Kind.allCases.map(ScoresWidgetDisplay.label), ["SLEEP", "RECOVERY", "STRAIN"])
    }
}
