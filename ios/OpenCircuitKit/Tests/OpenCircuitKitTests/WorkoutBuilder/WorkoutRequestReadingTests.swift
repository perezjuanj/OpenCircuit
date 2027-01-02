import XCTest
@testable import OpenCircuitKit

/// Decision 131j: the text box glue, with a stubbed model.
final class WorkoutRequestReadingTests: XCTestCase {

    private actor Stub: WorkoutRequestReader {
        enum Step { case reply(WorkoutRequestReading), refuse, hang }
        var steps: [Step]
        var prompts: [String] = []
        init(_ steps: [Step]) { self.steps = steps }

        struct Refused: Error {}

        func read(prompt: String) async throws -> WorkoutRequestReading {
            prompts.append(prompt)
            let step = steps.isEmpty ? .refuse : steps.removeFirst()
            switch step {
            case .reply(let r): return r
            case .refuse: throw Refused()
            case .hang:
                // Ignores cancellation on purpose: the timeout must still win.
                let end = Date().addingTimeInterval(2)
                while Date() < end { await Task.yield() }
                return WorkoutRequestReading(minutes: 30)
            }
        }
    }

    func testPrefixIsPinned() {
        XCTAssertEqual(WorkoutRequestReadingGlue.prefix, "Workout request from a gym app user: ")
        XCTAssertEqual(WorkoutRequestReadingGlue.prompt(for: "30 min legs"), "Workout request from a gym app user: 30 min legs")
    }

    func testThePromptCarriesThePrefix() async {
        let stub = Stub([.reply(WorkoutRequestReading(minutes: 30))])
        _ = await WorkoutRequestReadingGlue.read("legs, 30 minutes", with: stub)
        let prompts = await stub.prompts
        XCTAssertEqual(prompts, ["Workout request from a gym app user: legs, 30 minutes"])
    }

    func testInputIsCappedAt200Characters() async {
        let long = String(repeating: "a", count: 500)
        XCTAssertEqual(WorkoutRequestReadingGlue.capped(long).count, 200)
        let stub = Stub([.reply(WorkoutRequestReading())])
        _ = await WorkoutRequestReadingGlue.read(long, with: stub)
        let prompt = await stub.prompts.first ?? ""
        XCTAssertEqual(prompt.count, WorkoutRequestReadingGlue.prefix.count + 200)
    }

    func testRefusalTwiceIsCouldNotRead() async {
        let stub = Stub([.refuse, .refuse])
        let result = await WorkoutRequestReadingGlue.read("something nice", with: stub)
        XCTAssertEqual(result, .failure(.couldNotRead))
        let count = await stub.prompts.count
        XCTAssertEqual(count, 2, "one retry, no more")
    }

    func testOneRetryRecovers() async {
        let stub = Stub([.refuse, .reply(WorkoutRequestReading(minutes: 50))])
        let result = await WorkoutRequestReadingGlue.read("chest and triceps, 50 min", with: stub)
        XCTAssertEqual(result, .success(WorkoutRequestReading(minutes: 50)))
    }

    func testTimeoutIsCouldNotRead() async {
        let stub = Stub([.hang])
        let start = Date()
        let result = await WorkoutRequestReadingGlue.read("something nice", with: stub, timeout: .milliseconds(100))
        XCTAssertEqual(result, .failure(.couldNotRead))
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5, "the timeout wins over a hung reader")
        XCTAssertEqual(WorkoutRequestReadingGlue.timeout, .seconds(15))
    }

    func testEmptyMessageAsksNothing() async {
        let stub = Stub([])
        let result = await WorkoutRequestReadingGlue.read("   ", with: stub)
        XCTAssertEqual(result, .failure(.empty))
        let count = await stub.prompts.count
        XCTAssertEqual(count, 0)
    }

    func testNotStatedKeepsTheCurrentValue() {
        let current = WorkoutRequest(minutes: 55, gear: [.barbell, .bench], focus: .push, skipped: [.wrist], effort: .harder)
        XCTAssertEqual(WorkoutRequestReading().applied(to: current), current)
        XCTAssertEqual(WorkoutRequestReading(minutes: 0, skipped: []).applied(to: current), current)
        var expected = current
        expected.focus = .pull
        XCTAssertEqual(WorkoutRequestReading(focus: .pull).applied(to: current), expected)
        // "No equipment" stated is a real value.
        expected.gear = []
        XCTAssertEqual(WorkoutRequestReading(gear: [], focus: .pull).applied(to: current), expected)
    }

    func testEveryAreaAtOnceCountsAsNotStated() {
        let current = WorkoutRequest(minutes: 40, gear: [], skipped: [.knee])
        XCTAssertEqual(WorkoutRequestReading(skipped: Set(BodyArea.allCases)).applied(to: current).skipped, [.knee])
        XCTAssertEqual(WorkoutRequestReading(skipped: [.hip, .ankle]).applied(to: current).skipped, [.hip, .ankle])
    }

    func testOutOfRangeMinutesAreClamped() {
        let current = WorkoutRequest(minutes: 40, gear: [])
        XCTAssertEqual(WorkoutRequestReading(minutes: 5).applied(to: current).minutes, 15)
        XCTAssertEqual(WorkoutRequestReading(minutes: 180).applied(to: current).minutes, 90)
        XCTAssertEqual(WorkoutRequestReading(minutes: 33).applied(to: current).minutes, 35)
    }
}

