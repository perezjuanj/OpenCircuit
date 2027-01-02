// Editing one row (#504, decision 131k and the typed-value rules): sets, reps or hold, weight and rest.
// Typed values live in a draft and are saved on focus loss, Return and leaving the screen, never per
// keystroke, parsed with the view's locale (the whole text must be a number). A unit flip saves or
// clears the draft before the other unit shows (`WeightDraft`).

import OpenCircuitKit
import SwiftUI

struct WorkoutRowEditor: View {
    let original: WorkoutItem
    let unit: WeightUnit
    var onSave: (WorkoutItem) -> Void
    var onRemove: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @ObservedObject private var library = ExerciseLibrary.shared
    @State private var item: WorkoutItem
    @State private var weight: WeightDraft
    @State private var repsText: String
    @State private var repsProblem: TypedValue.Problem?
    /// One draft per set for a row with per-set weights (135b); empty otherwise.
    @State private var perSetWeights: [WeightDraft]
    /// One text per set for a row with per-set reps; empty otherwise.
    @State private var perSetRepsTexts: [String]
    @State private var perSetRepsProblem: TypedValue.Problem?
    @FocusState private var focus: Field?

    private enum Field: Hashable { case reps, weight, perSetWeight(Int), perSetReps(Int) }

    init(item: WorkoutItem, unit: WeightUnit, onSave: @escaping (WorkoutItem) -> Void, onRemove: @escaping () -> Void) {
        self.original = item
        self.unit = unit
        self.onSave = onSave
        self.onRemove = onRemove
        _item = State(initialValue: item)
        _weight = State(initialValue: WeightDraft(saved: item.weight, unit: unit, locale: .current))
        _repsText = State(initialValue: item.reps.map(String.init) ?? "")
        _perSetWeights = State(initialValue: (item.perSetWeights ?? []).map {
            WeightDraft(saved: $0, unit: unit, locale: .current)
        })
        _perSetRepsTexts = State(initialValue: (item.perSetReps ?? []).map(String.init))
    }

