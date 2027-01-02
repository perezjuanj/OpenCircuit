// One test per finding of the independent review of e6ed9a06 (reports/review-workout-exact.md):
// blockers N1-N4, should-fixes M1-M5, and the small nits worth doing. Each test names its item.
import XCTest
@testable import OpenCircuitKit

final class ExactWorkoutReviewFixTests: XCTestCase {
    private static let bank = WorkoutBuilderFixture.exercises

    private func built(_ message: String, language: ExerciseLanguage = .en,
                       fallback: WeightUnit = .lb) -> ExactWorkoutMatch.Output {
        ExactWorkoutMatch.build(ExactWorkoutText.parse(message), bank: Self.bank,
                                language: language, fallbackUnit: fallback)
    }

    private func noticeTexts(_ out: ExactWorkoutMatch.Output) -> [String] {
        out.notices.map { String(describing: $0) }
    }

    // MARK: N1 — thousands separators in weights

    func testN1DigitCommaThreeDigitsIsAThousandsWeightAndSaid() {
        let out = built("Leg press 3x10 at 1,000 lb")
        let item = out.items.first
        XCTAssertEqual(item?.weight, WorkoutWeight(kg: WeightUnit.lb.toKilograms(1000), unit: .lb),
                       "1,000 lb is one thousand pounds, never 1 lb")
        XCTAssertEqual(out.notices.filter {
            if case .ambiguousNumber = $0 { return true }; return false
        }.count, 1, "the two readings exist, so the choice is said")
    }

    func testN1DotThousandsInKilogramsReadsTheSameWay() {
        let out = built("Prensa de piernas 3x10 con 1.000 kg", language: .es, fallback: .kg)
        // 1.000 kg reads as one thousand (then the app's 500 kg cap clamps it, said in a notice):
        // the proof is the clamp's FROM value — a decimal reading would have been 1 kg, no clamp.
        let clampedFrom = out.notices.compactMap { n -> Double? in
            if case .clamped(_, .weight, let from, _) = n { return from }
            return nil
        }
        XCTAssertEqual(clampedFrom, [1000])
        XCTAssertFalse(out.notices.filter {
            if case .ambiguousNumber = $0 { return true }; return false
        }.isEmpty)
    }

    func testN1DigitCommaOneDigitStaysADecimalWithNoNotice() {
        let out = built("Curl 3x12 at 12,5 kg", fallback: .kg)
        XCTAssertEqual(out.items.first?.weight, WorkoutWeight(kg: 12.5, unit: .kg))
        XCTAssertTrue(out.notices.filter {
            if case .ambiguousNumber = $0 { return true }; return false
        }.isEmpty, "12,5 has one reading: a decimal")
    }

    func testN1CommaSeparatedLadderStaysAList() {
        let out = built("Bench 135x5, 155x5, 175x3")
        let weights = out.items.first?.perSetWeights?.compactMap { $0.map { WeightUnit.lb.fromKilograms($0.kg) } }
        XCTAssertEqual(weights, [135, 155, 175], "135,155,175 is three weights, never 135155 of anything")
    }

    // MARK: N2 — superset markers

    func testN2SupersetMarkersAreStrippedAndSaidOnce() {
        let out = built("A1 Bench press 3x10, A2. Barbell row 3x10")
        XCTAssertEqual(out.items.count, 2)
        XCTAssertEqual(out.items.first?.exerciseId, "wger-73")
        XCTAssertNil(out.items.first?.weight, "the 1 in A1 is a marker, never a weight of 1 or 2")
        XCTAssertEqual(out.items.last?.exerciseId, "wger-83")
        XCTAssertEqual(out.notices.filter { if case .supersets = $0 { return true }; return false }.count, 1,
                       "one notice says supersets are built as single exercises")
    }

    // MARK: N3 — minute holds

    func testN3MinuteHoldIsSixtySecondsNotOneRep() {
        let out = built("Plank 3 x 1 min")
        let item = out.items.first
        XCTAssertEqual(item?.holdSeconds, 60)
        XCTAssertEqual(item?.sets, 3)
        XCTAssertNil(item?.reps, "1 min is a hold, never 1 rep")
    }

    // MARK: N4 — RPE numbers are never weights

