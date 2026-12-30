import OpenCircuitKit
import XCTest
@testable import OpenCircuit

/// The builder and editor's state (#504, decisions 131d, 131h, 131i, 131j, 131l) over a temporary
/// file, the bundled bank and a throwaway defaults suite. No model, no Health, no keychain.
@MainActor
final class WorkoutEditorModelTests: XCTestCase {
    private var dir: URL!
    private var defaults: UserDefaults!
    private var suite: String!
    private var store: SavedWorkoutStore!
    private var library: ExerciseLibrary!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("wb-model-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        suite = "wb-model-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        store = SavedWorkoutStore(file: SavedWorkoutFile(url: dir.appendingPathComponent(SavedWorkouts.fileName)))
        await store.load()
        library = ExerciseLibrary(preloaded: try XCTUnwrap(ExerciseLibrary.readBundledBank(), "bank.json is bundled"))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: dir)
    }

    private func model(_ mode: WorkoutEditorModel.Mode = .build, workout: SavedWorkout? = nil,
                       lowRecovery: Bool = false, seed: UInt64 = 7) -> WorkoutEditorModel {
        WorkoutEditorModel(mode: mode, workout: workout, store: store, library: library,
                           recoveryNeedsImprovement: lowRecovery, defaults: defaults,
                           seed: { seed }, now: { Date(timeIntervalSince1970: 1_800_000_000) })
    }

    private func rememberDumbbells() {
        WorkoutBuilderSettings.remember(WorkoutRequest(minutes: 30, gear: [.dumbbells]), defaults)
    }

    // MARK: 131d start values

    func testWithNoGearEverChosenNothingIsBuilt() {
        let m = model()
        XCTAssertEqual(m.plan, .needsGear)
        XCTAssertTrue(m.items.isEmpty)
        XCTAssertEqual(m.request?.minutes, 40)
        XCTAssertEqual(m.request?.focus, .fullBody)
        XCTAssertEqual(m.request?.effort, .normal)
        XCTAssertEqual(m.request?.skipped, [])
    }

    func testNoEquipmentIsAValidPickAndIsRemembered() {
        let m = model()
        m.change { $0.gear = [] }
        XCTAssertEqual(m.plan, .items)
        XCTAssertFalse(m.items.isEmpty)
        XCTAssertEqual(WorkoutBuilderSettings.rememberedGear(defaults), [])
    }

    func testGearAndMinutesAreRememberedButSkippedAreasAreNot() {
        rememberDumbbells()
        let m = model()
        m.change { $0.minutes = 55; $0.skipped = [.knee] }
        let next = model()
        XCTAssertEqual(next.request?.gear, [.dumbbells])
        XCTAssertEqual(next.request?.minutes, 55)
        XCTAssertEqual(next.request?.skipped, [], "skipped areas start empty every time")
    }

    // MARK: 131i low recovery

    func testALowRecoveryDayStartsAtEasierWithItsLine() {
        rememberDumbbells()
        let m = model(lowRecovery: true)
        XCTAssertEqual(m.request?.effort, .easier)
        XCTAssertTrue(m.lowRecoveryNote)
        m.change({ $0.effort = .normal }, effortTouched: true)
        XCTAssertEqual(m.request?.effort, .normal)
        XCTAssertFalse(m.lowRecoveryNote, "the person set the effort: the line goes")
        XCTAssertEqual(model(lowRecovery: false).request?.effort, .normal)
    }

    // MARK: 131h replace confirmation

    func testAButtonChangeAfterEditsAsksBeforeReplacing() throws {
        rememberDumbbells()
        let m = model()
        let first = try XCTUnwrap(m.items.first)
        m.remove(first.id)
        let edited = m.items
        m.change { $0.focus = .core }
        XCTAssertNotNil(m.pendingRequest)
        XCTAssertEqual(m.items, edited, "nothing replaced before the person confirms")
        m.cancelPending()
        XCTAssertEqual(m.request?.focus, .fullBody)
        m.change { $0.focus = .core }
        m.confirmPending()
        XCTAssertEqual(m.request?.focus, .core)
        XCTAssertNotEqual(m.items, edited)
    }

    func testShuffleAfterEditsAsksAndWithoutEditsDrawsAgain() throws {
        rememberDumbbells()
        let m = model()
        let before = m.items.map(\.exerciseId)
        m.shuffle()
        XCTAssertFalse(m.pendingShuffle)
        XCTAssertNotEqual(m.items.map(\.exerciseId), before, "Shuffle draws away from what is on screen")
        m.remove(try XCTUnwrap(m.items.first).id)
        m.shuffle()
        XCTAssertTrue(m.pendingShuffle)
    }

    // MARK: 131j the text box only fills the buttons

    private struct StubReader: WorkoutRequestReader {
        var result: Result<WorkoutRequestReading, StubError>
        func read(prompt: String) async throws -> WorkoutRequestReading { try result.get() }
    }

    private struct StubError: Error {}

    func testNotStatedFieldsKeepTheCurrentValues() async {
        rememberDumbbells()
        let m = model()
        m.change { $0.focus = .upperBody; $0.minutes = 50 }
        await m.read("legs, bad knee", with: StubReader(result: .success(WorkoutRequestReading(skipped: [.knee]))))
        XCTAssertEqual(m.reading, .idle)
        XCTAssertEqual(m.request?.focus, .upperBody)
        XCTAssertEqual(m.request?.minutes, 50)
        XCTAssertEqual(m.request?.gear, [.dumbbells])
        XCTAssertEqual(m.request?.skipped, [.knee])
    }

    func testAStatedEffortClearsTheLowRecoveryLine() async {
        rememberDumbbells()
        let m = model(lowRecovery: true)
        await m.read("hard one", with: StubReader(result: .success(WorkoutRequestReading(effort: .harder))))
        XCTAssertEqual(m.request?.effort, .harder)
        XCTAssertFalse(m.lowRecoveryNote)
    }

    func testAFailedReadSaysSoAndChangesNothing() async {
        rememberDumbbells()
        let m = model()
        let before = m.request
        await m.read("anything", with: StubReader(result: .failure(StubError())))
        XCTAssertEqual(m.reading, .couldNotRead)
        XCTAssertEqual(m.request, before)
        await m.read("anything", with: nil)
        XCTAssertEqual(m.reading, .couldNotRead, "no model: the same line")
    }

    /// Answers when it is told to, so a test can act while the message is being read.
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
        let task = Task { await m.read("30 minutes", with: reader) }
        while m.reading != .reading { await Task.yield() }
        return task
    }

    func testALateAnswerKeepsWhatThePersonChangedMeanwhile() async {
        WorkoutBuilderSettings.remember(WorkoutRequest(gear: Set(Gear.allCases)), defaults)
        let m = model()
        let reader = HeldReader(WorkoutRequestReading(minutes: 30, skipped: [.wrist]))
        let task = await startReading(m, reader)
        m.change { $0.skipped = [.knee] }
        reader.answer()
        await task.value
        XCTAssertEqual(m.request?.minutes, 30)
        XCTAssertEqual(m.request?.skipped, [.knee], "their later choice wins")
        XCTAssertFalse(m.items.isEmpty)
        XCTAssertTrue(m.items.allSatisfy { library.exercise($0.exerciseId)?.skipFor.contains(.knee) == false })
    }

    func testALateAnswerAsksBeforeReplacingAnEditedRow() async throws {
        rememberDumbbells()
        let m = model()
        let reader = HeldReader(WorkoutRequestReading(minutes: 60))
        let task = await startReading(m, reader)
        m.remove(try XCTUnwrap(m.items.first).id)
        let theirs = m.items
        reader.answer()
        await task.value
        XCTAssertEqual(m.items, theirs)
        XCTAssertEqual(m.pendingRequest?.minutes, 60)
    }

    func testAnAnswerAfterTheScreenClosedChangesNothing() async {
        rememberDumbbells()
        let m = model()
        let before = m.request
        let reader = HeldReader(WorkoutRequestReading(minutes: 75, gear: [.bands]))
        let task = await startReading(m, reader)
        task.cancel()
        reader.answer()
        await task.value
        XCTAssertEqual(m.request, before)
        XCTAssertEqual(WorkoutBuilderSettings.rememberedGear(defaults), [.dumbbells])
    }

    func testASavedWorkoutAsksBeforeItsRowsAreReplaced() async throws {
        rememberDumbbells()
        await model().save()
        let saved = try XCTUnwrap(store.workouts.first)
        let m = model(.edit, workout: saved)
        m.change { $0.minutes = 45 }
        XCTAssertEqual(m.items, saved.items)
        XCTAssertNotNil(m.pendingRequest)
        m.cancelPending()
        m.shuffle()
        XCTAssertTrue(m.pendingShuffle)
        XCTAssertEqual(m.items, saved.items)
    }

    // MARK: 131l save

    func testTwoQuickTapsOnSaveMakeOneWorkout() async {
        rememberDumbbells()
        let m = model()
        async let a = m.save()
        async let b = m.save()
        _ = await (a, b)
        _ = await m.save()
        XCTAssertEqual(store.workouts.count, 1)
        XCTAssertEqual(store.workouts.first?.id, m.workoutId)
    }

    func testDefaultNamesAreMadeUnique() async {
        rememberDumbbells()
        await model(seed: 1).save()
        await model(seed: 2).save()
        let names = store.workouts.map(\.name)
        XCTAssertEqual(Set(names).count, 2, "names: \(names)")
        XCTAssertTrue(names.contains(WorkoutBuilderCopy.defaultName(WorkoutRequest(minutes: 30, gear: [.dumbbells]))))
    }

    func testTheTitleFollowsTheOptionsUntilThePersonTypesOne() async throws {
        rememberDumbbells()
        let m = model()
        let first = m.name
        XCTAssertEqual(first, WorkoutBuilderCopy.defaultName(m.request))
        m.typeName(first) // a field writing back what it was given
        m.change { $0.focus = .lowerBody }
        XCTAssertNotEqual(m.name, first)
        XCTAssertEqual(m.name, WorkoutBuilderCopy.defaultName(m.request), "the title follows the new options")
        m.typeName("Tuesday legs")
        m.change { $0.focus = .core }
        XCTAssertEqual(m.name, "Tuesday legs", "a typed title stays")
        m.typeName("  ")
        await m.save()
        XCTAssertEqual(store.workouts.first?.name, m.fallbackName, "an empty title is never saved")
    }

    func testEditingKeepsTheSavedRowsAndTheirIds() async throws {
        rememberDumbbells()
        let built = model()
        await built.save()
        let saved = try XCTUnwrap(store.workouts.first)
        let edit = model(.edit, workout: saved)
        XCTAssertEqual(edit.items, saved.items)
        XCTAssertEqual(edit.name, saved.name)
        edit.remove(try XCTUnwrap(edit.items.last).id)
        await edit.save()
        XCTAssertEqual(store.workouts.count, 1)
        XCTAssertEqual(store.workouts.first?.items.count, saved.items.count - 1)
    }

    func testFromScratchHasNoOptionsAndAddsRows() throws {
        let m = model(.scratch)
        XCTAssertFalse(m.hasOptions)
        XCTAssertFalse(m.canSave, "an empty workout can't be saved")
        let squat = try XCTUnwrap(library.exercises.first { $0.slot == .squat })
        m.add(squat)
        XCTAssertEqual(m.items.map(\.exerciseId), [squat.id])
        XCTAssertNil(m.items.first?.weight, "never a guessed weight")
        XCTAssertTrue(m.canSave)
    }

    func testANewWorkoutStartsFromTheLastSavedWeight() async throws {
        rememberDumbbells()
        let first = model()
        let index = try XCTUnwrap(first.items.firstIndex { library.exercise($0.exerciseId)?.gear.contains(.dumbbells) == true })
        var row = first.items[index]
        row.weight = WorkoutWeight(kg: 12.5, unit: .kg)
        first.update(row)
        await first.save()
        let next = model(.scratch)
        next.add(try XCTUnwrap(library.exercise(row.exerciseId)))
        XCTAssertEqual(next.items.first?.weight, row.weight, "a new workout starts from last time's weight")
    }
}
