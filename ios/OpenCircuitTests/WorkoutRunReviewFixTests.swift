import Observation
import SwiftUI
import UIKit
import XCTest
import OpenCircuitKit
@testable import OpenCircuit

// After the first review of the run screen (#504, decision 132q): the rendered heart rate turns "--" by
// itself, typed values count for the action that follows them, and the set log recovers from a failed
// write. Every workout, time and weight is synthetic; logs live in temporary files.

private let f0 = Date(timeIntervalSince1970: 1_798_100_000)

/// A recorder whose reading ages with the wall clock, as the real ones do (`currentHRIsStale` reads
/// `Date()`): nothing it holds changes when the reading turns stale, so nothing notifies the screen.
@MainActor
@Observable
final class AgingRunRecorder: WorkoutRunRecording {
    var device: WorkoutRunDevice = .ring
    var workoutStart: Date?
    var isPaused = false
    var activeSeconds: TimeInterval = 754
    @ObservationIgnored var readingAt: Date?
    @ObservationIgnored var bpm = 128
    /// The recorder's own limit, short for the test.
    @ObservationIgnored var limit: TimeInterval = 1.5
    var heartRate: Int? {
        guard let readingAt else { return nil }
        return WorkoutRunHeartRate.shown(bpm: bpm, isStale: Date().timeIntervalSince(readingAt) > limit)
    }
    var zones: HeartRateZones?
    var savedToHealth: Bool?
    func pause() { isPaused = true }
    func resume() { isPaused = false }
    func end() async { workoutStart = nil; isPaused = false }
}

@MainActor
private func fixURL() -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("run-fix-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent(WorkoutSetLogs.fileName)
}

private func fixItem(_ id: String, sets: Int = 2, reps: Int? = 10, hold: Int? = nil, rest: Int = 60,
                     weight: Double? = nil) -> WorkoutItem {
    WorkoutItem(exerciseId: id, savedName: id, sets: sets, reps: hold == nil ? reps : nil, holdSeconds: hold,
                restSeconds: rest, weight: weight.map { WorkoutWeight(kg: $0, unit: .kg) })
}

private func fixWorkout(_ items: [WorkoutItem]) -> SavedWorkout {
    SavedWorkout(name: "Synthetic", createdAt: f0, savedAt: f0, request: nil, items: items)
}

private func fixRows(_ w: SavedWorkout, perSide: Set<String> = []) -> [WorkoutRun.Row] {
    w.items.map { WorkoutRun.Row(item: $0, name: $0.savedName, perSide: perSide.contains($0.exerciseId)) }
}

@MainActor
private func fixCoordinator(now: @escaping () -> Date = Date.init) -> WorkoutRunCoordinator {
    let c = WorkoutRunCoordinator(store: WorkoutSetLogStore(file: WorkoutSetLogFile(url: fixURL())),
                                  notifier: FakeRestNotifier())
    c.now = now
    c.buzz = {}
    c.savedWorkouts = nil
    c.recoverableStarts = { [] }
    return c
}

@MainActor
private func host<V: View>(_ view: V, size: CGSize = CGSize(width: 390, height: 844)) -> (UIWindow, UIViewController) {
    let vc = UIHostingController(rootView: AnyView(NavigationStack { view }))
    let window = UIWindow(frame: CGRect(origin: .zero, size: size))
    if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene { window.windowScene = scene }
    window.frame = CGRect(origin: .zero, size: size)
    window.rootViewController = vc
    window.makeKeyAndVisible()
    vc.view.layoutIfNeeded()
    return (window, vc)
}

@MainActor
private func spin(_ seconds: TimeInterval) {
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
}

// MARK: - 132q-2: the heart rate goes to "--" by itself

@MainActor
final class WorkoutRunStaleHeartRateHostedTests: XCTestCase {
    override func setUp() async throws {
        AccessibilityTestSupport.enableAutomation()
    }

    private func heartRateLabel(in view: UIView) -> String? {
        AccessibilityTestSupport.labels(in: view).first { $0.hasPrefix("Heart rate") }
    }

    /// The workout is paused (time stops), no new reading arrives, and nothing else on the screen
    /// changes: the reading must still turn "--" once it is older than the recorder's limit.
    func testAPausedScreenShowsDashesOnceTheReadingAgesPastTheLimit() async throws {
        let c = fixCoordinator()
        let recorder = AgingRunRecorder()
        let w = fixWorkout([fixItem("wger-1951", sets: 3, rest: 0)])
        let started = await c.start(w, rows: fixRows(w), recorder: recorder) {
            recorder.workoutStart = Date()
            return true
        }
        XCTAssertTrue(started)
        recorder.isPaused = true
        c.reconcile()
        XCTAssertEqual(c.run?.isPaused, true)
        recorder.readingAt = Date()

        let (window, vc) = host(WorkoutRunView(coordinator: c))
        defer { window.isHidden = true; Task { await recorder.end() } }
        spin(0.4)
        let fresh = heartRateLabel(in: vc.view)
        XCTAssertEqual(fresh, "Heart rate 128 beats per minute",
                       "the fresh reading is shown first; labels: \(AccessibilityTestSupport.labels(in: vc.view))")
        spin(2.6)   // the reading is now 3 s old, twice the limit
        XCTAssertNil(recorder.heartRate, "the adapter calls it stale")
        XCTAssertEqual(heartRateLabel(in: vc.view), "Heart rate not available",
                       "the screen still holds the old reading as live")
    }
}
