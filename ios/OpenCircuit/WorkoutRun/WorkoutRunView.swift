// The run screen (#504, decisions 132d to 132j): shown by the ring's and the strap's workout sheet in
// place of their live screen while a run belongs to the running workout, so Minimize, the way back from
// the Activity tab, the Live Activity link and the call-pause prompt keep working. One primary button
// per moment (Set done, Start hold, Skip rest), Pause and Skip under it, Undo when there is a set to take
// back, the exercise list behind the toolbar button, and the existing hold-to-end control at all times.

import OpenCircuitKit
import SwiftUI

struct WorkoutRunView: View {
    let coordinator: WorkoutRunCoordinator

    /// The coordinator's set log (the shared one in the app).
    @ObservedObject private var logs: WorkoutSetLogStore
    @AppStorage(WorkoutWeightUnit.key) private var bodyUnitRaw: String = ""
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var showList = false
    @State private var confirmPause = false
    @State private var confirmEnd = false
    /// The screen's height, so the picture and the rest ring shrink on the small phones and the
    /// readouts under them stay in view above the pinned controls.
    @State private var height: CGFloat = 800

    private var unit: WeightUnit { WorkoutWeightUnit.unit(bodyUnitRaw) }

    init(coordinator: WorkoutRunCoordinator) {
        self.coordinator = coordinator
        _logs = ObservedObject(wrappedValue: coordinator.store)
    }

    private var restSide: CGFloat { typeSize.isAccessibilitySize ? 180 : mediaSide }

    /// An iPhone SE or a phone as short (132q-7): the rest screen puts minus and plus beside its ring.
    /// Read from the screen, not this view: the sheet's own height is under 700 pt on most phones.
    private var compactHeight: Bool { Self.screenHeight < 700 && !typeSize.isAccessibilitySize }