    private var exercise: Exercise? { library.exercise(item.exerciseId) }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    ExerciseStill(exerciseId: item.exerciseId, size: 64)
                    Text(library.name(of: item)).font(.headline)
                }
                if exercise != nil {
                    NavigationLink(WorkoutBuilderCopy.exerciseInfo, value: ExerciseRoute(id: item.exerciseId))
                        .frame(minHeight: 44)
                }
            }
            Section {
                Stepper(value: $item.sets, in: WorkoutItem.setRange) {
                    LabeledContent(WorkoutBuilderCopy.sets, value: String(item.sets))
                }
                .frame(minHeight: 44)
                if let hold = item.holdSeconds {
                    Stepper(value: Binding(get: { hold }, set: { item.holdSeconds = $0 }),
                            in: WorkoutItem.holdRange, step: 5) {
                        LabeledContent(WorkoutBuilderCopy.hold, value: WorkoutBuilderCopy.seconds(hold))
                    }
                    .frame(minHeight: 44)
                } else if item.perSetReps != nil {
                    // Per-set reps (135b): each set has its own target.
                    ForEach(perSetRepsTexts.indices, id: \.self) { i in
                        LabeledContent(WorkoutBuilderCopy.setField(i + 1)) {
                            TextField(WorkoutBuilderCopy.reps, text: $perSetRepsTexts[i])
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing)
                                .focused($focus, equals: .perSetReps(i))
                                .onSubmit { commitPerSetReps(i) }
                                .accessibilityLabel("\(WorkoutBuilderCopy.reps), \(WorkoutBuilderCopy.setField(i + 1))") // i18n: machine
                        }
                        .frame(minHeight: 44)
                    }
                    if let perSetRepsProblem {
                        Text(WorkoutBuilderCopy.repsProblem(perSetRepsProblem)).font(.footnote).foregroundStyle(.orange)
                    }
                    Text(WorkoutBuilderCopy.differentRepsFootnote).font(.footnote).foregroundStyle(.secondary)
                } else {
                    LabeledContent(WorkoutBuilderCopy.reps) {
                        TextField(WorkoutBuilderCopy.reps, text: $repsText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .focused($focus, equals: .reps)
                            .onSubmit(commitReps)
                            .accessibilityLabel(WorkoutBuilderCopy.reps)
                    }
                    .frame(minHeight: 44)
                    if let repsProblem {
                        Text(WorkoutBuilderCopy.repsProblem(repsProblem)).font(.footnote).foregroundStyle(.orange)
                    }
                }
                Stepper(value: $item.restSeconds, in: WorkoutItem.restRange, step: 15) {
                    LabeledContent(WorkoutBuilderCopy.rest, value: WorkoutBuilderCopy.seconds(item.restSeconds))
                }
                .frame(minHeight: 44)
            }
            if item.perSetWeights != nil {
                // Per-set weights (135b): each set has its own, shown and edited one per set.
                Section {
                    ForEach(perSetWeights.indices, id: \.self) { i in
                        LabeledContent("\(WorkoutBuilderCopy.setField(i + 1)) · \(WorkoutBuilderCopy.weightField(perSetWeights[i].unit))") { // i18n: machine
                            TextField(WorkoutBuilderCopy.addWeight, text: $perSetWeights[i].text)
                                .keyboardType(.decimalPad)
                                .multilineTextAlignment(.trailing)
                                .focused($focus, equals: .perSetWeight(i))
                                .onSubmit { commitPerSetWeight(i) }
                                .accessibilityLabel("\(WorkoutBuilderCopy.weightField(perSetWeights[i].unit)), \(WorkoutBuilderCopy.setField(i + 1))") // i18n: machine
                        }
                        .frame(minHeight: 44)
                        if let problem = perSetWeights[i].problem {
                            Text(WorkoutBuilderCopy.weightProblem(problem)).font(.footnote).foregroundStyle(.orange)
                        }
                    }
                } footer: {
                    Text(WorkoutBuilderCopy.differentWeightsFootnote)
                }
            } else if exercise?.takesWeight == true || item.weight != nil || item.bodyweight == true {
                Section {
                    if item.bodyweight == true {
                        // The text said bodyweight (135b): no weight is asked for; typing one replaces it.
                        LabeledContent(WorkoutBuilderCopy.weight, value: WorkoutBuilderCopy.bodyweight)
                            .frame(minHeight: 44)
                    }
                    LabeledContent(WorkoutBuilderCopy.weightField(weight.unit)) {
                        TextField(WorkoutBuilderCopy.addWeight, text: $weight.text)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .focused($focus, equals: .weight)
                            .onSubmit(commitWeight)
                            .accessibilityLabel(WorkoutBuilderCopy.weightField(weight.unit))
                    }
                    .frame(minHeight: 44)
                    if let problem = weight.problem {
                        Text(WorkoutBuilderCopy.weightProblem(problem)).font(.footnote).foregroundStyle(.orange)
                    }
                } footer: {
                    Text(WorkoutBuilderCopy.weightFootnote)
                }
            }
            Section {
                Button(WorkoutBuilderCopy.remove, role: .destructive) { onRemove() }
                    .frame(minHeight: 44)
            }
        }
        .navigationTitle(WorkoutBuilderCopy.editorTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(WorkoutBuilderCopy.done) { dismiss() }
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button(WorkoutBuilderCopy.done) { focus = nil }
            }
        }
        .navigationDestination(for: ExerciseRoute.self) { ExercisePageView(exerciseId: $0.id) }
        // Focus loss saves the field that lost it.
        .onChange(of: focus) { old, _ in
            switch old {
            case .reps: commitReps()
            case .weight: commitWeight()
            case .perSetWeight(let i): commitPerSetWeight(i)
            case .perSetReps(let i): commitPerSetReps(i)
            case nil: break
            }
        }
        // The unit setting flipped while this screen is open: save or clear first.
        .onChange(of: unit) { _, newUnit in
            if item.perSetWeights != nil {
                for i in perSetWeights.indices { _ = perSetWeights[i].unitChanged(to: newUnit, locale: locale) }
                syncPerSetWeights()
            } else {
                item.weight = weight.unitChanged(to: newUnit, locale: locale)
            }
        }
        // More or fewer sets: the per-set lists follow (new sets start without a weight).
        .onChange(of: item.sets) { _, sets in resizePerSet(to: sets) }
        .onChange(of: item) { _, new in onSave(new) }
        // Leaving the screen saves every draft.
        .onDisappear {
            commitReps()
            commitWeight()
            for i in perSetWeights.indices { commitPerSetWeight(i) }
            for i in perSetRepsTexts.indices { commitPerSetReps(i) }
            onSave(item)
        }
    }

    private func commitReps() {
        guard item.holdSeconds == nil else { return }
        switch TypedValue.reps(repsText, locale: locale) {
        case .success(let reps):
            item.reps = reps
            repsProblem = nil
        case .failure(let p):
            repsProblem = p
            repsText = item.reps.map(String.init) ?? ""
        }
    }

    private func commitWeight() {
        guard item.perSetWeights == nil else { return }
        let committed = weight.commit(locale: locale)
        item.weight = committed
        // A typed weight on a stated-bodyweight row replaces the statement (the person decides).
        if committed != nil { item.bodyweight = nil }
    }

    // MARK: Per set (135b)

    private func commitPerSetWeight(_ i: Int) {
        guard i < perSetWeights.count else { return }
        _ = perSetWeights[i].commit(locale: locale)
        syncPerSetWeights()
    }

    /// The item's per-set list and its flat mirror (the last stated set, 135d) from the drafts.
    /// Clearing EVERY per-set field leaves per-set mode: the row returns to one weight field and
    /// the saved file can return to version 1 (review nit).
    private func syncPerSetWeights() {
        guard item.perSetWeights != nil else { return }
        let list = perSetWeights.map(\.saved)
        if list.allSatisfy({ $0 == nil }) {
            item.perSetWeights = nil
            item.weight = nil
            return
        }
        item.perSetWeights = list
        item.weight = list.compactMap { $0 }.last
    }

    private func commitPerSetReps(_ i: Int) {
        guard var list = item.perSetReps, i < perSetRepsTexts.count else { return }
        switch TypedValue.reps(perSetRepsTexts[i], locale: locale) {
        case .success(let reps):
            while list.count <= i { list.append(reps) }
            list[i] = reps
            item.perSetReps = list
            item.reps = list.last
            perSetRepsProblem = nil
        case .failure(let p):
            perSetRepsProblem = p
            if i < list.count { perSetRepsTexts[i] = String(list[i]) }
        }
    }

    /// More or fewer sets: the per-set lists keep their stated sets; new sets start without a weight
    /// (never a guess) and with the last stated reps.
    private func resizePerSet(to sets: Int) {
        guard sets >= 1 else { return }
        if item.perSetWeights != nil {
            while perSetWeights.count < sets {
                perSetWeights.append(WeightDraft(saved: nil, unit: weight.unit, locale: locale))
            }
            if perSetWeights.count > sets { perSetWeights.removeLast(perSetWeights.count - sets) }
            syncPerSetWeights()
        }
        if var reps = item.perSetReps {
            while reps.count < sets { reps.append(reps.last ?? 10) }
            if reps.count > sets { reps.removeLast(reps.count - sets) }
            item.perSetReps = reps
            item.reps = reps.last
            perSetRepsTexts = reps.map(String.init)
        }
    }
}

