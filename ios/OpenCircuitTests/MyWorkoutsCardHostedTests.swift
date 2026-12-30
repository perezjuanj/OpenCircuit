import OpenCircuitKit
import SwiftUI
import UIKit
import XCTest
@testable import OpenCircuit

/// "My workouts" hosted the way the Activity tab shows it (#504, decision 131n): its buttons, the text
/// box only when the on-device model is available, up to three saved workouts with See all, and no
/// Start or play control (running a workout is part 2). Widths: a standard phone, iPhone SE, and the
/// narrow column of an iPad split.
@MainActor
final class MyWorkoutsCardHostedTests: XCTestCase {
    private var dir: URL!

    override func setUp() async throws {
        AccessibilityTestSupport.enableAutomation()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("wb-card-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        SavedWorkoutStore.shared.use(SavedWorkoutFile(url: SavedWorkoutStore.standardURL))
        try? FileManager.default.removeItem(at: dir)
    }

    private func useFile(with count: Int) async throws {
        let url = dir.appendingPathComponent(SavedWorkouts.fileName)
        let file = SavedWorkoutFile(url: url)
        for i in 0..<count {
            let item = WorkoutItem(exerciseId: "wger-1951", savedName: "Bodyweight squat", sets: 3, reps: 10,
                                   holdSeconds: nil, restSeconds: 90, weight: nil)
            _ = try await file.upsert(SavedWorkout(name: "Saved \(i + 1)", createdAt: Date(timeIntervalSince1970: Double(i)),
                                                   savedAt: Date(timeIntervalSince1970: Double(1_000 + i)),
                                                   request: nil, items: [item]))
        }
        SavedWorkoutStore.shared.use(SavedWorkoutFile(url: url))
        await SavedWorkoutStore.shared.load()
    }

    private func host<V: View>(_ view: V, width: CGFloat) -> (UIWindow, UIHostingController<AnyView>) {
        let vc = UIHostingController(rootView: AnyView(VStack { view.padding(); Spacer(minLength: 0) }))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 900))
        window.rootViewController = vc
        if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene { window.windowScene = scene }
        window.makeKeyAndVisible()
        vc.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        vc.view.layoutIfNeeded()
        return (window, vc)
    }

    private func labels(_ card: MyWorkoutsCard, width: CGFloat) -> [String] {
        let (window, vc) = host(card, width: width)
        defer { window.isHidden = true }
        return AccessibilityTestSupport.labels(in: vc.view)
    }

    /// Decision 135i: the box shows on EVERY phone, because a written list of exercises is read by
    /// plain Swift; only the footnote (and the describe-a-workout path) depends on the model.
    func testTheButtonsShowAtEveryWidthAndTheTextBoxAlways() async throws {
        try await useFile(with: 0)
        for width in [390.0, 320.0, 507.0] {
            let without = labels(MyWorkoutsCard(recoveryNeedsImprovement: false, textBoxAvailable: false), width: width)
            XCTAssertTrue(without.contains { $0.contains(WorkoutBuilderCopy.cardTitle) }, "\(width): \(without)")
            XCTAssertTrue(without.contains(WorkoutBuilderCopy.build), "\(width): \(without)")
            XCTAssertTrue(without.contains(WorkoutBuilderCopy.scratch), "\(width): \(without)")
            XCTAssertTrue(without.contains(WorkoutBuilderCopy.textBoxLabel),
                          "the box shows without the model too (135i): \(without)")
            XCTAssertTrue(without.contains { $0.contains(WorkoutBuilderCopy.textBoxFootnoteNoModel) },
                          "its footnote doesn't claim Apple Intelligence: \(without)")

            let with = labels(MyWorkoutsCard(recoveryNeedsImprovement: false, textBoxAvailable: true), width: width)
            XCTAssertTrue(with.contains(WorkoutBuilderCopy.textBoxLabel), "\(width): \(with)")
            XCTAssertTrue(with.contains { $0.contains(WorkoutBuilderCopy.textBoxFootnote) }, "\(width): \(with)")
        }
    }

    func testUpToThreeSavedWorkoutsWithSeeAllAndNoPlayButton() async throws {
        try await useFile(with: 4)
        let shown = labels(MyWorkoutsCard(recoveryNeedsImprovement: false, textBoxAvailable: false), width: 390)
        let rows = shown.filter { $0.contains("Saved ") }
        XCTAssertEqual(rows.count, 3, "\(shown)")
        XCTAssertTrue(rows.first?.contains("Saved 4") == true, "most recently saved first: \(rows)")
        XCTAssertTrue(shown.contains { $0.contains(WorkoutBuilderCopy.seeAll) }, "\(shown)")
        XCTAssertFalse(shown.contains { $0.localizedCaseInsensitiveContains("start workout") || $0 == "Play" || $0 == "Start" },
                       "part 1 shows no Start or play control: \(shown)")
    }

    func testOneSavedWorkoutShowsWithoutSeeAll() async throws {
        try await useFile(with: 1)
        let shown = labels(MyWorkoutsCard(recoveryNeedsImprovement: false, textBoxAvailable: false), width: 390)
        XCTAssertEqual(shown.filter { $0.contains("Saved ") }.count, 1, "\(shown)")
    }

    /// Decision 131n, Juan's screenshot feedback (2026-12-30): the card has one build button, not two.
    /// A typed message turns that same button into the one that uses it, so what the box says is
    /// always what the button means; there is never a second, smaller button hiding under it.
    func testTheOneButtonUsesWhatIsTyped() async throws {
        try await useFile(with: 0)
        let empty = labels(MyWorkoutsCard(recoveryNeedsImprovement: false, textBoxAvailable: true), width: 390)
        XCTAssertTrue(empty.contains(WorkoutBuilderCopy.build), "\(empty)")
        XCTAssertFalse(empty.contains(WorkoutBuilderCopy.textBoxSubmit), "nothing to build from yet: \(empty)")

        let typed = labels(MyWorkoutsCard(recoveryNeedsImprovement: false, textBoxAvailable: true,
                                          initialMessage: "Legs, hamstrings"), width: 390)
        XCTAssertTrue(typed.contains(WorkoutBuilderCopy.textBoxSubmit), "\(typed)")
        XCTAssertFalse(typed.contains(WorkoutBuilderCopy.build), "one button, not two: \(typed)")
    }
}