    private static var screenHeight: CGFloat {
        (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.screen.bounds.height ?? 800
    }

    /// The side of the picture and of the rest ring: 220 pt on the larger phones, less on an iPhone SE.
    private var mediaSide: CGFloat {
        // At accessibility sizes the picture gives its room to the steppers (132q-6).
        if typeSize.isAccessibilitySize { return 110 }
        let most: CGFloat = 220
        return min(most, max(130, (height * 0.25).rounded()))
    }

    var body: some View {
        Group {
            if let run = coordinator.run, let recorder = coordinator.recorder {
                layout(run, recorder: recorder)
                .toolbar { toolbar(run) }
                .sheet(isPresented: $showList) {
                    WorkoutRunListSheet(coordinator: coordinator) { showList = false }
                }
            } else {
                // Between the end and the summary: never a blank screen.
                ProgressView()
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        .onAppear { RestNotification.runScreenInFront = true }
        .onDisappear {
            RestNotification.runScreenInFront = false
            // Minimized by a swipe: what is typed is saved to its own row; an invalid value stays open.
            coordinator.commitEdits()
        }
    }

    @ToolbarContentBuilder
    private func toolbar(_ run: WorkoutRun) -> some ToolbarContent {
        ToolbarItem(placement: .principal) {
            Group {
                switch run.phase {
                case .rest: Text(WorkoutRunCopy.rest)
                case .allDone: Text(WorkoutRunCopy.setsDone(run.doneSets, of: run.totalSets))
                case .exercise, .hold:
                    Text(WorkoutRunCopy.position(run.current + 1, of: run.rows.count))
                        .accessibilityLabel(WorkoutRunCopy.exercisePosition(run.current + 1, of: run.rows.count))
                }
            }
            .font(.headline)
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button { if coordinator.commitEdits() { showList = true } } label: {
                KeylineGlyph(.list, size: 22, relativeTo: .body).frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel(WorkoutRunCopy.allExercises)
        }
    }

    // MARK: Readouts

    @ViewBuilder
    private func readouts(_ run: WorkoutRun, recorder: any WorkoutRunRecording) -> some View {
        switch run.phase {
        case .exercise, .hold:
            if let row = run.currentRow { exercise(run, row: row) }
        case .rest(let rest):
            restView(run, rest: rest)
        case .allDone:
            allDone(run)
        }
        stats(run, recorder: recorder)
        if logs.writeFailed {
            // Said once, in plain words; the set stays in memory and is written with the next one.
            HStack(alignment: .top, spacing: 8) {
                KeylineGlyph(.circleAlert, size: 16, relativeTo: .caption).foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(WorkoutRunCopy.setNotSaved).font(.footnote).foregroundStyle(.secondary)
            }
            .padding(.horizontal)
        }
        if run.isPaused {
            HStack(alignment: .top, spacing: 8) {
                KeylineGlyph(.pause, size: 16, relativeTo: .caption).foregroundStyle(.orange)
                Text(WorkoutRunCopy.paused).font(.footnote).foregroundStyle(.secondary)
            }
            .padding(.horizontal)
        }
    }

    private func exercise(_ run: WorkoutRun, row: WorkoutRun.Row) -> some View {
        VStack(spacing: 12) {
            // On an iPhone SE the picture gives 40 pt to the paused line, which would otherwise sit under
            // the pinned controls (132q-7). The rest ring keeps its size.
            let side = compactHeight ? 110 : mediaSide
            ExerciseAnimation(exerciseId: row.item.exerciseId, stillSize: side - 16)
                .frame(maxWidth: side, maxHeight: side)
                .padding(.horizontal)
            // Capped at the second accessibility size, so the steppers stay in view at the largest ones.
            Text(row.name)
                .font(.title2.weight(.bold))
                .multilineTextAlignment(.center)
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                .accessibilityAddTraits(.isHeader)
            Text(setLine(run, row: row))
                .font(.subheadline).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)
            if case .hold(let hold) = run.phase {
                holdCountdown(run, hold: hold, row: row)
            } else {
                steppers(run, row: row)
            }
        }
        .padding(.horizontal)
        .id(row.id)
    }

    private func setLine(_ run: WorkoutRun, row: WorkoutRun.Row) -> String {
        var line = WorkoutRunCopy.set(run.currentSetNumber, of: row.item.sets, perSide: row.perSide)
        if let last = WorkoutSetLogs.lastTime(row.item.exerciseId, setNumber: run.currentSetNumber,
                                              in: logs.entries, excluding: coordinator.entry?.id) {
            line += ". " + WorkoutRunCopy.lastTime(last, unit: unit) // i18n: machine
        }
        return line
    }

    @ViewBuilder
    private func steppers(_ run: WorkoutRun, row: WorkoutRun.Row) -> some View {
        let draft = run.draft(row.id)
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))
        layout {
            RunWeightStepper(coordinator: coordinator, rowId: row.id, weight: draft.weight, unit: unit)
            if row.isHold {
                RunCountStepper(coordinator: coordinator, rowId: row.id, kind: .seconds, title: WorkoutRunCopy.seconds,
                                value: draft.seconds ?? row.item.holdSeconds ?? 0, range: WorkoutItem.holdRange, step: 5,
                                downLabel: WorkoutRunCopy.secondsStepDown, upLabel: WorkoutRunCopy.secondsStepUp)
            } else {
                RunCountStepper(coordinator: coordinator, rowId: row.id, kind: .reps, title: WorkoutRunCopy.reps,
                                value: draft.reps ?? row.item.reps ?? 0, range: WorkoutItem.repRange, step: 1,
                                downLabel: WorkoutRunCopy.repsStepDown, upLabel: WorkoutRunCopy.repsStepUp)
            }
        }
    }

    private func holdCountdown(_ run: WorkoutRun, hold: WorkoutRun.Hold, row: WorkoutRun.Row) -> some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            let left = Int(run.holdRemaining(at: context.date).rounded(.up))
            VStack(spacing: 4) {
                Text(Self.clock(left))
                    .font(.system(size: 64, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.5)
                if row.perSide {
                    Text(WorkoutRunCopy.side(hold.side)).font(.headline).foregroundStyle(.secondary)
                }
            }
            // "First side, 0:26 left": VoiceOver says how much of the hold is left (132q-5).
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(WorkoutRunCopy.accessibilityHoldLeft(Self.clock(left), side: row.perSide ? hold.side : nil))
        }
    }

