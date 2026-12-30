// The run of a saved workout over a running Strength workout (#504, decision 132). The Kit's pure
// `WorkoutRun` holds the state; this layer links it to the recorder that really started (by device and
// start date), writes the set log after every set, skip and undo, keeps the one rest notification in
// step, buzzes when a rest or a hold reaches zero, and closes the log at ANY end of the workout,
// whoever ended it: the run screen, the recorder's own screen, a device switch, the strap's own path.
// The recorders don't change (132a). Nothing here reads or writes Apple Health.

import Foundation
import Observation
import OpenCircuitKit
import UIKit

@MainActor
@Observable
final class WorkoutRunCoordinator {
    static let shared: WorkoutRunCoordinator = {
        #if DEBUG && targetEnvironment(simulator)
        if let notifier = DemoWorkoutRun.notifierIfRequested() { return WorkoutRunCoordinator(store: .shared, notifier: notifier) }
        #endif
        return WorkoutRunCoordinator(store: .shared, notifier: SystemRestNotifier())
    }()

    /// The run, while it belongs to the running workout.
    private(set) var run: WorkoutRun?
    /// The open log entry of that run.
    private(set) var entry: WorkoutSetLogEntry?
    @ObservationIgnored private(set) var recorder: (any WorkoutRunRecording)?

    @ObservationIgnored let store: WorkoutSetLogStore
    @ObservationIgnored let notifier: any RestNotifying
    @ObservationIgnored var now: () -> Date = Date.init
    /// The buzz at the end of a rest or a hold.
    @ObservationIgnored var buzz: () -> Void = {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }
    /// The saved workouts, for 132n (rows take their last logged weight). nil in tests that don't care.
    @ObservationIgnored var savedWorkouts: SavedWorkoutStore? = .shared
    /// Workouts an "Interrupted workout" alert may still offer: their entries stay open (132l).
    @ObservationIgnored var recoverableStarts: @MainActor () -> [(WorkoutRunDevice, Date)] = { WorkoutRunCoordinator.recoverableOnDisk() }
    /// The rest end the pending notification is for.
    @ObservationIgnored private(set) var scheduledRestEnd: Date?
    @ObservationIgnored private var loop: Task<Void, Never>?
    private var starting = false
    /// True while a change of the recorder is being watched.
    @ObservationIgnored private var observing = false

    init(store: WorkoutSetLogStore, notifier: any RestNotifying) {
        self.store = store
        self.notifier = notifier
    }

    // MARK: Linking

    /// Whether the running workout `start` on `device` has this run (132d): the sheets show the run
    /// screen only then, so a workout started the old way looks as before.
    func owns(device: WorkoutRunDevice, start: Date?) -> Bool {
        guard let start, let entry, run != nil else { return false }
        return entry.matches(device: device, start: start)
    }

    /// True while a Start is between its tap and its answer: a second tap does nothing (132c).
    var isStarting: Bool { starting }

    /// Starts a run of `workout` on a workout `startRecorder` begins. No run and no log unless the
    /// recorder really started (132c); false otherwise. A second call while one is starting is refused.
    @discardableResult
    func start(_ workout: SavedWorkout, rows: [WorkoutRun.Row], recorder: any WorkoutRunRecording,
               startRecorder: () -> Bool) async -> Bool {
        guard !starting, run == nil, !recorder.isRecording else { return false }
        starting = true
        defer { starting = false }
        await notifier.askOnceIfNeverAsked()
        guard startRecorder(), let start = recorder.workoutStart else { return false }
        begin(workout, rows: rows, recorder: recorder, start: start)
        return true
    }

    private func begin(_ workout: SavedWorkout, rows: [WorkoutRun.Row], recorder: any WorkoutRunRecording, start: Date) {
        // An open entry whose workout is gone is closed at its last set (132l) before the new one opens.
        store.closeOrphans(keepOpen: recoverableStarts())
        let at = now()
        let next = WorkoutRun(rows: rows, lastWeights: WorkoutSetLogs.lastWeights(store.entries))
        let opened = WorkoutSetLogEntry(device: recorder.device, workoutStart: start, savedWorkoutId: workout.id,
                                        savedWorkoutName: workout.name, planned: workout.items, updatedAt: at)
        self.recorder = recorder
        run = next
        entry = opened
        store.upsert(opened)
        if recorder.isPaused { mutate { $0.pause(at: at) } }
        observeRecorder()
        startLoop()
    }

    /// Follows the recorder: its pause and resume (its own screen, the call-pause prompt) pause and
    /// resume the run, and any end of its workout ends the run and closes the log.
    func reconcile() {
        guard let recorder, let entry, var current = run else { return }
        guard let start = recorder.workoutStart, entry.matches(device: recorder.device, start: start) else {
            finish()
            return
        }
        let at = now()
        if recorder.isPaused && !current.isPaused {
            current.pause(at: at)
            apply(current)
        } else if !recorder.isPaused && current.isPaused {
            current.resume(at: at)
            apply(current)
        }
    }

