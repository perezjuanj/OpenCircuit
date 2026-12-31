// Round 2 corpus (brief workout-exact-r2): 40 NEW messages with their expected results, written
// BEFORE the round-2 parser work, plus the brief's own table rows. Gym-note style, chat-assistant
// style (bold names, headings, tables, emojis, rest lines, warm-up/cool-down), fast typing without
// punctuation, and 12 in the other five languages. All numbers invented.
//
// The run prints one line per failing case and two scores:
//   R2SCORE passed/total      (the 40 new messages)
//   BRIEFSCORE passed/total   (the brief's table + description + day cases)

import XCTest
@testable import OpenCircuitKit

final class ExactWorkoutRound2Tests: XCTestCase {
    private static let bank = WorkoutBuilderFixture.exercises

    struct Expect {
        var id: String? = nil
        var typed = false
        var nameContains: String? = nil
        var sets: Int? = nil
        var reps: Int? = nil
        var perSetReps: [Int]? = nil
        var weight: Double? = nil
        var unit: WeightUnit? = nil
        var perSetWeights: [Double?]? = nil
        var noWeight = false
        var bodyweight = false
        var hold: Int? = nil
        var rest: Int? = nil
    }

    struct Case {
        var name: String
        var message: String
        var language: ExerciseLanguage = .en
        var fallback: WeightUnit = .lb
        var exact = true
        var workoutName: String? = nil
        var rows: [Expect] = []
        /// Each entry must appear in some notice's description.
        var noticeContains: [String] = []
        /// Each (token, n): exactly n notices mention the token (the RPE-once rule).
        var noticeCounts: [(String, Int)] = []
    }

    private func problems(_ c: Case) -> [String] {
        let isExact = ExactWorkoutMatch.isExact(c.message, bank: Self.bank)
        guard isExact == c.exact else {
            return ["isExact=\(isExact), wanted \(c.exact)"]
        }
        var out: [String] = []
        guard c.exact else { return [] }
        let built = ExactWorkoutMatch.build(ExactWorkoutText.parse(c.message), bank: Self.bank,
                                            language: c.language, fallbackUnit: c.fallback)
        if let wanted = c.workoutName, built.name != wanted {
            out.append("name=\(built.name ?? "nil"), wanted \(wanted)")
        }
        if built.items.count != c.rows.count {
            out.append("rows=\(built.items.count) (\(built.items.map(\.savedName))), wanted \(c.rows.count)")
        }
        for (n, expect) in c.rows.enumerated() where n < built.items.count {
            let item = built.items[n]
            let tag = "row\(n + 1)(\(item.savedName))"
            if let id = expect.id, item.exerciseId != id { out.append("\(tag) id=\(item.exerciseId), wanted \(id)") }
            if expect.typed, !item.exerciseId.hasPrefix(ExactWorkoutMatch.typedIdPrefix) {
                out.append("\(tag) id=\(item.exerciseId), wanted kept as written")
            }
            if let part = expect.nameContains, !item.savedName.localizedCaseInsensitiveContains(part) {
                out.append("\(tag) name missing \(part)")
            }
            if let sets = expect.sets, item.sets != sets { out.append("\(tag) sets=\(item.sets), wanted \(sets)") }
            if let reps = expect.reps, item.reps != reps { out.append("\(tag) reps=\(item.reps.map(String.init) ?? "nil"), wanted \(reps)") }
            if let perSet = expect.perSetReps, item.perSetReps != perSet {
                out.append("\(tag) perSetReps=\(item.perSetReps ?? []), wanted \(perSet)")
            }
            if let hold = expect.hold, item.holdSeconds != hold { out.append("\(tag) hold=\(item.holdSeconds.map(String.init) ?? "nil"), wanted \(hold)") }
            if let rest = expect.rest, item.restSeconds != rest { out.append("\(tag) rest=\(item.restSeconds), wanted \(rest)") }
            let unit = expect.unit ?? c.fallback
            if let value = expect.weight {
                if let w = item.weight {
                    if abs(w.kg - unit.toKilograms(value)) > 0.01 || w.unit != unit {
                        out.append("\(tag) weight=\(w.kg)kg/\(w.unit), wanted \(value) \(unit)")
                    }
                } else { out.append("\(tag) weight=nil, wanted \(value) \(unit)") }
            }
            if let perSet = expect.perSetWeights {
                let got = item.perSetWeights ?? []
                if got.count != perSet.count {
                    out.append("\(tag) perSetWeights count=\(got.count), wanted \(perSet.count)")
                } else {
                    for (i, want) in perSet.enumerated() {
                        switch (got[i], want) {
                        case (nil, nil): break
                        case (let w?, let v?):
                            if abs(w.kg - unit.toKilograms(v)) > 0.01 { out.append("\(tag) set\(i + 1)=\(w.kg)kg, wanted \(v) \(unit)") }
                        default: out.append("\(tag) set\(i + 1) weight mismatch")
                        }
                    }
                }
            }
            if expect.noWeight, item.weight != nil { out.append("\(tag) has a weight, wanted none") }
            if expect.bodyweight, item.bodyweight != true { out.append("\(tag) bodyweight=\(item.bodyweight.map(String.init) ?? "nil"), wanted true") }
        }
        let noticeTexts = built.notices.map { String(describing: $0) }
        for want in c.noticeContains where !noticeTexts.contains(where: { $0.localizedCaseInsensitiveContains(want) }) {
            out.append("no notice mentions \(want): \(noticeTexts)")
        }
        for (token, n) in c.noticeCounts {
            let count = noticeTexts.filter { $0.localizedCaseInsensitiveContains(token) }.count
            if count != n { out.append("\(count) notices mention \(token), wanted \(n)") }
        }
        return out
    }

