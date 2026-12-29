import XCTest
import OpenCircuitKit
@testable import OpenCircuit

/// The call sites of the ring's background workout sync. The rules are `SportDrainPolicyTests` and
/// `AutomaticWorkoutSettledTests` in the Kit; `RingSession` needs a CoreBluetooth peripheral, so its
/// wiring is read from the source, comments stripped, like the drain's other tripwires.
final class RingWorkoutBackgroundSyncTests: XCTestCase {

    private static func source(_ file: String = "BLE/RingSession.swift") throws -> String {
        PointerWalkTripwire.stripComments(
            try String(contentsOf: PointerWalkTripwire.appRoot.appendingPathComponent(file), encoding: .utf8))
    }

    private static func body(_ function: String) throws -> String {
        try XCTUnwrap(PointerWalkTripwire.body(of: function, in: try source()), function)
    }

    private static func count(_ needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    private func assertOrder(_ needles: [String], in text: String, line: UInt = #line) throws {
        var from = text.startIndex
        for needle in needles {
            let found = try XCTUnwrap(text.range(of: needle, range: from..<text.endIndex),
                                      "missing or out of order: \(needle)", line: line)
            from = found.upperBound
        }
    }

    /// The commit and the Health write come first, so a slow workout channel can't delay a night.
    func testTheWorkoutPassStartsAfterTheCommitAndTheHealthWrite() throws {
        let drain = try Self.body("performHistoryDrain")
        try assertOrder(["for step in plan where mayOpen {",
                         "backlog.finish()",
                         "await retryAllDayForActivitySession(",
                         "if automaticWorkoutDetectionEnabled, !allDayOnly { noteSportChannel(drainTraces) }",
                         "finalizeSync()",
                         "if inBackground { await deliverBackgroundResults(trigger: wakeTrigger) }",
                         "endDrainAssertion()",
                         "if wakeTrigger != nil { startWorkoutPassIfOwed(afterDrain: true) }"], in: drain)
        XCTAssertEqual(Self.count("startWorkoutPassIfOwed(", in: drain), 1)
        XCTAssertEqual(Self.count("startWorkoutPassIfOwed(", in: try Self.source()), 3,
                       "declared once, called after a wake's drain and on a later wake")
    }

    func testAWakeThatDrainsNothingRetriesTheOwedChannel() throws {
        try assertOrder(["await self.refreshNightWindowIfNeeded()",
                         "if !self.evaluatePeriodicDrain(trigger: trigger) { self.startWorkoutPassIfOwed(afterDrain: false) }"],
                        in: try Self.body("maybeDrainOnBackgroundWake"))
    }

    func testAPassAsksEveryGateBeforeItTakesTheRing() throws {
        let start = try Self.body("startWorkoutPassIfOwed")
        try assertOrder(["guard automaticWorkoutDetectionEnabled, sportLedger.wantsPass(afterDrain: afterDrain, now: Date()),",
                         "workoutPassTask == nil, syncTask == nil, probeTask == nil,",
                         "ready, !syncing, !monitoring, !livePreparing, !workoutHolding, !calibrationCapturing,",
                         "!holdsAutomaticPointerWalk(.keepalive) else { return }",
                         "beginWorkoutPassAssertion()",
                         "guard SportDrainPolicy.mayOpenInBackground(secondsRemaining: left,",
                         "sleepBacklogPending: epochArchiveStore.backlogPending != nil) else {",
                         "endWorkoutPassAssertion()",
                         "return",
                         "sportLedger.notePassStarted(now: Date())",
                         "syncTask = task"], in: start)
        XCTAssertFalse(start.contains("write("))
    }

    /// The pass is not a sync: it opens the sport channel only, and commits, stamps and flushes nothing.
    func testAPassOpensTheSportChannelAndNothingElse() throws {
        let read = try Self.body("readSportChannel")
        XCTAssertTrue(read.contains(
            "for cmd in [Command.status0, Command.syncUpToNow(channel: HistoryDrainPlan.sportStep.channel), Command.fetch] {"))
        XCTAssertEqual(Self.count("Command.", in: read), 3)
        XCTAssertEqual(Self.count("write(", in: read), 1)
        XCTAssertTrue(read.contains("SportDrainPolicy.passExit("))
        for body in [read, try Self.body("runWorkoutPass")] {
            for banned in ["syncChannelSleep", "sleepStep", "finalizeSync", "recordDrain", "flushToHealth",
                           "syncing = ", "syncDone", "drainLastOpenedChannel", "activeDrainTrace"] {
                XCTAssertFalse(body.contains(banned), banned)
            }
        }
    }

    /// Whoever takes the ring keeps it: a pass that ends late must not release a sync's `syncTask`.
    func testARealSyncOrAWorkoutTakesTheRingFromAPass() throws {
        try assertOrder(["guard workoutPassOwnsLink, let pass = workoutPassTask else { return }",
                         "straySportStream = StraySportStream(pass: workoutPassTrace, now: Date())", "pass.cancel()",
                         "syncTask = nil"], in: try Self.body("yieldWorkoutPass"))
        let source = try Self.source()
        let sync = try XCTUnwrap(source.range(of: "private func syncHistory(request: HistoryDrainCadence.Request) {"))
        try assertOrder(["yieldWorkoutPass()", "guard syncTask == nil else { return }", "syncTask = Task {"],
                        in: String(source[sync.lowerBound...].prefix(3000)))
        try assertOrder(["yieldWorkoutPass()", "guard syncTask != nil else { return }"],
                        in: try Self.body("awaitInFlightSyncForIdle"))
        try assertOrder(["let exit = await readSportChannel()", "noteSportChannel([trace])",
                         "if syncTask == workoutPassTask { syncTask = nil }", "workoutPassTask = nil",
                         "announceSettledWorkouts()", "endWorkoutPassAssertion()"], in: try Self.body("runWorkoutPass"))
    }

    /// A drain that took the ring from a pass waits for the leftover stream before it writes anything,
    /// and none of that stream's frames count for the channel it opens (`StraySportStream`).
    func testADrainWaitsOutAStoppedPassesStreamAndNeverCountsIt() throws {
        let drain = try Self.body("performHistoryDrain")
        try assertOrder(["guard await waitOutStraySportStream() else {", "if inBackground { endDrainAssertion() }",
                         "return", "await backlog.pullBeforeOpen()", "for step in plan where mayOpen {"], in: drain)
        let wait = try Self.body("waitOutStraySportStream")
        try assertOrder(["guard straySportStream != nil else { return true }", "backlogPulling = true",
                         "!stray.isOver(now: Date()), Date() < deadline,", "!Task.isCancelled {",
                         "backlogPulling = false", "if Task.isCancelled { syncing = false; return false }"], in: wait)
        XCTAssertFalse(wait.contains("write("))
        let source = try Self.source()
        try assertOrder(["let stray = self.straySportStream?.claims(frame: bytes, channel: channel, now: Date()) ?? false",
                         "if self.syncing, self.activeDrainTrace != nil, !stray {",
                         "self.write(Command.pageAck4D)", "if self.syncing, !stray {",
                         "if self.syncing, !stray, var t = self.activeDrainTrace {",
                         "if self.syncing, !stray { self.syncDone = true }"], in: source)
        XCTAssertEqual(Self.count("self.syncDone = true", in: source), 1)
        XCTAssertTrue(try Self.body("runWorkoutPass").contains(
            "if exit == .cancelled || exit == .hardTimeout, straySportStream?.isOver(now: Date()) ?? true {"))
    }

    /// A due hourly drain doesn't wait for a workout pass.
    func testADueDrainTakesTheRingFromAPass() throws {
        XCTAssertTrue(try Self.body("evaluatePeriodicDrain").contains("syncTask == nil || workoutPassOwnsLink else { return false }"))
    }

    /// Pages arriving is not enough: the last page usually lands before the workout counts as over.
    func testTheNotificationIsAskedAgainOnEveryIdleFrame() throws {
        let source = try Self.source()
        for trigger in ["descriptor-wake", "0x11-wake"] {
            let wake = "self.maybeDrainOnBackgroundWake(trigger: \"\(trigger)\")"
            let from = try XCTUnwrap(source.range(of: wake))
            try assertOrder([wake, "self.announceSettledWorkouts()"], in: String(source[from.lowerBound...].prefix(160)))
        }
        try assertOrder(["guard automaticWorkoutDetectionEnabled,", "shouldAnnounce(",
                         "isSettled(end: $0.end, activity: activity, newRecordsAt: ledger.newRecordsAt,",
                         "emptiedAt: ledger.emptiedAt", "if !unannounced.isEmpty {",
                         "postAutomaticWorkoutNotification("], in: try Self.body("announceSettledWorkouts"))
        XCTAssertEqual(Self.count("postAutomaticWorkoutNotification(", in: source), 2,
                       "declared once, posted only through the settled gate")
        XCTAssertTrue(try Self.body("mergeHistoricalSportSamples").contains("sportLedger.noteNewRecords(now: Date())"))
    }

    /// iOS can't show the permission prompt for a background app; that must not count as "declined".
    func testABackgroundDetectionDoesNotSpendThePermissionPrompt() throws {
        try assertOrder(["case .notDetermined:",
                         "guard UIApplication.shared.applicationState == .active else { return false }",
                         "requestAuthorization("], in: try Self.body("postAutomaticWorkoutNotification"))
    }
}
