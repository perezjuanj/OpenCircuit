import Foundation

/// Decision 119b (#467): Reset sync state. Clears ONLY temporary state that a fresh install would not
/// have either, that is not data, and that only decides WHEN a sync runs, never WHAT it fetches or
/// writes. Blocked while a sync or a workout runs.
///
/// What it clears (the inventory is in the PR and `reports/sync-reset.md`):
/// - the strap's busy latch (`HelioConnection.clearBusyLatch`, in memory), with the strap chosen;
/// - `helio.lastCompletedSync.v1` and `helio.lastBackgroundRunStart.v1` (`HelioWakeState`): the strap
///   wake rules' cooldown and catch-up stamps, and the foreground activation throttle's;
/// - `bg.processing.pendingAim.v1` / `bg.processing.pendingAimBuild.v1`, ONLY when the stored aim is at
///   or before now (decision 119g): a stale belief. A future aim is kept, so the reset never moves a
///   pending background request later.
///
/// It NEVER touches ingest cursors or `hk:` watermarks (store rows: this type has no store), the
/// ownership log, own-record / own-window lists, sleep-to-Health ledgers and re-offer state, alert
/// ledgers, the workout markers, stored samples or settings. `SyncStateResetTests` pins both lists.
/// Nor the strap's kept-out block windows (`nap.strapKeptOutBlocks.v1`, decision 127j): they decide what a
/// night's lead-in is, not when a sync runs (`StrapKeptOutBlockLeadInTests` pins the keep).
/// Nor the settling naps (`nap.strapSettling.v1`, decision 129): they are what a sync found, shown on screen.
/// Nor the crash and exit reports file (`crash-and-exit-reports.v1.json`, decision 128d): it is evidence.
/// Nor the saved workouts (`SavedWorkouts.json`) and the builder's remembered gear and minutes
/// (`workoutBuilder.gear.v1`, `workoutBuilder.minutes.v1`, decision 131m): settings the person made.
/// Nor the set log (`WorkoutSetLogs.json`, decision 132o): the sets, reps and weights the person logged.
/// Decision 136l is the one exception that clears something sleep assembly reads: the remembered evening
/// parts (`derivedSleepKeys`). They only help a night that has not been judged yet join its evening part
/// (a judged night keeps its answer, below), so clearing them can at most leave one night not yet judged
/// as it was before 136, and a troubleshooting reset should not leave a hidden input to sleep behind.
/// Decision 136ab: the kept answers (`sleep.strapEveningVerdicts.v1`) stay: an answer that joined parts
/// describes a stored row whose parts' naps are gone, so without it a later extension of that night would be
/// stored and written without them. Decision 136ad: so do the stored nights' recorded zones
/// (`sleep.strapNightZones.v1`): the rows stay, and without their zone they would be judged in the phone's.
/// Only the store wipe clears those two.
/// Decision 126 (#498) keeps its two keys too: `sleep.mirror.owedCleans.v1` is a sleep-to-Health ledger
/// (old copies of nights still to delete from Apple Health; cleared, they would stay there for good),
/// and `sleep.mirror.owedCleanBreadcrumbBudget.v1` is diagnostics state, not a gate
/// (`NightDeleteOwedTests.testResetSyncStateKeepsTheOwedCleans`).
@MainActor
struct SyncStateReset {
    enum Blocker: Equatable {
        case syncing
        case workout
    }

    enum Outcome: Equatable {
        case done
        case blocked(Blocker)
    }

    /// The strap wake stamps: always removed.
    static let clearedKeys: [String] = [
        HelioWakeState.lastCompletedSyncKey,
        HelioWakeState.lastBackgroundRunStartKey,
    ]

    /// Decision 136l: the remembered evening parts (`HelioEveningMemory`), the one sleep-derived key the
    /// reset clears.
    static let derivedSleepKeys: [String] = [
        HelioEveningMemory.key,
    ]

    /// The background processing request the app believes pending: removed only when its aim has passed.
    static let staleOnlyKeys: [String] = [
        BackgroundRefreshScheduler.pendingProcessingAimKey,
        BackgroundRefreshScheduler.pendingProcessingBuildKey,
    ]