    private func score(_ cases: [Case], label: String) -> (passed: Int, failures: [String]) {
        var passed = 0
        var failures: [String] = []
        for c in cases {
            let found = problems(c)
            if found.isEmpty { passed += 1 } else {
                failures.append("\(c.name): " + found.joined(separator: " | "))
            }
        }
        print("\(label) \(passed)/\(cases.count)")
        for f in failures { print("\(label)FAIL \(f)") }
        return (passed, failures)
    }

    // MARK: - The 40 new messages

    static let newCases: [Case] = [
        Case(name: "r01 numbers before names, comma trio",
             message: "4 sets of 12 pushups, 3 sets of 15 squats, 2 sets of 25 crunches",
             rows: [Expect(id: "wger-1551", sets: 4, reps: 12), Expect(id: "everkinetic-485", sets: 3, reps: 15),
                    Expect(id: "wger-167", sets: 2, reps: 25)]),
        Case(name: "r02 bare weightxreps ladder",
             message: "bench 185x5 205x3 225x1",
             rows: [Expect(id: "wger-73", sets: 3, perSetReps: [5, 3, 1], perSetWeights: [185, 205, 225])]),
        Case(name: "r03 then separator",
             message: "squats 5x5 at 185 then leg press 3x12",
             rows: [Expect(id: "everkinetic-485", sets: 5, reps: 5, weight: 185), Expect(id: "wger-371", sets: 3, reps: 12)]),
        Case(name: "r04 4xmax says max in a notice",
             message: "pushups 4xmax rest 60",
             rows: [Expect(id: "wger-1551", sets: 4, rest: 60)],
             noticeContains: ["max"]),
        Case(name: "r05 reps-first trio without sets",
             message: "25 burpees 15 situps 12 pushups",
             rows: [Expect(typed: true, nameContains: "burpees", reps: 25), Expect(typed: true, nameContains: "situps", reps: 15),
                    Expect(id: "wger-1551", reps: 12)]),
        Case(name: "r06 RDL alias with unit",
             message: "RDL 3x8 185 lb, barbell row 3x8 135 lb",
             rows: [Expect(id: "wger-507", sets: 3, reps: 8, weight: 185, unit: .lb),
                    Expect(id: "wger-83", sets: 3, reps: 8, weight: 135, unit: .lb)]),
        Case(name: "r07 db abbreviation",
             message: "incline db press 3x10 60 lb, db flys 3x12 25 lb",
             rows: [Expect(id: "wger-537", sets: 3, reps: 10, weight: 60, unit: .lb),
                    Expect(id: "wger-238", sets: 3, reps: 12, weight: 25, unit: .lb)]),
        Case(name: "r08 ohp alias",
             message: "ohp 5x5 95 lb",
             rows: [Expect(id: "wger-1893", sets: 5, reps: 5, weight: 95, unit: .lb)]),
        Case(name: "r09 plus-weight chin ups",
             message: "chin ups 3x8 +25 lb",
             rows: [Expect(id: "wger-152", sets: 3, reps: 8, weight: 25, unit: .lb)]),
        Case(name: "r10 with a NN lb dumbbell",
             message: "goblet squats 3x12 with a 50 lb dumbbell",
             rows: [Expect(id: "wger-203", sets: 3, reps: 12, weight: 50, unit: .lb)]),
        Case(name: "r11 name line, number lines",
             message: "Incline Dumbbell Press\n4 sets x 8 reps\n55 lb\nRest: 90s\n\nCable Crossover\n3 sets x 12 reps\n40 lb",
             rows: [Expect(id: "wger-537", sets: 4, reps: 8, weight: 55, unit: .lb, rest: 90),
                    Expect(id: "wger-323", sets: 3, reps: 12, weight: 40, unit: .lb)]),
        Case(name: "r12 heading name and bullets",
             message: "Leg Day\n\nBarbell Back Squat\n- 4 sets of 6 reps\n- 185 lb\n- Rest: 2 min\n\nLeg Press\n- 3 sets of 10\n- 270 lb",
             workoutName: "Leg Day",
             rows: [Expect(id: "everkinetic-485", sets: 4, reps: 6, weight: 185, unit: .lb, rest: 120),
                    Expect(id: "wger-371", sets: 3, reps: 10, weight: 270, unit: .lb)]),
        Case(name: "r13 markdown table",
             message: "| Exercise | Sets | Reps | Weight |\n| --- | --- | --- | --- |\n| Dumbbell curl | 3 | 12 | 25 lb |\n| Rope pushdown | 3 | 12 | 42.5 lb |",
             rows: [Expect(id: "wger-92", sets: 3, reps: 12, weight: 25, unit: .lb),
                    Expect(id: "wger-1900", sets: 3, reps: 12, weight: 42.5, unit: .lb)]),
        Case(name: "r14 emoji heading, numbered rows, rest range line",
             message: "🏋️ Push Day 💪\n1. Barbell bench press — 4x6 at 155 lb\n2. Machine shoulder press — 3x10\nRest: 60-90 sec",
             workoutName: "Push Day",
             rows: [Expect(id: "wger-73", sets: 4, reps: 6, weight: 155, unit: .lb, rest: 60),
                    Expect(id: "wger-543", sets: 3, reps: 10, rest: 60)],
             noticeContains: ["60", "90"]),
        Case(name: "r15 bold names",
             message: "**Dumbbell lateral raise** 3×15 at 12.5 lb\n**Dumbbell shrug** 3×12 at 55 lb",
             rows: [Expect(id: "wger-348", sets: 3, reps: 15, weight: 12.5, unit: .lb),
                    Expect(id: "wger-572", sets: 3, reps: 12, weight: 55, unit: .lb)]),
        Case(name: "r16 warm up and cool down become notices",
             message: "Warm up: 5 min easy bike\nKettlebell swing 3x15 35 lb\nGoblet squat 3x10 50 lb\nCool down: 5 min stretching",
             rows: [Expect(id: "wger-960", sets: 3, reps: 15, weight: 35, unit: .lb),
                    Expect(id: "wger-203", sets: 3, reps: 10, weight: 50, unit: .lb)],
             noticeContains: ["bike", "stretching"]),
        Case(name: "r17 assistant chatter around the list",
             message: "Here is your workout:\nPull-ups 3x8\nSeated cable row 3x12 at 120 lb\nHope that helps!",
             rows: [Expect(id: "wger-475", sets: 3, reps: 8), Expect(id: "wger-1117", sets: 3, reps: 12, weight: 120, unit: .lb)],
             noticeContains: ["helps"]),
        Case(name: "r18 slashed weights then reps",
             message: "Lateral raises: 15/15/12.5 x 12",
             rows: [Expect(id: "wger-348", sets: 3, reps: 12, perSetWeights: [15, 15, 12.5])]),
        Case(name: "r19 superset line",
             message: "superset: dumbbell curls 3x10 25 lb with rope pushdowns 3x12 50 lb",
             rows: [Expect(id: "wger-92", sets: 3, reps: 10, weight: 25, unit: .lb),
                    Expect(id: "wger-1900", sets: 3, reps: 12, weight: 50, unit: .lb)]),
        Case(name: "r20 two holds",
             message: "wall sit 3x45s, side plank 3x30 sec per side",
             rows: [Expect(id: "wger-1733", sets: 3, hold: 45), Expect(id: "wger-580", sets: 3, hold: 30)]),
        Case(name: "r21 hold with rest",
             message: "planks 4x60s rest 30s",
             rows: [Expect(id: "wger-458", sets: 4, hold: 60, rest: 30)]),
        Case(name: "r22 rep range and comma decimal",
             message: "incline barbell press 3x8-12 at 42,5 kg",
             rows: [Expect(id: "wger-538", sets: 3, reps: 8, weight: 42.5, unit: .kg)],
             noticeContains: ["12"]),
        Case(name: "r23 A1 A2 markers",
             message: "A1 dumbbell row 3x10 50 lb A2 dumbbell fly 3x12 20 lb",
             rows: [Expect(id: "wger-81", sets: 3, reps: 10, weight: 50, unit: .lb),
                    Expect(id: "wger-238", sets: 3, reps: 12, weight: 20, unit: .lb)]),
        Case(name: "r24 RPE and tempo once each",
             message: "dumbbell bench press 3 x 10 at 60 lb RPE 7 tempo 3-1-1",
             rows: [Expect(id: "wger-75", sets: 3, reps: 10, weight: 60, unit: .lb)],
             noticeCounts: [("rpe", 1), ("tempo", 1)]),
        Case(name: "r25 rounds apply to every row",
             message: "5 rounds: 10 kettlebell swings 55 lb, 15 bodyweight squats",
             rows: [Expect(id: "wger-960", sets: 5, reps: 10, weight: 55, unit: .lb),
                    Expect(id: "wger-1951", sets: 5, reps: 15)]),
        Case(name: "r26 lat pulldown everyday meaning",
             message: "deadlift 3x5 315 lb, lat pulldown 3x10 130 lb",
             rows: [Expect(id: "wger-184", sets: 3, reps: 5, weight: 315, unit: .lb),
                    Expect(id: "gw-neutral-pulldown-upright", sets: 3, reps: 10, weight: 130, unit: .lb)]),
        Case(name: "r27 numbers before names with ez bar and skull crushers",
             message: "3x10 ez bar curls 45 lb then 3x10 skull crushers 40 lb",
             rows: [Expect(id: "wger-91", sets: 3, reps: 10, weight: 45, unit: .lb),
                    Expect(id: "wger-246", sets: 3, reps: 10, weight: 40, unit: .lb)]),
        Case(name: "r28 twist with a plate stays weighted",
             message: "russian twists 3x30 with a 10 lb plate",
             rows: [Expect(id: "wger-1193", sets: 3, reps: 30, weight: 10, unit: .lb)]),
        Case(name: "r29 de fast squats and lunges",
             message: "Kniebeugen 5x5 mit 100 kg, danach Ausfallschritte rückwärts 3x12 pro Bein", language: .de,
             fallback: .kg,
             rows: [Expect(id: "everkinetic-485", sets: 5, reps: 5, weight: 100, unit: .kg),
                    Expect(id: "wger-999", sets: 3, reps: 12)]),
        Case(name: "r30 de bench and cable row",
             message: "Bankdrücken 3x8 mit 80 kg und Kabelrudern 3x12", language: .de,
             fallback: .kg,
             rows: [Expect(id: "wger-73", sets: 3, reps: 8, weight: 80, unit: .kg),
                    Expect(id: "wger-1117", sets: 3, reps: 12)]),
        Case(name: "r31 de name line and number lines",
             message: "Schulterdrücken mit Langhantel\n4 Sätze x 6 Wdh\n50 kg\nPause: 120s\n\nSeitheben\n3 Sätze x 15 Wdh\n10 kg", language: .de,
             fallback: .kg,
             rows: [Expect(id: "wger-1893", sets: 4, reps: 6, weight: 50, unit: .kg, rest: 120),
                    Expect(id: "wger-348", sets: 3, reps: 15, weight: 10, unit: .kg)]),
        Case(name: "r32 es dumbbell bench",
             message: "press de banca con mancuernas 3x10 con 30 kg", language: .es,
             fallback: .kg,
             rows: [Expect(id: "wger-75", sets: 3, reps: 10, weight: 30, unit: .kg)]),
        Case(name: "r33 es three rows per leg",
             message: "sentadillas 4x8 con 80 kg, zancadas hacia atrás 3x10 por pierna, elevación de pantorrillas 3x20", language: .es,
             fallback: .kg,
             rows: [Expect(id: "everkinetic-485", sets: 4, reps: 8, weight: 80, unit: .kg),
                    Expect(id: "wger-999", sets: 3, reps: 10),
                    Expect(id: "wger-1243", sets: 3, reps: 20)]),
        Case(name: "r34 es series de with comma decimal",
             message: "Remo con mancuernas 4 series de 10 con 22,5 kg", language: .es,
             fallback: .kg,
             rows: [Expect(id: "wger-81", sets: 4, reps: 10, weight: 22.5, unit: .kg)]),
        Case(name: "r35 fr bench then hammer curl",
             message: "développé couché 5x5 à 60 kg puis curl marteau 3x12", language: .fr,
             fallback: .kg,
             rows: [Expect(id: "wger-73", sets: 5, reps: 5, weight: 60, unit: .kg),
                    Expect(id: "wger-272", sets: 3, reps: 12)]),
        Case(name: "r36 fr pompes and gainage",
             message: "pompes 3 séries de 15, gainage 3x45s", language: .fr,
             fallback: .kg,
             rows: [Expect(id: "wger-1551", sets: 3, reps: 15), Expect(id: "wger-458", sets: 3, hold: 45)]),
        Case(name: "r37 it bench and row",
             message: "panca piana 3x8 a 70 kg, rematore con manubri 3x10 a 30 kg", language: .it,
             fallback: .kg,
             rows: [Expect(id: "wger-73", sets: 3, reps: 8, weight: 70, unit: .kg),
                    Expect(id: "wger-81", sets: 3, reps: 10, weight: 30, unit: .kg)]),
        Case(name: "r38 it walking lunges with dumbbells",
             message: "affondi camminati con manubri 3x12 per gamba da 12 kg", language: .it,
             fallback: .kg,
             rows: [Expect(id: "wger-206", sets: 3, reps: 12, weight: 12, unit: .kg)]),
        Case(name: "r39 pt bench and barbell curl",
             message: "supino reto 3x10 com 40 kg, rosca direta com barra 3x12", language: .pt,
             fallback: .kg,
             rows: [Expect(id: "wger-73", sets: 3, reps: 10, weight: 40, unit: .kg),
                    Expect(id: "wger-91", sets: 3, reps: 12)]),
        Case(name: "r40 pt squat and plank",
             message: "agachamento 5x5 com 100 kg, prancha 3x60s", language: .pt,
             fallback: .kg,
             rows: [Expect(id: "everkinetic-485", sets: 5, reps: 5, weight: 100, unit: .kg),
                    Expect(id: "wger-458", sets: 3, hold: 60)]),
    ]

