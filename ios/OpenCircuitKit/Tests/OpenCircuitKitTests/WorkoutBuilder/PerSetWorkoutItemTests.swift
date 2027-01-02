// Per-set weights and reps on WorkoutItem (#504, decision 135b-135e): old files decode, old rows
// encode byte-for-byte as 172eb624 did, the file version is data-dependent (135c), finishing a run
// never flattens per-set weights (135d), and the run pre-fills each set from its own planned entry
// (135e). The fixture was written by the 172eb624 code itself (see the comment in the fixture file).

import Foundation
import XCTest
@testable import OpenCircuitKit

final class PerSetWorkoutItemTests: XCTestCase {
    private var fixtureURL: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/savedworkouts-built-by-172eb624-exact.json")
    }

    private func lbw(_ v: Double) -> WorkoutWeight { WorkoutWeight(kg: WeightUnit.lb.toKilograms(v), unit: .lb) }

    // MARK: - Old files and old rows (135b, 135c)

    func testFixtureFrom172eb624StillDecodes() throws {
        let data = try Data(contentsOf: fixtureURL)
        guard case .workouts(let workouts) = SavedWorkouts.decode(data) else {
            return XCTFail("the 172eb624 file must decode")
        }
        XCTAssertEqual(workouts.count, 2)
        XCTAssertEqual(workouts.first?.items.count, 3)
        XCTAssertNil(workouts.first?.items.first?.perSetWeights)
        XCTAssertNil(workouts.first?.items.first?.perSetReps)
        XCTAssertNil(workouts.first?.items.first?.bodyweight)
    }

    func testOldRowsEncodeExactlyAsBefore() throws {
        // Decoding the 172eb624 file and writing it back produces the same bytes: no new keys appear
        // on rows that never used the new fields, and the version stays 1.
        let data = try Data(contentsOf: fixtureURL)
        guard case .workouts(let workouts) = SavedWorkouts.decode(data) else { return XCTFail() }
        let encoded = try SavedWorkouts.encode(workouts)
        XCTAssertEqual(String(data: encoded, encoding: .utf8), String(data: data, encoding: .utf8))
    }

    func testFileVersionIsDataDependent() throws {
        var item = WorkoutItem(exerciseId: "wger-75", savedName: "Dumbbell bench press", sets: 3, reps: 10,
                               holdSeconds: nil, restSeconds: 90)
        let plain = SavedWorkout(name: "A", createdAt: .init(timeIntervalSince1970: 0),
                                 savedAt: .init(timeIntervalSince1970: 0), request: nil, items: [item])
        struct VersionOnly: Decodable { let version: Int }
        let v1 = try JSONDecoder().decode(VersionOnly.self, from: SavedWorkouts.encode([plain])).version
        XCTAssertEqual(v1, 1, "no per-set data: an old build keeps reading and writing the file")

        item.perSetWeights = [lbw(65), lbw(65), lbw(60)]
        let perSet = SavedWorkout(name: "B", createdAt: .init(timeIntervalSince1970: 0),
                                  savedAt: .init(timeIntervalSince1970: 0), request: nil, items: [item])
        let v2 = try JSONDecoder().decode(VersionOnly.self, from: SavedWorkouts.encode([plain, perSet])).version
        XCTAssertEqual(v2, 2, "per-set data: an old build must go read-only, not silently flatten it")
        // And the new build reads its own file back.
        guard case .workouts(let back) = SavedWorkouts.decode(try SavedWorkouts.encode([plain, perSet])) else {
            return XCTFail()
        }
        XCTAssertEqual(back.last?.items.first?.perSetWeights, [lbw(65), lbw(65), lbw(60)])
    }

    func testBodyweightAloneAlsoRaisesTheVersion() throws {
        var item = WorkoutItem(exerciseId: "wger-203", savedName: "Goblet squat", sets: 3, reps: 12,
                               holdSeconds: nil, restSeconds: 60)
        item.bodyweight = true
        let w = SavedWorkout(name: "C", createdAt: .init(timeIntervalSince1970: 0),
                             savedAt: .init(timeIntervalSince1970: 0), request: nil, items: [item])
        struct VersionOnly: Decodable { let version: Int }
        XCTAssertEqual(try JSONDecoder().decode(VersionOnly.self, from: SavedWorkouts.encode([w])).version, 2)
    }

    // MARK: - 132n never flattens per-set weights (135d)

    private func perSetItem() -> WorkoutItem {
        var item = WorkoutItem(exerciseId: "wger-567", savedName: "Dumbbell shoulder press", sets: 3,
                               reps: 10, holdSeconds: nil, restSeconds: 90, weight: lbw(60))
        item.perSetWeights = [lbw(65), lbw(65), lbw(60)]
        return item
    }

    private func entry(_ workout: SavedWorkout, sets: [WorkoutLoggedSet]) -> WorkoutSetLogEntry {
        WorkoutSetLogEntry(device: .ring, workoutStart: Date(timeIntervalSince1970: 1000),
                           savedWorkoutId: workout.id, savedWorkoutName: workout.name,
                           planned: workout.items, sets: sets, updatedAt: Date(timeIntervalSince1970: 2000))
    }

    private func logged(_ item: WorkoutItem, set: Int, weight: WorkoutWeight?, at: TimeInterval) -> WorkoutLoggedSet {
        WorkoutLoggedSet(rowId: item.id, exerciseId: item.exerciseId, name: item.savedName, setNumber: set,
                         reps: 10, seconds: nil, weight: weight, at: Date(timeIntervalSince1970: at))
    }

    func testFinishingARunUpdatesPerSetWeightsPerSetAndNeverFlattens() {
        let item = perSetItem()
        let workout = SavedWorkout(name: "Press day", createdAt: .distantPast, savedAt: .distantPast,
                                   request: nil, items: [item])
        // The person did set 1 at the plan's 65, raised set 2 to 70, and did set 3 at the plan's 60.
        let entry = entry(workout, sets: [
            logged(item, set: 1, weight: lbw(65), at: 1100),
            logged(item, set: 2, weight: lbw(70), at: 1200),
            logged(item, set: 3, weight: lbw(60), at: 1300),
        ])
        let updated = WorkoutSetLogs.carryWeights(entry, into: workout)
        XCTAssertEqual(updated?.items.first?.perSetWeights, [lbw(65), lbw(70), lbw(60)],
                       "each set keeps its own weight; 65/70/60 is never flattened to one number")
        XCTAssertEqual(updated?.items.first?.weight, lbw(60), "the flat mirror is the last per-set entry")
    }

    func testAnUnloggedSetKeepsItsPlannedWeight() {
        let item = perSetItem()
        let workout = SavedWorkout(name: "Press day", createdAt: .distantPast, savedAt: .distantPast,
                                   request: nil, items: [item])
        let entry = entry(workout, sets: [logged(item, set: 2, weight: lbw(70), at: 1200)])
        let updated = WorkoutSetLogs.carryWeights(entry, into: workout)
        XCTAssertEqual(updated?.items.first?.perSetWeights, [lbw(65), lbw(70), lbw(60)])
    }

    func testFlatRowsBehaveExactlyAsBefore() {
        let item = WorkoutItem(exerciseId: "wger-75", savedName: "Dumbbell bench press", sets: 3, reps: 10,
                               holdSeconds: nil, restSeconds: 90, weight: lbw(50))
        let workout = SavedWorkout(name: "Flat", createdAt: .distantPast, savedAt: .distantPast,
                                   request: nil, items: [item])
        let entry = entry(workout, sets: [
            logged(item, set: 1, weight: lbw(55), at: 1100),
            logged(item, set: 2, weight: lbw(52.5), at: 1200),
        ])
        let updated = WorkoutSetLogs.carryWeights(entry, into: workout)
        XCTAssertEqual(updated?.items.first?.weight, lbw(52.5), "the last logged set, as on 172eb624")
        XCTAssertNil(updated?.items.first?.perSetWeights)
    }

    // MARK: - The run pre-fills each set from its own planned entry (135e)

    private func runRows() -> [WorkoutRun.Row] {
        var item = WorkoutItem(exerciseId: "wger-567", savedName: "Dumbbell shoulder press", sets: 3,
                               reps: 10, holdSeconds: nil, restSeconds: 0)
        item.perSetWeights = [lbw(65), lbw(65), lbw(60)]
        item.perSetReps = [10, 8, 6]
        return [WorkoutRun.Row(item: item, name: item.savedName, perSide: false)]
    }

    func testEachSetPrefillsFromItsOwnPlannedEntry() {
        var run = WorkoutRun(rows: runRows())
        let rowId = run.rows[0].id
        XCTAssertEqual(run.draft(rowId).weight, lbw(65))
        XCTAssertEqual(run.draft(rowId).reps, 10)
        XCTAssertTrue(run.logSet(at: Date(timeIntervalSince1970: 10)))
        XCTAssertEqual(run.draft(rowId).weight, lbw(65), "set 2's plan")
        XCTAssertEqual(run.draft(rowId).reps, 8)
        XCTAssertTrue(run.logSet(at: Date(timeIntervalSince1970: 20)))
        XCTAssertEqual(run.draft(rowId).weight, lbw(60), "set 3's plan")
        XCTAssertEqual(run.draft(rowId).reps, 6)
        XCTAssertTrue(run.logSet(at: Date(timeIntervalSince1970: 30)))
        XCTAssertEqual(run.logged.map(\.weight), [lbw(65), lbw(65), lbw(60)])
        XCTAssertEqual(run.logged.map(\.reps), [10, 8, 6])
    }

    func testTheSteppersStillWinWithinASet() {
        var run = WorkoutRun(rows: runRows())
        let rowId = run.rows[0].id
        run.setDraftWeight(lbw(70), for: rowId)
        XCTAssertTrue(run.logSet(at: Date(timeIntervalSince1970: 10)))
        XCTAssertEqual(run.logged.last?.weight, lbw(70), "the person's value wins for this set")
        XCTAssertEqual(run.draft(rowId).weight, lbw(65), "the next set still starts from its own plan")
    }

    func testUndoPutsBackTheDraftThatWas()  {
        var run = WorkoutRun(rows: runRows())
        let rowId = run.rows[0].id
        XCTAssertTrue(run.logSet(at: Date(timeIntervalSince1970: 10)))
        XCTAssertEqual(run.draft(rowId).reps, 8)
        _ = run.undo(at: Date(timeIntervalSince1970: 11))
        XCTAssertEqual(run.draft(rowId).reps, 10, "undo returns to set 1's plan")
        XCTAssertEqual(run.logged.count, 0)
    }

    func testLastLoggedWeightsStillBeatThePlanOnlyForFlatRows() {
        // 132f for flat rows: last logged wins. For per-set rows the plan's own entries win (135e).
        let flat = WorkoutItem(exerciseId: "wger-75", savedName: "Dumbbell bench press", sets: 3, reps: 10,
                               holdSeconds: nil, restSeconds: 0, weight: lbw(50))
        let flatRow = WorkoutRun.Row(item: flat, name: flat.savedName, perSide: false)
        let run = WorkoutRun(rows: runRows() + [flatRow],
                             lastWeights: ["wger-567": lbw(55), "wger-75": lbw(52.5)])
        XCTAssertEqual(run.draft(run.rows[0].id).weight, lbw(65), "per-set plan wins")
        XCTAssertEqual(run.draft(run.rows[1].id).weight, lbw(52.5), "flat row: last logged wins, as before")
    }

    func testABodyweightRowSeedsNoWeightEvenWithALoggedHistory() {
        var item = WorkoutItem(exerciseId: "wger-203", savedName: "Goblet squat", sets: 3, reps: 12,
                               holdSeconds: nil, restSeconds: 0)
        item.bodyweight = true
        let run = WorkoutRun(rows: [WorkoutRun.Row(item: item, name: item.savedName, perSide: false)],
                             lastWeights: ["wger-203": lbw(40)])
        XCTAssertNil(run.draft(run.rows[0].id).weight, "the text said bodyweight: no weight is suggested")
    }
}