    private func restView(_ run: WorkoutRun, rest: WorkoutRun.Rest) -> some View {
        VStack(spacing: compactHeight ? 12 : 16) {
            if compactHeight {
                // An iPhone SE: minus and plus beside the ring, so the stats under the card stay in view.
                HStack(spacing: 12) {
                    restButton(less: true, run: run)
                    restRing(run, rest: rest)
                    restButton(less: false, run: run)
                }
            } else {
                restRing(run, rest: rest)
                let layout = typeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))
                layout {
                    restButton(less: true, run: run)
                    restButton(less: false, run: run)
                }
            }
            if let row = run.currentRow { nextCard(run, row: row) }
        }
        .padding(.horizontal)
    }

    private func restRing(_ run: WorkoutRun, rest: WorkoutRun.Rest) -> some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            let left = run.restRemaining(at: context.date)
            let fraction = rest.total > 0 ? min(1, max(0, left / Double(rest.total))) : 0
            ZStack {
                Circle().stroke(Color.secondary.opacity(0.25), lineWidth: 12)
                Circle().trim(from: 0, to: fraction)
                    .stroke(Theme.accent, style: StrokeStyle(lineWidth: 12, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                VStack(spacing: 2) {
                    Text(Self.clock(Int(left.rounded(.up))))
                        .font(.system(size: 64, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.4)
                    Text(WorkoutRunCopy.restOf(Self.clock(rest.total)))
                        .font(.subheadline).foregroundStyle(.secondary)
                        .lineLimit(1).minimumScaleFactor(0.5)
                        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                }
                .padding(24)
            }
            // The ring keeps its size at accessibility sizes: nothing on the rest screen competes with it.
            .frame(maxWidth: restSide, maxHeight: restSide)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(WorkoutRunCopy.accessibilityRestLeft(Self.clock(Int(left.rounded(.up)))))
        }
    }

    private func restButton(less: Bool, run: WorkoutRun) -> some View {
        Button { coordinator.adjustRest(by: less ? -WorkoutRun.restStep : WorkoutRun.restStep) } label: {
            Text(less ? WorkoutRunCopy.lessRest : WorkoutRunCopy.moreRest)
                .font(.headline).lineLimit(1).minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.bordered)
        .accessibilityLabel(less ? WorkoutRunCopy.lessRestLabel : WorkoutRunCopy.moreRestLabel)
        .disabled(run.isPaused)
    }

    private func nextCard(_ run: WorkoutRun, row: WorkoutRun.Row) -> some View {
        let draft = run.draft(row.id)
        var detail = WorkoutRunCopy.set(run.currentSetNumber, of: row.item.sets, perSide: row.perSide)
        let amount = row.isHold ? WorkoutBuilderCopy.seconds(draft.seconds ?? row.item.holdSeconds ?? 0)
            : String(draft.reps ?? row.item.reps ?? 0)
        if let weight = draft.weight {
            detail += ", " + WorkoutBuilderCopy.weightText(weight, unit: unit) + " × " + amount // i18n: machine
        } else {
            detail += ", " + amount // i18n: machine
        }
        return VStack(alignment: .leading, spacing: 8) {
            Text(WorkoutRunCopy.next).font(.subheadline).foregroundStyle(.secondary)
            HStack(spacing: 12) {
                ExerciseStill(exerciseId: row.item.exerciseId)
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.name).font(.headline)
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(uiColor: .secondarySystemBackground)))
        .accessibilityElement(children: .combine)
    }

    private func allDone(_ run: WorkoutRun) -> some View {
        VStack(spacing: 10) {
            KeylineGlyph(.circleCheck, size: 48, relativeTo: .largeTitle).foregroundStyle(Theme.accent)
                .accessibilityHidden(true)
            Text(WorkoutRunCopy.allDoneTitle).font(.title2.weight(.bold)).multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            Text(WorkoutRunCopy.allDoneBody).font(.body).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if run.skippedSetsLeft > 0 {
                Text(WorkoutRunCopy.skippedLeft(run.skippedSetsLeft))
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
        }
        .padding()
        .padding(.top, 24)
    }

    /// Re-read at least once a second whatever else changes (132q-2): a reading turns stale by the clock
    /// alone, and while the workout is paused with no new reading nothing else redraws the screen.
    private func stats(_ run: WorkoutRun, recorder: any WorkoutRunRecording) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            statsRow(run, recorder: recorder)
        }
    }

    private func statsRow(_ run: WorkoutRun, recorder: any WorkoutRunRecording) -> some View {
        let bpm = recorder.heartRate
        let zone = recorder.heartRateZone?.rawValue
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            stat(Self.clock(Int(recorder.activeSeconds)), WorkoutRunCopy.time, color: .primary)
            stat(bpm.map { String($0) } ?? "--", zone.map(WorkoutRunCopy.bpmZone) ?? WorkoutRunCopy.bpm,
                 color: bpm == nil ? .secondary : .red)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(WorkoutRunCopy.accessibilityHeartRate(bpm, zone: zone))
            stat(WorkoutRunCopy.setsDone(run.doneSets, of: run.totalSets), WorkoutRunCopy.sets, color: .primary)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(WorkoutRunCopy.accessibilitySetsDone(run.doneSets, of: run.totalSets))
        }
        .padding(.horizontal)
    }

    private func stat(_ value: String, _ label: String, color: Color) -> some View {
        VStack(spacing: 2) {
            Text(value).font(.title2.weight(.semibold)).monospacedDigit().foregroundStyle(color)
                .lineLimit(1).minimumScaleFactor(0.6)
            Text(label).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    // MARK: Controls

    /// Default text sizes: the readouts above, every control pinned under them (scrolling only when the
    /// screen is too short). Accessibility sizes (132q-6): only the primary button is pinned; Pause,
    /// Skip, Undo and End scroll with the rest, so the steppers keep the room.
    @ViewBuilder
    private func layout(_ run: WorkoutRun, recorder: any WorkoutRunRecording) -> some View {
        if typeSize.isAccessibilitySize {
            ScrollView {
                VStack(spacing: 16) {
                    readouts(run, recorder: recorder)
                    VStack(spacing: 8) {
                        secondaryRow(run, recorder: recorder)
                        endButton(run)
                    }
                    .padding(.horizontal)
                    .padding(.bottom)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if run.phase != .allDone {
                    primary(run)
                        .padding(.horizontal)
                        .padding(.vertical, 8)
                        .background(Color(.systemBackground))
                }
            }
        } else {
            LiveWorkoutScaffold(spacing: compactHeight ? 12 : 16) {
                readouts(run, recorder: recorder)
            } controls: {
                VStack(spacing: 8) {
                    primary(run)
                    secondaryRow(run, recorder: recorder)
                    endButton(run)
                }
                .padding()
            }
        }
    }

    /// The confirmation sits right on the button that asked for it (Juan, 2026-12-30): on a regular-width
    /// screen `.confirmationDialog` anchors to wherever its own view ends up, not to the tap; attached up
    /// on the whole screen that is its top edge, nowhere near Pause or End.
    private func endButton(_ run: WorkoutRun) -> some View {
        HoldToEndButton(title: run.phase == .allDone ? WorkoutRunCopy.endWorkout : WorkoutRunCopy.end) {
            if coordinator.commitEdits() { confirmEnd = true }
        }
        .confirmationDialog(WorkoutRunCopy.endTitle, isPresented: $confirmEnd, titleVisibility: .visible) {
            Button(WorkoutRunCopy.endConfirm, role: .destructive) { Task { await coordinator.endWorkout() } }
            Button(WorkoutRunCopy.keepGoing, role: .cancel) {}
        } message: {
            Text(WorkoutRunCopy.endMessage)
        }
    }

    @ViewBuilder
    private func primary(_ run: WorkoutRun) -> some View {
        switch run.phase {
        case .exercise:
            if run.currentRow?.isHold == true {
                primaryButton(WorkoutRunCopy.startHold, icon: .play) { coordinator.startHold() }
                    .disabled(run.isPaused)
            } else {
                primaryButton(WorkoutRunCopy.setDone, icon: .check) { coordinator.setDone() }
            }
        case .hold:
            primaryButton(WorkoutRunCopy.setDone, icon: .check) { coordinator.setDone() }
        case .rest:
            primaryButton(WorkoutRunCopy.skipRest, icon: nil) { coordinator.skipRest() }
        case .allDone:
            EmptyView()
        }
    }

    private func primaryButton(_ title: String, icon: KeylineIcon?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label {
                Text(title)
            } icon: {
                if let icon { KeylineGlyph(icon, size: 18, relativeTo: .headline) }
            }
            .font(.headline)
            .frame(maxWidth: .infinity, minHeight: 50)
        }
        .buttonStyle(.borderedProminent)
    }

    private func secondaryRow(_ run: WorkoutRun, recorder: any WorkoutRunRecording) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 4)) : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            Button {
                if recorder.isPaused { coordinator.resume() } else if coordinator.commitEdits() { confirmPause = true }
            } label: {
                Label {
                    Text(recorder.isPaused ? WorkoutRunCopy.resume : WorkoutRunCopy.pause).lineLimit(1).minimumScaleFactor(0.7)
                } icon: {
                    KeylineGlyph(recorder.isPaused ? .play : .pause, size: 18, relativeTo: .body)
                }
                .frame(maxWidth: .infinity, minHeight: 44)
            }
            .confirmationDialog(WorkoutRunCopy.pauseTitle, isPresented: $confirmPause, titleVisibility: .visible) {
                Button(WorkoutRunCopy.pauseConfirm) { coordinator.pause() }
                Button(WorkoutRunCopy.keepGoing, role: .cancel) {}
            } message: {
                Text(WorkoutRunCopy.pauseMessage)
            }
            if run.phase == .exercise || isHold(run) {
                Button { coordinator.skipExercise() } label: {
                    Label { Text(WorkoutRunCopy.skip).lineLimit(1).minimumScaleFactor(0.7) } icon: { KeylineGlyph(.skipForward, size: 18, relativeTo: .body) }
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .accessibilityHint(WorkoutRunCopy.skipHint)
            }
            if run.canUndo {
                Button { coordinator.undo() } label: {
                    Label { Text(WorkoutRunCopy.undo).lineLimit(1).minimumScaleFactor(0.7) } icon: { KeylineGlyph(.undo, size: 18, relativeTo: .body) }
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .accessibilityHint(WorkoutRunCopy.undoHint)
            }
        }
        .buttonStyle(.borderless)
    }

    private func isHold(_ run: WorkoutRun) -> Bool {
        if case .hold = run.phase { return true }
        return false
    }

    /// "0:56", "12:48", "1:02:03".
    static func clock(_ seconds: Int) -> String {
        let s = max(0, seconds)
        let h = s / 3600, m = (s % 3600) / 60, r = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, r) : String(format: "%d:%02d", m, r) // i18n: machine
    }
}

