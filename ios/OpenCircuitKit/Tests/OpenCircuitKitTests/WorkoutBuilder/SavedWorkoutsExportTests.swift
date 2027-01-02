import XCTest
@testable import OpenCircuitKit

/// Decision 131m: saved workouts in both export formats.
final class SavedWorkoutsExportTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private var workout: SavedWorkout {
        SavedWorkout(id: UUID(uuidString: "00000000-0000-4000-8000-000000000001")!, name: "Legs, \"heavy\"",
                     createdAt: t0, savedAt: t0,
                     request: WorkoutRequest(minutes: 30, gear: [.dumbbells], focus: .lowerBody, skipped: [.knee], effort: .harder),
                     items: [
                        WorkoutItem(exerciseId: "wger-203", savedName: "Goblet squat", sets: 3, reps: 10, holdSeconds: nil,
                                    restSeconds: 90, weight: WorkoutWeight(kg: 15.875733, unit: .lb)),
                        WorkoutItem(exerciseId: "wger-458", savedName: "Plank", sets: 2, reps: nil, holdSeconds: 30,
                                    restSeconds: 45, weight: nil),
                     ])
    }

    func testJSONCarriesTheSectionAndItsProvenance() throws {
        let json = try XCTUnwrap(ExportEngine.toJSON(samples: [], sleep: [], daily: [], now: t0, savedWorkouts: [workout]))
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let list = try XCTUnwrap(obj["savedWorkouts"] as? [[String: Any]])
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list[0]["name"] as? String, "Legs, \"heavy\"")
        let exercises = try XCTUnwrap(list[0]["exercises"] as? [[String: Any]])
        XCTAssertEqual(exercises[0]["weightTypedIn"] as? String, "lb")
        XCTAssertTrue(exercises[1]["weightKg"] is NSNull)
        let request = try XCTUnwrap(list[0]["request"] as? [String: Any])
        XCTAssertEqual(request["skippedAreas"] as? [String], ["knee"])
        let provenance = try XCTUnwrap(obj["provenance"] as? [String: String])
        XCTAssertEqual(provenance["savedWorkouts"], "entered")
    }

    func testJSONOmitsTheSectionWhenThereAreNone() throws {
        let json = try XCTUnwrap(ExportEngine.toJSON(samples: [], sleep: [], daily: [], now: t0))
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertNil(obj["savedWorkouts"])
        XCTAssertNil((obj["provenance"] as? [String: String])?["savedWorkouts"])
    }

    func testCSVRowPerExerciseWithQuotedNames() {
        let csv = SavedWorkoutsExport.csv([workout]).split(separator: "\n").map(String.init)
        XCTAssertEqual(csv.count, 3)
        XCTAssertTrue(csv[0].hasPrefix("workoutId,workoutName,"))
        XCTAssertTrue(csv[1].contains(",\"Legs, \"\"heavy\"\"\","), csv[1])
        XCTAssertTrue(csv[1].hasSuffix(",15.876,lb"), csv[1])
        XCTAssertTrue(csv[2].contains(",Plank,2,,30,45,,"), csv[2])
        XCTAssertTrue(ExportEngine.provenanceCSV(includesSleepSessions: false, includesSavedWorkouts: true)
            .contains("savedWorkouts,entered"))
    }
}
