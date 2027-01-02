import XCTest
@testable import OpenCircuitKit

/// After the first review of the run (decision 132q): the time a set carries, a clock set backwards,
/// each-side holds, and a set log that recovers from a failed write.
final class WorkoutRunReviewFixTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }
    private let kg20 = WorkoutWeight(kg: 20, unit: .kg)
    private let kg22 = WorkoutWeight(kg: 22.5, unit: .kg)

    private func item(_ id: String, sets: Int = 3, reps: Int? = 10, hold: Int? = nil, rest: Int = 90,
                      weight: WorkoutWeight? = nil) -> WorkoutItem {
        WorkoutItem(exerciseId: id, savedName: id, sets: sets, reps: hold == nil ? reps : nil, holdSeconds: hold,
                    restSeconds: rest, weight: weight)
    }

    private func run(_ items: [WorkoutItem], perSide: Set<String> = []) -> WorkoutRun {
        WorkoutRun(rows: items.map { .init(item: $0, name: $0.savedName, perSide: perSide.contains($0.exerciseId)) })
    }

    // MARK: 132q-3: a logged set carries the real time of the tap, also during a pause

    func testASetLoggedWhilePausedKeepsTheTimeOfItsTap() {
        var r = run([item("a", rest: 0)])
        r.pause(at: at(0))
        r.logSet(at: at(300))
        r.logSet(at: at(600))
        XCTAssertEqual(r.logged.map(\.at), [at(300), at(600)])
    }

    func testAHoldFinishedWhilePausedKeepsTheTimeOfItsTapAndTheSecondsHeld() {
        var r = run([item("p", sets: 2, hold: 30, rest: 60)])
        r.startHold(at: at(0))
        r.pause(at: at(10))
        r.finishHold(at: at(200))
        XCTAssertEqual(r.logged.first?.at, at(200))
        XCTAssertEqual(r.logged.first?.seconds, 10, "the seconds held stop at the pause")
        r.resume(at: at(260))
        XCTAssertEqual(r.restRemaining(at: at(260)), 60, "the rest waited for the pause to end")
    }

    func testTheRestStillStartsFromThePauseWhenASetIsLoggedDuringIt() {
        var r = run([item("a", rest: 90)])
        r.pause(at: at(0))
        r.logSet(at: at(300))
        XCTAssertEqual(r.restRemaining(at: at(900)), 90, "frozen until resume")
        r.resume(at: at(1000))
        XCTAssertEqual(r.restRemaining(at: at(1030)), 60)
    }

    /// 132n: the saved row takes the weight of the last set TAPPED: set 1 at 20 kg and set 2 at 22.5 kg,
    /// both logged during one pause, carry 22.5 kg.
    func testAPausedPairOfSetsCarriesTheSecondOnesWeight() throws {
        var r = run([item("a", sets: 2, rest: 0)])
        let a = r.rows[0].id
        r.pause(at: at(0))
        r.setDraftWeight(kg20, for: a)
        r.logSet(at: at(30))
        r.setDraftWeight(kg22, for: a)
        r.logSet(at: at(60))
        var entry = WorkoutSetLogEntry(device: .ring, workoutStart: t0, savedWorkoutId: UUID(), savedWorkoutName: "S",
                                       planned: r.rows.map(\.item), updatedAt: t0)
        entry.record(r, at: at(60))
        let saved = SavedWorkout(name: "S", createdAt: t0, savedAt: t0, request: nil, items: r.rows.map(\.item))
        let carried = try XCTUnwrap(WorkoutSetLogs.carryWeights(entry, into: saved))
        XCTAssertEqual(carried.items[0].weight, kg22)
    }

    /// Times that tie or run backwards (a clock change) don't decide which set was last: the order
    /// tapped does.
    func testTheLastSetTappedWinsWhateverItsTime() throws {
        let row = item("a", sets: 2)
        let first = WorkoutLoggedSet(rowId: row.id, exerciseId: "a", name: "a", setNumber: 1, reps: 10, seconds: nil,
                                     weight: kg20, at: at(100))
        let second = WorkoutLoggedSet(rowId: row.id, exerciseId: "a", name: "a", setNumber: 2, reps: 10, seconds: nil,
                                      weight: kg22, at: at(40))
        let entry = WorkoutSetLogEntry(device: .ring, workoutStart: t0, savedWorkoutId: UUID(), savedWorkoutName: "S",
                                       planned: [row], sets: [first, second], updatedAt: t0)
        let saved = SavedWorkout(name: "S", createdAt: t0, savedAt: t0, request: nil, items: [row])
        XCTAssertEqual(try XCTUnwrap(WorkoutSetLogs.carryWeights(entry, into: saved)).items[0].weight, kg22)
        XCTAssertEqual(WorkoutSetLogs.lastWeights([entry])["a"], kg22, "the next run starts from the last set tapped")
        var tied = entry
        tied.sets[1].at = at(100)
        XCTAssertEqual(try XCTUnwrap(WorkoutSetLogs.carryWeights(tied, into: saved)).items[0].weight, kg22)
        XCTAssertEqual(WorkoutSetLogs.lastWeights([tied])["a"], kg22)
    }

    // MARK: 132q-4: a clock set backwards never lengthens a rest or a hold

    /// The review's probe P1, as written: the clock set back an hour during a 90 s rest.
    func testTheClockSetBackAnHourDuringARestNeverStretchesIt() {
        var r = run([item("a", rest: 90)])
        r.logSet(at: at(0))
        let left = r.restRemaining(at: at(-3600 + 10))
        XCTAssertLessThanOrEqual(left, 90, "rest left after the clock went back an hour: \(left) s")
        XCTAssertEqual(r.tick(now: at(-3600 + 100)), [.restOver], "a 90 s rest is over 100 s of real time later")
    }

    /// A small step back in the middle of a rest, seen by the screen's tick: what is left never grows.
    func testASmallStepBackMidRestNeverAddsTime() {
        var r = run([item("a", rest: 90)])
        r.logSet(at: at(0))
        XCTAssertEqual(r.tick(now: at(30)), [])
        let before = r.restRemaining(at: at(30))
        for back in [5.0, 29.0, 600.0] {
            var copy = r
            let now = at(30 - back)
            XCTAssertLessThanOrEqual(copy.restRemaining(at: now), before, "\(back) s back")
            _ = copy.tick(now: now)
            XCTAssertLessThanOrEqual(copy.restRemaining(at: now), before, "\(back) s back, after the tick")
            XCTAssertLessThanOrEqual(copy.restRemaining(at: now.addingTimeInterval(1)), before)
        }
    }

    /// Time-sync jitter under a second is not a clock change: the rest just goes on.
    func testJitterUnderASecondIsNotAClockChange() {
        var r = run([item("a", rest: 90)])
        r.logSet(at: at(0))
        XCTAssertEqual(r.tick(now: at(30)), [])
        XCTAssertEqual(r.tick(now: at(29.6)), [])
        XCTAssertEqual(r.restRemaining(at: at(29.6)), 60, accuracy: 0.001, "never more than the rest's length left")
        XCTAssertLessThanOrEqual(r.restRemaining(at: at(29.6)), 90)
    }

    /// A hold: the clock set back an hour 10 s into a 30 s hold.
    func testTheClockSetBackDuringAHoldNeverStretchesIt() {
        var r = run([item("p", sets: 2, hold: 30, rest: 0)])
        r.startHold(at: at(0))
        XCTAssertEqual(r.tick(now: at(10)), [])
        XCTAssertLessThanOrEqual(r.holdRemaining(at: at(-3590)), 20)
        let events = r.tick(now: at(-3590))
        XCTAssertEqual(events.count, 1, "the hold is over: \(events)")
        XCTAssertEqual(r.logged.first?.seconds, 10, "the seconds known to be held, not a guess")
        XCTAssertEqual(r.phase, .exercise)
    }

    /// A rest whose clock went back while the workout was paused: nothing counts during a pause, so
    /// what was left at the pause is what is left after it, no more.
    func testTheClockSetBackDuringAPauseKeepsTheRestAsItWas() {
        var r = run([item("a", rest: 90)])
        r.logSet(at: at(0))
        r.pause(at: at(30))
        XCTAssertEqual(r.restRemaining(at: at(-3000)), 60)
        r.resume(at: at(-3000))
        XCTAssertEqual(r.restRemaining(at: at(-3000)), 60, accuracy: 0.001)
        XCTAssertEqual(r.tick(now: at(-2941)), [])
        XCTAssertEqual(r.tick(now: at(-2940)), [.restOver])
    }

    /// A hold paused, the clock set back, then resumed: the hold goes on from where it stood.
    func testTheClockSetBackDuringAPausedHoldKeepsTheHoldAsItWas() {
        var r = run([item("p", sets: 1, hold: 30, rest: 0)])
        r.startHold(at: at(0))
        r.pause(at: at(10))
        r.resume(at: at(-500))
        XCTAssertEqual(r.holdRemaining(at: at(-500)), 20, accuracy: 0.001)
        XCTAssertEqual(r.tick(now: at(-481)), [])
        XCTAssertEqual(r.tick(now: at(-480)).count, 1)
        XCTAssertEqual(r.logged.first?.seconds, 30)
    }

    // MARK: 132q-5: each-side holds

    /// "Set done" on the first side goes to the second side; the set logs the shorter side.
    func testSetDoneOnTheFirstSideGoesToTheSecondSide() {
        var r = run([item("p", sets: 2, hold: 30, rest: 0)], perSide: ["p"])
        r.startHold(at: at(0))
        XCTAssertFalse(r.finishHold(at: at(12)), "no set logged yet")
        XCTAssertEqual(r.logged, [], "the second side was never held")
        guard case .hold(let hold) = r.phase else { return XCTFail("\(r.phase)") }
        XCTAssertEqual(hold.side, 2)
        XCTAssertEqual(r.holdRemaining(at: at(12)), 30, "the second side counts its full length")
        let events = r.tick(now: at(42))
        guard case .holdDone(let set)? = events.last else { return XCTFail("\(events)") }
        XCTAssertEqual(set.seconds, 12, "the shorter of the two sides")
        XCTAssertEqual(r.done(r.rows[0].id), 1)
    }

    func testAFullFirstSideAndAShortSecondSideLogTheSecond() {
        var r = run([item("p", sets: 2, hold: 30, rest: 0)], perSide: ["p"])
        r.startHold(at: at(0))
        XCTAssertEqual(r.tick(now: at(30)), [.holdSideOver])
        XCTAssertTrue(r.finishHold(at: at(50)))
        XCTAssertEqual(r.logged.first?.seconds, 20)
    }

    func testBothSidesEarlyLogTheShorter() {
        var r = run([item("p", sets: 1, hold: 30, rest: 0)], perSide: ["p"])
        r.startHold(at: at(0))
        r.finishHold(at: at(25))
        r.finishHold(at: at(45))
        XCTAssertEqual(r.logged.first?.seconds, 20)
        XCTAssertEqual(r.phase, .allDone)
    }

    /// Undo of an each-side set goes back to before "Start hold", as for any hold.
    func testUndoOfAnEachSideSetGoesBackToBeforeTheHold() {
        var r = run([item("p", sets: 2, hold: 30, rest: 0)], perSide: ["p"])
        let before = r.snapshot
        r.startHold(at: at(0))
        r.finishHold(at: at(10))
        r.finishHold(at: at(20))
        XCTAssertNotNil(r.undo(at: at(21)))
        XCTAssertEqual(r.snapshot, before)
    }

    /// A pause during the first side, then "Set done": the seconds held stop at the pause.
    func testAPausedFirstSideCountsUntilThePause() {
        var r = run([item("p", sets: 1, hold: 30, rest: 0)], perSide: ["p"])
        r.startHold(at: at(0))
        r.pause(at: at(8))
        r.finishHold(at: at(100))
        r.resume(at: at(200))
        r.finishHold(at: at(215))
        XCTAssertEqual(r.logged.first?.seconds, 8)
    }
}

