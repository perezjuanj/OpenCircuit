// Matching the typed rows to the bank and building WorkoutItems (#504, decision 135f-135h): name
// first, the text's equipment only chooses between candidates, a gear tag never blocks a confident
// name match and never overrides the text, no confident match keeps the row as written, defaults are
// the app's own and weights are never guessed, out-of-range values are clamped AND named in a notice.

import XCTest
@testable import OpenCircuitKit

final class ExactWorkoutMatchTests: XCTestCase {
    private var bank: [Exercise] { WorkoutBuilderFixture.exercises }

    private func built(_ message: String, language: ExerciseLanguage = .en,
                       fallbackUnit: WeightUnit = .kg) -> ExactWorkoutMatch.Output {
        ExactWorkoutMatch.build(ExactWorkoutText.parse(message), bank: bank, language: language,
                                fallbackUnit: fallbackUnit)
    }

    // MARK: - The reference message builds exactly as written

    func testReferenceMessageBuildsSevenRowsInOrder() {
        for message in [ExactWorkoutTextTests.referenceMessage, ExactWorkoutTextTests.referenceFlattened] {
            let out = built(message)
            XCTAssertEqual(out.name, "Push A")
            XCTAssertEqual(out.items.count, 7)
            guard out.items.count == 7 else { continue }
            let items = out.items
            // Matched by name, the equipment in the text choosing between candidates.
            XCTAssertEqual(items[0].exerciseId, "wger-567")      // Shoulder Press (dumbbells)
            XCTAssertEqual(items[1].exerciseId, "wger-1283")     // Chest Supported Row
            XCTAssertEqual(items[2].exerciseId, "wger-75")       // Bench Press (dumbbells)
            XCTAssertEqual(items[3].exerciseId, "gw-cable-face-pull")
            XCTAssertEqual(items[4].exerciseId, "wger-272")      // Hammer Curl
            XCTAssertEqual(items[5].exerciseId, "wger-1900")     // Tricep Pushdown -> the cable pushdown
            // Every number equals the text.
            XCTAssertEqual(items.map(\.sets), Array(repeating: 3, count: 7))
            XCTAssertEqual(items.map(\.reps), [8, 8, 8, 14, 9, 14, 16])
            XCTAssertEqual(items.map(\.restSeconds), [75, 75, 75, 45, 45, 45, 45])
            XCTAssertEqual(items[0].perSetWeights, [lbw(40), lbw(40), lbw(35)])
            XCTAssertEqual(items[1].perSetWeights, [lbw(45), lbw(40), lbw(40)])
            XCTAssertEqual(items[2].weight, lbw(50))
            XCTAssertEqual(items[3].weight, lbw(42))
            XCTAssertEqual(items[4].weight, lbw(20))
            XCTAssertEqual(items[5].weight, lbw(33.5))
            // The bodyweight row: stated, so no weight and never "Add weight".
            XCTAssertEqual(items[6].bodyweight, true)
            XCTAssertNil(items[6].weight)
            // The flat weight of a per-set row mirrors its last stated set (135d).
            XCTAssertEqual(items[0].weight, lbw(35))
            XCTAssertEqual(items[1].weight, lbw(40))
            XCTAssertEqual(out.notices.filter { if case .generalRestRange = $0 { return true }; return false }.isEmpty,
                           true, "every row has its own rest, so the range notice has nothing to say")
        }
    }

    // MARK: - Matching rules (135f)

    func testEquipmentChoosesBetweenCandidates() {
        XCTAssertEqual(built("bench press (dumbbells) 3x10").items.first?.exerciseId, "wger-75")
        XCTAssertEqual(built("bench press (barbell) 3x10").items.first?.exerciseId, "wger-73")
        XCTAssertEqual(built("face pull (cable) 3x14").items.first?.exerciseId, "gw-cable-face-pull")
        XCTAssertEqual(built("face pull (band) 3x14").items.first?.exerciseId, "wger-1732")
        XCTAssertEqual(built("shoulder press (dumbbells) 3x8").items.first?.exerciseId, "wger-567")
    }