    // MARK: - The brief's own rows

    static let briefCases: [Case] = [
        Case(name: "b01 brief trio",
             message: "3 sets of 10 pushups, 3 sets of 15 squats, 3 sets of 20 crunches",
             rows: [Expect(id: "wger-1551", sets: 3, reps: 10), Expect(id: "everkinetic-485", sets: 3, reps: 15),
                    Expect(id: "wger-167", sets: 3, reps: 20)]),
        Case(name: "b02 bulgarian with 40 lb dumbbells",
             message: "Bulgarian split squat 3 sets of 10 each leg with 40 lb dumbbells",
             rows: [Expect(id: "wger-1706", sets: 3, reps: 10, weight: 40, unit: .lb)]),
        Case(name: "b03 bench ladder",
             message: "Bench 135x5, 155x5, 175x3",
             rows: [Expect(id: "wger-73", sets: 3, perSetReps: [5, 5, 3], perSetWeights: [135, 155, 175])]),
        Case(name: "b04 slashed weights x reps",
             message: "Shoulder Press: 65/65/60 x 10",
             rows: [Expect(id: "wger-567", sets: 3, reps: 10, perSetWeights: [65, 65, 60])]),
        Case(name: "b05 name lines and number lines",
             message: "Bench Press\n3 sets x 10 reps\n80 lb\nRest: 90s\n\nHammer Curl\n3 sets x 11 reps\n35 lb",
             rows: [Expect(id: "wger-73", sets: 3, reps: 10, weight: 80, unit: .lb, rest: 90),
                    Expect(id: "wger-272", sets: 3, reps: 11, weight: 35, unit: .lb)]),
        Case(name: "b06 markdown table",
             message: "| Exercise | Sets | Reps | Weight |\n|---|---|---|---|\n| Barbell row | 4 | 8 | 135 lb |\n| Dumbbell curl | 3 | 12 | 25 lb |",
             rows: [Expect(id: "wger-83", sets: 4, reps: 8, weight: 135, unit: .lb),
                    Expect(id: "wger-92", sets: 3, reps: 12, weight: 25, unit: .lb)]),
        Case(name: "b07 bare number takes the siblings' unit",
             message: "Bench press 3x8 135 lb\nRDL 3x8 185",
             rows: [Expect(id: "wger-73", sets: 3, reps: 8, weight: 135, unit: .lb),
                    Expect(id: "wger-507", sets: 3, reps: 8, weight: 185, unit: .lb)]),
        Case(name: "b08 3xBW with reps",
             message: "Pull ups 3xBW 8 reps",
             rows: [Expect(id: "wger-475", sets: 3, reps: 8, noWeight: true, bodyweight: true)]),
        Case(name: "b09 everyday meanings",
             message: "Tricep pushdowns 3x12, cable fly 3x12, EZ bar curl 3x10, bench 3x8, shoulder press 3x10",
             rows: [Expect(id: "wger-1900", sets: 3, reps: 12), Expect(id: "wger-323", sets: 3, reps: 12),
                    Expect(id: "wger-91", sets: 3, reps: 10), Expect(id: "wger-73", sets: 3, reps: 8),
                    Expect(id: "wger-567", sets: 3, reps: 10)]),
        Case(name: "b10 RPE notice once",
             message: "Dumbbell shoulder press 3x8-10 @ RPE 8",
             rows: [Expect(id: "wger-567", sets: 3, reps: 8)],
             noticeCounts: [("rpe", 1)]),
        Case(name: "b11 description: I did",
             message: "I did 5x5 yesterday, something light today", exact: false),
        Case(name: "b12 description: counts and areas",
             message: "4 exercises, 3 sets each, chest and back", exact: false),
        Case(name: "b13 description: sets of everything",
             message: "workout with 3 sets of everything", exact: false),
        Case(name: "b14 two days built as one, said plainly",
             message: "Day 1: bench 3x8, barbell row 3x8\nDay 2: squats 3x8, dumbbell curls 3x10",
             rows: [Expect(id: "wger-73", sets: 3, reps: 8), Expect(id: "wger-83", sets: 3, reps: 8),
                    Expect(id: "everkinetic-485", sets: 3, reps: 8), Expect(id: "wger-92", sets: 3, reps: 10)],
             noticeContains: ["day"]),
    ]