    func testN4RPEAfterTheNumberIsNeverAWeight() {
        let out = built("Squat 3x10 @ 9 RPE")
        XCTAssertNil(out.items.first?.weight, "@ 9 RPE is an effort, not 9 lb")
        XCTAssertEqual(noticeTexts(out).filter { $0.lowercased().contains("rpe") }.count, 1)
    }

    func testN4RPEBeforeTheNumberIsNeverAWeightEither() {
        let out = built("Dumbbell shoulder press 3x8-10 @ RPE 8")
        XCTAssertNil(out.items.first?.weight)
        XCTAssertEqual(noticeTexts(out).filter { $0.lowercased().contains("rpe") }.count, 1,
                       "said once, not twice")
    }

    // MARK: M1 — plain "dips" stays unmatched, with the bank's dips as picks

    func testM1BareDipsStaysUnmatchedWithBothDipsAsPicks() {
        let out = built("dips 3x10")
        XCTAssertTrue(out.items.first?.exerciseId.hasPrefix(ExactWorkoutMatch.typedIdPrefix) == true,
                      "plain dips is ambiguous between floor and bench dips")
        let picks = ExactWorkoutMatch.closest(to: "dips", bank: Self.bank, language: .en).map(\.id)
        XCTAssertTrue(picks.contains("wger-1000"), "Floor dip is a pick")
        XCTAssertTrue(picks.contains("everkinetic-910"), "Bench dip is a pick")
    }

    func testM1FloorOrBenchDipsMatchTheirExercise() {
        XCTAssertEqual(built("floor dips 3x10").items.first?.exerciseId, "wger-1000")
        XCTAssertEqual(built("bench dips 3x10").items.first?.exerciseId, "everkinetic-910")
    }

    // MARK: M2 — every alias key can fire

    func testM2EveryAliasKeyCanFire() {
        for (key, id) in ExactWorkoutMatch.aliases {
            XCTAssertEqual(ExactWorkoutMatch.aliasId(for: key), id,
                           "alias key “\(key)” must fire after normalising (review M2)")
        }
    }

    func testM2EveryAliasIdExistsInTheBankOrIsAKnownAbsence() {
        // wger-1186: upstream has no one-arm row; the alias is future-proofing (steer 2026-12-30).
        let known: Set<String> = ["wger-1186"]
        let ids = Set(Self.bank.map(\.id))
        for (key, id) in ExactWorkoutMatch.aliases where !ids.contains(id) {
            XCTAssertTrue(known.contains(id), "alias “\(key)” points at \(id), which the bank lacks")
        }
    }

    // MARK: M3 — plurals match like their singular

    func testM3PluralsMatchLikeTheSingular() {
        for (plural, singular) in [("squats", "squat"), ("deadlifts", "deadlift"), ("rows", "row"),
                                   ("chin ups", "chin up"), ("leg curls", "leg curl"),
                                   ("tricep extensions", "tricep extension")] {
            let p = built("\(plural) 3x10").items.first?.exerciseId
            let s = built("\(singular) 3x10").items.first?.exerciseId
            let pTyped = p?.hasPrefix(ExactWorkoutMatch.typedIdPrefix) == true
            let sTyped = s?.hasPrefix(ExactWorkoutMatch.typedIdPrefix) == true
            if sTyped {
                XCTAssertTrue(pTyped, "“\(plural)” must stay unmatched exactly like “\(singular)”")
            } else {
                XCTAssertEqual(p, s, "“\(plural)” must match the same exercise as “\(singular)”")
            }
        }
    }

    // MARK: M4 — one string's indices in calledName; headings never leak into names

    func testM4CalledNameSurvivesFoldedLengthChanges() {
        // ß folds to ss, so the folded string is LONGER: the name's indices must come from the
        // original string alone.
        let text = "Straße Straße Straße workout called \"Push A\": squats 3x10"
        let found = ExactWorkoutText.calledName(in: text)
        XCTAssertEqual(found?.0, "Push A")
    }

    func testM4HeadingBeforeADashNeverLeaksIntoTheRowName() {
        let out = built("Push day - bench press 4x8")
        XCTAssertEqual(out.name, "Push day")
        XCTAssertEqual(out.items.first?.exerciseId, "wger-73")
        XCTAssertFalse(out.items.first?.savedName.lowercased().contains("push day") == true)
    }

