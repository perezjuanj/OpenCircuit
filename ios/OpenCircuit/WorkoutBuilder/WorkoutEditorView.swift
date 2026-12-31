// The builder and editor screen (#504): the workout's title, renamed in place, with one plain line
// under it; a row per exercise with sets x reps, weight, rest and swap; Add exercise; Save. What the
// workout is built from sits behind Options. No Start or play button anywhere in part 1.

import OpenCircuitKit
import SwiftUI

struct WorkoutEditorView: View {
    @StateObject private var model: WorkoutEditorModel
    /// A message typed in the card's text box, read once when the screen opens.
    private let initialMessage: String?
    private let reader: (any WorkoutRequestReader)?
    /// "Build workout" without a message asks for the options before it shows a plan.
    private let asksOptionsFirst: Bool
    var onClose: () -> Void
    /// After a Save of a new workout: its page opens (decision 132b), so Save and Start are one tap apart.
    var onSaved: ((UUID) -> Void)?

    @ObservedObject private var library = ExerciseLibrary.shared
    @AppStorage(WorkoutWeightUnit.key) private var bodyUnitRaw: String = ""
    @State private var editing: WorkoutItem?
    @State private var swapping: WorkoutItem?
    /// The exercise page opened from a row's picture (a button, so the List draws no chevron).
    @State private var showingExercise: ExerciseRoute?
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var adding = false
    @State private var showOptions = false
    /// The options picked in the sheet, applied once it's gone: "Replace your changes?" can't open over it.
    @State private var picked: WorkoutRequest?
    @State private var askedOptions = false
    @State private var built = false
    @State private var readOnce = false
    /// Several notices collapse to two with "and N more" (round 2): they never bury the plan.
    @State private var noticesExpanded = false
    @FocusState private var naming: Bool

    init(model: @autoclosure @escaping () -> WorkoutEditorModel, initialMessage: String? = nil,
         reader: (any WorkoutRequestReader)? = nil, asksOptionsFirst: Bool = false,
         onSaved: ((UUID) -> Void)? = nil, onClose: @escaping () -> Void) {
        _model = StateObject(wrappedValue: model())
        self.onSaved = onSaved
        self.initialMessage = initialMessage
        self.reader = reader
        self.asksOptionsFirst = asksOptionsFirst
        self.onClose = onClose
    }

    private var unit: WeightUnit { WorkoutWeightUnit.unit(bodyUnitRaw.isEmpty ? nil : bodyUnitRaw) }

    /// There is a workout to name: not while a message is read, equipment is missing or nothing fits.
    private var showsPlan: Bool { model.plan == .items && model.reading != .reading }
    /// At accessibility text sizes the bottom bar would cover a third of the screen: Save moves up.
    private var savesFromToolbar: Bool { typeSize.isAccessibilitySize }
    /// ...and Options moves into the header beside Shuffle, so the toolbar holds only Cancel and Save:
    /// on an iPhone SE in German three items don't fit and Save went into the overflow menu.
    private var optionsInHeader: Bool { typeSize.isAccessibilitySize && model.hasOptions }

