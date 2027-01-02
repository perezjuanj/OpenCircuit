// WorkoutSessionManager.swift — App-side workout session: HR collection via the ring's
// existing live-HR poll path, GPS route capture (phone CoreLocation), and HKWorkout write.
//
// RISK — Issue #45 (live HR flakiness):
//   The 0x95→0x15 live-HR path has no background refresh; on-demand polling often misses
//   updates. A long workout session is the worst-case scenario for this flakiness. This
//   manager tolerates HR dropouts gracefully: only ACTUAL decoded readings are recorded;
//   gaps are never filled by interpolation or fabrication. A best-effort note is surfaced
//   to the user in the UI. See #45 for the root cause and expected follow-up.
//
// GPS: phone-side only (CoreLocation). The ring has no GPS. Route capture is opt-in —
//   only for outdoor sport types — and gracefully degrades when location permission is
//   denied (workout still proceeds without a route).
//
// HealthKit: writes HKWorkout + HR quantity samples + HKWorkoutRoute (outdoor only).
//   Sport type is mapped to HKWorkoutActivityType; active calories are labeled ESTIMATE.

import Foundation
import CoreLocation
import HealthKit
import OpenCircuitKit
import Observation
import UIKit

// MARK: - Workout state

enum WorkoutRecordingState: Equatable {
    case idle
    case starting   // brief: monitoring starting, drain in progress
    case active
    case finishing  // writing to HealthKit
    case finished(summary: WorkoutSummary)
    case error(String)

    static func == (lhs: WorkoutRecordingState, rhs: WorkoutRecordingState) -> Bool {
        switch (lhs, rhs) {
        case (.idle, .idle), (.starting, .starting), (.active, .active), (.finishing, .finishing): return true
        case (.finished(let a), .finished(let b)): return a == b
        case (.error(let a), .error(let b)): return a == b
        default: return false
        }
    }
}

// MARK: - Manager

@Observable
@MainActor
final class WorkoutSessionManager: NSObject {

    // MARK: Public state (observed by WorkoutView)

    private(set) var recordingState: WorkoutRecordingState = .idle
    var selectedSport: WorkoutSportType = .runningOutdoor

    /// Live elapsed seconds since the session started (updated by the timer loop).
    private(set) var elapsedSeconds: TimeInterval = 0
    /// Live HR mirror — the last GENUINELY FRESH lock recorded (not the ring's held latch; see
    /// #45). Persists between locks so the UI doesn't flicker; `currentHRIsStale` marks it old.
    private(set) var currentHR: Int?
    /// Capture time of `currentHR` (the lock's true time, not "now"). Drives staleness.
    private(set) var currentHRAt: Date?
    /// True when the displayed HR is older than ~3 missed polls — the UI shows "measuring…"
    /// instead of implying the frozen number is a live reading. Honest gap, never fabricated.
    var currentHRIsStale: Bool {
        guard let at = currentHRAt else { return true }
        return Date().timeIntervalSince(at) > 8
    }
    /// Running zone breakdown updated as HR samples arrive.
    private(set) var liveZoneBreakdown = WorkoutZoneBreakdown()
    /// The zones the running session classifies against (nil with no session): the zone bars show their ranges.
    var activeZones: HeartRateZones? { aggregator?.zones }
    /// GPS distance in meters (phone CoreLocation). nil until first location fix.
    private(set) var distanceMeters: Double?
    /// Whether GPS is currently active for this session.
    private(set) var gpsActive = false
    /// Location authorization status — surfaced so the UI can explain a denied state.
    private(set) var locationAuthStatus: CLAuthorizationStatus = .notDetermined
    /// True when the user opted into indoor keep-alive but location permission isn't granted — so
    /// this indoor workout will STOP recording once the screen locks. Surfaced in the workout UI so
    /// the opt-in doesn't fail silently (the keep-alive needs location to hold the app alive).
    private(set) var keepAliveUnavailable = false
    /// Whether the workout is paused (#283). Pause is LOCAL bookkeeping, exactly as the strap's
    /// (`WorkoutActivityLedger`, #227): the ring's own sport-mode session keeps running underneath,
    /// and while paused no HR reading is recorded, no distance accrues and the clock stands still.
    /// No ring command exists or is sent for it.
    var isPaused: Bool { ledger?.isPaused == true }
    /// True while a session is running (starting or active) — what the call observer asks.
    var isRunning: Bool {
        switch recordingState { case .starting, .active: return true; default: return false }
    }
    /// The running session's start (#504, decision 132a): what a saved workout's run links to. nil
    /// while nothing records. Read only.
    var runWorkoutStart: Date? {
        switch recordingState {
        // The aggregator starts at the same instant; it alone is seated by the simulator's demo state.
        case .starting, .active: return sessionStart ?? aggregator?.sessionStartDate
        default: return nil
        }
    }
    /// Decision 132m: whether the finished workout reached Apple Health, for a sport whose summary has no
    /// other save line (not an indoor run or walk, which has its own, and not an outdoor run, whose VO2
    /// max write shares the status). nil when it can't be told. Read only: `stop()` sets
    /// `vo2MaxHealthStatus` to `.failed` exactly when its `writeWorkout` failed.
    var finishedWorkoutSavedToHealth: Bool? {
        guard case .finished(let summary) = recordingState, indoorRun == nil,
              summary.sport != .runningOutdoor else { return nil }
        return vo2MaxHealthStatus != .failed
    }
    /// The finished workout's RUNNING time (pauses left out), for the summary screen. nil until one
    /// finishes; `WorkoutSummary.durationSeconds` stays wall-clock.
    private(set) var finishedActiveSeconds: TimeInterval?
    /// Count of HR samples captured so far (helps UI surface "good / sparse data").
    private(set) var hrSampleCount: Int = 0
    /// VO₂ max estimate for the outdoor run `stop()` just finished, or the reason there is none
    /// (#232). nil for every other sport and for workouts saved without `stop()` (detected,
    /// recovered), which have no GPS.
    private(set) var vo2MaxOutcome: VO2MaxEstimate.Outcome?
    /// What happened to that estimate in Apple Health. nil while the write is pending.
    private(set) var vo2MaxHealthStatus: VO2MaxHealthWriter.Status?
    /// An indoor run or walk (#339, decision 84d): steps per minute over the last 60 s, nil while paused.
    private(set) var liveCadence: Double?
    /// Active steps × stride so far ("est.").
    private(set) var liveEstimatedMeters: Double?
    /// The finished indoor run or walk: the treadmill prompt, cadence, Health writes, indoor VO₂ max.
    private(set) var indoorRun: IndoorRunFinish?

    // MARK: Private

    var aggregator: WorkoutSessionAggregator?   // internal (not private) so a test can seat one; only start() sets it
    private var sessionStart: Date?
    /// The session's time line: when the person paused and resumed (#283). Same type as the strap's.
    private var ledger: WorkoutActivityLedger?
    /// When the GPS distance last moved, for the Live Activity's current pace. Reset at every pause
    /// and resume so a pace never spans a pause.
    private var paceTracker = WorkoutPaceTracker()
    /// `session.sportSteps` (the ring's own running `0x4e` total) at the moment the current pause
    /// began, or nil when not paused. The ring counts steps on its own clock with no idea the app
    /// paused, so this is how the paused portion is found: the delta between this and the ring's
    /// total at resume (#283 B2).
    private var pauseStepBaseline: Int?
    /// Ring-counted steps that accrued during every pause so far this session (closed pauses already
    /// folded in at `resume()`, the currently open one folded in at `stop()`). Subtracted from the
    /// ring's running total so a workout's step count excludes time it was paused, the same promise
    /// already kept for HR, distance and energy.
    private var pausedRingSteps = 0
    /// An indoor run or walk's steps (#339, decision 84a/84c): the ring's running `0x4e` total
    /// (`carriedSportSteps + session.sportSteps`) read on every HR poll, as deltas. nil otherwise.
    private var indoorSteps: IndoorStepTracker?
    /// An ended indoor run or walk whose `HKWorkout` waits for the distance prompt (#339, decision 84j).
    private struct PendingRingSave {
        let summary: WorkoutSummary
        let hrSamples: [HRSample]
        let pauses: [DateInterval]
        let estimate: Double?
        /// `stop()`'s optimistic window resolution, undone if the save fails.
        let unresolve: () -> Void
    }
    private var pendingRingSave: PendingRingSave?
    private var saveDeadlineTask: Task<Void, Never>?
    /// The deferred save, for tests to await.
    private(set) var deferredSaveTask: Task<Void, Never>?
    /// A waiting workout's readings and pauses on disk (84l). Injectable for tests.
    var pendingReadings: any RingPendingWorkoutStoring = RingPendingWorkoutFile()
    /// Test seam: replaces `writeWorkout` for the deferred and recovered saves only (the save at End,
    /// every other sport's, never goes through it).
    var deferredWriteOverride: ((WorkoutSummary, [HRSample], [DateInterval], Double?, Bool) async -> Bool)?
    /// Decision 91h: where a saved ring workout's window goes (`OwnWorkoutWindows`); tests inject a suite.
    @ObservationIgnored var ownWindows = OwnWorkoutWindows()
    /// Called once a deferred save has finished (review-indoor-run-b S3): ContentView reloads the history.
    var onDeferredWorkoutSaved: (() -> Void)?

    /// Drives the workout Live Activity (Lock Screen + Dynamic Island: time / calories / BPM). Owns
    /// all ActivityKit calls so this manager stays a plain state machine. No-op when the user has
    /// Live Activities disabled — the workout is unaffected. See WorkoutLiveActivityController.
    private let liveActivity = WorkoutLiveActivityController()
    /// Profile captured at session start (weight/age/sex) for the live Keytel calorie estimate. The
    /// user's profile can't change mid-workout, so snapshotting it avoids re-reading UserDefaults on
    /// every Live Activity update.
    private var profileSnapshot: UserProfile?