    func testAliasesCoverCommonShorthand() {
        XCTAssertEqual(built("bench press 3x10").items.first?.exerciseId, "wger-73")
        XCTAssertEqual(built("squat 3x5").items.first?.exerciseId, "everkinetic-485")
        XCTAssertEqual(built("deadlift 5x5").items.first?.exerciseId, "wger-184")
        XCTAssertEqual(built("tricep pushdown 3x12").items.first?.exerciseId, "wger-1900")
        XCTAssertEqual(built("triceps pushdown 3x12").items.first?.exerciseId, "wger-1900")
        XCTAssertEqual(built("pushdown (cable) 3x12").items.first?.exerciseId, "wger-1900")
        XCTAssertEqual(built("ohp 3x5").items.first?.exerciseId, "wger-1893")
        XCTAssertEqual(built("rdl 3x8").items.first?.exerciseId, "wger-507")
    }

    func testPluralAndCaseAndDiacriticsFold() {
        XCTAssertEqual(built("PULL-UPS 3x8").items.first?.exerciseId, "wger-475")
        XCTAssertEqual(built("hammer curls 3x12").items.first?.exerciseId, "wger-272")
        XCTAssertEqual(built("Developpe couche 3x10", language: .fr).items.first?.exerciseId, "wger-73")
    }

    func testBankNamesMatchInEveryLanguage() {
        XCTAssertEqual(built("Kniebeuge mit Langhantel 3x5", language: .de).items.first?.exerciseId, "everkinetic-485")
        XCTAssertEqual(built("Press de banca 3x10", language: .es).items.first?.exerciseId, "wger-73")
        XCTAssertEqual(built("Développé couché 3x10", language: .fr).items.first?.exerciseId, "wger-73")
        XCTAssertEqual(built("Panca piana 3x10", language: .it).items.first?.exerciseId, "wger-73")
        XCTAssertEqual(built("Supino reto 3x10", language: .pt).items.first?.exerciseId, "wger-73")
        // A language's name matches even when the app runs in another language.
        XCTAssertEqual(built("Dominadas 3x8", language: .en).items.first?.exerciseId, "wger-475")
    }

    /// The steer of 2026-12-30: a confident NAME match wins even when the text's equipment word
    /// disagrees with the bank's gear tag, and the text's "bodyweight" wins over the tag.
    func testGearTagNeverBlocksAConfidentNameMatchNorOverridesTheText() {
        // "wall sit (bodyweight)": wall sit is a hold with no gear; bodyweight stays as written.
        let a = built("wall sit (bodyweight) 3x30s").items.first
        XCTAssertEqual(a?.exerciseId, "wger-1733")
        XCTAssertEqual(a?.bodyweight, true)
        XCTAssertNil(a?.weight)
        // "goblet squat (bodyweight)": the gear tag says dumbbells; the name match still wins, the row
        // stays bodyweight, and no weight is asked for.
        let b = built("goblet squat (bodyweight) 3x12").items.first
        XCTAssertEqual(b?.exerciseId, "wger-203")
        XCTAssertEqual(b?.bodyweight, true)
        XCTAssertNil(b?.weight)
    }

    // MARK: - No confident match (135g)

    func testNoConfidentMatchKeepsTheRowAsWritten() {
        let out = built("One Arm Bent Over Row (single dumbbell) — 3 sets x 10 reps: set 1 at 45 lb, sets 2-3 at 40 lb, 75s rest")
        XCTAssertEqual(out.items.count, 1)
        let item = out.items[0]
        XCTAssertTrue(item.exerciseId.hasPrefix("typed-"), "a bank-impossible id")
        XCTAssertNil(WorkoutBuilderFixture.byId[item.exerciseId])
        XCTAssertTrue(item.savedName.localizedCaseInsensitiveContains("One Arm Bent Over Row"))
        XCTAssertEqual(item.sets, 3)
        XCTAssertEqual(item.reps, 10)
        XCTAssertEqual(item.restSeconds, 75)
        XCTAssertEqual(item.perSetWeights, [lbw(45), lbw(40), lbw(40)])
    }

