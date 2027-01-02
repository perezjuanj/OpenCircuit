import XCTest
@testable import OpenCircuitKit

/// Decision 132e to 132j: the run as a pure state machine with injected time.
final class WorkoutRunTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func item(_ id: String, sets: Int = 3, reps: Int? = 10, hold: Int? = nil, rest: Int = 90,
                      weight: WorkoutWeight? = nil) -> WorkoutItem {
        WorkoutItem(exerciseId: id, savedName: id, sets: sets, reps: hold == nil ? reps : nil, holdSeconds: hold,
                    restSeconds: rest, weight: weight)
    }

    private func run(_ items: [WorkoutItem], perSide: Set<String> = [], last: [String: WorkoutWeight] = [:]) -> WorkoutRun {
        WorkoutRun(rows: items.map { .init(item: $0, name: $0.savedName, perSide: perSide.contains($0.exerciseId)) },
                   lastWeights: last)
    }

    private func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }

    // MARK: Sets and rest (132e, 132h)

    func testASetDoneLogsWhatIsOnTheSteppersAndStartsTheRest() throws {
        var r = run([item("a", sets: 2, rest: 60), item("b", sets: 1, rest: 30)])
        let a = r.rows[0].id
        r.setDraftReps(8, for: a)
        r.setDraftWeight(WorkoutWeight(kg: 20, unit: .kg), for: a)
        XCTAssertTrue(r.logSet(at: at(10)))
        XCTAssertEqual(r.logged.last, WorkoutLoggedSet(rowId: a, exerciseId: "a", name: "a", setNumber: 1, reps: 8,
                                                       seconds: nil, weight: WorkoutWeight(kg: 20, unit: .kg), at: at(10)))
        XCTAssertEqual(r.phase, .rest(.init(endsAt: at(70), total: 60)))
        XCTAssertEqual(r.currentSetNumber, 2, "the rest says what comes next")
        XCTAssertEqual(r.restRemaining(at: at(40)), 30)
        XCTAssertEqual(r.tick(now: at(69)), [])
        XCTAssertEqual(r.tick(now: at(70)), [.restOver])
        XCTAssertEqual(r.phase, .exercise)
        r.logSet(at: at(80))
        XCTAssertEqual(r.currentRow?.item.exerciseId, "b", "the finished row's rest, then the next exercise")
        XCTAssertEqual(r.phase, .rest(.init(endsAt: at(140), total: 60)))
    }

    func testTheLastSetStartsNoRestAndNeverEndsTheWorkout() {
        var r = run([item("a", sets: 1, rest: 90)])
        r.logSet(at: at(1))
        XCTAssertEqual(r.phase, .allDone)
        XCTAssertFalse(r.logSet(at: at(2)), "never past the last set")
        XCTAssertEqual(r.doneSets, 1)
        XCTAssertEqual(r.tick(now: at(10_000)), [])
        XCTAssertEqual(r.phase, .allDone)
    }

    func testRestZeroGoesStraightOn() {
        var r = run([item("a", sets: 2, rest: 0)])
        r.logSet(at: at(1))
        XCTAssertEqual(r.phase, .exercise)
        XCTAssertEqual(r.currentSetNumber, 2)
    }

    func testMinusAndPlusFifteenAndSkipRest() {
        var r = run([item("a", sets: 3, rest: 30)])
        r.logSet(at: at(0))
        r.adjustRest(by: 15, at: at(5))
        XCTAssertEqual(r.phase, .rest(.init(endsAt: at(45), total: 45)))
        r.adjustRest(by: -15, at: at(5))
        r.adjustRest(by: -15, at: at(5))
        XCTAssertEqual(r.restRemaining(at: at(5)), 10)
        r.adjustRest(by: -15, at: at(5))
        XCTAssertEqual(r.phase, .exercise, "a rest taken down to nothing is over")
        XCTAssertEqual(r.restRemaining(at: at(5)), 0, "never negative")
        r.logSet(at: at(10))
        r.skipRest(at: at(11))
        XCTAssertEqual(r.phase, .exercise)
    }

    /// 132h: right after the app was away: the end is absolute, one tick catches up.
    func testTheRestIsRightAfterTheAppWasAway() {
        var r = run([item("a", sets: 3, rest: 90)])
        r.logSet(at: at(0))
        XCTAssertEqual(r.restRemaining(at: at(3600)), 0)
        XCTAssertEqual(r.tick(now: at(3600)), [.restOver])
    }

    // MARK: Pause (132g, 132h)

    func testAPauseFreezesTheRestAndNeverEatsIt() {
        var r = run([item("a", sets: 3, rest: 90)])
        r.logSet(at: at(0))
        r.pause(at: at(30))
        XCTAssertEqual(r.restRemaining(at: at(30)), 60)
        XCTAssertEqual(r.restRemaining(at: at(500)), 60, "frozen")
        XCTAssertEqual(r.tick(now: at(500)), [], "no rest ends while paused")
        XCTAssertNil(r.restNotificationDate, "no notification while paused")
        r.resume(at: at(500))
        XCTAssertEqual(r.restRemaining(at: at(500)), 60)
        XCTAssertEqual(r.restNotificationDate, at(560))
        XCTAssertEqual(r.tick(now: at(559)), [])
        XCTAssertEqual(r.tick(now: at(560)), [.restOver])
    }

    func testAPauseStopsAHoldAndResumingContinuesIt() {
        var r = run([item("plank", sets: 2, hold: 30, rest: 45)])
        XCTAssertTrue(r.startHold(at: at(0)))
        r.pause(at: at(10))
        XCTAssertEqual(r.holdRemaining(at: at(100)), 20)
        XCTAssertEqual(r.tick(now: at(100)), [])
        r.resume(at: at(100))
        XCTAssertEqual(r.tick(now: at(119)), [])
        let events = r.tick(now: at(120))
        XCTAssertEqual(events.count, 1)
        guard case .holdDone(let set) = events.first else { return XCTFail("\(events)") }
        XCTAssertEqual(set.seconds, 30)
        XCTAssertEqual(set.at, at(120))
        XCTAssertEqual(r.phase, .rest(.init(endsAt: at(165), total: 45)), "the rest starts when the hold ended")
    }

    // MARK: Holds (132g)

    func testAPerSideHoldCountsDownEachSideThenLogs() {
        var r = run([item("side", sets: 1, hold: 20, rest: 0)], perSide: ["side"])
        r.startHold(at: at(0))
        XCTAssertEqual(r.tick(now: at(20)), [.holdSideOver])
        guard case .hold(let hold) = r.phase else { return XCTFail() }
        XCTAssertEqual(hold.side, 2)
        XCTAssertEqual(r.holdRemaining(at: at(25)), 15)
        let events = r.tick(now: at(40))
        guard case .holdDone(let set)? = events.last else { return XCTFail("\(events)") }
        XCTAssertEqual(set.seconds, 20)
        XCTAssertEqual(r.phase, .allDone)
    }

    func testAHoldCaughtUpAfterTheAppWasAwayLogsAtItsEnd() {
        var r = run([item("side", sets: 2, hold: 20, rest: 30)], perSide: ["side"])
        r.startHold(at: at(0))
        let events = r.tick(now: at(1000))
        XCTAssertEqual(events.first, .holdSideOver)
        guard case .holdDone(let set) = events[1] else { return XCTFail("\(events)") }
        XCTAssertEqual(set.at, at(40))
        XCTAssertEqual(events.last, .restOver, "and the rest that followed it")
        XCTAssertEqual(r.phase, .exercise)
    }

    func testSetDoneEarlyLogsTheSecondsReallyHeld() {
        var r = run([item("plank", sets: 2, hold: 60, rest: 30, weight: nil)])
        r.startHold(at: at(0))
        XCTAssertTrue(r.finishHold(at: at(42.7)))
        XCTAssertEqual(r.logged.last?.seconds, 42)
        XCTAssertNil(r.logged.last?.reps)
    }

    func testARepsRowCannotStartAHold() {
        var r = run([item("a")])
        XCTAssertFalse(r.startHold(at: at(0)))
        XCTAssertFalse(r.finishHold(at: at(0)))
    }

    // MARK: Skip and jump (132j)

    func testSkipLeavesTheSetsUndoneAndTheListPicksThemUp() {
        var r = run([item("a", sets: 3), item("b", sets: 2), item("c", sets: 1)])
        let a = r.rows[0].id
        r.logSet(at: at(0))
        r.skipRest(at: at(1))
        r.skipExercise(at: at(2))
        XCTAssertEqual(r.currentRow?.item.exerciseId, "b")
        XCTAssertEqual(r.done(a), 1)
        XCTAssertTrue(r.skipped.contains(a))
        r.logSet(at: at(3)); r.skipRest(at: at(3)); r.logSet(at: at(4)); r.skipRest(at: at(4))
        r.logSet(at: at(5))
        XCTAssertEqual(r.phase, .allDone, "nothing left that isn't skipped")
        XCTAssertEqual(r.skippedSetsLeft, 2)
        XCTAssertTrue(r.jump(to: a, at: at(6)))
        XCTAssertEqual(r.phase, .exercise)
        XCTAssertEqual(r.currentSetNumber, 2)
        XCTAssertFalse(r.skipped.contains(a))
    }

    func testJumpNeverGoesToAFinishedRowAndCancelsARest() {
        var r = run([item("a", sets: 1), item("b", sets: 2)])
        let a = r.rows[0].id, b = r.rows[1].id
        r.logSet(at: at(0))
        XCTAssertFalse(r.jump(to: a, at: at(1)))
        XCTAssertTrue(r.jump(to: b, at: at(1)))
        XCTAssertEqual(r.phase, .exercise, "a jump ends the rest")
        XCTAssertFalse(r.jump(to: UUID(), at: at(1)))
    }

    // MARK: Undo (132e)

    func testUndoTakesBackTheLastSetAndRestoresTheExactEarlierState() {
        var r = run([item("a", sets: 2, rest: 60)])
        r.setDraftReps(7, for: r.rows[0].id)
        let before = r.snapshot
        r.logSet(at: at(0))
        XCTAssertEqual(r.undo(at: at(5))?.reps, 7)
        XCTAssertEqual(r.snapshot, before)
        XCTAssertNil(r.undo(at: at(6)), "nothing left to take back")
    }

    func testUndoOfAHoldSetGoesBackToBeforeStartHold() {
        var r = run([item("plank", sets: 2, hold: 30, rest: 30)])
        let before = r.snapshot
        r.startHold(at: at(0))
        r.tick(now: at(30))
        XCTAssertEqual(r.doneSets, 1)
        r.undo(at: at(31))
        XCTAssertEqual(r.snapshot, before)
    }

    func testUndoKeepsTheWorkoutsPause() {
        var r = run([item("a", sets: 3, rest: 60)])
        r.logSet(at: at(0))
        r.pause(at: at(10))
        r.undo(at: at(11))
        XCTAssertTrue(r.isPaused)
        XCTAssertEqual(r.doneSets, 0)
    }

    // MARK: Weights (132f)

    func testARowStartsFromTheLastLoggedWeightElseTheSavedOneElseNone() {
        let saved = WorkoutWeight(kg: 10, unit: .kg)
        let logged = WorkoutWeight(kg: 12.5, unit: .kg)
        let r = run([item("a", weight: saved), item("b", weight: saved), item("c")], last: ["a": logged])
        XCTAssertEqual(r.draft(r.rows[0].id).weight, logged)
        XCTAssertEqual(r.draft(r.rows[1].id).weight, saved)
        XCTAssertNil(r.draft(r.rows[2].id).weight, "Add weight, never a guess")
    }

    func testASetMayBeLoggedWithoutAWeight() {
        var r = run([item("a", weight: WorkoutWeight(kg: 10, unit: .kg))])
        r.logSet(weight: .some(nil), at: at(0))
        XCTAssertNil(r.logged.last?.weight)
    }

    func testWeightStepsAndZeroClears() {
        XCTAssertEqual(WorkoutWeightStep.up(nil, unit: .kg), WorkoutWeight(kg: 2.5, unit: .kg))
        let five = WorkoutWeightStep.up(nil, unit: .lb)
        XCTAssertEqual(five.unit, .lb)
        XCTAssertEqual(WeightUnit.lb.fromKilograms(five.kg), 5, accuracy: 1e-9)
        let thirtyFive = WorkoutWeight(kg: WeightUnit.lb.toKilograms(35), unit: .lb)
        XCTAssertEqual(WeightUnit.lb.fromKilograms(WorkoutWeightStep.up(thirtyFive, unit: .lb).kg), 40, accuracy: 1e-9)
        XCTAssertEqual(WorkoutWeightStep.down(WorkoutWeight(kg: 5, unit: .kg), unit: .kg), WorkoutWeight(kg: 2.5, unit: .kg))
        XCTAssertNil(WorkoutWeightStep.down(WorkoutWeight(kg: 2.5, unit: .kg), unit: .kg), "down to 0 clears")
        XCTAssertNil(WorkoutWeightStep.down(WorkoutWeight(kg: 1, unit: .kg), unit: .kg))
        XCTAssertNil(WorkoutWeightStep.down(nil, unit: .kg))
        let top = WorkoutWeight(kg: 500, unit: .kg)
        XCTAssertLessThanOrEqual(WorkoutWeightStep.up(top, unit: .kg).kg, 500)
    }

    // MARK: Edges

    func testOneExerciseOneSetAndAnEmptyRun() {
        var r = run([item("a", sets: 1, rest: 60)])
        XCTAssertEqual(r.totalSets, 1)
        r.logSet(at: at(0))
        XCTAssertEqual(r.phase, .allDone)
        var empty = run([])
        XCTAssertEqual(empty.phase, .allDone)
        XCTAssertFalse(empty.logSet(at: at(0)))
        empty.skipExercise(at: at(0))
        empty.tick(now: at(10))
        XCTAssertNil(empty.currentRow)
    }

    /// An id a later bank lacks is followed like any other row, by its saved name.
    func testAnExerciseMissingFromTheBankRunsByItsSavedName() {
        var r = WorkoutRun(rows: [.init(item: item("gone-123", sets: 1), name: "Old move", perSide: false)])
        r.logSet(at: at(0))
        XCTAssertEqual(r.logged.last?.name, "Old move")
        XCTAssertEqual(r.logged.last?.exerciseId, "gone-123")
    }

    // MARK: Notification date (132i)

    func testTheNotificationDateFollowsTheRest() {
        var r = run([item("a", sets: 3, rest: 60)])
        XCTAssertNil(r.restNotificationDate)
        r.logSet(at: at(0))
        XCTAssertEqual(r.restNotificationDate, at(60))
        r.adjustRest(by: 15, at: at(1))
        XCTAssertEqual(r.restNotificationDate, at(75))
        r.skipRest(at: at(2))
        XCTAssertNil(r.restNotificationDate)
        r.logSet(at: at(3))
        r.undo(at: at(4))
        XCTAssertNil(r.restNotificationDate)
    }
}

