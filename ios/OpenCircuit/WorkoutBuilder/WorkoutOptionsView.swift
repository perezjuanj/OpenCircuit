// The options a workout is built from (#504): duration, focus, effort, equipment and the areas to skip.
// One sheet over a draft: nothing changes until "Build workout" is tapped, then all of it at once.

import OpenCircuitKit
import SwiftUI

struct WorkoutOptionsView: View {
    @State private var draft: WorkoutRequest
    private let lowRecoveryNote: Bool
    private let onCancel: () -> Void
    private let onBuild: (WorkoutRequest) -> Void

    init(request: WorkoutRequest, lowRecoveryNote: Bool, onCancel: @escaping () -> Void,
         onBuild: @escaping (WorkoutRequest) -> Void) {
        _draft = State(initialValue: request)
        self.lowRecoveryNote = lowRecoveryNote
        self.onCancel = onCancel
        self.onBuild = onBuild
    }

    var body: some View {
        List {
            Section {
                Picker(WorkoutBuilderCopy.minutesTitle, selection: $draft.minutes) {
                    ForEach(WorkoutRequest.minuteChoices, id: \.self) { Text(WorkoutBuilderCopy.minutes($0)).tag($0) }
                }
                .frame(minHeight: 44)
                Picker(WorkoutBuilderCopy.focusTitle, selection: $draft.focus) {
                    ForEach(WorkoutFocus.allCases, id: \.self) { Text(WorkoutBuilderCopy.focus($0)).tag($0) }
                }
                .frame(minHeight: 44)
                // Decision 133f: a muscle to lean into; a misread one is visible here and in the title.
                Picker(WorkoutBuilderCopy.emphasisTitle, selection: $draft.emphasis) {
                    Text(WorkoutBuilderCopy.noEmphasis).tag(WorkoutEmphasis?.none)
                    ForEach(WorkoutEmphasis.allCases, id: \.self) {
                        Text(WorkoutBuilderCopy.emphasis($0)).tag(WorkoutEmphasis?.some($0))
                    }
                }
                .frame(minHeight: 44)
                Picker(WorkoutBuilderCopy.effortTitle, selection: $draft.effort) {
                    ForEach(WorkoutEffort.allCases, id: \.self) { Text(WorkoutBuilderCopy.effort($0)).tag($0) }
                }
                .frame(minHeight: 44)
            } footer: {
                if lowRecoveryNote { Text(WorkoutBuilderCopy.lowRecoveryLine) }
            }
            Section {
                NavigationLink {
                    GearPicker(gear: $draft.gear)
                } label: {
                    row(WorkoutBuilderCopy.equipmentTitle, gearValue, missing: draft.gear == nil)
                }
                NavigationLink {
                    SkipPicker(skipped: $draft.skipped)
                } label: {
                    row(WorkoutBuilderCopy.skipTitle,
                        draft.skipped.isEmpty ? WorkoutBuilderCopy.noAreas : WorkoutBuilderCopy.areaList(draft.skipped))
                }
            }
            Section {
                Button { onBuild(draft) } label: {
                    Text(WorkoutBuilderCopy.build).font(.headline).frame(maxWidth: .infinity, minHeight: 50)
                }
                .buttonStyle(.borderedProminent)
                .disabled(draft.gear == nil)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            } footer: {
                Text(WorkoutBuilderCopy.estimateFootnote)
            }
        }
        // Every row opens its own list, like Equipment and Skip areas. Not menus: in this sheet they never
        // opened under a UI test.
        .pickerStyle(.navigationLink)
        .navigationTitle(WorkoutBuilderCopy.optionsTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button(WorkoutBuilderCopy.cancel, action: onCancel) }
        }
        .tint(Theme.accent)
    }

    private var gearValue: String {
        guard let gear = draft.gear else { return WorkoutBuilderCopy.chooseEquipment }
        return gear.isEmpty ? WorkoutBuilderCopy.noEquipment : WorkoutBuilderCopy.gearList(gear)
    }

    /// The title with its value beside it, or under it when both don't fit on one line.
    private func row(_ title: String, _ value: String, missing: Bool = false) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                Text(title)
                Spacer(minLength: 12)
                Text(value).foregroundStyle(missing ? Theme.accent : Color.secondary)
            }
            .lineLimit(1)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(value).font(.subheadline).foregroundStyle(missing ? Theme.accent : Color.secondary)
            }
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
    }
}

struct GearPicker: View {
    /// nil until the person picks: "No equipment" is a pick, never a default.
    @Binding var gear: Set<Gear>?

    var body: some View {
        List {
            Section {
                Toggle(WorkoutBuilderCopy.noEquipment, isOn: Binding(
                    get: { gear == [] },
                    set: { gear = $0 ? [] : nil }))
                    .frame(minHeight: 44)
            }
            Section {
                ForEach(Gear.allCases, id: \.self) { piece in
                    Toggle(WorkoutBuilderCopy.gear(piece), isOn: Binding(
                        get: { gear?.contains(piece) == true },
                        set: { on in
                            var next = gear ?? []
                            if on { next.insert(piece) } else { next.remove(piece) }
                            gear = next.isEmpty ? nil : next
                        }))
                        .frame(minHeight: 44)
                }
            } footer: {
                Text(WorkoutBuilderCopy.equipmentFootnote)
            }
        }
        .navigationTitle(WorkoutBuilderCopy.equipmentTitle)
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct SkipPicker: View {
    @Binding var skipped: Set<BodyArea>

    var body: some View {
        List {
            Section {
                ForEach(BodyArea.allCases, id: \.self) { area in
                    Toggle(WorkoutBuilderCopy.area(area), isOn: Binding(
                        get: { skipped.contains(area) },
                        set: { on in if on { skipped.insert(area) } else { skipped.remove(area) } }))
                        .frame(minHeight: 44)
                }
            } footer: {
                Text(WorkoutBuilderCopy.skipFootnote)
            }
        }
        .navigationTitle(WorkoutBuilderCopy.skipTitle)
        .navigationBarTitleDisplayMode(.inline)
    }
}
