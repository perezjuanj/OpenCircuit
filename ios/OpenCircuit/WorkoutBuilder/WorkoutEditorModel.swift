// The builder and editor's state (#504, decisions 131d to 131l). One model for the three ways in:
// build from the options (optionally from a typed message), start from scratch, or edit a saved
// workout. The options live in one sheet (`WorkoutOptionsView`); the text box only fills them.

import Foundation
import OpenCircuitKit
import SwiftUI

@MainActor
final class WorkoutEditorModel: ObservableObject {
    enum Mode: Equatable {
        case build
        case scratch
        case edit
    }

    enum Plan: Equatable {
        case needsGear
        case nothingFits(NothingFitsReason)
        case items
    }

    enum Reading: Equatable {
        case idle
        case reading
        case couldNotRead
    }

    let mode: Mode
    /// Stable for this editor: a second tap on Save replaces the same workout, never adds another.
    let workoutId: UUID
    private let createdAt: Date

    /// nil for a workout started from scratch (no options).
    @Published private(set) var request: WorkoutRequest?
    @Published var items: [WorkoutItem] = []
    @Published private(set) var plan: Plan = .items
    @Published private(set) var name: String = ""
    /// The person changed a row since the plan was built.
    @Published private(set) var edited = false
    @Published private(set) var reading: Reading = .idle
    @Published private(set) var lowRecoveryNote = false
    /// Decision 132p: the build came out short ("Only 3 exercises fit your options."). Cleared by any
    /// row change, after which the rows are the person's own.
    @Published private(set) var fewFit: Int?
    @Published private(set) var saving = false
    @Published var saveError: String?
    /// Changed options waiting for "Replace your changes?".
    @Published var pendingRequest: WorkoutRequest?
    @Published var pendingShuffle = false

    private var effortSetByPerson = false
    /// The waiting `pendingRequest` sets the effort: the low-Recovery line goes only once it applies.
    private var pendingSetsEffort = false
    /// The options the person chose while a message was read, even one changed back (review N3).
    /// nil while nothing is being read.
    private var chosenWhileReading: Set<WorkoutRequest.Field>?
    private var nameEditedByPerson = false
    /// The rows are still those of the saved workout this editor opened.
    private var rowsAreSaved = false
    private let store: SavedWorkoutStore
    private let library: ExerciseLibrary
    private let seed: () -> UInt64
    private let now: () -> Date
    private let defaults: UserDefaults

    init(mode: Mode, workout: SavedWorkout? = nil, store: SavedWorkoutStore? = nil,
         library: ExerciseLibrary? = nil, recoveryNeedsImprovement: Bool = false,
         defaults: UserDefaults = .standard,
         seed: @escaping () -> UInt64 = { UInt64.random(in: .min ... .max) },
         now: @escaping () -> Date = Date.init) {
        self.mode = mode
        self.store = store ?? .shared
        self.library = library ?? .shared
        self.seed = seed
        self.now = now
        self.defaults = defaults
        switch mode {
        case .edit:
            let w = workout ?? SavedWorkout(name: "", createdAt: now(), savedAt: now(), request: nil, items: [])
            workoutId = w.id
            createdAt = w.createdAt
            request = w.request
            items = w.items
            name = w.name
            nameEditedByPerson = true
            effortSetByPerson = true
            rowsAreSaved = true
            plan = .items
        case .scratch:
            workoutId = UUID()
            createdAt = now()
            request = nil
            plan = .items
        case .build:
            workoutId = UUID()
            createdAt = now()
            var start = WorkoutBuilderSettings.startRequest(defaults)
            // 131i: a low Recovery day starts at easier, with one line saying why, unless the person
            // set the effort.
            if recoveryNeedsImprovement {
                start.effort = .easier
                lowRecoveryNote = true
            }
            request = start
            rebuild(seed: seed())
        }
    }

    // MARK: Options

    var hasOptions: Bool { request != nil }

    /// The options changed. With row edits, it asks first (`pendingRequest`).
    func change(_ update: (inout WorkoutRequest) -> Void, effortTouched: Bool = false) {
        guard let current = request else { return }
        var next = pendingRequest ?? current
        let before = next
        update(&next)
        guard next != before else { return }
        chosenWhileReading?.formUnion(before.changedFields(to: next))
        // Changed back to what is on screen: nothing is left to replace.
        if next == current, pendingRequest != nil, !pendingShuffle { return cancelPending() }
        applyAskingFirst(next, setsEffort: effortTouched)
    }

    /// The effort was set by the person (or their message), and that change is now in effect.
    private func effortApplied() {
        effortSetByPerson = true
        lowRecoveryNote = false
    }