    func testAmbiguousNamesAreKeptNotGuessed() {
        // "press 3x10" could be half the bank: kept as written, not guessed.
        let out = built("press 3x10")
        XCTAssertEqual(out.items.count, 1)
        XCTAssertTrue(out.items[0].exerciseId.hasPrefix("typed-"))
    }

    func testClosestOffersRankTheObviousNeighbourFirst() {
        let offers = ExactWorkoutMatch.closest(to: "One Arm Bent Over Row (single dumbbell)", bank: bank,
                                               language: .en, limit: 8)
        XCTAssertEqual(offers.first?.id, "wger-81", "Dumbbell row first: a row, and the text says dumbbell")
        XCTAssertFalse(offers.isEmpty)
    }

    func testPickKeepsThePersonsNumbers() {
        let out = built("One Arm Bent Over Row 3x10: set 1 at 45 lb, sets 2-3 at 40 lb, 75s rest")
        guard let item = out.items.first, let row = WorkoutBuilderFixture.byId["wger-81"] else {
            return XCTFail("setup")
        }
        let picked = ExactWorkoutMatch.pick(item, exercise: row, language: .en)
        XCTAssertEqual(picked.exerciseId, "wger-81")
        XCTAssertEqual(picked.sets, 3)
        XCTAssertEqual(picked.reps, 10)
        XCTAssertEqual(picked.restSeconds, 75)
        XCTAssertEqual(picked.perSetWeights, item.perSetWeights)
        XCTAssertEqual(picked.id, item.id, "the same row, so edits and logs stay its own")
    }

    // MARK: - Defaults for unstated values (135h)

    func testUnstatedValuesUseTheAppsOwnDefaults() {
        // Matched: the planner's slot defaults. Hammer curl is a biceps slot: 12 reps, 60 s rest.
        let a = built("hammer curl 3 sets at 10 kg").items.first
        XCTAssertEqual(a?.sets, 3)
        XCTAssertEqual(a?.reps, 12)
        XCTAssertEqual(a?.restSeconds, 60)
        // Sets unstated: 3.
        let b = built("hammer curl 12 reps").items.first
        XCTAssertEqual(b?.sets, 3)
        // A matched hold without seconds uses the exercise's own hold.
        let c = built("3 sets of planks").items.first
        XCTAssertEqual(c?.exerciseId, "wger-458")
        XCTAssertNotNil(c?.holdSeconds)
        XCTAssertNil(c?.reps)
        // Unmatched: 3 x 10, rest 90.
        let d = built("Zottman carry 2 sets").items.first
        XCTAssertEqual(d?.sets, 2)
        XCTAssertEqual(d?.reps, 10)
        XCTAssertEqual(d?.restSeconds, 90)
        // Weight is never guessed.
        XCTAssertNil(a?.perSetWeights)
        XCTAssertNil(b?.weight)
        XCTAssertNil(d?.weight)
    }

    func testGeneralRestRangeUsesTheLowerBoundAndSaysSo() {
        let out = built("all with 45-75 second rests: squat 3x10, lunge 3x10")
        XCTAssertEqual(out.items.map(\.restSeconds), [45, 45])
        XCTAssertTrue(out.notices.contains { if case .generalRestRange(45, 75) = $0 { return true }; return false })
    }

    // MARK: - Out-of-range values are clamped AND named (135h)

