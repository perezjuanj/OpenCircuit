// The sets section on top of a workout summary and in the history's detail (#504, decision 132m): each
// exercise with its sets, "Skipped" or partly done where true. Shown only when a set log matches the
// workout (device and start within 1 s). No praise and no "next time" line. The note says where things
// go, and never claims an Apple Health save that failed.

import OpenCircuitKit
import SwiftUI

struct WorkoutRunSetsSection: View {
    let entry: WorkoutSetLogEntry
    /// Whether Apple Health took the workout: only `true` says time, heart rate and calories went there.
    let savedToHealth: Bool?
    /// Off in the summary right after a workout, where the list should be short; on in the history.
    var showsPictures = true

    @AppStorage(WorkoutWeightUnit.key) private var bodyUnitRaw: String = ""
    @ObservedObject private var library = ExerciseLibrary.shared
    @Environment(\.dynamicTypeSize) private var typeSize

    private var unit: WeightUnit { WorkoutWeightUnit.unit(bodyUnitRaw) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(entry.savedWorkoutName).font(.title3.weight(.bold)).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 0) {
                let results = WorkoutSetLogs.results(entry)
                ForEach(Array(results.enumerated()), id: \.element.row.id) { index, result in
                    row(result)
                    if index < results.count - 1 { Divider() }
                }
            }
            .padding(.horizontal)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(uiColor: .secondarySystemBackground)))
            Text(savedToHealth == true ? WorkoutRunCopy.noteSaved : WorkoutRunCopy.noteLocalOnly)
                .font(.footnote).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ result: WorkoutSetLogs.RowResult) -> some View {
        // At the accessibility sizes the picture goes above the text, so the name keeps the full width.
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            if showsPictures { ExerciseStill(exerciseId: result.row.exerciseId) }
            VStack(alignment: .leading, spacing: 2) {
                Text(library.name(of: result.row)).font(.headline)
                Text(detail(result)).font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, showsPictures ? 10 : 6)
        .accessibilityElement(children: .combine)
    }

    private func detail(_ result: WorkoutSetLogs.RowResult) -> String {
        switch result.status {
        case .skipped:
            return WorkoutRunCopy.skipped
        case .done:
            return WorkoutRunCopy.setsLine(result.sets, unit: unit)
        case .partly:
            return WorkoutRunCopy.setsLine(result.sets, unit: unit) + "\n"
                + WorkoutRunCopy.partly(result.sets.count, of: result.row.sets) // i18n: machine
        }
    }
}

/// The section for a finished workout, when its log exists.
struct WorkoutRunSummarySets: View {
    let device: WorkoutRunDevice?
    let start: Date
    let savedToHealth: Bool?
    var showsPictures = true
    @ObservedObject private var logs = WorkoutSetLogStore.shared

    var body: some View {
        Group {
            if let entry = match {
                WorkoutRunSetsSection(entry: entry, savedToHealth: savedToHealth, showsPictures: showsPictures)
            }
        }
        .task { if !logs.loaded { await logs.load() } }
    }

    private var match: WorkoutSetLogEntry? {
        if let device { return logs.entry(device: device, start: start) }
        return logs.entry(start: start, preferring: .ring)
    }
}
