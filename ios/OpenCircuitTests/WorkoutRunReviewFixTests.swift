import CoreLocation
import Observation
import SwiftUI
import UIKit
import XCTest
import OpenCircuitKit
import ZeppKit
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

// MARK: - 132q-1: a value still being typed counts for the action that follows it

/// Types into the run screen's fields and taps its buttons the way a person does with the keyboard
/// still up: the tap's action runs while the field still has focus.
@MainActor
private struct RunScreenDriver {
    let view: UIView

    /// The button labelled `label` (a stepper's title and its number share a label; only the number
    /// is a button).
    private func element(_ label: String) -> NSObject? {
        AccessibilityTestSupport.elements(in: view).last {
            $0.accessibilityLabel == label && $0.accessibilityTraits.contains(.button)
        }
    }

    private func textFields(in root: UIView) -> [UITextField] {
        root.subviews.flatMap { sub -> [UITextField] in
            (sub as? UITextField).map { [$0] } ?? textFields(in: sub)
        }
    }

    /// Opens the field behind the number labelled `label`, replaces its text and leaves it focused.
    func type(_ text: String, into label: String) -> Bool {
        guard let number = element(label) else { XCTFail("no button \(label)"); return false }
        guard number.accessibilityActivate() else { XCTFail("\(label) refused activation"); return false }
        spin(0.5)
        guard let field = textFields(in: view).first else { XCTFail("no text field after tapping \(label)"); return false }
        _ = field.becomeFirstResponder()
        spin(0.2)
        field.text = ""
        field.insertText(text)
        spin(0.3)
        return true
    }

    func tap(_ label: String) -> Bool {
        guard let button = element(label) else { XCTFail("no button \(label)"); return false }
        guard button.accessibilityActivate() else { XCTFail("\(label) refused activation"); return false }
        spin(0.4)
        return true
    }

    var labels: [String] { AccessibilityTestSupport.labels(in: view) }
}

@MainActor
final class WorkoutRunTypedValueHostedTests: XCTestCase {
    private var unit: WeightUnit { WorkoutWeightUnit.unit(UserDefaults.standard.string(forKey: WorkoutWeightUnit.key)) }
    private var weightLabel: String { WorkoutRunCopy.weightTitle(unit) }

    override func setUp() async throws {
        AccessibilityTestSupport.enableAutomation()
    }

    private func started(_ w: SavedWorkout) async -> (WorkoutRunCoordinator, AgingRunRecorder) {
        let c = fixCoordinator()
        let recorder = AgingRunRecorder()
        _ = await c.start(w, rows: fixRows(w), recorder: recorder) {
            recorder.workoutStart = Date()
            return true
        }
        return (c, recorder)
    }

    private func shown(_ weight: WorkoutWeight?) -> Double? {
        weight.map { (unit.fromKilograms($0.kg) * 100).rounded() / 100 }
    }

    /// A middle set: the weight being typed when "Set done" is tapped is the logged set's weight.
    func testAWeightTypedOnAMiddleSetIsLoggedWithThatSet() async throws {
        let (c, recorder) = await started(fixWorkout([fixItem("wger-1951", sets: 3, rest: 60)]))
        let (window, vc) = host(WorkoutRunView(coordinator: c))
        defer { window.isHidden = true; Task { await recorder.end() } }
        spin(0.4)
        let screen = RunScreenDriver(view: vc.view)
        XCTAssertTrue(screen.type("22.5", into: weightLabel), "labels: \(screen.labels)")
        XCTAssertTrue(screen.tap(WorkoutRunCopy.setDone), "labels: \(screen.labels)")
        XCTAssertEqual(c.run?.logged.count, 1)
        XCTAssertEqual(shown(c.run?.logged.first?.weight), 22.5, "the set was logged without the typed weight")
    }