    var body: some View {
        List {
            Section {
                if showsPlan { header }
                statusLines
            }
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4))
            // While a typed message is read, no plan from the old options flashes up first.
            if model.reading != .reading {
                planSection
                if model.plan == .items || model.mode != .build {
                    Section {
                        Button { adding = true } label: {
                            Label { Text(WorkoutBuilderCopy.addExercise) } icon: { KeylineGlyph(.plus, size: 18, relativeTo: .body) }
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(12)
        .contentMargins(.top, 8, for: .scrollContent)
        .navigationTitle(showsPlan ? "" : WorkoutBuilderCopy.builderTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(WorkoutBuilderCopy.cancel) { onClose() }
            }
            if model.hasOptions && !optionsInHeader {
                ToolbarItem(placement: .primaryAction) {
                    Button(WorkoutBuilderCopy.optionsTitle) { showOptions = true }
                        .disabled(model.reading == .reading)
                }
            }
            if savesFromToolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(WorkoutBuilderCopy.save) { saveAndClose() }
                        .disabled(!model.canSave || !showsPlan)
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if showsPlan && !model.items.isEmpty && !savesFromToolbar && !naming {
                Button { saveAndClose() } label: {
                    Text(WorkoutBuilderCopy.save).font(.headline).frame(maxWidth: .infinity, minHeight: 50)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.canSave)
                .padding(.horizontal)
                .padding(.top, 16)
                .padding(.bottom, 8)
                // The page's own colour, so the list ends above the button instead of showing under it.
                .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea(edges: .bottom))
            }
        }
        .tint(Theme.accent)
        .sheet(item: $editing) { item in
            NavigationStack {
                WorkoutRowEditor(item: item, unit: unit) { model.update($0) } onRemove: {
                    model.remove(item.id)
                    editing = nil
                }
            }
        }
        .sheet(item: $swapping) { item in
            NavigationStack {
                if library.exercise(item.exerciseId) == nil {
                    // A row kept as written (135g): closest matches first, then the whole bank; the
                    // person's sets, reps, weights and rest stay as they wrote them.
                    PickExerciseView(query: item.savedName) { exercise in
                        model.pick(item, exercise: exercise)
                        swapping = nil
                    }
                } else {
                    SwapExerciseView(offers: model.swapOffers(for: item)) { exercise in
                        model.swap(item, to: exercise)
                        swapping = nil
                    }
                }
            }
        }
        .sheet(isPresented: $adding) {
            NavigationStack {
                AddExerciseView(model: model) { exercise in
                    model.add(exercise)
                    adding = false
                }
            }
        }
        .sheet(isPresented: $showOptions, onDismiss: applyPicked) {
            if let request = model.request {
                NavigationStack {
                    WorkoutOptionsView(request: request, lowRecoveryNote: model.lowRecoveryNote) {
                        showOptions = false
                    } onBuild: { choice in
                        picked = choice
                        showOptions = false
                    }
                }
            }
        }
        // An alert, not a confirmation dialog: iOS 26 shows a dialog as a popover with only the
        // destructive button, so "Keep my changes" was never on screen (review N4). Only its two
        // buttons close it, and SwiftUI may run the setter before a button's action, so the setter
        // does nothing: a setter that cancelled could empty the question before Replace read it.
        .alert(WorkoutBuilderCopy.replaceTitle,
               isPresented: Binding(get: { model.pendingRequest != nil || model.pendingShuffle },
                                    set: { _ in })) {
            Button(WorkoutBuilderCopy.replace, role: .destructive) { model.confirmPending() }
            Button(WorkoutBuilderCopy.keepEditing, role: .cancel) { model.cancelPending() }
        } message: {
            Text(WorkoutBuilderCopy.replaceMessage)
        }
        .alert(WorkoutBuilderCopy.saveFailed, isPresented: Binding(get: { model.saveError != nil },
                                                                  set: { if !$0 { model.saveError = nil } })) {
            Button(WorkoutBuilderCopy.done, role: .cancel) { model.saveError = nil }
        } message: {
            Text(model.saveError ?? "")
        }
        .navigationDestination(item: $showingExercise) { route in
            ExercisePageView(exerciseId: route.id)
        }
        .task {
            await library.loaded()
            model.libraryLoaded()
            if asksOptionsFirst && !askedOptions {
                askedOptions = true
                showOptions = true
            }
            if !readOnce, let initialMessage, !initialMessage.isEmpty {
                readOnce = true
                if ExactWorkoutMatch.isExact(initialMessage, bank: library.exercises) {
                    // The exact path (135): plain Swift, works without the model, after the bank loaded.
                    model.buildExact(initialMessage)
                } else {
                    await model.read(initialMessage, with: reader)
                }
            }
        }
    }

    private func applyPicked() {
        guard let choice = picked else {
            // Backing out of the options before anything was built leaves the builder too.
            if asksOptionsFirst && !built { onClose() }
            return
        }
        picked = nil
        built = true
        model.change({ $0 = choice }, effortTouched: choice.effort != model.request?.effort)
    }

    private func saveAndClose() {
        Task {
            guard await model.save() else { return }
            if let onSaved { onSaved(model.workoutId) } else { onClose() }
        }
    }

    // MARK: Header

    /// The title, renamed in place, then one plain line and Shuffle.
    @ViewBuilder
    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                TextField(model.fallbackName, text: Binding(get: { model.name }, set: typeName),
                          axis: .vertical)
                    .font(.title2.bold())
                    .lineLimit(1...3)
                    .focused($naming)
                    .submitLabel(.done)
                    .accessibilityLabel(WorkoutBuilderCopy.nameField)
                if !naming {
                    KeylineGlyph(.pen, size: 17, relativeTo: .title2)
                        .foregroundStyle(.secondary)
                        .onTapGesture { naming = true }
                }
            }
            .frame(minHeight: 44)
            if !model.items.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { planLine.lineLimit(1); Spacer(minLength: 0); shuffleButton; headerOptionsButton }
                    VStack(alignment: .leading, spacing: 0) {
                        planLine
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 20) { shuffleButton; headerOptionsButton }
                            VStack(alignment: .leading, spacing: 0) { shuffleButton; headerOptionsButton }
                        }
                    }
                }
            }
            // 132p: a short build says so; nothing outside the options is added to fill the time.
            if let few = model.fewFit {
                Text(WorkoutBuilderCopy.onlyFit(few)).font(.subheadline).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Return ends the edit: a field that grows with its text would add a line instead.
    private func typeName(_ new: String) {
        guard new.contains(where: \.isNewline) else { return model.typeName(new) }
        model.typeName(new.split(whereSeparator: \.isNewline).joined(separator: " "))
        naming = false
    }

    private var planLine: some View {
        Text(WorkoutBuilderCopy.planLine(minutes: model.estimateMinutes, skipped: model.request?.skipped ?? []))
            .font(.subheadline).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var shuffleButton: some View {
        if model.hasOptions {
            Button { model.shuffle() } label: {
                HStack(spacing: 6) {
                    KeylineGlyph(.shuffle, size: 15, relativeTo: .subheadline)
                    Text(WorkoutBuilderCopy.shuffle).font(.subheadline.weight(.medium))
                }
                .foregroundStyle(Theme.accent)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityHint(WorkoutBuilderCopy.shuffleHint)
        }
    }

    /// Options in the header, at accessibility text sizes only (see `optionsInHeader`).
    @ViewBuilder
    private var headerOptionsButton: some View {
        if optionsInHeader {
            Button { showOptions = true } label: {
                Text(WorkoutBuilderCopy.optionsTitle).font(.subheadline.weight(.medium))
                    .foregroundStyle(Theme.accent)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(model.reading == .reading)
        }
    }

    @ViewBuilder
    private var statusLines: some View {
        if model.reading == .reading {
            HStack(spacing: 8) {
                ProgressView()
                Text(WorkoutBuilderCopy.reading).font(.subheadline).foregroundStyle(.secondary)
            }
        } else if model.reading == .couldNotRead {
            Text(WorkoutBuilderCopy.couldNotRead).font(.subheadline).foregroundStyle(.secondary)
        }
        if model.lowRecoveryNote && model.reading != .reading {
            Text(WorkoutBuilderCopy.lowRecoveryLine).font(.subheadline).foregroundStyle(.secondary)
        }
        // How a typed list was read (135h, 135j): clamps, unread fragments, a count mismatch.
        // Several notices never bury the plan (round 2): the first two show, the rest expand.
        let shownNotices = noticesExpanded ? model.exactNotices : Array(model.exactNotices.prefix(2))
        ForEach(shownNotices, id: \.self) { line in
            Text(line).font(.subheadline).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        if !noticesExpanded, model.exactNotices.count > 2 {
            Button {
                noticesExpanded = true
            } label: {
                Text(WorkoutBuilderCopy.moreNotices(model.exactNotices.count - 2))
                    .font(.subheadline)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.orange)
            .accessibilityHint(WorkoutBuilderCopy.moreNoticesHint)
        }
    }

    // MARK: Plan

    @ViewBuilder
    private var planSection: some View {
        switch model.plan {
        case .needsGear:
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    Text(WorkoutBuilderCopy.needsGearLine).font(.subheadline)
                    Button(WorkoutBuilderCopy.chooseEquipment) { showOptions = true }
                        .buttonStyle(.borderedProminent)
                        .frame(minHeight: 44)
                }
                .padding(.vertical, 4)
            }
        case .nothingFits(let reason):
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text(WorkoutBuilderCopy.nothingFitsTitle).font(.headline)
                    Text(WorkoutBuilderCopy.nothingFits(reason)).font(.subheadline).foregroundStyle(.secondary)
                    // No header here, so at accessibility sizes Options lives in this section instead.
                    headerOptionsButton
                }
                .padding(.vertical, 4)
            }
        case .items:
            if library.state == .missing {
                Section { Text(WorkoutBuilderCopy.libraryMissing).font(.subheadline) }
            } else if model.items.isEmpty {
                Section { Text(WorkoutBuilderCopy.emptyPlan).font(.subheadline).foregroundStyle(.secondary) }
            } else {
                Section {
                    ForEach(model.items) { item in
                        WorkoutRowView(item: item, unit: unit,
                                       onInfo: { showingExercise = ExerciseRoute(id: item.exerciseId) },
                                       onEdit: { editing = item },
                                       onSwap: { swapping = item },
                                       onRemove: { model.remove(item.id) },
                                       onMove: { delta in move(item, by: delta) })
                    }
                    .onMove { model.move(from: $0, to: $1) }
                    .onDelete { offsets in offsets.map { model.items[$0].id }.forEach(model.remove) }
                }
            }
        }
    }

    private func move(_ item: WorkoutItem, by delta: Int) {
        guard let i = model.items.firstIndex(where: { $0.id == item.id }) else { return }
        let target = i + delta
        guard target >= 0, target < model.items.count else { return }
        model.move(from: IndexSet(integer: i), to: delta > 0 ? target + 1 : target)
    }
}

