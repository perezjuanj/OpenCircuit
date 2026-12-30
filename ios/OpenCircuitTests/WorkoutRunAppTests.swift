import CoreLocation
import Observation
import UserNotifications
import XCTest
import OpenCircuitKit
import ZeppKit
@testable import OpenCircuit

// Running a saved workout (#504, decision 132): the coordinator over a fake recorder and over both
// simulated recorders, Start's gates, the rest notification, the set log's lifecycle. Every workout,
// time and weight is synthetic; logs live in temporary files.

private let r0 = Date(timeIntervalSince1970: 1_798_000_000)   // 2026-12-23

// MARK: - Fakes

@MainActor
@Observable
final class FakeRunRecorder: WorkoutRunRecording {
    var device: WorkoutRunDevice = .ring
    var workoutStart: Date?
    var isPaused = false
    var activeSeconds: TimeInterval = 0
    var heartRate: Int?
    var zones: HeartRateZones?
    var savedToHealth: Bool?
    @ObservationIgnored var ends = 0
    func pause() { isPaused = true }
    func resume() { isPaused = false }
    func end() async { ends += 1; workoutStart = nil; isPaused = false }
}

@MainActor
final class FakeRestNotifier: RestNotifying {
    private(set) var asks = 0
    private(set) var scheduled: [Date] = []
    private(set) var cancels = 0
    private(set) var bodies: [String] = []
    func askOnceIfNeverAsked() async { asks += 1 }
    func schedule(at date: Date, title: String, body: String) { scheduled.append(date); bodies.append(body) }
    func cancel() { cancels += 1 }
}

@MainActor
private final class RunHRSource: StrapWorkoutHeartRateSource {
    let timeline = SyncDeviceID.timeline(for: .zeppOS(model: "Helio Strap"), identityID: "RUN-STRAP")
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
private final class RunHealth: StrapWorkoutHealthWriting {
    var accept = true
    private(set) var writes = 0
    func save(_ write: StrapWorkoutWrite) async -> Bool { writes += 1; return accept }
}

@MainActor
private final class RunJournal: StrapWorkoutJournalStoring {
    var journal: StrapWorkoutJournal?
    var parked: [StrapWorkoutParked] = []
    func loadJournal() -> StrapWorkoutJournal? { journal }
    func saveJournal(_ journal: StrapWorkoutJournal) { self.journal = journal }
    func appendSamples(_ samples: [HRSample]) {}
    func loadSamples() -> [HRSample] { [] }
    func clearRunning() { journal = nil }
    func parkRunning() { if let journal { parked.append(StrapWorkoutParked(journal: journal, samples: [])) }; journal = nil }
    func loadParked() -> [StrapWorkoutParked] { parked }
    func saveParked(_ parked: [StrapWorkoutParked]) { self.parked = parked }
    func loadLanding() -> [StrapWorkoutLandingBatch] { [] }
    func saveLanding(_ batches: [StrapWorkoutLandingBatch]) {}
}

@MainActor
private final class RunHRStore: StrapWorkoutHRStore {
    func insertWorkoutHeartRate(_ samples: [HRSample], timeline: SyncDeviceID) throws {}
}

private final class RunLocation: WorkoutLocationTracking {
    var gpsActive = false
    var distanceMeters: Double?
    var route: [CLLocation] = []
    var keepAliveUnavailable = false
    func start(route: Bool) {}
    func setPaused(_ paused: Bool) {}
    func stop() {}
}

// MARK: - Helpers

@MainActor
private func tempURL(_ name: String = "WorkoutSetLogs.json") -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("run-tests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent(name)
}

private func item(_ id: String, sets: Int = 2, reps: Int? = 10, hold: Int? = nil, rest: Int = 60,
                  weight: Double? = nil) -> WorkoutItem {
    WorkoutItem(exerciseId: id, savedName: id, sets: sets, reps: hold == nil ? reps : nil, holdSeconds: hold,
                restSeconds: rest, weight: weight.map { WorkoutWeight(kg: $0, unit: .kg) })
}

private func workout(_ items: [WorkoutItem], name: String = "Synthetic") -> SavedWorkout {
    SavedWorkout(name: name, createdAt: r0, savedAt: r0, request: nil, items: items)
}

private func rows(_ w: SavedWorkout) -> [WorkoutRun.Row] {
    w.items.map { WorkoutRun.Row(item: $0, name: $0.savedName, perSide: false) }
}

@MainActor
private final class Harness {
    let url = tempURL()
    let store: WorkoutSetLogStore
    let notifier = FakeRestNotifier()
    let coordinator: WorkoutRunCoordinator
    var now = r0
    var recoverable: [(WorkoutRunDevice, Date)] = []