    func testR2CorpusScores() {
        let new = score(Self.newCases, label: "R2SCORE")
        let brief = score(Self.briefCases, label: "BRIEFSCORE")
        XCTAssertTrue(new.failures.isEmpty && brief.failures.isEmpty,
                      "new \(new.passed)/\(Self.newCases.count), brief \(brief.passed)/\(Self.briefCases.count)")
    }

    // MARK: - Round 3: the ten rows measured at 94c10e32, expected results written BEFORE the fix

    static let r3Cases: [Case] = [
        Case(name: "x01 60s beside sets x reps is an assumed rest, said; then separates rows",
             message: "bench 3x8 185 then incline db press 3x10 60s then lateral raise 3x15 20s",
             rows: [Expect(id: "wger-73", sets: 3, reps: 8, weight: 185, unit: .lb),
                    Expect(id: "wger-537", sets: 3, reps: 10, noWeight: true, rest: 60),
                    Expect(nameContains: "ateral raise", sets: 3, reps: 15, noWeight: true, rest: 20)],
             noticeContains: ["60", "20"]),
        Case(name: "x02 description: I did (round 2 row, re-pinned)",
             message: "I did 5x5 yesterday, something light today", exact: false),
        Case(name: "x03 description: counts and areas (round 2 row, re-pinned)",
             message: "4 exercises, 3 sets each, chest and back", exact: false),
        Case(name: "x04 description: sets of everything (round 2 row, re-pinned)",
             message: "workout with 3 sets of everything", exact: false),
        Case(name: "x05 description: I want 3 sets of 10 for chest and back",
             message: "I want 3 sets of 10 for chest and back", exact: false),
        Case(name: "x06 bracketed weights, DB means dumbbell, /leg is per side",
             message: "1) Goblet Squat – 3 × 12 (50 lb)\n2) DB RDL – 3 × 10 (60 lb)\n3) Walking Lunge – 3 × 12/leg (30 lb)",
             rows: [Expect(nameContains: "oblet", sets: 3, reps: 12, weight: 50, unit: .lb),
                    Expect(id: "wger-1652", sets: 3, reps: 10, weight: 60, unit: .lb),
                    Expect(nameContains: "unge", sets: 3, reps: 12, weight: 30, unit: .lb)]),
        Case(name: "x07 weight x reps ladder with units",
             message: "Deadlift: 135 lb x 10, 185 lb x 8, 225 lb x 5",
             rows: [Expect(id: "wger-184", sets: 3, perSetReps: [10, 8, 5], unit: .lb,
                           perSetWeights: [135, 185, 225])]),
        Case(name: "x08 ordinal sets fold into one row",
             message: "Bench press 3 sets, first set 12 reps at 135, second set 10 reps at 155, third set 8 reps at 175",
             rows: [Expect(id: "wger-73", sets: 3, perSetReps: [12, 10, 8],
                           perSetWeights: [135, 155, 175])]),
        Case(name: "x09a a trailing letter stays in the heading",
             message: "Upper A\nbench press 3x10",
             workoutName: "Upper A",
             rows: [Expect(id: "wger-73", sets: 3, reps: 10)]),
        Case(name: "x09b Day B stays whole too",
             message: "Day B\nsquats 3x8",
             workoutName: "Day B",
             rows: [Expect(id: "everkinetic-485", sets: 3, reps: 8)]),
        Case(name: "x10 an abbreviation's full stop does not end the clause",
             message: "Kniebeuge 4x8 80 kg, Bankdrücken 4x8 60 kg, 90 Sek. Pause",
             language: .de, fallback: .kg,
             rows: [Expect(id: "everkinetic-485", sets: 4, reps: 8, weight: 80, unit: .kg, rest: 90),
                    Expect(id: "wger-73", sets: 4, reps: 8, weight: 60, unit: .kg, rest: 90)]),
        Case(name: "x20 a percentage is an intensity, never a weight (N5)",
             message: "Squat 3x8 @ 70%",
             rows: [Expect(id: "everkinetic-485", sets: 3, reps: 8, noWeight: true)],
             noticeContains: ["70%"]),
        Case(name: "x21 prose after real rows becomes a notice (S1)",
             message: "Bench 3x10, last week was 3x8 at 80",
             rows: [Expect(id: "wger-73", sets: 3, reps: 10)],
             noticeContains: ["last week was"]),
    ]

