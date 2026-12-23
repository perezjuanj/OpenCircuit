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
