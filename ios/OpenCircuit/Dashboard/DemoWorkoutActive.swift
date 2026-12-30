// DEBUG SIMULATOR-ONLY: `-OCDemoScreen workout-active | strap-workout-active` — the LIVE workout
// screen of the ring (`WorkoutView`) and of the strap (`StrapWorkoutView`) over SYNTHETIC state.
//
// Why a hook is needed at all: a simulator has no ring and no strap, so `recordingState`/`state`
// can never reach `.active` on one, and the live screen — the one a tester actually taps Pause and
// End on — was unreachable by screenshot. Combine with `-OCDemoRotate landscape` to review it in
// landscape, which is where iPhone Duo's inner display showed the controls pushed off-screen.
//
// Everything here is display state: no HealthKit write, no CoreBluetooth, no CoreLocation, no timer
// and no journal file. The fakes below exist only to satisfy `StrapWorkoutRecorder`'s dependencies.

#if DEBUG && targetEnvironment(simulator)
import CoreLocation
import Foundation
import HealthKit
import OpenCircuitKit
import SwiftUI
import ZeppKit

/// A plausible mid-workout zone split: ~22 minutes, most of it aerobic.
private let demoWorkoutZones = WorkoutZoneBreakdown(warmUpSeconds: 140, fatBurnSeconds: 365,
                                                    aerobicSeconds: 612, anaerobicSeconds: 198,
                                                    extremeSeconds: 24)

/// `-OCDemoScreen workout-active`: the ring's live workout screen, recording an outdoor run.
struct DemoRingWorkoutActive: View {
    @State private var manager: WorkoutSessionManager = {
        let m = WorkoutSessionManager()
        m.demoSeatActive(sport: .runningOutdoor, elapsed: 1339, bpm: 148, readings: 213,
                         breakdown: demoWorkoutZones, distanceMeters: 4_320,
                         keepAliveUnavailable: false)
        return m
    }()

    var body: some View {
        WorkoutView(session: nil, manager: manager)
    }
}

/// `-OCDemoScreen workout-idle`: the ring's pre-start sport picker, the other half of the workout
/// sheet, with Start pinned under it.
struct DemoRingWorkoutIdle: View {
    @State private var manager = WorkoutSessionManager()

    var body: some View {
        WorkoutView(session: nil, manager: manager)
    }
}

/// `-OCDemoScreen strap-workout-idle`: the strap's pre-start picker with six detected workouts
/// waiting for review, the case that used to push Start more than a screen away.
struct DemoStrapWorkoutIdle: View {
    @State private var recorder = StrapWorkoutRecorder(source: { nil }, health: DemoStrapWorkoutHealth(),
                                                       journal: DemoStrapWorkoutJournal(), hrStore: { nil },
                                                       location: DemoWorkoutLocation(), liveActivity: nil,
                                                       autoTick: false, managesIdleTimer: false)
    @State private var detected = DemoStrapDetected.inbox(count: 6)

    var body: some View {
        StrapWorkoutView(recorder: recorder, session: nil, detected: detected)
    }
}

/// A review inbox of synthetic records in its own defaults suite, never the app's.
@MainActor
enum DemoStrapDetected {
    static func inbox(count: Int, now: Date = Date()) -> StrapDetectedWorkouts {
        var state = StrapWorkoutInboxState()
        state.pending = (0..<count).map { i in
            StrapDetectedWorkout(ZeppWorkoutRecord(summary: ZeppWorkoutSummary(
                start: now.addingTimeInterval(-Double(i + 1) * 6 * 3600), durationSeconds: 1500 + i * 300,
                kilocalories: 150, averageHeartRate: 110 + i, maximumHeartRate: 140, minimumHeartRate: 90,
                sportCode: 0xdf, raw2_13: nil), heartRate: []), timeline: SyncDeviceID(rawValue: "demo-strap"))
        }
        let suite = "demo.strapDetected"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defaults.set(try? JSONEncoder().encode(state), forKey: StrapDetectedWorkouts.key)
        return StrapDetectedWorkouts(defaults: defaults, writer: DemoStrapWorkoutHealth(), historyWindows: { _ in nil },
                                     notify: { _ in false }, isStrapChosen: { true })
    }
}