    init(saved: SavedWorkoutStore? = nil) {
        store = WorkoutSetLogStore(file: WorkoutSetLogFile(url: url))
        coordinator = WorkoutRunCoordinator(store: store, notifier: notifier)
        coordinator.now = { [unowned self] in self.now }
        coordinator.buzz = {}
        coordinator.savedWorkouts = saved
        coordinator.recoverableStarts = { [unowned self] in self.recoverable }
    }

    /// What is on disk, read fresh (not the store's copy).
    func disk() async -> [WorkoutSetLogEntry] {
        await store.flush()
        return await WorkoutSetLogFile(url: url).load()
    }

    @discardableResult
    func start(_ w: SavedWorkout, recorder: FakeRunRecorder, at start: Date? = nil) async -> Bool {
        let begin = start ?? now
        return await coordinator.start(w, rows: rows(w), recorder: recorder) {
            recorder.workoutStart = begin
            return true
        }
    }
}

/// Lets the observation hop and the store's queued writes run.
@MainActor
private func settle() async {
    for _ in 0..<5 { await Task.yield() }
    try? await Task.sleep(for: .milliseconds(30))
    for _ in 0..<5 { await Task.yield() }
}

// MARK: - Coordinator

@MainActor
final class WorkoutRunCoordinatorTests: XCTestCase {

    func testARecorderThatDoesNotStartLeavesNoRunAndNoLog() async {
        let h = Harness()
        let recorder = FakeRunRecorder()
        let started = await h.coordinator.start(workout([item("a")]), rows: [], recorder: recorder) { false }
        XCTAssertFalse(started)
        XCTAssertNil(h.coordinator.run)
        XCTAssertNil(h.coordinator.entry)
        let onDisk = await h.disk()
        XCTAssertTrue(onDisk.isEmpty)
        // "Started" but the recorder still has no workout: no run either (132c).
        let claimed = await h.coordinator.start(workout([item("a")]), rows: [], recorder: recorder) { true }
        XCTAssertFalse(claimed)
        XCTAssertNil(h.coordinator.run)
        let stillEmpty = await h.disk()
        XCTAssertTrue(stillEmpty.isEmpty)
    }

    func testTwoQuickTapsStartOnce() async {
        let h = Harness()
        let recorder = FakeRunRecorder()
        let w = workout([item("a")])
        var calls = 0
        let coordinator = h.coordinator
        let first = Task { @MainActor in
            await coordinator.start(w, rows: rows(w), recorder: recorder) { calls += 1; recorder.workoutStart = r0; return true }
        }
        let second = Task { @MainActor in
            await coordinator.start(w, rows: rows(w), recorder: recorder) { calls += 1; recorder.workoutStart = r0; return true }
        }
        let results = [await first.value, await second.value]
        XCTAssertEqual(results.filter { $0 }.count, 1)
        XCTAssertEqual(calls, 1)
        let onDisk = await h.disk()
        XCTAssertEqual(onDisk.count, 1)
        // And a third tap while that workout runs does nothing.
        let third = await h.start(w, recorder: recorder)
        XCTAssertFalse(third)
    }

    func testAWorkoutStartedTheOldWayNeverGetsARunOrALog() async {
        let h = Harness()
        let recorder = FakeRunRecorder()
        recorder.workoutStart = r0   // started from the sport picker, not from a page
        XCTAssertFalse(h.coordinator.owns(device: .ring, start: r0))
        let started = await h.start(workout([item("a")]), recorder: recorder)
        XCTAssertFalse(started, "a recorder already recording is never adopted")
        XCTAssertFalse(h.coordinator.owns(device: .ring, start: r0))
        let onDisk = await h.disk()
        XCTAssertTrue(onDisk.isEmpty)
    }

    func testTheLogIsWrittenAfterEverySetSkipAndUndo() async {
        let h = Harness()
        let recorder = FakeRunRecorder()
        let w = workout([item("a", sets: 2, rest: 0), item("b", sets: 2, rest: 0)])
        await h.start(w, recorder: recorder)
        XCTAssertTrue(h.coordinator.owns(device: .ring, start: r0))
        var onDisk = await h.disk()
        XCTAssertEqual(onDisk.first?.sets.count, 0, "the entry exists from the start")

        h.now = r0.addingTimeInterval(40)
        h.coordinator.setDone()
        onDisk = await h.disk()
        XCTAssertEqual(onDisk.first?.sets.count, 1)

        h.coordinator.skipExercise()
        onDisk = await h.disk()
        XCTAssertEqual(onDisk.first?.skipped, [w.items[0].id])

        h.now = r0.addingTimeInterval(80)
        h.coordinator.setDone()
        onDisk = await h.disk()
        XCTAssertEqual(onDisk.first?.sets.map(\.exerciseId), ["a", "b"])

        h.coordinator.undo()
        onDisk = await h.disk()
        XCTAssertEqual(onDisk.first?.sets.map(\.exerciseId), ["a"])
        XCTAssertTrue(onDisk.first?.isOpen == true)
    }

