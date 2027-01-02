import XCTest
@testable import OpenCircuitKit

// The set log in "Export health data" (#504, decision 132o): both formats, entered provenance. Synthetic.

final class WorkoutSetLogsExportTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_798_000_000)

    private func entry() -> WorkoutSetLogEntry {
        let row = WorkoutItem(exerciseId: "wger-1", savedName: "Goblet squat, \"heavy\"", sets: 2, reps: 10,
                              holdSeconds: nil, restSeconds: 60, weight: WorkoutWeight(kg: 20, unit: .kg))
        let sets = [
            WorkoutLoggedSet(rowId: row.id, exerciseId: "wger-1", name: "Goblet squat, \"heavy\"", setNumber: 1, reps: 10,
                             seconds: nil, weight: WorkoutWeight(kg: 22.5, unit: .lb), at: t0.addingTimeInterval(60)),
            WorkoutLoggedSet(rowId: row.id, exerciseId: "wger-1", name: "Goblet squat, \"heavy\"", setNumber: 2, reps: 8,
                             seconds: nil, weight: nil, at: t0.addingTimeInterval(160)),
        ]
        return WorkoutSetLogEntry(device: .strap, workoutStart: t0, savedWorkoutId: UUID(), savedWorkoutName: "Legs, mine",
                                  planned: [row], sets: sets, closedAt: t0.addingTimeInterval(900),
                                  updatedAt: t0.addingTimeInterval(900))
    }

    func testCSVHasOneRowPerSetWithQuotedNamesAndEmptyWeight() {
        let csv = WorkoutSetLogsExport.csv([entry()])
        let lines = csv.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines[0].hasPrefix("workoutStart,device,savedWorkoutId"))
        XCTAssertTrue(lines[1].contains(",strap,"))
        XCTAssertTrue(lines[1].contains("\"Legs, mine\""))
        XCTAssertTrue(lines[1].contains("\"Goblet squat, \"\"heavy\"\"\""))
        XCTAssertTrue(lines[1].contains(",22.500,lb,"))
        XCTAssertTrue(lines[2].contains(",2,8,,,,"), lines[2])
    }

    func testJSONCarriesEntriesAndTheProvenanceSaysEntered() throws {
        let json = try XCTUnwrap(ExportEngine.toJSON(samples: [], sleep: [], daily: [], now: t0, workoutSetLogs: [entry()]))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let logs = try XCTUnwrap(root["workoutSetLogs"] as? [[String: Any]])
        XCTAssertEqual(logs.count, 1)
        XCTAssertEqual((logs[0]["sets"] as? [[String: Any]])?.count, 2)
        XCTAssertEqual(logs[0]["device"] as? String, "strap")
        XCTAssertEqual((root["provenance"] as? [String: String])?["workoutSetLogs"], "entered")
        XCTAssertTrue(ExportEngine.provenanceCSV(includesSleepSessions: false, includesWorkoutSetLogs: true)
            .contains("workoutSetLogs,entered"))
    }

    func testWithNoLogTheFileIsAsBefore() throws {
        let json = try XCTUnwrap(ExportEngine.toJSON(samples: [], sleep: [], daily: [], now: t0))
        XCTAssertFalse(json.contains("workoutSetLogs"))
        XCTAssertFalse(ExportEngine.provenanceCSV(includesSleepSessions: false).contains("workoutSetLogs"))
    }
}
