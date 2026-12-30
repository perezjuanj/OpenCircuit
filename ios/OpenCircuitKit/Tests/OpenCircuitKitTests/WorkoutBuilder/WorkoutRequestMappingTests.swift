import XCTest
@testable import OpenCircuitKit

/// Decision 133g: Swift, not the model, turns the named words into the focus and emphasis, and an
/// entry only counts when its quote really is in the message.
final class WorkoutRequestMappingTests: XCTestCase {
    private typealias W = WorkoutRequestReadingGlue.TrainWord

    private func map(_ trained: Set<W>, avoid: Set<W> = []) -> (WorkoutFocus?, WorkoutEmphasis?) {
        WorkoutRequestReadingGlue.focusAndEmphasis(trained: trained, avoided: avoid)
    }

    func testTheBriefsMessagesMapRight() {
        // "upper body workout focusing on pull/push exercises"
        XCTAssertEqual(map([.upperBody, .pull]).0, .pull)
        XCTAssertEqual(map([.upperBody, .push]).0, .push)
        // "leg workout focused on hamstrings" (and no skipped areas is the reader's side)
        XCTAssertEqual(map([.legs, .hamstrings]).0, .lowerBody)
        XCTAssertEqual(map([.legs, .hamstrings]).1, .hamstrings)
        // "glutes"
        XCTAssertEqual(map([.glutes]).0, .lowerBody)
        XCTAssertEqual(map([.glutes]).1, .glutes)
        // "upper body workout"
        XCTAssertEqual(map([.upperBody]).0, .upperBody)
        XCTAssertNil(map([.upperBody]).1)
        // "chest day"
        XCTAssertEqual(map([.chest]).0, .push)
        XCTAssertEqual(map([.chest]).1, .chest)
        // "back and biceps": a plain pull day, no single emphasis.
        XCTAssertEqual(map([.back, .biceps]).0, .pull)
        XCTAssertNil(map([.back, .biceps]).1)
        // "arms and abs"
        XCTAssertEqual(map([.arms, .abs]).0, .upperBody)
        XCTAssertEqual(map([.arms, .abs]).1, .arms)
        // "surprise me" / "30 minutes": nothing named, nothing set.
        XCTAssertEqual(map([]).0, nil)
        XCTAssertEqual(map([]).1, nil)
    }

    func testMoreMappings() {
        XCTAssertEqual(map([.biceps]).0, .pull)
        XCTAssertEqual(map([.biceps]).1, .biceps)
        XCTAssertEqual(map([.lats]).0, .pull)
        XCTAssertEqual(map([.lats]).1, .back)
        XCTAssertEqual(map([.shoulders, .triceps]).0, .push)
        XCTAssertNil(map([.shoulders, .triceps]).1)
        XCTAssertEqual(map([.abs]).0, WorkoutFocus.core)
        XCTAssertNil(map([.abs]).1, "a core day carries no emphasis")
        XCTAssertEqual(map([.legs, .shoulders]).0, .fullBody)
        XCTAssertEqual(map([.fullBody]).0, .fullBody)
        XCTAssertEqual(map([.quads]).1, WorkoutEmphasis.quads)
        XCTAssertEqual(map([.hamstrings, .glutes]).0, .lowerBody)
        XCTAssertNil(map([.hamstrings, .glutes]).1)
    }

    func testAvoidSubtracts() {
        // "upper body, no pulling" -> push; the reverse -> pull.
        XCTAssertEqual(map([.upperBody], avoid: [.pull]).0, .push)
        XCTAssertEqual(map([.upperBody], avoid: [.push]).0, .pull)
        // "full body but no legs" -> upper; "full body, skip the upper body" -> lower.
        XCTAssertEqual(map([.fullBody], avoid: [.legs]).0, .upperBody)
        XCTAssertEqual(map([.fullBody], avoid: [.upperBody]).0, .lowerBody)
        // An avoided word also never counts as trained.
        XCTAssertEqual(map([.upperBody, .pull], avoid: [.pull]).0, .push)
        // Avoiding alone names no focus.
        XCTAssertNil(map([], avoid: [.pull]).0)
    }

