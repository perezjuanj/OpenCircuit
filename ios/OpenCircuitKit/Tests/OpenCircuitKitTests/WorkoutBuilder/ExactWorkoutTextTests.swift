// The exact-path corpus (#504, decision 135): written BEFORE the parser was tuned. Every message here
// is invented for the test (no real person's words or weights). One table drives the path rule
// (135a) on both sides; the format tests pin every supported shape from the brief: numbered, bulleted,
// one per line, comma or semicolon separated, run-on lines, 3x10 / 3 × 10 / 3 sets x 10 reps /
// 3 sets of 10 / 10 reps x 3 sets / 4x30s / 3 x 45 sec, rep ranges, per-set reps, weights in lb and kg
// with @ and decimals (point and comma), bodyweight, each/per hand, per-set weights three ways, rest as
// 90s / 90 sec / 1:30 / 2 min, a general rest, names from called/named/a heading in straight or curly
// quotes, every dash kind, and the guards: "these 7 exercises" and "set 3" are never sets, reps or a
// weight. All six app languages (en, de, es, fr, it, pt-BR).

import XCTest
@testable import OpenCircuitKit

final class ExactWorkoutTextTests: XCTestCase {

    // MARK: - The path rule (135a), both sides

    /// Messages that MUST take the exact path: at least one entry with a name and sets and/or reps.
    static let exactMessages: [String] = [
        // en, minimal and variants
        "bench press 3x10",
        "bench press 3 x 10",
        "bench press 3 × 10",
        "Bench press — 3 sets x 10 reps",
        "3 sets of 10 squats",
        "goblet squat, 10 reps x 3 sets at 16 kg",
        "wall sit 4x30s",
        "plank 3 x 45 sec",
        "pull-ups 3x8-12",
        "incline dumbbell press 4 sets x 10/8/6/6 reps at 30 kg",
        "deadlift 5x5 @ 100 kg, rest 3 min",
        "dumbbell curl 3 × 12 at 12,5 kg",
        "lateral raises 3x15 at 8 lb each",
        "kettlebell swing 3x15 at 24 kg per hand",
        "bench press 3x10 65/65/60 lb",
        "dumbbell shoulder press 3x8: set 1-2 at 40 lb, set 3 at 35 lb",
        "barbell row 3x8: set 1 at 45 kg, sets 2-3 at 40 kg",
        "squat 3x5, rest 1:30",
        "crunch 3x15, 2 min rest",
        "push-up 3x12, 90 sec rest",
        "4 sets of deadlifts at 120 kg",
        "lunges 12 reps",
        "bench press 3x5 at 80 kg; barbell row 3x8 at 60 kg; plank 2x60s",
        "push-ups 3x15, crunches 3x20, wall sit 3x45 sec",
        "- Dumbbell row 3x10 at 24 kg\n- Lateral raise 3x15 at 8 kg\n- Crunch 3x20",
        "Leg Day:\nbarbell back squat 5x5 at 90 kg\nDumbbell Romanian deadlift 3x10 at 60 kg\nleg press 3x12",
        "1) push-up 3x12 2) crunch 3x20",
        "1. face pull (cable) 3x14 at 42 lb 2. hammer curl 3x9 at 20 lb 3. tricep pushdown 3x14 at 33.5 lb",
        "named 'Quick Pump': hammer curl 3x12 at 15 lb, rope pushdown 3x12 at 40 lb",
        "a workout called “Monday A” with bicycle crunch 3x16 and side plank 3 x 40 sec",
        "Zottman carry 3x10 at 20 lb",
        "leg press 12 sets x 200 reps at 9000 kg, rest 20 min",
        "chest-supported row – 3 sets x 8 reps at 40 lb",
        "bench dip 3x12, bodyweight",
        // de
        "Kniebeugen 3x10 mit 60 kg, 90s Pause",
        "Bankdrücken — 3 Sätze x 8 Wdh: Satz 1-2 mit 40 kg, Satz 3 mit 35 kg, 90s Pause",
        "3 Sätze à 10 Liegestütze, Pause 60 s",
        "Plank 3 x 45 Sek",
        // es
        "Press de banca 3 series de 10 con 60 kg, descanso 90 s",
        "Remo con barra 3x8: serie 1-2 con 40 kg, serie 3 con 35 kg",
        "Sentadilla goblet 3 series de 12 con 16 kg, descanso 2 min",
        // fr
        "Développé couché 3 séries de 10 à 60 kg, repos 90 s",
        "Tractions 3x8-12, repos 2 min",
        "Curl marteau 3 séries de 12 à 10 kg",
        // it
        "Panca piana 3 serie da 10 a 60 kg, riposo 90 s",
        "Stacco da terra 5x5 a 100 kg, recupero 3 min",
        "Crunch bicicletta 3x12/10/8",
        // pt
        "Supino reto 3 séries de 10 com 60 kg, descanso de 90 s",
        "1. Rosca martelo 3x12 com 10 kg 2. Tríceps corda 3x12 com 20 kg",
        "Prancha 3 x 45 seg",
    ]