    /// The rows are the person's own: they changed one, or they come from a saved workout.
    private var rowsAreTheirs: Bool { (edited || rowsAreSaved) && !items.isEmpty }

    /// With the person's rows on screen the change waits behind "Replace your changes?"; the low-Recovery
    /// line stays until a change that sets the effort really applies (review N2).
    private func applyAskingFirst(_ next: WorkoutRequest, setsEffort: Bool) {
        if rowsAreTheirs {
            if pendingRequest == nil { pendingSetsEffort = false }
            pendingRequest = next
            pendingSetsEffort = pendingSetsEffort || setsEffort
        } else {
            if setsEffort { effortApplied() }
            apply(next)
        }
    }

    func confirmPending() {
        if let next = pendingRequest {
            if pendingSetsEffort { effortApplied() }
            apply(next)
        }
        if pendingShuffle { rebuildShuffled() }
        pendingRequest = nil
        pendingShuffle = false
        pendingSetsEffort = false
    }

    func cancelPending() {
        pendingRequest = nil
        pendingShuffle = false
        pendingSetsEffort = false
    }

    private func apply(_ next: WorkoutRequest) {
        request = next
        if mode != .scratch { WorkoutBuilderSettings.remember(next, defaults) }
        rebuild(seed: seed())
    }

    /// "Shuffle": a new draw away from the exercises on screen. With row edits, it asks first.
    func shuffle() {
        if rowsAreTheirs { pendingShuffle = true } else { rebuildShuffled() }
    }

    private func rebuildShuffled() {
        let onScreen = items.map(\.exerciseId)
        rebuild(seed: seed(), history: store.history.markingUsed(onScreen, at: now()), avoiding: Set(onScreen))
    }

    /// The bank wasn't loaded when a build was asked for: build when it is.
    private var buildWaitingForLibrary = false

    private func rebuild(seed: UInt64, history: RotationHistory? = nil, avoiding: Set<String> = []) {
        guard let request else { return }
        guard !library.exercises.isEmpty else {
            buildWaitingForLibrary = true
            plan = request.gear == nil ? .needsGear : .items
            return
        }
        buildWaitingForLibrary = false
        switch WorkoutPlanner.build(request, bank: library.exercises, history: history ?? store.history, seed: seed,
                                    weights: store.lastWeights, language: library.language, avoiding: avoiding) {
        case .needsGear:
            plan = .needsGear
            items = []
            fewFit = nil
        case .nothingFits(let reason):
            plan = .nothingFits(reason)
            items = []
            fewFit = nil
        case .workout(let list):
            plan = .items
            items = list
            fewFit = WorkoutPlanner.fewFit(list, askedMinutes: request.minutes, bank: library.byId)
        }
        edited = false
        rowsAreSaved = false
        if !nameEditedByPerson { name = WorkoutBuilderCopy.defaultName(request) }
    }

    /// Rebuilds once the bank has loaded (the screen may open before it).
    func libraryLoaded() {
        if buildWaitingForLibrary { rebuild(seed: seed()) }
    }

    // MARK: The exact path (decision 135)

    /// How the typed list was read: clamps, unread fragments, a count mismatch. Shown under the title.
    @Published private(set) var exactNotices: [String] = []

