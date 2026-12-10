// The Body age detail (#426, decision 105e): the number and the real age, a 90-day chart of the shown value,
// the habit rows (display only), how it is calculated with its sources, and "Not medical advice". The gated
// states say what is missing ("8 of 14 days") or ask for the age and sex in Profile.

import SwiftUI
import OpenCircuitKit

struct BodyAgeDetailView: View {
    let summary: BodyAgeSummary
    var now = Date()

    @ScaledMetric(relativeTo: .largeTitle) private var heroSize: CGFloat = 56

    private var gate: BodyAge.Gate? {
        if case .gated(let g) = summary.state { return g }
        return nil
    }

    var body: some View {
        List {
            Section { hero }
            if let gate {
                Section {
                    Text(BodyAgeCopy.gate(gate)).font(.subheadline)
                    if summary.profileSet {
                        Text(BodyAgeCopy.gatedExplainer).font(.footnote).foregroundStyle(.secondary)
                    } else {
                        NavigationLink { UserProfileSettingsView() } label: {
                            Text("Open Profile")
                        }
                    }
                }
            }
            let chart = summary.profileSet ? summary.chartEntries(now: now) : []
            if chart.count >= 2 {
                Section {
                    MetricChartCard(title: BodyAgeCopy.chartTitle, unit: "", color: Theme.accent,
                                    data: chart.map { ($0.date, $0.shown) }, labelEveryDays: 21)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                } footer: {
                    Text(BodyAgeCopy.historyStarts)
                }
            }
            if summary.profileSet {
                Section {
                    if summary.habits.isEmpty {
                        Text(BodyAgeCopy.noHabitData).font(.subheadline).foregroundStyle(.secondary)
                    }
                    ForEach(summary.habits, id: \.habit) { row in
                        BodyAgeHabitRowView(row: row, note: row.habit == .activity
                            ? BodyAgeCopy.workoutsNote(counted: summary.workoutsCounted,
                                                       otherApps: summary.otherAppWorkoutsCounted)
                            : nil)
                    }
                } header: {
                    Text(BodyAgeCopy.habitsTitle)
                } footer: {
                    Text(BodyAgeCopy.habitsNote)
                }
            }
            Section(BodyAgeCopy.methodTitle) {
                ForEach(BodyAgeCopy.methodLines, id: \.self) { Text($0).font(.subheadline) }
                ForEach(HealthSources.source(.bodyAge).citations, id: \.self) { citation in
                    Link(destination: citation.url) {
                        Text(citation.text).font(.footnote).multilineTextAlignment(.leading)
                    }
                    .accessibilityHint(Text("Opens the source in Safari"))
                }
            }
            Section {
                Text(BodyAgeCopy.notMedicalAdvice).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle(BodyAgeCopy.title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private var hero: some View {
        let model = BodyAgeTileModel(summary)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(model.valueText ?? "—")
                    .font(.system(size: heroSize, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(model.valueText == nil ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary))
                Text(BodyAgeCopy.estimateTag).font(.footnote).foregroundStyle(.tertiary)
            }
            if let delta = model.deltaText {
                Text(delta).font(.headline)
            }
            if let age = summary.realAge {
                Text(BodyAgeCopy.realAge(age)).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(model.accessibilityLabel)
    }
}

struct BodyAgeHabitRowView: View {
    let row: BodyAge.HabitRow
    /// An extra footnote under the row (the activity row's workout count, decision 105k).
    var note: String? = nil

    private var tint: Color {
        switch row.verdict {
        case .better:  return Theme.hrv
        case .typical: return .secondary
        case .worse:   return .orange
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(BodyAgeCopy.habitTitle(row.habit)).font(.subheadline.weight(.semibold))
                Spacer(minLength: 8)
                Text(BodyAgeCopy.verdict(row.verdict)).font(.subheadline.weight(.medium)).foregroundStyle(tint)
            }
            Text(BodyAgeCopy.value(row)).font(.footnote).foregroundStyle(.secondary)
            Text(BodyAgeCopy.sentence(row)).font(.subheadline)
            Text(BodyAgeCopy.suggestion(row)).font(.footnote).foregroundStyle(.secondary)
            if let note {
                Text(note).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(note.map { "\(BodyAgeCopy.rowAccessibility(row)) \($0)" } ?? BodyAgeCopy.rowAccessibility(row))
    }
}
