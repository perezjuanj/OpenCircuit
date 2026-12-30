// The builder and editor screen (#504, mock phone 2 with Save instead of "Save and start"): the
// request's buttons on top (always on screen above the plan), then a row per exercise with sets x
// reps, weight, rest and swap; Add exercise; Save. No Start or play button anywhere in part 1.

import OpenCircuitKit
import SwiftUI

struct WorkoutEditorView: View {
    @StateObject private var model: WorkoutEditorModel
    /// A message typed in the card's text box, read once when the screen opens.
    private let initialMessage: String?
    private let reader: (any WorkoutRequestReader)?
    var onClose: () -> Void

    @ObservedObject private var library = ExerciseLibrary.shared
    @AppStorage(WorkoutWeightUnit.key) private var bodyUnitRaw: String = ""
    @State private var editing: WorkoutItem?
    @State private var swapping: WorkoutItem?
    /// The exercise page opened from a row's picture (a button, so the List draws no chevron).
    @State private var showingExercise: ExerciseRoute?
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var adding = false
    @State private var showGear = false
    @State private var showSkip = false
    @State private var readOnce = false

    init(model: @autoclosure @escaping () -> WorkoutEditorModel, initialMessage: String? = nil,
         reader: (any WorkoutRequestReader)? = nil, onClose: @escaping () -> Void) {
        _model = StateObject(wrappedValue: model())
        self.initialMessage = initialMessage
        self.reader = reader
        self.onClose = onClose
    }

    private var unit: WeightUnit { WorkoutWeightUnit.unit(bodyUnitRaw.isEmpty ? nil : bodyUnitRaw) }

