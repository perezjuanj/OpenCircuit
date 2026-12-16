import SwiftUI
import UIKit
import ImageIO
import XCTest
import OpenCircuitKit
@testable import OpenCircuit

/// Round b of decision 116 (116f): no word breaks mid-word, the VIEW draws only what 116b allows, the shared
/// PNG follows the content, and the asset and size assertions use literals.
@MainActor
final class ShareCardRoundBTests: XCTestCase {

    private let languages = ["en", "de", "es", "fr", "it", "pt-BR"]

    // MARK: Catalog lookup (the same bundles `ShareCardLayoutTests` reads)

    private func localized(_ key: String, _ lang: String) -> String {
        var bundles = [Bundle.main]
        if let url = Bundle.main.resourceURL,
           let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) {
            bundles += names.filter { $0.hasSuffix(".bundle") }.compactMap { Bundle(url: url.appendingPathComponent($0)) }
        }
        for b in bundles {
            guard let path = b.path(forResource: lang, ofType: "lproj"), let lb = Bundle(path: path) else { continue }
            let v = lb.localizedString(forKey: key, value: "\u{0}", table: nil)
            if v != "\u{0}" { return v }
        }
        return key
    }

    /// Every dial reason the card can draw, in `lang`.
    private func reasons(_ lang: String) -> [String] {
        let soFar = localized("%@ · so far", lang)
        let bands = ["Light", "Moderate", "High", "All out"].map { String(format: soFar, localized($0, lang)) }
        return ["No night yet", "No score", "No HR yet", "Needs resting HR", "Excellent", "Good", "Needs improvement"]
            .map { localized($0, lang) }
            + [String(format: localized("%@ of %@ min", lang), "9", "10")] + bands
    }

    private func width(_ word: String, size: CGFloat, weight: UIFont.Weight = .regular, kern: CGFloat = 0) -> CGFloat {
        (word as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: size, weight: weight),
                                                 .kern: kern]).width
    }

    private func words(_ s: String) -> [String] {
        s.components(separatedBy: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "·")))
            .filter { !$0.isEmpty }
    }

    // MARK: 116f (2) no mid-word break

    func testEveryWordOfEveryReasonFitsTheColumnOnOneLine() {
        var longest: (String, CGFloat) = ("", 0)
        for lang in languages {
            for reason in reasons(lang) {
                for word in words(reason) {
                    let w = width(word, size: ShareCardMetrics.statusSize)
                    if w > longest.1 { longest = (word, w) }
                    XCTAssertLessThanOrEqual(w, ShareCardMetrics.columnWidth,
                                             "\(lang) '\(word)' (in '\(reason)') is \(w) pt wide at the status size, the column is \(ShareCardMetrics.columnWidth)")
                }
            }
            for label in [localized("SLEEP", lang), localized("RECOVERY", lang), localized("STRAIN", lang)] {
                XCTAssertLessThanOrEqual(width(label, size: ShareCardMetrics.labelSize, weight: .semibold, kern: 1.4),
                                         ShareCardMetrics.columnWidth, "\(lang) label \(label)")
            }
        }
        print("ZZDIAG longest status word:", longest)
    }

    func testTheGermanWordFromTheReviewFits() {
        XCTAssertTrue(reasons("de").contains { $0.contains("Verbesserungswürdig") || $0.contains("Verbesserung") },
                      "the catalog's German tier is no longer the word the review found: \(reasons("de"))")
    }

    // MARK: 116f (3) what the view draws

    /// The `body` of a view a person wrote; nil for SwiftUI's own bodiless primitives (`Optional`, `VStack`, ...).
    private func bodyOfCustomView<V: View>(_ v: V) -> Any? {
        V.Body.self == Never.self ? nil : v.body
    }

    /// Every string a view draws, found by walking its value tree: custom views through `body`, SwiftUI's own
    /// through reflection, and each `Text` through its verbatim storage. (No accessibility service needed.)
    private func drawn(_ view: some View, width: CGFloat) throws -> [String] {
        var out: [String] = []
        func verbatim(_ any: Any) -> String? {
            let m = Mirror(reflecting: any)
            if m.displayStyle == .enum, m.children.first?.label == "verbatim" { return m.children.first?.value as? String }
            // A literal `Text("...")` keeps its `LocalizedStringKey`, whose `key` is the text.
            if let key = m.children.first(where: { $0.label == "key" })?.value as? String { return key }
            for c in m.children { if let s = verbatim(c.value) { return s } }
            return nil
        }
        func walk(_ any: Any, _ depth: Int = 0) {
            // Values only: reference types (colours, environments, key paths) are not part of what is drawn
            // and can loop back on themselves.
            guard depth < 60, Mirror(reflecting: any).displayStyle != .class else { return }
            if let text = any as? Text { out.append(verbatim(text) ?? "<unreadable Text>"); return }
            if let v = any as? any View, let inner = bodyOfCustomView(v) {
                walk(inner, depth + 1)
                return
            }
            for c in Mirror(reflecting: any).children { walk(c.value, depth + 1) }
        }
        walk(view)
        return out
    }

    private func sampleContent(missing: Bool) -> ShareCardContent {
        let d = Date(timeIntervalSince1970: 1_770_000_000)
        func dial(_ l: String, _ v: String?, _ s: String) -> ShareCardContent.Dial {
            .init(label: l, value: v, status: s, fill: v == nil ? nil : 0.5, tint: Theme.sleep, dashed: false)
        }
        _ = d
        return ShareCardContent(dateText: "Tuesday, March 10, 2026",
                                sleep: dial("SLEEP", missing ? nil : "84", missing ? "No night yet" : ""),
                                recovery: dial("RECOVERY", missing ? nil : "77", missing ? "No night yet" : "Good"),
                                strain: dial("STRAIN", missing ? nil : "9.5", missing ? "No HR yet" : "Moderate · so far"))
    }

    func testAMissingDialIsDrawnAsADashAndNeverAZero() throws {
        let c = sampleContent(missing: true)
        for layout in ShareCardLayout.allCases {
            let texts = try drawn(ShareCardBody(content: c, layout: layout), width: layout.pixelSize.width)
            XCTAssertEqual(texts.filter { $0 == TodayScoresCopy.missing }.count, 3, "\(layout): \(texts)")
            XCTAssertFalse(texts.contains("0"), "\(layout) draws a 0: \(texts)")
        }
    }

    func testTheBodyDrawsNothingBeyondTheDecisionsContent() throws {
        for missing in [true, false] {
            let c = sampleContent(missing: missing)
            let expected = ([ShareCardContent.appName, c.dateText, ShareCardContent.footer]
                + c.dials.flatMap { [$0.label, $0.value ?? TodayScoresCopy.missing, $0.status] }
            ).filter { !$0.isEmpty }.sorted()
            for layout in ShareCardLayout.allCases {
                // An empty status line draws an empty Text, which shows nothing.
                let texts = try drawn(ShareCardBody(content: c, layout: layout), width: layout.pixelSize.width)
                    .filter { !$0.isEmpty }
                XCTAssertFalse(texts.isEmpty, "the walk found no text; the test could not see an extra line")
                XCTAssertEqual(texts.sorted(), expected, "\(layout) missing=\(missing): drew \(texts)")
            }
        }
    }

    // MARK: 116f (4) the shared PNG is the previewed picture

    private struct Host: View {
        @State var scores: TodayScores
        let onRendered: (ShareCardImage) -> Void
        let swap: (@escaping (TodayScores) -> Void) -> Void
        var body: some View {
            ShareCardSheet(scores: scores, date: Date(timeIntervalSince1970: 1_770_000_000), onRendered: onRendered)
                .onAppear { swap { scores = $0 } }
        }
    }

    func testAContentChangeWhileTheSheetIsUpRerendersTheSharedPNG() async throws {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
        let noon = cal.date(from: DateComponents(year: 2026, month: 3, day: 10, hour: 12))!
        func scores(_ s: Int) -> TodayScores {
            let wake = cal.startOfDay(for: noon).addingTimeInterval(6.5 * 3600)
            let n = TodayScores.Night(nightKey: cal.startOfDay(for: wake), inBedStart: wake.addingTimeInterval(-27_000),
                                      inBedEnd: wake, sleepScore: s, stressScore: 0, asleepMin: 430)
            return TodayScores.build(night: n, strain: nil, trendsLoaded: true, now: noon, calendar: cal)
        }
        var rendered: [ShareCardImage] = []
        var swapScores: ((TodayScores) -> Void)?
        let host = UIHostingController(rootView: Host(scores: scores(81), onRendered: { rendered.append($0) },
                                                      swap: { swapScores = $0 }))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        func waitFor(_ n: Int) async {
            for _ in 0..<100 where rendered.count < n { try? await Task.sleep(for: .milliseconds(100)) }
        }
        await waitFor(1)
        XCTAssertGreaterThanOrEqual(rendered.count, 1, "the sheet never rendered")
        let first = try XCTUnwrap(rendered.last)
        let before = rendered.count
        swapScores?(scores(42))
        await waitFor(before + 1)
        XCTAssertGreaterThan(rendered.count, before, "a content change did not re-render the shared picture")
        let second = try XCTUnwrap(rendered.last)
        XCTAssertNotEqual(first.png, second.png)
        // And what it renders is the new state's picture, not a stale one.
        let expected = try XCTUnwrap(ShareCardImage.render(
            ShareCardContent.make(scores(42), date: Date(timeIntervalSince1970: 1_770_000_000)),
            layout: .portrait, colorScheme: host.traitCollection.userInterfaceStyle == .dark ? .dark : .light))
        XCTAssertEqual(second.png, expected.png)
        window.isHidden = true
    }

    // MARK: 116f (5) nits

    func testPNGDimensionsAreTheLiteralsOfDecision116a() throws {
        let c = sampleContent(missing: false)
        let literal: [ShareCardLayout: (Int, Int)] = [.portrait: (1080, 1350), .square: (1080, 1080), .story: (1080, 1920)]
        for layout in ShareCardLayout.allCases {
            let image = try XCTUnwrap(ShareCardImage.render(c, layout: layout, colorScheme: .light))
            let src = try XCTUnwrap(CGImageSourceCreateWithData(image.png as CFData, nil))
            let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
            XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, literal[layout]?.0, "\(layout)")
            XCTAssertEqual(props[kCGImagePropertyPixelHeight] as? Int, literal[layout]?.1, "\(layout)")
        }
    }

    func testTheShareImagesetHasTheStandardTopLevelKeys() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("OpenCircuit/Assets.xcassets/Keyline")
        func keys(_ name: String) throws -> Set<String> {
            let data = try Data(contentsOf: root.appendingPathComponent("\(name).imageset/Contents.json"))
            return Set(try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any]).keys)
        }
        XCTAssertEqual(try keys("share"), ["images", "info", "properties"])
        XCTAssertEqual(try keys("share"), try keys("info"))
    }
}
