// Every word of the workout builder (#504, decision 131). Short and plain: no jargon, no praise, no
// health claims. Exercise names and steps are NOT here: they come from the bundled bank in the app's
// language (`ExerciseLibrary`). `WorkoutBuilderCopyTests` greps these keys for words the feature must
// never use (decision 131o).

import Foundation
import OpenCircuitKit

enum WorkoutBuilderCopy {
    // MARK: Activity card (131n)
    static let cardTitle = String(localized: "My workouts")
    static let textBoxPlaceholder = String(localized: "Describe a workout, like 40 min with dumbbells")
    static let textBoxLabel = String(localized: "Describe the workout you want")
    static let textBoxSubmit = String(localized: "Build from this")
    static let textBoxFootnote = String(localized: "Read on this iPhone by Apple Intelligence. Nothing is sent off your phone or saved.")
    static let build = String(localized: "Build workout")
    static let scratch = String(localized: "Start from scratch")
    static let seeAll = String(localized: "See all")
    static let noWorkoutsYet = String(localized: "No saved workouts yet. Build one, or start from scratch.")
    static let libraryMissing = String(localized: "The exercise list couldn't be loaded. Reinstalling the app brings it back.")

    // MARK: Builder (131d)
    static let builderTitle = String(localized: "New workout")
    static let editorTitle = String(localized: "Edit workout")
    static let cancel = String(localized: "Cancel")
    static let save = String(localized: "Save")
    static let shuffle = String(localized: "Shuffle")
    static let shuffleHint = String(localized: "Draws other exercises for the same options")
    static let chooseEquipment = String(localized: "Choose equipment")
    static let noEquipment = String(localized: "No equipment")
    static let equipmentTitle = String(localized: "Equipment")
    static let equipmentFootnote = String(localized: "Pick everything you have. Only exercises that use what you picked are chosen.")
    static let done = String(localized: "Done")
    static let focusTitle = String(localized: "Focus")
    static let emphasisTitle = String(localized: "Emphasis")
    static let noEmphasis = String(localized: "No emphasis")
    static let effortTitle = String(localized: "Effort")
    static let skipTitle = String(localized: "Skip areas")
    static let noAreas = String(localized: "No areas")
    static let optionsTitle = String(localized: "Options")
    static let skipFootnote = String(localized: "Leaves out exercises that load these areas. A filter only: it says nothing about whether an exercise suits you.")
    static let minutesTitle = String(localized: "Duration")
    static let needsGearLine = String(localized: "Choose your equipment to build a workout. No equipment is a choice too.")
    static let reading = String(localized: "Reading your request…")
    static let couldNotRead = String(localized: "Couldn't read that. Set it in Options.")
    static let lowRecoveryLine = String(localized: "Effort starts at easier because today's Recovery needs improvement.")
    static let replaceTitle = String(localized: "Replace your changes?")
    static let replaceMessage = String(localized: "This builds a new plan, and your changes to this one are lost.")
    static let replace = String(localized: "Replace")
    static let keepEditing = String(localized: "Keep my changes")
    /// 132p. One whole sentence per count; N other than 1 reads as the plural in every shipped language.
    static func onlyFit(_ n: Int) -> String {
        n == 1 ? String(localized: "Only 1 exercise fits your options.")
            : String(localized: "Only \(String(n)) exercises fit your options.")
    }
    static let estimateFootnote = String(localized: "Times are estimates from OpenCircuit's own defaults: 40 s a set, rests between sets, and a minute per exercise.")

    // MARK: Nothing fits
    static let nothingFitsTitle = String(localized: "Nothing fits these options")
    static func nothingFits(_ reason: NothingFitsReason) -> String {
        switch reason {
        case .equipment: return String(localized: "No exercise for this focus uses only the equipment you picked. Add equipment or change the focus.")
        case .skippedAreas: return String(localized: "The skipped areas leave out every exercise for this focus. Skip fewer areas or change the focus.")
        case .effort: return String(localized: "Only harder exercises fit. Set effort to harder to use them, or change the equipment.")
        }
    }