    /// Eight MORE number-bearing descriptions (round 3): no entry's name matches the bank or an
    /// alias, and no entry reads like an exercise line — so the whole message is a description.
    static let r3Descriptions: [Case] = [
        Case(name: "x11 want-phrase en", message: "can you build 3 sets of 12 for me", exact: false),
        Case(name: "x12 vague plan", message: "something with 4 exercises and 3 sets each", exact: false),
        Case(name: "x13 time and spread", message: "45 minutes, 3 sets of everything, nothing heavy", exact: false),
        Case(name: "x14 past tense", message: "last time I did 4x8 and my arms hurt", exact: false),
        Case(name: "x15 want-phrase de", message: "ich will 3 Sätze mit 10 Wiederholungen für den Rücken",
             language: .de, exact: false),
        Case(name: "x16 want-phrase es", message: "quiero 3 series de 10 para pecho", language: .es, exact: false),
        Case(name: "x17 want-phrase fr", message: "je veux 3 séries de 12 pour le dos", language: .fr, exact: false),
        Case(name: "x18 next-week plan", message: "next week 5x5 again, a bit heavier", exact: false),
    ]

    func testR3CorpusScores() {
        let fixes = score(Self.r3Cases, label: "R3SCORE")
        let described = score(Self.r3Descriptions, label: "R3DESCSCORE")
        XCTAssertTrue(fixes.failures.isEmpty && described.failures.isEmpty,
                      "r3 \(fixes.passed)/\(Self.r3Cases.count), descriptions \(described.passed)/\(Self.r3Descriptions.count)")
    }