    var body: some View {
        List {
            if model.showsButtons, let request = model.request {
                Section {
                    buttons(request)
                    statusLines
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            }
            planSection
            if model.plan == .items || model.mode != .build {
                Section {
                    Button { adding = true } label: {
                        Label { Text(WorkoutBuilderCopy.addExercise) } icon: { KeylineGlyph(.plus, size: 18, relativeTo: .body) }
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                }
            }
            if !model.items.isEmpty {
                Section {
                    TextField(WorkoutBuilderCopy.nameField, text: $model.name)
                        .onSubmit { model.nameEdited() }
                        .onChange(of: model.name) { _, _ in model.nameEdited() }
                        .accessibilityLabel(WorkoutBuilderCopy.nameField)
                } header: {
                    Text(WorkoutBuilderCopy.nameField)
                } footer: {
                    Text(WorkoutBuilderCopy.estimateFootnote)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(model.mode == .edit ? WorkoutBuilderCopy.editorTitle : WorkoutBuilderCopy.builderTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(WorkoutBuilderCopy.cancel) { onClose() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(WorkoutBuilderCopy.save) { saveAndClose() }
                    .disabled(!model.canSave)
            }
        }
        .safeAreaInset(edge: .bottom) {
            // At accessibility text sizes the bar would cover a third of the screen; Save stays in
            // the toolbar.
            if !model.items.isEmpty && !typeSize.isAccessibilitySize {
                Button { saveAndClose() } label: {
                    Text(WorkoutBuilderCopy.save).font(.headline).frame(maxWidth: .infinity, minHeight: 50)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.canSave)
                .padding(.horizontal)
                .padding(.bottom, 8)
                .background(.bar)
            }
        }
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
                SwapExerciseView(offers: model.swapOffers(for: item)) { exercise in
                    model.swap(item, to: exercise)
                    swapping = nil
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
        .sheet(isPresented: $showGear) {
            NavigationStack { GearPicker(model: model) }
        }
        .sheet(isPresented: $showSkip) {
            NavigationStack { SkipPicker(model: model) }
        }
        .confirmationDialog(WorkoutBuilderCopy.replaceTitle,
                            isPresented: Binding(get: { model.pendingRequest != nil || model.pendingShuffle },
                                                 set: { if !$0 { model.cancelPending() } }),
                            titleVisibility: .visible) {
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
            if !readOnce, let initialMessage, !initialMessage.isEmpty {
                readOnce = true
                await model.read(initialMessage, with: reader)
            }
        }
    }

    private func saveAndClose() {
        Task {
            if await model.save() { onClose() }
        }
    }

    // MARK: Buttons

    @ViewBuilder
    private func buttons(_ request: WorkoutRequest) -> some View {
        ChipFlow {
            Menu {
                Picker(WorkoutBuilderCopy.minutesTitle, selection: Binding(
                    get: { request.minutes },
                    set: { value in model.change { $0.minutes = value } })) {
                    ForEach(WorkoutRequest.minuteChoices, id: \.self) { Text(WorkoutBuilderCopy.minutes($0)).tag($0) }
                }
            } label: {
                Chip(text: WorkoutBuilderCopy.minutes(request.minutes))
            }
            .accessibilityLabel("\(WorkoutBuilderCopy.minutesTitle), \(WorkoutBuilderCopy.minutes(request.minutes))")

            Button { showGear = true } label: {
                Chip(text: gearLabel(request.gear), prominent: request.gear == nil)
            }
            .accessibilityLabel("\(WorkoutBuilderCopy.equipmentTitle), \(gearLabel(request.gear))")

            Menu {
                Picker(WorkoutBuilderCopy.focusTitle, selection: Binding(
                    get: { request.focus },
                    set: { value in model.change { $0.focus = value } })) {
                    ForEach(WorkoutFocus.allCases, id: \.self) { Text(WorkoutBuilderCopy.focus($0)).tag($0) }
                }
            } label: {
                Chip(text: WorkoutBuilderCopy.focus(request.focus))
            }
            .accessibilityLabel("\(WorkoutBuilderCopy.focusTitle), \(WorkoutBuilderCopy.focus(request.focus))")

            Button { showSkip = true } label: {
                Chip(text: skipLabel(request.skipped))
            }
            .accessibilityLabel("\(WorkoutBuilderCopy.skipTitle), \(skipLabel(request.skipped))")

            Menu {
                Picker(WorkoutBuilderCopy.effortTitle, selection: Binding(
                    get: { request.effort },
                    set: { value in model.change({ $0.effort = value }, effortTouched: true) })) {
                    ForEach(WorkoutEffort.allCases, id: \.self) { Text(WorkoutBuilderCopy.effort($0)).tag($0) }
                }
            } label: {
                Chip(text: WorkoutBuilderCopy.effort(request.effort))
            }
            .accessibilityLabel("\(WorkoutBuilderCopy.effortTitle), \(WorkoutBuilderCopy.effort(request.effort))")

            if model.plan == .items, !model.items.isEmpty {
                Button { model.shuffle() } label: {
                    Chip(text: WorkoutBuilderCopy.shuffle, icon: .shuffle)
                }
                .accessibilityHint(WorkoutBuilderCopy.shuffleHint)
            }
        }
        .padding(.horizontal, 4)
    }

    @ViewBuilder
    private var statusLines: some View {
        if model.reading == .reading {
            HStack(spacing: 8) {
                ProgressView()
                Text(WorkoutBuilderCopy.reading).font(.subheadline).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
        } else if model.reading == .couldNotRead {
            Text(WorkoutBuilderCopy.couldNotRead).font(.subheadline).foregroundStyle(.secondary)
                .padding(.horizontal, 8)
        }
        if model.lowRecoveryNote {
            Text(WorkoutBuilderCopy.lowRecoveryLine).font(.subheadline).foregroundStyle(.secondary)
                .padding(.horizontal, 8)
        }
    }

    private func gearLabel(_ gear: Set<Gear>?) -> String {
        guard let gear else { return WorkoutBuilderCopy.chooseEquipment }
        if gear.isEmpty { return WorkoutBuilderCopy.noEquipment }
        let sorted = gear.sorted()
        if sorted.count <= 2 { return sorted.map(WorkoutBuilderCopy.gear).formatted(.list(type: .and)) }
        return "\(WorkoutBuilderCopy.gear(sorted[0])) +\(String(sorted.count - 1))"
    }

    private func skipLabel(_ skipped: Set<BodyArea>) -> String {
        let sorted = skipped.sorted()
        if sorted.isEmpty { return WorkoutBuilderCopy.skipNothing }
        if sorted.count == 1 { return WorkoutBuilderCopy.skipChip(sorted[0]) }
        return "\(WorkoutBuilderCopy.skipChip(sorted[0])) +\(String(sorted.count - 1))"
    }

    // MARK: Plan

    @ViewBuilder
    private var planSection: some View {
        switch model.plan {
        case .needsGear:
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    Text(WorkoutBuilderCopy.needsGearLine).font(.subheadline)
                    Button(WorkoutBuilderCopy.chooseEquipment) { showGear = true }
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
                } footer: {
                    Text(WorkoutBuilderCopy.aboutMinutes(model.estimateMinutes))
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
            .accessibilityLabel(WorkoutBuilderCopy.exerciseInfo)
        } else {
            ExerciseStill(exerciseId: item.exerciseId)
        }
    }

    private var texts: some View {
        Button(action: onEdit) {
            VStack(alignment: .leading, spacing: 2) {
                Text(library.name(of: item)).font(.headline).foregroundStyle(.primary)
                if exercise == nil {
                    Text(WorkoutBuilderCopy.unknownExercise).font(.caption).foregroundStyle(.secondary)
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
        .accessibilityLabel(WorkoutBuilderCopy.swap)
        .disabled(exercise == nil)
    }

    @ViewBuilder
    private var detailLine: some View {
        let sets = WorkoutBuilderCopy.setsLine(item)
        if let weight = item.weight {
            Text("\(sets), \(WorkoutBuilderCopy.weightText(weight, unit: unit))").font(.subheadline).foregroundStyle(.secondary)
        } else if exercise?.takesWeight == true {
            (Text("\(sets), ") + Text(WorkoutBuilderCopy.addWeight).foregroundStyle(Theme.accent))
                .font(.subheadline).foregroundStyle(.secondary)
        } else {
            Text("\(sets), \(WorkoutBuilderCopy.bodyweight)").font(.subheadline).foregroundStyle(.secondary)
        }
    }
}

// MARK: Chips

struct Chip: View {
    let text: String
    var icon: KeylineIcon? = nil
    var prominent = false

    var body: some View {
        HStack(spacing: 6) {
            if let icon { KeylineGlyph(icon, size: 15, relativeTo: .subheadline) }
            Text(text).font(.subheadline.weight(.medium)).lineLimit(2).multilineTextAlignment(.leading)
        }
        .foregroundStyle(prominent ? Color.white : Color.primary)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(minHeight: 44)
        .background(Capsule().fill(prominent ? Theme.accent : Color(uiColor: .tertiarySystemFill)))
        .contentShape(Capsule())
    }
}

/// Lays chips out in rows, wrapping to the width (Dynamic Type up to AX5 included).
struct ChipFlow: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0, widest: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if x > 0 && x + size.width > width { y += row + spacing; x = 0; row = 0 }
            x += size.width + spacing
            row = max(row, size.height)
            widest = max(widest, min(x - spacing, width))
        }
        return CGSize(width: proposal.width ?? widest, height: y + row)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, row: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            if x > bounds.minX && x + size.width > bounds.maxX { y += row + spacing; x = bounds.minX; row = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: min(size.width, bounds.width), height: size.height))
            x += size.width + spacing
            row = max(row, size.height)
        }
    }
}

// MARK: Gear and skipped areas

struct GearPicker: View {
    @ObservedObject var model: WorkoutEditorModel
    @Environment(\.dismiss) private var dismiss
    /// nil until the person picks: "No equipment" is a pick, never a default.
    @State private var picked: Set<Gear>?

    var body: some View {
        List {
            Section {
                Toggle(WorkoutBuilderCopy.noEquipment, isOn: Binding(
                    get: { picked == [] },
                    set: { picked = $0 ? [] : nil }))
                    .frame(minHeight: 44)
            }
            Section {
                ForEach(Gear.allCases, id: \.self) { gear in
                    Toggle(WorkoutBuilderCopy.gear(gear), isOn: Binding(
                        get: { picked?.contains(gear) == true },
                        set: { on in
                            var next = picked ?? []
                            if on { next.insert(gear) } else { next.remove(gear) }
                            picked = next.isEmpty ? nil : next
                        }))
                        .frame(minHeight: 44)
                }
            } footer: {
                Text(WorkoutBuilderCopy.equipmentFootnote)
            }
        }
        .navigationTitle(WorkoutBuilderCopy.equipmentTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button(WorkoutBuilderCopy.cancel) { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button(WorkoutBuilderCopy.done) {
                    if let choice = picked { model.change { $0.gear = choice } }
                    dismiss()
                }
                .disabled(picked == nil)
            }
        }
        .onAppear { picked = model.request?.gear }
    }
}

struct SkipPicker: View {
    @ObservedObject var model: WorkoutEditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var picked: Set<BodyArea> = []

    var body: some View {
        List {
            Section {
                ForEach(BodyArea.allCases, id: \.self) { area in
                    Toggle(WorkoutBuilderCopy.area(area), isOn: Binding(
                        get: { picked.contains(area) },
                        set: { on in if on { picked.insert(area) } else { picked.remove(area) } }))
                        .frame(minHeight: 44)
                }
            } footer: {
                Text(WorkoutBuilderCopy.skipFootnote)
            }
        }
        .navigationTitle(WorkoutBuilderCopy.skipTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button(WorkoutBuilderCopy.cancel) { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button(WorkoutBuilderCopy.done) {
                    let choice = picked
                    model.change { $0.skipped = choice }
                    dismiss()
                }
            }
        }
        .onAppear { picked = model.request?.skipped ?? [] }
    }
}
