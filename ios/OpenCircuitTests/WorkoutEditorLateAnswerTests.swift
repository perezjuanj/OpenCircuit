import OpenCircuitKit
import XCTest
@testable import OpenCircuit

/// Review S2, N2 and N3 of part 1, at the model level the view's gating hides today: a late text-box
/// answer never overwrites an open "Replace your changes?", rows just saved count as the person's, the
/// low-Recovery line stays while its effort change only waits, and a choice changed and changed back
/// while reading still counts as made.
@MainActor
final class WorkoutEditorLateAnswerTests: XCTestCase {
    private var dir: URL!
    private var defaults: UserDefaults!
    private var suite: String!
    private var store: SavedWorkoutStore!
    private var library: ExerciseLibrary!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("wb-late-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        suite = "wb-late-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        store = SavedWorkoutStore(file: SavedWorkoutFile(url: dir.appendingPathComponent(SavedWorkouts.fileName)))
        await store.load()
        library = ExerciseLibrary(preloaded: try XCTUnwrap(ExerciseLibrary.readBundledBank(), "bank.json is bundled"))
        WorkoutBuilderSettings.remember(WorkoutRequest(minutes: 40, gear: [.dumbbells]), defaults)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: dir)
    }

    private func model(lowRecovery: Bool = false) -> WorkoutEditorModel {
        WorkoutEditorModel(mode: .build, store: store, library: library, recoveryNeedsImprovement: lowRecovery,
                           defaults: defaults, seed: { 7 }, now: { Date(timeIntervalSince1970: 1_800_000_000) })
    }

    private final class HeldReader: WorkoutRequestReader, @unchecked Sendable {
        let result: WorkoutRequestReading
        private let gate = AsyncStream<Void>.makeStream()
        init(_ result: WorkoutRequestReading) { self.result = result }
        func answer() { gate.continuation.yield(); gate.continuation.finish() }
        func read(prompt: String) async throws -> WorkoutRequestReading {
            for await _ in gate.stream { break }
            return result
        }
    }

    private func startReading(_ m: WorkoutEditorModel, _ reader: HeldReader) async -> Task<Void, Never> {
        let task = Task { await m.read("a message", with: reader) }
        while m.reading != .reading { await Task.yield() }
        return task
    }

    /// S2 (d): the person's 60 min waits behind the question; the answer's focus joins it, the 60 stays.
    func testAnAnswerMergesIntoTheOpenQuestionWithoutOverwritingIt() async throws {
        let m = model()
        let reader = HeldReader(WorkoutRequestReading(minutes: 30, focus: .core))
        let task = await startReading(m, reader)
        m.remove(try XCTUnwrap(m.items.first).id)
        let theirs = m.items
        m.change { $0.minutes = 60 }
        XCTAssertEqual(m.pendingRequest?.minutes, 60)
        reader.answer()
        await task.value
        XCTAssertEqual(m.pendingRequest?.minutes, 60, "their choice is still the question's")
        XCTAssertEqual(m.pendingRequest?.focus, .core, "the answer's other field joins it")
        XCTAssertEqual(m.items, theirs, "nothing replaced without asking")
        m.confirmPending()
        XCTAssertEqual(m.request?.minutes, 60)
        XCTAssertEqual(m.request?.focus, .core)
    }

    /// S2 (e): after a successful Save the rows are the person's; an answer asks before replacing them.
    func testAnAnswerAfterSaveAsksBeforeReplacingTheSavedRows() async throws {
        let m = model()
        let reader = HeldReader(WorkoutRequestReading(minutes: 75))
        let task = await startReading(m, reader)
        let saved = await m.save()
        XCTAssertTrue(saved)
        let rows = m.items
        reader.answer()
        await task.value
        XCTAssertEqual(m.items, rows)
        XCTAssertEqual(m.pendingRequest?.minutes, 75)
    }

    func testAButtonChangeAfterSaveAsks() async {
        let m = model()
        _ = await m.save()
        let rows = m.items
        m.change { $0.minutes = 60 }
        XCTAssertEqual(m.items, rows)
        XCTAssertNotNil(m.pendingRequest)
    }

    /// N2: the effort change waits; the line stays until it applies, and stays if the person keeps
    /// their rows.
    func testTheLowRecoveryLineStaysWhileItsChangeOnlyWaits() async throws {
        let m = model(lowRecovery: true)
        m.remove(try XCTUnwrap(m.items.first).id)
        let reader = HeldReader(WorkoutRequestReading(effort: .harder))
        let task = await startReading(m, reader)
        reader.answer()
        await task.value
        XCTAssertEqual(m.pendingRequest?.effort, .harder)
        XCTAssertTrue(m.lowRecoveryNote, "only pending")
        m.cancelPending()
        XCTAssertEqual(m.request?.effort, .easier)
        XCTAssertTrue(m.lowRecoveryNote, "effort is still easier, so the reason stays")
        m.change({ $0.effort = .normal }, effortTouched: true)
        XCTAssertTrue(m.lowRecoveryNote)
        m.confirmPending()
        XCTAssertEqual(m.request?.effort, .normal)
        XCTAssertFalse(m.lowRecoveryNote)
    }

    func testAStatedEffortWithNoOtherChangeStillClearsTheLine() async {
        let m = model(lowRecovery: true)
        let reader = HeldReader(WorkoutRequestReading(effort: .easier))
        let task = await startReading(m, reader)
        reader.answer()
        await task.value
        XCTAssertEqual(m.request?.effort, .easier)
        XCTAssertFalse(m.lowRecoveryNote, "the person asked for easier themselves")
    }

    /// N3: 40 -> 45 -> 40 while reading is the person's choice; the answer's 30 doesn't win.
    func testAChoiceChangedAndChangedBackWhileReadingStillCounts() async {
        let m = model()
        let reader = HeldReader(WorkoutRequestReading(minutes: 30, focus: .upperBody))
        let task = await startReading(m, reader)
        m.change { $0.minutes = 45 }
        m.change { $0.minutes = 40 }
        reader.answer()
        await task.value
        XCTAssertEqual(m.request?.minutes, 40)
        XCTAssertEqual(m.request?.focus, .upperBody)
    }

    func testChangingBackToWhatIsOnScreenClosesTheQuestion() async throws {
        let m = model()
        m.remove(try XCTUnwrap(m.items.first).id)
        m.change { $0.minutes = 60 }
        XCTAssertNotNil(m.pendingRequest)
        m.change { $0.minutes = 40 }
        XCTAssertNil(m.pendingRequest)
    }
}