    func testEndedByThisScreenClosesTheLogAndCarriesTheWeights() async throws {
        let savedURL = tempURL("SavedWorkouts.json")
        let saved = SavedWorkoutStore(file: SavedWorkoutFile(url: savedURL))
        let w = workout([item("a", sets: 1, rest: 0, weight: 20), item("b", sets: 1, rest: 0)])
        try await saved.save(w)
        let h = Harness(saved: saved)
        let recorder = FakeRunRecorder()
        await h.start(w, recorder: recorder)
        h.coordinator.setWeight(WorkoutWeight(kg: 22.5, unit: .kg))
        h.now = r0.addingTimeInterval(30)
        h.coordinator.setDone()
        h.now = r0.addingTimeInterval(60)
        h.coordinator.setDone()   // "b" logged without a weight
        XCTAssertEqual(h.coordinator.run?.phase, .allDone)
        h.now = r0.addingTimeInterval(90)
        await h.coordinator.endWorkout()
        XCTAssertEqual(recorder.ends, 1)
        XCTAssertNil(h.coordinator.run)
        let onDisk = await h.disk()
        XCTAssertEqual(onDisk.count, 1)
        XCTAssertEqual(onDisk.first?.closedAt, r0.addingTimeInterval(90))
        XCTAssertEqual(onDisk.first?.sets.count, 2)
        XCTAssertNil(onDisk.first?.sets.last?.weight, "a set logged without a weight is stored without one")
        await settle()
        let after = try XCTUnwrap(saved.workouts.first)
        XCTAssertEqual(after.items[0].weight, WorkoutWeight(kg: 22.5, unit: .kg), "132n: the last logged weight")
        XCTAssertNil(after.items[1].weight, "no weight logged: the row keeps none")
        XCTAssertEqual(after.savedAt, w.savedAt, "savedAt unchanged")
        XCTAssertEqual(after.items[0].reps, 10)
    }

    func testEndedByTheRecorderDirectlyClosesTheLog() async {
        let h = Harness()
        let recorder = FakeRunRecorder()
        await h.start(workout([item("a")]), recorder: recorder)
        h.now = r0.addingTimeInterval(20)
        h.coordinator.setDone()
        h.now = r0.addingTimeInterval(50)
        recorder.workoutStart = nil   // its own End, a device switch, the strap's own path
        await settle()
        XCTAssertNil(h.coordinator.run)
        let onDisk = await h.disk()
        XCTAssertEqual(onDisk.first?.closedAt, r0.addingTimeInterval(50))
        XCTAssertEqual(onDisk.first?.sets.count, 1)
    }

    func testARecorderPauseFreezesTheRestAndCancelsTheNotification() async {
        let h = Harness()
        let recorder = FakeRunRecorder()
        await h.start(workout([item("a", sets: 2, rest: 90)]), recorder: recorder)
        h.now = r0.addingTimeInterval(30)
        h.coordinator.setDone()
        XCTAssertEqual(h.notifier.scheduled, [r0.addingTimeInterval(120)])
        h.now = r0.addingTimeInterval(60)
        recorder.pause()   // the call-pause prompt or the recorder's own screen
        await settle()
        XCTAssertTrue(h.coordinator.run?.isPaused == true)
        XCTAssertEqual(h.notifier.cancels, 1)
        h.now = r0.addingTimeInterval(600)
        XCTAssertEqual(h.coordinator.run?.restRemaining(at: h.now) ?? 0, 60, accuracy: 0.001, "the rest is frozen")
        recorder.resume()
        await settle()
        XCTAssertEqual(h.notifier.scheduled.last, r0.addingTimeInterval(660), "moved by the pause")
    }

    func testTheNotificationIsScheduledOncePerRestAndCancelledInEachCase() async {
        let h = Harness()
        let recorder = FakeRunRecorder()
        let w = workout([item("a", sets: 3, rest: 60), item("b", sets: 2, rest: 60)])
        await h.start(w, recorder: recorder)
        XCTAssertEqual(h.notifier.asks, 1, "asked on the Start of a saved workout")
        XCTAssertTrue(h.notifier.scheduled.isEmpty)

        // Rest starts: scheduled once, ticks don't reschedule.
        h.now = r0.addingTimeInterval(30); h.coordinator.setDone()
        for s in 31...40 { h.now = r0.addingTimeInterval(Double(s)); h.coordinator.tick() }
        XCTAssertEqual(h.notifier.scheduled.count, 1)
        XCTAssertTrue(h.notifier.bodies[0].contains("a"), h.notifier.bodies[0])

        // Skip rest: cancelled.
        var cancels = h.notifier.cancels
        h.coordinator.skipRest()
        XCTAssertEqual(h.notifier.cancels, cancels + 1)

        // Change: moved (cancel, then one new).
        h.now = r0.addingTimeInterval(70); h.coordinator.setDone()
        cancels = h.notifier.cancels
        h.coordinator.adjustRest(by: 15)
        XCTAssertEqual(h.notifier.cancels, cancels + 1)
        XCTAssertEqual(h.notifier.scheduled.last, r0.addingTimeInterval(70 + 60 + 15))

        // Undo: cancelled.
        cancels = h.notifier.cancels
        h.coordinator.undo()
        XCTAssertEqual(h.notifier.cancels, cancels + 1)

        // Pause: cancelled.
        h.now = r0.addingTimeInterval(80); h.coordinator.setDone()
        cancels = h.notifier.cancels
        h.coordinator.pause()
        XCTAssertEqual(h.notifier.cancels, cancels + 1)
        h.coordinator.resume()

        // End: cancelled.
        cancels = h.notifier.cancels
        await h.coordinator.endWorkout()
        XCTAssertGreaterThan(h.notifier.cancels, cancels)
        let scheduledAfterEnd = h.notifier.scheduled.count
        h.coordinator.tick()
        XCTAssertEqual(h.notifier.scheduled.count, scheduledAfterEnd)
    }