    /// An exercise's last set: the typed weight is that set's, and never lands on the next exercise.
    func testAWeightTypedOnAnExercisesLastSetStaysWithIt() async throws {
        let w = fixWorkout([fixItem("wger-1951", sets: 1, rest: 60), fixItem("wger-1952", sets: 2, rest: 60)])
        let (c, recorder) = await started(w)
        let (window, vc) = host(WorkoutRunView(coordinator: c))
        defer { window.isHidden = true; Task { await recorder.end() } }
        spin(0.4)
        let screen = RunScreenDriver(view: vc.view)
        XCTAssertTrue(screen.type("22.5", into: weightLabel), "labels: \(screen.labels)")
        XCTAssertTrue(screen.tap(WorkoutRunCopy.setDone), "labels: \(screen.labels)")
        spin(0.4)
        XCTAssertEqual(shown(c.run?.logged.first?.weight), 22.5, "the last set was logged without the typed weight")
        XCTAssertNil(c.run?.draft(w.items[1].id).weight, "the typed weight landed on the next exercise")
    }

    /// Reps typed on an exercise's last set: that set's reps, not the next exercise's.
    func testRepsTypedOnAnExercisesLastSetStayWithIt() async throws {
        let w = fixWorkout([fixItem("wger-1951", sets: 1, reps: 10, rest: 60), fixItem("wger-1952", sets: 2, reps: 8, rest: 60)])
        let (c, recorder) = await started(w)
        let (window, vc) = host(WorkoutRunView(coordinator: c))
        defer { window.isHidden = true; Task { await recorder.end() } }
        spin(0.4)
        let screen = RunScreenDriver(view: vc.view)
        XCTAssertTrue(screen.type("12", into: WorkoutRunCopy.reps), "labels: \(screen.labels)")
        XCTAssertTrue(screen.tap(WorkoutRunCopy.setDone), "labels: \(screen.labels)")
        spin(0.4)
        XCTAssertEqual(c.run?.logged.first?.reps, 12, "the set was logged with the old reps")
        XCTAssertEqual(c.run?.draft(w.items[1].id).reps, 8, "the typed reps landed on the next exercise")
    }

    /// An invalid value stops the action, keeps the field open and says what is wrong.
    func testAnInvalidValueStopsSetDoneAndKeepsTheFieldOpen() async throws {
        let (c, recorder) = await started(fixWorkout([fixItem("wger-1951", sets: 3, rest: 60)]))
        let (window, vc) = host(WorkoutRunView(coordinator: c))
        defer { window.isHidden = true; Task { await recorder.end() } }
        spin(0.4)
        let screen = RunScreenDriver(view: vc.view)
        XCTAssertTrue(screen.type("9999", into: weightLabel), "labels: \(screen.labels)")
        XCTAssertTrue(screen.tap(WorkoutRunCopy.setDone), "labels: \(screen.labels)")
        XCTAssertEqual(c.run?.logged.count, 0, "Set done went ahead with an invalid weight")
        XCTAssertFalse(RunScreenDriver(view: vc.view).labels.isEmpty)
        XCTAssertTrue(screen.labels.contains(WorkoutBuilderCopy.weightProblem(.tooLarge)) ||
                      AccessibilityTestSupport.elements(in: vc.view).contains { ($0.accessibilityLabel ?? "") == WorkoutBuilderCopy.weightProblem(.tooLarge) },
                      "the problem is shown; labels: \(screen.labels)")
    }
}

/// Every action on the run screen, with a value typed and not yet saved: it goes to the row it was
/// typed on, never to the row that is current afterwards, and an invalid one stops the action.
@MainActor
final class WorkoutRunTypedValueTests: XCTestCase {
    private let posix = Locale(identifier: "en_US_POSIX")

    private enum Field: CaseIterable { case weight, reps }

    private enum Action: String, CaseIterable {
        case setDone, skip, jump, pause, undo, minimize, list
    }

    private func make(lastSet: Bool) async -> (WorkoutRunCoordinator, FakeRunRecorder, SavedWorkout) {
        let c = fixCoordinator(now: { f0 })
        let recorder = FakeRunRecorder()
        let w = fixWorkout([fixItem("a", sets: lastSet ? 1 : 2, reps: 10, rest: 60),
                            fixItem("b", sets: 2, reps: 8, rest: 60)])
        _ = await c.start(w, rows: fixRows(w), recorder: recorder) {
            recorder.workoutStart = f0
            return true
        }
        return (c, recorder, w)
    }

    private func type(_ field: Field, _ text: String, on rowId: UUID, in c: WorkoutRunCoordinator) {
        switch field {
        case .weight:
            c.beginWeight(for: rowId, unit: .kg, locale: posix)
            c.weightEdit?.draft.text = text
        case .reps:
            c.beginCount(.reps, for: rowId, locale: posix)
            c.countEdit?.text = text
        }
    }