/// Picking the exercise a kept-as-written row means (135g): the closest matches first (the person's
/// words decide the ranking, their equipment word breaking ties), then the whole bank, searchable.
/// Picking never changes their sets, reps, weights or rest.
struct PickExerciseView: View {
    let query: String
    var onPick: (Exercise) -> Void
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var library = ExerciseLibrary.shared
    @State private var search = ""

    private func matches(_ e: Exercise) -> Bool {
        search.isEmpty || e.name(in: library.language).localizedCaseInsensitiveContains(search)
            || e.name.localizedCaseInsensitiveContains(search)
    }

    var body: some View {
        let closest = ExactWorkoutMatch.closest(to: query, bank: library.exercises,
                                                language: library.language, limit: 5).filter(matches)
        let all = library.exercises.filter(matches)
            .sorted { $0.name(in: library.language).localizedCompare($1.name(in: library.language)) == .orderedAscending }
        List {
            if !closest.isEmpty {
                Section(WorkoutBuilderCopy.closestMatches) {
                    ForEach(closest) { row($0) }
                }
            }
            Section(WorkoutBuilderCopy.allExercises) {
                ForEach(all) { row($0) }
            }
        }
        .searchable(text: $search, prompt: WorkoutBuilderCopy.searchPrompt)
        .navigationTitle(WorkoutBuilderCopy.pickTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button(WorkoutBuilderCopy.cancel) { dismiss() } } }
    }

    private func row(_ exercise: Exercise) -> some View {
        Button { onPick(exercise) } label: {
            HStack(spacing: 12) {
                ExerciseStill(exerciseId: exercise.id)
                Text(exercise.name(in: library.language)).foregroundStyle(.primary)
                Spacer()
            }
            .frame(minHeight: 44)
        }
    }
}