/// Random sequences of every action with random time jumps, over thousands of seeds (132 tests list).
final class WorkoutRunPropertyTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func randomRun(_ rng: inout SeededGenerator) -> WorkoutRun {
        let count = Int.random(in: 1...5, using: &rng)
        let rows: [WorkoutRun.Row] = (0..<count).map { i in
            let hold = Bool.random(using: &rng) && Int.random(in: 0...3, using: &rng) == 0
            let item = WorkoutItem(exerciseId: i == 0 && Bool.random(using: &rng) ? "missing-from-bank" : "ex-\(i)",
                                   savedName: "Row \(i)", sets: Int.random(in: 1...4, using: &rng),
                                   reps: hold ? nil : Int.random(in: 1...15, using: &rng),
                                   holdSeconds: hold ? Int.random(in: 5...40, using: &rng) : nil,
                                   restSeconds: [0, 15, 45, 90].randomElement(using: &rng)!)
            return .init(item: item, name: item.savedName, perSide: Bool.random(using: &rng))
        }
        return WorkoutRun(rows: rows)
    }

    func testRandomSequencesKeepEveryRule() {
        var checkedUndos = 0
        var checkedPauses = 0
        for seed in 0..<4000 {
            var rng = SeededGenerator(seed: UInt64(seed))
            var r = randomRun(&rng)
            var now = t0
            /// What the test saw logged, by action: a model of `logged`.
            var expected: [WorkoutLoggedSet] = []
            /// The state just before each logged set (or before Start hold, for a hold's set).
            var befores: [WorkoutRun.Snapshot] = []
            var holdBefore: WorkoutRun.Snapshot?
            for _ in 0..<60 {
                now = now.addingTimeInterval(Double(Int.random(in: 0...120, using: &rng)) + 0.25)
                let action = Int.random(in: 0..<12, using: &rng)
                switch action {
                case 0, 1:
                    let before = r.snapshot
                    let reps = Int.random(in: 1...20, using: &rng)
                    let weight: WorkoutWeight? = Bool.random(using: &rng) ? WorkoutWeight(kg: Double(Int.random(in: 1...80, using: &rng)), unit: .kg) : nil
                    let row = r.currentRow
                    let wasExercise = r.phase == .exercise
                    if r.logSet(reps: reps, seconds: reps, weight: .some(weight), at: now) {
                        XCTAssertTrue(wasExercise)
                        let set = try! XCTUnwrap(r.logged.last)
                        XCTAssertEqual(set.rowId, row?.id)
                        XCTAssertEqual(set.weight, weight, "what was tapped")
                        XCTAssertEqual(row!.isHold ? set.seconds : set.reps, reps)
                        expected.append(set)
                        befores.append(before)
                        // Undo right away restores the exact earlier state (pause kept).
                        if Int.random(in: 0..<4, using: &rng) == 0 {
                            let paused = r.isPaused
                            XCTAssertEqual(r.undo(at: now), set)
                            XCTAssertEqual(r.snapshot, before, "seed \(seed)")
                            XCTAssertEqual(r.isPaused, paused)
                            expected.removeLast()
                            befores.removeLast()
                            checkedUndos += 1
                        }
                    }
                case 2:
                    let before = r.snapshot
                    if r.startHold(at: now) { holdBefore = before }
                case 3:
                    if case .hold = r.phase {
                        if r.finishHold(at: now) {
                            expected.append(r.logged.last!)
                            befores.append(holdBefore!)
                        }
                    }
                case 4:
                    let events = r.tick(now: now)
                    for case .holdDone(let set) in events {
                        expected.append(set)
                        befores.append(holdBefore!)
                    }
                case 5: r.skipRest(at: now)
                case 6: r.adjustRest(by: Bool.random(using: &rng) ? 15 : -15, at: now)
                case 7: r.skipExercise(at: now)
                case 8:
                    if let row = r.rows.randomElement(using: &rng) { r.jump(to: row.id, at: now) }
                case 9:
                    if let set = r.undo(at: now) {
                        XCTAssertEqual(set, expected.last, "seed \(seed)")
                        XCTAssertEqual(r.snapshot, befores.last, "seed \(seed)")
                        expected.removeLast()
                        befores.removeLast()
                        checkedUndos += 1
                    } else {
                        XCTAssertTrue(expected.isEmpty)
                    }
                case 10:
                    if r.isPaused {
                        let left = r.restRemaining(at: now)
                        let holdLeft = r.holdRemaining(at: now)
                        let later = now.addingTimeInterval(Double(Int.random(in: 1...900, using: &rng)))
                        XCTAssertEqual(r.restRemaining(at: later), left, "frozen while paused")
                        now = later
                        r.resume(at: now)
                        XCTAssertEqual(r.restRemaining(at: now), left, accuracy: 1e-9, "a pause never eats rest")
                        XCTAssertEqual(r.holdRemaining(at: now), holdLeft, accuracy: 1e-9)
                        checkedPauses += 1
                    } else {
                        r.pause(at: now)
                    }
                default:
                    if let row = r.currentRow {
                        r.setDraftWeight(Bool.random(using: &rng) ? nil : WorkoutWeight(kg: 7.5, unit: .kg), for: row.id)
                        r.setDraftReps(Int.random(in: -3...200, using: &rng), for: row.id)
                    }
                }
                // Never past the last set, the log is what was tapped, rest never negative.
                for row in r.rows { XCTAssertLessThanOrEqual(r.done(row.id), row.item.sets, "seed \(seed)") }
                XCTAssertEqual(r.logged, expected, "seed \(seed)")
                XCTAssertGreaterThanOrEqual(r.restRemaining(at: now), 0)
                XCTAssertGreaterThanOrEqual(r.holdRemaining(at: now), 0)
                if case .rest(let rest) = r.phase { XCTAssertGreaterThanOrEqual(rest.total, 0) }
                XCTAssertTrue(r.rows.indices.contains(r.current))
                XCTAssertLessThanOrEqual(r.doneSets, r.totalSets)
                for row in r.rows {
                    let numbers = r.logged.filter { $0.rowId == row.id }.map(\.setNumber)
                    XCTAssertEqual(numbers, Array(1..<(numbers.count + 1)), "set numbers count up")
                }
                if r.phase == .allDone {
                    XCTAssertTrue(r.rows.allSatisfy { r.isFinished($0) || r.skipped.contains($0.id) })
                }
            }
        }
        XCTAssertGreaterThan(checkedUndos, 1000)
        XCTAssertGreaterThan(checkedPauses, 1000)
    }
}
