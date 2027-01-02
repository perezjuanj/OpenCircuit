// The whole exact-path flow in one hosted run (#504, decision 135; the brief's proof list): a pasted
// list builds exactly as written, a per-set weight is edited, the workout saves, reopens, runs with
// each set pre-filled from its own entry, and finishing never flattens the per-set weights (132n/135d).
// The message here is invented for the test.

import OpenCircuitKit
import SwiftUI
import XCTest
@testable import OpenCircuit

@MainActor
final class ExactWorkoutFlowHostedTests: XCTestCase {
    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("exact-flow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        SavedWorkoutStore.shared.use(SavedWorkoutFile(url: dir.appendingPathComponent(SavedWorkouts.fileName)))
        await SavedWorkoutStore.shared.load()
    }

    override func tearDown() async throws {
        SavedWorkoutStore.shared.use(SavedWorkoutFile(url: SavedWorkoutStore.standardURL))
        try? FileManager.default.removeItem(at: dir)
    }

    private func lbw(_ v: Double) -> WorkoutWeight { WorkoutWeight(kg: WeightUnit.lb.toKilograms(v), unit: .lb) }

    static let pasted = """
    Create an upper body workout called “Press Two” with these 3 exercises, all with 45-75 second rests:

    1. Shoulder Press (dumbbells) — 3 sets x 8 reps: set 1-2 at 40 lb, set 3 at 35 lb, 75s rest
    2. Zercher Row Hold (single dumbbell) — 3 sets x 8 reps: set 1 at 45 lb, sets 2-3 at 40 lb, 75s rest
    3. Bicycle Crunch (bodyweight) — 3 sets x 16 reps, 45s rest
    """

    /// Round 2: Return adds a line, so a person can TYPE a two-line list by hand; the build gets
    /// both exercises. Typed character by character, the Return included, like the field would.
    func testTwoTypedLinesWithAReturnBetweenThemBuildBothExercises() async throws {
        await ExerciseLibrary.shared.loaded()
        var typed = ""
        for ch in "bench press 3x8\nsquats 3x10" { typed.append(ch) }
        XCTAssertTrue(ExactWorkoutMatch.isExact(typed, bank: ExerciseLibrary.shared.exercises))
        let model = WorkoutEditorModel(mode: .scratch)
        model.buildExact(typed)
        XCTAssertEqual(model.items.count, 2, "the Return between the lines kept both exercises")
        XCTAssertEqual(model.items.first?.exerciseId, "wger-73")
        XCTAssertEqual(model.items.first?.sets, 3)
        XCTAssertEqual(model.items.first?.reps, 8)
        XCTAssertEqual(model.items.last?.exerciseId, "everkinetic-485")
        XCTAssertEqual(model.items.last?.sets, 3)
        XCTAssertEqual(model.items.last?.reps, 10)
    }

    func testPasteBuildEditSaveReopenRunFinishKeepsPerSetWeights() async throws {
        await ExerciseLibrary.shared.loaded()

        // Build from the pasted message, exactly as written.
        let model = WorkoutEditorModel(mode: .scratch)
        XCTAssertTrue(ExactWorkoutMatch.isExact(Self.pasted, bank: ExerciseLibrary.shared.exercises))
        model.buildExact(Self.pasted)
        XCTAssertEqual(model.name, "Press Two")
        XCTAssertEqual(model.items.count, 3)
        XCTAssertEqual(model.items[0].exerciseId, "wger-567")
        XCTAssertEqual(model.items[0].perSetWeights, [lbw(40), lbw(40), lbw(35)])
        XCTAssertTrue(model.items[1].exerciseId.hasPrefix("typed-"), "kept as written, visibly unmatched")
        XCTAssertEqual(model.items[1].perSetWeights, [lbw(45), lbw(40), lbw(40)])
        XCTAssertEqual(model.items[2].bodyweight, true)

        // Edit one per-set weight the way the row editor commits it (set 3: 35 -> 30 lb).
        var edited = model.items[0]
        var perSet = try XCTUnwrap(edited.perSetWeights)
        perSet[2] = lbw(30)
        edited.perSetWeights = perSet
        edited.weight = perSet.compactMap { $0 }.last
        model.update(edited)

        // Save, then reopen from disk.
        let saved = await model.save()
        XCTAssertTrue(saved)
        SavedWorkoutStore.shared.use(SavedWorkoutFile(url: dir.appendingPathComponent(SavedWorkouts.fileName)))
        await SavedWorkoutStore.shared.load()
        let reopened = try XCTUnwrap(SavedWorkoutStore.shared.workouts.first)
        XCTAssertEqual(reopened.name, "Press Two")
        XCTAssertEqual(reopened.items[0].perSetWeights, [lbw(40), lbw(40), lbw(30)])
        XCTAssertEqual(reopened.items[1].perSetWeights, [lbw(45), lbw(40), lbw(40)])

        // Run: each set pre-fills from its own planned entry (135e), the unmatched row included.
        let rows = reopened.items.map { item in
            WorkoutRun.Row(item: item, name: item.savedName,
                           perSide: ExerciseLibrary.shared.exercise(item.exerciseId)?.perSide ?? false)
        }
        var run = WorkoutRun(rows: rows)
        let first = rows[0].id
        XCTAssertEqual(run.draft(first).weight, lbw(40))
        XCTAssertTrue(run.logSet(at: Date(timeIntervalSince1970: 10)))
        run.skipRest(at: Date(timeIntervalSince1970: 11))
        _ = run.jump(to: first, at: Date(timeIntervalSince1970: 12))
        XCTAssertEqual(run.draft(first).weight, lbw(40), "set 2's own entry")
        XCTAssertTrue(run.logSet(at: Date(timeIntervalSince1970: 20)))
        run.skipRest(at: Date(timeIntervalSince1970: 21))
        _ = run.jump(to: first, at: Date(timeIntervalSince1970: 22))
        XCTAssertEqual(run.draft(first).weight, lbw(30), "set 3 pre-fills the edited 30 lb")
        // The person bumps set 3 to 32.5 on the steppers, then logs it.
        run.setDraftWeight(lbw(32.5), for: first)
        XCTAssertTrue(run.logSet(at: Date(timeIntervalSince1970: 30)))

        // Finish: the log closes and 132n carries weights per set, never flattening them.
        var entry = WorkoutSetLogEntry(device: .ring, workoutStart: Date(timeIntervalSince1970: 1),
                                       savedWorkoutId: reopened.id, savedWorkoutName: reopened.name,
                                       planned: reopened.items, updatedAt: Date(timeIntervalSince1970: 1))
        entry.record(run, at: Date(timeIntervalSince1970: 40))
        let carried = try XCTUnwrap(WorkoutSetLogs.carryWeights(entry, into: reopened))
        XCTAssertEqual(carried.items[0].perSetWeights, [lbw(40), lbw(40), lbw(32.5)],
                       "each set keeps its own weight after the run")
        XCTAssertEqual(carried.items[0].weight, lbw(32.5), "the flat mirror is the last stated set")
        XCTAssertEqual(carried.items[1].perSetWeights, [lbw(45), lbw(40), lbw(40)], "untouched rows stay")
        try await SavedWorkoutStore.shared.save(carried)
        SavedWorkoutStore.shared.use(SavedWorkoutFile(url: dir.appendingPathComponent(SavedWorkouts.fileName)))
        await SavedWorkoutStore.shared.load()
        XCTAssertEqual(SavedWorkoutStore.shared.workouts.first?.items[0].perSetWeights,
                       [lbw(40), lbw(40), lbw(32.5)], "and they survive the save and reopen")
    }
}
