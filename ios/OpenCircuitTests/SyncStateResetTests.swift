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
    ]

    private func reset(syncing: Bool = false, workout: Bool = false,
                       latchCleared: @escaping () -> Void = {}) -> SyncStateReset {
        SyncStateReset(defaults: defaults, syncRunning: { syncing }, workoutRunning: { workout },
                       clearStrapBusyLatch: latchCleared)
    }

    private func fill() {
        for (index, key) in (Self.keptKeys + SyncStateReset.clearedKeys).enumerated() {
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
        for key in SyncStateReset.clearedKeys { expected.removeValue(forKey: key) }
        var latch = 0

        XCTAssertEqual(reset(latchCleared: { latch += 1 }).run(), .done)

        XCTAssertEqual(contents, expected, "only the cleared keys go; every other key keeps its value")
        for key in SyncStateReset.clearedKeys { XCTAssertNil(defaults.object(forKey: key), key) }
        XCTAssertEqual(latch, 1, "the strap's busy latch is cleared once")
    }

    func testTheClearListIsExactlyTheInventorysClearSide() {
        XCTAssertEqual(SyncStateReset.clearedKeys, [
            "helio.lastCompletedSync.v1", "helio.lastBackgroundRunStart.v1",
            "bg.processing.pendingAim.v1", "bg.processing.pendingAimBuild.v1",
        ])
        XCTAssertTrue(Set(SyncStateReset.clearedKeys).isDisjoint(with: Self.keptKeys))
        for key in SyncStateReset.clearedKeys {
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

    func testAfterTheResetTheProcessingRequestIsSubmittedAgain() {
        let recording = ResetRecordingScheduler()
        let now = Date(timeIntervalSince1970: 3_000_000)
        let scheduler = BackgroundRefreshScheduler(scheduler: recording, now: { now }, window: { _ in nil },
                                                   pendingDefaults: defaults)
        XCTAssertTrue(scheduler.scheduleProcessing())
        XCTAssertTrue(scheduler.scheduleProcessing())
        XCTAssertEqual(recording.submitCount, 1, "a request the app believes pending is kept")

        XCTAssertEqual(reset().run(), .done)

        XCTAssertTrue(scheduler.scheduleProcessing())
        XCTAssertEqual(recording.submitCount, 2, "after the reset it is submitted again")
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

    func register(forTaskWithIdentifier identifier: String, using queue: DispatchQueue?,
                  launchHandler: @escaping (BGTask) -> Void) -> Bool { true }
    func cancel(taskRequestWithIdentifier identifier: String) {}
    func submit(_ taskRequest: BGTaskRequest) throws { submitCount += 1 }
}