    // MARK: - The round-2 invariant: account for the whole message

    /// Every number in the message, and every line or comma piece with words in it, must end up in
    /// a row, the name, the general rest, a marker or stated count, or a notice shown on screen.
    /// Checked on the FINISHED parse — leftovers escape only by becoming notices.
    private func assertWholeMessageAccounted(_ message: String,
                                             file: StaticString = #filePath, line: UInt = #line) {
        guard ExactWorkoutMatch.isExact(message, bank: Self.bank) else { return }
        let draft = ExactWorkoutText.parse(message)
        let out = ExactWorkoutMatch.build(draft, bank: Self.bank, language: .en, fallbackUnit: .lb)

        // Everything a value may legitimately land in.
        var landed: Set<Double> = []
        var weightsShown: Set<Double> = []
        var restHold: Set<Double> = []
        for item in out.items {
            landed.insert(Double(item.sets))
            landed.insert(Double(item.restSeconds))
            restHold.insert(Double(item.restSeconds))
            restHold.insert(Double(item.restSeconds) / 60)
            if let v = item.reps { landed.insert(Double(v)) }
            if let v = item.holdSeconds {
                landed.insert(Double(v)); landed.insert(Double(v) / 60)
                restHold.insert(Double(v)); restHold.insert(Double(v) / 60)
            }
            for v in item.perSetReps ?? [] { landed.insert(Double(v)) }
            for w in [item.weight] + (item.perSetWeights ?? []) {
                guard let w else { continue }
                let shown = w.unit.fromKilograms(w.kg)
                landed.insert((shown * 100).rounded() / 100)
                landed.insert(shown.rounded())
                weightsShown.insert((shown * 100).rounded() / 100)
                weightsShown.insert(shown.rounded())
            }
            // "set 1-2 at 40 lb": the 1 and 2 are set POSITIONS, landed as the per-set slots.
            for k in 1...max(1, item.sets) { landed.insert(Double(k)) }
        }
        if let v = draft.restSeconds {
            landed.insert(Double(v)); landed.insert(Double(v) / 60)
            restHold.insert(Double(v)); restHold.insert(Double(v) / 60)
        }
        if let v = draft.restUpperSeconds {
            landed.insert(Double(v)); landed.insert(Double(v) / 60)
            restHold.insert(Double(v)); restHold.insert(Double(v) / 60)
        }
        // "rest 1:30" lands as 90 s: its 1 and 30 are the clock's own parts.
        for v in landed where v >= 60 {
            landed.insert(v.truncatingRemainder(dividingBy: 60))
            landed.insert((v / 60).rounded(.down))
        }
        if let v = draft.statedCount { landed.insert(Double(v)) }
        for d in draft.dayNumbers { landed.insert(Double(d)) }
        if let r = draft.roundsSets { landed.insert(Double(r)) }
        // Superset markers (A1/B2) consume their small digits into the one supersets notice.
        if draft.supersets { for k in 1...9 { landed.insert(Double(k)) } }
        let noticeText = ExactWorkoutText.fold(out.notices.map { String(describing: $0) }
            .joined(separator: " | ")).lowercased()
        // A matched row shows the BANK's name ("Push-up" for "pushups"): the person's own words
        // live in the parser's entry texts, so both count as landings. Everything folded, because
        // the checked word tokens are folded ("Schulterdrücken" vs "schulterdrucken").
        let nameTexts = ExactWorkoutText.fold((out.items.map(\.savedName) + [out.name ?? ""] + draft.leadIn
                         + draft.entries.flatMap { [$0.text] + $0.equipmentWords })
            .joined(separator: " | ")).lowercased()

        // 1) Numbers: every numeric token is a landed value, inside a notice, a kept name, or a
        //    list marker ("1." / "2)" before a word, anywhere — flattened lists keep them inline).
        let lines = message.split(whereSeparator: \.isNewline).map(String.init)
        var markers: Set<Double> = []
        do {
            let chars = Array(message)
            var k = 0
            while k < chars.count {
                if chars[k].isNumber, k == 0 || chars[k - 1].isWhitespace {
                    var j = k
                    var digits = ""
                    while j < chars.count, chars[j].isNumber { digits.append(chars[j]); j += 1 }
                    if j < chars.count, chars[j] == "." || chars[j] == ")",
                       j + 1 < chars.count, chars[j + 1].isWhitespace || chars[j + 1].isLetter,
                       digits.count <= 2, let v = Double(digits) {
                        markers.insert(v)
                    }
                    k = j
                }
                k += 1
            }
        }
        // Numbers inside notices count in VALUE too ("42,5" said as "42.5").
        var noticeNumbers: Set<Double> = []
        for tok in ExactWorkoutText.tokenize(noticeText) where tok.number != nil {
            noticeNumbers.insert(tok.number!)
        }
        for token in ExactWorkoutText.tokenize(message) where token.number != nil {
            let v = token.number!
            let seconds = v * 60
            let accounted = landed.contains(v) || landed.contains(seconds)
                || markers.contains(v) || noticeNumbers.contains(v)
                || noticeText.contains(ExactWorkoutText.fold(token.text).lowercased())
                || nameTexts.contains(ExactWorkoutText.fold(token.text).lowercased())
                || ExactWorkoutPropertyCheck.limitInts.contains(Int(v.rounded()))
            XCTAssertTrue(accounted, "the number “\(token.text)” ended nowhere: \(message)",
                          file: file, line: line)
        }

        // 1b) A number followed by a unit word is only ever used as THAT kind (rounds 2+3): "60s"
        //     must never become a 60 lb weight, and "60 kg" must land as a weight or a notice.
        let toks = ExactWorkoutText.tokenize(message)
        for (idx, tok) in toks.enumerated() where tok.number != nil {
            guard idx + 1 < toks.count else { continue }
            let v = tok.number!
            // "70%" (round 3, N5): a percentage is never a weight.
            if toks[idx + 1].punct == "%" {
                XCTAssertFalse(weightsShown.contains(v) && !noticeNumbers.contains(v),
                               "“\(tok.text)%” was used as a weight: \(message)",
                               file: file, line: line)
                continue
            }
            guard let w = toks[idx + 1].word else { continue }
            if ExactWorkoutText.secWords.contains(w) || ExactWorkoutText.minWords.contains(w) {
                let seconds = ExactWorkoutText.minWords.contains(w) ? v * 60 : v
                let usedAsWeightOnly = weightsShown.contains(v) && !restHold.contains(seconds)
                    && !noticeNumbers.contains(v)
                XCTAssertFalse(usedAsWeightOnly,
                               "“\(tok.text)\(toks[idx + 1].text)” was used as a weight: \(message)",
                               file: file, line: line)
            }
            if ExactWorkoutText.kgWords.contains(w) || ExactWorkoutText.lbWords.contains(w) {
                let fine = weightsShown.contains(v) || noticeNumbers.contains(v)
                    || ExactWorkoutPropertyCheck.limitInts.contains(Int(v.rounded()))
                XCTAssertTrue(fine, "“\(tok.text) \(toks[idx + 1].text)” did not land as a weight or a notice: \(message)",
                              file: file, line: line)
            }
        }

        // 2) Wordful pieces: some real word of every piece survives into a row name, the workout
        //    name, or a notice — or the piece is keywords through and through.
        var pieces: [String] = []
        for lineText in lines {
            pieces.append(contentsOf: lineText.split(separator: ",").map(String.init))
        }
        for piece in pieces {
            // Markdown-table lines: the header is chrome the table reader consumes by design, and
            // each data row's values are pinned by the table CASES — the number check still runs.
            guard !piece.contains("|") else { continue }
            let words = ExactWorkoutText.tokenize(piece).compactMap(\.word)
            let real = words.filter { !Self.consumedVocabulary.contains($0) && $0.count >= 3 }
            guard !real.isEmpty else { continue }
            let survived = real.contains { word in
                nameTexts.contains(word) || noticeText.contains(word)
            }
            XCTAssertTrue(survived,
                          "the words of “\(piece.trimmingCharacters(in: .whitespaces))” ended nowhere: \(message)",
                          file: file, line: line)
        }
    }