    /// Messages that must NOT take the exact path: no entry with numbers (they stay with the reader).
    static let notExactMessages: [String] = [
        "Upper body with rows and pull ups",
        "chest day",
        "40 min full body with dumbbells, harder",
        "I'm tired, something light today, skip the knees",
        "Build me a pull workout",
        "30 minutes, no equipment",
        "I did bench press yesterday and my chest hurts",
        "Do 10 more minutes than last time",
        "a workout with these 7 exercises", // an exercise count is not sets
        "Ein Ganzkörper-Workout mit Kurzhanteln, 45 Minuten",
        "Entrenamiento de piernas en 30 minutos",
        "Quelque chose pour le dos, 20 minutes",
        "Allenamento per la schiena, 30 minuti",
        "Treino de corpo inteiro amanhã às 7",
        "",
        "   \n  ",
    ]

    func testExactMessagesTakeTheExactPath() {
        for message in Self.exactMessages {
            XCTAssertTrue(ExactWorkoutMatch.isExact(message, bank: WorkoutBuilderFixture.exercises),
                          "should be exact: \(message)")
        }
    }

    func testOtherMessagesStayWithTheReader() {
        // The app routes with the vocabulary-aware check (round 2): an entry whose name holds no
        // word the bank or aliases know ("Do 10 more minutes…") is a description.
        for message in Self.notExactMessages {
            XCTAssertFalse(ExactWorkoutMatch.isExact(message, bank: WorkoutBuilderFixture.exercises),
                           "should NOT be exact: \(message)")
        }
    }

    // MARK: - The reference shape: a 7-entry message like the one that failed, different numbers

    /// Same structure as the reported message (intro with a name, a count and a general rest range;
    /// numbered rows; em-dashes; per-set weights two ways; a decimal; a bodyweight row) with invented
    /// numbers and a different name.
    static let referenceMessage = """
    Create an upper body strength workout called “Push A” with these 7 exercises, all with 45-75 second rests:

    1. Shoulder Press (dumbbells) — 3 sets x 8 reps: set 1-2 at 40 lb, set 3 at 35 lb, 75s rest
    2. Chest Supported Row (dumbbells) — 3 sets x 8 reps: set 1 at 45 lb, sets 2-3 at 40 lb, 75s rest
    3. Bench Press (dumbbells) — 3 sets x 8 reps at 50 lb, 75s rest
    4. Face Pull (cable) — 3 sets x 14 reps at 42 lb, 45s rest
    5. Hammer Curl (dumbbells) — 3 sets x 9 reps at 20 lb, 45s rest
    6. Tricep Pushdown (cable) — 3 sets x 14 reps at 33.5 lb, 45s rest
    7. Bicycle Crunch (bodyweight) — 3 sets x 16 reps, 45s rest
    """

    /// The same message flattened to one line, as a paste that lost its line breaks.
    static var referenceFlattened: String {
        referenceMessage.split(whereSeparator: \.isNewline).joined(separator: " ")
    }