    var defaults: UserDefaults
    /// A ring drain, a strap sync, or a strap background run is in progress.
    var syncRunning: @MainActor () -> Bool
    /// A workout is recording (the ring's or phone's, persisted; or the strap's, in this process).
    var workoutRunning: @MainActor () -> Bool
    /// Clears the strap's in-memory busy latch. A no-op with the ring chosen.
    var clearStrapBusyLatch: @MainActor () -> Void
    var now: @MainActor () -> Date = { Date() }
    /// One machine-text line for the activity log.
    var note: @MainActor (String) -> Void = { _ in }

    /// Why the reset can't run now, or nil when it can. A workout wins: it is the longer wait.
    func blocker() -> Blocker? {
        if workoutRunning() { return .workout }
        if syncRunning() { return .syncing }
        return nil
    }

    func run() -> Outcome {
        if let blocker = blocker() { return .blocked(blocker) }
        clearStrapBusyLatch()
        var keys = Self.clearedKeys + Self.derivedSleepKeys
        if !Self.processingAimIsAhead(defaults: defaults, now: now()) { keys += Self.staleOnlyKeys }
        let present = keys.filter { defaults.object(forKey: $0) != nil }
        for key in keys { defaults.removeObject(forKey: key) }
        note("sync state reset: cleared=\(present.joined(separator: ","))")
        return .done
    }

    /// The stored processing aim is still ahead of `now`: the request it records may come due, so it stays.
    static func processingAimIsAhead(defaults: UserDefaults, now: Date) -> Bool {
        guard let aim = defaults.object(forKey: BackgroundRefreshScheduler.pendingProcessingAimKey) as? Date else { return false }
        return aim > now
    }
}

extension SyncStateReset {
    /// What the live reset reads to decide whether it must wait. Only the chosen device's driver is
    /// asked (decision 1: with the strap chosen the ring's scanner is never constructed, and with the
    /// ring chosen the strap's connection isn't); the other device's fields stay false.
    struct Activity: Equatable {
        var choice: ActiveDeviceChoice
        var ringSyncing = false
        var ringWorkoutHolding = false
        var strapSyncing = false
        /// `HelioConnection.activeBackgroundRuns`: a BGTask, Sleep Focus or catch-up run holds the strap.
        var strapBackgroundRuns = 0
        /// `HelioWakeCoordinator.isRunning`: a wake's catch-up is under way.
        var strapWakeCatchUpRunning = false
        var strapWorkoutHoldsLink = false
        /// `WorkoutSessionManager.isWorkoutInProgressPersisted`: survives a relaunch, either device.
        var workoutInProgressPersisted = false

        var syncRunning: Bool {
            switch choice {
            case .ringConn: return ringSyncing
            case .helioStrap: return strapSyncing || strapBackgroundRuns > 0 || strapWakeCatchUpRunning
            }
        }

        var workoutRunning: Bool {
            if workoutInProgressPersisted { return true }
            switch choice {
            case .ringConn: return ringWorkoutHolding
            case .helioStrap: return strapWorkoutHoldsLink
            }
        }

        @MainActor static func current() -> Activity {
            var activity = Activity(choice: ActiveDeviceChoiceStore.persisted())
            activity.workoutInProgressPersisted = WorkoutSessionManager.isWorkoutInProgressPersisted
            switch activity.choice {
            case .ringConn:
                let session = RingScanner.shared.session
                activity.ringSyncing = session?.syncing == true
                activity.ringWorkoutHolding = session?.workoutHolding == true
            case .helioStrap:
                let connection = HelioConnection.shared
                activity.strapSyncing = connection.session?.syncing == true
                activity.strapBackgroundRuns = connection.activeBackgroundRuns
                activity.strapWakeCatchUpRunning = HelioWakeCoordinator.shared.isRunning
                activity.strapWorkoutHoldsLink = StrapWorkoutRecorder.holdsStrapLink
            }
            return activity
        }
    }

    /// The app's reset.
    static var live: SyncStateReset {
        SyncStateReset(
            defaults: .standard,
            syncRunning: { Activity.current().syncRunning },
            workoutRunning: { Activity.current().workoutRunning },
            clearStrapBusyLatch: {
                guard ActiveDeviceChoiceStore.persisted() == .helioStrap else { return }
                HelioConnection.shared.clearBusyLatch()
            },
            note: { ObservabilityStore().recordMetricEvent(source: "troubleshooting", detail: $0) })
    }
}