    /// Words the parser consumes by meaning: they need no echo in the result.
    private static let consumedVocabulary: Set<String> = {
        var out: Set<String> = []
        for set in [ExactWorkoutText.setsWords, ExactWorkoutText.repsWords, ExactWorkoutText.secWords,
                    ExactWorkoutText.minWords, ExactWorkoutText.kgWords, ExactWorkoutText.lbWords,
                    ExactWorkoutText.ofWords, ExactWorkoutText.forWords, ExactWorkoutText.atWords,
                    ExactWorkoutText.restWords, ExactWorkoutText.betweenWords,
                    ExactWorkoutText.exercisesWords, ExactWorkoutText.roundsWords,
                    ExactWorkoutText.dayWords, ExactWorkoutText.connectorWords,
                    ExactWorkoutText.unsupportedWords, ExactWorkoutText.articleWords,
                    ExactWorkoutText.genericTitleWords, ExactWorkoutText.warmCoolWords,
                    ExactWorkoutMatch.fillerWords] {
            out.formUnion(set)
        }
        for phrase in ExactWorkoutText.perSideWords + ExactWorkoutText.bodyweightPhrases {
            out.formUnion(phrase)
        }
        out.formUnion(ExactWorkoutText.gearWords.keys)
        out.formUnion(ExactWorkoutText.calledWords)
        // Ordinal set positions ("first set 12 reps") land as per-set slots (round 3 row 8).
        out.formUnion(ExactWorkoutText.ordinalWords.keys)
        out.formUnion(ExactWorkoutText.perSideTailWords)
        // Table headers and chat chrome around a pasted plan ("Here is your workout:").
        out.formUnion(["weight", "gewicht", "peso", "poids", "carga",
                       "here", "your", "this", "that", "all", "with", "each", "and", "its", "own"])
        return out
    }()