/// `-OCDemoScreen strap-workout-active`: the strap's live workout screen, recording an outdoor run
/// with the strap's own workout mode running (so its swings and kcal row is on screen too).
struct DemoStrapWorkoutActive: View {
    @State private var recorder: StrapWorkoutRecorder = {
        let r = StrapWorkoutRecorder(source: { nil },
                                     health: DemoStrapWorkoutHealth(),
                                     journal: DemoStrapWorkoutJournal(),
                                     hrStore: { nil },
                                     location: DemoWorkoutLocation(),
                                     liveActivity: nil,
                                     autoTick: false,
                                     managesIdleTimer: false)
        r.demoSeatActive(sport: .runningOutdoor, activeSeconds: 1339, bpm: 148, readings: 213,
                         breakdown: demoWorkoutZones, swings: nil, kilocalories: 186,
                         modeStatus: .running)
        return r
    }()

    var body: some View {
        StrapWorkoutView(recorder: recorder, session: nil)
    }
}

// MARK: - Running a saved workout (#504 part 2)

/// `-OCDemoScreen workout-run-paused` is the strap's sheet instead, over a strap recorder really started on
/// a SIMULATED source (its pause works, the ring's simulated state has none), paused twelve minutes in.
///
/// `-OCDemoScreen workout-page | workout-run | workout-rest | workout-hold | workout-run-done | workout-run-summary` (with
/// `-OCDemoSavedWorkouts 1` or more): the workout page and the run screen over the ring's SIMULATED
/// state (`demoSeatActive`), with a set log in a temporary file (the real file is never touched) that
/// holds one SYNTHETIC earlier workout, so "Last time" shows. `-OCDemoRunRecorder 1` makes the
/// dashboard's Start begin on that simulated state too, for driving the whole flow by UI test.
/// Notifications are never asked for or posted here.
@MainActor
enum DemoWorkoutRun {
    nonisolated static let recorderKey = "OCDemoRunRecorder"
    nonisolated static let screens: Set<String> = ["workout-page", "workout-run", "workout-rest", "workout-hold",
                                                   "workout-run-done", "workout-run-summary", "workout-run-history",
                                                   "workout-run-paused"]

    nonisolated static var requested: Bool {
        DemoData.isRequested && (screens.contains(UserDefaults.standard.string(forKey: "OCDemoScreen") ?? "")
            || UserDefaults.standard.bool(forKey: recorderKey))
    }

    nonisolated static func logFileIfRequested() -> WorkoutSetLogFile? {
        guard requested else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("DemoWorkoutSetLogs.json")
        try? FileManager.default.removeItem(at: url)
        if let earlier = earlierEntry(), let data = try? WorkoutSetLogs.encode([earlier]) { try? data.write(to: url) }
        return WorkoutSetLogFile(url: url)
    }

    static func notifierIfRequested() -> RestNotifying? {
        requested ? SilentRestNotifier() : nil
    }

    /// A closed entry from three days ago over the first demo workout's exercises, 2.5 kg lighter.
    nonisolated private static func earlierEntry() -> WorkoutSetLogEntry? {
        guard let workout = DemoWorkouts.workouts().first else { return nil }
        let start = Date().addingTimeInterval(-3 * 86_400)
        var sets: [WorkoutLoggedSet] = []
        for (index, item) in workout.items.enumerated() {
            for n in 1...item.sets {
                let weight = item.weight.map { WorkoutWeight(kg: max(2.5, $0.kg - 2.5), unit: $0.unit) }
                sets.append(WorkoutLoggedSet(rowId: item.id, exerciseId: item.exerciseId, name: item.savedName,
                                             setNumber: n, reps: item.reps, seconds: item.holdSeconds,
                                             weight: weight, at: start.addingTimeInterval(Double(index * 300 + n * 90))))
            }
        }
        return WorkoutSetLogEntry(device: .ring, workoutStart: start, savedWorkoutId: UUID(),
                                  savedWorkoutName: workout.name, planned: workout.items, sets: sets,
                                  closedAt: start.addingTimeInterval(2400), updatedAt: start.addingTimeInterval(2400))
    }