// MARK: - Steppers

/// Weight: minus, the number (tap to type it), plus. Steps of 2.5 kg or 5 lb; stepping down to 0 clears
/// the weight. No weight reads "Add weight", never a guessed number (132f). What is typed lives in the
/// coordinator with the row it belongs to, so every action on the screen saves it first (132q-1).
struct RunWeightStepper: View {
    let coordinator: WorkoutRunCoordinator
    let rowId: UUID
    let weight: WorkoutWeight?
    let unit: WeightUnit

    @Environment(\.locale) private var locale
    @FocusState private var focused: Bool

    private var edit: WorkoutRunCoordinator.WeightEdit? {
        coordinator.weightEdit?.rowId == rowId ? coordinator.weightEdit : nil
    }

    var body: some View {
        VStack(spacing: 4) {
            Text(WorkoutRunCopy.weightTitle(unit)).font(.subheadline).foregroundStyle(.secondary)
            HStack(spacing: 4) {
                // No weight: nothing to take off, and "Add weight" gets the room the minus would take.
                if weight != nil || edit != nil {
                    stepButton(.minus, label: WorkoutRunCopy.weightStepDown) {
                        coordinator.stepWeight(up: false, for: rowId, unit: unit)
                    }
                }
                if edit != nil {
                    TextField(WorkoutRunCopy.addWeight, text: Binding(
                        get: { coordinator.weightEdit?.draft.text ?? "" },
                        set: { coordinator.weightEdit?.draft.text = $0 }))
                        .keyboardType(.decimalPad)
                        .multilineTextAlignment(.center)
                        .font(.title.weight(.bold))
                        .focused($focused)
                        .onSubmit { coordinator.commitWeight() }
                        .onAppear { focused = true }
                        .frame(minHeight: 44)
                        .accessibilityLabel(WorkoutRunCopy.weightTitle(unit))
                } else {
                    Button { coordinator.beginWeight(for: rowId, unit: unit, locale: locale) } label: {
                        Text(weight.map { TypedValue.editText($0, in: unit, locale: locale) } ?? WorkoutRunCopy.addWeight)
                            .font(weight == nil ? .headline : .title.weight(.bold))
                            .monospacedDigit()
                            // "Add weight" may take two lines in the longer languages, never an ellipsis.
                            .lineLimit(weight == nil ? 2 : 1).minimumScaleFactor(weight == nil ? 0.6 : 0.5)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(WorkoutRunCopy.weightTitle(unit))
                    .accessibilityValue(weight.map { WorkoutBuilderCopy.weightText($0, unit: unit) } ?? WorkoutRunCopy.addWeight)
                    .accessibilityHint(WorkoutRunCopy.typeValueHint)
                }
                stepButton(.plus, label: WorkoutRunCopy.weightStepUp) {
                    coordinator.stepWeight(up: true, for: rowId, unit: unit)
                }
            }
            if let problem = edit?.draft.problem {
                Text(WorkoutBuilderCopy.weightProblem(problem)).font(.footnote).foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(uiColor: .secondarySystemBackground)))
        .toolbar {
            if edit != nil {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button(WorkoutBuilderCopy.done) { focused = false }
                }
            }
        }
        // Focus loss and Return save the draft (the typed-value rules); a unit flip saves it first.
        .onChange(of: focused) { _, now in if !now { coordinator.commitWeight() } }
        .onChange(of: unit) { _, newUnit in if edit != nil { coordinator.weightUnitChanged(to: newUnit) } }
    }