    private func observeRecorder() {
        guard let recorder, !observing else { return }
        observing = true
        withObservationTracking {
            _ = recorder.workoutStart
            _ = recorder.isPaused
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.observing = false
                self.reconcile()
                if self.run != nil { self.observeRecorder() }
            }
        }
    }

    private func startLoop() {
        loop?.cancel()
        loop = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, self.run != nil else { return }
                self.tick()
            }
        }
    }

    /// Follows the clock (and the recorder, in case a change went unobserved).
    func tick() {
        reconcile()
        guard var current = run else { return }
        let events = current.tick(now: now())
        guard !events.isEmpty else { return }
        apply(current)
        buzz()
    }

    /// Ends the run: the log is written one last time and closed, the notification goes, and the saved
    /// workout's rows take the weight of their last logged set (132n).
    private func finish() {
        let at = now()
        loop?.cancel()
        loop = nil
        notifier.cancel()
        scheduledRestEnd = nil
        if var closing = entry, let current = run {
            closing.record(current, at: at)
            store.upsert(closing)
            store.close(device: closing.device, start: closing.workoutStart, at: at)
            carryWeights(closing)
        }
        run = nil
        entry = nil
        recorder = nil
    }

    private func carryWeights(_ closed: WorkoutSetLogEntry) {
        guard let savedWorkouts,
              let workout = savedWorkouts.workouts.first(where: { $0.id == closed.savedWorkoutId }),
              let updated = WorkoutSetLogs.carryWeights(closed, into: workout) else { return }
        Task { try? await savedWorkouts.save(updated) }
    }

    // MARK: Actions (the run screen)

    func setWeight(_ weight: WorkoutWeight?) {
        guard let id = run?.currentRow?.id else { return }
        mutate { $0.setDraftWeight(weight, for: id) }
    }

    func setReps(_ reps: Int?) {
        guard let id = run?.currentRow?.id else { return }
        mutate { $0.setDraftReps(reps, for: id) }
    }

    func setSeconds(_ seconds: Int?) {
        guard let id = run?.currentRow?.id else { return }
        mutate { $0.setDraftSeconds(seconds, for: id) }
    }

    /// "Set done": a hold logs the seconds really held, anything else the draft.
    func setDone() {
        let at = now()
        if case .hold = run?.phase {
            mutate { _ = $0.finishHold(at: at) }
        } else {
            mutate { _ = $0.logSet(at: at) }
        }
    }

    func startHold() { let at = now(); mutate { _ = $0.startHold(at: at) } }
    func skipRest() { let at = now(); mutate { $0.skipRest(at: at) } }
    func adjustRest(by seconds: Int) { let at = now(); mutate { $0.adjustRest(by: seconds, at: at) } }
    func skipExercise() { let at = now(); mutate { $0.skipExercise(at: at) } }
    func jump(to rowId: UUID) { let at = now(); mutate { _ = $0.jump(to: rowId, at: at) } }
    func undo() { let at = now(); mutate { _ = $0.undo(at: at) } }

    /// The run screen's Pause and Resume act on the recorder, as its own screen's do; the run follows.
    func pause() {
        recorder?.pause()
        reconcile()
    }

    func resume() {
        recorder?.resume()
        reconcile()
    }

    /// End from the run screen, after the hold and the confirmation: the recorder ends its workout as
    /// its own End does, and the run follows.
    func endWorkout() async {
        guard let recorder else { return }
        await recorder.end()
        reconcile()
    }

    private func mutate(_ change: (inout WorkoutRun) -> Void) {
        guard var current = run else { return }
        change(&current)
        apply(current)
    }

    /// Publishes the run's new state, writes the log when its sets or skips changed (after EVERY set,
    /// skip and undo, 132k), and moves, schedules or cancels the notification.
    private func apply(_ next: WorkoutRun) {
        let before = run
        run = next
        if before?.logged != next.logged || before?.skipped != next.skipped, var open = entry {
            open.record(next, at: now())
            entry = open
            store.upsert(open)
        }
        syncNotification()
    }

    private func syncNotification() {
        let change = RestNotificationPlan.change(from: scheduledRestEnd, to: run?.restNotificationDate)
        if change.cancel { notifier.cancel() }
        if let date = change.schedule, let run {
            notifier.schedule(at: date, title: WorkoutRunCopy.restOverTitle, body: WorkoutRunCopy.restOverBody(run))
        }
        scheduledRestEnd = run?.restNotificationDate
    }

    // MARK: Recovery and launch (132l)

    /// "Save to Health" on an interrupted workout: its log is kept, and closed.
    func recoverySaved(device: WorkoutRunDevice, start: Date?) {
        guard let start else { return }
        store.close(device: device, start: start, at: now())
    }

    /// "Discard": the workout is gone, and so is its log.
    func recoveryDiscarded(device: WorkoutRunDevice, start: Date?) {
        guard let start else { return }
        store.delete(device: device, start: start)
    }

    /// At launch: entries whose workout is gone are closed at their last set. A workout an alert may
    /// still offer keeps its entry open, so "Not now" leaves it open.
    func launch() async {
        if !store.loaded { await store.load() }
        var keep = recoverableStarts()
        if let entry, run != nil { keep.append((entry.device, entry.workoutStart)) }
        store.closeOrphans(keepOpen: keep)
        await store.flush()
    }

    /// The ring's crash snapshot and the strap's journal and parked workouts, read from disk.
    static func recoverableOnDisk() -> [(WorkoutRunDevice, Date)] {
        var out: [(WorkoutRunDevice, Date)] = []
        if let ring = WorkoutSessionManager.persistedSessionSnapshot?.startDate { out.append((.ring, ring)) }
        let journal = StrapWorkoutFileJournal()
        let strap = [journal.loadJournal()].compactMap { $0 } + journal.loadParked().map(\.journal)
        out.append(contentsOf: strap.map { (WorkoutRunDevice.strap, $0.ledger.start) })
        return out
    }
}