    func testM4CalledNameNeverLeaksTheWordWorkoutIntoRowOne() {
        let out = built("Workout called \"X\": squats 3x10")
        XCTAssertEqual(out.name, "X")
        XCTAssertEqual(out.items.count, 1)
        XCTAssertEqual(out.items.first?.exerciseId, "everkinetic-485")
        XCTAssertFalse(out.items.first?.savedName.lowercased().contains("workout") == true)
    }

    // MARK: M5 — a logged weight clears a stated bodyweight

    private func bodyweightItem() -> WorkoutItem {
        var item = WorkoutItem(exerciseId: "wger-1951", savedName: "Squat", sets: 3, reps: 15,
                               holdSeconds: nil, restSeconds: 60, weight: nil)
        item.bodyweight = true
        return item
    }

    func testM5ALoggedWeightAboveZeroClearsTheBodyweightFlag() {
        let item = bodyweightItem()
        let workout = SavedWorkout(name: "Legs", createdAt: .distantPast, savedAt: .distantPast,
                                   request: nil, items: [item])
        let logged = WorkoutLoggedSet(rowId: item.id, exerciseId: item.exerciseId, name: item.savedName,
                                      setNumber: 1, reps: 15, seconds: nil,
                                      weight: WorkoutWeight(kg: WeightUnit.lb.toKilograms(25), unit: .lb),
                                      at: Date(timeIntervalSince1970: 1100))
        let entry = WorkoutSetLogEntry(device: .ring, workoutStart: Date(timeIntervalSince1970: 1000),
                                       savedWorkoutId: workout.id, savedWorkoutName: workout.name,
                                       planned: workout.items, sets: [logged],
                                       updatedAt: Date(timeIntervalSince1970: 2000))
        let updated = WorkoutSetLogs.carryWeights(entry, into: workout)
        XCTAssertEqual(updated?.items.first?.weight?.kg ?? 0, WeightUnit.lb.toKilograms(25), accuracy: 0.001)
        XCTAssertNil(updated?.items.first?.bodyweight,
                     "a real weight was logged, so the stated-bodyweight flag no longer holds (M5)")
    }

    func testM5NoLoggedWeightKeepsTheBodyweightFlag() {
        let item = bodyweightItem()
        let workout = SavedWorkout(name: "Legs", createdAt: .distantPast, savedAt: .distantPast,
                                   request: nil, items: [item])
        let logged = WorkoutLoggedSet(rowId: item.id, exerciseId: item.exerciseId, name: item.savedName,
                                      setNumber: 1, reps: 15, seconds: nil, weight: nil,
                                      at: Date(timeIntervalSince1970: 1100))
        let entry = WorkoutSetLogEntry(device: .ring, workoutStart: Date(timeIntervalSince1970: 1000),
                                       savedWorkoutId: workout.id, savedWorkoutName: workout.name,
                                       planned: workout.items, sets: [logged],
                                       updatedAt: Date(timeIntervalSince1970: 2000))
        let updated = WorkoutSetLogs.carryWeights(entry, into: workout)
        XCTAssertNotEqual(updated?.items.first?.bodyweight, false)
        XCTAssertTrue(updated == nil || updated?.items.first?.bodyweight == true,
                      "nothing was logged with a weight, so the row stays bodyweight")
    }

    // MARK: Nits — typedId hash, 3x5+, all-nil per-set weights

    func testNitTypedIdStaysCleanForShortNamesAndSplitsLongTwins() {
        XCTAssertEqual(ExactWorkoutMatch.typedId(for: "Chin ups"), "typed-chin-ups")
        let a = ExactWorkoutMatch.typedId(for: "single arm cable crossover from the low pulley left side")
        let b = ExactWorkoutMatch.typedId(for: "single arm cable crossover from the low pulley right side")
        XCTAssertNotEqual(a, b, "texts sharing the first 40 slug characters stay distinct")
        XCTAssertTrue(a.hasPrefix(ExactWorkoutMatch.typedIdPrefix))
    }

    func testNitAmrapPlusIsSaidNeverDropped() {
        let out = built("squat 3x5+")
        XCTAssertEqual(out.items.first?.reps, 5)
        XCTAssertTrue(noticeTexts(out).contains { $0.contains("+") }, "the + was written; dropping it is silent")
    }