    /// The 132t case and more, now a Swift scan (133g): the closed vocabulary is read straight from
    /// the message, skip/avoid quotes are cut out first, and a negator flips a word to avoided.
    func testTheScanReadsTheClosedVocabulary() {
        func scan(_ m: String, consumed: [String] = []) -> (trained: Set<W>, avoided: Set<W>) {
            WorkoutRequestReadingGlue.scanned(message: m, consumedQuotes: consumed)
        }
        // The brief's complaint, deterministically right whatever the model returns:
        XCTAssertTrue(scan("give me an upper body workout focusing on pull exercises").trained.isSuperset(of: [.upperBody, .pull]))
        XCTAssertTrue(scan("build me an upper body workout focusing on push exercises").trained.isSuperset(of: [.upperBody, .push]))
        XCTAssertTrue(scan("upper body push").trained.isSuperset(of: [.upperBody, .push]))
        XCTAssertTrue(scan("tren superior enfocado en empuje").trained.isSuperset(of: [.upperBody, .push]))
        XCTAssertTrue(scan("haut du corps, surtout du tirage").trained.contains(.pull))
        // Compact phrasings in the six languages:
        XCTAssertTrue(scan("Brusttag").trained.contains(.chest))
        XCTAssertTrue(scan("giornata di spinta, petto e spalle").trained.isSuperset(of: [.push, .chest, .shoulders]))
        XCTAssertTrue(scan("gainage, une vingtaine de minutes").trained.contains(.core))
        XCTAssertTrue(scan("treino de puxar com halteres").trained.contains(.pull))
        XCTAssertTrue(scan("Beintag mit Schwerpunkt auf den Beinbeugern").trained.isSuperset(of: [.legs, .hamstrings]))
        XCTAssertTrue(scan("jambes avec focus ischio-jambiers").trained.isSuperset(of: [.legs, .hamstrings]))
        XCTAssertTrue(scan("quiero brazos mas grandes").trained.contains(.arms))
        // Negation flips the side; the negated word never counts as trained:
        XCTAssertTrue(scan("upper body, no pulling").avoided.contains(.pull))
        XCTAssertFalse(scan("upper body, no pulling").trained.contains(.pull))
        XCTAssertTrue(scan("Oberkörper, aber nichts fürs Drücken").avoided.contains(.push))
        XCTAssertTrue(scan("haut du corps mais pas de développé").avoided.contains(.push))
        // Pain words live in skip quotes and are cut before the scan:
        XCTAssertFalse(scan("40 min, just dumbbells, my shoulder's been bugging me",
                            consumed: ["my shoulder's been bugging me"]).trained.contains(.shoulders))
        XCTAssertFalse(scan("upper body but my wrists hurt doing push ups",
                            consumed: ["my wrists hurt doing push ups"]).trained.contains(.push))
        // Nothing named, nothing scanned:
        XCTAssertTrue(scan("surprise me").trained.isEmpty)
        XCTAssertTrue(scan("30 minutes").trained.isEmpty)
        XCTAssertTrue(scan("quick hotel room thing, 15 minutes, no equipment").trained.isEmpty)
        // "back squat" is a leg exercise, not back work; "college" never matches "leg"; the pt
        // "quadril" is the hip, not the quads.
        XCTAssertFalse(scan("barbell back squats, 45 minutes").trained.contains(.back))
        XCTAssertFalse(scan("college gym session").trained.contains(.legs))
        XCTAssertFalse(scan("poupar o tornozelo e o quadril").trained.contains(.quads))
    }