    private func checkReference(_ draft: ExactWorkoutText.Draft) {
        XCTAssertEqual(draft.name, "Push A")
        XCTAssertEqual(draft.statedCount, 7)
        XCTAssertEqual(draft.restSeconds, 45)
        XCTAssertEqual(draft.restUpperSeconds, 75)
        XCTAssertEqual(draft.entries.count, 7)
        guard draft.entries.count == 7 else { return }
        let e = draft.entries
        // Order and names as written.
        XCTAssertTrue(e[0].text.localizedCaseInsensitiveContains("shoulder press"))
        XCTAssertTrue(e[1].text.localizedCaseInsensitiveContains("chest supported row"))
        XCTAssertTrue(e[2].text.localizedCaseInsensitiveContains("bench press"))
        XCTAssertTrue(e[3].text.localizedCaseInsensitiveContains("face pull"))
        XCTAssertTrue(e[4].text.localizedCaseInsensitiveContains("hammer curl"))
        XCTAssertTrue(e[5].text.localizedCaseInsensitiveContains("tricep pushdown"))
        XCTAssertTrue(e[6].text.localizedCaseInsensitiveContains("bicycle crunch"))
        for (i, entry) in e.enumerated() {
            XCTAssertEqual(entry.sets, 3, "row \(i + 1)")
            XCTAssertNil(entry.holdSeconds, "row \(i + 1)")
            XCTAssertEqual(entry.unread, [], "row \(i + 1)")
        }
        XCTAssertEqual(e.map(\.reps), [8, 8, 8, 14, 9, 14, 16])
        XCTAssertEqual(e.map(\.restSeconds), [75, 75, 75, 45, 45, 45, 45])
        // Per-set weights: "set 1-2 at 40 lb, set 3 at 35 lb" and "set 1 at 45 lb, sets 2-3 at 40 lb".
        XCTAssertEqual(e[0].perSetWeights, [lb(40), lb(40), lb(35)])
        XCTAssertEqual(e[1].perSetWeights, [lb(45), lb(40), lb(40)])
        // Flat weights.
        XCTAssertEqual(e[2].weight, lb(50))
        XCTAssertEqual(e[3].weight, lb(42))
        XCTAssertEqual(e[4].weight, lb(20))
        XCTAssertEqual(e[5].weight, lb(33.5))
        // The bodyweight row: stated, no weight.
        XCTAssertTrue(e[6].bodyweight)
        XCTAssertNil(e[6].weight)
        XCTAssertNil(e[6].perSetWeights)
        // Equipment hints were read.
        XCTAssertEqual(e[0].equipment, [.dumbbells])
        XCTAssertEqual(e[3].equipment, [.cables])
    }

    func testReferenceMessageWithLineBreaks() {
        checkReference(ExactWorkoutText.parse(Self.referenceMessage))
    }

    func testReferenceMessageFlattenedToOneLine() {
        checkReference(ExactWorkoutText.parse(Self.referenceFlattened))
    }

    // MARK: - Sets x reps shapes

    private func one(_ message: String) -> ExactWorkoutText.Entry? {
        let draft = ExactWorkoutText.parse(message)
        XCTAssertEqual(draft.entries.count, 1, message)
        return draft.entries.first
    }

    func testSetsByRepsShapes() {
        for message in ["bench press 3x10", "bench press 3 x 10", "bench press 3 × 10", "bench press 3X10"] {
            let e = one(message)
            XCTAssertEqual(e?.sets, 3, message)
            XCTAssertEqual(e?.reps, 10, message)
            XCTAssertNil(e?.holdSeconds, message)
        }
    }

    func testSetsWordShapes() {
        let a = one("Bench press — 3 sets x 10 reps")
        XCTAssertEqual(a?.sets, 3)
        XCTAssertEqual(a?.reps, 10)
        let b = one("3 sets of 10 squats")
        XCTAssertEqual(b?.sets, 3)
        XCTAssertEqual(b?.reps, 10)
        XCTAssertTrue(b?.text.localizedCaseInsensitiveContains("squat") == true)
        let c = one("goblet squat, 10 reps x 3 sets at 16 kg")
        XCTAssertEqual(c?.sets, 3)
        XCTAssertEqual(c?.reps, 10)
        XCTAssertEqual(c?.weight, kg(16))
        let d = one("4 sets of deadlifts at 120 kg")
        XCTAssertEqual(d?.sets, 4)
        XCTAssertNil(d?.reps)
        XCTAssertEqual(d?.weight, kg(120))
        let e = one("lunges 12 reps")
        XCTAssertNil(e?.sets)
        XCTAssertEqual(e?.reps, 12)
    }

    func testHoldShapes() {
        let a = one("wall sit 4x30s")
        XCTAssertEqual(a?.sets, 4)
        XCTAssertEqual(a?.holdSeconds, 30)
        XCTAssertNil(a?.reps)
        let b = one("plank 3 x 45 sec")
        XCTAssertEqual(b?.sets, 3)
        XCTAssertEqual(b?.holdSeconds, 45)
        let c = one("side plank 3 x 40 sec each side")
        XCTAssertEqual(c?.holdSeconds, 40)
        XCTAssertEqual(c?.unread, [])
    }