/// Decision 131k and the brief's typed-value rules.
final class TypedValueTests: XCTestCase {
    private let us = Locale(identifier: "en_US")
    private let de = Locale(identifier: "de_DE")

    func testWholeStringMustParse() {
        XCTAssertEqual(TypedValue.number("12.5", locale: us), 12.5)
        XCTAssertEqual(TypedValue.number(" 20 ", locale: us), 20)
        XCTAssertNil(TypedValue.number("12abc", locale: us))
        XCTAssertNil(TypedValue.number("1.2.3", locale: us))
        XCTAssertNil(TypedValue.number("", locale: us))
        XCTAssertNil(TypedValue.number("12,5", locale: us), "grouping is not a decimal point")
    }

    func testUsesTheLocale() {
        XCTAssertEqual(TypedValue.number("12,5", locale: de), 12.5)
        XCTAssertNil(TypedValue.number("12.5.", locale: de))
    }

    func testWeightLimits() {
        XCTAssertEqual(TypedValue.weight("0", unit: .kg, locale: us), .failure(.notPositive))
        XCTAssertEqual(TypedValue.weight("-5", unit: .kg, locale: us), .failure(.notPositive))
        XCTAssertEqual(TypedValue.weight("501", unit: .kg, locale: us), .failure(.tooLarge))
        XCTAssertEqual(TypedValue.weight("500", unit: .kg, locale: us), .success(WorkoutWeight(kg: 500, unit: .kg)))
        XCTAssertEqual(TypedValue.weight("1103", unit: .lb, locale: us), .failure(.tooLarge))
        guard case .success(let w) = TypedValue.weight("35", unit: .lb, locale: us) else { return XCTFail() }
        XCTAssertEqual(w.unit, .lb)
        XCTAssertEqual(w.kg, 35 * 0.45359237, accuracy: 1e-9)
        XCTAssertEqual(TypedValue.weight("abc", unit: .kg, locale: us), .failure(.notANumber))
    }

    func testRepsAreWholeAndBounded() {
        XCTAssertEqual(TypedValue.reps("12", locale: us), .success(12))
        XCTAssertEqual(TypedValue.reps("12.5", locale: us), .failure(.notANumber))
        XCTAssertEqual(TypedValue.reps("0", locale: us), .failure(.notPositive))
        XCTAssertEqual(TypedValue.reps("101", locale: us), .failure(.tooLarge))
    }

    func testEditTextRoundTripsThroughBothUnits() {
        let w = WorkoutWeight(kg: 35 * 0.45359237, unit: .lb)
        XCTAssertEqual(TypedValue.editText(w, in: .lb, locale: us), "35")
        XCTAssertEqual(TypedValue.editText(w, in: .kg, locale: us), "15.88")
        XCTAssertEqual(TypedValue.editText(WorkoutWeight(kg: 12.5, unit: .kg), in: .kg, locale: de), "12,5")
    }
}

/// The weight field's draft: saved on commit only, and safe across a unit flip.
final class WeightDraftTests: XCTestCase {
    private let us = Locale(identifier: "en_US")

    func testTypingDoesNotSaveUntilCommit() {
        var draft = WeightDraft(saved: nil, unit: .kg, locale: us)
        draft.text = "20"
        XCTAssertNil(draft.saved, "never per keystroke")
        XCTAssertEqual(draft.commit(locale: us), WorkoutWeight(kg: 20, unit: .kg))
    }

    func testTypeFlipFlipBackLeave() {
        var draft = WeightDraft(saved: nil, unit: .lb, locale: us)
        draft.text = "45"                                  // typed in pounds, not committed
        draft.unitChanged(to: .kg, locale: us)               // the setting flips
        XCTAssertEqual(draft.saved?.unit, .lb, "saved in the unit it was typed in")
        XCTAssertEqual(draft.saved?.kg ?? 0, 45 * 0.45359237, accuracy: 1e-9)
        XCTAssertEqual(draft.text, "20.41", "shown in kilograms now")
        draft.unitChanged(to: .lb, locale: us)               // and back
        XCTAssertEqual(draft.text, "45")
        let left = draft.commit(locale: us)                  // leaving the screen
        XCTAssertEqual(left?.kg ?? 0, 45 * 0.45359237, accuracy: 1e-9, "never read as 45 kg")
        XCTAssertEqual(left?.unit, .lb)
    }

    func testAnUnreadableDraftIsClearedOnFlip() {
        var draft = WeightDraft(saved: WorkoutWeight(kg: 10, unit: .kg), unit: .kg, locale: us)
        draft.text = "12abc"
        draft.unitChanged(to: .lb, locale: us)
        XCTAssertEqual(draft.saved, WorkoutWeight(kg: 10, unit: .kg), "the stored weight stays")
        XCTAssertEqual(draft.text, "22.05", "the bad draft is gone; the stored weight shows in pounds")
    }

    func testRefusedValuesKeepTheStoredWeight() {
        var draft = WeightDraft(saved: WorkoutWeight(kg: 10, unit: .kg), unit: .kg, locale: us)
        draft.text = "600"
        XCTAssertEqual(draft.commit(locale: us), WorkoutWeight(kg: 10, unit: .kg))
        XCTAssertEqual(draft.problem, .tooLarge)
        draft.text = "0"
        draft.commit(locale: us)
        XCTAssertEqual(draft.problem, .notPositive)
        draft.text = ""
        XCTAssertNil(draft.commit(locale: us), "an empty field clears the weight")
    }
}
