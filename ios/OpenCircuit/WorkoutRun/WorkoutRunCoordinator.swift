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
    /// The latest clock reading, from every tick and action. Kept here because a tick without an event
    /// doesn't publish the run: it would redraw the screen four times a second.
    @ObservationIgnored private var lastSeen: Date?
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
            current = noted(current, at: at)
            current.pause(at: at)
            apply(current)
        } else if !recorder.isPaused && current.isPaused {
            current = noted(current, at: at)
            current.resume(at: at)
            apply(current)
        }
    }

    /// `run` as it stands at `at`: told of the latest reading first when the clock went backwards since,
    /// so a rest or a hold never gets longer (132q-4).
    private func noted(_ run: WorkoutRun, at: Date) -> WorkoutRun {
        var run = run
        if let lastSeen, at < lastSeen { run.noteClock(lastSeen) }
        lastSeen = at
        return run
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
        let at = now()
        let wentBack = lastSeen.map { at < $0 } ?? false
        current = noted(current, at: at)
        let events = current.tick(now: at)
        guard !events.isEmpty || wentBack else { return }
        apply(current)
        if !events.isEmpty { buzz() }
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
        lastSeen = nil
        weightEdit = nil
        countEdit = nil
    }

    private func carryWeights(_ closed: WorkoutSetLogEntry) {
        guard let savedWorkouts,
              let workout = savedWorkouts.workouts.first(where: { $0.id == closed.savedWorkoutId }),
              let updated = WorkoutSetLogs.carryWeights(closed, into: workout) else { return }
        Task { try? await savedWorkouts.save(updated) }
    }

    // MARK: Typed values (132q-1)

    /// What can be typed on the run screen.
    enum CountKind: Equatable { case reps, seconds }

    /// The weight being typed, with the row it belongs to (the row on screen when typing began).
    struct WeightEdit: Equatable {
        let rowId: UUID
        var draft: WeightDraft
        let locale: Locale
    }

    /// Reps or seconds being typed, with the row they belong to.
    struct CountEdit: Equatable {
        let rowId: UUID
        let kind: CountKind
        var text: String
        var problem: TypedValue.Problem?
        let locale: Locale
    }

    /// The open weight field, if any. The screen draws it from here, so it survives Minimize.
    var weightEdit: WeightEdit?
    /// The open reps or seconds field, if any.
    var countEdit: CountEdit?

    /// Opens the weight field of `rowId` with its draft's weight.
    func beginWeight(for rowId: UUID, unit: WeightUnit, locale: Locale) {
        guard let run, weightEdit?.rowId != rowId else { return }
        if weightEdit != nil { _ = commitWeight() }
        weightEdit = WeightEdit(rowId: rowId, draft: WeightDraft(saved: run.draft(rowId).weight, unit: unit, locale: locale),
                                locale: locale)
    }

    /// Opens the reps or seconds field of `rowId` with its draft's value.
    func beginCount(_ kind: CountKind, for rowId: UUID, locale: Locale) {
        guard let run, let row = run.rows.first(where: { $0.id == rowId }), countEdit?.rowId != rowId else { return }
        if countEdit != nil { _ = commitCount() }
        let draft = run.draft(rowId)
        let value = kind == .reps ? (draft.reps ?? row.item.reps ?? 0) : (draft.seconds ?? row.item.holdSeconds ?? 0)
        countEdit = CountEdit(rowId: rowId, kind: kind, text: String(value), problem: nil, locale: locale)
    }

    /// Saves the typed weight to the row it belongs to and closes the field. An invalid value keeps the
    /// field open with its problem and returns false.
    @discardableResult
    func commitWeight() -> Bool {
        guard var edit = weightEdit else { return true }
        let saved = edit.draft.commit(locale: edit.locale)
        guard edit.draft.problem == nil else {
            weightEdit = edit
            return false
        }
        weightEdit = nil
        mutate { $0.setDraftWeight(saved, for: edit.rowId) }
        return true
    }

    /// Saves the typed reps or seconds to the row they belong to and closes the field. An invalid value
    /// keeps the field open with its problem and returns false.
    @discardableResult
    func commitCount() -> Bool {
        guard var edit = countEdit else { return true }
        let range = edit.kind == .reps ? WorkoutItem.repRange : WorkoutItem.holdRange
        switch RunTypedCount.parse(edit.text, range: range, locale: edit.locale) {
        case .success(let n):
            countEdit = nil
            switch edit.kind {
            case .reps: mutate { $0.setDraftReps(n, for: edit.rowId) }
            case .seconds: mutate { $0.setDraftSeconds(n, for: edit.rowId) }
            }
            return true
        case .failure(let problem):
            edit.problem = problem
            countEdit = edit
            return false
        }
    }

    /// Every action on the run screen calls this first: what is in the fields goes to the rows it
    /// belongs to, never to the row that is current afterwards. False (and nothing done) while a field
    /// holds an invalid value: it stays open and shows its problem.
    @discardableResult
    func commitEdits() -> Bool {
        let weight = commitWeight()
        let count = commitCount()
        return weight && count
    }

    /// The unit setting flipped while the weight was being typed: what was typed is saved in the old
    /// unit (or cleared when it can't be read), then the field shows the new unit.
    func weightUnitChanged(to unit: WeightUnit) {
        guard var edit = weightEdit else { return }
        let saved = edit.draft.unitChanged(to: unit, locale: edit.locale)
        weightEdit = edit
        if edit.draft.problem == nil { mutate { $0.setDraftWeight(saved, for: edit.rowId) } }
    }

    // MARK: Actions (the run screen)

    /// The current row's weight (the demo screens and tests; the screen's steppers go through
    /// `stepWeight` and the typed-value path, which name their row).
    func setWeight(_ weight: WorkoutWeight?) {
        guard let id = run?.currentRow?.id else { return }
        mutate { $0.setDraftWeight(weight, for: id) }
    }

    /// Minus or plus on the weight of `rowId`: a value being typed is saved first and stepped from.
    func stepWeight(up: Bool, for rowId: UUID, unit: WeightUnit) {
        guard commitEdits(), let run else { return }
        let weight = run.draft(rowId).weight
        let next = up ? WorkoutWeightStep.up(weight, unit: unit) : WorkoutWeightStep.down(weight, unit: unit)
        mutate { $0.setDraftWeight(next, for: rowId) }
    }

    /// Minus or plus on the reps or seconds of `rowId`.
    func stepCount(_ kind: CountKind, by delta: Int, for rowId: UUID) {
        guard commitEdits(), let run, let row = run.rows.first(where: { $0.id == rowId }) else { return }
        let draft = run.draft(rowId)
        switch kind {
        case .reps:
            let range = WorkoutItem.repRange
            let value = min(range.upperBound, max(range.lowerBound, (draft.reps ?? row.item.reps ?? 0) + delta))
            mutate { $0.setDraftReps(value, for: rowId) }
        case .seconds:
            let range = WorkoutItem.holdRange
            let value = min(range.upperBound, max(range.lowerBound, (draft.seconds ?? row.item.holdSeconds ?? 0) + delta))
            mutate { $0.setDraftSeconds(value, for: rowId) }
        }
    }

    /// "Set done": a hold logs the seconds really held, anything else the draft.
    func setDone() {
        guard commitEdits() else { return }
        let at = now()
        if case .hold = run?.phase {
            mutate { _ = $0.finishHold(at: at) }
        } else {
            mutate { _ = $0.logSet(at: at) }
        }
    }

    func startHold() { guard commitEdits() else { return }; let at = now(); mutate { _ = $0.startHold(at: at) } }
    func skipRest() { guard commitEdits() else { return }; let at = now(); mutate { $0.skipRest(at: at) } }
    func adjustRest(by seconds: Int) { guard commitEdits() else { return }; let at = now(); mutate { $0.adjustRest(by: seconds, at: at) } }
    func skipExercise() { guard commitEdits() else { return }; let at = now(); mutate { $0.skipExercise(at: at) } }
    func jump(to rowId: UUID) { guard commitEdits() else { return }; let at = now(); mutate { _ = $0.jump(to: rowId, at: at) } }

    /// Undo takes back the last logged set and puts the steppers back as they were before it; a value
    /// typed since is the person's newest word for its row, so it is put back on that row afterwards.
    func undo() {
        let typedWeightRow = weightEdit?.rowId
        let typedCount = countEdit.map { ($0.rowId, $0.kind) }
        guard commitEdits(), var next = run else { return }
        let typed = next
        let at = now()
        next = noted(next, at: at)
        guard next.undo(at: at) != nil else { return }
        if let id = typedWeightRow { next.setDraftWeight(typed.draft(id).weight, for: id) }
        if let count = typedCount {
            let (id, kind) = count
            if kind == .reps { next.setDraftReps(typed.draft(id).reps, for: id) } else { next.setDraftSeconds(typed.draft(id).seconds, for: id) }
        }
        apply(next)
    }

    /// The run screen's Pause and Resume act on the recorder, as its own screen's do; the run follows.
    func pause() {
        guard commitEdits() else { return }
        recorder?.pause()
        reconcile()
    }

    func resume() {
        guard commitEdits() else { return }
        recorder?.resume()
        reconcile()
    }

    /// Minimize (the sheet's toolbar): what is typed is saved first; false keeps the screen up while a
    /// field holds an invalid value.
    func prepareToMinimize() -> Bool { commitEdits() }

    /// End from the run screen, after the hold and the confirmation: the recorder ends its workout as
    /// its own End does, and the run follows. The screen calls `commitEdits()` before it asks.
    func endWorkout() async {
        guard let recorder, commitEdits() else { return }
        await recorder.end()
        reconcile()
    }

    private func mutate(_ change: (inout WorkoutRun) -> Void) {
        guard var current = run else { return }
        current = noted(current, at: now())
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

    /// At launch: a leftover rest notification goes, and entries whose workout is gone are closed at
    /// their last set. A workout an alert may still offer keeps its entry open, so "Not now" leaves it
    /// open.
    func launch() async {
        // A "Rest is over" a killed run left pending would fire for a run that no longer exists (132i).
        if run == nil { notifier.cancel() }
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