    /// Capture time of the last HR sample we actually recorded — the dedupe key that stops a held
    /// latch from being re-recorded every poll (the "stuck at 98" climbing-counter bug, #45).
    private var lastRecordedHRAt: Date?
    /// Ring-buffered sport records already folded into this workout, their steps, and the buffer
    /// size last examined (`mergeBufferedSportRecords`).
    private var mergedBufferedCursors: Set<UInt32> = []
    private var bufferedSteps = 0
    private var lastBufferedRecordCount = -1
    /// Live `0x4e` steps and frame cursors from sessions this workout has ALREADY left behind
    /// (a reconnect replaces the `RingSession`, whose counters start again at zero).
    private var carriedSportSteps = 0
    private var carriedSportFrameCursors: Set<UInt32> = []
    /// HR samples recorded while the ring was on the `0x95` live-poll FALLBACK (no ring cursor).
    private var fallbackCapturedSamples: [HRSample] = []

    private var hrPollTask: Task<Void, Never>?
    private var timerTask: Task<Void, Never>?
    /// Re-arms native sport on a NEW `RingSession` after a mid-workout BLE drop (#reconnect). Bounded so
    /// a link that never comes back can't spin forever. Cancelled on every workout-end path.
    private var reconnectResumeTask: Task<Void, Never>?

    /// CoreLocation manager for outdoor GPS route capture (or the indoor keep-alive session).
    private var locationManager: CLLocationManager?
    /// Accumulated route locations (outdoor `.route` sessions only — never the keep-alive).
    private var routeLocations: [CLLocation] = []
    /// Indices into `routeLocations` of every fix the live counter took with no previous fix (the
    /// first, and the first after each resume), so the save replays the counter exactly (#365).
    private var routeLegStarts: [Int] = []
    private var lastLocation: CLLocation?

    /// Why a location session is running this workout. `.route`: outdoor — store fixes for the
    /// HKWorkoutRoute + GPS distance. `.keepAlive`: indoor — run coarse location purely to keep the
    /// app alive while the phone is locked so HR keeps recording; fixes are NEVER stored. nil when
    /// no location session is running (indoor with the toggle off, or permission denied).
    private enum LocationPurpose { case route, keepAlive }
    private var locationPurpose: LocationPurpose?

    /// Opt-in (Settings ▸ Workouts): keep recording during INDOOR workouts while the screen is
    /// locked by running a coarse location session purely to stay alive — the only sanctioned iOS
    /// keep-alive for a request/response BLE device with no GPS. Off by default: costs battery and
    /// shows the blue location indicator. Shared key with `UserProfileSettingsView`.
    static let indoorKeepAliveEnabledKey = "workout.indoorKeepAlive"

    // MARK: - Durable "workout in progress" flag (T6)

    /// UserDefaults key for the durable "a workout is in progress" flag. `nonisolated` so the
    /// nonisolated accessors below (and ContentView's launch/foreground paths) can read it without
    /// hopping to the main actor.
    nonisolated static let workoutInProgressKey = "workout.inProgress"

    /// True iff a workout was started and has not yet cleanly ended. PERSISTED (UserDefaults) so a
    /// crash/relaunch can tell a workout was underway when the process died. ContentView reads this
    /// to SUPPRESS the once-a-morning whole-night backlog drain while a workout owns (or should own)
    /// the BLE link — that drain takes the link (`syncTask != nil`) and would starve a just-
    /// (re)started workout of native `0x4e` HR (T6). In-memory `RingSession.workoutHolding` can't
    /// cover a crash-relaunch (a fresh session reads it false); this durable flag does. Nonisolated:
    /// a plain global flag over thread-safe UserDefaults, read from ContentView's launch/foreground
    /// paths. The crash-orphan case (flag left set with no live workout) is reconciled at launch by
    /// ContentView (clear + re-arm the deferred drain) — see `clearWorkoutInProgressFlag`.
    nonisolated static var isWorkoutInProgressPersisted: Bool {
        UserDefaults.standard.bool(forKey: workoutInProgressKey)
    }

    /// Set/clear the durable flag. `true` on workout start; `false` on EVERY end path
    /// (normal stop, error, cancel, reset) and on the crash-orphan cleanup at launch.
    nonisolated static func setWorkoutInProgressPersisted(_ inProgress: Bool) {
        UserDefaults.standard.set(inProgress, forKey: workoutInProgressKey)
    }

    /// Convenience for the end paths and the launch-time orphan cleanup.
    ///
    /// ⚠️ Deliberately does NOT touch the session snapshot below. The launch-time orphan path calls
    /// this, and the snapshot is the ONLY evidence that launch has of the interrupted workout —
    /// clearing the two together would re-create the exact defect the snapshot was added to fix.
    /// The snapshot is cleared by the end paths and by whoever resolves the recovery offer.
    nonisolated static func clearWorkoutInProgressFlag() {
        setWorkoutInProgressPersisted(false)
    }

    // MARK: - Crash-orphan session snapshot

    /// UserDefaults key for the running session's `WorkoutSessionSnapshot` (JSON).
    ///
    /// WHY (tester report 2026-08-29, build 49): the durable flag above says a workout WAS underway
    /// but nothing said which one, so the only thing a relaunch could do with a crash orphan was
    /// clear the flag and end its Live Activity — deleting the last evidence a workout had ever
    /// existed. This blob is the evidence. UserDefaults, not SwiftData, deliberately: a schema
    /// change is a launch-crash surface whose recovery path wipes un-resyncable raw history (see the
    /// build-44 note in `App.swift`), which is a wildly disproportionate risk for a recovery record.
    nonisolated static let sessionSnapshotKey = "workout.sessionSnapshot"

    /// The snapshot a previous (or the current) process last wrote, or nil when there is none /
    /// this build cannot read it. Feed it to `WorkoutSessionRecovery.decide` — never interpret it
    /// directly, and in particular never treat "now" as the session's end (see that file).
    nonisolated static var persistedSessionSnapshot: WorkoutSessionSnapshot? {
        WorkoutSessionSnapshot.decoded(
            from: UserDefaults.standard.data(forKey: sessionSnapshotKey))
    }

    nonisolated static func clearSessionSnapshot() {
        UserDefaults.standard.removeObject(forKey: sessionSnapshotKey)
    }

    /// What the launch should do about `snapshot`: `WorkoutSessionRecovery.decide`, with a span the
    /// user deleted from the workout history (#293) refused rather than offered back.
    nonisolated static func recoveryDecision(snapshot: WorkoutSessionSnapshot?,
                                             tombstones: WorkoutTombstones = WorkoutTombstones(),
                                             now: Date = Date()) -> WorkoutRecoveryDecision {
        tombstones.filter(WorkoutSessionRecovery.decide(snapshot: snapshot, now: now))
    }

    /// Write down what this session looks like RIGHT NOW, stamping `lastAliveAt` with the current
    /// clock — the instant a later launch is allowed to call the workout's end. Called at start and
    /// on the session's ~10 s heartbeat, so a crash costs at most one heartbeat of duration (an
    /// under-count, which is the safe direction: we never claim time we did not observe).
    ///
    /// Also carries `openPauseStart` (#283 B3): without it, a crash mid-pause would have nothing
    /// marking that the workout had stopped running, and `lastAliveAt` (still refreshed by this
    /// same heartbeat while paused) would wrongly become the recovered end. `activeKcal` is computed
    /// as of the RUNNING time elapsed so far, not wall-clock `now` — the same arithmetic
    /// `currentLiveActivityState()` uses — so a paused session's snapshot stops accruing kcal the
    /// instant it pauses (#283 B1: this heartbeat write was the second, previously wall-clock, path
    /// into `liveActiveKcal`'s high-water mark).
    private func persistSessionSnapshot(now: Date = Date()) {
        guard let sessionStart, let agg = aggregator else { return }
        let samples = agg.collectedSamples
        let activeAsOf = sessionStart.addingTimeInterval(runningSeconds(at: now) ?? now.timeIntervalSince(sessionStart))
        let snapshot = WorkoutSessionSnapshot(
            sport: selectedSport,
            startDate: sessionStart,
            lastAliveAt: now,
            hrSampleCount: samples.count,
            // No reading ever locked ⇒ carry no energy at all rather than a zero that reads as a
            // measurement (#45). `liveActiveKcal` is HR-derived, so it is meaningless without them.
            activeKcal: samples.isEmpty
                ? nil
                : agg.liveActiveKcal(profile: profileSnapshot ?? HealthKitWriter.storedUserProfile(),
                                     asOf: activeAsOf),
            // `currentAvgHR` (not a local mean) so a recovered save reports the same truncated
            // average the live UI and `finalize` would have shown.
            avgHR: agg.currentAvgHR,
            maxHR: samples.map(\.bpm).max(),
            openPauseStart: ledger?.openPauseStart)
        guard let data = snapshot.encoded() else { return }
        UserDefaults.standard.set(data, forKey: Self.sessionSnapshotKey)
    }

    /// Write a workout recovered from a crash-orphaned snapshot to Apple Health.
    ///
    /// Routed through the SAME `writeWorkout` the live path uses, so the hard-won ordering there
    /// still holds: the daily active-energy estimate is netted ONLY if the energy sample actually
    /// landed, and nothing is credited before `finishWorkout` commits.
    ///
    /// What it does NOT carry: the per-reading HR series and the GPS route. Those lived in memory
    /// and died with the process; the snapshot records how MANY readings there were so the UI can
    /// say so, but reconstructing samples from a count would be fabrication. The zone breakdown is
    /// therefore empty and the summary screen's "No HR zone data captured" branch tells the truth.
    func saveRecoveredWorkout(_ recovered: RecoveredWorkout, store recoveredStore: LocalStore? = nil) async -> Bool {
        // 84l (review-indoor-run-b B1): an indoor run killed while it waited for its distance prompt left
        // its readings and pauses on disk. Taken (and removed) before the write, so they are written and
        // landed once.
        let pending = pendingReadings.take(start: recovered.start)
        let summary = WorkoutSummary(
            sport: recovered.sport,
            startDate: recovered.start,
            endDate: recovered.end,
            avgHR: recovered.avgHR,
            maxHR: recovered.maxHR,
            estimatedActiveKcal: recovered.activeKcal,
            zoneBreakdown: WorkoutZoneBreakdown(),
            distanceMeters: nil,
            hasRoute: false,
            hrSampleCount: recovered.hrSampleCount,
            steps: nil,
            usedFormulaMaxHR: true)
        // An indoor run killed while it waited for its distance prompt (84j): saved with its step estimate
        // and, from the file, its heart-rate readings and pauses, which then land in LocalStore after the
        // write as a normal save's do (84l). Every other recovered workout: no file, exactly as before.
        guard let pending else {
            return await writeWorkout(summary: summary, hrSamples: [], routeLocations: [],
                                      indoorDistanceMeters: recovered.indoorEstimateMeters)
        }
        let saved = await writeDeferred(summary: summary, hrSamples: pending.hrSamples, pauses: pending.pauses,
                                        distance: recovered.indoorEstimateMeters, typed: false)
        await landWorkoutHeartRate(pending.hrSamples, into: recoveredStore ?? store)
        return saved
    }

