import Foundation

/// Decision 119b (#467): Reset sync state. Clears ONLY temporary state that a fresh install would not
/// have either, that is not data, and that only decides WHEN a sync runs, never WHAT it fetches or
/// writes. Blocked while a sync or a workout runs.
///
/// What it clears (the inventory is in the PR and `reports/sync-reset.md`):
/// - the strap's busy latch (`HelioConnection.clearBusyLatch`, in memory), with the strap chosen;
/// - `helio.lastCompletedSync.v1` and `helio.lastBackgroundRunStart.v1` (`HelioWakeState`): the strap
///   wake rules' cooldown and catch-up stamps, and the foreground activation throttle's;
/// - `bg.processing.pendingAim.v1` / `bg.processing.pendingAimBuild.v1`: the background processing
///   request the app believes is pending, so the next `scheduleProcessing` submits one again.
///
/// It NEVER touches ingest cursors or `hk:` watermarks (store rows: this type has no store), the
/// ownership log, own-record / own-window lists, sleep-to-Health ledgers and re-offer state, alert
/// ledgers, the workout markers, stored samples or settings. `SyncStateResetTests` pins both lists.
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

    /// The persisted keys the reset removes. Nothing else in UserDefaults is written.
    static let clearedKeys: [String] = [
        HelioWakeState.lastCompletedSyncKey,
        HelioWakeState.lastBackgroundRunStartKey,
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
        let present = Self.clearedKeys.filter { defaults.object(forKey: $0) != nil }
        for key in Self.clearedKeys { defaults.removeObject(forKey: key) }
        note("sync state reset: cleared=\(present.joined(separator: ","))")
        return .done
    }
}

extension SyncStateReset {
    /// The app's reset. Only the chosen device's driver is asked (decision 1: with the strap chosen the
    /// ring's scanner is never constructed, and with the ring chosen the strap's connection isn't).
    static var live: SyncStateReset {
        SyncStateReset(
            defaults: .standard,
            syncRunning: {
                switch ActiveDeviceChoiceStore.persisted() {
                case .ringConn:
                    return RingScanner.shared.session?.syncing == true
                case .helioStrap:
                    let connection = HelioConnection.shared
                    return connection.session?.syncing == true || connection.activeBackgroundRuns > 0
                        || HelioWakeCoordinator.shared.isRunning
                }
            },
            workoutRunning: {
                if WorkoutSessionManager.isWorkoutInProgressPersisted { return true }
                switch ActiveDeviceChoiceStore.persisted() {
                case .ringConn: return RingScanner.shared.session?.workoutHolding == true
                case .helioStrap: return StrapWorkoutRecorder.holdsStrapLink
                }
            },
            clearStrapBusyLatch: {
                guard ActiveDeviceChoiceStore.persisted() == .helioStrap else { return }
                HelioConnection.shared.clearBusyLatch()
            },
            note: { ObservabilityStore().recordMetricEvent(source: "troubleshooting", detail: $0) })
    }
}