    // MARK: Editor rows
    static let addExercise = String(localized: "Add exercise")
    static let addWeight = String(localized: "Add weight")
    static let bodyweight = String(localized: "Bodyweight")
    static let swap = String(localized: "Swap")
    static let remove = String(localized: "Remove")
    static let moveUp = String(localized: "Move up")
    static let moveDown = String(localized: "Move down")
    static let noSwap = String(localized: "Nothing else fits this slot with these options.")
    static let swapTitle = String(localized: "Swap exercise")
    static let emptyPlan = String(localized: "No exercises yet. Add one to start.")
    static let unknownExercise = String(localized: "Not in this version's exercise list")
    static let nameField = String(localized: "Workout name")
    static let sets = String(localized: "Sets")
    static let reps = String(localized: "Reps")
    static let hold = String(localized: "Hold")
    static let rest = String(localized: "Rest")
    static let weight = String(localized: "Weight")
    static let weightFootnote = String(localized: "Leave empty for no weight. Saved when you leave the field.")
    static let exerciseInfo = String(localized: "About this exercise")
    /// VoiceOver names the exercise, so the rotor doesn't list eight identical buttons (review N1).
    static func about(_ exercise: String) -> String { String(localized: "About \(exercise)") }
    static func swap(_ exercise: String) -> String { String(localized: "Swap \(exercise)") }
    static func weightProblem(_ p: TypedValue.Problem) -> String {
        switch p {
        case .notANumber: return String(localized: "That isn't a number. The weight wasn't changed.")
        case .notPositive: return String(localized: "Enter a weight above zero, or leave it empty.")
        case .tooLarge: return String(localized: "That's over 500 kg. The weight wasn't changed.")
        }
    }
    static func repsProblem(_ p: TypedValue.Problem) -> String {
        switch p {
        case .notANumber: return String(localized: "Enter whole reps. The reps weren't changed.")
        case .notPositive: return String(localized: "Enter at least 1 rep.")
        case .tooLarge: return String(localized: "Enter at most 100 reps.")
        }
    }

    // MARK: Add exercise (131e)
    static let addTitle = String(localized: "Add exercise")
    static let suggested = String(localized: "Fits your options")
    static let allExercises = String(localized: "All exercises")
    static let searchPrompt = String(localized: "Search exercises")
    static let addAnyway = String(localized: "You can still add it.")
    static func mark(_ mark: AddMark, names: (String) -> String) -> String {
        switch mark {
        case .needs(let gear): return needs(gear)
        case .uses(let area): return uses(area)
        case .harder: return String(localized: "A harder exercise")
        case .sameKindAs(let id): return String(localized: "Like \(names(id)), already in the plan")
        }
    }

    // MARK: Saved workouts (131l)
    static let listTitle = String(localized: "My workouts")
    static let rename = String(localized: "Rename")
    static let duplicate = String(localized: "Duplicate")
    static let delete = String(localized: "Delete")
    static let edit = String(localized: "Edit")
    static let deleteTitle = String(localized: "Delete this workout?")
    static let deleteMessage = String(localized: "It's removed from this iPhone. This can't be undone.")
    static let renameTitle = String(localized: "Rename workout")
    static let unreadableNotice = String(localized: "Your saved workouts couldn't be read. The file was kept aside, and the list starts empty.")
    static let newerNotice = String(localized: "These workouts were saved by a newer version of OpenCircuit. Update the app to change them.")
    static let fullNotice = String(localized: "You have 200 saved workouts, the most this list holds. Delete one to save another.")
    static let saveFailed = String(localized: "The workout couldn't be saved. Try again.")
    static let copySuffix = String(localized: "copy")