/// A failed keep-aside never makes the set log read-only for the rest of the process (review S3).
final class WorkoutSetLogRecoveryTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private var dirs: [URL] = []

    override func tearDown() {
        for dir in dirs {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
    }

    private func readOnlyDirWithGarbage() throws -> (URL, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wsl-s3-\(UUID().uuidString)")
        dirs.append(dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(WorkoutSetLogs.fileName)
        try Data("garbage".utf8).write(to: url)
        FileManager.default.createFile(atPath: url.appendingPathExtension("lock").path, contents: nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        return (dir, url)
    }

    private func entry() -> WorkoutSetLogEntry {
        WorkoutSetLogEntry(device: .ring, workoutStart: t0, savedWorkoutId: UUID(), savedWorkoutName: "x", planned: [],
                           updatedAt: t0)
    }

    /// The review's probe P4: the keep-aside fails once, the problem clears, the next write goes through.
    func testAFailedKeepAsideIsClearedByTheNextGoodRead() async throws {
        let (dir, url) = try readOnlyDirWithGarbage()
        let file = WorkoutSetLogFile(url: url)
        let first = entry()
        do {
            _ = try await file.upsert(first)
            XCTFail("an unreadable file that couldn't be kept aside was written over")
        } catch {}
        let stuck = await file.state
        XCTAssertEqual(stuck, .unwritable, "its own state, not a fake newer version")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        try FileManager.default.removeItem(at: url)
        var wrote = true
        do { _ = try await file.upsert(first) } catch { wrote = false }
        let state = await file.state
        XCTAssertTrue(wrote, "a write after the condition cleared is still refused (state \(state))")
        XCTAssertEqual(state, .ok)
        let onDisk = await WorkoutSetLogFile(url: url).load()
        XCTAssertEqual(onDisk.map(\.id), [first.id])
    }

    /// While the keep-aside keeps failing the unreadable file is never written over; once it can be
    /// moved, it is kept aside and the write goes through.
    func testTheUnreadableFileIsNeverOverwrittenWhileItCannotBeKeptAside() async throws {
        let (dir, url) = try readOnlyDirWithGarbage()
        let file = WorkoutSetLogFile(url: url)
        for _ in 0..<2 { _ = try? await file.upsert(entry()) }
        XCTAssertEqual(try Data(contentsOf: url), Data("garbage".utf8))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        let next = entry()
        _ = try await file.upsert(next)
        let state = await file.state
        guard case .recoveredUnreadable(let aside) = state else { return XCTFail("state \(state)") }
        XCTAssertEqual(try Data(contentsOf: aside), Data("garbage".utf8))
        let onDisk = await WorkoutSetLogFile(url: url).load()
        XCTAssertEqual(onDisk.map(\.id), [next.id])
    }
}