    private weak var session: RingSession?
    /// Where to persist this workout's continuous HR samples so they count toward today's
    /// Activity-minutes goal and Trends/exports — the same store the ring's history sync writes
    /// to. Without this, a workout's HR only ever reached HealthKit via its own HKWorkoutBuilder
    /// write; LocalStore (and anything reading from it, like GoalsCardView) never saw it, so a
    /// fully-tracked workout with clearly elevated HR throughout still counted 0 Activity minutes.
    /// Internal (not private) so the 84l tests can give a manager built without `start` its store.
    var store: LocalStore?

    // MARK: HealthKit

    private let hkStore = HKHealthStore()

    /// Mapping from WorkoutSportType to HKWorkoutActivityType.
    static func hkActivityType(for sport: WorkoutSportType) -> HKWorkoutActivityType {
        switch sport {
        case .walkingOutdoor:    return .walking
        case .walkingIndoor:     return .walking
        case .runningOutdoor:    return .running
        case .runningIndoor:     return .running
        case .cyclingOutdoor:    return .cycling
        case .cyclingIndoor:     return .cycling
        case .rowing:            return .rowing
        case .hiking:            return .hiking
        case .strengthTraining:  return .traditionalStrengthTraining
        case .yoga:              return .yoga
        case .other:             return .other
        // Strap only (#359): the ring never offers them (`WorkoutSportType.ringSports`).
        case .tennis:            return .tennis
        case .pickleball:        return .pickleball
        }
    }

    /// Confirm a ring-detected historical bout and write it to Apple Health. Unlike a live session,
    /// this uses only the ring's real 10-second records: no route and no interpolated HR. Returns
    /// false when HealthKit rejects the write so the candidate remains available for retry.
    func importDetectedWorkout(
        _ candidate: AutomaticWorkoutDetector.Candidate,
        as sport: WorkoutSportType
    ) async -> Bool {
        guard case .idle = recordingState else { return false }
        recordingState = .finishing

        let profile = HealthKitWriter.storedUserProfile()
        let prepared = AutomaticWorkoutConfirmation.prepare(
            candidate: candidate,
            sport: sport,
            profile: profile,
            zones: await HeartRateZoneDefaults.currentZones()
        )
        let saved = await writeWorkout(
            summary: prepared.summary,
            hrSamples: prepared.heartRateSamples,
            routeLocations: []
        )
        recordingState = saved
            ? .finished(summary: prepared.summary)
            : .error("Apple Health did not accept the detected workout. It was not removed, so you can try again.")
        return saved
    }

    // MARK: - Start / Stop