    func testRestEndingByItselfBuzzesAndCancelsNothingExtra() async {
        let h = Harness()
        var buzzes = 0
        h.coordinator.buzz = { buzzes += 1 }
        let recorder = FakeRunRecorder()
        await h.start(workout([item("a", sets: 2, rest: 30)]), recorder: recorder)
        h.coordinator.setDone()
        h.now = r0.addingTimeInterval(31)
        h.coordinator.tick()
        XCTAssertEqual(buzzes, 1)
        XCTAssertEqual(h.coordinator.run?.phase, .exercise)
    }

    func testRecoverySavedKeepsTheLogDiscardedDeletesItNotNowLeavesItOpen() async {
        let h = Harness()
        let start = r0.addingTimeInterval(-3600)
        let entry = WorkoutSetLogEntry(device: .strap, workoutStart: start, savedWorkoutId: UUID(), savedWorkoutName: "x",
                                       planned: [], updatedAt: start)
        h.store.upsert(entry)
        // Not now: nothing happens, and the launch pass keeps it open because the alert may offer it again.
        h.recoverable = [(.strap, start)]
        await h.coordinator.launch()
        var onDisk = await h.disk()
        XCTAssertTrue(onDisk.first?.isOpen == true)
        // Saved: kept, closed.
        h.coordinator.recoverySaved(device: .strap, start: start.addingTimeInterval(0.4))
        onDisk = await h.disk()
        XCTAssertEqual(onDisk.count, 1)
        XCTAssertFalse(onDisk.first?.isOpen ?? true)
        // Discarded: deleted.
        h.coordinator.recoveryDiscarded(device: .strap, start: start)
        onDisk = await h.disk()
        XCTAssertTrue(onDisk.isEmpty)
    }

    func testAnOrphanIsClosedAtItsLastSetAtLaunch() async {
        let h = Harness()
        let start = r0.addingTimeInterval(-7200)
        let last = start.addingTimeInterval(600)
        let entry = WorkoutSetLogEntry(device: .ring, workoutStart: start, savedWorkoutId: UUID(), savedWorkoutName: "x",
                                       planned: [item("a")],
                                       sets: [WorkoutLoggedSet(rowId: UUID(), exerciseId: "a", name: "a", setNumber: 1,
                                                               reps: 10, seconds: nil, weight: nil, at: last)],
                                       updatedAt: last)
        h.store.upsert(entry)
        await h.coordinator.launch()
        let onDisk = await h.disk()
        XCTAssertEqual(onDisk.first?.closedAt, last)
        XCTAssertEqual(onDisk.first?.sets.count, 1, "nothing logged is lost")
    }

    func testANewWorkoutWhileAnOldLogIsOpenClosesTheOldOne() async {
        let h = Harness()
        let oldStart = r0.addingTimeInterval(-5000)
        h.store.upsert(WorkoutSetLogEntry(device: .ring, workoutStart: oldStart, savedWorkoutId: UUID(),
                                          savedWorkoutName: "old", planned: [], updatedAt: oldStart))
        let recorder = FakeRunRecorder()
        await h.start(workout([item("a")]), recorder: recorder)
        let onDisk = await h.disk()
        XCTAssertEqual(onDisk.count, 2)
        XCTAssertEqual(onDisk.first { $0.savedWorkoutName == "old" }?.closedAt, oldStart)
        XCTAssertTrue(onDisk.first { $0.savedWorkoutName == "Synthetic" }?.isOpen == true)
    }

