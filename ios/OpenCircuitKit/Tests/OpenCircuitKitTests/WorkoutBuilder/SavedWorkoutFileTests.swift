import XCTest
@testable import OpenCircuitKit

/// Decision 131l: the saved-workouts file.
final class SavedWorkoutFileTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("SavedWorkouts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private var url: URL { dir.appendingPathComponent(SavedWorkouts.fileName) }

    private func workout(_ name: String, at seconds: TimeInterval = 1000, ids: [String] = ["wger-203"]) -> SavedWorkout {
        SavedWorkout(name: name, createdAt: Date(timeIntervalSince1970: seconds), savedAt: Date(timeIntervalSince1970: seconds),
                     request: WorkoutRequest(minutes: 30, gear: [.dumbbells], focus: .lowerBody, skipped: [.knee], effort: .harder),
                     items: ids.map {
                         WorkoutItem(exerciseId: $0, savedName: "Saved \($0)", sets: 3, reps: 10, holdSeconds: nil,
                                     restSeconds: 90, weight: WorkoutWeight(kg: 15.875732, unit: .lb))
                     })
    }

    func testRoundTrip() async throws {
        let file = SavedWorkoutFile(url: url)
        let a = workout("Legs")
        try await file.upsert(a)
        let again = SavedWorkoutFile(url: url)
        let reread = await again.load()
        XCTAssertEqual(reread, [a])
        let v1 = await again.state
        XCTAssertEqual(v1, .ok)
    }

    func testUnreadableFileIsKeptAsideAndNeverOverwritten() async throws {
        let junk = Data("{ not json".utf8)
        try junk.write(to: url)
        let file = SavedWorkoutFile(url: url, now: { Date(timeIntervalSince1970: 77) })
        let v2 = await file.load()
        XCTAssertEqual(v2, [])
        let aside = dir.appendingPathComponent("SavedWorkouts.unreadable-77.json")
        let v3 = await file.state
        XCTAssertEqual(v3, .recoveredUnreadable(keptAside: aside))
        XCTAssertEqual(try Data(contentsOf: aside), junk)
        // Saving afterwards writes a new file; the kept copy is untouched.
        try await file.upsert(workout("New"))
        XCTAssertEqual(try Data(contentsOf: aside), junk)
        let v4 = await SavedWorkoutFile(url: url).load().map(\.name)
        XCTAssertEqual(v4, ["New"])
    }

    /// N3: three unreadable files kept aside in the same second: none replaces an earlier one.
    func testKeptAsideFilesNeverReplaceEachOther() async throws {
        var contents: [Data] = []
        for n in 1...3 {
            let junk = Data("garbage-\(n)".utf8)
            contents.append(junk)
            try junk.write(to: url)
            let file = SavedWorkoutFile(url: url, now: { Date(timeIntervalSince1970: 1_000_000) })
            _ = await file.load()
            let state = await file.state
            guard case .recoveredUnreadable(let aside) = state else { return XCTFail("file \(n): \(state)") }
            XCTAssertEqual(try Data(contentsOf: aside), junk)
        }
        let kept = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasPrefix("SavedWorkouts.unreadable-1000000") }
        XCTAssertEqual(kept.count, 3, "\(kept)")
        let keptData = try Set(kept.map { try Data(contentsOf: dir.appendingPathComponent($0)) })
        XCTAssertEqual(keptData, Set(contents))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testWrongShapeCountsAsUnreadable() async throws {
        try Data(#"{"version":1,"workouts":[{"oops":true}]}"#.utf8).write(to: url)
        let file = SavedWorkoutFile(url: url, now: { Date(timeIntervalSince1970: 5) })
        let v5 = await file.load()
        XCTAssertEqual(v5, [])
        let st = await file.state
        if case .recoveredUnreadable = st {} else { XCTFail("expected kept aside") }
    }

    func testNewerVersionIsReadButNotOverwritten() async throws {
        let a = workout("From the future")
        var json = String(decoding: try SavedWorkouts.encode([a]), as: UTF8.self)
        json = json.replacingOccurrences(of: #""version":1"#, with: #""version":9"#)
        try Data(json.utf8).write(to: url)
        let before = try Data(contentsOf: url)
        let file = SavedWorkoutFile(url: url)
        let v6 = await file.load()
        XCTAssertEqual(v6, [a])
        let v7 = await file.state
        XCTAssertEqual(v7, .newerVersion(9))
        do {
            try await file.upsert(workout("Mine"))
            XCTFail("a newer file must not be written over")
        } catch let error as SavedWorkoutFile.SaveError {
            XCTAssertEqual(error, .readOnlyNewerVersion)
        }
        do { try await file.delete(a.id); XCTFail("no delete either") } catch {}
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    func testUnknownExerciseIdIsKept() async throws {
        let a = workout("Old", ids: ["wger-203", "gone-in-a-later-bank"])
        try await SavedWorkoutFile(url: url).upsert(a)
        let reread = await SavedWorkoutFile(url: url).load()
        XCTAssertEqual(reread.first?.items.map(\.exerciseId), ["wger-203", "gone-in-a-later-bank"])
        XCTAssertEqual(reread.first?.items.last?.savedName, "Saved gone-in-a-later-bank")
    }

    func testTwoSavesAtOnceKeepBoth() async throws {
        let file = SavedWorkoutFile(url: url)
        let a = workout("A", at: 1), b = workout("B", at: 2)
        async let one: [SavedWorkout] = file.upsert(a)
        async let two: [SavedWorkout] = file.upsert(b)
        _ = try await (one, two)
        let names = await SavedWorkoutFile(url: url).load().map(\.name).sorted()
        XCTAssertEqual(names, ["A", "B"])
    }

    func testSavingTheSameIdTwiceReplacesIt() async throws {
        let file = SavedWorkoutFile(url: url)
        var a = workout("A")
        try await file.upsert(a)
        try await file.upsert(a)
        a.name = "Renamed"
        try await file.upsert(a)
        let v8 = await SavedWorkoutFile(url: url).load().map(\.name)
        XCTAssertEqual(v8, ["Renamed"])
    }

    func testCapAndDelete() async throws {
        let file = SavedWorkoutFile(url: url)
        for i in 0..<SavedWorkouts.cap { try await file.upsert(workout("W\(i)", at: TimeInterval(i))) }
        do { try await file.upsert(workout("One too many")); XCTFail("capped") } catch let e as SavedWorkoutFile.SaveError {
            XCTAssertEqual(e, .full)
        }
        let first = await file.load().last!
        let after = try await file.delete(first.id)
        XCTAssertEqual(after.count, SavedWorkouts.cap - 1)
    }

    func testUniqueNames() {
        XCTAssertEqual(SavedWorkouts.uniqueName("Full body, dumbbells", taken: []), "Full body, dumbbells")
        XCTAssertEqual(SavedWorkouts.uniqueName("Full body, dumbbells", taken: ["full body, dumbbells"]), "Full body, dumbbells 2")
        XCTAssertEqual(SavedWorkouts.uniqueName("Legs", taken: ["Legs", "Legs 2"]), "Legs 3")
    }

    func testLastWeightsNewestFirst() {
        var old = workout("Old", at: 1)
        old.items[0].weight = WorkoutWeight(kg: 10, unit: .kg)
        var new = workout("New", at: 2)
        new.items[0].weight = WorkoutWeight(kg: 12, unit: .kg)
        XCTAssertEqual(SavedWorkouts.lastWeights([old, new])["wger-203"], WorkoutWeight(kg: 12, unit: .kg))
    }
}
