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
        // Keeps the notes in the bar, where this measures them. Landscape at accessibility sizes moves
        // them out: `testBothNotesLeaveThePickerRoomInLandscapeAtAccessibilitySizes` measures that bar.
        .environment(\.verticalSizeClass, .regular)
        .dynamicTypeSize(type)
        .frame(width: size.width, height: size.height)
        show(view, size)
        return frame
    }

    /// Lays `view` out in a window of `size` in the test host, then hides it.
    private func show(_ view: some View, _ size: CGSize) {
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        window.isHidden = true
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

    private struct Item: Identifiable, Equatable {
        let id: Int
        /// A lower id is a later workout.
        var start: Date { Date(timeIntervalSince1970: 1_790_000_000 - Double(id) * 3600) }
    }
    private typealias List = DetectedWorkoutList<Item, EmptyView>

    func testOnlyTheNewestDetectedWorkoutsShowUntilTheListIsOpened() {
        let six = (0..<6).map(Item.init)
        for given in [six, six.reversed(), [six[3], six[0], six[5], six[1], six[4], six[2]]] {
            XCTAssertEqual(List.visible(given, start: \.start, showsAll: false), Array(six.prefix(2)), "the newest two")
            XCTAssertEqual(List.visible(given, start: \.start, showsAll: true), six, "every workout is one tap away")
        }
        XCTAssertEqual(List.visible(Array(six.prefix(2)), start: \.start, showsAll: false).count, 2)
        XCTAssertEqual(List.visible([], start: \.start, showsAll: false), [])
    }

    // MARK: When Start is on

    /// The only gate between a tap and the ring's SportStart, so the whole truth table is pinned.
    func testTheRingStartsOnlyWhenReadyAndNotBusy() {
        for ready in [true, false] {
            for syncing in [true, false] {
                for holding in [true, false] {
                    XCTAssertEqual(WorkoutView.canStart(ready: ready, syncing: syncing, workoutHolding: holding),
                                   ready && !(syncing || holding), "ready \(ready) syncing \(syncing) holding \(holding)")
                }
            }
        }
    }

    /// The ring's start action checks the gate itself, and the shared button is off when it is closed.
    func testAClosedGateStopsTheTapAndTheButton() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("OpenCircuit")
        func code(_ path: String) throws -> String {
            try String(contentsOf: app.appendingPathComponent(path), encoding: .utf8)
                .split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        }
        let ring = try code("WorkoutView.swift")
        let action = try XCTUnwrap(ring.range(of: "private func startWorkout() {"))
        XCTAssertTrue(ring[action.upperBound...].prefix(120).contains("Self.canStart(session) else { return }"))
        XCTAssertTrue(try code("WorkoutControls.swift").contains(".disabled(!canStart)"))
    }

    // MARK: Landscape at accessibility sizes

    /// Both notes a screen can show at once, in landscape at the sizes where they used to leave the
    /// picker under a third of the screen: the scroll's last row still ends below 40 % of the height.
    func testBothNotesLeaveThePickerRoomInLandscapeAtAccessibilitySizes() {
        for size in [CGSize(width: 667, height: 343), CGSize(width: 874, height: 349)] {
            for type in [DynamicTypeSize.large, .accessibility1, .accessibility2, .accessibility5] {
                var last = CGRect.null
                let view = StartWorkoutScaffold(sport: .pickleball, detail: "Left wrist", canStart: false, start: {}) {
                    Color.clear.frame(height: 2000)
                    GeometryReader { row in
                        Color.clear
                            .onAppear { last = row.frame(in: .named("screen")) }
                            .onChange(of: row.frame(in: .named("screen"))) { _, new in last = new }
                    }
                    .frame(height: 20)
                } notes: {
                    Label("Your shortcut starts this workout as soon as the strap is ready. Close this to cancel.",
                          systemImage: "bolt.fill").font(.caption).multilineTextAlignment(.center)
                    Text("Connect the strap to start a workout.").font(.caption).multilineTextAlignment(.center)
                }
                .defaultScrollAnchor(.bottom)
                .coordinateSpace(name: "screen")
                .environment(\.verticalSizeClass, .compact)
                .dynamicTypeSize(type)
                .frame(width: size.width, height: size.height)
                show(view, size)
                XCTAssertFalse(last.isNull, "\(size) \(type): not laid out")
                XCTAssertGreaterThan(last.maxY, size.height * 0.4, "\(size) \(type): the bar takes over the screen")
                XCTAssertLessThan(last.maxY, size.height - 44, "\(size) \(type): the last row is under the bar")
            }
        }
    }

    func testTheNotesLeaveTheBarOnlyInLandscapeAtAccessibilitySizes() {
        typealias Scaffold = StartWorkoutScaffold<EmptyView, EmptyView>
        XCTAssertTrue(Scaffold.notesScroll(typeSize: .accessibility1, verticalSizeClass: .compact))
        XCTAssertFalse(Scaffold.notesScroll(typeSize: .xxxLarge, verticalSizeClass: .compact))
        XCTAssertFalse(Scaffold.notesScroll(typeSize: .accessibility5, verticalSizeClass: .regular))
        XCTAssertFalse(Scaffold.notesScroll(typeSize: .accessibility5, verticalSizeClass: nil))
    }
}