    func testOutOfRangeValuesAreClampedAndNamed() {
        let out = built("leg press 12 sets x 200 reps at 9000 kg, rest 20 min")
        XCTAssertEqual(out.items.count, 1)
        let item = out.items[0]
        XCTAssertEqual(item.sets, 10)
        XCTAssertEqual(item.reps, 100)
        XCTAssertEqual(item.restSeconds, 300)
        XCTAssertEqual(item.weight?.kg, 500)
        func has(_ field: ExactWorkoutMatch.ClampField) -> Bool {
            out.notices.contains { if case .clamped(_, let f, _, _) = $0 { return f == field }; return false }
        }
        XCTAssertTrue(has(.sets)); XCTAssertTrue(has(.reps)); XCTAssertTrue(has(.rest)); XCTAssertTrue(has(.weight))
    }

    func testRepRangeKeepsTheLowerBoundAndSaysSo() {
        let out = built("pull-ups 3x8-12")
        XCTAssertEqual(out.items.first?.reps, 8)
        XCTAssertTrue(out.notices.contains { if case .repRange(_, 8, 12) = $0 { return true }; return false })
    }

    func testCountMismatchIsNamed() {
        let out = built("these 3 exercises: bench press 3x10, barbell row 3x8")
        XCTAssertEqual(out.items.count, 2)
        XCTAssertTrue(out.notices.contains { if case .countMismatch(3, 2) = $0 { return true }; return false })
    }

    func testUnreadFragmentsAreNamed() {
        let out = built("bench press 3x10 at RPE 8")
        XCTAssertTrue(out.notices.contains { if case .unread = $0 { return true }; return false })
    }

    // MARK: - The property: every number in the plan comes from the text or a documented default

    func testEveryNumberInThePlanComesFromTheTextOrADocumentedDefault() {
        for message in ExactWorkoutTextTests.exactMessages
        + [ExactWorkoutTextTests.referenceMessage, ExactWorkoutTextTests.referenceFlattened] {
            let out = built(message)
            let numbers = ExactWorkoutPropertyCheck.numericTokens(message)
            for item in out.items {
                ExactWorkoutPropertyCheck.checkItem(item, against: numbers, message: message)
            }
        }
    }

    // MARK: - Fuzz: whatever comes in, no crash, nothing invented

    func testFuzzNeverCrashesAndNeverInventsANumber() {
        var rng = SeededGenerator(seed: 0xC0FFEE)
        let seeds = ExactWorkoutTextTests.exactMessages + ExactWorkoutTextTests.notExactMessages
        let garbage = ["x", "×", "3", ".", ",", ";", ":", "-", "—", "@", "kg", "lb", "set", "sets", "rest",
                       "(", ")", "\"", "“", "”", "\n", " ", "1.", "99999999999999999999", "0,0", "3x",
                       "x10", "séries", "Sätze", "回", "🏋️", "\u{0}", "at", "min", "s"]
        for i in 0..<400 {
            var text: String
            if i % 4 == 0 {
                text = (0..<Int(rng.next() % 40)).map { _ in garbage[Int(rng.next() % UInt64(garbage.count))] }
                    .joined(separator: rng.next() % 3 == 0 ? "" : " ")
            } else {
                var base = Array(seeds[Int(rng.next() % UInt64(seeds.count))])
                for _ in 0..<(rng.next() % 12) where !base.isEmpty {
                    let j = Int(rng.next() % UInt64(base.count))
                    switch rng.next() % 3 {
                    case 0: base.remove(at: j)
                    case 1: base.insert(garbage[Int(rng.next() % UInt64(garbage.count))].first ?? "x", at: j)
                    default: base[j] = "0123456789x× .,;:-@".randomElement(using: &rng)!
                    }
                }
                text = String(base)
            }
            _ = ExactWorkoutText.isExact(text)
            let out = ExactWorkoutMatch.build(ExactWorkoutText.parse(text), bank: bank, language: .en,
                                              fallbackUnit: .kg)
            let numbers = ExactWorkoutPropertyCheck.numericTokens(text)
            for item in out.items {
                ExactWorkoutPropertyCheck.checkItem(item, against: numbers, message: text)
            }
        }
    }