    private func perform(_ action: Action, _ c: WorkoutRunCoordinator, jumpTo: UUID) -> Bool {
        switch action {
        case .setDone: c.setDone()
        case .skip: c.skipExercise()
        case .jump: c.jump(to: jumpTo)
        case .pause: c.pause()
        case .undo: c.undo()
        case .minimize: return c.prepareToMinimize()
        case .list: return c.commitEdits()   // the list button opens the list only after this
        }
        return true
    }

    func testEveryActionSavesTheTypedValueToItsOwnRow() async {
        for field in Field.allCases {
            for lastSet in [false, true] {
                for action in Action.allCases {
                    let (c, recorder, w) = await make(lastSet: lastSet)
                    let a = w.items[0].id, b = w.items[1].id
                    let what = "\(field) \(action) lastSet=\(lastSet)"
                    type(field, field == .weight ? "22.5" : "12", on: a, in: c)
                    XCTAssertTrue(perform(action, c, jumpTo: b), what)
                    XCTAssertNil(c.weightEdit, "\(what): the field is closed")
                    XCTAssertNil(c.countEdit, "\(what): the field is closed")
                    guard let run = c.run else { XCTFail("\(what): the run is gone"); continue }
                    switch field {
                    case .weight:
                        XCTAssertEqual(run.draft(a).weight?.kg, 22.5, "\(what): the typed weight is on its row")
                        XCTAssertNil(run.draft(b).weight, "\(what): the typed weight landed on the next row")
                    case .reps:
                        XCTAssertEqual(run.draft(a).reps, 12, "\(what): the typed reps are on their row")
                        XCTAssertEqual(run.draft(b).reps, 8, "\(what): the typed reps landed on the next row")
                    }
                    if action == .setDone {
                        XCTAssertEqual(run.logged.count, 1, what)
                        if field == .weight { XCTAssertEqual(run.logged.first?.weight?.kg, 22.5, what) }
                        else { XCTAssertEqual(run.logged.first?.reps, 12, what) }
                    }
                    if action == .pause { XCTAssertTrue(recorder.isPaused, what) }
                    await recorder.end()
                }
            }
        }
    }

    func testAnInvalidValueStopsEveryActionAndStaysOpenWithItsProblem() async {
        for field in Field.allCases {
            for action in Action.allCases {
                let (c, recorder, w) = await make(lastSet: true)
                let a = w.items[0].id, b = w.items[1].id
                let what = "\(field) \(action)"
                type(field, field == .weight ? "abc" : "0", on: a, in: c)
                let before = c.run
                let went = perform(action, c, jumpTo: b)
                if action == .minimize || action == .list { XCTAssertFalse(went, what) }
                XCTAssertEqual(c.run, before, "\(what): the action went ahead")
                XCTAssertFalse(recorder.isPaused, what)
                switch field {
                case .weight: XCTAssertEqual(c.weightEdit?.draft.problem, .notANumber, "\(what): open with its problem")
                case .reps: XCTAssertEqual(c.countEdit?.problem, .notPositive, "\(what): open with its problem")
                }
                await recorder.end()
            }
        }
    }

    /// End: the field is saved before the confirmation; an invalid value keeps the workout running.
    func testEndSavesFirstAndAnInvalidValueKeepsTheWorkoutRunning() async {
        let (c, recorder, w) = await make(lastSet: false)
        type(.weight, "abc", on: w.items[0].id, in: c)
        await c.endWorkout()
        XCTAssertEqual(recorder.ends, 0, "an invalid value let End go ahead")
        XCTAssertNotNil(c.weightEdit)
        c.weightEdit?.draft.text = "30"
        await c.endWorkout()
        XCTAssertEqual(recorder.ends, 1)
        await settle()
        XCTAssertNil(c.run)
    }