    func testWholeMessageAccountingOverTheCorpus() {
        for c in Self.newCases + Self.briefCases + Self.r3Cases + Self.r3Descriptions {
            assertWholeMessageAccounted(c.message)
        }
        for message in ExactWorkoutTextTests.exactMessages
            + [ExactWorkoutTextTests.referenceMessage, ExactWorkoutTextTests.referenceFlattened] {
            assertWholeMessageAccounted(message)
        }
    }

    func testWholeMessageAccountingOverShuffledTruncatedAndJoinedCorpus() {
        var rng = SeededGenerator(seed: 0xB0BA)
        for c in Self.newCases + Self.briefCases + Self.r3Cases {
            // Joined: the same text with its line breaks flattened to commas.
            assertWholeMessageAccounted(c.message.replacingOccurrences(of: "\n", with: ", "))
            // Shuffled lines.
            let lines = c.message.split(whereSeparator: \.isNewline).map(String.init)
            if lines.count > 1 {
                var shuffled = lines
                for i in stride(from: shuffled.count - 1, to: 0, by: -1) {
                    shuffled.swapAt(i, Int(rng.next() % UInt64(i + 1)))
                }
                assertWholeMessageAccounted(shuffled.joined(separator: "\n"))
            }
            // Truncated at a character boundary (a cut-off paste still accounts for what's left).
            let cut = c.message.index(c.message.startIndex,
                                      offsetBy: max(1, c.message.count * 2 / 3))
            assertWholeMessageAccounted(String(c.message[..<cut]))
        }
    }

    func testWholeMessageAccountingOverFuzz() {
        var rng = SeededGenerator(seed: 0xFACE)
        let seeds = (Self.newCases + Self.briefCases + Self.r3Cases).map(\.message)
        let garbage: [Character] = ["x", "3", ",", ";", ":", "-", "@", "(", ")", "\n", " ", ".", "%"]
        for i in 0..<200 {
            var chars = Array(seeds[i % seeds.count])
            for _ in 0..<(rng.next() % 10) where !chars.isEmpty {
                let j = Int(rng.next() % UInt64(chars.count))
                switch rng.next() % 3 {
                case 0: chars.remove(at: j)
                case 1: chars.insert(garbage[Int(rng.next() % UInt64(garbage.count))], at: j)
                default: chars[j] = Array("0123456789x .,;:-@")[Int(rng.next() % 18)]
                }
            }
            assertWholeMessageAccounted(String(chars))
        }
    }
}
