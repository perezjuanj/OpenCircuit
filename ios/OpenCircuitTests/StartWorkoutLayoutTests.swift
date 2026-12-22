import SwiftUI
import XCTest
@testable import OpenCircuit

/// The pre-start screen's layout rule: Start stays on screen however long the picker above it is.
///
/// Start used to be the last row of the scroll content, so detected workouts waiting for review and
/// the sport grid pushed it more than a screen down.
@MainActor
final class StartWorkoutLayoutTests: XCTestCase {

    private static let viewports: [(name: String, size: CGSize)] = [
        ("small phone", CGSize(width: 375, height: 603)),
        ("iPhone portrait", CGSize(width: 402, height: 780)),
        ("iPhone landscape", CGSize(width: 852, height: 340)),
        ("Duo outer landscape", CGSize(width: 678, height: 420)),
    ]

    private func notesFrame(contentHeight: CGFloat, in size: CGSize, type: DynamicTypeSize = .large) -> CGRect {
        var frame = CGRect.null
        let view = StartWorkoutScaffold(sport: .strengthTraining, canStart: true, start: {}) {
            Color.clear.frame(height: contentHeight)
        } notes: {
            // The last row of the pinned bar: if it is on screen, the button above it is too.
            GeometryReader { row in
                Color.clear
                    .onAppear { frame = row.frame(in: .named("screen")) }
                    .onChange(of: row.frame(in: .named("screen"))) { _, new in frame = new }
            }
            .frame(height: 10)
        }
        .coordinateSpace(name: "screen")
        .dynamicTypeSize(type)
        .frame(width: size.width, height: size.height)
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        window.isHidden = true
        return frame
    }

    func testStartStaysOnScreenUnderALongPicker() {
        for viewport in Self.viewports {
            for type in [DynamicTypeSize.large, .accessibility5] {
                let frame = notesFrame(contentHeight: 3000, in: viewport.size, type: type)
                XCTAssertFalse(frame.isNull, "\(viewport.name): the Start bar was never laid out")
                XCTAssertLessThanOrEqual(frame.maxY, viewport.size.height + 0.5, "\(viewport.name) \(type): Start is below the screen")
                XCTAssertGreaterThan(frame.minY, viewport.size.height * 0.4, "\(viewport.name) \(type): the bar takes over the screen")
            }
        }
    }

    /// Both devices' screens go through the scaffold, so neither can put Start back inside the scroll.
    func testBothPreStartScreensUseThePinnedBar() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("OpenCircuit")
        for path in ["WorkoutView.swift", "Helio/StrapWorkoutView.swift"] {
            let code = try String(contentsOf: app.appendingPathComponent(path), encoding: .utf8)
                .split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
            XCTAssertTrue(code.contains("StartWorkoutScaffold("), path)
            XCTAssertFalse(code.contains("Label(\"Start Workout\""), "\(path) draws its own Start button")
        }
    }

    // MARK: The review list

    private struct Item: Identifiable, Equatable { let id: Int }
    private typealias List = DetectedWorkoutList<Item, EmptyView>

    func testOnlyTheNewestDetectedWorkoutsShowUntilTheListIsOpened() {
        let six = (0..<6).map(Item.init)
        XCTAssertEqual(List.visible(six, showsAll: false), Array(six.prefix(2)))
        XCTAssertEqual(List.visible(six, showsAll: true), six, "every workout is one tap away")
        XCTAssertEqual(List.visible(Array(six.prefix(2)), showsAll: false).count, 2)
        XCTAssertEqual(List.visible([], showsAll: false), [])
    }
}
