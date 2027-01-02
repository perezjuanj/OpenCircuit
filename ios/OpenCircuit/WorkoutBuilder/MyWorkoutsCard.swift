// "My workouts" on the Activity tab (#504, decisions 131n, 135i): directly above the ring's or strap's
// WORKOUT card, in both layouts, with either device or none. The text box shows on EVERY phone: a
// written list of exercises is read by plain Swift (decision 135), and only the describe-a-workout
// path needs the on-device model. Build workout, Start from scratch, and up to three saved workouts
// with See all. ContentView hides the card while a workout records, so the way back to it stays on top.
// A saved workout opens its page, which has the Start button (decision 132b).
// The typed message is never logged, stored or put in diagnostics (131j).

import OpenCircuitKit
import SwiftUI

struct MyWorkoutsCard: View {
    /// Today's Recovery tier as Today already published it (read only, never computed here).
    var recoveryNeedsImprovement: Bool
    /// Whether the on-device model can read a DESCRIPTION (131j). The box itself always shows:
    /// a written list of exercises needs no model (135i). Injected so tests can set it.
    var textBoxAvailable: Bool = WorkoutRequestModel.isAvailable

    @ObservedObject private var store = SavedWorkoutStore.shared
    @ObservedObject private var library = ExerciseLibrary.shared
    @State private var message: String
    @State private var route: WorkoutSheetRoute?
    /// Why the message couldn't be used, on screen (too long, or not readable without the model).
    /// The message itself is never cut (135i).
    @State private var boxNotice: String?
    @FocusState private var typing: Bool

    init(recoveryNeedsImprovement: Bool, textBoxAvailable: Bool = WorkoutRequestModel.isAvailable,
         initialMessage: String = "") {
        self.recoveryNeedsImprovement = recoveryNeedsImprovement
        self.textBoxAvailable = textBoxAvailable
        _message = State(initialValue: initialMessage)
    }