    // MARK: Exercise page (131o)
    static let worked = String(localized: "Muscles worked")
    static let mainly = String(localized: "Mainly")
    static let also = String(localized: "Also")
    static let steps = String(localized: "Steps")
    static let notMedicalAdvice = String(localized: "General information, not medical advice.")
    static let pictureMissing = String(localized: "No picture for this exercise")
    static let pictureLabel = String(localized: "Picture of the exercise")
    static let animationLabel = String(localized: "Moving picture of the exercise")
    static let creditTitle = String(localized: "Pictures and steps")
    static let creditLine = String(localized: "From Open Exercises 3D, under the CC BY-SA 4.0 licence, not the app's licence. Some texts were changed by OpenCircuit.")
    static let creditSource = String(localized: "Open Exercises 3D on GitHub")
    static let creditLicence = String(localized: "CC BY-SA 4.0 licence")
    static let opensInSafari = String(localized: "Opens in Safari")

    // MARK: Sources & Methods entry (131p)
    static let sourcesTitle = String(localized: "Exercise pictures and steps")
    static let sourcesBody = String(localized: "The workout builder's pictures and exercise steps come from Open Exercises 3D (yupipi93), taken at one commit and kept in the app. They are under the CC BY-SA 4.0 licence, not under the app's licence. The pictures are unchanged. OpenCircuit chose the exercise names, starting from the source's, and wrote or corrected some step texts and translations, which are marked as changed. The body in the pictures builds on Z-Anatomy and BodyParts3D. The sets, reps, rests and times are OpenCircuit's own defaults, not published figures.")

    // MARK: Values
    static func focus(_ f: WorkoutFocus) -> String {
        switch f {
        case .fullBody: return String(localized: "Full body")
        case .upperBody: return String(localized: "Upper body")
        case .lowerBody: return String(localized: "Lower body")
        case .push: return String(localized: "Push")
        case .pull: return String(localized: "Pull")
        case .core: return String(localized: "Core")
        }
    }

    static func effort(_ e: WorkoutEffort) -> String {
        switch e {
        case .easier: return String(localized: "Easier")
        case .normal: return String(localized: "Normal")
        case .harder: return String(localized: "Harder")
        }
    }

    /// The emphasis in the Options row (decision 133f). Muscle words follow `muscle(_:)`; back and
    /// arms get their own keys ("Back" alone is the navigation word).
    static func emphasis(_ e: WorkoutEmphasis) -> String {
        switch e {
        case .chest: return muscle(.chest)
        case .back: return String(localized: "workoutEmphasis.back", defaultValue: "Back",
                                  comment: "The back muscles, as a workout emphasis")
        case .shoulders: return muscle(.shoulders)
        case .biceps: return muscle(.biceps)
        case .triceps: return muscle(.triceps)
        case .arms: return String(localized: "workoutEmphasis.arms", defaultValue: "Arms",
                                  comment: "Both arms' muscles, as a workout emphasis")
        case .quads: return muscle(.quads)
        case .hamstrings: return muscle(.hamstrings)
        case .glutes: return muscle(.glutes)
        }
    }

    /// The emphasis inside a workout's default name: "Lower body (hamstrings), dumbbells". Lower
    /// case where the language writes muscles lower case; German keeps its capitals.
    static func emphasisInName(_ e: WorkoutEmphasis) -> String {
        switch e {
        case .chest: return String(localized: "workoutEmphasisInName.chest", defaultValue: "chest",
                                   comment: "The chest, lower case, inside a workout name")
        case .back: return String(localized: "workoutEmphasisInName.back", defaultValue: "back",
                                  comment: "The back, lower case, inside a workout name")
        case .shoulders: return String(localized: "workoutEmphasisInName.shoulders", defaultValue: "shoulders",
                                       comment: "The shoulders, lower case, inside a workout name")
        case .biceps: return String(localized: "workoutEmphasisInName.biceps", defaultValue: "biceps",
                                    comment: "The biceps, lower case, inside a workout name")
        case .triceps: return String(localized: "workoutEmphasisInName.triceps", defaultValue: "triceps",
                                     comment: "The triceps, lower case, inside a workout name")
        case .arms: return String(localized: "workoutEmphasisInName.arms", defaultValue: "arms",
                                  comment: "The arms, lower case, inside a workout name")
        case .quads: return String(localized: "workoutEmphasisInName.quads", defaultValue: "front of thighs",
                                   comment: "The front of the thighs, lower case, inside a workout name")
        case .hamstrings: return String(localized: "workoutEmphasisInName.hamstrings", defaultValue: "hamstrings",
                                        comment: "The hamstrings, lower case, inside a workout name")
        case .glutes: return String(localized: "workoutEmphasisInName.glutes", defaultValue: "glutes",
                                    comment: "The glutes, lower case, inside a workout name")
        }
    }