    func testNitAllNilPerSetWeightsCollapseToNil() {
        let out = built("Leg press 3x10/8/6")
        XCTAssertEqual(out.items.first?.perSetReps, [10, 8, 6])
        XCTAssertNil(out.items.first?.perSetWeights,
                     "no weights were written per set, so the file can stay version 1")
    }

    // MARK: The kind check — a number next to a unit word is only ever that kind

    func testAUnitWordPinsItsNumbersKind() {
        let out = built("bench 3x10 at 977 lb, rest 73s, plank 2 x 50 sec, squat 4x11 @ 9 RPE")
        let weights = out.items.compactMap { $0.weight.map { WeightUnit.lb.fromKilograms($0.kg) } }
            + out.items.flatMap { ($0.perSetWeights ?? []).compactMap { $0.map { WeightUnit.lb.fromKilograms($0.kg) } } }
        XCTAssertEqual(weights, [977], "977 lb is the only weight; 73, 50, 9 and 11 never are")
        XCTAssertEqual(out.items.first?.restSeconds, 73)
        XCTAssertEqual(out.items.map(\.holdSeconds), [nil, 50, nil])
        XCTAssertEqual(out.items.last?.sets, 4)
        XCTAssertEqual(out.items.last?.reps, 11)
    }

    // MARK: Round 3 — the delta review of 94c10e32

    func testN5APercentageIsNeverAWeight() {
        let out = built("Squat 3x8 @ 70%")
        XCTAssertEqual(out.items.count, 1)
        XCTAssertNil(out.items.first?.weight, "70% is an intensity, never 70 lb")
        XCTAssertEqual(out.items.first?.sets, 3)
        XCTAssertEqual(out.items.first?.reps, 8)
        let fragments = out.notices.compactMap { n -> String? in
            if case .unread(_, let f) = n { return f }
            return nil
        }
        XCTAssertTrue(fragments.contains { $0.contains("70%") }, "the percentage is said: \(out.notices)")
    }

    func testN5PercentWithoutTheAtWordToo() {
        let out = built("deadlift 5x3 80%")
        XCTAssertNil(out.items.first?.weight)
        XCTAssertTrue(noticeTexts(out).contains { $0.contains("80%") })
    }

    func testS0WeightNoticesSortBeforeLeftoverText() {
        let out = built("Warm up 5 min easy, mobility drills 2 min, Bench 3x10 at 1,000 lb")
        XCTAssertGreaterThan(out.notices.count, 2, "several notices: \(out.notices)")
        guard case .ambiguousNumber = out.notices.first else {
            return XCTFail("the weight-affecting notice shows first, not folded: \(out.notices)")
        }
        // The warm-up and mobility leftovers follow behind the value notice.
        if case .unread = out.notices.first {
            XCTFail("leftover text must not outrank the weight notice")
        }
    }

    func testS1ProseAfterRealRowsBecomesANoticeNotARow() {
        let out = built("Bench 3x10, last week was 3x8 at 80")
        XCTAssertEqual(out.items.count, 1, "rows: \(out.items.map(\.savedName))")
        XCTAssertEqual(out.items.first?.sets, 3)
        XCTAssertEqual(out.items.first?.reps, 10)
        let fragments = out.notices.compactMap { n -> String? in
            if case .unread(_, let f) = n { return f }
            return nil
        }
        XCTAssertTrue(fragments.contains { $0.contains("last week was") && $0.contains("80") },
                      "the prose part is said whole, numbers included: \(out.notices)")
    }

    func testS1AListLineWithAnUnknownExerciseStaysARow() {
        let out = built("Bench 3x10\nZercher carry hold 3x8 at 80 lb")
        XCTAssertEqual(out.items.count, 2, "rows: \(out.items.map(\.savedName))")
        XCTAssertTrue(out.items[1].exerciseId.hasPrefix(ExactWorkoutMatch.typedIdPrefix))
        XCTAssertEqual(out.items[1].weight, WorkoutWeight(kg: WeightUnit.lb.toKilograms(80), unit: .lb))
    }

    func testS2OverlappingFragmentsMergeIntoTheLongest() {
        let out = built("machine row 3x10 stack 8 stack")
        let stackFragments = out.notices.compactMap { n -> String? in
            if case .unread(_, let f) = n, f.lowercased().contains("stack") { return f }
            return nil
        }
        XCTAssertEqual(stackFragments.count, 1, "one merged notice, the longest: \(stackFragments)")
        XCTAssertTrue(stackFragments.first?.contains("8") == true)
    }