    /// The dashboard's Start on the ring's simulated state (`-OCDemoRunRecorder 1`).
    static func launcherIfRequested(ringManager: WorkoutSessionManager, open: @escaping @MainActor () -> Void) -> WorkoutRunLauncher? {
        guard DemoData.isRequested, UserDefaults.standard.bool(forKey: recorderKey) else { return nil }
        let block: WorkoutRunStartBlock? = ringManager.runWorkoutStart != nil ? .workoutRunning : nil
        return WorkoutRunLauncher(block: block) { workout in
            let started = await start(workout, on: ringManager)
            if started {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(450))
                    open()
                }
            }
            return started
        }
    }

    private static func start(_ workout: SavedWorkout, on manager: WorkoutSessionManager) async -> Bool {
        await WorkoutRunCoordinator.shared.start(workout, rows: WorkoutRunRows.rows(for: workout, library: .shared),
                                                 recorder: RingRunRecorder(manager)) {
            switch manager.recordingState {
            case .finished, .error: manager.reset()
            default: break
            }
            guard case .idle = manager.recordingState else { return false }
            manager.selectedSport = .strengthTraining
            // A real elapsed time on the screen, not 0:00 (the simulated state doesn't tick).
            manager.demoSeatActive(sport: .strengthTraining, elapsed: 754, bpm: 112, readings: 0,
                                   breakdown: WorkoutZoneBreakdown(warmUpSeconds: 0, fatBurnSeconds: 0, aerobicSeconds: 0,
                                                                   anaerobicSeconds: 0, extremeSeconds: 0),
                                   distanceMeters: nil, keepAliveUnavailable: false)
            return true
        }
    }

    @ViewBuilder
    static func screen(_ id: String) -> some View {
        // The app's accent, as ContentView sets it, so the shots match the running app.
        Group {
            if id == "workout-page" {
                DemoWorkoutPage()
            } else if id == "workout-run-history" {
                DemoWorkoutRunHistory()
            } else if id == "workout-run-paused" {
                DemoStrapRunPaused()
            } else {
                DemoWorkoutRunScreen(id: id)
            }
        }
        .tint(Theme.accent)
    }
}

/// `-OCDemoScreen workout-run-paused`: the strap's sheet with a run of the first saved demo workout,
/// one set logged, the workout paused. The recorder is a real `StrapWorkoutRecorder` started on the
/// SIMULATED source below (no Bluetooth, no Health write, no journal file), its clock set 12:34 back for
/// the start so the time on screen is a real one. It ticks: after Resume the time moves and a reading
/// comes each second; paused, none comes and the last one goes stale: "--".
private struct DemoStrapRunPaused: View {
    @ObservedObject private var store = SavedWorkoutStore.shared
    @State private var source = DemoStrapRunSource()
    @State private var clockOffset = DemoClockOffset()
    @State private var recorder: StrapWorkoutRecorder?

    var body: some View {
        Group {
            if let recorder {
                StrapWorkoutView(recorder: recorder, session: nil)
            } else {
                ProgressView()
            }
        }
        .task {
            if !store.loaded { await store.load() }
            await ExerciseLibrary.shared.loaded()
            guard let workout = store.workouts.first, recorder == nil else { return }
            let source = source, offset = clockOffset
            // Its own defaults suite: the demo never touches the app's owed-stop flag or workout windows.
            let suite = UserDefaults(suiteName: "demo-run-strap") ?? .standard
            let strap = StrapWorkoutRecorder(source: { source }, health: DemoStrapWorkoutHealth(),
                                             journal: DemoStrapWorkoutJournal(), hrStore: { nil },
                                             location: DemoWorkoutLocation(), liveActivity: nil,
                                             orphanStop: StrapWorkoutOrphanStop(suite), ownWindows: OwnWorkoutWindows(suite),
                                             clock: { Date().addingTimeInterval(offset.seconds) },
                                             autoTick: true, managesIdleTimer: false)
            strap.selectedSport = .strengthTraining
            let coordinator = WorkoutRunCoordinator.shared
            await coordinator.store.load()
            offset.seconds = -754
            let started = await coordinator.start(workout, rows: WorkoutRunRows.rows(for: workout, library: .shared),
                                                  recorder: StrapRunRecorder(strap)) {
                strap.start()
                return strap.isRecording
            }
            offset.seconds = 0
            guard started else { return }
            source.heartRateObserver?(112, Date())
            if let weighted = coordinator.run?.rows.first(where: { $0.item.weight != nil }) {
                coordinator.jump(to: weighted.id)
            }
            coordinator.setDone()
            coordinator.skipRest()
            strap.pause()
            recorder = strap
            // A reading a second while the workout runs, none while it is paused (the strap off the
            // body), so Resume and Pause show the time moving and stopping and the heart rate going stale.
            while !Task.isCancelled, strap.isRecording {
                try? await Task.sleep(for: .seconds(1))
                if strap.isRecording && !strap.isPaused { source.heartRateObserver?(108 + Int.random(in: 0...6), Date()) }
            }
        }
    }
}

