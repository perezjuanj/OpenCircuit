import XCTest
import OpenCircuitKit
@testable import OpenCircuit

/// The call sites of the ring's background workout sync. The rules are `SportDrainPolicyTests` and
/// `AutomaticWorkoutSettledTests` in the Kit; `RingSession` needs a CoreBluetooth peripheral, so its
/// wiring is read from the source, comments stripped, like the drain's other tripwires.
final class RingWorkoutBackgroundSyncTests: XCTestCase {

    private static func source(_ file: String) throws -> String {
        PointerWalkTripwire.stripComments(
            try String(contentsOf: PointerWalkTripwire.appRoot.appendingPathComponent(file), encoding: .utf8))
    }

    private static func body(_ function: String, in file: String = "BLE/RingSession.swift") throws -> String {
        try XCTUnwrap(PointerWalkTripwire.body(of: function, in: try source(file)), function)
    }

    private func assertOrder(_ needles: [String], in text: String, line: UInt = #line) throws {
        var from = text.startIndex
        for needle in needles {
            let found = try XCTUnwrap(text.range(of: needle, range: from..<text.endIndex),
                                      "missing or out of order: \(needle)", line: line)
            from = found.upperBound
        }
    }

    /// Workouts come after everything a night or the day's vitals need, and before the commit whose
    /// clock stamp the app-open throttle reads.
    func testABackgroundDrainReadsWorkoutsLastAndBeforeTheCommit() throws {
        try assertOrder(["for step in plan where mayOpen {",
                         "if inBackground, step == HistoryDrainPlan.sportStep { continue }",
                         "await backlog.drainStep(",
                         "backlog.finish()",
                         "await retryAllDayForActivitySession(",
                         "if inBackground, mayOpen, plan.contains(HistoryDrainPlan.sportStep) { await drainSportInBackground() }",
                         "noteSportDrain()",
                         "finalizeSync()",
                         "announceSettledWorkouts()"], in: try Self.body("performHistoryDrain"))
    }

    func testTheBackgroundOpenAsksThePolicyWithTheTighterDeadline() throws {
        let body = try Self.body("drainSportInBackground")
        try assertOrder(["guard !Task.isCancelled else { return }",
                         "min(UIApplication.shared.backgroundTimeRemaining,",
                         "backgroundReadDeadline?.timeIntervalSinceNow",
                         "guard SportDrainPolicy.mayOpenInBackground(secondsRemaining: remaining,",
                         "sleepBacklogPending: epochArchiveStore.backlogPending != nil) else {",
                         "return",
                         "await drainChannel(channel: HistoryDrainPlan.sportStep.channel"], in: body)
        XCTAssertEqual(body.components(separatedBy: "drainChannel(").count - 1, 1)
        for banned in ["syncChannelSleep", "sleepStep", "write(", "backlogAsk("] {
            XCTAssertFalse(body.contains(banned), banned)
        }
        let capture = try Self.body("captureForBackground", in: "BLE/RingScanner.swift")
        try assertOrder(["session?.backgroundReadDeadline = nil", "endBackgroundReadRearming()",
                         "session.backgroundReadDeadline = deadline", "session.syncHistory(manual: false)"], in: capture)
    }

    func testADrainRecordsWhetherItEmptiedTheWorkoutChannel() throws {
        let body = try Self.body("noteSportDrain")
        try assertOrder(["guard automaticWorkoutDetectionEnabled else { return }",
                         "SportDrainPolicy.completed(drainTraces)", "sportOwed = !done",
                         "if done { lastSportDrainAt = Date() }"], in: body)
        let source = try Self.source("BLE/RingSession.swift")
        XCTAssertEqual(source.components(separatedBy: "sportOwed = ").count - 1, 1)
        XCTAssertEqual(source.components(separatedBy: "lastSportDrainAt = ").count - 1, 1)
    }

    /// Pages arriving is not enough: the last page usually lands before the workout counts as over.
    func testTheNotificationIsAskedAgainOnEveryIdleFrame() throws {
        let source = try Self.source("BLE/RingSession.swift")
        for trigger in ["descriptor-wake", "0x11-wake"] {
            try assertOrder(["self.maybeDrainOnBackgroundWake(trigger: \"\(trigger)\")",
                             "self.announceSettledWorkouts()"],
                            in: try XCTUnwrap(source.range(of: "self.maybeDrainOnBackgroundWake(trigger: \"\(trigger)\")")
                                .map { String(source[$0.lowerBound...].prefix(160)) }))
        }
        XCTAssertTrue(try Self.body("mergeHistoricalSportSamples").contains("announceSettledWorkouts()"))
        let announce = try Self.body("announceSettledWorkouts")
        try assertOrder(["shouldAnnounce(", "isSettled(end: $0.end, activity: activity,", "lastSportDrainAt: drainedAt",
                         "if !unannounced.isEmpty {", "postAutomaticWorkoutNotification("], in: announce)
        XCTAssertEqual(source.components(separatedBy: "postAutomaticWorkoutNotification(").count - 1, 2,
                       "declared once, posted only through the settled gate")
    }

    /// iOS can't show the permission prompt for a background app; that must not count as "declined".
    func testABackgroundDetectionDoesNotSpendThePermissionPrompt() throws {
        try assertOrder(["case .notDetermined:",
                         "guard UIApplication.shared.applicationState == .active else { return false }",
                         "requestAuthorization("], in: try Self.body("postAutomaticWorkoutNotification"))
    }
}