    private func stepButton(_ icon: KeylineIcon, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            KeylineGlyph(icon, size: 20, relativeTo: .title3).frame(minWidth: 44, minHeight: 44)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(label)
    }
}

/// Reps or seconds: minus, the number (tap to type it), plus.
struct RunCountStepper: View {
    let coordinator: WorkoutRunCoordinator
    let rowId: UUID
    let kind: WorkoutRunCoordinator.CountKind
    let title: String
    let value: Int
    let range: ClosedRange<Int>
    let step: Int
    let downLabel: String
    let upLabel: String

    @Environment(\.locale) private var locale
    @FocusState private var focused: Bool

    private var edit: WorkoutRunCoordinator.CountEdit? {
        guard let edit = coordinator.countEdit, edit.rowId == rowId, edit.kind == kind else { return nil }
        return edit
    }

    var body: some View {
        VStack(spacing: 4) {
            Text(title).font(.subheadline).foregroundStyle(.secondary)
            HStack(spacing: 4) {
                stepButton(.minus, label: downLabel) { coordinator.stepCount(kind, by: -step, for: rowId) }
                    .disabled(edit == nil && value <= range.lowerBound)
                if edit != nil {
                    TextField(title, text: Binding(
                        get: { coordinator.countEdit?.text ?? "" },
                        set: { coordinator.countEdit?.text = $0 }))
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.center)
                        .font(.title.weight(.bold))
                        .focused($focused)
                        .onSubmit { coordinator.commitCount() }
                        .onAppear { focused = true }
                        .frame(minHeight: 44)
                        .accessibilityLabel(title)
                } else {
                    Button { coordinator.beginCount(kind, for: rowId, locale: locale) } label: {
                        Text(String(value))
                            .font(.title.weight(.bold)).monospacedDigit()
                            .lineLimit(1).minimumScaleFactor(0.5)
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(title)
                    .accessibilityValue(String(value))
                    .accessibilityHint(WorkoutRunCopy.typeValueHint)
                }
                stepButton(.plus, label: upLabel) { coordinator.stepCount(kind, by: step, for: rowId) }
                    .disabled(edit == nil && value >= range.upperBound)
            }
            if let problem = edit?.problem {
                Text(WorkoutBuilderCopy.repsProblem(problem)).font(.footnote).foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(uiColor: .secondarySystemBackground)))
        .toolbar {
            if edit != nil {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button(WorkoutBuilderCopy.done) { focused = false }
                }
            }
        }
        .onChange(of: focused) { _, now in if !now { coordinator.commitCount() } }
    }

    private func stepButton(_ icon: KeylineIcon, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            KeylineGlyph(icon, size: 20, relativeTo: .title3).frame(minWidth: 44, minHeight: 44)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(label)
    }
}

