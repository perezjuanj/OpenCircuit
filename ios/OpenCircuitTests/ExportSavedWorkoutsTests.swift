import SwiftData
import XCTest
import OpenCircuitKit
@testable import OpenCircuit

/// "Export health data" carries the saved workouts in both formats (#504, decision 131m): the CSV
/// appends its section last (positional compatibility), the JSON gains `savedWorkouts`, and an export
/// with none stays exactly as before.
@MainActor
final class ExportSavedWorkoutsTests: XCTestCase {
    private var containers: [ModelContainer] = []

    override func tearDown() {
        containers.removeAll()
        super.tearDown()
    }

    private func makeStore() throws -> LocalStore {
        let container = try ModelContainer(
            for: StoredSample.self, StoredCursor.self,
            StoredSleepSummary.self, StoredDaily.self, StoredNap.self,
            StoredPeriodEntry.self, StoredDaytimeTemp.self, StoredStepSample.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        containers.append(container)
        return LocalStore(container.mainContext)
    }

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private var workout: SavedWorkout {
        SavedWorkout(name: "Leg day, dumbbells", createdAt: now, savedAt: now, request: WorkoutRequest(gear: [.dumbbells]),
                     items: [WorkoutItem(exerciseId: "wger-203", savedName: "Goblet squat", sets: 3, reps: 10, holdSeconds: nil,
                                         restSeconds: 90, weight: WorkoutWeight(kg: 20, unit: .kg))])
    }

    private func export(_ format: ExportBuilder.Format, _ saved: [SavedWorkout]) throws -> String {
        guard case .file(let payload) = try ExportBuilder.build(store: try makeStore(),
                                                                 mode: .dateRange(start: now.addingTimeInterval(-86_400 * 7), end: now),
                                                                 format: format, now: now, savedWorkouts: saved)
        else { XCTFail("expected a file"); return "" }
        return payload.content
    }

    func testCSVAppendsTheSavedWorkoutsLast() throws {
        let content = try export(.csv, [workout])
        let sections = content.components(separatedBy: "\n\n")
        let last = try XCTUnwrap(sections.last)
        XCTAssertTrue(last.hasPrefix("workoutId,workoutName,"), "the saved workouts are the last section")
        XCTAssertTrue(last.contains("wger-203"))
        XCTAssertTrue(last.contains("Leg day"))
        XCTAssertTrue(content.contains("savedWorkouts"), "the provenance table names the section")
    }

    func testJSONCarriesTheSavedWorkouts() throws {
        let content = try export(.json, [workout])
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any])
        let saved = try XCTUnwrap(root["savedWorkouts"] as? [[String: Any]])
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved.first?["name"] as? String, "Leg day, dumbbells")
    }

    func testWithNoneTheFileIsAsBefore() throws {
        let csv = try export(.csv, [])
        XCTAssertFalse(csv.contains("workoutId,workoutName,"))
        XCTAssertFalse(csv.contains("savedWorkouts"))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(try export(.json, []).utf8)) as? [String: Any])
        XCTAssertNil(json["savedWorkouts"])
    }
}