    static func gear(_ g: Gear) -> String {
        switch g {
        case .dumbbells: return String(localized: "Dumbbells")
        case .barbell: return String(localized: "Barbell")
        case .kettlebell: return String(localized: "Kettlebell")
        case .bench: return String(localized: "Bench")
        case .bands: return String(localized: "Bands")
        case .pullUpBar: return String(localized: "Pull-up bar")
        case .cables: return String(localized: "Cables")
        case .machines: return String(localized: "Machines")
        }
    }

    /// The gear in a workout's default name: lower case after the focus.
    static func gearInName(_ g: Gear) -> String {
        switch g {
        case .dumbbells: return String(localized: "dumbbells")
        case .barbell: return String(localized: "barbell")
        case .kettlebell: return String(localized: "kettlebell")
        case .bench: return String(localized: "bench")
        case .bands: return String(localized: "bands")
        case .pullUpBar: return String(localized: "pull-up bar")
        case .cables: return String(localized: "cables")
        case .machines: return String(localized: "machines")
        }
    }

    static func needs(_ g: Gear) -> String {
        switch g {
        case .dumbbells: return String(localized: "Needs dumbbells")
        case .barbell: return String(localized: "Needs a barbell")
        case .kettlebell: return String(localized: "Needs a kettlebell")
        case .bench: return String(localized: "Needs a bench")
        case .bands: return String(localized: "Needs a band")
        case .pullUpBar: return String(localized: "Needs a pull-up bar")
        case .cables: return String(localized: "Needs cables")
        case .machines: return String(localized: "Needs a machine")
        }
    }

    static func area(_ a: BodyArea) -> String {
        switch a {
        case .shoulder: return String(localized: "Shoulder")
        case .knee: return String(localized: "Knee")
        case .lowerBack: return String(localized: "Lower back")
        case .wrist: return String(localized: "Wrist")
        case .hip: return String(localized: "Hip")
        case .neck: return String(localized: "Neck")
        case .elbow: return String(localized: "Elbow")
        case .ankle: return String(localized: "Ankle")
        }
    }

    static func uses(_ a: BodyArea) -> String {
        switch a {
        case .shoulder: return String(localized: "Uses the shoulder")
        case .knee: return String(localized: "Uses the knee")
        case .lowerBack: return String(localized: "Uses the lower back")
        case .wrist: return String(localized: "Uses the wrist")
        case .hip: return String(localized: "Uses the hip")
        case .neck: return String(localized: "Uses the neck")
        case .elbow: return String(localized: "Uses the elbow")
        case .ankle: return String(localized: "Uses the ankle")
        }
    }

    static func muscle(_ m: MuscleGroup) -> String {
        switch m {
        case .shoulders: return String(localized: "Shoulders")
        case .glutes: return String(localized: "Glutes")
        case .lowerBack: return String(localized: "Lower back")
        case .obliques: return String(localized: "Obliques")
        case .hamstrings: return String(localized: "Hamstrings")
        case .traps: return String(localized: "Upper back")
        case .quads: return String(localized: "Front of thighs")
        case .abs: return String(localized: "Abs")
        case .adductors: return String(localized: "Inner thighs")
        case .biceps: return String(localized: "Biceps")
        case .chest: return String(localized: "Chest")
        case .calves: return String(localized: "Calves")
        case .forearms: return String(localized: "Forearms")
        case .triceps: return String(localized: "Triceps")
        case .lats: return String(localized: "Lats")
        }
    }