    func testOneExerciseOneSetAndAnUnknownExerciseRunWithoutTrouble() async {
        let h = Harness()
        let recorder = FakeRunRecorder()
        let w = workout([item("not-in-any-bank", sets: 1, rest: 0)])
        let rowList = WorkoutRunRows.rows(for: w, library: ExerciseLibrary(preloaded: ExerciseBank(source: "s", commit: "c", license: "l", exercises: [])))
        XCTAssertEqual(rowList.first?.name, "not-in-any-bank", "the saved name stands in")
        let started = await h.coordinator.start(w, rows: rowList, recorder: recorder) { recorder.workoutStart = r0; return true }
        XCTAssertTrue(started)
        h.coordinator.setDone()
        XCTAssertEqual(h.coordinator.run?.phase, .allDone)
        h.coordinator.setDone()
        XCTAssertEqual(h.coordinator.run?.doneSets, 1, "never past the last set")
        XCTAssertNil(h.coordinator.run?.restNotificationDate)
    }

    func testTheRestNotificationTextFits() {
        let long = String(repeating: "Single-arm dumbbell row ", count: 2).trimmingCharacters(in: .whitespaces)
        var run = WorkoutRun(rows: [WorkoutRun.Row(item: item("a", sets: 10), name: long, perSide: true)])
        _ = run.logSet(at: r0)
        XCTAssertTrue(NotificationBudget.fits(WorkoutRunCopy.restOverTitle))
        XCTAssertTrue(NotificationBudget.fits(WorkoutRunCopy.restOverBody(run)), WorkoutRunCopy.restOverBody(run))
    }
}

// MARK: - The system notifier

@MainActor
final class SystemRestNotifierTests: XCTestCase {
    private final class Center {
        var status: UNAuthorizationStatus
        var requests = 0
        var added: [UNNotificationRequest] = []
        var removed = 0
        init(_ status: UNAuthorizationStatus) { self.status = status }
        var calls: SystemRestNotifier.Center {
            SystemRestNotifier.Center(authorizationStatus: { self.status },
                                      requestAuthorization: { self.requests += 1; self.status = .denied },
                                      add: { self.added.append($0) },
                                      remove: { _ in self.removed += 1 })
        }
    }

    func testPermissionIsAskedOnlyWhenNeverAskedAndAtMostOnce() async {
        let center = Center(.notDetermined)
        let notifier = SystemRestNotifier(center: center.calls)
        await notifier.askOnceIfNeverAsked()
        await notifier.askOnceIfNeverAsked()
        XCTAssertEqual(center.requests, 1)
        for status in [UNAuthorizationStatus.denied, .authorized, .provisional] {
            let other = Center(status)
            await SystemRestNotifier(center: other.calls).askOnceIfNeverAsked()
            XCTAssertEqual(other.requests, 0, "\(status.rawValue)")
        }
    }

    func testNothingIsScheduledWithoutPermission() async {
        let center = Center(.denied)
        let notifier = SystemRestNotifier(center: center.calls, now: { r0 })
        notifier.schedule(at: r0.addingTimeInterval(60), title: "t", body: "b")
        await settle()
        XCTAssertTrue(center.added.isEmpty)
    }

    func testOneRequestUnderOneIdentifierAndACancelStopsAPendingSchedule() async {
        let center = Center(.authorized)
        let notifier = SystemRestNotifier(center: center.calls, now: { r0 })
        notifier.schedule(at: r0.addingTimeInterval(60), title: "t", body: "b")
        await settle()
        XCTAssertEqual(center.added.map(\.identifier), [RestNotification.identifier])
        notifier.schedule(at: r0.addingTimeInterval(90), title: "t", body: "b")
        notifier.cancel()
        await settle()
        XCTAssertEqual(center.added.count, 1, "a cancel right after a schedule wins")
        XCTAssertGreaterThanOrEqual(center.removed, 1)
    }
}

// MARK: - Start

@MainActor
final class WorkoutRunStartGateTests: XCTestCase {
    private func context(recording: Bool = false, recovery: Bool = false, ready: Bool = true, noKey: Bool = false,
                         syncing: Bool = false, gate: Bool = true) -> WorkoutRunStart.Context {
        .init(recording: recording, recoveryWaiting: recovery, deviceReady: ready, strapWithoutKey: noKey,
              syncing: syncing, shortcutGateOpen: gate)
    }

    func testEveryReasonHasItsLine() {
        let cases: [(WorkoutRunStart.Context, WorkoutRunStartBlock)] = [
            (context(recording: true), .workoutRunning),
            (context(recovery: true), .interruptedWorkoutWaiting),
            (context(ready: false), .noDevice),
            (context(noKey: true), .strapNeedsKey),
            (context(syncing: true), .syncing),
            (context(gate: false), .workoutRunning),
        ]
        var lines = Set<String>()
        for (c, expected) in cases {
            XCTAssertEqual(WorkoutRunStart.block(c), expected)
            let line = WorkoutRunCopy.blocked(expected)
            XCTAssertFalse(line.isEmpty)
            lines.insert(line)
        }
        XCTAssertEqual(lines.count, 5)
        XCTAssertNil(WorkoutRunStart.block(context()))
    }