/// The clock offset the paused demo's recorder reads (a reference, so the closure sees changes; set
/// only on the main actor, before and after the start).
private final class DemoClockOffset: @unchecked Sendable {
    var seconds: TimeInterval = 0
}

/// A strap that is connected, ready and streams on request: what `StrapWorkoutRecorder.start()` needs.
@MainActor
private final class DemoStrapRunSource: StrapWorkoutHeartRateSource {
    let timeline = SyncDeviceID.timeline(for: .zeppOS(model: "Helio Strap"), identityID: "DEMO-RUN-STRAP")
    var isLinkConnected = true
    var ready = true
    var syncing = false
    var canStreamHeartRate = true
    var heartRateObserver: (@MainActor (Int, Date) -> Void)?
    var rrIntervalsReceived = 0
    func startWorkoutHeartRate() {}
    func stopWorkoutHeartRate() {}
    func sendOwedOrphanStop() {}
    func syncHistory(manual: Bool) {}
}

/// Posts nothing and asks nothing: the demo's notifier.
@MainActor
private final class SilentRestNotifier: RestNotifying {
    func askOnceIfNeverAsked() async {}
    func schedule(at date: Date, title: String, body: String) {}
    func cancel() {}
}

/// `-OCDemoScreen workout-page`: the first saved demo workout's page, Start enabled.
private struct DemoWorkoutPage: View {
    @ObservedObject private var store = SavedWorkoutStore.shared

    var body: some View {
        Group {
            if let id = store.workouts.first?.id {
                WorkoutPageView(workoutId: id, onClose: {})
            } else {
                ProgressView()
            }
        }
        .environment(\.workoutRunLauncher, WorkoutRunLauncher(block: nil) { _ in false })
        .task { if !store.loaded { await store.load() } }
    }
}

/// `-OCDemoScreen workout-run | workout-rest | workout-hold | workout-run-done | workout-run-summary`: the ring's workout sheet
/// with a run of the first saved demo workout, moved to the moment asked for.
private struct DemoWorkoutRunScreen: View {
    let id: String
    @ObservedObject private var store = SavedWorkoutStore.shared
    @State private var manager = WorkoutSessionManager()
    @State private var ready = false

    var body: some View {
        Group {
            if ready {
                WorkoutView(session: nil, manager: manager)
            } else {
                ProgressView()
            }
        }
        .task {
            if !store.loaded { await store.load() }
            await ExerciseLibrary.shared.loaded()
            guard let workout = store.workouts.first else { return }
            let coordinator = WorkoutRunCoordinator.shared
            if coordinator.run == nil {
                await coordinator.store.load()
                _ = await DemoWorkoutRun.startForScreen(workout, on: manager)
            }
            switch id {
            case "workout-rest":
                // The rest after a set of an exercise that takes a weight, at its saved weight.
                if let weighted = coordinator.run?.rows.first(where: { $0.item.weight != nil }) {
                    coordinator.jump(to: weighted.id)
                }
                coordinator.setDone()
            case "workout-hold":
                if let hold = coordinator.run?.rows.first(where: \.isHold) {
                    coordinator.jump(to: hold.id)
                    coordinator.startHold()
                }
            case "workout-run-done":
                for _ in 0..<200 {
                    guard let run = coordinator.run else { break }
                    if case .allDone = run.phase { break }
                    coordinator.setDone()
                    coordinator.skipRest()
                }
            case "workout-run-summary":
                for _ in 0..<4 { coordinator.setDone(); coordinator.skipRest() }
                await coordinator.endWorkout()
            default:
                coordinator.setDone()
                coordinator.skipRest()
            }
            ready = true
        }
    }
}

/// `-OCDemoScreen workout-run-history`: the history's detail of the earlier SYNTHETIC workout in the demo log,
/// so its sets section shows (a simulator's Health has no workouts).
private struct DemoWorkoutRunHistory: View {
    @ObservedObject private var logs = WorkoutSetLogStore.shared