    func testRepRangeAndPerSetReps() {
        let a = one("pull-ups 3x8-12")
        XCTAssertEqual(a?.sets, 3)
        XCTAssertEqual(a?.reps, 8)
        XCTAssertEqual(a?.repsUpper, 12)
        let b = one("incline dumbbell press 4 sets x 10/8/6/6 reps at 30 kg")
        XCTAssertEqual(b?.sets, 4)
        XCTAssertEqual(b?.perSetReps, [10, 8, 6, 6])
        XCTAssertEqual(b?.weight, kg(30))
        let c = one("Crunch bicicletta 3x12/10/8")
        XCTAssertEqual(c?.sets, 3)
        XCTAssertEqual(c?.perSetReps, [12, 10, 8])
    }

    // MARK: - Weights

    func testWeightShapes() {
        XCTAssertEqual(one("deadlift 5x5 @ 100 kg")?.weight, kg(100))
        XCTAssertEqual(one("dumbbell curl 3 × 12 at 12,5 kg")?.weight, kg(12.5))
        XCTAssertEqual(one("tricep pushdown 3x14 at 33.5 lb")?.weight, lb(33.5))
        XCTAssertEqual(one("bench press 3x10 at 135 lbs")?.weight, lb(135))
        let each = one("lateral raises 3x15 at 8 lb each")
        XCTAssertEqual(each?.weight, lb(8))
        XCTAssertEqual(each?.unread, [])
        let hand = one("kettlebell swing 3x15 at 24 kg per hand")
        XCTAssertEqual(hand?.weight, kg(24))
        XCTAssertEqual(hand?.unread, [])
    }

    func testBodyweightIsStatedNotGuessed() {
        let a = one("bench dip 3x12, bodyweight")
        XCTAssertTrue(a?.bodyweight == true)
        XCTAssertNil(a?.weight)
        let b = one("push-up 3x12")
        XCTAssertFalse(b?.bodyweight == true)
        XCTAssertNil(b?.weight)
    }

    func testPerSetWeightShapes() {
        let a = one("dumbbell shoulder press 3x8: set 1-2 at 40 lb, set 3 at 35 lb")
        XCTAssertEqual(a?.perSetWeights, [lb(40), lb(40), lb(35)])
        let b = one("barbell row 3x8: set 1 at 45 kg, sets 2-3 at 40 kg")
        XCTAssertEqual(b?.perSetWeights, [kg(45), kg(40), kg(40)])
        let c = one("bench press 3x10 65/65/60 lb")
        XCTAssertEqual(c?.perSetWeights, [lb(65), lb(65), lb(60)])
        XCTAssertNil(c?.perSetReps)
        // A unitless per-set clause takes the unit stated elsewhere in the same entry.
        let d = one("dumbbell shoulder press 3x8: set 1 at 40 lb, sets 2-3 at 35")
        XCTAssertEqual(d?.perSetWeights, [lb(40), lb(35), lb(35)])
        // Only some sets stated: the others stay without a weight.
        let e = one("dumbbell shoulder press 3x8: set 3 at 35 lb")
        XCTAssertEqual(e?.perSetWeights, [nil, nil, lb(35)])
    }

    // MARK: - Rest

    func testRestShapes() {
        XCTAssertEqual(one("squat 3x5, rest 1:30")?.restSeconds, 90)
        XCTAssertEqual(one("crunch 3x15, 2 min rest")?.restSeconds, 120)
        XCTAssertEqual(one("push-up 3x12, 90 sec rest")?.restSeconds, 90)
        XCTAssertEqual(one("push-up 3x12, 90s rest")?.restSeconds, 90)
        XCTAssertEqual(one("deadlift 5x5, rest 3 min")?.restSeconds, 180)
    }

    func testGeneralRestAppliesWhereARowHasNone() {
        let draft = ExactWorkoutText.parse("Rest 60s between sets\nsquat 3x10\nlunge 3x10, 90s rest")
        XCTAssertEqual(draft.restSeconds, 60)
        XCTAssertEqual(draft.entries.count, 2)
        XCTAssertNil(draft.entries.first?.restSeconds)
        XCTAssertEqual(draft.entries.last?.restSeconds, 90)
    }

    // MARK: - Names

