// Every string the run of a saved workout shows (#504, decision 132), in one place for the catalog.
// Plain and short: no praise, no health claims, no "next time" suggestion (that is part 3).

import Foundation
import OpenCircuitKit

enum WorkoutRunCopy {
    // MARK: Workout page (132b, 132c)

    static let start = String(localized: "Start")
    static let startHint = String(localized: "Starts a Strength workout and shows the exercises one by one")
    static let starting = String(localized: "Starting…")
    static let couldNotStart = String(localized: "The workout didn't start. Check the connection and try again.")
    static func blocked(_ block: WorkoutRunStartBlock) -> String {
        switch block {
        case .noDevice: return String(localized: "Connect your ring or strap to start.")
        case .syncing: return String(localized: "Still syncing. Start works again when it's done.")
        case .workoutRunning: return String(localized: "A workout is already running.")
        case .interruptedWorkoutWaiting: return String(localized: "An interrupted workout is waiting for an answer.")
        case .strapNeedsKey: return String(localized: "Workouts need the strap's live heart rate, which needs its key.")
        }
    }
    static func lastDone(_ date: Date) -> String {
        String(localized: "Last done \(date.formatted(date: .abbreviated, time: .omitted))")
    }
    static let accessibilityOpenPage = String(localized: "Opens the workout")

    // MARK: Run screen (132e to 132j)

    static func position(_ n: Int, of total: Int) -> String {
        String(localized: "\(String(n)) of \(String(total))")
    }
    static func exercisePosition(_ n: Int, of total: Int) -> String {
        String(localized: "Exercise \(String(n)) of \(String(total))")
    }
    static func set(_ n: Int, of total: Int, perSide: Bool) -> String {
        perSide ? String(localized: "Set \(String(n)) of \(String(total)), each side")
            : String(localized: "Set \(String(n)) of \(String(total))")
    }
    /// "Last time: 10 reps", "Last time: 30 s", "Last time: 20 kg × 10 reps": one whole sentence per
    /// case, so every language words the count its own way.
    static func lastTime(_ set: WorkoutLoggedSet, unit: WeightUnit) -> String {
        let weight = set.weight.map { WorkoutBuilderCopy.weightText($0, unit: unit) }
        if let seconds = set.seconds {
            let held = WorkoutBuilderCopy.seconds(seconds)
            if let weight { return String(localized: "Last time: \(weight) × \(held)") }
            return String(localized: "Last time: \(held)")
        }
        let reps = set.reps ?? 0
        if let weight {
            return reps == 1 ? String(localized: "Last time: \(weight) × 1 rep")
                : String(localized: "Last time: \(weight) × \(String(reps)) reps")
        }
        return reps == 1 ? String(localized: "Last time: 1 rep") : String(localized: "Last time: \(String(reps)) reps")
    }
    /// "10" for reps, "30 s" for a hold.
    static func setAmount(_ set: WorkoutLoggedSet) -> String {
        if let seconds = set.seconds { return WorkoutBuilderCopy.seconds(seconds) }
        return String(set.reps ?? 0)
    }
    static func weightTitle(_ unit: WeightUnit) -> String {
        unit == .kg ? String(localized: "Weight, kg") : String(localized: "Weight, lb")
    }
    static let reps = String(localized: "Reps")
    static let seconds = String(localized: "Seconds")
    static let addWeight = String(localized: "Add weight")
    static let time = String(localized: "Duration")
    static let bpm = String(localized: "bpm")
    static func bpmZone(_ zone: Int) -> String { String(localized: "bpm, Zone \(String(zone))") }
    static let sets = String(localized: "Sets")
    static func setsDone(_ done: Int, of total: Int) -> String {
        String(localized: "\(String(done)) / \(String(total))")
    }
    static func accessibilitySetsDone(_ done: Int, of total: Int) -> String {
        String(localized: "\(String(done)) of \(String(total)) sets done")
    }
    static func accessibilityHeartRate(_ bpm: Int?, zone: Int?) -> String {
        guard let bpm else { return String(localized: "Heart rate not available") }
        if let zone { return String(localized: "Heart rate \(String(bpm)) beats per minute, zone \(String(zone))") }
        return String(localized: "Heart rate \(String(bpm)) beats per minute")
    }
    static let setDone = String(localized: "Set done")
    static let startHold = String(localized: "Start hold")
    static func side(_ n: Int) -> String {
        n == 1 ? String(localized: "First side") : String(localized: "Second side")
    }
    /// "First side, 0:26 left"; "Hold, 0:26 left" when the hold isn't done each side.
    static func accessibilityHoldLeft(_ text: String, side: Int?) -> String {
        switch side {
        case 1: return String(localized: "First side, \(text) left")
        case 2: return String(localized: "Second side, \(text) left")
        default: return String(localized: "Hold, \(text) left")
        }
    }
    static let pause = String(localized: "Pause")
    static let resume = String(localized: "Resume")
    static let skip = String(localized: "Skip")
    static let skipHint = String(localized: "Leaves this exercise's other sets for later. They stay in the list.")
    static let undo = String(localized: "Undo")
    static let undoHint = String(localized: "Takes back the last logged set")
    static let allExercises = String(localized: "All exercises")
    static let minimize = String(localized: "Minimize")
    static func setsOf(_ done: Int, _ total: Int) -> String {
        String(localized: "\(String(done)) of \(String(total)) sets")
    }
    static let skipped = String(localized: "Skipped")
    static let current = String(localized: "Now")
    static let paused = String(localized: "Paused. The rest and the hold wait until you resume.")
    static let setNotSaved = String(localized: "This set couldn't be saved.")
    static let pauseTitle = String(localized: "Pause this workout?")
    static let pauseConfirm = String(localized: "Pause")
    static let keepGoing = String(localized: "Keep Going")
    static let pauseMessage = String(localized: "Time and heart rate stop counting until you resume.")
    static let endTitle = String(localized: "End this workout?")
    static let endConfirm = String(localized: "End and Save")
    static let endMessage = String(localized: "It will be saved to Apple Health.")
    static let end = String(localized: "End")
    static let endWorkout = String(localized: "End workout")
    static let allDoneTitle = String(localized: "All sets are done")
    static let allDoneBody = String(localized: "End the workout when you're ready.")
    static func skippedLeft(_ n: Int) -> String {
        n == 1 ? String(localized: "1 skipped set is left. You can pick it up from the list.")
            : String(localized: "\(String(n)) skipped sets are left. You can pick them up from the list.")
    }
    static let weightStepDown = String(localized: "Less weight")
    static let weightStepUp = String(localized: "More weight")
    static let repsStepDown = String(localized: "One rep less")
    static let repsStepUp = String(localized: "One rep more")
    static let secondsStepDown = String(localized: "5 seconds less")
    static let secondsStepUp = String(localized: "5 seconds more")
    static let typeValueHint = String(localized: "Double-tap to type a value")