    /// Begin a workout session. Drives the ring's existing live-HR poll (0x95→0x15) via
    /// `RingSession.startMonitoring`. Does NOT send any new BLE write command to the ring
    /// beyond what the existing live-HR path already uses.
    func start(session: RingSession, store: LocalStore? = nil) {
        guard case .idle = recordingState else { return }
        self.session = session
        self.store = store
        // Reconnect-resume (#reconnect): if the ring drops mid-workout, RingScanner tears down this
        // session and builds a fresh one with NO sport state — adopt it and re-arm native sport so HR
        // resumes. This is the ONLY background-safe hook (fires from CoreBluetooth's didConnect even
        // while the screen is locked). Cleared on every end path (stop/cancel/reset).
        RingScanner.shared.onSessionReplaced = { [weak self] newSession in
            self?.adoptReconnectedSession(newSession)
        }
        let start = Date()
        sessionStart = start
        let profile = HealthKitWriter.storedUserProfile()
        profileSnapshot = profile
        aggregator = WorkoutSessionAggregator(
            startDate: start, userAge: profile.age,
            zones: HeartRateZoneDefaults.zonesForNewWorkout(profile: profile, store: store))
        ledger = WorkoutActivityLedger(start: start)
        paceTracker.reset()
        finishedActiveSeconds = nil
        pauseStepBaseline = nil
        pausedRingSteps = 0
        elapsedSeconds = 0
        currentHR = nil
        currentHRAt = nil
        lastRecordedHRAt = nil
        liveZoneBreakdown = WorkoutZoneBreakdown()
        distanceMeters = nil
        gpsActive = false
        keepAliveUnavailable = false
        hrSampleCount = 0
        routeLocations = []
        routeLegStarts = []
        lastLocation = nil
        liveCadence = nil
        liveEstimatedMeters = nil
        indoorRun = nil
        indoorSteps = IndoorStepWorkout.applies(to: selectedSport)
            ? IndoorStepTracker(sport: selectedSport, stride: IndoorStride.forWorkout(
                sport: selectedSport, heightCm: IndoorRunProfile.userSetHeightCm(),
                calibrated: IndoorStrideCalibrations().stride(timeline: .ringConn, sport: selectedSport)))
            : nil

        recordingState = .starting

        // T6: mark a workout in progress DURABLY (survives a crash-relaunch). ContentView reads this
        // to suppress the relaunch/foreground whole-night backlog drain while the workout owns the
        // link, so the just-started session gets the clean native `0x4e` stream instead of being
        // starved by a drain that holds `syncTask`. Cleared on every end path (stop/cancel/reset)
        // and reconciled at launch if the process was killed mid-workout.
        Self.setWorkoutInProgressPersisted(true)
        // …and write down WHICH workout, so a process death leaves recoverable evidence instead of
        // a bare boolean. Refreshed on the heartbeat below; cleared on every end path.
        persistSessionSnapshot(now: start)

        // Enter the ring's NATIVE sport mode for this workout (#90): SportStart → the ring streams
        // `0x4e` HR+steps frames (~10 s) which RingSession routes into `liveHR`/`liveHRAt` (picked up
        // by `collectHRSnapshot` below) and sums into `sportSteps`. This is the ring's dedicated
        // workout HR path (and the only source of per-workout step counts), replacing the generic
        // live-HR poll for the session's duration.
        session.beginSportSession(typeByte: selectedSport.firmwareByte)
        session.noteManualWorkout(startedAt: start)
        mergedBufferedCursors = []
        bufferedSteps = 0
        lastBufferedRecordCount = -1
        carriedSportSteps = 0
        carriedSportFrameCursors = []
        fallbackCapturedSamples = []
        sampleIndoorSteps(running: true)   // #339: the base, before the ring's first `0x4e` frame

        // Keep the screen awake while a workout is foregrounded so it doesn't auto-dim → lock →
        // suspend (which would stall the poll loops). Background tracking is handled by the
        // location session below; this is the foreground-UX half.
        UIApplication.shared.isIdleTimerDisabled = true

        // Begin a location session: outdoor → GPS route + distance; indoor → optional keep-alive so
        // HR keeps recording while the phone is locked (opt-in, since it costs battery). The
        // `location` background mode + continuous updates keep the app alive so the BLE poll loops
        // keep ticking under lock — the only sanctioned keep-alive for our request/response ring.
        if selectedSport.isOutdoor {
            startLocation(purpose: .route)
        } else if UserDefaults.standard.bool(forKey: Self.indoorKeepAliveEnabledKey) {
            startLocation(purpose: .keepAlive)
        }

        // HR collection loop: snapshots session.liveHR every 2 s.
        // #45 NOTE: live HR is best-effort. Gaps are preserved (no gap-filling/interpolation).
        hrPollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self else { break }   // self-terminate if the manager went away
                await MainActor.run {
                    self.collectHRSnapshot()
                    self.sampleIndoorSteps(running: !self.isPaused)
                    self.mergeBufferedSportRecords(until: Date())
                }
            }
        }
        // Elapsed-time ticker (1 s resolution). Also refreshes the Live Activity's calories/BPM on a
        // slower heartbeat (~every 10 s); the elapsed CLOCK self-ticks in the widget via
        // Text(timerInterval:), so it stays live between these updates. Fresh HR readings push their
        // own immediate update from collectHRSnapshot, so BPM never waits a full heartbeat.
        timerTask = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self else { break }   // self-terminate if the manager went away
                self.elapsedSeconds = self.runningSeconds(at: Date()) ?? self.elapsedSeconds
                tick += 1
                if tick % 10 == 0 {
                    await self.pushLiveActivityUpdate()
                    // Same heartbeat re-stamps the crash-recovery snapshot's `lastAliveAt`, so a
                    // process death costs at most ~10 s of recovered duration — an UNDER-count,
                    // which is the only safe direction (we never claim time we didn't observe).
                    self.persistSessionSnapshot()
                }
            }
        }

        recordingState = .active

        // Present the Live Activity now that the session is live. Initial state: zeroed metrics, no HR
        // yet (honest — the ring hasn't locked a reading). No-op if Live Activities are disabled.
        liveActivity.start(
            sport: selectedSport,
            startDate: start,
            initial: WorkoutActivityAttributes.ContentState(
                elapsedSeconds: 0, activeKcal: 0, bpm: nil, hrIsStale: true)
        )
    }

    /// Running time at `now`, pauses left out. nil before a session has started.
    private func runningSeconds(at now: Date) -> TimeInterval? {
        ledger?.activeSeconds(until: now)
    }

    /// Pause the workout (#283). Local only — see `isPaused`. A no-op unless a session is running
    /// and not already paused.
    func pause() {
        guard recordingState == .active, var ledger, !ledger.isPaused else { return }
        let now = Date()
        sampleIndoorSteps(running: true)   // the steps up to the pause count
        ledger.pause(at: now)
        self.ledger = ledger
        paceTracker.reset()
        elapsedSeconds = ledger.activeSeconds(until: now)
        liveCadence = nil
        pauseStepBaseline = session?.sportSteps
        Task { await pushLiveActivityUpdate() }
    }

    /// Resume where the clock stopped. The first fix after a resume starts a new leg, so no
    /// distance is counted across the paused stretch.
    func resume() {
        guard recordingState == .active, var ledger, ledger.isPaused else { return }
        let now = Date()
        sampleIndoorSteps(running: false)   // the pause's steps move the base and count nothing
        ledger.resume(at: now)
        self.ledger = ledger
        lastLocation = nil
        paceTracker.reset()
        elapsedSeconds = ledger.activeSeconds(until: now)
        if let baseline = pauseStepBaseline, let current = session?.sportSteps {
            pausedRingSteps += max(0, current - baseline)
        }
        pauseStepBaseline = nil
        Task { await pushLiveActivityUpdate() }
    }

    /// Adopt a `RingSession` that replaced ours mid-workout (a BLE drop → RingScanner reconnected and
    /// built a fresh session with NO sport state). Re-point at it and, once it's authed/`ready`, re-enter
    /// native sport so the `0x4e` HR stream resumes. The aggregator + timer keep running across the gap,
    /// so only HR pauses (honestly — #45) then continues; pre-drop ring-counted steps are lost (minor —
    /// HR history is preserved in the aggregator). Bounded wait so a link that never returns can't spin.
    func adoptReconnectedSession(_ newSession: RingSession) {
        switch recordingState { case .starting, .active: break; default: return }
        guard newSession !== session else { return }
        // Keep what the outgoing session counted: its live steps (lost before this — review
        // 2026-09-28) and its frame cursors (so buffered records it covered stay covered).
        if let old = session {
            // Read from the torn-down session: valid because teardown does not reset `sportSteps`
            // (only `beginSportSession` does). If that ever changes, snapshot it at teardown instead.
            carriedSportSteps += old.sportSteps
            carriedSportFrameCursors.formUnion(old.sportFrameCursors)
        }
        session = newSession
        if let start = sessionStart { newSession.noteManualWorkout(startedAt: start) }
        reconnectResumeTask?.cancel()
        reconnectResumeTask = Task { [weak self] in
            // The fresh link starts un-authed; wait until it's `ready` before SportStart (a `06 03` into
            // an un-authed link is dropped). Bounded so a ring that never comes back doesn't spin.
            let deadline = Date().addingTimeInterval(30)
            while !Task.isCancelled, Date() < deadline {
                guard let self else { return }
                switch self.recordingState { case .starting, .active: break; default: return }
                guard self.session === newSession else { return }   // superseded by a newer swap / ended
                if newSession.ready { break }
                try? await Task.sleep(for: .milliseconds(300))
            }
            guard let self, self.session === newSession, newSession.ready else { return }
            switch self.recordingState { case .starting, .active: break; default: return }
            newSession.beginSportSession(typeByte: self.selectedSport.firmwareByte)
        }
    }

    /// Stop the session, write to HealthKit, transition to `.finished`.
    func stop() async {
        // Allow stopping from both .starting and .active
        switch recordingState {
        case .starting, .active: break
        default: return
        }
        recordingState = .finishing

        // Reconnect-resume teardown (#reconnect): stop adopting replacement sessions + cancel any
        // pending re-arm, so a reconnect that lands after the user hit Stop can't restart sport.
        RingScanner.shared.onSessionReplaced = nil
        reconnectResumeTask?.cancel(); reconnectResumeTask = nil

        // T6: clear the durable flag FIRST — before `endSportSession()` below flips
        // `session.workoutHolding` false (which fires ContentView's re-arm). Clearing here covers
        // BOTH the normal completion below AND the `guard let agg` error-return, so no end path can
        // leave the flag set and suppress the morning drain forever (#119 lane).
        // Resolve the workout's window OPTIMISTICALLY before the flag below is cleared: from that
        // moment auto-detection no longer honours the running workout, and the drain that
        // `endSportSession` re-arms can land a `0x4d` page during the HealthKit awaits (review
        // 2026-09-28). Applied to the current scanner session too, in case a reconnect replaced ours.
        // Undone below if the workout is not saved.
        let workoutWindow = sessionStart.map { DateInterval(start: $0, end: max($0, Date())) }
        let resolveTargets = [session, RingScanner.shared.session].compactMap { $0 }
            .reduce(into: [RingSession]()) { acc, s in if !acc.contains(where: { $0 === s }) { acc.append(s) } }
        if let workoutWindow { for target in resolveTargets { target.resolveManualWorkout(window: workoutWindow) } }
        func unresolve() {
            guard let workoutWindow else { return }
            let span = CursorSpan(window: workoutWindow)
            var targets = resolveTargets
            if let current = RingScanner.shared.session, !targets.contains(where: { $0 === current }) {
                targets.append(current)
            }
            for target in targets { target.unresolveManualWorkout(span) }
        }
        Self.setWorkoutInProgressPersisted(false)
        // The session is ending under user control, so there is nothing to recover: drop the
        // crash-recovery snapshot here rather than letting the next launch offer to re-save a
        // workout this call is about to write to Health itself.
        //
        // Cleared HERE, before the HealthKit write below, deliberately. A kill inside that ~1–2 s
        // window loses the recovery offer for one workout; keeping the snapshot until after the
        // write would instead risk the next launch offering to save a workout Health already has —
        // a permanent, user-visible duplicate that ALSO double-nets the daily active-energy
        // estimate. Bounded loss beats unretractable duplication.
        Self.clearSessionSnapshot()

        hrPollTask?.cancel(); hrPollTask = nil
        timerTask?.cancel(); timerTask = nil

        // End the ring's native sport mode (SportStop) and capture the ring-counted step total (#90).
        // Flipping `session.workoutHolding` false here is what re-arms the T6-suppressed drain
        // (ContentView observes it) so the deferred morning night still drains after the workout.
        // Last chance to fold in what the ring buffered while the phone was away (records that
        // arrive after this are still suppressed from auto-detection by `resolveManualWorkout`).
        mergeBufferedSportRecords(until: Date(), force: true)
        // Stopped while still paused (#283 B2): no `resume()` will run to fold in this last stretch,
        // so close it out here, the same arithmetic `resume()` uses.
        if let baseline = pauseStepBaseline, let current = session?.sportSteps {
            pausedRingSteps += max(0, current - baseline)
        }
        pauseStepBaseline = nil
        sampleIndoorSteps(running: !isPaused)   // the last reading before SportStop
        let liveSportSteps = max(0, carriedSportSteps + (session?.endSportSession() ?? 0) - pausedRingSteps)
        let sportSteps = liveSportSteps + bufferedSteps
        session = nil

        // Stop the location session (route or keep-alive) and let the screen sleep again.
        locationManager?.stopUpdatingLocation()
        locationManager?.delegate = nil
        locationPurpose = nil
        gpsActive = false
        UIApplication.shared.isIdleTimerDisabled = false

        // Ended while paused: the workout ends where it stopped running (as the strap's does).
        let endDate = ledger?.openPauseStart ?? Date()
        let profile = HealthKitWriter.storedUserProfile()

        guard let agg = aggregator else {
            unresolve()
            recordingState = .error("No session data")
            return
        }

        // The workout's HR is whatever it captured live — the native `0x4e` sport stream (continuous)
        // or the `0x95` fallback poll. No stop-time history drain: native sport mode (#90, enter from
        // synced-idle) now carries continuous HR directly, so the old `0x4c` backfill was empty when
        // sport streamed AND a multi-second "saving…" stall when it fell back — removed.
        let hasRoute = !routeLocations.isEmpty && selectedSport.isOutdoor
        var summary = agg.finalize(
            sport: selectedSport,
            endDate: endDate,
            distanceMeters: hasRoute ? distanceMeters : nil,
            hasRoute: hasRoute,
            profile: profile,
            steps: sportSteps > 0 ? sportSteps : nil
        )
        // A workout that was paused: the same summary maths over the RUNNING stretches only (energy
        // over the active duration, zones per stretch), and Health gets the pause/resume events. A
        // workout never paused keeps `finalize` untouched, byte-identical to before (#283).
        var pauses: [DateInterval] = []
        var activeSeconds = summary.durationSeconds
        if let ledger, !ledger.pauses(until: endDate).isEmpty {
            let paused = StrapWorkoutSummaryBuilder.summarize(
                sport: selectedSport, ledger: ledger, samples: agg.collectedSamples, end: endDate,
                distanceMeters: hasRoute ? distanceMeters : nil, hasRoute: hasRoute, profile: profile,
                zones: agg.zones)
            let p = paused.summary
            summary = WorkoutSummary(
                sport: p.sport, startDate: p.startDate, endDate: p.endDate, avgHR: p.avgHR, maxHR: p.maxHR,
                estimatedActiveKcal: p.estimatedActiveKcal, zoneBreakdown: p.zoneBreakdown,
                distanceMeters: p.distanceMeters, hasRoute: p.hasRoute, hrSampleCount: p.hrSampleCount,
                steps: sportSteps > 0 ? sportSteps : nil, usedFormulaMaxHR: p.usedFormulaMaxHR)
            pauses = paused.pauses
            activeSeconds = paused.activeSeconds
        }
        finishedActiveSeconds = activeSeconds
        let activeSegments = ledger?.activeSegments(until: endDate) ?? [DateInterval(start: summary.startDate, end: max(endDate, summary.startDate))]
        ledger = nil
        let indoor = indoorSteps
        indoorSteps = nil
        // Decision 84j: an indoor run or walk with steps waits for its distance prompt before the
        // `HKWorkout` is saved. Its crash-recovery snapshot comes back, closed at End with the step
        // estimate, so a kill before the save is offered back (and saved with the estimate) at the next
        // launch exactly as any interrupted workout. Every other workout is saved below, at End.
        let waitsForPrompt = (indoor?.log.total ?? 0) > 0
        if waitsForPrompt {
            beginWaitingSave(summary: summary, end: endDate, hrSamples: agg.collectedSamples, pauses: pauses,
                             estimate: indoor?.estimatedMeters, unresolve: { unresolve() })
        }

        // Dismiss the Live Activity now (before the slower HealthKit write) so it clears as the
        // summary screen appears. Publish a final coherent state from the finalized summary.
        await liveActivity.end(final: WorkoutActivityAttributes.ContentState(
            elapsedSeconds: activeSeconds,
            activeKcal: Int((summary.estimatedActiveKcal ?? 0).rounded()),
            bpm: summary.avgHR,
            hrIsStale: true))

        // Write to HealthKit (best-effort; gracefully silent on failure).
        let saved: Bool
        if waitsForPrompt {
            saved = false
        } else {
            saved = await writeWorkout(summary: summary,
                                       hrSamples: agg.collectedSamples,   // none recorded while paused
                                       routeLocations: hasRoute ? routeLocations : [],
                                       routeLegStarts: hasRoute ? routeLegStarts : [],
                                       pauses: pauses)
            if !saved { unresolve() }   // not in Health → let its records be reviewed as detected
        }

        // Persist this workout's continuous HR into LocalStore — same store the ring's history
        // sync writes to. These samples carry REAL start/end spans (unlike the zero-duration point
        // samples live-monitoring/history-sync persist elsewhere), so GoalsCardView's
        // ExerciseMinutes estimate can credit them directly without needing two elevated point
        // samples within one epoch of each other.
        //
        // #241 / decision 46: this goes through `landRingWorkoutHeartRate`, NOT `store.ingest`.
        // `ingest` is gated on the ring's own `(ringconn, heartRate)` cursor, and leaving that
        // cursor at the workout's last reading made the drain that re-arms at End discard every
        // reading the ring buffered BEFORE and DURING the workout — a morning workout before the
        // morning sync cost the whole night. The rows are inserted directly and deduplicated by
        // `start` instead, which is also what keeps re-running this path a no-op (the job the
        // cursor gate used to do). See `LocalStore+RingWorkout.swift` for the whole mechanism,
        // including the Health-side exclusion that keeps these readings out of the raw-sample
        // flush without moving `hk:heartRate` (they are already in Health, inside the HKWorkout
        // `writeWorkout` just committed).
        //
        // ORDERING (double-count guard): this MUST run AFTER `writeWorkout` returns — i.e. after
        // the workout's active-energy credit is banked via `recordWorkoutActiveKcal` — and in this
        // suspension-free stretch. Ending the workout flipped `monitoring` false, which fires
        // ContentView's `flushHealth()`. That flush computes the day's active-energy delta from
        // LocalStore HR. If we stored the workout HR BEFORE the credit was banked, a flush could
        // observe the workout HR with `workoutActiveKcalCredited == 0`, write the workout's TRIMP
        // kcal as the daily active-energy delta AND let the workout's own `activeEnergyBurned`
        // sample land too — a permanent, unretractable double-count. Storing only now guarantees
        // any flush that sees the workout HR also sees the banked credit and nets it out.
        //
        // The guard holds PER CHUNK. The store splits the write into small sub-batches — each save
        // is one `context.save()`, so a one-shot write of the whole workout's HR invalidated EVERY
        // `@Query[StoredSample]` (Calories/Goals/Vitals cards) at once and the dashboard `List`
        // re-fetched + re-laid-out all of it synchronously on the main thread — >10 s → the
        // FRONTBOARD `0x8BADF00D` scene-update-watchdog SIGKILL a user hit when backgrounding right
        // after a long workout summary. Two-part fix: (1) chunking makes each save a SMALL @Query
        // invalidation, and the short `Task.sleep` passed below gives the runloop a real turn so no
        // single scene-update exceeds the watchdog budget; (2) the actual confirmed stall in the
        // crash trace was the READER side — those three cards' per-card baseline/kcal analytics now
        // run OFF the main actor (`.task` → `Task.detached`, see CaloriesCardView / GoalsCardView /
        // VitalsStatusCardView), so a re-fetch during a background scene-update snapshot no longer
        // drags the O(n) math onto the main thread. Every chunk still runs AFTER the banked
        // active-energy credit, so a `flushHealth()` that lands between chunks still nets out
        // exactly as the single-shot write did.
        if !waitsForPrompt { await landWorkoutHeartRate(agg.collectedSamples, into: store) }

        // #232: VO₂ max estimate for an outdoor run. Runs after the HR ingest above, so nothing
        // here sits between the workout's active-energy credit and that ingest, and its Health write
        // (which may show the one-time VO₂ max permission sheet) is off the "Saving workout…" path.
        vo2MaxOutcome = summary.sport == .runningOutdoor
            ? vo2MaxEstimate(summary: summary, hrSamples: agg.collectedSamples,
                             route: hasRoute ? routeLocations : [])
            : nil
        vo2MaxHealthStatus = saved ? nil : .failed
        if let indoor {
            // #339: the treadmill prompt, cadence and the Health writes beyond the workout, from the
            // ring's own live `0x4e` steps (buffered `0x4d` records fill HR gaps, not these minutes).
            var restingHR: Double?
            if summary.sport == .runningIndoor, let store {
                restingHR = VO2MaxInputs.restingHR(store: store, workoutStart: summary.startDate, workoutEnd: summary.endDate)
            }
            let finish = IndoorRunFinish(inputs: IndoorRunInputs(
                sport: summary.sport, timeline: .ringConn, start: summary.startDate, end: summary.endDate,
                activeSeconds: activeSeconds, activeSegments: activeSegments, steps: indoor.log,
                stride: indoor.stride, stepsInterrupted: false,
                heartRate: agg.collectedSamples, age: VO2MaxInputs.userSetAge(),
                manualMaxHR: VO2MaxInputs.userSetMaxHR(), restingHR: restingHR),
                workoutSaved: waitsForPrompt ? nil : saved,
                health: IndoorRunHealthWriter(), calibrations: IndoorStrideCalibrations())
            indoorRun = finish
            if waitsForPrompt {
                finish.saveWorkout = { [weak self] typed in self?.saveWaitingWorkout(typedMeters: typed) }
                let end = summary.endDate
                saveDeadlineTask?.cancel()
                saveDeadlineTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(max(0, end.addingTimeInterval(IndoorRunFinish.saveDeadline).timeIntervalSinceNow)))
                    guard !Task.isCancelled else { return }
                    self?.indoorRun?.endWait(.timedOut)
                }
            } else {
                finish.writeEstimateMetrics()
            }
        }
        recordingState = .finished(summary: summary)
        if saved, case .estimate(let estimate)? = vo2MaxOutcome {
            Task { [weak self] in
                let status = await VO2MaxHealthWriter().save(estimate, workoutEnd: summary.endDate)
                // Only report into the summary it belongs to (the user may have moved on).
                guard let self, case .finished(let shown) = self.recordingState,
                      shown.startDate == summary.startDate else { return }
                self.vo2MaxHealthStatus = status
            }
        }
    }


    /// The ring workout's readings into `LocalStore` (#241 / decision 46: `landRingWorkoutHeartRate`,
    /// chunked, under a background-task assertion). Moved here unchanged from `stop()` so the indoor
    /// run's deferred save (#339, decision 84j) lands them the same way, after ITS `writeWorkout`.
    private func landWorkoutHeartRate(_ samples: [HRSample], into store: LocalStore?) async {
        if let store {
            // PARTIAL-WRITE HARDENING (review MF3): the crash scenario this fixes IS "user
            // backgrounds right after the summary", so this chunked loop very often runs as the app
            // leaves the foreground. Without a background-task assertion iOS can suspend the app
            // mid-loop and only a PREFIX of the workout HR would reach LocalStore — a bounded local
            // active-kcal/exercise-min under-count (HealthKit already has EVERY sample from
            // `writeWorkout` above; this only keeps the LOCAL estimate whole, and dedupe-by-start
            // still prevents any double-count). The loop is ~1–2 s of wall time, far under the
            // background budget, and self-ends via `defer` / the expiration handler.
            var bgTask: UIBackgroundTaskIdentifier = .invalid
            bgTask = UIApplication.shared.beginBackgroundTask(withName: "oc.workout-hr-ingest") {
                if bgTask != .invalid { UIApplication.shared.endBackgroundTask(bgTask); bgTask = .invalid }
            }
            defer { if bgTask != .invalid { UIApplication.shared.endBackgroundTask(bgTask) } }

            // Give the runloop a real turn between saves (review MF1). A bare `Task.yield()`
            // reschedules on the SAME main-actor executor and can resume WITHOUT CFRunLoop reaching
            // before-waiting and committing a CATransaction — so the chunk saves + the coalesced
            // `@Query` re-fetches could still execute as ONE contiguous >10 s main-thread stretch
            // and blow the scene-update watchdog anyway. A short sleep suspends off the executor so
            // the runloop definitively lays out + commits (and the watchdog resets) between chunks.
            // Cheap: workouts collect ~6 HR/min, so even a long session is a handful of chunks.
            try? await store.landRingWorkoutHeartRate(samples) {
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    /// The inputs `VO2MaxEstimate` needs, gathered from this session: the GPS fixes as cumulative
    /// distance (the same running sum as `distanceMeters`), the age only if the user set one (the
    /// profile's 35 placeholder is not an age), the max HR they typed, and the daily resting HR from the stored history
    /// outside this workout's own window.
    private func vo2MaxEstimate(summary: WorkoutSummary, hrSamples: [HRSample],
                                route: [CLLocation]) -> VO2MaxEstimate.Outcome {
        let points = VO2MaxInputs.routePoints(route)
        let age = VO2MaxInputs.userSetAge()
        var restingHR: Double?
        if let store {
            restingHR = VO2MaxInputs.restingHR(store: store, workoutStart: summary.startDate,
                                               workoutEnd: summary.endDate)
        }
        return VO2MaxEstimate.estimate(VO2MaxEstimate.Input(
            sport: summary.sport, start: summary.startDate, end: summary.endDate,
            heartRate: hrSamples, route: points, age: age,
            manualMaxHR: VO2MaxInputs.userSetMaxHR(), restingHR: restingHR))
    }

    /// Discard the session without writing to HealthKit.
    func cancel() {
        RingScanner.shared.onSessionReplaced = nil          // #reconnect: stop adopting replacement sessions
        reconnectResumeTask?.cancel(); reconnectResumeTask = nil
        // T6: clear the durable flag on the cancel end path too (before `endSportSession()` below
        // releases `workoutHolding` and re-arms the deferred drain).
        Self.setWorkoutInProgressPersisted(false)
        Self.clearSessionSnapshot()   // discarded by the user — nothing to recover
        hrPollTask?.cancel(); hrPollTask = nil
        timerTask?.cancel(); timerTask = nil
        // Tear down the Live Activity too — a discarded session should leave nothing on the Lock
        // Screen. Fire-and-forget (cancel() is synchronous); end() no-ops if none is presented.
        let finalState = currentLiveActivityState()
        Task { await liveActivity.end(final: finalState) }
        ledger = nil
        indoorSteps = nil
        liveCadence = nil
        liveEstimatedMeters = nil
        session?.endSportSession()   // SportStop — discarded session, nothing persisted
        session?.clearManualWorkout()   // discarded: its records may be offered as detected again
        session = nil
        store = nil   // discarded session — nothing to persist
        locationManager?.stopUpdatingLocation()
        locationManager?.delegate = nil
        locationPurpose = nil
        UIApplication.shared.isIdleTimerDisabled = false
        recordingState = .idle
    }

    func reset() {
        indoorRun?.endWait(.dismissed)   // 84j: Done saves a workout still waiting for its prompt
        RingScanner.shared.onSessionReplaced = nil          // #reconnect: belt-and-suspenders teardown
        reconnectResumeTask?.cancel(); reconnectResumeTask = nil
        // T6: belt-and-suspenders — `reset()` runs from the summary "Done" / error "Dismiss"
        // buttons (after `stop()` already cleared it), but clear again so no path can leave it set.
        Self.setWorkoutInProgressPersisted(false)
        Self.clearSessionSnapshot()
        recordingState = .idle
        ledger = nil
        finishedActiveSeconds = nil
        elapsedSeconds = 0
        currentHR = nil
        vo2MaxOutcome = nil
        vo2MaxHealthStatus = nil
        indoorSteps = nil
        liveCadence = nil
        liveEstimatedMeters = nil
        indoorRun = nil
    }

    /// One reading of the ring's running step total for an indoor run or walk (#339): the live `0x4e`
    /// steps of every session this workout used, as deltas (`IndoorStepTracker`). A reconnect keeps the
    /// total continuous (`carriedSportSteps`), and a total that goes backwards is a new base, never a
    /// negative step count (84c).
    private func sampleIndoorSteps(running: Bool, now: Date = Date()) {
        guard var tracker = indoorSteps, let session else { return }
        tracker.observe(Self.indoorStepReading(carried: carriedSportSteps, sessionSteps: session.sportSteps),
                        at: now, running: running)
        indoorSteps = tracker
        liveCadence = running ? tracker.liveCadence(now: now) : nil
        liveEstimatedMeters = tracker.estimatedMeters
    }

    /// The ring's running step total for this workout: every session it left behind plus the current
    /// one's live `0x4e` sum (a reconnect's new session counts from zero again).
    nonisolated static func indoorStepReading(carried: Int, sessionSteps: Int) -> Int { carried + sessionSteps }

    /// The deferred save (84j): the snapshot dropped BEFORE the write (a kill during it never offers or
    /// writes the workout twice, `stop()`'s rule), then one `HKWorkout` with the typed distance or the
    /// step estimate, the readings landed after it (the active-energy credit ordering), and the indoor
    /// run's own writes.
    func saveWaitingWorkout(typedMeters: Double?) {
        guard let pending = pendingRingSave else { return }
        pendingRingSave = nil
        saveDeadlineTask?.cancel()
        saveDeadlineTask = nil
        Self.clearSessionSnapshot()
        pendingReadings.clear()   // 84l: dropped with the snapshot, before the write
        let finish = indoorRun
        let store = store
        deferredSaveTask = Task { [weak self] in
            guard let self else { return }
            let saved = await self.writeDeferred(summary: pending.summary, hrSamples: pending.hrSamples,
                                                 pauses: pending.pauses, distance: typedMeters ?? pending.estimate,
                                                 typed: typedMeters != nil)
            if !saved { pending.unresolve() }
            await self.landWorkoutHeartRate(pending.hrSamples, into: store)
            finish?.workoutSaveFinished(saved: saved)
            // Review-indoor-run-b S3: the history and Today reloads waited for this save.
            self.onDeferredWorkoutSaved?()
        }
    }

    /// Stop's half of the wait (84j, 84l): the pending save in memory, and on disk the snapshot (closed at
    /// End, with the step estimate) plus the readings and pauses, so a kill at any point after End is
    /// offered back and saved with them (`saveRecoveredWorkout`).
    func beginWaitingSave(summary: WorkoutSummary, end: Date, hrSamples: [HRSample], pauses: [DateInterval],
                          estimate: Double?, unresolve: @escaping () -> Void) {
        pendingRingSave = PendingRingSave(summary: summary, hrSamples: hrSamples, pauses: pauses,
                                          estimate: estimate, unresolve: unresolve)
        let snapshot = WorkoutSessionSnapshot(
            sport: summary.sport, startDate: summary.startDate, lastAliveAt: end,
            hrSampleCount: summary.hrSampleCount, activeKcal: summary.estimatedActiveKcal,
            avgHR: summary.avgHR, maxHR: summary.maxHR, indoorEstimateMeters: estimate)
        if let data = snapshot.encoded() { UserDefaults.standard.set(data, forKey: Self.sessionSnapshotKey) }
        pendingReadings.save(RingPendingWorkout(start: summary.startDate, hrSamples: hrSamples, pauses: pauses))
    }

    /// The deferred and recovered saves' Health write: `writeWorkout`, or the test seam.
    private func writeDeferred(summary: WorkoutSummary, hrSamples: [HRSample], pauses: [DateInterval],
                               distance: Double?, typed: Bool) async -> Bool {
        if let deferredWriteOverride {
            return await deferredWriteOverride(summary, hrSamples, pauses, distance, typed)
        }
        return await writeWorkout(summary: summary, hrSamples: hrSamples, routeLocations: [], pauses: pauses,
                                  indoorDistanceMeters: distance, indoorDistanceTyped: typed)
    }

    /// The person discarded an interrupted workout: its readings go too.
    func discardPendingReadings() { pendingReadings.clear() }

    // ⚠️ OWNERSHIP — CORRECTED (tester report 2026-08-29, build 49). This note used to end "Ring
    // teardown (`stopLiveMonitoring`) is handled by `stop()` via the view's `.onDisappear` (#75)".
    // That was the DEFECT: this manager was a `@State` of the workout SHEET, so any sheet teardown
    // both fired `stop()` — which writes the in-progress workout to HealthKit and finalizes it —
    // and destroyed the app's only copy of the session. A tester's ~55-minute walk therefore landed
    // in Apple Health while vanishing from OpenCircuit, and re-opening the sheet showed the "record
    // a new activity" screen. The manager is now owned by `ContentView` for the app's lifetime and
    // handed to `WorkoutView`, so dismissing the sheet is a pure UI event.
    //
    // What #75 was actually protecting — a leaked poll/timer task and a ring left in sport mode —
    // still holds, by construction rather than by teardown: the loops capture `self` weakly and
    // `break` once the manager is deallocated (`guard let self else { break }` in `start`), the
    // manager now outlives every sheet so nothing is orphaned, and ending a workout is an explicit
    // user action reachable from the Live Activity (`widgetURL`), the Activity tab's recording
    // banner, and the workout sheet itself.

    // MARK: - HR collection

    /// Fill the live-HR gaps with the ring's own buffered 10-s sport records (`0x4d`), delivered on
    /// reconnect after the phone was out of range (`WorkoutBufferedSportFill`). Live readings always
    /// win; each record is merged at most once. Cheap no-op unless the buffer changed.
    private func mergeBufferedSportRecords(until end: Date, force: Bool = false) {
        guard let session, let agg = aggregator, let start = sessionStart, end > start else { return }
        // Paused (#283): nothing is folded in until the person resumes, so the pause's own records
        // are filtered below against the ledger rather than counted. (The ring's STEP total is an
        // aggregate it counts on its own and is not split by pause.)
        if isPaused && !force { return }
        let buffered = session.bufferedSportSamples
        guard force || buffered.count != lastBufferedRecordCount else { return }
        lastBufferedRecordCount = buffered.count
        // HR-sample coverage only for readings from the cursor-less 0x95 fallback: a 0x4e sample is
        // stamped with the PHONE's arrival time, which would wrongly cover the next record at the
        // start of every gap (review 2026-09-28). 0x4e coverage is by ring cursor (`liveFrameCursors`).
        let fill = WorkoutBufferedSportFill.fill(captured: fallbackCapturedSamples, buffered: buffered,
                                                 window: DateInterval(start: start, end: end),
                                                 alreadyMerged: mergedBufferedCursors,
                                                 liveFrameCursors: carriedSportFrameCursors.union(session.sportFrameCursors))
        guard !fill.cursors.isEmpty else { return }
        mergedBufferedCursors.formUnion(fill.cursors)
        // #283 B2: a record whose steps the live counter already covers is gated above, but a
        // record landing here can still fall partly or wholly inside a pause — the window this
        // function is called with can span a pause/resume even when `isPaused` is false NOW (the
        // first call after a resume still covers the time before it). Filter per-record, the same
        // way HR already is, rather than the pre-summed `fill.steps` scalar.
        let countedSteps = fill.stepRecords.filter { ledger?.isActive(at: $0.end, until: end) ?? true }
        bufferedSteps += countedSteps.reduce(0) { $0 + $1.steps }
        let counted = fill.hrSamples.filter { ledger?.isActive(at: $0.end, until: end) ?? true }
        for s in counted { agg.add(sample: s) }
        hrSampleCount += counted.count
        recomputeLiveZones(agg: agg, now: end)
    }


    /// Snapshot the ring's live HR — but record a sample ONLY for a genuinely fresh lock, never
    /// the value the ring holds in `liveHR` between polls. `RingSession.liveHR` is a latch that is
    /// never cleared while monitoring, so the old "record it every poll" logic re-emitted one early
    /// still reading (e.g. 98) forever — freezing the UI number while the reading counter climbed
    /// and writing a flat, fabricated HR line to HealthKit (the #45 "stuck at 98" bug).
    ///
    /// `WorkoutHRGate.shouldRecord` admits only a lock that is fresh (captured recently), in-session
    /// (at/after the cycle start, so a pre-workout resting lock can't seed it) and not-yet-recorded
    /// (its capture time advanced). On any miss we record nothing — the gap is preserved, never
    /// interpolated. The displayed `currentHR` is kept (UI marks it stale via `currentHRIsStale`)
    /// so it doesn't flicker; what we never do is COUNT or PERSIST a held value as a new reading.
    private func collectHRSnapshot() {
        // `workoutHRActive` (not `sportSessionActive`): the workout records HR from EITHER the native
        // `0x4e` sport stream OR the live-HR-poll fallback RingSession switches to when the ring never
        // streams `0x4e`. Gating on `sportSessionActive` would drop every reading after that fallback.
        guard let session, session.workoutHRActive else { return }
        guard !isPaused else { return }   // paused: no reading is recorded (#283); resumes where it left off
        guard WorkoutHRGate.shouldRecord(liveHRAt: session.liveHRAt,
                                         sessionStart: sessionStart,
                                         lastRecordedAt: lastRecordedHRAt,
                                         now: Date()),
              let bpm = session.liveHR, LiveHR.validBPM.contains(bpm),
              let at = session.liveHRAt else {
            // No fresh lock this tick — gap preserved (#45). Keep currentHR; the UI ages it out.
            return
        }
        // A lock captured inside a pause (it can land just after the resume) is not the workout's.
        guard ledger?.isActive(at: at, until: Date()) ?? true else { return }
        lastRecordedHRAt = at
        // Attribute the ~2 s window leading up to the lock's true capture time (not "now").
        let sample = HRSample(bpm: bpm, start: at.addingTimeInterval(-2), end: at)
        aggregator?.add(sample: sample)
        if session.sportUsingLivePollFallback { fallbackCapturedSamples.append(sample) }
        hrSampleCount += 1
        currentHR = bpm
        currentHRAt = at

        // Update live zone breakdown. Held (step-function) attribution so the live totals track the
        // real elapsed time each reading covers (~10 s cadence), not just the stamped ~2 s windows.
        if let agg = aggregator { recomputeLiveZones(agg: agg, now: Date()) }

        // A genuinely fresh reading is a meaningful change — refresh the Live Activity's BPM (and the
        // running calorie estimate) immediately, rather than waiting for the ~10 s timer heartbeat.
        Task { await pushLiveActivityUpdate() }
    }

    /// Live zone totals. A workout never paused keeps the original held attribution untouched; one
    /// that was paused runs it per running stretch so no reading is held across a pause (#283).
    func recomputeLiveZones(agg: WorkoutSessionAggregator, now: Date) {
        if let ledger, !ledger.pauses(until: now).isEmpty {
            liveZoneBreakdown = StrapWorkoutSummaryBuilder.zones(agg.collectedSamples, ledger: ledger, end: now, zones: agg.zones)
        } else {
            liveZoneBreakdown = HRZoneClassifier.timeInZonesHeld(
                hrSamples: agg.collectedSamples, zones: agg.zones, sessionEnd: now)
        }
    }

    // MARK: - Live Activity feed

    /// Build the Live Activity's dynamic state from the current live fields: self-reported elapsed
    /// seconds (fallback for surfaces that can't self-tick), the running Keytel calorie ESTIMATE
    /// (HR-only; the distance fallback is a finalize-time concern), the last GENUINE BPM, and its
    /// staleness. Never fabricates HR — `currentHR`/`currentHRIsStale` carry the #45 honesty through.
    private func currentLiveActivityState() -> WorkoutActivityAttributes.ContentState {
        let now = Date()
        let active = runningSeconds(at: now) ?? elapsedSeconds
        // Energy over RUNNING time: `asOf` is the start plus the active seconds, so a paused stretch
        // adds no calories (identical to `now` for a workout never paused).
        let kcal = aggregator?.liveActiveKcal(
            profile: profileSnapshot ?? HealthKitWriter.storedUserProfile(),
            asOf: (sessionStart ?? now).addingTimeInterval(active)) ?? 0
        // GPS figures only for an outdoor session that has a fix: indoor and no-fix workouts publish
        // nil, and the widget then shows no distance or pace at all (#283, NO-FABRICATION).
        let distance = selectedSport.isOutdoor && locationPurpose == .route ? distanceMeters : nil
        return WorkoutLiveActivityController.state(
            activeSeconds: active, activeKcal: Int(kcal.rounded()),
            bpm: currentHR, hrIsStale: currentHRIsStale,
            paused: isPaused, everPaused: ledger.map { !$0.pauses(until: now).isEmpty || $0.isPaused } ?? false,
            distanceMeters: distance,
            currentPaceSecPerKm: paceTracker.currentSecPerKm(now: now),
            avgPaceSecPerKm: WorkoutPace.averageSecPerKm(distanceMeters: distance, activeSeconds: active),
            hrZone: aggregator.flatMap { WorkoutPace.liveZone(bpm: currentHR, isStale: currentHRIsStale, zones: $0.zones) },
            now: now)
    }

    /// Push the current state to the Live Activity (no-op when none is presented).
    private func pushLiveActivityUpdate() async {
        await liveActivity.update(currentLiveActivityState())
    }

    // MARK: - GPS / CoreLocation

    private func startLocation(purpose: LocationPurpose) {
        locationPurpose = purpose
        let mgr = CLLocationManager()
        mgr.delegate = self
        locationManager = mgr
        locationAuthStatus = mgr.authorizationStatus
        switch mgr.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            configureAndStart(mgr, purpose: purpose)
        case .notDetermined:
            // Configured in didChangeAuthorization once the user responds to the prompt.
            mgr.requestWhenInUseAuthorization()
        default:
            // Denied. Outdoor: proceed without a route (graceful). Indoor keep-alive: we can't stay
            // alive in the background without it, so HR records only while the app is foreground —
            // flag it so the UI can tell the user instead of failing silently.
            gpsActive = false
            if purpose == .keepAlive { keepAliveUnavailable = true }
        }
    }

    /// Apply the background-capable configuration for `purpose` and begin updates. Called only once
    /// authorization is WhenInUse/Always (from `startLocation` or `didChangeAuthorization`).
    ///
    /// `allowsBackgroundLocationUpdates = true` (paired with the `location` UIBackgroundMode) is
    /// what keeps a foreground-started workout running after the phone locks — without it the BLE
    /// poll loops freeze on suspend. `pausesLocationUpdatesAutomatically = false` is critical:
    /// otherwise iOS auto-pauses at a rest/stoplight, the app suspends, and HR polling dies
    /// mid-workout. The blue indicator is shown honestly while we hold location.
    private func configureAndStart(_ mgr: CLLocationManager, purpose: LocationPurpose) {
        switch purpose {
        case .route:
            mgr.desiredAccuracy = kCLLocationAccuracyBest
            mgr.distanceFilter = 5                                  // update every 5 m
        case .keepAlive:
            mgr.desiredAccuracy = kCLLocationAccuracyHundredMeters  // coarse — save battery; fixes discarded
            mgr.distanceFilter = kCLDistanceFilterNone
        }
        mgr.activityType = .fitness
        mgr.pausesLocationUpdatesAutomatically = false
        mgr.allowsBackgroundLocationUpdates = true
        mgr.showsBackgroundLocationIndicator = true
        mgr.startUpdatingLocation()
        gpsActive = true
        keepAliveUnavailable = false   // location granted — keep-alive can hold the app alive
    }

    // MARK: - HealthKit write

    /// Decision 91h: a committed ring workout's window, so the strap's detected-workout inbox never offers
    /// it back. Called by `writeWorkout` once the workout is in Health.
    func noteOwnWorkout(_ summary: WorkoutSummary) {
        ownWindows.record(start: summary.startDate, end: summary.endDate)
    }

    /// Write the completed workout to Apple Health. Best-effort: silent on auth/API failures.
    /// Writes HKWorkout, HR quantity samples, and optional HKWorkoutRoute.
    private func writeWorkout(
        summary: WorkoutSummary,
        hrSamples: [HRSample],
        routeLocations: [CLLocation],
        routeLegStarts: [Int] = [],
        pauses: [DateInterval] = [],
        indoorDistanceMeters: Double? = nil,
        indoorDistanceTyped: Bool = false
    ) async -> Bool {
        guard HKHealthStore.isHealthDataAvailable() else { return false }
        let activityType = Self.hkActivityType(for: summary.sport)

        let configuration = HKWorkoutConfiguration()
        configuration.activityType = activityType
        if summary.sport.isOutdoor { configuration.locationType = .outdoor }
        else { configuration.locationType = .indoor }

        let builder = HKWorkoutBuilder(
            healthStore: hkStore,
            configuration: configuration,
            device: .local()
        )

        // Begin collection
        do {
            try await builder.beginCollection(at: summary.startDate)
        } catch {
            return false   // HealthKit auth not granted or unavailable
        }

        // Pause / resume events (#283), so Health's duration is the running time, as the strap's.
        let events = pauses.flatMap { pause in
            [HKWorkoutEvent(type: .pause, dateInterval: DateInterval(start: pause.start, duration: 0), metadata: nil),
             HKWorkoutEvent(type: .resume, dateInterval: DateInterval(start: pause.end, duration: 0), metadata: nil)]
        }
        if !events.isEmpty { try? await builder.addWorkoutEvents(events) }

        // Add HR samples during the workout window
        if !hrSamples.isEmpty {
            let hrType = HKQuantityType(.heartRate)
            let hkHRSamples: [HKQuantitySample] = hrSamples.map { s in
                let q = HKQuantity(unit: HKUnit.count().unitDivided(by: .minute()),
                                   doubleValue: Double(s.bpm))
                return HKQuantitySample(
                    type: hrType, quantity: q, start: s.start, end: s.end,
                    metadata: [HKMetadataKeyWasUserEntered: false])
            }
            try? await builder.addSamples(hkHRSamples)
        }

        // Add the ring-counted step total for the workout window (#90 native sport-mode `0x4e`
        // stream — the ring reports real per-interval steps, unlike the generic live-HR path).
        // Best-effort: silent if step-count share auth isn't granted.
        if let steps = summary.steps, steps > 0 {
            let stepType = HKQuantityType(.stepCount)
            let q = HKQuantity(unit: .count(), doubleValue: Double(steps))
            let stepSample = HKQuantitySample(
                type: stepType, quantity: q,
                start: summary.startDate, end: summary.endDate,
                metadata: [HKMetadataKeyWasUserEntered: false])
            try? await builder.addSamples([stepSample])
        }

        // Add active energy (ESTIMATE — HR-TRIMP or, when HR didn't lock, a distance estimate).
        // The daily active-energy estimate nets this workout's committed kcal out below, so
        // Health's Move total does not double-count the same workout energy.
        //
        // Track whether the sample actually landed: the daily estimate is netted by the credit
        // `recordWorkoutActiveKcal` banks AFTER `finishWorkout`. If we banked that credit while the
        // energy sample silently failed to write (the old unconditional `try?`), the workout's kcal
        // would be subtracted from the daily estimate WITHOUT any workout sample in Health — a
        // permanent under-count. So credit only when the sample was accepted by the builder.
        var energySampleWritten = false
        if let kcal = summary.estimatedActiveKcal, kcal > 0 {
            let energyType = HKQuantityType(.activeEnergyBurned)
            let q = HKQuantity(unit: .kilocalorie(), doubleValue: kcal)
            let energySample = HKQuantitySample(
                type: energyType, quantity: q,
                start: summary.startDate, end: summary.endDate,
                metadata: HealthAlgorithmVersion.workoutActiveEnergy.tagging([HealthKitWriter.activeEnergyEstimateMetadataKey: true,
                                                                              HKMetadataKeyWasUserEntered: false]))
            do {
                try await builder.addSamples([energySample])
                energySampleWritten = true
            } catch {
                // Energy sample failed to add — leave `energySampleWritten` false so the credit
                // below is skipped and the daily estimate isn't netted for energy never written.
            }
        }

        // Add distance (GPS — only for outdoor with route). Pick the correct HK type by sport:
        // cycling → .distanceCycling; walking/running/hiking → .distanceWalkingRunning. Writing
        // a cycling ride to the walk/run type would pollute that total (and never show as cycling
        // distance). Defer the daily-estimate netting record until the workout actually COMMITS.
        var walkRunDistanceToCredit = 0.0
        if let dist = summary.distanceMeters, dist > 0, summary.hasRoute {
            let isCycling = summary.sport == .cyclingOutdoor
            let distType = HKQuantityType(isCycling ? .distanceCycling : .distanceWalkingRunning)
            // #365: ~15 s samples from the route plus per-km / per-mile split events, or the one
            // whole-workout sample when the route can't carry them (`WorkoutRouteDetail.addDistance`,
            // shared with the strap). Credit the day only for distance that landed.
            let landed = await WorkoutRouteDetail.addDistance(
                meters: dist, type: distType, route: routeLocations, legStarts: routeLegStarts, pauses: pauses,
                start: summary.startDate, end: summary.endDate,
                addSamples: { try await builder.addSamples($0) },
                addEvents: { try await builder.addWorkoutEvents($0) })
            if !isCycling, landed { walkRunDistanceToCredit = dist }
        } else if let indoor = indoorDistanceMeters, indoor > 0, IndoorStepWorkout.applies(to: summary.sport) {
            // An indoor run or walk (#339, decision 84f, 84j): the treadmill distance the person typed
            // (user-entered), else the ring's active steps × stride, an ESTIMATE.
            let distSample = HKQuantitySample(
                type: HKQuantityType(.distanceWalkingRunning),
                quantity: HKQuantity(unit: .meter(), doubleValue: indoor),
                start: summary.startDate, end: summary.endDate,
                metadata: HealthAlgorithmVersion.indoorDistanceMetadata(typed: indoorDistanceTyped))
            do {
                try await builder.addSamples([distSample])
                walkRunDistanceToCredit = indoor
            } catch {}
        }

        // End collection and finish workout
        do {
            try await builder.endCollection(at: summary.endDate)
        } catch { return false }

        let workout: HKWorkout
        do {
            guard let finished = try await builder.finishWorkout() else { return false }
            workout = finished
        } catch { return false }
        noteOwnWorkout(summary)

        // Workout is now COMMITTED to Health — only NOW record its foot-based GPS distance so the
        // daily steps×stride distance + active-energy estimates net out exactly what was written
        // (recording before finishWorkout would phantom-net a workout that failed to save, leaving
        // Health permanently under-counted for the day).
        if walkRunDistanceToCredit > 0 {
            HealthKitWriter.recordWorkoutWalkRunDistance(walkRunDistanceToCredit)
        }
        // Credit the daily estimate ONLY when the active-energy sample actually landed in Health
        // (see `energySampleWritten` above) — otherwise netting would subtract energy Health never
        // received, permanently under-counting the day.
        //
        // …and only for a workout that ended TODAY. `recordWorkoutActiveKcal` is a SINGLE day-keyed
        // slot (`hk.workoutActiveKcal.day`/`.kcal` in HealthKitWriter): crediting a past day rewrites
        // that slot's date and drops whatever was banked for today, so `workoutActiveKcalCredited`
        // then returns 0 and today's daily active-energy estimate stops netting a workout it already
        // wrote — the same double-count the credit exists to prevent. Crediting a past day buys
        // nothing anyway: that day's estimate was written when it was current and is not recomputed.
        // Only two callers can reach `writeWorkout` with a past `endDate` — `saveRecoveredWorkout`
        // (a crash orphan recovered the next morning) and `importDetectedWorkout` — and a live
        // session always ends now, so this leaves the live path byte-identical.
        if energySampleWritten, let kcal = summary.estimatedActiveKcal, kcal > 0,
           Calendar.current.isDateInToday(summary.endDate) {
            HealthKitWriter.recordWorkoutActiveKcal(kcal, day: summary.endDate)
            HealthKitWriter.recordWorkoutCreditedSpan(start: summary.startDate, end: summary.endDate)
        }

        // Write GPS route if available
        if !routeLocations.isEmpty, summary.hasRoute {
            await writeRoute(locations: routeLocations, to: workout)
        }
        return true
    }

    private func writeRoute(locations: [CLLocation], to workout: HKWorkout) async {
        let routeBuilder = HKWorkoutRouteBuilder(healthStore: hkStore, device: nil)
        do {
            try await routeBuilder.insertRouteData(locations)
            _ = try await routeBuilder.finishRoute(with: workout, metadata: nil)
        } catch {
            // Route write failed — workout and HR samples already saved; route is optional.
        }
    }
}

// MARK: - CLLocationManagerDelegate

extension WorkoutSessionManager: CLLocationManagerDelegate {

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.locationAuthStatus = manager.authorizationStatus
            if (manager.authorizationStatus == .authorizedWhenInUse
                || manager.authorizationStatus == .authorizedAlways),
               let purpose = self.locationPurpose {
                self.configureAndStart(manager, purpose: purpose)
            } else {
                self.gpsActive = false
                if self.locationPurpose == .keepAlive { self.keepAliveUnavailable = true }
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager,
                                     didUpdateLocations locations: [CLLocation]) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Indoor keep-alive runs location ONLY to keep the app alive — never store its fixes
            // (no route, no distance). Only an outdoor `.route` session contributes to the map.
            guard self.locationPurpose == .route else { return }
            // Paused (#283): fixes are dropped — no distance, no route points — while the location
            // session keeps the app alive. The first fix after the resume starts a new leg.
            guard !self.isPaused else { return }
            for loc in locations {
                // Reject stale/cached fixes: CoreLocation delivers a cached last-known location as
                // the first callback after startUpdatingLocation() — and again on each background
                // resume — which would add a bogus distance jump from a previous location. (#75)
                guard abs(loc.timestamp.timeIntervalSinceNow) < 10 else { continue }
                // Reject low-accuracy fixes (> 50 m horizontal accuracy).
                guard loc.horizontalAccuracy >= 0, loc.horizontalAccuracy <= 50 else { continue }
                if let prev = self.lastLocation {
                    let delta = loc.distance(from: prev)
                    self.distanceMeters = (self.distanceMeters ?? 0) + delta
                }
                if self.lastLocation == nil { self.routeLegStarts.append(self.routeLocations.count) }
                self.lastLocation = loc
                self.routeLocations.append(loc)
            }
            self.paceTracker.observe(distanceMeters: self.distanceMeters, at: Date())
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager,
                                     didFailWithError error: Error) {
        // GPS error — graceful, location data is optional.
        Task { @MainActor [weak self] in
            self?.gpsActive = false
        }
    }
}

