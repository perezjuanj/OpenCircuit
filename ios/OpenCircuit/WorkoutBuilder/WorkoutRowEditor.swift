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
    @FocusState private var focus: Field?

    private enum Field { case reps, weight }

    init(item: WorkoutItem, unit: WeightUnit, onSave: @escaping (WorkoutItem) -> Void, onRemove: @escaping () -> Void) {
        self.original = item
        self.unit = unit
        self.onSave = onSave
        self.onRemove = onRemove
        _item = State(initialValue: item)
        _weight = State(initialValue: WeightDraft(saved: item.weight, unit: unit, locale: .current))
        _repsText = State(initialValue: item.reps.map(String.init) ?? "")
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
            if exercise?.takesWeight == true || item.weight != nil {
                Section {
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
            if old == .reps { commitReps() }
            if old == .weight { commitWeight() }
        }
        // The unit setting flipped while this screen is open: save or clear first.
        .onChange(of: unit) { _, newUnit in
            item.weight = weight.unitChanged(to: newUnit, locale: locale)
        }
        .onChange(of: item) { _, new in onSave(new) }
        // Leaving the screen saves both drafts.
        .onDisappear {
            commitReps()
            commitWeight()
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
        item.weight = weight.commit(locale: locale)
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