    func testNameShapes() {
        XCTAssertEqual(ExactWorkoutText.parse("a workout called “Monday A” with bicycle crunch 3x16").name, "Monday A")
        XCTAssertEqual(ExactWorkoutText.parse("named 'Quick Pump': hammer curl 3x12 at 15 lb").name, "Quick Pump")
        XCTAssertEqual(ExactWorkoutText.parse("called \"Upper Two\": bench press 3x10").name, "Upper Two")
        // A short heading line above the entries is the name.
        XCTAssertEqual(ExactWorkoutText.parse("Leg Day:\nsquat 5x5 at 90 kg\nleg press 3x12").name, "Leg Day")
        XCTAssertEqual(ExactWorkoutText.parse("My legs\nsquat 5x5 at 90 kg").name, "My legs")
        // No name written: none invented.
        XCTAssertNil(ExactWorkoutText.parse("bench press 3x10").name)
    }

    // MARK: - Lists and separators

    func testSemicolonAndCommaLists() {
        let a = ExactWorkoutText.parse("bench press 3x5 at 80 kg; barbell row 3x8 at 60 kg; plank 2x60s")
        XCTAssertEqual(a.entries.count, 3)
        XCTAssertEqual(a.entries.map(\.sets), [3, 3, 2])
        XCTAssertEqual(a.entries.last?.holdSeconds, 60)
        let b = ExactWorkoutText.parse("push-ups 3x15, crunches 3x20, wall sit 3x45 sec")
        XCTAssertEqual(b.entries.count, 3)
        XCTAssertEqual(b.entries.map(\.reps), [15, 20, nil])
        XCTAssertEqual(b.entries.last?.holdSeconds, 45)
    }

    func testBulletedAndNumberedLists() {
        let a = ExactWorkoutText.parse("- Dumbbell row 3x10 at 24 kg\n- Lateral raise 3x15 at 8 kg\n- Crunch 3x20")
        XCTAssertEqual(a.entries.count, 3)
        let b = ExactWorkoutText.parse("1) push-up 3x12 2) crunch 3x20")
        XCTAssertEqual(b.entries.count, 2)
        XCTAssertEqual(b.entries.map(\.reps), [12, 20])
        let c = ExactWorkoutText.parse("1. face pull (cable) 3x14 at 42 lb 2. hammer curl 3x9 at 20 lb 3. tricep pushdown 3x14 at 33.5 lb")
        XCTAssertEqual(c.entries.count, 3)
        XCTAssertEqual(c.entries.map(\.reps), [14, 9, 14])
        XCTAssertEqual(c.entries.last?.weight, lb(33.5))
    }

    func testEveryDashKind() {
        for dash in ["-", "–", "—", "−", "‒"] {
            let e = one("chest-supported row \(dash) 3 sets x 8 reps at 40 lb")
            XCTAssertEqual(e?.sets, 3, "dash \(dash)")
            XCTAssertEqual(e?.reps, 8, "dash \(dash)")
            XCTAssertEqual(e?.weight, lb(40), "dash \(dash)")
        }
    }

    // MARK: - Numbers that belong to something else

    func testNumbersBelongingToSomethingElseAreNeverSetsRepsOrWeight() {
        // "set 3 at 60 lb" is a per-set weight clause of set 3, not 3 sets and not 60 reps.
        let a = one("bench press 3x10: set 3 at 60 lb")
        XCTAssertEqual(a?.sets, 3)
        XCTAssertEqual(a?.reps, 10)
        XCTAssertEqual(a?.perSetWeights, [nil, nil, lb(60)])
        // An exercise count is an exercise count.
        let b = ExactWorkoutText.parse("these 2 exercises: bench press 3x10, barbell row 3x8")
        XCTAssertEqual(b.statedCount, 2)
        XCTAssertEqual(b.entries.count, 2)
        XCTAssertEqual(b.entries.first?.sets, 3)
    }

    // MARK: - The other languages (keywords and shapes)