    /// Start hold with the seconds and the weight typed: the hold counts them.
    func testStartHoldUsesTheTypedSecondsAndWeight() async {
        let c = fixCoordinator(now: { f0 })
        let recorder = FakeRunRecorder()
        let w = fixWorkout([fixItem("p", sets: 1, hold: 30, rest: 0), fixItem("b", sets: 1, hold: 40, rest: 0)])
        _ = await c.start(w, rows: fixRows(w), recorder: recorder) { recorder.workoutStart = f0; return true }
        let p = w.items[0].id
        c.beginCount(.seconds, for: p, locale: posix)
        c.countEdit?.text = "20"
        c.beginWeight(for: p, unit: .kg, locale: posix)
        c.weightEdit?.draft.text = "5"
        c.startHold()
        guard case .hold(let hold) = c.run?.phase else { return XCTFail("no hold: \(String(describing: c.run?.phase))") }
        XCTAssertEqual(hold.target, 20)
        XCTAssertEqual(hold.weight?.kg, 5)
        XCTAssertEqual(c.run?.draft(w.items[1].id).seconds, 40)
        await recorder.end()
    }

    /// Undo after an exercise's last set, with a value typed on the next exercise: the set comes back,
    /// and the value stays with the row it was typed on.
    func testUndoKeepsAValueTypedSinceOnItsRow() async {
        let (c, recorder, w) = await make(lastSet: true)
        let a = w.items[0].id, b = w.items[1].id
        c.setDone()
        c.skipRest()
        XCTAssertEqual(c.run?.currentRow?.id, b)
        type(.weight, "40", on: b, in: c)
        c.undo()
        XCTAssertEqual(c.run?.logged.count, 0)
        XCTAssertEqual(c.run?.currentRow?.id, a)
        XCTAssertNil(c.run?.draft(a).weight, "the value typed on the next exercise landed on the undone one")
        XCTAssertEqual(c.run?.draft(b).weight?.kg, 40)
        await recorder.end()
    }

    /// Minimize and come back: an invalid value is still there with its problem, a valid one is saved.
    func testAFieldSurvivesMinimize() async {
        let (c, recorder, w) = await make(lastSet: false)
        type(.reps, "999", on: w.items[0].id, in: c)
        XCTAssertFalse(c.prepareToMinimize())
        XCTAssertEqual(c.countEdit?.problem, .tooLarge)
        c.countEdit?.text = "15"
        XCTAssertTrue(c.prepareToMinimize())
        XCTAssertEqual(c.run?.draft(w.items[0].id).reps, 15)
        await recorder.end()
    }

    /// The unit flips while a weight is typed: saved in the old unit, shown in the new one.
    func testAUnitFlipWhileTypingSavesInTheOldUnit() async {
        let (c, recorder, w) = await make(lastSet: false)
        let a = w.items[0].id
        type(.weight, "20", on: a, in: c)
        c.weightUnitChanged(to: .lb)
        XCTAssertEqual(c.run?.draft(a).weight?.kg, 20)
        XCTAssertEqual(c.weightEdit?.draft.text, TypedValue.editText(WorkoutWeight(kg: 20, unit: .kg), in: .lb, locale: posix))
        c.weightUnitChanged(to: .kg)
        XCTAssertTrue(c.commitEdits())
        XCTAssertEqual(c.run?.draft(a).weight?.kg ?? 0, 20, accuracy: 0.01)
        await recorder.end()
    }
}

/// Lets the observation hop and the store's queued writes run.
@MainActor
private func settle() async {
    for _ in 0..<5 { await Task.yield() }
    try? await Task.sleep(for: .milliseconds(30))
    for _ in 0..<5 { await Task.yield() }
}

// MARK: - Review S3: a write that fails is said once on the run screen, and the set is written with the next one

@MainActor
final class WorkoutRunSaveFailureHostedTests: XCTestCase {
    private var lockedDir: URL?

    override func setUp() async throws {
        AccessibilityTestSupport.enableAutomation()
    }