struct ExerciseRoute: Hashable { let id: String }

/// One plan row: still, name, "3 × 10, 40 lb", rest, swap.
struct WorkoutRowView: View {
    let item: WorkoutItem
    let unit: WeightUnit
    var onInfo: () -> Void
    var onEdit: () -> Void
    var onSwap: () -> Void
    var onRemove: () -> Void
    var onMove: (Int) -> Void
    @ObservedObject private var library = ExerciseLibrary.shared

    private var exercise: Exercise? { library.exercise(item.exerciseId) }

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            // At accessibility text sizes the picture and the controls sit above the text, so the
            // name gets the full width instead of one word per line.
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        picture
                        Spacer(minLength: 0)
                        grip
                        swapButton
                    }
                    texts
                }
            } else {
                HStack(alignment: .center, spacing: 12) {
                    picture
                    texts
                    grip
                    swapButton
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: WorkoutBuilderCopy.remove) { onRemove() }
        .accessibilityAction(named: WorkoutBuilderCopy.moveUp) { onMove(-1) }
        .accessibilityAction(named: WorkoutBuilderCopy.moveDown) { onMove(1) }
    }

    @ViewBuilder
    private var picture: some View {
        if exercise != nil {
            Button(action: onInfo) {
                ExerciseStill(exerciseId: item.exerciseId)
            }
            .buttonStyle(.borderless)
            .frame(minWidth: 44, minHeight: 44)
            .accessibilityLabel(WorkoutBuilderCopy.about(library.name(of: item)))
        } else {
            ExerciseStill(exerciseId: item.exerciseId)
        }
    }

    private var texts: some View {
        Button(action: onEdit) {
            VStack(alignment: .leading, spacing: 2) {
                Text(library.name(of: item)).font(.headline).foregroundStyle(.primary)
                if exercise == nil {
                    // Visible, never silent (135g): the row wasn't matched, and the arrows pick one.
                    Text(WorkoutBuilderCopy.unknownExercise).font(.caption).foregroundStyle(.orange)
                    Text(WorkoutBuilderCopy.unmatchedPickHint).font(.caption).foregroundStyle(.secondary)
                }
                detailLine
                Text(WorkoutBuilderCopy.restLine(item.restSeconds)).font(.subheadline).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var grip: some View {
        KeylineGlyph(.gripVertical, size: 16, relativeTo: .body)
            .foregroundStyle(.tertiary)
    }

    private var swapButton: some View {
        Button(action: onSwap) {
            KeylineGlyph(.arrowSwap, size: 20, relativeTo: .body)
                .foregroundStyle(Theme.accent)
                .frame(minWidth: 44, minHeight: 44)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(WorkoutBuilderCopy.swap(library.name(of: item)))
    }

    @ViewBuilder
    private var detailLine: some View {
        let sets = WorkoutBuilderCopy.setsLine(item)
        if let weight = WorkoutBuilderCopy.weightLine(item, unit: unit) {
            // One weight, per-set weights ("30/30/25 kg", 135b) or a stated bodyweight.
            Text("\(sets), \(weight)").font(.subheadline).foregroundStyle(.secondary)
        } else if exercise?.takesWeight == true {
            (Text("\(sets), ") + Text(WorkoutBuilderCopy.addWeight).foregroundStyle(Theme.accent))
                .font(.subheadline).foregroundStyle(.secondary)
        } else {
            Text("\(sets), \(WorkoutBuilderCopy.bodyweight)").font(.subheadline).foregroundStyle(.secondary)
        }
    }
}