    /// The equipment written beside a short name picks that version, or none: "DB RDL" was built as the
    /// barbell one without a word.
    func testWrittenEquipmentNeverBecomesOtherEquipment() throws {
        func match(_ text: String) -> Exercise? {
            guard let entry = ExactWorkoutText.parse(text + " 3x10").entries.first else { return nil }
            return ExactWorkoutMatch.match(entry, bank: Self.bank)
        }
        for (text, id) in [("DB RDL", "wger-1652"), ("BB RDL", "wger-507"), ("RDL", "wger-507"), ("RDL (dumbbells)", "wger-1652")] {
            XCTAssertEqual(match(text)?.id, id, text)
        }
        XCTAssertEqual(match("DB incline bench press")?.name(in: .en), "Incline dumbbell press")
        XCTAssertEqual(match("Incline bench press (dumbbells)")?.name(in: .en), "Incline dumbbell press")
        XCTAssertNil(match("KB RDL"))
        // Every short name with every kind of equipment, before it and in brackets.
        let words: [(String, Gear)] = [("dumbbell", .dumbbells), ("barbell", .barbell), ("kettlebell", .kettlebell),
                                       ("cable", .cables), ("band", .bands), ("machine", .machines)]
        for key in ExactWorkoutMatch.normalizedAliases.keys {
            // A short name that says its own equipment ("rope pushdown") keeps it.
            guard !key.split(separator: " ").contains(where: { ["cable", "rope", "corda"].contains(String($0)) }) else { continue }
            for (word, gear) in words {
                for text in ["\(word) \(key)", "\(key) (\(word))"] {
                    if let exercise = match(text) {
                        XCTAssertTrue(exercise.gear.contains(gear), "\(text) -> \(exercise.name(in: .en))")
                    }
                }
            }
        }
    }

    /// The sentence before the list is not a warning, unless it says something the list doesn't.
    func testTheOpeningSentenceIsNoWarning() {
        let list = "\n\n1. Bench press 3x10 at 50 lb\n2. Barbell row 3x10 at 60 lb"
        for opening in ["Create a full body strength workout called “Monday A” with these 2 exercises, all with 45-75 second rests:",
                        "Here is a push workout for today:", "Build me this routine:", "Erstelle ein Training mit diesen 2 Übungen:",
                        "Crea un entrenamiento con estos 2 ejercicios:"] {
            for text in [opening + list, (opening + list).replacingOccurrences(of: "\n", with: " ")] {
                let out = built(text)
                XCTAssertEqual(out.items.count, 2, text)
                XCTAssertFalse(out.notices.contains { if case .unread = $0 { return true }; return false }, "\(text): \(out.notices)")
            }
        }
        // These say something the plan leaves out.
        for opening in ["Build this workout but skip the shoulders:", "A light workout, my knee hurts:", "Superset workout with tempo work:",
                        "Workout for 45 minutes at RPE 8:", "Standing one arm hammer curl"] {
            XCTAssertFalse(built(opening + list).notices.isEmpty, opening)
        }
    }

    /// Chatter around a pasted list is no warning; anything the plan may be missing still is.
    func testChatterAroundTheListIsNoWarning() {
        func leftovers(_ text: String) -> [String] {
            built(text).notices.compactMap { if case .unread(_, let f) = $0 { return f }; return nil }
        }
        let list = "Bench press 3x10 at 50 lb\n"
        for line in ["Let me know if you want any changes to this!", "Enjoy your workout and stay hydrated!",
                     "Keep your elbows tucked and control the weight", "Would you like me to add a warm up?",
                     "Sag mir Bescheid, wenn du etwas ändern willst!", "Dime si quieres cambiar algo"] {
            XCTAssertEqual(leftovers(list + line), [], line)
        }
        XCTAssertEqual(leftovers("Here's your Push Day!\n\n" + list), [])
        for line in ["Hammer curl", "Zottman curl", "Nordics", "Standing one arm hammer curl with dumbbells",
                     "Skip anything overhead because my shoulder hurts", "Finish with 10 minutes on the bike"] {
            XCTAssertFalse(leftovers(list + line).isEmpty, line)
        }
    }
}