    override func tearDown() async throws {
        if let lockedDir { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedDir.path) }
    }

    func testAFailedWriteIsShownOnceAndTheSetIsWrittenWithTheNextOne() async throws {
        let url = fixURL()
        let dir = url.deletingLastPathComponent()
        let store = WorkoutSetLogStore(file: WorkoutSetLogFile(url: url))
        let c = WorkoutRunCoordinator(store: store, notifier: FakeRestNotifier())
        c.buzz = {}
        c.savedWorkouts = nil
        c.recoverableStarts = { [] }
        let recorder = AgingRunRecorder()
        let w = fixWorkout([fixItem("wger-1951", sets: 3, rest: 0)])
        _ = await c.start(w, rows: fixRows(w), recorder: recorder) { recorder.workoutStart = Date(); return true }
        await store.flush()
        let (window, vc) = host(WorkoutRunView(coordinator: c))
        defer { window.isHidden = true; Task { await recorder.end() } }
        spin(0.4)
        let line = "This set couldn't be saved."
        XCTAssertFalse(AccessibilityTestSupport.labels(in: vc.view).contains(line))

        // The folder turns read-only: the first set's write fails.
        lockedDir = dir
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        c.setDone()
        await store.flush()
        spin(0.4)
        XCTAssertEqual(c.run?.logged.count, 1, "the set stays in memory")
        let shown = AccessibilityTestSupport.labels(in: vc.view).filter { $0 == line }
        XCTAssertEqual(shown.count, 1, "said once, in plain words; labels: \(AccessibilityTestSupport.labels(in: vc.view))")

        // A second failure doesn't add a second line.
        c.setDone()
        await store.flush()
        spin(0.4)
        XCTAssertEqual(AccessibilityTestSupport.labels(in: vc.view).filter { $0 == line }.count, 1)

        // The folder is writable again: the next set writes every set so far, and the line goes.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        c.setDone()
        await store.flush()
        spin(0.4)
        let onDisk = await WorkoutSetLogFile(url: url).load()
        XCTAssertEqual(onDisk.first?.sets.count, 3, "the sets that failed are written with the next one")
        XCTAssertFalse(AccessibilityTestSupport.labels(in: vc.view).contains(line))
    }
}

// MARK: - Review U1: the strap's recovery answers find the set log whatever order SwiftUI runs things in

@MainActor
private final class U1Source: StrapWorkoutHeartRateSource {
    let timeline = SyncDeviceID.timeline(for: .zeppOS(model: "Helio Strap"), identityID: "U1-STRAP")
    var isLinkConnected = true
    var ready = true
    var syncing = false
    var canStreamHeartRate = true
    var workoutHeartRateNoReading = false
    var heartRateBroadcastFallbackOn = false
    var heartRateObserver: (@MainActor (Int, Date) -> Void)?
    var rrIntervalsReceived = 0
    func startWorkoutHeartRate() {}
    func stopWorkoutHeartRate() {}
    func sendOwedOrphanStop() {}
    func syncHistory(manual: Bool) {}
}

@MainActor
private final class U1Health: StrapWorkoutHealthWriting {
    func save(_ write: StrapWorkoutWrite) async -> Bool { true }
}

@MainActor
private final class U1Journal: StrapWorkoutJournalStoring {
    var journal: StrapWorkoutJournal?
    var samples: [HRSample] = []
    var parked: [StrapWorkoutParked] = []
    func loadJournal() -> StrapWorkoutJournal? { journal }
    func saveJournal(_ journal: StrapWorkoutJournal) { self.journal = journal }
    func appendSamples(_ samples: [HRSample]) { self.samples += samples }
    func loadSamples() -> [HRSample] { samples }
    func clearRunning() { journal = nil; samples = [] }
    func parkRunning() { if let journal { parked.append(StrapWorkoutParked(journal: journal, samples: samples)) }; journal = nil }
    func loadParked() -> [StrapWorkoutParked] { parked }
    func saveParked(_ parked: [StrapWorkoutParked]) { self.parked = parked }
    func loadLanding() -> [StrapWorkoutLandingBatch] { [] }
    func saveLanding(_ batches: [StrapWorkoutLandingBatch]) {}
}

@MainActor
private final class U1HRStore: StrapWorkoutHRStore {
    func insertWorkoutHeartRate(_ samples: [HRSample], timeline: SyncDeviceID) throws {}
}

private final class U1Location: WorkoutLocationTracking {
    var gpsActive = false
    var distanceMeters: Double?
    var route: [CLLocation] = []
    var keepAliveUnavailable = false
    func start(route: Bool) {}
    func setPaused(_ paused: Bool) {}
    func stop() {}
}

@MainActor
final class StrapRecoveryAnswersTests: XCTestCase {
    private var keep: [StrapWorkoutRecorder] = []