    // MARK: Rest (132h)

    static let rest = String(localized: "workoutRun.rest", defaultValue: "Rest",
                                    comment: "Title of the run screen while resting between sets. Must not read like pausing the workout.")
    static func restOf(_ total: String) -> String { String(localized: "of \(total)") }
    static let lessRest = String(localized: "−15 s")
    static let moreRest = String(localized: "+15 s")
    static let lessRestLabel = String(localized: "15 seconds less rest")
    static let moreRestLabel = String(localized: "15 seconds more rest")
    static let skipRest = String(localized: "Skip rest")
    static let next = String(localized: "Next")
    static func accessibilityRestLeft(_ text: String) -> String { String(localized: "Rest, \(text) left") }

    // MARK: Notification (132i)

    static let restOverTitle = String(localized: "Rest is over")
    /// "Next: Goblet squat, set 2 of 3." The run already points at what comes next during a rest.
    static func restOverBody(_ run: WorkoutRun) -> String {
        guard let row = run.currentRow else { return String(localized: "Time for the next set.") }
        return String(localized: "Next: \(row.name), set \(String(run.currentSetNumber)) of \(String(row.item.sets)).")
    }

    // MARK: Summary and history (132m)

    static let setsSection = String(localized: "Sets")
    static let noteSaved = String(localized: "Time, heart rate and calories go to Apple Health. Sets, reps and weights stay in OpenCircuit.")
    static let noteLocalOnly = String(localized: "Sets, reps and weights stay in OpenCircuit.")
    static func partly(_ done: Int, of total: Int) -> String {
        String(localized: "\(String(done)) of \(String(total)) sets done")
    }

    /// "40 kg: 10, 10, 10", one group per weight in the order logged; sets without a weight list only
    /// their reps or seconds.
    static func setsLine(_ sets: [WorkoutLoggedSet], unit: WeightUnit) -> String {
        var groups: [(WorkoutWeight?, [String])] = []
        for set in sets {
            if let last = groups.last, last.0 == set.weight {
                groups[groups.count - 1].1.append(setAmount(set))
            } else {
                groups.append((set.weight, [setAmount(set)]))
            }
        }
        return groups.map { weight, amounts in
            let list = amounts.joined(separator: ", ")
            guard let weight else { return list }
            return String(localized: "\(WorkoutBuilderCopy.weightText(weight, unit: unit)): \(list)")
        }.joined(separator: "; ")
    }
}