    /// Builds the message EXACTLY as written (decision 135): every row in order with its own numbers,
    /// nothing added, dropped, reordered or balanced. The planner's coaching rules do not run here.
    /// Needs the bank: the view calls it after `library.loaded()`.
    func buildExact(_ message: String) {
        let unit = WorkoutWeightUnit.unit(defaults.string(forKey: WorkoutWeightUnit.key))
        let output = ExactWorkoutMatch.build(ExactWorkoutText.parse(message), bank: library.exercises,
                                             language: library.language, fallbackUnit: unit)
        request = nil
        items = output.items
        plan = .items
        fewFit = nil
        lowRecoveryNote = false
        exactNotices = output.notices.map(WorkoutBuilderCopy.notice)
        if let name = output.name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            typeName(String(name.prefix(SavedWorkouts.nameLimit)))
        }
        edited = false
        rowsAreSaved = false
    }

    /// Replaces a kept-as-written row with the exercise the person picked, keeping their numbers (135g).
    func pick(_ item: WorkoutItem, exercise: Exercise) {
        update(ExactWorkoutMatch.pick(item, exercise: exercise, language: library.language))
    }

    // MARK: Text box (131j)

    func read(_ message: String, with reader: (any WorkoutRequestReader)?, timeout: Duration = WorkoutRequestReadingGlue.timeout) async {
        guard let reader, let asked = request else {
            reading = .couldNotRead
            return
        }
        reading = .reading
        chosenWhileReading = []
        let outcome = await WorkoutRequestReadingGlue.read(message, with: reader, timeout: timeout)
        let chosen = chosenWhileReading ?? []
        chosenWhileReading = nil
        // The screen closed meanwhile: a late answer changes nothing, not even the remembered equipment.
        guard !Task.isCancelled, let current = request else {
            reading = .idle
            return
        }
        switch outcome {
        case .success(let result):
            reading = .idle
            // An open "Replace your changes?" holds the person's own choice: the answer merges into it
            // and never overwrites it (review S2). Whatever they chose while it was read stays theirs,
            // even a choice changed back (N3).
            let base = pendingRequest ?? current
            let theirs = chosen.union(asked.changedFields(to: current)).union(current.changedFields(to: base))
            let next = result.applied(to: base).keeping(theirs, from: base)
            if pendingRequest != nil {
                pendingRequest = next
                pendingSetsEffort = pendingSetsEffort || result.statesEffort
            } else if next != current {
                applyAskingFirst(next, setsEffort: result.statesEffort)
            } else if result.statesEffort {
                effortApplied()
            }
        case .failure(.empty):
            reading = .idle
        case .failure(.couldNotRead):
            reading = .couldNotRead
        }
    }

    // MARK: Rows

    func update(_ item: WorkoutItem) {
        guard let i = items.firstIndex(where: { $0.id == item.id }), items[i] != item else { return }
        items[i] = item
        edited = true
        fewFit = nil
    }

    func remove(_ id: UUID) {
        items.removeAll { $0.id == id }
        edited = true
        fewFit = nil
    }

    func move(from source: IndexSet, to destination: Int) {
        items.move(fromOffsets: source, toOffset: destination)
        edited = true
        fewFit = nil
    }

    func swapOffers(for item: WorkoutItem) -> [Exercise] {
        WorkoutPlanner.swapOffers(for: item, in: items, request: request ?? WorkoutRequest(gear: Set(Gear.allCases)),
                                  bank: library.exercises, byId: library.byId, history: store.history)
    }

    func swap(_ item: WorkoutItem, to exercise: Exercise) {
        update(WorkoutPlanner.swapped(item, to: exercise, weights: store.lastWeights, language: library.language))
    }

    func add(_ exercise: Exercise) {
        items.append(WorkoutPlanner.newItem(exercise, effort: request?.effort ?? .normal, weights: store.lastWeights,
                                            language: library.language))
        edited = true
        fewFit = nil
        if plan != .items { plan = .items }
    }

    func addSuggestions() -> [Exercise] {
        guard let request else { return [] }
        return WorkoutPlanner.addSuggestions(for: items, request: request, bank: library.exercises,
                                             byId: library.byId, history: store.history)
    }

    func marks(for exercise: Exercise) -> [AddMark] {
        WorkoutPlanner.marks(for: exercise, in: items, request: request ?? WorkoutRequest(gear: nil),
                             bank: library.byId)
    }

    /// The person typed in the title. Until then the title follows the options. A title they clear goes
    /// back to following them, and `save()` never stores an empty one. A field that writes back the text
    /// it was given is not an edit.
    func typeName(_ new: String) {
        guard new != name else { return }
        name = new
        nameEditedByPerson = !new.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// What an empty title saves as; shown as its placeholder.
    var fallbackName: String { WorkoutBuilderCopy.defaultName(request) }

    var estimateMinutes: Int {
        Int((Double(WorkoutPlanner.estimateSeconds(items, bank: library.byId)) / 60).rounded())
    }

    var canSave: Bool { !items.isEmpty && !saving }

    // MARK: Save (131l)

    /// Saves once: a second tap while a save runs does nothing, and every save of this editor
    /// replaces the same workout (same id).
    @discardableResult
    func save() async -> Bool {
        guard canSave else { return false }
        saving = true
        defer { saving = false }
        let base = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? WorkoutBuilderCopy.defaultName(request) : name
        let finalName = SavedWorkouts.uniqueName(base, taken: store.workouts.filter { $0.id != workoutId }.map(\.name))
        let workout = SavedWorkout(id: workoutId, name: finalName, createdAt: createdAt, savedAt: now(),
                                   request: request, items: items)
        do {
            try await store.save(workout)
            if let request, mode == .build { WorkoutBuilderSettings.remember(request, defaults) }
            // Saved rows are the person's: a later change asks before replacing them (review S2).
            rowsAreSaved = true
            name = finalName
            saveError = nil
            return true
        } catch {
            saveError = store.message(for: error)
            return false
        }
    }
}