    override func tearDown() {
        // The "killed" recorder still holds the strap in this process: every later strap test would refuse
        // to sync.
        for recorder in keep where recorder.isRecording { recorder.cancel() }
        keep.removeAll()
        XCTAssertFalse(StrapWorkoutRecorder.holdsStrapLink, "no test may leave the strap held")
        super.tearDown()
    }

    private func recorder(_ journal: U1Journal) -> StrapWorkoutRecorder {
        let suite = UserDefaults(suiteName: "u1-\(UUID().uuidString)")!
        let source = U1Source()
        let r = StrapWorkoutRecorder(
            source: { source }, health: U1Health(), journal: journal, hrStore: { U1HRStore() },
            location: U1Location(), liveActivity: nil,
            profile: { UserProfile(age: 40, weightKg: 70, heightCm: 175, sex: .male) }, indoorKeepAlive: { false },
            orphanStop: StrapWorkoutOrphanStop(suite), ownWindows: OwnWorkoutWindows(suite),
            autoTick: false, managesIdleTimer: false)
        keep.append(r)
        return r
    }

    /// A strap workout killed mid-run with a saved workout's log open, and the next launch's recorder
    /// offering it back.
    private func interrupted() async throws -> (StrapWorkoutRecorder, WorkoutRunCoordinator, URL, Date) {
        let journal = U1Journal()
        let dead = recorder(journal)
        dead.selectedSport = .strengthTraining
        dead.start()
        let start = try XCTUnwrap(journal.journal?.ledger.start)
        journal.samples = [HRSample(bpm: 120, start: start.addingTimeInterval(1), end: start.addingTimeInterval(2))]
        let launch = recorder(journal)
        launch.resolveOrphan(now: start.addingTimeInterval(3600))
        XCTAssertNotNil(launch.recoverable, "offered at the launch")

        let url = fixURL()
        let store = WorkoutSetLogStore(file: WorkoutSetLogFile(url: url))
        let runs = WorkoutRunCoordinator(store: store, notifier: FakeRestNotifier())
        runs.savedWorkouts = nil
        store.upsert(WorkoutSetLogEntry(device: .strap, workoutStart: start, savedWorkoutId: UUID(), savedWorkoutName: "S",
                                        planned: [], updatedAt: start))
        await store.flush()
        return (launch, runs, url, start)
    }

    func testDiscardDeletesTheLogWhenTheDismissalRunsFirst() async throws {
        let (launch, runs, url, _) = try await interrupted()
        let alert = StrapRecoveryAlert(recorder: launch, onSaved: {})
        alert.setPresented(false)                 // SwiftUI runs the setter first
        StrapRecoveryAnswers.discard(alert, recorder: launch, runs: runs)
        await runs.store.flush()
        let onDisk = await WorkoutSetLogFile(url: url).load()
        XCTAssertTrue(onDisk.isEmpty, "the discarded workout's log was left behind")
    }

    func testDiscardDeletesTheLogWhenTheActionRunsFirst() async throws {
        let (launch, runs, url, _) = try await interrupted()
        let alert = StrapRecoveryAlert(recorder: launch, onSaved: {})
        StrapRecoveryAnswers.discard(alert, recorder: launch, runs: runs)
        alert.setPresented(false)
        await runs.store.flush()
        let onDisk = await WorkoutSetLogFile(url: url).load()
        XCTAssertTrue(onDisk.isEmpty)
    }

    func testSaveKeepsAndClosesTheLogInEitherOrder() async throws {
        for setterFirst in [true, false] {
            let (launch, runs, url, start) = try await interrupted()
            let alert = StrapRecoveryAlert(recorder: launch, onSaved: {})
            if setterFirst { alert.setPresented(false) }
            StrapRecoveryAnswers.save(alert, recorder: launch, runs: runs)
            if !setterFirst { alert.setPresented(false) }
            await runs.store.flush()
            let onDisk = await WorkoutSetLogFile(url: url).load()
            XCTAssertEqual(onDisk.count, 1, "setterFirst=\(setterFirst)")
            XCTAssertTrue(onDisk.first?.matches(device: .strap, start: start) == true)
            XCTAssertNotNil(onDisk.first?.closedAt, "setterFirst=\(setterFirst): the saved workout's log is closed")
        }
    }
}

// MARK: - Second review B1: a clock set back between two taps

