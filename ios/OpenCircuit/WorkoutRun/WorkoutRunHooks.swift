// What ContentView hangs on the dashboard for running a saved workout (#504, decision 132c): the
// workout page's Start, built from the shortcut's own gates, handed down as an environment value, and
// the launch pass that closes log entries whose workout is gone (132l). ContentView builds it outside
// `body` and concatenates it to `workoutHooks`.

import OpenCircuitKit
import SwiftUI

/// The page's Start: why it can't start right now (nil = it can), and the start itself.
struct WorkoutRunLauncher {
    var block: WorkoutRunStartBlock?
    var start: @MainActor (SavedWorkout) async -> Bool

    /// Outside the dashboard (previews, tests): nothing can start.
    static let unavailable = WorkoutRunLauncher(block: .noDevice, start: { _ in false })
}

private struct WorkoutRunLauncherKey: EnvironmentKey {
    static let defaultValue = WorkoutRunLauncher.unavailable
}

extension EnvironmentValues {
    var workoutRunLauncher: WorkoutRunLauncher {
        get { self[WorkoutRunLauncherKey.self] }
        set { self[WorkoutRunLauncherKey.self] = newValue }
    }
}

struct WorkoutRunHooks: ViewModifier {
    let launcher: WorkoutRunLauncher
    /// For the simulator's demo only (`-OCDemoRunRecorder`): the ring's recorder and its sheet.
    let ringManager: WorkoutSessionManager
    let openRingSheet: @MainActor () -> Void

    func body(content: Content) -> some View {
        content
            .environment(\.workoutRunLauncher, effectiveLauncher)
            .task { await WorkoutRunCoordinator.shared.launch() }
    }

    private var effectiveLauncher: WorkoutRunLauncher {
        #if DEBUG && targetEnvironment(simulator)
        if let demo = DemoWorkoutRun.launcherIfRequested(ringManager: ringManager, open: openRingSheet) { return demo }
        #endif
        return launcher
    }
}

enum WorkoutRunRows {
    /// The run's rows: each saved row with its name in the app's language and whether it goes each side.
    /// A row whose exercise isn't in this version's list keeps its saved name (never a crash).
    @MainActor
    static func rows(for workout: SavedWorkout, library: ExerciseLibrary) -> [WorkoutRun.Row] {
        workout.items.map { item in
            WorkoutRun.Row(item: item, name: library.name(of: item),
                           perSide: library.exercise(item.exerciseId)?.perSide ?? false)
        }
    }
}