    // MARK: - Helpers

    private func lbw(_ v: Double) -> WorkoutWeight { WorkoutWeight(kg: WeightUnit.lb.toKilograms(v), unit: .lb) }

    // MARK: - Steer 2026-12-30: the one-arm row and the mistagged Russian twist

    /// Upstream has no one-arm dumbbell row: the row keeps the person's whole words (equipment
    /// included), is never turned into the two-arm Dumbbell row, and the picker's closest list
    /// puts Dumbbell row first because of their own "single dumbbell" words.
    func testOneArmRowKeepsItsWordsAndTheClosestListPutsDumbbellRowFirst() {
        let out = built("""
        1. One Arm Bent Over Row (single dumbbell) — 3 sets x 8 reps: set 1 at 45 lb, sets 2-3 at 40 lb, 75s rest
        """)
        let row = out.items[0]
        XCTAssertTrue(row.exerciseId.hasPrefix(ExactWorkoutMatch.typedIdPrefix), row.exerciseId)
        XCTAssertNotEqual(row.exerciseId, "wger-81", "never silently the two-arm Dumbbell row")
        XCTAssertEqual(row.savedName, "One Arm Bent Over Row (single dumbbell)", "the person's whole words")
        XCTAssertEqual(row.sets, 3)
        XCTAssertEqual(row.reps, 8)
        XCTAssertEqual(row.restSeconds, 75)
        XCTAssertEqual(row.perSetWeights, [lbw(45), lbw(40), lbw(40)])
        let closest = ExactWorkoutMatch.closest(to: row.savedName, bank: bank, language: .en)
        XCTAssertEqual(closest.first?.id, "wger-81", "Dumbbell row first: \(closest.map(\.id))")
    }

    /// The bank's Russian twist will carry a dumbbells gear tag (its picture shows one). The text
    /// says bodyweight: the tag never blocks the confident name match and never overrides the text,
    /// so the row matches and stays bodyweight with no weight asked for. Equipment in the text only
    /// chooses BETWEEN candidates; it never adds or removes something the person wrote.
    func testAGearTagNeverBlocksAConfidentNameMatchNorOverridesTheText() throws {
        let tagged = try JSONDecoder().decode(Exercise.self, from: Data("""
        {"id": "wger-1193", "name": "Russian twist", "names": {"de": "Russian Twist", "es": "Giro ruso",
         "fr": "Russian twist", "it": "Russian twist", "pt": "Giro russo"}, "slot": "core",
         "gear": ["dumbbells"], "skipFor": [], "family": "twist", "level": "standard",
         "perSide": false, "still": "still", "animated": false, "stepsLicense": "CC-BY-SA 4.0",
         "muscles": {"primary": ["obliques"], "secondary": ["abs"]}, "steps": {"en": ["Twist."]}}
        """.utf8))
        let grown = bank + [tagged]
        let out = ExactWorkoutMatch.build(ExactWorkoutText.parse("Russian Twist (bodyweight) — 3 sets x 20 reps, 45s rest"),
                                          bank: grown, language: .en, fallbackUnit: .lb)
        let row = out.items[0]
        XCTAssertEqual(row.exerciseId, "wger-1193", "the gear tag never blocks the name match")
        XCTAssertEqual(row.bodyweight, true, "the text's bodyweight wins over the tag")
        XCTAssertNil(row.weight, "no weight is asked for")
        XCTAssertNil(row.perSetWeights)
        XCTAssertEqual(row.sets, 3)
        XCTAssertEqual(row.reps, 20)
        XCTAssertEqual(row.restSeconds, 45)
        // And the text's equipment never invents a weight on a row that stated none.
        let plain = ExactWorkoutMatch.build(ExactWorkoutText.parse("Russian Twist — 3 sets x 20 reps, 45s rest"),
                                            bank: grown, language: .en, fallbackUnit: .lb)
        XCTAssertEqual(plain.items[0].exerciseId, "wger-1193")
        XCTAssertNil(plain.items[0].weight)
        XCTAssertNil(plain.items[0].bodyweight, "bodyweight is only set when the person said it")
    }
}