/// Swap: the same slot, inside the buttons, no family twice (decision 131e).
struct SwapExerciseView: View {
    let offers: [Exercise]
    var onPick: (Exercise) -> Void
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var library = ExerciseLibrary.shared

    var body: some View {
        List {
            if offers.isEmpty {
                Text(WorkoutBuilderCopy.noSwap).font(.subheadline).foregroundStyle(.secondary)
            }
            ForEach(offers) { exercise in
                Button { onPick(exercise) } label: {
                    HStack(spacing: 12) {
                        ExerciseStill(exerciseId: exercise.id)
                        Text(exercise.name(in: library.language)).foregroundStyle(.primary)
                        Spacer()
                    }
                    .frame(minHeight: 44)
                }
            }
        }
        .navigationTitle(WorkoutBuilderCopy.swapTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button(WorkoutBuilderCopy.cancel) { dismiss() } } }
    }
}

/// Add: suggestions that fit the buttons, then the whole bank with rows outside the request marked and
/// still addable (decision 131e: the person decides).
struct AddExerciseView: View {
    @ObservedObject var model: WorkoutEditorModel
    var onPick: (Exercise) -> Void
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var library = ExerciseLibrary.shared
    @State private var query = ""

    private func matches(_ e: Exercise) -> Bool {
        query.isEmpty || e.name(in: library.language).localizedCaseInsensitiveContains(query)
            || e.name.localizedCaseInsensitiveContains(query)
    }

    var body: some View {
        let suggestions = Array(model.addSuggestions().filter(matches).prefix(8))
        let all = library.exercises.filter(matches)
            .sorted { $0.name(in: library.language).localizedCompare($1.name(in: library.language)) == .orderedAscending }
        List {
            if !suggestions.isEmpty {
                Section(WorkoutBuilderCopy.suggested) {
                    ForEach(suggestions) { row($0, marks: []) }
                }
            }
            Section(WorkoutBuilderCopy.allExercises) {
                ForEach(all) { row($0, marks: model.marks(for: $0)) }
            }
        }
        .searchable(text: $query, prompt: WorkoutBuilderCopy.searchPrompt)
        .navigationTitle(WorkoutBuilderCopy.addTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button(WorkoutBuilderCopy.cancel) { dismiss() } } }
    }

    private func row(_ exercise: Exercise, marks: [AddMark]) -> some View {
        Button { onPick(exercise) } label: {
            HStack(spacing: 12) {
                ExerciseStill(exerciseId: exercise.id, size: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text(exercise.name(in: library.language)).foregroundStyle(.primary)
                    ForEach(marks, id: \.self) { mark in
                        Text(WorkoutBuilderCopy.mark(mark, names: library.name(ofId:)))
                            .font(.caption).foregroundStyle(.orange)
                    }
                }
                Spacer()
                KeylineGlyph(.plus, size: 18, relativeTo: .body).foregroundStyle(Theme.accent)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint(marks.isEmpty ? "" : WorkoutBuilderCopy.addAnyway)
    }
}
