// All saved workouts (#504, decision 131l): open the page (132b), rename, duplicate, delete (with
// confirmation). Rows read the store directly, so a rename shows at once.

import OpenCircuitKit
import SwiftUI

struct SavedWorkoutsListView: View {
    var onClose: () -> Void
    @ObservedObject private var store = SavedWorkoutStore.shared
    @State private var editingId: UUID?
    /// The menu's Edit: straight to the editor.
    @State private var editorId: UUID?
    @State private var renaming: SavedWorkout?
    @State private var newName = ""
    @State private var deleting: SavedWorkout?
    @State private var errorText: String?

    var body: some View {
        List {
            if let notice = store.notice {
                Section { Text(notice).font(.subheadline) }
            }
            if store.workouts.isEmpty {
                Section { Text(WorkoutBuilderCopy.noWorkoutsYet).font(.subheadline).foregroundStyle(.secondary) }
            }
            ForEach(store.workouts) { workout in
                // The row and its "more" menu side by side, so large text never runs under the menu.
                HStack(spacing: 4) {
                    Button { editingId = workout.id } label: { SavedWorkoutRow(workout: workout) }
                        .buttonStyle(.plain)
                    Menu { actions(workout) } label: {
                        KeylineGlyph(.moreHorizontal, size: 20, relativeTo: .body)
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(workout.name)
                }
                .swipeActions(edge: .trailing) {
                    Button(role: .destructive) { deleting = workout } label: {
                        Label { Text(WorkoutBuilderCopy.delete) } icon: { Image(keyline: .bin) }
                    }
                }
                .contextMenu { actions(workout) }
                .accessibilityElement(children: .contain)
                .accessibilityAction(named: WorkoutBuilderCopy.rename) { startRename(workout) }
                .accessibilityAction(named: WorkoutBuilderCopy.duplicate) { duplicate(workout) }
                .accessibilityAction(named: WorkoutBuilderCopy.delete) { deleting = workout }
            }
        }
        .navigationTitle(WorkoutBuilderCopy.listTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button(WorkoutBuilderCopy.done) { onClose() } }
        }
        .navigationDestination(item: $editingId) { id in
            WorkoutPageView(workoutId: id, onClose: nil)
        }
        .navigationDestination(item: $editorId) { id in
            if let workout = store.workouts.first(where: { $0.id == id }) {
                WorkoutEditorView(model: WorkoutEditorModel(mode: .edit, workout: workout)) { editorId = nil }
                    .navigationBarBackButtonHidden(true)
            }
        }
        .alert(WorkoutBuilderCopy.renameTitle, isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField(WorkoutBuilderCopy.nameField, text: $newName)
            Button(WorkoutBuilderCopy.cancel, role: .cancel) { renaming = nil }
            Button(WorkoutBuilderCopy.save) {
                if let workout = renaming {
                    let name = newName
                    Task { await run { try await store.rename(workout, to: name) } }
                }
                renaming = nil
            }
        }
        .confirmationDialog(WorkoutBuilderCopy.deleteTitle,
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible) {
            Button(WorkoutBuilderCopy.delete, role: .destructive) {
                if let workout = deleting { Task { await run { try await store.delete(workout.id) } } }
                deleting = nil
            }
            Button(WorkoutBuilderCopy.cancel, role: .cancel) { deleting = nil }
        } message: {
            Text(WorkoutBuilderCopy.deleteMessage)
        }
        .alert(WorkoutBuilderCopy.saveFailed, isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
            Button(WorkoutBuilderCopy.done, role: .cancel) { errorText = nil }
        } message: {
            Text(errorText ?? "")
        }
        .task { if !store.loaded { await store.load() } }
    }

    @ViewBuilder
    private func actions(_ workout: SavedWorkout) -> some View {
        Button { editorId = workout.id } label: { Text(WorkoutBuilderCopy.edit) }
        Button { startRename(workout) } label: { Text(WorkoutBuilderCopy.rename) }
        Button { duplicate(workout) } label: {
            Label { Text(WorkoutBuilderCopy.duplicate) } icon: { Image(keyline: .copy) }
        }
        Button(role: .destructive) { deleting = workout } label: {
            Label { Text(WorkoutBuilderCopy.delete) } icon: { Image(keyline: .bin) }
        }
    }

    private func startRename(_ workout: SavedWorkout) {
        newName = workout.name
        renaming = workout
    }

    private func duplicate(_ workout: SavedWorkout) {
        Task { await run { _ = try await store.duplicate(workout) } }
    }

    private func run(_ action: () async throws -> Void) async {
        do { try await action() } catch { errorText = store.message(for: error) }
    }
}
