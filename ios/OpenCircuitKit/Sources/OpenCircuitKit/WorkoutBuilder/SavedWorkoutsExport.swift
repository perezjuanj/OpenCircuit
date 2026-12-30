// Saved workouts in "Export health data" (#504, decision 131m), both formats. Machine text: English,
// POSIX dates, kilograms. The rows are what the person built and typed, not readings.

import Foundation

public enum SavedWorkoutsExport {
    /// The provenance label of the section: typed or chosen by the person, not measured or derived.
    public static let provenance = "entered"

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = TimeZone(identifier: "UTC")
        return f
    }()

    /// One JSON object per workout.
    public static func jsonObjects(_ workouts: [SavedWorkout]) -> [[String: Any]] {
        workouts.sorted { $0.createdAt < $1.createdAt }.map { w in
            var obj: [String: Any] = [
                "id": w.id.uuidString,
                "name": w.name,
                "createdAt": iso.string(from: w.createdAt),
                "savedAt": iso.string(from: w.savedAt),
                "exercises": w.items.map { item -> [String: Any] in
                    var row: [String: Any] = [
                        "exerciseId": item.exerciseId,
                        "name": item.savedName,
                        "sets": item.sets,
                        "reps": item.reps.map { $0 as Any } ?? NSNull(),
                        "holdSeconds": item.holdSeconds.map { $0 as Any } ?? NSNull(),
                        "restSeconds": item.restSeconds,
                        "weightKg": item.weight.map { $0.kg as Any } ?? NSNull(),
                        "weightTypedIn": item.weight.map { $0.unit.rawValue as Any } ?? NSNull(),
                    ]
                    // Per-set targets and a stated bodyweight (decision 135b), only where they exist.
                    if let perSet = item.perSetWeights {
                        row["perSetWeightsKg"] = perSet.map { $0.map { $0.kg as Any } ?? NSNull() }
                    }
                    if let perSetReps = item.perSetReps { row["perSetReps"] = perSetReps }
                    if item.bodyweight == true { row["bodyweight"] = true }
                    return row
                },
            ]
            if let r = w.request {
                obj["request"] = [
                    "minutes": r.minutes,
                    "gear": r.gear.map { $0.map(\.rawValue).sorted() as Any } ?? NSNull(),
                    "focus": r.focus.rawValue,
                    "skippedAreas": r.skipped.map(\.rawValue).sorted(),
                    "effort": r.effort.rawValue,
                ] as [String: Any]
            } else {
                obj["request"] = NSNull()
            }
            return obj
        }
    }

    /// CSV, one row per exercise. Header:
    /// `workoutId,workoutName,createdAt,savedAt,position,exerciseId,exerciseName,sets,reps,holdSeconds,restSeconds,weightKg,weightTypedIn,perSetWeightsKg,perSetReps,bodyweight`.
    /// Per-set weights are `/`-joined kg values (blank where a set has none), per-set reps `/`-joined.
    public static func csv(_ workouts: [SavedWorkout]) -> String {
        var lines = ["workoutId,workoutName,createdAt,savedAt,position,exerciseId,exerciseName,sets,reps,holdSeconds,restSeconds,weightKg,weightTypedIn,perSetWeightsKg,perSetReps,bodyweight"]
        for w in workouts.sorted(by: { $0.createdAt < $1.createdAt }) {
            for (position, item) in w.items.enumerated() {
                lines.append([
                    w.id.uuidString, field(w.name), iso.string(from: w.createdAt), iso.string(from: w.savedAt),
                    String(position + 1), field(item.exerciseId), field(item.savedName), String(item.sets),
                    item.reps.map(String.init) ?? "", item.holdSeconds.map(String.init) ?? "", String(item.restSeconds),
                    item.weight.map { MachineFormat.fixed($0.kg, digits: 3) } ?? "", item.weight?.unit.rawValue ?? "",
                    item.perSetWeights.map { list in
                        list.map { $0.map { MachineFormat.fixed($0.kg, digits: 3) } ?? "" }.joined(separator: "/")
                    } ?? "",
                    item.perSetReps.map { $0.map(String.init).joined(separator: "/") } ?? "",
                    item.bodyweight == true ? "true" : "",
                ].joined(separator: ","))
            }
        }
        return lines.joined(separator: "\n")
    }

    /// RFC 4180 quoting for names the person typed.
    static func field(_ s: String) -> String {
        guard s.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }) else { return s }
        return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
