import XCTest
@testable import OpenCircuitKit

/// Decision 132c: why Start can't start, in one line, and nothing blocks a ready device.
final class WorkoutRunStartTests: XCTestCase {
    private func context(recording: Bool = false, recovery: Bool = false, ready: Bool = true, noKey: Bool = false,
                         syncing: Bool = false, gate: Bool = true) -> WorkoutRunStart.Context {
        .init(recording: recording, recoveryWaiting: recovery, deviceReady: ready, strapWithoutKey: noKey,
              syncing: syncing, shortcutGateOpen: gate)
    }

    func testEachReason() {
        XCTAssertNil(WorkoutRunStart.block(context()))
        XCTAssertEqual(WorkoutRunStart.block(context(recording: true)), .workoutRunning)
        XCTAssertEqual(WorkoutRunStart.block(context(recovery: true)), .interruptedWorkoutWaiting)
        XCTAssertEqual(WorkoutRunStart.block(context(ready: false)), .noDevice)
        XCTAssertEqual(WorkoutRunStart.block(context(noKey: true)), .strapNeedsKey)
        XCTAssertEqual(WorkoutRunStart.block(context(syncing: true)), .syncing)
        XCTAssertEqual(WorkoutRunStart.block(context(gate: false)), .workoutRunning, "a recorder still saving")
    }

    /// Whatever else is true, a closed shortcut gate never lets Start through.
    func testNothingStartsThroughAClosedGate() {
        for bits in 0..<64 {
            let c = context(recording: bits & 1 != 0, recovery: bits & 2 != 0, ready: bits & 4 != 0,
                            noKey: bits & 8 != 0, syncing: bits & 16 != 0, gate: bits & 32 != 0)
            let block = WorkoutRunStart.block(c)
            if !c.shortcutGateOpen || c.recording || c.recoveryWaiting || !c.deviceReady || c.strapWithoutKey || c.syncing {
                XCTAssertNotNil(block, "\(c)")
            } else {
                XCTAssertNil(block)
            }
        }
    }

    func testTheOrderPutsWhatMattersFirst() {
        XCTAssertEqual(WorkoutRunStart.block(context(recording: true, recovery: true, ready: false, syncing: true)), .workoutRunning)
        XCTAssertEqual(WorkoutRunStart.block(context(recovery: true, ready: false)), .interruptedWorkoutWaiting)
        XCTAssertEqual(WorkoutRunStart.block(context(ready: false, syncing: true)), .noDevice)
    }
}
