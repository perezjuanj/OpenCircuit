// The set log in "Export health data" (#504, decision 132o), both formats. Machine text: English, POSIX
// dates, kilograms. What the person logged during a saved workout's run: entered, not measured.

import Foundation

public enum WorkoutSetLogsExport {
    /// The provenance label of the section: logged by the person, not measured or derived.
    public static let provenance = "entered"

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = TimeZone(identifier: "UTC")
        return f
    }()

    private static func ordered(_ entries: [WorkoutSetLogEntry]) -> [WorkoutSetLogEntry] {
        entries.sorted { ($0.workoutStart, $0.id.uuidString) < ($1.workoutStart, $1.id.uuidString) }
    }

    /// One JSON object per workout run.
    public static func jsonObjects(_ entries: [WorkoutSetLogEntry]) -> [[String: Any]] {
        ordered(entries).map { e in
            [
                "id": e.id.uuidString,
                "device": e.device.rawValue,
                "workoutStart": iso.string(from: e.workoutStart),
                "savedWorkoutId": e.savedWorkoutId.uuidString,
                "savedWorkoutName": e.savedWorkoutName,
                "closedAt": e.closedAt.map { iso.string(from: $0) as Any } ?? NSNull(),
                "planned": e.planned.map { item -> [String: Any] in
                    [
                        "rowId": item.id.uuidString,
                        "exerciseId": item.exerciseId,
                        "name": item.savedName,
                        "sets": item.sets,
                        "reps": item.reps.map { $0 as Any } ?? NSNull(),
                        "holdSeconds": item.holdSeconds.map { $0 as Any } ?? NSNull(),
                        "restSeconds": item.restSeconds,
                        "weightKg": item.weight.map { $0.kg as Any } ?? NSNull(),
                    ]
                },
                "skippedRowIds": e.skipped.map(\.uuidString),
                "sets": e.sets.map { set -> [String: Any] in
                    [
                        "rowId": set.rowId.uuidString,
                        "exerciseId": set.exerciseId,
                        "name": set.name,
                        "setNumber": set.setNumber,
                        "reps": set.reps.map { $0 as Any } ?? NSNull(),
                        "seconds": set.seconds.map { $0 as Any } ?? NSNull(),
                        "weightKg": set.weight.map { $0.kg as Any } ?? NSNull(),
                        "weightTypedIn": set.weight.map { $0.unit.rawValue as Any } ?? NSNull(),
                        "loggedAt": iso.string(from: set.at),
                    ]
                },
            ]
        }
    }

    /// CSV, one row per logged set. Header:
    /// `workoutStart,device,savedWorkoutId,savedWorkoutName,closedAt,rowId,exerciseId,exerciseName,setNumber,reps,seconds,weightKg,weightTypedIn,loggedAt`.
    public static func csv(_ entries: [WorkoutSetLogEntry]) -> String {
        var lines = ["workoutStart,device,savedWorkoutId,savedWorkoutName,closedAt,rowId,exerciseId,exerciseName,setNumber,reps,seconds,weightKg,weightTypedIn,loggedAt"]
        for e in ordered(entries) {
            for set in e.sets {
                lines.append([
                    iso.string(from: e.workoutStart), e.device.rawValue, e.savedWorkoutId.uuidString,
                    SavedWorkoutsExport.field(e.savedWorkoutName), e.closedAt.map { iso.string(from: $0) } ?? "",
                    set.rowId.uuidString, SavedWorkoutsExport.field(set.exerciseId), SavedWorkoutsExport.field(set.name),
                    String(set.setNumber), set.reps.map(String.init) ?? "", set.seconds.map(String.init) ?? "",
                    set.weight.map { MachineFormat.fixed($0.kg, digits: 3) } ?? "", set.weight?.unit.rawValue ?? "",
                    iso.string(from: set.at),
                ].joined(separator: ","))
            }
        }
        return lines.joined(separator: "\n")
    }
}