    static func minutes(_ m: Int) -> String {
        String(localized: "\(String(m)) min")
    }

    static func seconds(_ s: Int) -> String {
        String(localized: "\(String(s)) s")
    }

    /// "3 × 10", "3 × 30 s", "4 × 10/8/6/6".
    static func setsLine(_ item: WorkoutItem) -> String {
        if let hold = item.holdSeconds {
            return String(localized: "\(String(item.sets)) × \(seconds(hold))")
        }
        if let perSet = item.perSetReps, !perSet.isEmpty {
            return String(localized: "\(String(item.sets)) × \(perSet.map(String.init).joined(separator: "/"))")
        }
        return String(localized: "\(String(item.sets)) × \(String(item.reps ?? 0))")
    }

    /// A row's weight as shown: "65/65/60 lb" for per-set weights (a set without one shows –),
    /// "Bodyweight" when the person said so, else the one weight.
    static func weightLine(_ item: WorkoutItem, unit: WeightUnit) -> String? {
        if item.bodyweight == true { return bodyweight }
        if let perSet = item.perSetWeights, perSet.contains(where: { $0 != nil }) {
            // Every weight in the app's display unit (review M4): a list written in mixed units
            // ("30 kg … 70 lb") must never show one number in the wrong unit.
            let values = perSet.map { w -> String in
                guard let w else { return "–" } // i18n: machine
                return unit.fromKilograms(w.kg).formatted(.number.precision(.fractionLength(0...1)))
            }.joined(separator: "/")
            return unit == .kg ? String(localized: "\(values) kg") : String(localized: "\(values) lb")
        }
        return item.weight.map { weightText($0, unit: unit) }
    }

    // MARK: The exact path (decision 135)

    static let textBoxPlaceholderNoModel = String(localized: "Paste or type a workout: exercises with sets and reps")
    static let textBoxFootnoteNoModel = String(localized: "A written list of exercises is built exactly as typed. Nothing is sent off your phone or saved.")
    static func tooLong(_ count: Int) -> String {
        String(localized: "That's \(String(count)) characters; the box fits \(String(ExactWorkoutText.maxCharacters)). Shorten the message.")
    }
    static func tooLongForModel(_ count: Int) -> String {
        String(localized: "That's \(String(count)) characters; a description fits \(String(WorkoutRequestReadingGlue.maxCharacters)). A written list of exercises with sets and reps can be longer.")
    }
    static let unmatchedPickHint = String(localized: "Tap the arrows to pick the exercise it means.")
    static let closestMatches = String(localized: "Closest matches")
    static let pickTitle = String(localized: "Pick exercise")
    static func setField(_ n: Int) -> String { String(localized: "Set \(String(n))") }
    static let differentWeightsFootnote = String(localized: "Each set has its own weight. Leave one empty for no weight.")
    static let differentRepsFootnote = String(localized: "Each set has its own reps.")

    /// One notice line (decision 135h, 135l): how the text was read, shown under the title.
    static func notice(_ n: ExactWorkoutMatch.Notice) -> String {
        func value(_ v: Double) -> String { v.formatted(.number.precision(.fractionLength(0...1))) }
        switch n {
        case .clamped(let row, let field, let from, let to):
            let what: String
            switch field {
            case .sets: what = String(localized: "sets")
            case .reps: what = String(localized: "reps")
            case .hold: what = String(localized: "hold seconds")
            case .rest: what = String(localized: "rest seconds")
            case .weight: what = String(localized: "weight")
            }
            return String(localized: "\(row): \(what) \(value(from)) is outside the app's range, saved as \(value(to)).")
        case .repRange(let row, let lower, let upper):
            return String(localized: "\(row): the app stores one rep target, so \(String(lower))-\(String(upper)) was saved as \(String(lower)).")
        case .generalRestRange(let lower, let upper):
            return String(localized: "Rests written as \(String(lower))-\(String(upper)) s: rows without their own rest use \(String(lower)) s.")
        case .unread(let row, let fragment):
            if row.isEmpty { return String(localized: "Couldn't read “\(fragment)”, so it wasn't used.") }
            return String(localized: "\(row): couldn't read “\(fragment)”, so it wasn't used.")
        case .countMismatch(let stated, let built):
            return String(localized: "The message says \(String(stated)) exercises; \(String(built)) were read. Check the list.")
        case .perSetCountMismatch(let row):
            return String(localized: "\(row): the per-set list doesn't match the number of sets.")
        case .supersets:
            return String(localized: "Supersets (A1/A2) are built as single exercises, in order.")
        case .multipleDays(let days):
            return String(localized: "The message has \(String(days)) days; all were built into this one workout.")
        case .ambiguousNumber(let row, let text):
            return String(localized: "\(row): “\(text)” was read as a thousands figure, not a decimal. Check the weight.")
        case .assumedRest(let row, let text):
            return String(localized: "\(row): “\(text)” was read as the rest between sets.")
        }
    }

