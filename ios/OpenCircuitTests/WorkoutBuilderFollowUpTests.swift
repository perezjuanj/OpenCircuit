import OpenCircuitKit
import XCTest
@testable import OpenCircuit

/// The follow-ups from the second review of part 1 that aren't model merges (those are in
/// `WorkoutEditorLateAnswerTests`): S1 (Options beside Shuffle at accessibility sizes), N1 (VoiceOver
/// names the exercise), N4 (an alert, so "Keep my changes" shows on iOS 26), the card's Return key, and
/// decision 132p ("Only 3 exercises fit your options.").
@MainActor
final class WorkoutBuilderFollowUpTests: XCTestCase {
    private var ios: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }

    // MARK: 132p

    func testAShortBuildSaysHowManyFitUntilARowChanges() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wb-few-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "wb-few-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        WorkoutBuilderSettings.remember(WorkoutRequest(minutes: 90, gear: [.dumbbells]), defaults)
        let store = SavedWorkoutStore(file: SavedWorkoutFile(url: dir.appendingPathComponent(SavedWorkouts.fileName)))
        await store.load()
        let library = ExerciseLibrary(preloaded: try XCTUnwrap(ExerciseLibrary.readBundledBank()))
        let m = WorkoutEditorModel(mode: .build, store: store, library: library, defaults: defaults, seed: { 1 })
        XCTAssertNil(m.fewFit, "a full body build with dumbbells fills the time")
        m.change { $0.focus = .upperBody; $0.skipped = [.shoulder] }
        let few = try XCTUnwrap(m.fewFit)
        XCTAssertEqual(few, m.items.count)
        XCTAssertEqual(WorkoutBuilderCopy.onlyFit(few), "Only \(few) exercises fit your options.")
        m.remove(try XCTUnwrap(m.items.first).id)
        XCTAssertNil(m.fewFit, "after a row change the rows are the person's")
    }

    func testTheLineHasOneSentencePerCount() {
        XCTAssertEqual(WorkoutBuilderCopy.onlyFit(1), "Only 1 exercise fits your options.")
        XCTAssertEqual(WorkoutBuilderCopy.onlyFit(3), "Only 3 exercises fit your options.")
    }

    // MARK: N1

    func testSwapAndAboutNameTheirExercise() throws {
        XCTAssertEqual(WorkoutBuilderCopy.swap("Goblet squat"), "Swap Goblet squat")
        XCTAssertEqual(WorkoutBuilderCopy.about("Goblet squat"), "About Goblet squat")
        let view = try source("OpenCircuit/WorkoutBuilder/WorkoutEditorView.swift")
        XCTAssertTrue(view.contains(".accessibilityLabel(WorkoutBuilderCopy.swap(library.name(of: item)))"))
        XCTAssertTrue(view.contains(".accessibilityLabel(WorkoutBuilderCopy.about(library.name(of: item)))"))
        XCTAssertFalse(view.contains(".accessibilityLabel(WorkoutBuilderCopy.swap)"))
        XCTAssertFalse(view.contains(".accessibilityLabel(WorkoutBuilderCopy.exerciseInfo)"))
    }

    // MARK: N4

    func testReplaceYourChangesIsAnAlertWithBothButtons() throws {
        let view = try source("OpenCircuit/WorkoutBuilder/WorkoutEditorView.swift")
        let alert = try XCTUnwrap(view.range(of: ".alert(WorkoutBuilderCopy.replaceTitle"))
        let body = String(view[alert.lowerBound...].prefix(700))
        XCTAssertTrue(body.contains("WorkoutBuilderCopy.keepEditing"))
        XCTAssertTrue(body.contains("WorkoutBuilderCopy.replace,"))
        XCTAssertTrue(body.contains("set: { _ in }"), "the setter can't empty the question before Replace reads it")
        XCTAssertFalse(view.contains(".confirmationDialog(WorkoutBuilderCopy.replaceTitle"))
    }

    // MARK: S1

    func testAtAccessibilitySizesTheToolbarHoldsOnlyCancelAndSave() throws {
        let view = try source("OpenCircuit/WorkoutBuilder/WorkoutEditorView.swift")
        XCTAssertTrue(view.contains("private var optionsInHeader: Bool { typeSize.isAccessibilitySize && model.hasOptions }"))
        XCTAssertTrue(view.contains("if model.hasOptions && !optionsInHeader {"), "the toolbar's Options steps aside")
        let shuffleRow = try XCTUnwrap(view.range(of: "HStack(spacing: 20) { shuffleButton; headerOptionsButton }"))
        XCTAssertNotNil(shuffleRow)
        let fits = try XCTUnwrap(view.range(of: "case .nothingFits(let reason):"))
        XCTAssertTrue(String(view[fits.lowerBound...].prefix(600)).contains("headerOptionsButton"),
                      "nothing fits has no header, so Options stays reachable there")
    }

    // MARK: The card's Return key (131q kept; 135i changed what a paste does)

    /// The Return key still submits, but a PASTED line break is kept now (a list's lines carry its
    /// exercises) and nothing is ever cut in the field: too long is said on screen instead.
    func testReturnInTheCardsTextBoxSubmitsAndAPasteKeepsItsLineBreaks() throws {
        let card = try source("OpenCircuit/WorkoutBuilder/MyWorkoutsCard.swift")
        let change = try XCTUnwrap(card.range(of: ".onChange(of: message) { old, new in"))
        let body = String(card[change.lowerBound...].prefix(900))
        XCTAssertTrue(body.contains("new.filter(\\.isNewline).count == old.filter(\\.isNewline).count + 1"),
                      "only the typed Return submits")
        XCTAssertTrue(body.contains("submit(text)"))
        XCTAssertFalse(body.contains("joined(separator: \" \")"), "a pasted line break is never turned into a space")
        XCTAssertFalse(body.contains("capped("), "nothing is cut silently (135i)")
        // Both limits are said on screen, with the count, before anything is built.
        XCTAssertTrue(card.contains("WorkoutBuilderCopy.tooLong(text.count)"))
        XCTAssertTrue(card.contains("WorkoutBuilderCopy.tooLongForModel(text.count)"))
    }
}