    /// The scan's words run through the same mapping as the model's: the complaint's message ends
    /// at a pull day with no guessing anywhere.
    func testScanAndMappingTogetherReadTheComplaint() {
        let scan = WorkoutRequestReadingGlue.scanned(
            message: "give me an upper body workout focusing on pull exercises", consumedQuotes: [])
        let (focus, emphasis) = WorkoutRequestReadingGlue.focusAndEmphasis(
            trained: scan.trained.subtracting(scan.avoided), avoided: scan.avoided)
        XCTAssertEqual(focus, .pull)
        XCTAssertNil(emphasis)
        let negated = WorkoutRequestReadingGlue.scanned(message: "upper body, no pulling", consumedQuotes: [])
        let mapped = WorkoutRequestReadingGlue.focusAndEmphasis(
            trained: negated.trained.subtracting(negated.avoided), avoided: negated.avoided)
        XCTAssertEqual(mapped.focus, .push)
    }

    func testQuotesMustBeInTheMessage() {
        let message = "Rücken und Bizeps mit Kurzhanteln, bitte!"
        XCTAssertTrue(WorkoutRequestReadingGlue.quoted("Rücken und Bizeps", in: message))
        XCTAssertTrue(WorkoutRequestReadingGlue.quoted("rucken und bizeps", in: message), "case and diacritics fold")
        XCTAssertTrue(WorkoutRequestReadingGlue.quoted("Kurzhanteln bitte", in: message), "punctuation folds")
        XCTAssertFalse(WorkoutRequestReadingGlue.quoted("shoulder", in: message))
        XCTAssertFalse(WorkoutRequestReadingGlue.quoted("", in: message), "an empty quote proves nothing")
        XCTAssertFalse(WorkoutRequestReadingGlue.quoted("Bizeps Rücken", in: message), "order matters")
    }

    /// The broad area words carry a closed vocabulary, so a quote that never names the area is
    /// dropped ("surprise me" must not come back as a full-body area).
    func testAreaWordsNeedTheirNameInTheQuote() {
        func named(_ w: W, _ q: String) -> Bool { WorkoutRequestReadingGlue.areaNamed(w, inQuote: q) }
        XCTAssertTrue(named(.legs, "Beintag mit Schwerpunkt"))
        XCTAssertTrue(named(.legs, "piernas con barra"))
        XCTAssertTrue(named(.upperBody, "haut du corps"))
        XCTAssertTrue(named(.upperBody, "tren superior enfocado"))
        XCTAssertTrue(named(.push, "Fokus auf Drücken"))
        XCTAssertTrue(named(.push, "día de empuje"))
        XCTAssertTrue(named(.pull, "mostly pulling"))
        XCTAssertTrue(named(.pull, "treino de puxar"))
        XCTAssertTrue(named(.fullBody, "tout le corps"))
        XCTAssertTrue(named(.core, "gainage"))
        XCTAssertFalse(named(.fullBody, "surprise me"))
        XCTAssertFalse(named(.fullBody, "quick hotel room thing"))
        XCTAssertFalse(named(.upperBody, "my shoulder's been bugging me"))
        XCTAssertFalse(named(.legs, "college athlete"), "a word boundary starts every match")
        XCTAssertFalse(named(.lowerBody, "mein Knie tut weh"))
        XCTAssertTrue(named(.hamstrings, "anything at all"), "muscle words are exempt: their slang is open")
    }

    /// The reading carries the emphasis with the focus: applying a read that states a focus clears a
    /// stale emphasis, and one that states neither keeps both.
    func testEmphasisRidesWithFocusWhenApplied() {
        let current = WorkoutRequest(gear: [.dumbbells], focus: .lowerBody, emphasis: .hamstrings)
        let statesFocus = WorkoutRequestReading(focus: .push).applied(to: current)
        XCTAssertEqual(statesFocus.focus, .push)
        XCTAssertNil(statesFocus.emphasis)
        let statesBoth = WorkoutRequestReading(focus: .pull, emphasis: .back).applied(to: current)
        XCTAssertEqual(statesBoth.emphasis, .back)
        let statesNothing = WorkoutRequestReading().applied(to: current)
        XCTAssertEqual(statesNothing.focus, .lowerBody)
        XCTAssertEqual(statesNothing.emphasis, .hamstrings)
    }
}