    func testTheDashboardStartsThroughTheShortcutsOwnGates() throws {
        let source = try String(contentsOf: iosRoot().appendingPathComponent("OpenCircuit/ContentView.swift"), encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "private func startSavedWorkout("))
        let body = String(source[start.lowerBound...].prefix(2200))
        XCTAssertTrue(body.contains("prepareShortcutWorkout(.strengthTraining, on: device)"))
        XCTAssertTrue(body.contains("savedWorkoutStartBlock == nil"))
        XCTAssertTrue(body.contains("openWorkoutSheet(device.linkTarget)"))
        let block = try XCTUnwrap(source.range(of: "private var savedWorkoutStartBlock"))
        let blockBody = String(source[block.lowerBound...].prefix(1400))
        XCTAssertTrue(blockBody.contains("shortcutGateOpen: workoutShortcutDeviceReady"))
        XCTAssertTrue(blockBody.contains("recoveryWaiting: workoutRecoveryAlertShowing"))
        XCTAssertTrue(source.contains(".concat(workoutRunHooks)"), "hung where workoutHooks is, not on body")
    }

    func testAStartRefusedAfterThePermissionQuestionLeavesNoRun() async {
        let h = Harness()
        let recorder = FakeRunRecorder()
        // The device went away while the question was up: the closure re-checks and refuses.
        let started = await h.coordinator.start(workout([item("a")]), rows: [], recorder: recorder) { false }
        XCTAssertFalse(started)
        XCTAssertNil(h.coordinator.run)
        XCTAssertFalse(h.coordinator.isStarting)
    }
}

// MARK: - Both simulated recorders

@MainActor
final class WorkoutRunLifecycleTests: XCTestCase {
    private var recorders: [StrapWorkoutRecorder] = []

    private func strapRecorder(health: RunHealth, journal: RunJournal? = nil) -> StrapWorkoutRecorder {
        let journal = journal ?? RunJournal()
        let suite = UserDefaults(suiteName: "run-lifecycle-\(UUID().uuidString)")!
        let source = RunHRSource()
        let recorder = StrapWorkoutRecorder(
            source: { source }, health: health, journal: journal, hrStore: { RunHRStore() },
            location: RunLocation(), liveActivity: nil,
            profile: { UserProfile(age: 40, weightKg: 70, heightCm: 175, sex: .male) }, indoorKeepAlive: { false },
            orphanStop: StrapWorkoutOrphanStop(suite), ownWindows: OwnWorkoutWindows(suite),
            autoTick: false, managesIdleTimer: false)
        recorder.selectedSport = .strengthTraining
        recorders.append(recorder)
        return recorder
    }

    private func startStrap(_ h: Harness, _ recorder: StrapWorkoutRecorder, _ w: SavedWorkout) async -> Bool {
        await h.coordinator.start(w, rows: rows(w), recorder: StrapRunRecorder(recorder)) {
            recorder.start()
            return recorder.isRecording
        }
    }

    func testStrapStartedByThePageAndEndedByThisScreen() async throws {
        let h = Harness()
        let health = RunHealth()
        let recorder = strapRecorder(health: health)
        let w = workout([item("a", sets: 1, rest: 0)])
        let started = await startStrap(h, recorder, w)
        XCTAssertTrue(started)
        let start = try XCTUnwrap(recorder.ledger?.start)
        XCTAssertTrue(h.coordinator.owns(device: .strap, start: start))
        h.coordinator.setDone()
        await h.coordinator.endWorkout()
        await settle()
        XCTAssertEqual(health.writes, 1, "the recorder saved as its own End does")
        XCTAssertNil(h.coordinator.run)
        let onDisk = await h.disk()
        XCTAssertFalse(onDisk.first?.isOpen ?? true)
        XCTAssertTrue(onDisk.first?.matches(device: .strap, start: start) == true)
        // The summary's section finds it by the summary's own start.
        if case .finished(let summary, _) = recorder.state {
            XCTAssertNotNil(h.store.entry(device: .strap, start: summary.summary.startDate))
        } else if case .measuringRecovery(let summary, _) = recorder.state {
            XCTAssertNotNil(h.store.entry(device: .strap, start: summary.summary.startDate))
        } else {
            XCTFail("the strap's summary is up: \(recorder.state)")
        }
    }

    func testStrapEndedByTheRecorderDirectlyOrADeviceSwitch() async {
        let h = Harness()
        let recorder = strapRecorder(health: RunHealth())
        _ = await startStrap(h, recorder, workout([item("a")]))
        h.coordinator.setDone()
        // ContentView's device switch calls exactly this (`strapWorkouts.end()`), as the strap screen's End does.
        await recorder.end()
        await settle()
        XCTAssertNil(h.coordinator.run)
        let onDisk = await h.disk()
        XCTAssertFalse(onDisk.first?.isOpen ?? true)
        XCTAssertEqual(onDisk.first?.sets.count, 1)
    }