enum RunTypedCount {
    /// A whole number in `range`, the whole text read in the view's locale (the 131 typed-value rules).
    static func parse(_ text: String, range: ClosedRange<Int>, locale: Locale) -> Result<Int, TypedValue.Problem> {
        guard let value = TypedValue.number(text, locale: locale), value == value.rounded(), abs(value) < 1e6
        else { return .failure(.notANumber) }
        guard value > 0, Int(value) >= range.lowerBound else { return .failure(.notPositive) }
        guard Int(value) <= range.upperBound else { return .failure(.tooLarge) }
        return .success(Int(value))
    }
}

// MARK: - The list

/// Every exercise with its sets done; tapping one goes to it (132e). Finished rows can't be picked.
struct WorkoutRunListSheet: View {
    let coordinator: WorkoutRunCoordinator
    var onClose: () -> Void

    var body: some View {
        NavigationStack {
            List {
                if let run = coordinator.run {
                    ForEach(Array(run.rows.enumerated()), id: \.element.id) { index, row in
                        Button {
                            coordinator.jump(to: row.id)
                            onClose()
                        } label: {
                            HStack(spacing: 12) {
                                ExerciseStill(exerciseId: row.item.exerciseId)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(row.name).font(.headline).foregroundStyle(.primary)
                                    Text(status(run, row: row, index: index))
                                        .font(.subheadline).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(run.isFinished(row))
                        .accessibilityElement(children: .combine)
                    }
                } else {
                    Text(WorkoutRunCopy.allDoneTitle).foregroundStyle(.secondary)
                }
            }
            .navigationTitle(WorkoutRunCopy.allExercises)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button(WorkoutBuilderCopy.done) { onClose() } }
            }
        }
    }

    private func status(_ run: WorkoutRun, row: WorkoutRun.Row, index: Int) -> String {
        var parts = [WorkoutRunCopy.setsOf(run.done(row.id), row.item.sets)]
        if run.skipped.contains(row.id) && !run.isFinished(row) { parts.append(WorkoutRunCopy.skipped) }
        if index == run.current && run.phase != .allDone { parts.append(WorkoutRunCopy.current) }
        return parts.joined(separator: " · ") // i18n: machine
    }
}