#if DEBUG && targetEnvironment(simulator)
extension WorkoutSessionManager {
    /// `-OCDemoScreen workout-active` (DEBUG simulator only): seat this manager in the ACTIVE
    /// recording state over SYNTHETIC values, so the live workout screen can be reviewed by
    /// screenshot. A simulator has no ring, so no real session can ever reach that screen.
    ///
    /// Display state only: it starts no timer, no HR poll, no location session and no HealthKit
    /// write, and `aggregator` is seated purely so the zone bars know their bpm ranges.
    func demoSeatActive(sport: WorkoutSportType,
                        elapsed: TimeInterval,
                        bpm: Int?,
                        readings: Int,
                        breakdown: WorkoutZoneBreakdown,
                        distanceMeters: Double?,
                        keepAliveUnavailable: Bool) {
        selectedSport = sport
        elapsedSeconds = elapsed
        currentHR = bpm
        currentHRAt = bpm == nil ? nil : Date()
        hrSampleCount = readings
        liveZoneBreakdown = breakdown
        self.distanceMeters = distanceMeters
        gpsActive = distanceMeters != nil
        self.keepAliveUnavailable = keepAliveUnavailable
        aggregator = WorkoutSessionAggregator(startDate: Date().addingTimeInterval(-elapsed),
                                              userAge: 41,
                                              zones: HeartRateZones(percentOfMax: 179))
        recordingState = .active
    }
}
#endif
