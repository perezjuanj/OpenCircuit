import SwiftUI
import UIKit
import XCTest
import OpenCircuitKit
@testable import OpenCircuit

/// Decision 116c: the image is a fixed layout, and its text never truncates in any shipped language.
/// The longest catalog value for every line the card can draw is laid out in every layout, and each dial's
/// reason line must show every line its text needs.
@MainActor
final class ShareCardLayoutTests: XCTestCase {

    private let languages = ["en", "de", "es", "fr", "it", "pt-BR"]

    /// The catalog value of `key` in `lang`, from the app's bundle or the Kit's resource bundle.
    private func localized(_ key: String, _ lang: String) -> String {
        var bundles = [Bundle.main]
        if let url = Bundle.main.resourceURL,
           let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) {
            bundles += names.filter { $0.hasSuffix(".bundle") }.compactMap { Bundle(url: url.appendingPathComponent($0)) }
        }
        for b in bundles {
            guard let path = b.path(forResource: lang == "en" ? "en" : lang, ofType: "lproj"), let lb = Bundle(path: path) else { continue }
            let v = lb.localizedString(forKey: key, value: "\u{0}", table: nil)
            if v != "\u{0}" { return v }
        }
        return key
    }

    /// Every reason line the dials can carry, per language.
    private func reasons(_ lang: String) -> (sleep: [String], recovery: [String], strain: [String]) {
        let noNight = localized("No night yet", lang), noScore = localized("No score", lang)
        let bands = ["Light", "Moderate", "High", "All out"].map { localized($0, lang) }
        let soFar = localized("%@ · so far", lang)
        let minutes = localized("%@ of %@ min", lang)
        return ([noNight, noScore],
                [noNight, noScore] + ["Excellent", "Good", "Needs improvement"].map { localized($0, lang) },
                [localized("No HR yet", lang), localized("Needs resting HR", lang),
                 String(format: minutes, "9", "10")] + bands.map { String(format: soFar, $0) })
    }

    private func dial(_ label: String, _ status: String) -> ShareCardContent.Dial {
        .init(label: label, value: "88", status: status, fill: 0.88, tint: Theme.sleep, dashed: false)
    }

    /// The longest of each dial's lines in `lang`, as a content the card could be handed.
    private func longest(_ lang: String) -> ShareCardContent {
        let r = reasons(lang)
        func pick(_ l: [String]) -> String { l.max { $0.count < $1.count } ?? "" }
        return ShareCardContent(dateText: "Wednesday, September 30, 2026",
                                sleep: dial(localized("SLEEP", lang), pick(r.sleep)),
                                recovery: dial(localized("RECOVERY", lang), pick(r.recovery)),
                                strain: dial(localized("STRAIN", lang), pick(r.strain)))
    }

    private func fitSize(_ view: some View, width: CGFloat) -> CGSize {
        let host = UIHostingController(rootView: view)
        return host.sizeThatFits(in: CGSize(width: width, height: 100_000))
    }

    /// Lines of text `s` needs at `size` in `width`, by TextKit, independent of SwiftUI.
    private func linesNeeded(_ s: String, size: CGFloat, width: CGFloat) -> Int {
        let font = UIFont.systemFont(ofSize: size)
        let rect = (s as NSString).boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                                options: [.usesLineFragmentOrigin, .usesFontLeading],
                                                attributes: [.font: font], context: nil)
        return Int((rect.height / font.lineHeight).rounded())
    }

    func testEveryReasonLineShowsAllItsLinesInEveryLanguage() {
        var sawWrap = false
        for lang in languages {
            let r = reasons(lang)
            for text in r.sleep + r.recovery + r.strain {
                for (size, width) in [(ShareCardMetrics.statusSize, ShareCardMetrics.columnWidth),
                                      (ShareCardMetrics.stackedStatusSize, 560)] {
                    let needed = linesNeeded(text, size: size, width: width)
                    let h = fitSize(ShareCardStatusText(text: text, size: size), width: width).height
                    let lineH = UIFont.systemFont(ofSize: size).lineHeight
                    if needed > 1 { sawWrap = true }
                    XCTAssertGreaterThanOrEqual(h, lineH * CGFloat(needed) - 2,
                                                "\(lang) '\(text)' at \(size) pt truncates: \(h) pt tall, \(needed) lines needed")
                }
            }
        }
        XCTAssertTrue(sawWrap, "no catalog line wraps at the column width, so this test could not see a truncation")
    }

    func testTheLongestLinesFitTheCanvasInEveryLayoutAndLanguage() {
        for lang in languages {
            let content = longest(lang)
            for layout in ShareCardLayout.allCases {
                // Spacers shrink to their minimum under an ideal-height proposal: the content's least height.
                let body = ShareCardBody(content: content, layout: layout).fixedSize(horizontal: false, vertical: true)
                let h = fitSize(body, width: layout.pixelSize.width).height
                XCTAssertLessThanOrEqual(h, layout.pixelSize.height, "\(lang) \(layout): content is \(h) pt, canvas \(layout.pixelSize.height)")
            }
        }
    }
}