    /// "and N more" under the first two notices (round 2): they never bury the plan.
    static func moreNotices(_ n: Int) -> String {
        String(localized: "and \(String(n)) more")
    }
    static let moreNoticesHint = String(localized: "Shows the remaining notices about how the text was read.")

    static func restLine(_ seconds: Int) -> String {
        String(localized: "Rest \(self.seconds(seconds))")
    }

    static func weightText(_ weight: WorkoutWeight, unit: WeightUnit) -> String {
        let value = unit.fromKilograms(weight.kg).formatted(.number.precision(.fractionLength(0...1)))
        return unit == .kg ? String(localized: "\(value) kg") : String(localized: "\(value) lb")
    }

    static func weightField(_ unit: WeightUnit) -> String {
        unit == .kg ? String(localized: "Weight, kg") : String(localized: "Weight, lb")
    }

    /// The default name: focus, emphasis and gear ("Lower body (hamstrings), dumbbells").
    static func defaultName(_ request: WorkoutRequest?) -> String {
        guard let request else { return String(localized: "My workout") }
        var focusName = focus(request.focus)
        if let emphasis = request.emphasis {
            focusName = String(localized: "workoutName.focusWithEmphasis",
                               defaultValue: "\(focusName) (\(emphasisInName(emphasis)))",
                               comment: "A workout name's focus with its emphasis in brackets")
        }
        let gear = (request.gear ?? []).sorted()
        let gearText: String
        switch gear.count {
        case 0: gearText = String(localized: "no equipment")
        case 1: gearText = gearInName(gear[0])
        case 2: gearText = String(localized: "\(gearInName(gear[0])) and \(gearInName(gear[1]))")
        default: gearText = String(localized: "mixed equipment")
        }
        return String(localized: "\(focusName), \(gearText)")
    }

    /// A saved workout's second line: "Exercises: 6 · about 40 min" (no plural form needed).
    static func summary(exercises: Int, minutes: Int) -> String {
        String(localized: "Exercises: \(String(exercises)) · about \(String(minutes)) min")
    }

    static func aboutMinutes(_ m: Int) -> String {
        String(localized: "About \(String(m)) min")
    }

    /// The line under the title: "About 40 min · Skips: Shoulder".
    static func planLine(minutes: Int, skipped: Set<BodyArea>) -> String {
        guard !skipped.isEmpty else { return aboutMinutes(minutes) }
        return "\(aboutMinutes(minutes)) · \(skips(skipped))" // i18n: machine
    }

    static func skips(_ areas: Set<BodyArea>) -> String {
        String(localized: "Skips: \(areaList(areas))")
    }

    static func areaList(_ areas: Set<BodyArea>) -> String {
        areas.sorted().map(area).joined(separator: ", ")
    }

    static func gearList(_ gear: Set<Gear>) -> String {
        gear.sorted().map(self.gear).joined(separator: ", ")
    }

    static let accessibilityBuild = String(localized: "Opens the options for a new workout")
    static let accessibilityBuildFromText = String(localized: "Builds a workout from what you typed above")
    static let accessibilityOpen = String(localized: "Opens the workout to change it")
}
