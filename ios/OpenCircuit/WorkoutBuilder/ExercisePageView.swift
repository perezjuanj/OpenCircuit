// The exercise page (#504, decision 131o): the moving picture, worked muscles, steps, the credit line
// with links, and "General information, not medical advice". Reached from any picture.

import OpenCircuitKit
import SwiftUI

enum ExerciseCredit {
    static let sourceURL = URL(string: "https://github.com/yupipi93/open-exercises-3d/tree/2e71b32c9f78c1c9302772638204fbfafae1e86c")!
    static let licenceURL = URL(string: "https://creativecommons.org/licenses/by-sa/4.0/")!
}

struct ExercisePageView: View {
    let exerciseId: String
    @ObservedObject private var library = ExerciseLibrary.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.sectionSpacing) {
                if let exercise = library.exercise(exerciseId) {
                    ExerciseAnimation(exerciseId: exerciseId)
                        .frame(maxWidth: .infinity)
                    Text(exercise.name(in: library.language))
                        .font(.title2.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    muscles(exercise)
                    steps(exercise)
                } else {
                    ExerciseStill(exerciseId: exerciseId, size: 200).frame(maxWidth: .infinity)
                    Text(WorkoutBuilderCopy.unknownExercise).font(.subheadline).foregroundStyle(.secondary)
                }
                ExerciseCreditView()
                Text(WorkoutBuilderCopy.notMedicalAdvice).font(.footnote).foregroundStyle(.secondary)
            }
            .padding()
        }
        .background(Theme.pageBackground)
        .navigationTitle(library.exercise(exerciseId)?.name(in: library.language) ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .task { await library.loaded() }
    }

    private func muscles(_ e: Exercise) -> some View {
        OCCard(spacing: 8) {
            Text(WorkoutBuilderCopy.worked).font(.headline).accessibilityAddTraits(.isHeader)
            if !e.muscles.primary.isEmpty {
                LabeledContent(WorkoutBuilderCopy.mainly) {
                    Text(e.muscles.primary.map(WorkoutBuilderCopy.muscle).formatted(.list(type: .and)))
                        .multilineTextAlignment(.trailing)
                }
                .font(.subheadline)
            }
            if !e.muscles.secondary.isEmpty {
                LabeledContent(WorkoutBuilderCopy.also) {
                    Text(e.muscles.secondary.map(WorkoutBuilderCopy.muscle).formatted(.list(type: .and)))
                        .multilineTextAlignment(.trailing)
                }
                .font(.subheadline)
            }
        }
    }

    private func steps(_ e: Exercise) -> some View {
        OCCard(spacing: 10) {
            Text(WorkoutBuilderCopy.steps).font(.headline).accessibilityAddTraits(.isHeader)
            ForEach(Array(e.steps(in: library.language).enumerated()), id: \.offset) { index, step in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(String(index + 1)).font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(Theme.accent)
                    Text(step).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

/// The credit line with its links (CC BY-SA 4.0 attribution).
struct ExerciseCreditView: View {
    var body: some View {
        OCCard(spacing: 8) {
            Text(WorkoutBuilderCopy.creditTitle).font(.headline).accessibilityAddTraits(.isHeader)
            Text(WorkoutBuilderCopy.creditLine).font(.footnote).foregroundStyle(.secondary)
            Link(destination: ExerciseCredit.sourceURL) {
                Text(WorkoutBuilderCopy.creditSource).font(.footnote).frame(minHeight: 44, alignment: .leading)
            }
            .accessibilityHint(WorkoutBuilderCopy.opensInSafari)
            Link(destination: ExerciseCredit.licenceURL) {
                Text(WorkoutBuilderCopy.creditLicence).font(.footnote).frame(minHeight: 44, alignment: .leading)
            }
            .accessibilityHint(WorkoutBuilderCopy.opensInSafari)
        }
    }
}