    var body: some View {
        OCCard(spacing: 12) {
            HStack(spacing: 8) {
                KeylineGlyph(.dumbbell, size: 18, relativeTo: .headline).foregroundStyle(Theme.accent)
                Text(WorkoutBuilderCopy.cardTitle).font(.headline)
                Spacer()
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)

            textBox

            Button(action: primaryAction) {
                Text(hasTyped ? WorkoutBuilderCopy.textBoxSubmit : WorkoutBuilderCopy.build)
                    .font(.headline).frame(maxWidth: .infinity, minHeight: 50)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityHint(hasTyped ? WorkoutBuilderCopy.accessibilityBuildFromText : WorkoutBuilderCopy.accessibilityBuild)

            Button { route = .scratch } label: {
                Text(WorkoutBuilderCopy.scratch).frame(maxWidth: .infinity, minHeight: 44)
            }

            if let notice = store.notice {
                Text(notice).font(.footnote).foregroundStyle(.secondary)
            }
            saved
        }
        .task {
            library.load()
            if !store.loaded { await store.load() }
        }
        .sheet(item: $route) { route in
            WorkoutSheet(route: route, recoveryNeedsImprovement: recoveryNeedsImprovement) { self.route = nil }
        }
    }

    private var textBox: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                KeylineGlyph(.sparkles, size: 16, relativeTo: .body).foregroundStyle(Theme.accent).padding(.top, 2)
                // The placeholder drawn as wrapping text under the field: a field's own prompt is cut
                // to one line. In a ZStack, so the box grows to the placeholder's height.
                ZStack(alignment: .topLeading) {
                    if message.isEmpty {
                        Text(textBoxAvailable ? WorkoutBuilderCopy.textBoxPlaceholder
                             : WorkoutBuilderCopy.textBoxPlaceholderNoModel)
                            .foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                    TextField(text: $message, axis: .vertical) { EmptyView() }
                        .lineLimit(1...6)
                        .focused($typing)
                        // Return adds a new line and never submits (round 2): a typed list needs
                        // its line breaks. The card's button builds; while the keyboard covers it,
                        // the toolbar button below does the same.
                        .onChange(of: message) { _, _ in
                            boxNotice = nil
                        }
                        .toolbar {
                            ToolbarItemGroup(placement: .keyboard) {
                                Spacer()
                                if typing, hasTyped {
                                    Button(action: primaryAction) {
                                        Text(WorkoutBuilderCopy.textBoxSubmit).bold()
                                    }
                                }
                            }
                        }
                        .accessibilityLabel(WorkoutBuilderCopy.textBoxLabel)
                }
                .contentShape(Rectangle())
                .onTapGesture { typing = true }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(uiColor: .tertiarySystemFill)))
            if let boxNotice {
                Text(boxNotice).font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(textBoxAvailable ? WorkoutBuilderCopy.textBoxFootnote : WorkoutBuilderCopy.textBoxFootnoteNoModel)
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// Whether there's a typed message to build from. The one card button reads and does one or the
    /// other: text typed builds from it; empty opens Options for a from-scratch workout. There is no
    /// second button, so what's in the box is always what the button means.
    private var hasTyped: Bool { !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func primaryAction() {
        if hasTyped { submit() } else { route = .build(message: nil) }
    }

    private func submit() { submit(message) }

    private func submit(_ typed: String) {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        // Which path (135a): a written list of exercises is read exactly, by plain Swift. The
        // decision comes BEFORE the request readers and their 200-character cap, so a typed-out
        // workout never reaches them. Anything else is a description for the model, or for the
        // plain Swift reading the glue falls back to. Too long is said, never cut (135i).
        if ExactWorkoutMatch.isExact(text, bank: library.exercises) {
            guard text.count <= ExactWorkoutText.maxCharacters else {
                boxNotice = WorkoutBuilderCopy.tooLong(text.count)
                return
            }
        } else if text.count > WorkoutRequestReadingGlue.maxCharacters {
            boxNotice = WorkoutBuilderCopy.tooLongForModel(text.count)
            return
        }
        typing = false
        boxNotice = nil
        route = .build(message: text)
        // The message is never kept: it lives only in this field until the builder reads it.
        message = ""
    }

    @ViewBuilder
    private var saved: some View {
        let shown = Array(store.workouts.prefix(3))
        if store.loaded && shown.isEmpty && store.notice == nil {
            Text(WorkoutBuilderCopy.noWorkoutsYet).font(.subheadline).foregroundStyle(.secondary)
        }
        if !shown.isEmpty {
            Divider()
            ForEach(shown) { workout in
                Button { route = .page(workout.id) } label: { SavedWorkoutRow(workout: workout) }
                    .buttonStyle(.plain)
                    .accessibilityHint(WorkoutRunCopy.accessibilityOpenPage)
                if workout.id != shown.last?.id { Divider() }
            }
            Button { route = .list } label: {
                HStack {
                    Text(WorkoutBuilderCopy.seeAll)
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.accent)
        }
    }
}

/// A saved workout in a list: the first exercise's still, the name, the count and the estimate.
struct SavedWorkoutRow: View {
    let workout: SavedWorkout
    @ObservedObject private var library = ExerciseLibrary.shared
    @ObservedObject private var logs = WorkoutSetLogStore.shared

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // At accessibility text sizes the picture sits above the text, which then gets the full width.
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
        layout {
            ExerciseStill(exerciseId: workout.items.first?.exerciseId ?? "")
            VStack(alignment: .leading, spacing: 2) {
                Text(workout.name).font(.headline).foregroundStyle(.primary)
                Text(WorkoutBuilderCopy.summary(exercises: workout.items.count, minutes: minutes))
                    .font(.subheadline).foregroundStyle(.secondary)
                // Decision 132n: when it was last done, from the set log.
                if let last = WorkoutSetLogs.lastDone(logs.entries)[workout.id] {
                    Text(WorkoutRunCopy.lastDone(last)).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // The row opens the page with Start (132b).
            KeylineGlyph(.play, size: 16, relativeTo: .body)
                .foregroundStyle(Theme.accent)
                .accessibilityHidden(true)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var minutes: Int {
        Int((Double(WorkoutPlanner.estimateSeconds(workout.items, bank: library.byId)) / 60).rounded())
    }
}

/// What the card opens.
enum WorkoutSheetRoute: Identifiable, Hashable {
    case build(message: String?)
    case scratch
    case edit(UUID)
    case page(UUID)
    case list

    var id: String {
        switch self {
        case .build: return "build"
        case .scratch: return "scratch"
        case .edit(let id): return "edit-\(id.uuidString)" // i18n: machine
        case .page(let id): return "page-\(id.uuidString)" // i18n: machine
        case .list: return "list"
        }
    }
}

/// The sheet's content: each route in its own navigation stack.
struct WorkoutSheet: View {
    let route: WorkoutSheetRoute
    var recoveryNeedsImprovement: Bool
    var onClose: () -> Void
    @ObservedObject private var store = SavedWorkoutStore.shared
    @ObservedObject private var library = ExerciseLibrary.shared
    /// A new workout just saved: its page replaces the builder (decision 132b).
    @State private var savedId: UUID?

    var body: some View {
        NavigationStack {
            if let savedId {
                WorkoutPageView(workoutId: savedId, onClose: onClose)
            } else {
                routed
            }
        }
    }

    @ViewBuilder
    private var routed: some View {
            switch route {
            case .build(let message):
                if let message, ExactWorkoutMatch.isExact(message, bank: library.exercises) {
                    // The exact path (135): the message IS the plan. No options behind it, so the
                    // editor claims no equipment and no skipped areas it never read (135j).
                    WorkoutEditorView(model: WorkoutEditorModel(mode: .scratch), initialMessage: message,
                                      onSaved: { savedId = $0 }, onClose: onClose)
                } else {
                    WorkoutEditorView(model: WorkoutEditorModel(mode: .build, recoveryNeedsImprovement: recoveryNeedsImprovement),
                                      initialMessage: message, reader: WorkoutRequestModel.reader(),
                                      asksOptionsFirst: message == nil, onSaved: { savedId = $0 }, onClose: onClose)
                }
            case .scratch:
                WorkoutEditorView(model: WorkoutEditorModel(mode: .scratch), onSaved: { savedId = $0 }, onClose: onClose)
            case .edit(let id):
                if let workout = store.workouts.first(where: { $0.id == id }) {
                    WorkoutEditorView(model: WorkoutEditorModel(mode: .edit, workout: workout), onClose: onClose)
                } else {
                    SavedWorkoutsListView(onClose: onClose)
                }
            case .page(let id):
                WorkoutPageView(workoutId: id, onClose: onClose)
            case .list:
                SavedWorkoutsListView(onClose: onClose)
            }
    }
}
