import BackgroundTasks
import XCTest
@testable import OpenCircuit

// Decision 119b (#467): Reset sync state clears only temporary state that gates WHEN a sync runs, and
// is blocked while a sync or a workout runs. Every key value here is synthetic.

@MainActor
final class SyncStateResetTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suiteName = "SyncStateResetTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    /// The KEEP side of the 119b inventory that lives in UserDefaults: cursors and `hk.` day watermarks,
    /// the ownership log, own-record / own-window lists, sleep-to-Health ledgers and re-offer state,
    /// alert ledgers, the workout markers, and the gates the inventory keeps (with their reasons in the
    /// report). Store rows (`hk:` watermarks, ingest and `zepp.fetch.` cursors) are out of the reset's
    /// reach altogether: it has no store (`testTheResetHasNoWayIntoTheStoreTheKeychainOrTheOwnershipLog`).
    static let keptKeys: [String] = [
        // Ownership and device choice (decision 28).
        DeviceOwnershipStore.key, ActiveDeviceChoiceStore.key, HelioConnection.savedPeripheralKey,
        "com.opencircuit.ring.peripheralIDs", "com.opencircuit.ring.activePeripheralID",
        // Health-writer day watermarks.
        "hk.restingHR.lastDay", "hk.basalEnergy.nextHour", "hk.activeEnergy.day", "hk.activeEnergy.writtenKcal",
        "hk.exerciseTime.day", "hk.workoutActiveKcal.day", "hk.workoutCreditedSpans.spans",
        // Ring per-device cursors and archive.
        "steps.lastRawValue.R1", "sleep.unpersistedEpochCounters.R1", "sleep.archiveHeadAt.R1",
        "sleep.epochArchive.R1", "sleep.backlogPending.R1",
        // Sleep-to-Health ledgers and re-offer state.
        "sleep.mirror.night.1789862400", "sleep.edit.hkuuids.1789862400", "sleep.edit.pending-reconcile.v2",
        "nap.prunedHealthSpans.v1", "sleep.strap.declined.night.1789862400", "helio.sleepReheal.v1.zeppos:S1",
        "repair.strapStepFF.pendingHealth.v1",
        // Own-record / own-window lists and workout markers.
        "workout.ownWindows.v1", "workout.deletedTombstones.v1", "strapWorkout.inHealthThroughWorkout.v1.zeppos:S1",
        "strapWorkouts.detected.v1", "strapWorkout.workoutModeMarker.v1", "strapWorkout.orphanStopOwed.v1",
        WorkoutSessionManager.workoutInProgressKey, WorkoutSessionManager.sessionSnapshotKey,
        "ring.activityEvents.v2",
        // Alert ledgers.
        "alerts.health.lastFired", "alerts.health.lastNight", "alerts.health.liveWatermark", "morning.lastNotifiedNight",
        // Gates the inventory keeps (the report says why).
        "sleep.lastHistoryDrainAt.R1", "drainGate.lieInWalkAt", "drainGate.morningOpenAt", "ring.activityDrainRetry.v2",
        "helio.nightRefreshAt.v1", "helio.sleepFocusEndedAt.v1", "helio.sleepFocusEndedAt.source.v1",
        "helio.sleepFocusSeenActiveAt.v1", "helio.keyRejected.v1", "helio.findStopOwed.v1",
        // Settings.
        "helio.healthDeliveryWake.enabled.v1", "keepalive.batterySaver", "onboarding.completed.v2",
        // Decision 119g(2): the keys round b added to the KEEP table (reasons in the report).
        "pointerQuiet.holds.v1", "pointerQuiet.lastSleepWindowIn.v1", "sleep.pendingCoarseSegments.R1",
        "sleep.pendingStagedSegments.R1", "sleep.hrvPoolingVerdict.R1", "sleep.unmovedCompletedDrainsWithEndSignal.R1",
        "ring.clockOffset.R1", "helio.breadcrumbBudget.v1", "helio.healthDeliveryWake.deliveryOn.v1",
        "helio.sleepFocusEndedAt.logged.v1", "helio.sleepFocusReadShape.v1", "strapWorkout.stepStreamOn.v1",
        "strapWorkout.stepStreamOffOwed.v1", "battery.inferredCharging", "localHistoryResetAt", "localHistoryWasReset",
        "hk.workoutCredits.revision", "obs.lastSuccessfulSync", "obs.bgLastRun", "reminder.lastRingDataAt",
        "diagnostics.captureHistoryFrames", "autoMeasure.enabled", "liveHeartRate.onOpen.v1.helioStrap",
        // Decision 131m: the workout builder's remembered gear and minutes (settings the person made;
        // the saved workouts are a file, out of the reset's reach). Decision 132o: so is the set log
        // (`WorkoutSetLogs.json`), and it adds no key here.
        "workoutBuilder.gear.v1", "workoutBuilder.minutes.v1",
    ]

    private func reset(syncing: Bool = false, workout: Bool = false, now: Date = Date(timeIntervalSince1970: 3_000_000),
                       latchCleared: @escaping () -> Void = {}) -> SyncStateReset {
        SyncStateReset(defaults: defaults, syncRunning: { syncing }, workoutRunning: { workout },
                       clearStrapBusyLatch: latchCleared, now: { now })
    }

    private func fill() {
        for (index, key) in (Self.keptKeys + SyncStateReset.clearedKeys + SyncStateReset.staleOnlyKeys).enumerated() {
            defaults.set("synthetic-\(index)", forKey: key)
        }
    }

    private var contents: [String: String] {
        (defaults.persistentDomain(forName: suiteName) ?? [:]).mapValues { "\($0)" }
    }

    // MARK: What it clears, and nothing else

    func testClearsTheGatesAndLeavesEveryOtherKeyAsItWas() {
        fill()
        var expected = contents
        // A non-date aim is no pending request at all (`scheduleProcessing` reads it as none): stale.
        for key in SyncStateReset.clearedKeys + SyncStateReset.staleOnlyKeys { expected.removeValue(forKey: key) }
        var latch = 0

        XCTAssertEqual(reset(latchCleared: { latch += 1 }).run(), .done)

        XCTAssertEqual(contents, expected, "only the cleared keys go; every other key keeps its value")
        for key in SyncStateReset.clearedKeys { XCTAssertNil(defaults.object(forKey: key), key) }
        XCTAssertEqual(latch, 1, "the strap's busy latch is cleared once")
    }

    func testTheClearListIsExactlyTheInventorysClearSide() {
        XCTAssertEqual(SyncStateReset.clearedKeys, ["helio.lastCompletedSync.v1", "helio.lastBackgroundRunStart.v1"])
        XCTAssertEqual(SyncStateReset.staleOnlyKeys, ["bg.processing.pendingAim.v1", "bg.processing.pendingAimBuild.v1"])
        let all = SyncStateReset.clearedKeys + SyncStateReset.staleOnlyKeys
        XCTAssertTrue(Set(all).isDisjoint(with: Self.keptKeys))
        for key in all {
            for kept in ["hk", "zepp.", "device.", "sleep.", "nap.", "workout.", "strapWorkout", "alerts.", "steps."] {
                XCTAssertFalse(key.hasPrefix(kept), "\(key) looks like a cursor, ledger or marker")
            }
        }
    }

    func testAnEmptyDomainStaysEmpty() {
        XCTAssertEqual(reset().run(), .done)
        XCTAssertEqual(contents, [:], "a reset writes nothing a fresh install wouldn't have")
    }

    // MARK: Blocked while a sync or a workout runs

    func testBlockedWhileASyncRuns() {
        fill()
        let before = contents
        var latch = 0
        XCTAssertEqual(reset(syncing: true, latchCleared: { latch += 1 }).run(), .blocked(.syncing))
        XCTAssertEqual(contents, before)
        XCTAssertEqual(latch, 0)
    }

    func testBlockedWhileAWorkoutRuns() {
        fill()
        let before = contents
        var latch = 0
        XCTAssertEqual(reset(workout: true, latchCleared: { latch += 1 }).run(), .blocked(.workout))
        XCTAssertEqual(reset(syncing: true, workout: true).run(), .blocked(.workout))
        XCTAssertEqual(contents, before)
        XCTAssertEqual(latch, 0)
    }

    func testTheMessagesNameTheBlocker() throws {
        try XCTSkipUnless(Locale.preferredLanguages.first?.hasPrefix("en") ?? true)
        XCTAssertTrue(TroubleshootingSection.message(for: .blocked(.syncing)).contains("sync"))
        XCTAssertTrue(TroubleshootingSection.message(for: .blocked(.workout)).contains("workout"))
        XCTAssertNotEqual(TroubleshootingSection.message(for: .done), TroubleshootingSection.message(for: .blocked(.syncing)))
    }

    // MARK: What clearing changes: only WHEN

    func testAfterTheResetTheStrapWakeIsNoLongerHeldByTheCooldown() {
        let now = Date(timeIntervalSince1970: 1_789_862_400)
        let state = HelioWakeState(defaults)
        state.lastBackgroundRunStart = now.addingTimeInterval(-60)
        state.lastCompletedSync = now.addingTimeInterval(-60)
        func action() -> HelioWakePolicy.Action {
            HelioWakePolicy.action(for: .reconnect, strapChosen: true, appIsActive: false, runActive: false,
                                   lastCompletedSync: state.lastCompletedSync,
                                   lastBackgroundRunStart: state.lastBackgroundRunStart, now: now)
        }
        guard case .skip = action() else { return XCTFail("held before the reset") }

        XCTAssertEqual(reset().run(), .done)

        XCTAssertEqual(action(), .catchUp)
    }

    /// Decision 119g(1), the review's postponement probe: a request about to come due must not be
    /// moved an hour later by the reset (the next `scheduleProcessing` used to resubmit it).
    func testTheResetNeverPostponesAPendingProcessingRequest() throws {
        let recording = ResetRecordingScheduler()
        var now = Date(timeIntervalSince1970: 3_000_000)
        let scheduler = BackgroundRefreshScheduler(scheduler: recording, now: { now }, window: { _ in nil },
                                                   pendingDefaults: defaults)
        XCTAssertTrue(scheduler.scheduleProcessing())
        let firstAim = try XCTUnwrap(recording.lastAim)
        now = now.addingTimeInterval(55 * 60)   // five minutes before it comes due
        XCTAssertTrue(scheduler.scheduleProcessing())
        XCTAssertEqual(recording.submitCount, 1)

        XCTAssertEqual(reset(now: now).run(), .done)
        XCTAssertTrue(scheduler.scheduleProcessing())   // e.g. the app leaving the front

        XCTAssertEqual(recording.submitCount, 1, "the pending request is kept, not resubmitted")
        XCTAssertEqual(recording.lastAim, firstAim, "the reset never moves it later")
    }

    func testAStaleProcessingAimIsClearedAndAFutureOneKept() {
        let now = Date(timeIntervalSince1970: 3_000_000)
        defaults.set(now.addingTimeInterval(60), forKey: BackgroundRefreshScheduler.pendingProcessingAimKey)
        defaults.set("build", forKey: BackgroundRefreshScheduler.pendingProcessingBuildKey)
        XCTAssertEqual(reset(now: now).run(), .done)
        XCTAssertEqual(defaults.object(forKey: BackgroundRefreshScheduler.pendingProcessingAimKey) as? Date, now.addingTimeInterval(60))
        XCTAssertEqual(defaults.string(forKey: BackgroundRefreshScheduler.pendingProcessingBuildKey), "build")

        defaults.set(now, forKey: BackgroundRefreshScheduler.pendingProcessingAimKey)   // at now: passed
        XCTAssertEqual(reset(now: now).run(), .done)
        XCTAssertNil(defaults.object(forKey: BackgroundRefreshScheduler.pendingProcessingAimKey))
        XCTAssertNil(defaults.object(forKey: BackgroundRefreshScheduler.pendingProcessingBuildKey))
    }

    // MARK: The live blocker wiring (decision 119g(3))

    func testABackgroundRunOrAWakeCatchUpBlocksTheResetWithTheStrapChosen() {
        XCTAssertFalse(SyncStateReset.Activity(choice: .helioStrap).syncRunning)
        XCTAssertTrue(SyncStateReset.Activity(choice: .helioStrap, strapSyncing: true).syncRunning)
        XCTAssertTrue(SyncStateReset.Activity(choice: .helioStrap, strapBackgroundRuns: 1).syncRunning)
        XCTAssertTrue(SyncStateReset.Activity(choice: .helioStrap, strapWakeCatchUpRunning: true).syncRunning)
        XCTAssertTrue(SyncStateReset.Activity(choice: .ringConn, ringSyncing: true).syncRunning)
    }

    func testThePersistedWorkoutFlagBlocksTheResetForEitherDevice() {
        for choice in ActiveDeviceChoice.allCases {
            XCTAssertFalse(SyncStateReset.Activity(choice: choice).workoutRunning)
            XCTAssertTrue(SyncStateReset.Activity(choice: choice, workoutInProgressPersisted: true).workoutRunning)
        }
        XCTAssertTrue(SyncStateReset.Activity(choice: .ringConn, ringWorkoutHolding: true).workoutRunning)
        XCTAssertTrue(SyncStateReset.Activity(choice: .helioStrap, strapWorkoutHoldsLink: true).workoutRunning)
    }

    /// Drives the REAL state `.live` reads (the chosen device, the strap connection's run count, the
    /// persisted workout flag) and puts every value back.
    func testTheLiveResetIsBlockedByARealBackgroundRunAndARealWorkoutFlag() {
        let standard = UserDefaults.standard
        let savedChoice = standard.object(forKey: ActiveDeviceChoiceStore.key)
        let savedWorkout = standard.object(forKey: WorkoutSessionManager.workoutInProgressKey)
        let connection = HelioConnection.shared
        let savedRuns = connection.activeBackgroundRuns
        defer {
            connection.activeBackgroundRuns = savedRuns
            if let savedChoice { standard.set(savedChoice, forKey: ActiveDeviceChoiceStore.key) } else { standard.removeObject(forKey: ActiveDeviceChoiceStore.key) }
            if let savedWorkout { standard.set(savedWorkout, forKey: WorkoutSessionManager.workoutInProgressKey) } else { standard.removeObject(forKey: WorkoutSessionManager.workoutInProgressKey) }
        }
        standard.set(ActiveDeviceChoice.helioStrap.rawValue, forKey: ActiveDeviceChoiceStore.key)
        standard.set(false, forKey: WorkoutSessionManager.workoutInProgressKey)
        connection.activeBackgroundRuns = 0
        XCTAssertEqual(SyncStateReset.Activity.current().strapBackgroundRuns, 0)

        connection.activeBackgroundRuns = 1
        XCTAssertEqual(SyncStateReset.Activity.current().strapBackgroundRuns, 1)
        XCTAssertEqual(SyncStateReset.live.blocker(), .syncing)

        connection.activeBackgroundRuns = 0
        standard.set(true, forKey: WorkoutSessionManager.workoutInProgressKey)
        XCTAssertTrue(SyncStateReset.Activity.current().workoutInProgressPersisted)
        XCTAssertEqual(SyncStateReset.live.blocker(), .workout)
    }

    /// The wake coordinator's `isRunning` can't be set from outside, so its read is pinned in the source.
    func testTheLiveActivityReadsTheWakeCoordinatorAndTheRunCount() throws {
        let code = try troubleshootingCode("SyncStateReset.swift")
        XCTAssertTrue(code.contains("activity.strapWakeCatchUpRunning = HelioWakeCoordinator.shared.isRunning"))
        XCTAssertTrue(code.contains("activity.strapBackgroundRuns = connection.activeBackgroundRuns"))
        XCTAssertTrue(code.contains("activity.workoutInProgressPersisted = WorkoutSessionManager.isWorkoutInProgressPersisted"))
        XCTAssertTrue(code.contains("syncRunning: { Activity.current().syncRunning }"))
        XCTAssertTrue(code.contains("workoutRunning: { Activity.current().workoutRunning }"))
    }

    // MARK: The footnote, per device (decision 119g(1)) and the result line (119g(4))

    func testTheFootnoteSaysWhatTheResetDoesForTheChosenDevice() throws {
        try XCTSkipUnless(Locale.preferredLanguages.first?.hasPrefix("en") ?? true)
        let strap = TroubleshootingSection.footnote(for: .helioStrap)
        let ring = TroubleshootingSection.footnote(for: .ringConn)
        XCTAssertNotEqual(strap, ring)
        XCTAssertTrue(strap.contains("busy") && strap.contains("timers"), "the strap's names what it clears")
        XCTAssertTrue(ring.contains("mainly for the strap"), "the ring's says plainly it does little there")
        for text in [strap, ring] {
            XCTAssertFalse(text.contains("clears the waits"))
            XCTAssertTrue(text.contains("Apple Health stay as they are"))
        }
    }

    func testTheResultLineIsAnnouncedAndClearedWhenTheScreenGoes() throws {
        let code = try troubleshootingCode("TroubleshootingSection.swift")
        XCTAssertTrue(code.contains("UIAccessibility.post(notification: .announcement, argument: Self.message(for: result))"))
        XCTAssertTrue(code.contains(".onDisappear { outcome = nil }"))
    }

    private func troubleshootingCode(_ name: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../OpenCircuit/Troubleshooting/\(name)").standardized
        return try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
    }

    // MARK: Source scan: no path into data

    func testTheResetHasNoWayIntoTheStoreTheKeychainOrTheOwnershipLog() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../OpenCircuit/Troubleshooting").standardized
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertFalse(files.isEmpty)
        for file in files {
            let code = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
            for forbidden in ["LocalStore", "ModelContext", "ModelContainer", "StoredCursor", "sharedContainer",
                              "DeviceOwnership", "ownershipLog", "\"hk", "zepp.", "SecItem", "HelioKeyStore",
                              "removePersistentDomain", "HKHealthStore", "HealthKitWriter", "OwnWorkoutWindows",
                              "WorkoutTombstones", "clearWorkoutInProgressFlag", "setWorkoutInProgressPersisted",
                              "UserDefaults.standard.remove", ".standard.set"] {
                XCTAssertFalse(code.contains(forbidden), "\(file.lastPathComponent) mentions \(forbidden)")
            }
        }
    }
}

private final class ResetRecordingScheduler: BGTaskScheduling {
    private(set) var submitCount = 0
    private(set) var lastAim: Date?

    func register(forTaskWithIdentifier identifier: String, using queue: DispatchQueue?,
                  launchHandler: @escaping (BGTask) -> Void) -> Bool { true }
    func cancel(taskRequestWithIdentifier identifier: String) {}
    func submit(_ taskRequest: BGTaskRequest) throws { submitCount += 1; lastAim = taskRequest.earliestBeginDate }
}
