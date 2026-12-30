import XCTest
@testable import OpenCircuitKit

/// Decision 132k, 132l, 132n, 132o: the set log file and what is read back out of it.
final class WorkoutSetLogFileTests: XCTestCase {
    private var dir: URL!
    private var url: URL { dir.appendingPathComponent(WorkoutSetLogs.fileName) }
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("setlog-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func items() -> [WorkoutItem] {
        [WorkoutItem(exerciseId: "a", savedName: "A", sets: 2, reps: 10, holdSeconds: nil, restSeconds: 60,
                     weight: WorkoutWeight(kg: 10, unit: .kg)),
         WorkoutItem(exerciseId: "b", savedName: "B", sets: 2, reps: 8, holdSeconds: nil, restSeconds: 0),
         WorkoutItem(exerciseId: "p", savedName: "Plank", sets: 1, reps: nil, holdSeconds: 30, restSeconds: 0)]
    }

    private func entry(start: Date? = nil, device: WorkoutRunDevice = .ring, planned: [WorkoutItem]? = nil,
                       saved: UUID = UUID()) -> WorkoutSetLogEntry {
        WorkoutSetLogEntry(device: device, workoutStart: start ?? t0, savedWorkoutId: saved, savedWorkoutName: "Legs",
                           planned: planned ?? items(), updatedAt: start ?? t0)
    }

    func testRoundTripKeepsEveryField() async throws {
        var e = entry()
        e.sets = [WorkoutLoggedSet(rowId: e.planned[0].id, exerciseId: "a", name: "A", setNumber: 1, reps: 9, seconds: nil,
                                   weight: WorkoutWeight(kg: 12.5, unit: .lb), at: t0.addingTimeInterval(61.25))]
        e.skipped = [e.planned[1].id]
        let file = WorkoutSetLogFile(url: url)
        try await file.upsert(e)
        let reread = await WorkoutSetLogFile(url: url).load()
        XCTAssertEqual(reread, [e])
        XCTAssertEqual(WorkoutSetLogFile.readForExport(url: url), [e])
    }

    /// Written after every set, skip and undo: a kill between any two actions loses at most the action
    /// in flight. Each step writes; a fresh file object then reads exactly the run's sets so far.
    func testAKillBetweenAnyTwoActionsLosesNothingLogged() async throws {
        let planned = items()
        var run = WorkoutRun(rows: planned.map { .init(item: $0, name: $0.savedName, perSide: false) })
        var e = entry(planned: planned)
        let file = WorkoutSetLogFile(url: url)
        try await file.upsert(e)
        var now = t0
        let actions: [(inout WorkoutRun, Date) -> Void] = [
            { r, t in r.logSet(at: t) }, { r, t in r.skipRest(at: t) }, { r, t in r.skipExercise(at: t) },
            { r, t in r.logSet(at: t) }, { r, t in _ = r.undo(at: t) }, { r, t in r.logSet(at: t) },
            { r, t in r.startHold(at: t) }, { r, t in r.tick(now: t.addingTimeInterval(40)) },
            { r, t in _ = r.jump(to: r.rows[0].id, at: t) }, { r, t in r.logSet(at: t) },
        ]
        for action in actions {
            now = now.addingTimeInterval(30)
            action(&run, now)
            e.record(run, at: now)
            try await file.upsert(e)
            // "Killed" here: what a new process reads.
            let after = try XCTUnwrap(WorkoutSetLogFile.readForExport(url: url).first)
            XCTAssertEqual(after.sets, run.logged)
            XCTAssertEqual(Set(after.skipped), run.skipped)
        }
        XCTAssertFalse(run.logged.isEmpty)
    }