/// 132q-4 as the app runs it: the coordinator ticks four times a second and publishes only events, so the
/// run itself last saw the clock at the last tap. Setting the clock back to a time AFTER that tap must
/// count as a set-back too.
@MainActor
final class WorkoutRunClockSetBackTests: XCTestCase {
    private var t = f0

    private func started(_ item: WorkoutItem) async -> (WorkoutRunCoordinator, FakeRunRecorder) {
        t = f0
        let c = fixCoordinator(now: { [unowned self] in self.t })
        let rec = FakeRunRecorder()
        let w = fixWorkout([item])
        let ok = await c.start(w, rows: fixRows(w), recorder: rec) { rec.workoutStart = f0; return true }
        XCTAssertTrue(ok)
        return (c, rec)
    }

    private func tick(_ c: WorkoutRunCoordinator, from: Double, through: Double) {
        for s in stride(from: from, through: through, by: 0.25) { t = f0.addingTimeInterval(s); c.tick() }
    }

    func testARestNeverGetsLonger() async {
        let (c, rec) = await started(fixItem("a", rest: 90))
        c.setDone()
        tick(c, from: 0.25, through: 80)
        XCTAssertEqual(c.run?.restRemaining(at: t) ?? -1, 10, accuracy: 0.01)
        t = f0.addingTimeInterval(10)   // 70 s back, still after the tap
        c.tick()
        XCTAssertEqual(c.run?.phase, .exercise, "the rest is over, not 80 s long again")
        XCTAssertNil(c.scheduledRestEnd)
        await rec.end()
    }

    func testAHoldNeverGetsLongerAndLogsWhatWasHeld() async {
        let (c, rec) = await started(fixItem("p", hold: 30, rest: 0))
        c.startHold()
        tick(c, from: 0.25, through: 25)
        t = f0.addingTimeInterval(5)
        c.tick()
        XCTAssertEqual(c.run?.logged.first?.seconds, 25)
        await rec.end()
    }

    /// An action that lands before the next tick sees the set-back as well.
    func testAnActionRightAfterTheSetBackDoesNotStretchTheRest() async {
        let (c, rec) = await started(fixItem("a", rest: 90))
        c.setDone()
        tick(c, from: 0.25, through: 80)
        t = f0.addingTimeInterval(10)
        c.adjustRest(by: 15)
        XCTAssertEqual(c.run?.phase, .exercise)
        await rec.end()
    }

    /// Time-sync jitter ends nothing and adds nothing.
    func testJitterKeepsWhatWasLeft() async {
        let (c, rec) = await started(fixItem("a", rest: 90))
        c.setDone()
        tick(c, from: 0.25, through: 80)
        t = f0.addingTimeInterval(79.5)
        c.tick()
        XCTAssertEqual(c.run?.restRemaining(at: t) ?? -1, 10, accuracy: 0.01)
        await rec.end()
    }

    /// The clock set back during a pause leaves the rest as it was at the pause.
    func testASetBackDuringAPauseKeepsTheRest() async {
        let (c, rec) = await started(fixItem("a", rest: 90))
        c.setDone()
        tick(c, from: 0.25, through: 30)
        c.pause()
        tick(c, from: 30.25, through: 40)
        t = f0.addingTimeInterval(5)
        c.tick()
        c.resume()
        XCTAssertEqual(c.run?.restRemaining(at: t) ?? -1, 60, accuracy: 0.01)
        c.tick()
        XCTAssertEqual(c.run?.restRemaining(at: t) ?? -1, 60, accuracy: 0.01)
        await rec.end()
    }
}

@MainActor
final class WorkoutRunLaunchTests: XCTestCase {
    func testLaunchCancelsALeftoverRestNotification() async {
        let notifier = FakeRestNotifier()
        let c = WorkoutRunCoordinator(store: WorkoutSetLogStore(file: WorkoutSetLogFile(url: fixURL())), notifier: notifier)
        c.savedWorkouts = nil
        c.recoverableStarts = { [] }
        await c.launch()
        XCTAssertEqual(notifier.cancels, 1, "a killed run's 'Rest is over' stays pending")
    }

