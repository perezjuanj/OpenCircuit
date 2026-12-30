import XCTest
@testable import OpenCircuitKit

/// After the first review of the run (decision 132q): the time a set carries, a clock set backwards,
/// each-side holds, and a set log that recovers from a failed write.
final class WorkoutRunReviewFixTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }
    private let kg20 = WorkoutWeight(kg: 20, unit: .kg)
    private let kg22 = WorkoutWeight(kg: 22.5, unit: .kg)

    private func item(_ id: String, sets: Int = 3, reps: Int? = 10, hold: Int? = nil, rest: Int = 90,
                      weight: WorkoutWeight? = nil) -> WorkoutItem {
        WorkoutItem(exerciseId: id, savedName: id, sets: sets, reps: hold == nil ? reps : nil, holdSeconds: hold,
                    restSeconds: rest, weight: weight)
    }

    private func run(_ items: [WorkoutItem], perSide: Set<String> = []) -> WorkoutRun {
        WorkoutRun(rows: items.map { .init(item: $0, name: $0.savedName, perSide: perSide.contains($0.exerciseId)) })
    }

    // MARK: 132q-3: a logged set carries the real time of the tap, also during a pause

    func testASetLoggedWhilePausedKeepsTheTimeOfItsTap() {
        var r = run([item("a", rest: 0)])
        r.pause(at: at(0))
        r.logSet(at: at(300))
        r.logSet(at: at(600))
        XCTAssertEqual(r.logged.map(\.at), [at(300), at(600)])
    }

    func testAHoldFinishedWhilePausedKeepsTheTimeOfItsTapAndTheSecondsHeld() {
        var r = run([item("p", sets: 2, hold: 30, rest: 60)])
        r.startHold(at: at(0))
        r.pause(at: at(10))
        r.finishHold(at: at(200))
        XCTAssertEqual(r.logged.first?.at, at(200))
        XCTAssertEqual(r.logged.first?.seconds, 10, "the seconds held stop at the pause")
        r.resume(at: at(260))
        XCTAssertEqual(r.restRemaining(at: at(260)), 60, "the rest waited for the pause to end")
    }

    func testTheRestStillStartsFromThePauseWhenASetIsLoggedDuringIt() {
        var r = run([item("a", rest: 90)])
        r.pause(at: at(0))
        r.logSet(at: at(300))
        XCTAssertEqual(r.restRemaining(at: at(900)), 90, "frozen until resume")
        r.resume(at: at(1000))
        XCTAssertEqual(r.restRemaining(at: at(1030)), 60)
    }

    /// 132n: the saved row takes the weight of the last set TAPPED: set 1 at 20 kg and set 2 at 22.5 kg,
    /// both logged during one pause, carry 22.5 kg.
    func testAPausedPairOfSetsCarriesTheSecondOnesWeight() throws {
        var r = run([item("a", sets: 2, rest: 0)])
        let a = r.rows[0].id
        r.pause(at: at(0))
        r.setDraftWeight(kg20, for: a)
        r.logSet(at: at(30))
        r.setDraftWeight(kg22, for: a)
        r.logSet(at: at(60))
        var entry = WorkoutSetLogEntry(device: .ring, workoutStart: t0, savedWorkoutId: UUID(), savedWorkoutName: "S",
                                       planned: r.rows.map(\.item), updatedAt: t0)
        entry.record(r, at: at(60))
        let saved = SavedWorkout(name: "S", createdAt: t0, savedAt: t0, request: nil, items: r.rows.map(\.item))
        let carried = try XCTUnwrap(WorkoutSetLogs.carryWeights(entry, into: saved))
        XCTAssertEqual(carried.items[0].weight, kg22)
    }

    /// Times that tie or run backwards (a clock change) don't decide which set was last: the order
    /// tapped does.
    func testTheLastSetTappedWinsWhateverItsTime() throws {
        let row = item("a", sets: 2)
        let first = WorkoutLoggedSet(rowId: row.id, exerciseId: "a", name: "a", setNumber: 1, reps: 10, seconds: nil,
                                     weight: kg20, at: at(100))
        let second = WorkoutLoggedSet(rowId: row.id, exerciseId: "a", name: "a", setNumber: 2, reps: 10, seconds: nil,
                                      weight: kg22, at: at(40))
        let entry = WorkoutSetLogEntry(device: .ring, workoutStart: t0, savedWorkoutId: UUID(), savedWorkoutName: "S",
                                       planned: [row], sets: [first, second], updatedAt: t0)
        let saved = SavedWorkout(name: "S", createdAt: t0, savedAt: t0, request: nil, items: [row])
        XCTAssertEqual(try XCTUnwrap(WorkoutSetLogs.carryWeights(entry, into: saved)).items[0].weight, kg22)
        XCTAssertEqual(WorkoutSetLogs.lastWeights([entry])["a"], kg22, "the next run starts from the last set tapped")
        var tied = entry
        tied.sets[1].at = at(100)
        XCTAssertEqual(try XCTUnwrap(WorkoutSetLogs.carryWeights(tied, into: saved)).items[0].weight, kg22)
        XCTAssertEqual(WorkoutSetLogs.lastWeights([tied])["a"], kg22)
    }
}