    func testGerman() {
        let a = one("Kniebeugen 3x10 mit 60 kg, 90s Pause")
        XCTAssertEqual(a?.sets, 3)
        XCTAssertEqual(a?.reps, 10)
        XCTAssertEqual(a?.weight, kg(60))
        XCTAssertEqual(a?.restSeconds, 90)
        let b = one("Bankdrücken — 3 Sätze x 8 Wdh: Satz 1-2 mit 40 kg, Satz 3 mit 35 kg, 90s Pause")
        XCTAssertEqual(b?.sets, 3)
        XCTAssertEqual(b?.reps, 8)
        XCTAssertEqual(b?.perSetWeights, [kg(40), kg(40), kg(35)])
        let c = one("3 Sätze à 10 Liegestütze, Pause 60 s")
        XCTAssertEqual(c?.sets, 3)
        XCTAssertEqual(c?.reps, 10)
        XCTAssertEqual(c?.restSeconds, 60)
        let d = one("Plank 3 x 45 Sek")
        XCTAssertEqual(d?.holdSeconds, 45)
        let name = ExactWorkoutText.parse("Ein Plan namens „Montag“: Bankdrücken 3x10")
        XCTAssertEqual(name.name, "Montag")
    }

    func testSpanish() {
        let a = one("Press de banca 3 series de 10 con 60 kg, descanso 90 s")
        XCTAssertEqual(a?.sets, 3)
        XCTAssertEqual(a?.reps, 10)
        XCTAssertEqual(a?.weight, kg(60))
        XCTAssertEqual(a?.restSeconds, 90)
        let b = one("Remo con barra 3x8: serie 1-2 con 40 kg, serie 3 con 35 kg")
        XCTAssertEqual(b?.perSetWeights, [kg(40), kg(40), kg(35)])
        let c = one("Sentadilla goblet 3 series de 12 con 16 kg, descanso 2 min")
        XCTAssertEqual(c?.restSeconds, 120)
        XCTAssertEqual(ExactWorkoutText.parse("llamado \"Lunes\": press de banca 3x10").name, "Lunes")
    }

    func testFrench() {
        let a = one("Développé couché 3 séries de 10 à 60 kg, repos 90 s")
        XCTAssertEqual(a?.sets, 3)
        XCTAssertEqual(a?.reps, 10)
        XCTAssertEqual(a?.weight, kg(60))
        XCTAssertEqual(a?.restSeconds, 90)
        let b = one("Tractions 3x8-12, repos 2 min")
        XCTAssertEqual(b?.reps, 8)
        XCTAssertEqual(b?.repsUpper, 12)
        XCTAssertEqual(b?.restSeconds, 120)
        XCTAssertEqual(ExactWorkoutText.parse("appelé « Lundi » : développé couché 3x10").name, "Lundi")
    }

    func testItalian() {
        let a = one("Panca piana 3 serie da 10 a 60 kg, riposo 90 s")
        XCTAssertEqual(a?.sets, 3)
        XCTAssertEqual(a?.reps, 10)
        XCTAssertEqual(a?.weight, kg(60))
        XCTAssertEqual(a?.restSeconds, 90)
        let b = one("Stacco da terra 5x5 a 100 kg, recupero 3 min")
        XCTAssertEqual(b?.sets, 5)
        XCTAssertEqual(b?.restSeconds, 180)
    }

    func testPortuguese() {
        let a = one("Supino reto 3 séries de 10 com 60 kg, descanso de 90 s")
        XCTAssertEqual(a?.sets, 3)
        XCTAssertEqual(a?.reps, 10)
        XCTAssertEqual(a?.weight, kg(60))
        XCTAssertEqual(a?.restSeconds, 90)
        let b = ExactWorkoutText.parse("1. Rosca martelo 3x12 com 10 kg 2. Tríceps corda 3x12 com 20 kg")
        XCTAssertEqual(b.entries.count, 2)
        XCTAssertEqual(b.entries.last?.weight, kg(20))
        XCTAssertEqual(one("Prancha 3 x 45 seg")?.holdSeconds, 45)
    }

    // MARK: - Unsupported fragments are reported, not ignored

    func testUnsupportedFragmentsLandInUnread() {
        let a = one("bench press 3x10 at RPE 8")
        XCTAssertFalse(a?.unread.isEmpty ?? true, "RPE should be reported as unread")
        let b = one("squat 3x5 tempo 3-1-1")
        XCTAssertFalse(b?.unread.isEmpty ?? true, "tempo should be reported as unread")
    }

    // MARK: - Helpers

    private func lb(_ v: Double) -> ExactWorkoutText.Weight { .init(value: v, unit: .lb) }
    private func kg(_ v: Double) -> ExactWorkoutText.Weight { .init(value: v, unit: .kg) }
}