    func testStrapRefusingToStartLeavesNoRun() async {
        let h = Harness()
        let recorder = strapRecorder(health: RunHealth())
        recorder.selectedSport = .strengthTraining
        let source = RunHRSource()
        source.canStreamHeartRate = false
        let refusing = StrapWorkoutRecorder(
            source: { source }, health: RunHealth(), journal: RunJournal(), hrStore: { nil }, location: RunLocation(),
            liveActivity: nil, autoTick: false, managesIdleTimer: false)
        let started = await startStrap(h, refusing, workout([item("a")]))
        XCTAssertFalse(started)
        XCTAssertNil(h.coordinator.run)
        let onDisk = await h.disk()
        XCTAssertTrue(onDisk.isEmpty)
        _ = recorder
    }

    func testStrapPauseFromItsOwnPathPausesTheRun() async {
        let h = Harness()
        let recorder = strapRecorder(health: RunHealth())
        _ = await startStrap(h, recorder, workout([item("a")]))
        recorder.pause()
        await settle()
        XCTAssertTrue(h.coordinator.run?.isPaused == true)
        recorder.resume()
        await settle()
        XCTAssertFalse(h.coordinator.run?.isPaused ?? true)
        await recorder.end()
    }

    #if targetEnvironment(simulator)
    func testRingStartedByThePageAndEndedByTheRecorderDirectly() async throws {
        let h = Harness()
        let manager = WorkoutSessionManager()
        let w = workout([item("a", sets: 2, rest: 0)])
        let started = await h.coordinator.start(w, rows: rows(w), recorder: RingRunRecorder(manager)) {
            manager.demoSeatActive(sport: .strengthTraining, elapsed: 0, bpm: 100, readings: 0,
                                   breakdown: WorkoutZoneBreakdown(warmUpSeconds: 0, fatBurnSeconds: 0, aerobicSeconds: 0,
                                                                   anaerobicSeconds: 0, extremeSeconds: 0),
                                   distanceMeters: nil, keepAliveUnavailable: false)
            return true
        }
        XCTAssertTrue(started)
        let start = try XCTUnwrap(manager.runWorkoutStart)
        XCTAssertTrue(h.coordinator.owns(device: .ring, start: start))
        h.coordinator.setDone()
        // (The simulated ring has no activity ledger, so its pause can't be driven here: the pause
        // path is covered by the fake recorder and the real strap recorder above.)
        manager.reset()   // the recorder leaves its workout on its own
        await settle()
        XCTAssertNil(h.coordinator.run)
        let onDisk = await h.disk()
        XCTAssertFalse(onDisk.first?.isOpen ?? true)
        XCTAssertEqual(onDisk.first?.sets.count, 1)
    }

    func testRingStaleHeartRateShowsNothing() {
        let manager = WorkoutSessionManager()
        manager.demoSeatActive(sport: .strengthTraining, elapsed: 0, bpm: 120, readings: 1,
                               breakdown: WorkoutZoneBreakdown(warmUpSeconds: 0, fatBurnSeconds: 0, aerobicSeconds: 0,
                                                               anaerobicSeconds: 0, extremeSeconds: 0),
                               distanceMeters: nil, keepAliveUnavailable: false)
        let adapter = RingRunRecorder(manager)
        XCTAssertEqual(adapter.heartRate, manager.currentHRIsStale ? nil : 120)
        XCTAssertNil(WorkoutRunHeartRate.shown(bpm: 120, isStale: true))
        XCTAssertNil(WorkoutRunHeartRate.shown(bpm: 120, isStale: false, linkDown: true))
        XCTAssertEqual(WorkoutRunHeartRate.shown(bpm: 120, isStale: false), 120)
        manager.reset()
    }
    #endif
}

// MARK: - Sources

final class WorkoutRunSourceTests: XCTestCase {
    private func read(_ path: String) throws -> String {
        try String(contentsOf: iosRoot().appendingPathComponent(path), encoding: .utf8)
    }