/// The documented-default property (the brief's proof line): every number in a built plan appears in
/// the text, or is one of the app's documented defaults, or is a limit a notice named.
enum ExactWorkoutPropertyCheck {
    /// The app's own defaults (135h): planner sets/reps/rest by slot, the unmatched-row defaults, and
    /// the bank's own hold seconds.
    static let defaultInts: Set<Int> = [3, 10, 12, 45, 60, 90]
    /// The limits a clamp can land on (named in a notice).
    static let limitInts: Set<Int> = [1, 5, 10, 100, 300, 500]

    /// Every number the text states, in every reading the parser may give it: as written, ×60 for
    /// minutes, and m*60+s for a m:ss clock.
    static func numericTokens(_ text: String) -> Set<Double> {
        var out: Set<Double> = []
        let folded = text.replacingOccurrences(of: ",", with: ".")
        var current = ""
        func flush() {
            if let v = Double(current), v.isFinite { out.insert(v); out.insert(v * 60) }
            current = ""
        }
        for ch in folded {
            if ch.isNumber || (ch == "." && !current.isEmpty && !current.contains(".")) {
                current.append(ch)
            } else { flush() }
        }
        flush()
        // m:ss readings.
        let parts = text.split(whereSeparator: { !$0.isNumber && $0 != ":" })
        for part in parts where part.contains(":") {
            let bits = part.split(separator: ":")
            if bits.count == 2, let m = Int(bits[0]), let s = Int(bits[1]) { out.insert(Double(m * 60 + s)) }
        }
        return out
    }

    static func checkItem(_ item: WorkoutItem, against numbers: Set<Double>, message: String,
                          file: StaticString = #filePath, line: UInt = #line) {
        func ok(_ v: Int) -> Bool {
            numbers.contains(Double(v)) || defaultInts.contains(v) || limitInts.contains(v)
        }
        func okWeight(_ w: WorkoutWeight?) -> Bool {
            guard let w else { return true }
            let shown = w.unit.fromKilograms(w.kg)
            return numbers.contains((shown * 100).rounded() / 100) || numbers.contains(shown.rounded())
                || limitInts.contains(Int(w.kg.rounded()))
        }
        XCTAssertTrue(ok(item.sets), "sets \(item.sets) not from the text: \(message)", file: file, line: line)
        if let reps = item.reps {
            XCTAssertTrue(ok(reps), "reps \(reps) not from the text: \(message)", file: file, line: line)
        }
        if let hold = item.holdSeconds {
            // A matched hold may use the exercise's own seconds (the app's default for it).
            let bankHolds = Set(WorkoutBuilderFixture.exercises.compactMap(\.hold).map(Double.init))
            XCTAssertTrue(ok(hold) || bankHolds.contains(Double(hold)),
                          "hold \(hold) not from the text: \(message)", file: file, line: line)
        }
        XCTAssertTrue(ok(item.restSeconds), "rest \(item.restSeconds) not from the text: \(message)",
                      file: file, line: line)
        XCTAssertTrue(okWeight(item.weight), "weight not from the text: \(message)", file: file, line: line)
        for w in item.perSetWeights ?? [] {
            XCTAssertTrue(okWeight(w), "per-set weight not from the text: \(message)", file: file, line: line)
        }
        for r in item.perSetReps ?? [] {
            XCTAssertTrue(ok(r), "per-set reps \(r) not from the text: \(message)", file: file, line: line)
        }
    }
}

extension String {
    fileprivate func randomElement(using rng: inout SeededGenerator) -> Character? {
        isEmpty ? nil : Array(self)[Int(rng.next() % UInt64(count))]
    }
}
