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
    @Published private(set) var saving = false
    @Published var saveError: String?
    /// Changed options waiting for "Replace your changes?".
    @Published var pendingRequest: WorkoutRequest?
    @Published var pendingShuffle = false

    private var effortSetByPerson = false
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
        guard var next = request else { return }
        update(&next)
        guard next != request else { return }
        if effortTouched {
            effortSetByPerson = true
            lowRecoveryNote = false
        }
        applyAskingFirst(next)
    }

    /// The rows are the person's own: they changed one, or they come from a saved workout.
    private var rowsAreTheirs: Bool { (edited || rowsAreSaved) && !items.isEmpty }

    private func applyAskingFirst(_ next: WorkoutRequest) {
        if rowsAreTheirs { pendingRequest = next } else { apply(next) }
    }

    func confirmPending() {
        if let next = pendingRequest { apply(next) }
        if pendingShuffle { rebuildShuffled() }
        pendingRequest = nil
        pendingShuffle = false
    }

    func cancelPending() {
        pendingRequest = nil
        pendingShuffle = false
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
        case .nothingFits(let reason):
            plan = .nothingFits(reason)
            items = []
        case .workout(let list):
            plan = .items
            items = list
        }
        edited = false
        rowsAreSaved = false
        if !nameEditedByPerson { name = WorkoutBuilderCopy.defaultName(request) }
    }

    /// Rebuilds once the bank has loaded (the screen may open before it).
    func libraryLoaded() {
        if buildWaitingForLibrary { rebuild(seed: seed()) }
    }

    // MARK: Text box (131j)

    func read(_ message: String, with reader: (any WorkoutRequestReader)?, timeout: Duration = WorkoutRequestReadingGlue.timeout) async {
        guard let reader, let asked = request else {
            reading = .couldNotRead
            return
        }
        reading = .reading
        let outcome = await WorkoutRequestReadingGlue.read(message, with: reader, timeout: timeout)
        // The screen closed meanwhile: a late answer changes nothing, not even the remembered equipment.
        guard !Task.isCancelled, let current = request else {
            reading = .idle
            return
        }
        switch outcome {
        case .success(let result):
            reading = .idle
            if result.statesEffort {
                effortSetByPerson = true
                lowRecoveryNote = false
            }
            let next = result.applied(to: current).keeping(changesFrom: asked, to: current)
            if next != request { applyAskingFirst(next) }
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
    }

    func remove(_ id: UUID) {
        items.removeAll { $0.id == id }
        edited = true
    }

    func move(from source: IndexSet, to destination: Int) {
        items.move(fromOffsets: source, toOffset: destination)
        edited = true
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
            name = finalName
            saveError = nil
            return true
        } catch {
            saveError = store.message(for: error)
            return false
        }
    }
}