    func testTheRunFolderNeverTouchesHealth() throws {
        let dir = iosRoot().appendingPathComponent("OpenCircuit/WorkoutRun")
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".swift") }
        XCTAssertGreaterThanOrEqual(names.count, 8)
        for name in names {
            let body = try read("OpenCircuit/WorkoutRun/\(name)")
            for word in ["import HealthKit", "HKHealthStore", "HealthKitWriter", "HKWorkout"] {
                XCTAssertFalse(body.contains(word), "\(name) uses \(word)")
            }
        }
    }

    func testBothSheetsShowTheRunOnlyWhenItOwnsTheWorkout() throws {
        for path in ["OpenCircuit/WorkoutView.swift", "OpenCircuit/Helio/StrapWorkoutView.swift"] {
            let body = try read(path)
            XCTAssertTrue(body.contains("if runOwnsWorkout {\n                        WorkoutRunView(coordinator: .shared)\n                    } else {\n                        activeView"), path)
            XCTAssertTrue(body.contains("WorkoutRunSummarySets(device:"), path)
        }
    }

    func testHistoryDeletesTheLogAtBothDeleteSites() throws {
        let body = try read("OpenCircuit/WorkoutHistory/WorkoutHistoryScreens.swift")
        XCTAssertEqual(body.components(separatedBy: "WorkoutSetLogStore.shared.deleteLogs(ofWorkoutStartingAt: item.start)").count - 1, 2)
        XCTAssertEqual(body.components(separatedBy: "WorkoutDeleter(health: HealthKitWorkoutStore()).delete(").count - 1, 2)
    }

    func testTheResetKeepsTheSetLog() throws {
        let body = try read("OpenCircuit/Troubleshooting/SyncStateReset.swift")
        XCTAssertTrue(body.contains("Nor the set log (`WorkoutSetLogs.json`, decision 132o)"))
        let code = body.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined()
        XCTAssertFalse(code.contains("WorkoutSetLog"), "the reset has no way to the set log")
    }

    func testTheRestNotificationIsHiddenWhileTheRunScreenIsInFront() throws {
        let body = try read("OpenCircuit/AppDelegate.swift")
        XCTAssertTrue(body.contains("identifier == RestNotification.identifier"))
        XCTAssertTrue(body.contains("RestNotification.runScreenInFront"))
    }

    func testRecoveryAnswersReachTheLog() throws {
        let content = try read("OpenCircuit/ContentView.swift")
        XCTAssertTrue(content.contains("WorkoutRunCoordinator.shared.recoverySaved(device: .ring, start: recovered.start)"))
        XCTAssertTrue(content.contains("WorkoutRunCoordinator.shared.recoveryDiscarded(device: .ring, start: start)"))
        let strap = try read("OpenCircuit/Helio/StrapWorkoutView.swift")
        // The strap's buttons go through `StrapRecoveryAnswers`, which reads the start from the offer (review U1).
        XCTAssertTrue(strap.contains("StrapRecoveryAnswers.save(recoveryAlert, recorder: recorder, runs: .shared)"))
        XCTAssertTrue(strap.contains("StrapRecoveryAnswers.discard(recoveryAlert, recorder: recorder, runs: .shared)"))
        XCTAssertTrue(strap.contains("runs.recoverySaved(device: .strap, start: start)"))
        XCTAssertTrue(strap.contains("runs.recoveryDiscarded(device: .strap, start: start)"))
    }
}

// MARK: - Store

@MainActor
final class WorkoutSetLogStoreTests: XCTestCase {
    func testWritesLandInOrderAndHistoryDeleteRemovesBothDevices() async {
        let url = tempURL()
        let store = WorkoutSetLogStore(file: WorkoutSetLogFile(url: url))
        let start = r0
        var entry = WorkoutSetLogEntry(device: .ring, workoutStart: start, savedWorkoutId: UUID(), savedWorkoutName: "a",
                                       planned: [], updatedAt: start)
        for n in 1...20 {
            entry.sets.append(WorkoutLoggedSet(rowId: UUID(), exerciseId: "x", name: "x", setNumber: n, reps: n,
                                               seconds: nil, weight: nil, at: start.addingTimeInterval(Double(n))))
            store.upsert(entry)
        }
        await store.flush()
        var onDisk = await WorkoutSetLogFile(url: url).load()
        XCTAssertEqual(onDisk.first?.sets.count, 20, "the last write is the one on disk")
        store.upsert(WorkoutSetLogEntry(device: .strap, workoutStart: start.addingTimeInterval(0.5), savedWorkoutId: UUID(),
                                        savedWorkoutName: "b", planned: [], updatedAt: start))
        store.upsert(WorkoutSetLogEntry(device: .ring, workoutStart: start.addingTimeInterval(3600), savedWorkoutId: UUID(),
                                        savedWorkoutName: "c", planned: [], updatedAt: start))
        store.deleteLogs(ofWorkoutStartingAt: start)
        await store.flush()
        onDisk = await WorkoutSetLogFile(url: url).load()
        XCTAssertEqual(onDisk.map(\.savedWorkoutName), ["c"])
    }

    func testTheExportReadsTheSameFile() async {
        let url = tempURL()
        let store = WorkoutSetLogStore(file: WorkoutSetLogFile(url: url))
        store.upsert(WorkoutSetLogEntry(device: .ring, workoutStart: r0, savedWorkoutId: UUID(), savedWorkoutName: "a",
                                        planned: [], updatedAt: r0))
        await store.flush()
        XCTAssertEqual(WorkoutSetLogStore.readForExport(url: url).count, 1)
    }
}

private func iosRoot() -> URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
}
