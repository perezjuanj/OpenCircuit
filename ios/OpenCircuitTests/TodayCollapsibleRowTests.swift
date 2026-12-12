import SwiftUI
import UIKit
import XCTest
@testable import OpenCircuit

/// Today keeps its scroll position when a card above the viewport comes or goes (a tester's Today
/// snapped to the top mid-scroll while a sync ran and live heart rate started). Hosted: a `List`
/// shaped like `todayList` (fixed rows of mixed heights, one collapsible row near the top), scrolled
/// down, then the row is shown and hidden. SYNTHETIC rows only.
@MainActor
final class TodayCollapsibleRowTests: XCTestCase {

    /// Drives the collapsible row from outside the hosted view.
    @Observable final class Toggle { var shown = false }

    private struct Harness: View {
        let toggle: Toggle
        /// false: the row is a plain list-level `if`, as Today's cards were before the fix (control).
        let collapsible: Bool

        var body: some View {
            List {
                Group {
                    Text("SATURDAY, DECEMBER 12").frame(maxWidth: .infinity, alignment: .leading)
                    block(height: 300, tag: 0)
                }
                .modifier(TodayRowStyle(minRowHeight: 44))
                if collapsible {
                    TodayCollapsibleRow(isShown: toggle.shown) { block(height: 64, tag: -1) }
                } else if toggle.shown {
                    block(height: 64, tag: -1).modifier(TodayRowStyle(minRowHeight: 44))
                }
                Group {
                    // Mixed heights like Today's cards: a tall tiles grid, short cards, a long card.
                    ForEach(1..<12, id: \.self) { i in
                        block(height: [900, 140, 420, 260, 180, 520, 120, 300, 220, 160, 90][i - 1], tag: i)
                    }
                }
                .modifier(TodayRowStyle(minRowHeight: 44))
            }
            .environment(\.defaultMinListRowHeight, 0)
            .listStyle(.plain)
        }

        private func block(height: CGFloat, tag: Int) -> some View {
            RoundedRectangle(cornerRadius: 12).fill(Color.gray.opacity(0.3))
                .frame(height: height)
                .overlay(Text("row \(tag)"))
        }
    }

    private func pump(_ seconds: TimeInterval = 0.6) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func host(_ view: some View) -> (UIWindow, UIScrollView) {
        let vc = UIHostingController(rootView: AnyView(view))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = vc
        if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene { window.windowScene = scene }
        window.makeKeyAndVisible()
        vc.view.layoutIfNeeded()
        pump(1.0)
        guard let list = Self.scrollView(in: vc.view) else {
            XCTFail("no list scroll view")
            return (window, UIScrollView())
        }
        return (window, list)
    }

    private static func scrollView(in view: UIView) -> UIScrollView? {
        if let s = view as? UIScrollView, s.bounds.width > 200 { return s }
        for sub in view.subviews { if let s = scrollView(in: sub) { return s } }
        return nil
    }

    /// Scroll the way the demo scroller does: a few steps, since a lazy list grows as rows load.
    private func scroll(_ list: UIScrollView, to y: CGFloat) -> CGFloat {
        for _ in 0..<6 {
            let maxY = max(list.contentSize.height - list.bounds.height + list.adjustedContentInset.bottom, 0)
            list.setContentOffset(CGPoint(x: 0, y: min(y, maxY) - list.adjustedContentInset.top), animated: false)
            pump(0.3)
        }
        return offset(list)
    }

    private func offset(_ list: UIScrollView) -> CGFloat { list.contentOffset.y + list.adjustedContentInset.top }

    /// Show then hide the row while scrolled down; returns the offsets after each change.
    private func flip(collapsible: Bool, at y: CGFloat = 1_400) -> (before: CGFloat, shown: CGFloat, hidden: CGFloat) {
        let toggle = Toggle()
        let (window, list) = host(Harness(toggle: toggle, collapsible: collapsible))
        defer { window.isHidden = true }
        let before = scroll(list, to: y)
        toggle.shown = true
        pump()
        let shown = offset(list)
        toggle.shown = false
        pump()
        return (before, shown, offset(list))
    }

    func testShowingAndHidingTheRowAboveKeepsTheScrollPosition() {
        let r = flip(collapsible: true)
        XCTAssertEqual(r.before, 1_400, accuracy: 1, "the list scrolled where asked")
        XCTAssertEqual(r.shown, r.before, accuracy: 1, "showing the card above moved the list")
        XCTAssertEqual(r.hidden, r.before, accuracy: 1, "hiding the card above moved the list")
    }

    /// A hidden row adds no blank space: the list is as tall as one without the row.
    func testAHiddenRowIsZeroPointsTall() {
        let toggle = Toggle()
        let (w1, withRow) = host(Harness(toggle: toggle, collapsible: true))
        _ = scroll(withRow, to: 100_000)
        let tall = withRow.contentSize.height
        w1.isHidden = true
        let (w2, without) = host(Harness(toggle: toggle, collapsible: false))
        _ = scroll(without, to: 100_000)
        let plain = without.contentSize.height
        w2.isHidden = true
        XCTAssertEqual(tall, plain, accuracy: 0.5)
    }

    /// Today's list itself: the cards that come and go are collapsible rows, never a list-level `if`.
    func testTodaysListHasNoListLevelConditionalRows() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("OpenCircuit")
        let content = try String(contentsOf: app.appendingPathComponent("ContentView.swift"), encoding: .utf8)
        let start = try XCTUnwrap(content.range(of: "private var todayList: some View {"))
        let end = try XCTUnwrap(content.range(of: ".listStyle(.plain)", range: start.upperBound..<content.endIndex))
        let code = content[start.upperBound..<end.lowerBound]
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                let s = String(line)
                guard let c = s.range(of: "//") else { return s }
                return String(s[..<c.lowerBound])
            }
        for gate in ["deviceCardInline", "!healthAuthorized && HealthKitWriter.isAvailable",
                     "showsProfilePromptCard", "liveMeasureShown"] {
            XCTAssertTrue(code.contains { $0.contains("TodayCollapsibleRow(isShown: \(gate))") }, gate)
        }
        XCTAssertTrue(code.contains { $0.contains(".environment(\\.defaultMinListRowHeight, 0)") })
        XCTAssertEqual(code.filter { $0.contains(".modifier(TodayRowStyle(minRowHeight: systemMinRowHeight))") }.count, 2,
                       "the fixed rows keep the system minimum row height")

        // Walk the blocks: an `if`/`switch` whose enclosing blocks are only `List` and `Group` adds and
        // removes list rows. Inside a collapsible row (or a card, or a ForEach element) it is fine.
        var stack: [String] = []
        var offenders: [String] = []
        for line in code {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("if ") || trimmed.hasPrefix("switch ") || trimmed.hasPrefix("} else") {
                let rowLevel = stack.allSatisfy { $0.hasPrefix("List") || $0.hasPrefix("Group") }
                if rowLevel && !trimmed.hasPrefix("} else") { offenders.append(trimmed) }
            }
            for ch in line {
                if ch == "{" {
                    stack.append(trimmed)
                } else if ch == "}" {
                    _ = stack.popLast()
                }
            }
        }
        XCTAssertEqual(offenders, [], "list-level conditional rows in todayList")
    }
}