    /// Two file objects on the same URL (two writers) never lose each other's entries.
    func testTwoWritersNeverLoseData() async throws {
        let a = WorkoutSetLogFile(url: url)
        let b = WorkoutSetLogFile(url: url)
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<40 {
                group.addTask { _ = try? await a.upsert(self.entry(start: self.t0.addingTimeInterval(Double(i) * 10))) }
                group.addTask { _ = try? await b.upsert(self.entry(start: self.t0.addingTimeInterval(Double(i) * 10 + 5), device: .strap)) }
            }
        }
        let all = WorkoutSetLogFile.readForExport(url: url)
        XCTAssertEqual(all.count, 80)
        XCTAssertEqual(all.filter { $0.device == .strap }.count, 40)
    }

    func testAnUnreadableFileIsKeptAsideAndNeverOverwritten() async throws {
        let garbage = Data("not json".utf8)
        try garbage.write(to: url)
        let file = WorkoutSetLogFile(url: url, now: { self.t0 })
        let loaded = await file.load()
        XCTAssertEqual(loaded, [])
        let state = await file.state
        guard case .recoveredUnreadable(let aside) = state else { return XCTFail() }
        XCTAssertEqual(try Data(contentsOf: aside), garbage)
        try await file.upsert(entry())
        XCTAssertEqual(try Data(contentsOf: aside), garbage, "the kept file is untouched")
        XCTAssertEqual(WorkoutSetLogFile.readForExport(url: url).count, 1)
    }

    func testANewerVersionIsReadButNeverWrittenOver() async throws {
        let newer = try JSONSerialization.data(withJSONObject: ["version": 99, "entries": [], "future": true])
        try newer.write(to: url)
        let file = WorkoutSetLogFile(url: url)
        let loaded = await file.load()
        XCTAssertEqual(loaded, [])
        let state = await file.state
        XCTAssertEqual(state, .newerVersion(99))
        do {
            try await file.upsert(entry())
            XCTFail("must refuse")
        } catch {
            XCTAssertEqual(error as? WorkoutSetLogFile.WriteError, .readOnlyNewerVersion)
        }
        do {
            try await file.delete(device: .ring, start: t0)
            XCTFail("must refuse")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: url), newer)
    }

    /// 1,001 entries: the newest 1,000 are kept.
    func testTheNewestThousandAreKept() async throws {
        let file = WorkoutSetLogFile(url: url)
        var list: [WorkoutSetLogEntry] = []
        for i in 0..<1000 { list.append(entry(start: t0.addingTimeInterval(Double(i) * 3600))) }
        try WorkoutSetLogs.encode(list).write(to: url)
        let oldest = entry(start: t0.addingTimeInterval(-3600))
        try await file.upsert(oldest)
        var all = await file.load()
        XCTAssertEqual(all.count, 1000)
        XCTAssertFalse(all.contains { $0.id == oldest.id }, "the 1,001st oldest goes")
        let newest = entry(start: t0.addingTimeInterval(2000 * 3600))
        try await file.upsert(newest)
        all = await file.load()
        XCTAssertEqual(all.count, 1000)
        XCTAssertEqual(all.first?.id, newest.id)
        XCTAssertFalse(all.contains { $0.workoutStart == t0 }, "then the oldest of the rest")
    }

    // MARK: Ends (132k, 132l, 132o)

    func testCloseAndDeleteMatchByDeviceAndStartWithinASecond() async throws {
        let file = WorkoutSetLogFile(url: url)
        let ring = entry(device: .ring)
        let strap = entry(device: .strap)
        try await file.upsert(ring)
        try await file.upsert(strap)
        try await file.close(device: .ring, start: t0.addingTimeInterval(0.6), at: t0.addingTimeInterval(900))
        var all = await file.load()
        XCTAssertEqual(all.first { $0.id == ring.id }?.closedAt, t0.addingTimeInterval(900))
        XCTAssertNil(all.first { $0.id == strap.id }?.closedAt, "another device's workout is left alone")
        try await file.delete(device: .strap, start: t0.addingTimeInterval(-1))
        all = await file.load()
        XCTAssertEqual(all.map(\.id), [ring.id])
        try await file.delete(device: .ring, start: t0.addingTimeInterval(1.5))
        let left = await file.load()
        XCTAssertEqual(left.count, 1, "1.5 s away is another workout")
    }

    /// 132l: an open entry whose workout is gone is closed at its last set; one still waiting for an
    /// answer ("Not now") stays open.
    func testOrphansCloseAtTheirLastSet() async throws {
        let file = WorkoutSetLogFile(url: url)
        var gone = entry(start: t0)
        gone.sets = [WorkoutLoggedSet(rowId: gone.planned[0].id, exerciseId: "a", name: "A", setNumber: 1, reps: 10,
                                      seconds: nil, weight: nil, at: t0.addingTimeInterval(300))]
        let waiting = entry(start: t0.addingTimeInterval(7200), device: .strap)
        let empty = entry(start: t0.addingTimeInterval(9000))
        for e in [gone, waiting, empty] { try await file.upsert(e) }
        try await file.closeOrphans(keepOpen: [(.strap, waiting.workoutStart)])
        let all = await file.load()
        XCTAssertEqual(all.first { $0.id == gone.id }?.closedAt, t0.addingTimeInterval(300))
        XCTAssertNil(all.first { $0.id == waiting.id }?.closedAt)
        XCTAssertEqual(all.first { $0.id == empty.id }?.closedAt, empty.workoutStart)
        XCTAssertEqual(all.first { $0.id == gone.id }?.sets, gone.sets, "closing never drops a set")
    }

    // MARK: Reading the history (132e, 132f, 132m, 132n)

    func testLastWeightsAndLastTime() {
        var old = entry(start: t0)
        var new = entry(start: t0.addingTimeInterval(86_400))
        let a0 = old.planned[0].id, a1 = new.planned[0].id
        old.sets = [WorkoutLoggedSet(rowId: a0, exerciseId: "a", name: "A", setNumber: 1, reps: 10, seconds: nil,
                                     weight: WorkoutWeight(kg: 10, unit: .kg), at: t0.addingTimeInterval(60)),
                    WorkoutLoggedSet(rowId: a0, exerciseId: "a", name: "A", setNumber: 2, reps: 9, seconds: nil,
                                     weight: WorkoutWeight(kg: 12.5, unit: .kg), at: t0.addingTimeInterval(200))]
        new.sets = [WorkoutLoggedSet(rowId: a1, exerciseId: "a", name: "A", setNumber: 1, reps: 8, seconds: nil,
                                     weight: nil, at: t0.addingTimeInterval(86_460))]
        let weights = WorkoutSetLogs.lastWeights([old, new])
        XCTAssertEqual(weights["a"], WorkoutWeight(kg: 12.5, unit: .kg), "a set without a weight doesn't count")
        XCTAssertEqual(WorkoutSetLogs.lastTime("a", setNumber: 1, in: [old, new], excluding: nil)?.reps, 8)
        XCTAssertEqual(WorkoutSetLogs.lastTime("a", setNumber: 2, in: [old, new], excluding: new.id)?.reps, 9)
        XCTAssertEqual(WorkoutSetLogs.lastTime("a", setNumber: 3, in: [old], excluding: nil)?.setNumber, 2,
                       "no third set last time: its last set")
        XCTAssertNil(WorkoutSetLogs.lastTime("b", setNumber: 1, in: [old, new], excluding: nil))
        XCTAssertEqual(WorkoutSetLogs.lastDone([old, new])[old.savedWorkoutId], old.workoutStart)
    }

    /// 132n: rows take the weight of their last logged set, by row id; reps, sets and rest stay.
    func testCarryWeightsByRowId() throws {
        let planned = items()
        let workout = SavedWorkout(name: "Legs", createdAt: t0, savedAt: t0, request: nil, items: planned)
        var e = entry(planned: planned, saved: workout.id)
        e.sets = [WorkoutLoggedSet(rowId: planned[0].id, exerciseId: "a", name: "A", setNumber: 1, reps: 6, seconds: nil,
                                   weight: WorkoutWeight(kg: 15, unit: .kg), at: t0),
                  WorkoutLoggedSet(rowId: planned[0].id, exerciseId: "a", name: "A", setNumber: 2, reps: 6, seconds: nil,
                                   weight: WorkoutWeight(kg: 17.5, unit: .kg), at: t0.addingTimeInterval(90)),
                  WorkoutLoggedSet(rowId: planned[1].id, exerciseId: "b", name: "B", setNumber: 1, reps: 8, seconds: nil,
                                   weight: nil, at: t0.addingTimeInterval(200))]
        let carried = try XCTUnwrap(WorkoutSetLogs.carryWeights(e, into: workout))
        XCTAssertEqual(carried.items[0].weight, WorkoutWeight(kg: 17.5, unit: .kg))
        XCTAssertNil(carried.items[1].weight, "no weight logged: left as it was")
        XCTAssertEqual(carried.items.map(\.reps), planned.map(\.reps))
        XCTAssertEqual(carried.items.map(\.sets), planned.map(\.sets))
        XCTAssertEqual(carried.items.map(\.restSeconds), planned.map(\.restSeconds))
        XCTAssertEqual(carried.savedAt, workout.savedAt, "savedAt unchanged")
        XCTAssertNil(WorkoutSetLogs.carryWeights(entry(planned: planned), into: workout), "nothing logged: no change")
    }

    func testResultsSayDonePartlyOrSkipped() {
        var e = entry()
        e.sets = [WorkoutLoggedSet(rowId: e.planned[0].id, exerciseId: "a", name: "A", setNumber: 2, reps: 10, seconds: nil, weight: nil, at: t0),
                  WorkoutLoggedSet(rowId: e.planned[0].id, exerciseId: "a", name: "A", setNumber: 1, reps: 10, seconds: nil, weight: nil, at: t0),
                  WorkoutLoggedSet(rowId: e.planned[1].id, exerciseId: "b", name: "B", setNumber: 1, reps: 8, seconds: nil, weight: nil, at: t0)]
        let results = WorkoutSetLogs.results(e)
        XCTAssertEqual(results.map(\.status), [.done, .partly, .skipped])
        XCTAssertEqual(results[0].sets.map(\.setNumber), [1, 2])
    }
}