    func testLaunchLeavesALiveRunsNotificationAlone() async {
        let notifier = FakeRestNotifier()
        let c = WorkoutRunCoordinator(store: WorkoutSetLogStore(file: WorkoutSetLogFile(url: fixURL())), notifier: notifier)
        c.buzz = {}
        c.savedWorkouts = nil
        c.recoverableStarts = { [] }
        let recorder = FakeRunRecorder()
        let w = fixWorkout([fixItem("a", sets: 2, rest: 60)])
        _ = await c.start(w, rows: fixRows(w), recorder: recorder) { recorder.workoutStart = f0; return true }
        c.setDone()
        XCTAssertEqual(notifier.scheduled.count, 1)
        let cancels = notifier.cancels
        await c.launch()
        XCTAssertEqual(notifier.cancels, cancels, "the live rest's notification was cancelled")
        await recorder.end()
    }
}

// MARK: - 132q-5: VoiceOver says how much of a hold is left

@MainActor
final class WorkoutRunHoldAccessibilityHostedTests: XCTestCase {
    override func setUp() async throws {
        AccessibilityTestSupport.enableAutomation()
    }

    func testTheHoldCountdownSaysWhatIsLeftAndWhichSide() async throws {
        let c = fixCoordinator()
        let recorder = AgingRunRecorder()
        let w = fixWorkout([fixItem("wger-1951", sets: 2, hold: 30, rest: 0)])
        _ = await c.start(w, rows: fixRows(w, perSide: ["wger-1951"]), recorder: recorder) {
            recorder.workoutStart = Date()
            return true
        }
        recorder.isPaused = true
        c.reconcile()
        c.resume()
        c.startHold()
        c.pause()   // the countdown stands still at 0:30 for the reading
        let (window, vc) = host(WorkoutRunView(coordinator: c))
        defer { window.isHidden = true; Task { await recorder.end() } }
        spin(0.6)
        let labels = AccessibilityTestSupport.labels(in: vc.view)
        XCTAssertTrue(labels.contains("First side, 0:30 left"), "labels: \(labels)")
    }
}

// MARK: - "Last time: 10 reps", in every language

final class WorkoutRunLastTimeCopyTests: XCTestCase {
    private func set(reps: Int? = nil, seconds: Int? = nil, kg: Double? = nil) -> WorkoutLoggedSet {
        WorkoutLoggedSet(rowId: UUID(), exerciseId: "a", name: "a", setNumber: 1, reps: reps, seconds: seconds,
                         weight: kg.map { WorkoutWeight(kg: $0, unit: .kg) }, at: f0)
    }

    func testTheLineNamesWhatTheNumberIs() {
        XCTAssertEqual(WorkoutRunCopy.lastTime(set(reps: 10), unit: .kg), "Last time: 10 reps")
        XCTAssertEqual(WorkoutRunCopy.lastTime(set(reps: 1), unit: .kg), "Last time: 1 rep")
        XCTAssertEqual(WorkoutRunCopy.lastTime(set(seconds: 30), unit: .kg), "Last time: 30 s")
        XCTAssertEqual(WorkoutRunCopy.lastTime(set(reps: 10, kg: 20), unit: .kg), "Last time: 20 kg × 10 reps")
        XCTAssertEqual(WorkoutRunCopy.lastTime(set(reps: 1, kg: 20), unit: .kg), "Last time: 20 kg × 1 rep")
        XCTAssertEqual(WorkoutRunCopy.lastTime(set(seconds: 45, kg: 10), unit: .kg), "Last time: 10 kg × 45 s")
    }

    func testEveryLastTimeSentenceHasAllFiveLanguages() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("OpenCircuit/Localizable.xcstrings")
        let catalog = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let strings = try XCTUnwrap(catalog?["strings"] as? [String: Any])
        let keys = strings.keys.filter { $0.hasPrefix("Last time") }
        XCTAssertEqual(Set(keys), ["Last time: %@", "Last time: %@ × %@", "Last time: %@ × 1 rep",
                                   "Last time: %@ × %@ reps", "Last time: 1 rep", "Last time: %@ reps"])
        for key in keys {
            let locs = (strings[key] as? [String: Any])?["localizations"] as? [String: Any] ?? [:]
            for lang in ["de", "es", "fr", "it", "pt-BR"] { XCTAssertNotNil(locs[lang], "\(key) in \(lang)") }
        }
    }
}
