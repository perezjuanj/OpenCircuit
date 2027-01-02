// A saved workout's page (#504, decision 132b): title, estimate, the exercises with their sets, reps or
// seconds, weight and rest, one Start at the bottom and Edit in the toolbar. Start uses the shortcut's
// own gates (132c): when it can't start, one line says why and Start stays off until it can. The page
// reads the store live, so an edit shows at once.

import OpenCircuitKit
import SwiftUI

struct WorkoutPageView: View {
    let workoutId: UUID
    /// Done closes the sheet; nil inside a list, where the back button leads back.
    var onClose: (() -> Void)?

    @Environment(\.workoutRunLauncher) private var launcher
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage(WorkoutWeightUnit.key) private var bodyUnitRaw: String = ""
    @ObservedObject private var store = SavedWorkoutStore.shared
    @ObservedObject private var library = ExerciseLibrary.shared
    @ObservedObject private var logs = WorkoutSetLogStore.shared
    @State private var editing = false
    @State private var exercise: ExerciseRoute?
    @State private var tapped = false
    @State private var failed = false

    private var unit: WeightUnit { WorkoutWeightUnit.unit(bodyUnitRaw) }
    private var workout: SavedWorkout? { store.workouts.first { $0.id == workoutId } }
    private var coordinator: WorkoutRunCoordinator { .shared }

    var body: some View {
        Group {
            if let workout {
                content(workout)
            } else {
                // Deleted elsewhere, or the store not read yet: never a blank screen.
                List {
                    Text(store.loaded ? WorkoutBuilderCopy.noWorkoutsYet : WorkoutBuilderCopy.reading)
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
        // The heading shows the name once; the bar's title stays empty but VoiceOver still reads it.
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                if let workout {
                    Color.clear.frame(width: 1, height: 1)
                        .accessibilityElement()
                        .accessibilityLabel(workout.name)
                        .accessibilityAddTraits(.isHeader)
                } else {
                    Text(WorkoutBuilderCopy.listTitle).font(.headline)
                }
            }
            ToolbarItem(placement: .cancellationAction) {
                if let onClose { Button(WorkoutBuilderCopy.done) { onClose() } }
            }
            ToolbarItem(placement: .primaryAction) {
                if workout != nil {
                    Button(WorkoutBuilderCopy.edit) { editing = true }
                }
            }
        }
        .navigationDestination(isPresented: $editing) {
            if let workout {
                WorkoutEditorView(model: WorkoutEditorModel(mode: .edit, workout: workout)) { editing = false }
                    .navigationBarBackButtonHidden(true)
            }
        }
        .navigationDestination(item: $exercise) { ExercisePageView(exerciseId: $0.id) }
        .task {
            library.load()
            if !store.loaded { await store.load() }
            if !logs.loaded { await logs.load() }
        }
    }

    private func content(_ workout: SavedWorkout) -> some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text(workout.name).font(.title2.weight(.bold)).accessibilityAddTraits(.isHeader)
                    Text(WorkoutBuilderCopy.aboutMinutes(minutes(workout))).font(.subheadline).foregroundStyle(.secondary)
                    if let last = WorkoutSetLogs.lastDone(logs.entries)[workout.id] {
                        Text(WorkoutRunCopy.lastDone(last)).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }
            Section {
                if workout.items.isEmpty {
                    Text(WorkoutBuilderCopy.emptyPlan).font(.subheadline).foregroundStyle(.secondary)
                }
                ForEach(workout.items) { item in row(item) }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { startBar(workout) }
    }

    private func row(_ item: WorkoutItem) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            Button { exercise = ExerciseRoute(id: item.exerciseId) } label: {
                ExerciseStill(exerciseId: item.exerciseId)
            }
            .buttonStyle(.plain)
            .frame(minWidth: 44, minHeight: 44)
            .accessibilityLabel(WorkoutBuilderCopy.about(library.name(of: item)))
            VStack(alignment: .leading, spacing: 2) {
                Text(library.name(of: item)).font(.headline)
                Text(details(item)).font(.subheadline).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
        }
        .frame(minHeight: 44)
    }

    private func details(_ item: WorkoutItem) -> String {
        var parts = [WorkoutBuilderCopy.setsLine(item)]
        // One weight, per-set weights ("30/30/25 kg", 135b) or a stated bodyweight.
        if let weight = WorkoutBuilderCopy.weightLine(item, unit: unit) { parts.append(weight) }
        parts.append(WorkoutBuilderCopy.restLine(item.restSeconds))
        return parts.joined(separator: " · ") // i18n: machine
    }

    private func minutes(_ workout: SavedWorkout) -> Int {
        Int((Double(WorkoutPlanner.estimateSeconds(workout.items, bank: library.byId)) / 60).rounded())
    }

    private func startBar(_ workout: SavedWorkout) -> some View {
        let busy = tapped || coordinator.isStarting
        let block = launcher.block
        return VStack(spacing: 8) {
            if let block {
                Text(WorkoutRunCopy.blocked(block))
                    .font(.footnote).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            } else if failed {
                Text(WorkoutRunCopy.couldNotStart)
                    .font(.footnote).foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            }
            Button { start(workout) } label: {
                Label {
                    Text(busy ? WorkoutRunCopy.starting : WorkoutRunCopy.start)
                } icon: {
                    KeylineGlyph(.play, size: 18, relativeTo: .headline)
                }
                .font(.headline)
                .frame(maxWidth: .infinity, minHeight: 50)
            }
            .buttonStyle(.borderedProminent)
            .disabled(block != nil || busy || workout.items.isEmpty)
            .accessibilityHint(WorkoutRunCopy.startHint)
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .background(Theme.pageBackground)
    }

    private func start(_ workout: SavedWorkout) {
        // A second tap while the first is on its way does nothing (132c).
        guard !tapped, !coordinator.isStarting else { return }
        tapped = true
        failed = false
        Task { @MainActor in
            let started = await launcher.start(workout)
            tapped = false
            failed = !started && launcher.block == nil
        }
    }
}
