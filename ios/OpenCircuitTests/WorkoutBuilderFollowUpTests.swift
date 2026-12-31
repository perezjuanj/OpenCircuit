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

    // MARK: The card's Return key (round 2 replaced 131q: Return types, the button builds)

    /// Return adds a new line and NEVER submits: typing a list by hand needs its line breaks. The
    /// card's button builds; while the keyboard is up, the keyboard toolbar carries a build button.
    /// Nothing is ever cut in the field: too long is said on screen instead.
    func testReturnAddsALineAndTheKeyboardToolbarCarriesTheBuildButton() throws {
        let card = try source("OpenCircuit/WorkoutBuilder/MyWorkoutsCard.swift")
        XCTAssertFalse(card.contains(".onSubmit(submit)"), "Return never submits (round 2)")
        XCTAssertFalse(card.contains(".submitLabel(.go)"), "the normal return key label")
        XCTAssertFalse(card.contains("text.remove(at: i)"), "no typed-Return removal code remains")
        XCTAssertFalse(card.contains("typedReturn"), "the typed-Return detector is gone")
        let toolbar = try XCTUnwrap(card.range(of: "ToolbarItemGroup(placement: .keyboard)"))
        let body = String(card[toolbar.lowerBound...].prefix(400))
        XCTAssertTrue(body.contains("Button(action: primaryAction)"),
                      "the build button rides the keyboard, so six typed lines never hide it")
        XCTAssertFalse(card.contains("joined(separator: \" \")"), "a line break is never turned into a space")
        XCTAssertFalse(card.contains("capped("), "nothing is cut silently (135i)")
        // Both limits are said on screen, with the count, before anything is built.
        XCTAssertTrue(card.contains("WorkoutBuilderCopy.tooLong(text.count)"))
        XCTAssertTrue(card.contains("WorkoutBuilderCopy.tooLongForModel(text.count)"))
    }

    // MARK: Review M4 — a per-set list shows every weight in the app's display unit

    func testAMixedUnitPerSetListShowsEveryWeightConverted() {
        var item = WorkoutItem(exerciseId: "wger-567", savedName: "Shoulder press", sets: 3, reps: 10,
                               holdSeconds: nil, restSeconds: 60,
                               weight: WorkoutWeight(kg: WeightUnit.lb.toKilograms(25), unit: .lb))
        item.perSetWeights = [WorkoutWeight(kg: 30, unit: .kg),
                              WorkoutWeight(kg: WeightUnit.lb.toKilograms(70), unit: .lb),
                              WorkoutWeight(kg: WeightUnit.lb.toKilograms(25), unit: .lb)]
        let shown = WorkoutBuilderCopy.weightLine(item, unit: .kg)
        XCTAssertEqual(shown, "30/31.8/11.3 kg",
                       "every weight converts to the display unit; 70 lb never shows as 70 kg (review M4)")
        let lbShown = WorkoutBuilderCopy.weightLine(item, unit: .lb)
        XCTAssertEqual(lbShown, "66.1/70/25 lb")
    }
}