    var body: some View {
        Group {
            if let entry = logs.entries.first {
                WorkoutDetailView(item: WorkoutHistoryReader.Item(
                    id: UUID(), activityType: .traditionalStrengthTraining, start: entry.workoutStart,
                    end: entry.closedAt ?? entry.lastActivity, activeKcal: 186, distanceMeters: nil, avgHR: 112,
                    maxHR: 141, pauses: []))
            } else {
                ProgressView()
            }
        }
        .task { if !logs.loaded { await logs.load() } }
    }
}

extension DemoWorkoutRun {
    static func startForScreen(_ workout: SavedWorkout, on manager: WorkoutSessionManager) async -> Bool {
        await start(workout, on: manager)
    }
}

// MARK: - A stand-in viewport for a display the simulator can't light

/// `-OCDemoViewport 951x669` (optionally `951x669@regular` / `@compact`): render the demo screen in
/// a FIXED point size with an explicit horizontal size class, scaled down to fit whatever screen is
/// actually lit.
///
/// Why: iPhone Duo's INNER display cannot be reached headlessly. `simctl` has no fold/pose command
/// (poses are Device Hub buttons), and `simctl io … screenConfig --display=<inner> power on`
/// followed by powering the outer off moves the system shell to the inner framebuffer but then
/// leaves it unable to launch an app at all (`FBSOpenApplicationServiceErrorDomain` code 5). This
/// reproduces the inner display's GEOMETRY (669x951 pt portrait, 951x669 pt landscape, regular
/// width) on the outer one, so a short-viewport layout bug can be seen and the fix proven.
///
/// It is a STAND-IN for that display, not a capture of it: label its screenshots that way.
struct DemoViewportModifier: ViewModifier {
    static var requested: (size: CGSize, sizeClass: UserInterfaceSizeClass?)? {
        guard DemoData.isRequested,
              let raw = UserDefaults.standard.string(forKey: "OCDemoViewport") else { return nil }
        let parts = raw.split(separator: "@", maxSplits: 1)
        let dims = parts[0].lowercased().split(separator: "x")
        guard dims.count == 2, let w = Double(dims[0]), let h = Double(dims[1]), w > 0, h > 0 else { return nil }
        let sizeClass: UserInterfaceSizeClass? = parts.count == 2
            ? (parts[1] == "regular" ? .regular : parts[1] == "compact" ? .compact : nil)
            : nil
        return (CGSize(width: w, height: h), sizeClass)
    }

    func body(content: Content) -> some View {
        if let want = Self.requested {
            GeometryReader { screen in
                let scale = min(screen.size.width / want.size.width,
                                screen.size.height / want.size.height, 1)
                content
                    .environment(\.horizontalSizeClass, want.sizeClass)
                    .frame(width: want.size.width, height: want.size.height)
                    .border(.secondary)   // the stand-in display's edges, so clipping is visible
                    .scaleEffect(scale)
                    .frame(width: screen.size.width, height: screen.size.height)
            }
            .ignoresSafeArea()
        } else {
            content
        }
    }
}

extension View {
    func demoViewport() -> some View { modifier(DemoViewportModifier()) }
}

// MARK: - Inert dependencies

private final class DemoStrapWorkoutHealth: StrapWorkoutHealthWriting {
    func save(_ write: StrapWorkoutWrite) async -> Bool { false }
}

@MainActor
private final class DemoStrapWorkoutJournal: StrapWorkoutJournalStoring {
    func loadJournal() -> StrapWorkoutJournal? { nil }
    func saveJournal(_ journal: StrapWorkoutJournal) {}
    func appendSamples(_ samples: [HRSample]) {}
    func loadSamples() -> [HRSample] { [] }
    func clearRunning() {}
    func parkRunning() {}
    func loadParked() -> [StrapWorkoutParked] { [] }
    func saveParked(_ parked: [StrapWorkoutParked]) {}
    func loadLanding() -> [StrapWorkoutLandingBatch] { [] }
    func saveLanding(_ batches: [StrapWorkoutLandingBatch]) {}
}

private final class DemoWorkoutLocation: WorkoutLocationTracking {
    let gpsActive = true
    let distanceMeters: Double? = 4_320
    let route: [CLLocation] = []
    let keepAliveUnavailable = false
    func start(route: Bool) {}
    func setPaused(_ paused: Bool) {}
    func stop() {}
}
#endif
