import XCTest
@testable import OpenCircuitKit

/// Decisions 131e to 131h.
final class WorkoutPlannerTests: XCTestCase {
    private let bank = WorkoutBuilderFixture.exercises
    private let byId = WorkoutBuilderFixture.byId

    // MARK: Property sweep

    /// Every gear set (256) x nothing, one or two skipped areas (37) x each focus x each effort, at 15, 40
    /// and 90 minutes, with several seeds: the hard rules hold for every pick, swap offer and Add
    /// suggestion, and every result is a workout within the time or "nothing fits" with its reason.
    func testHardRulesHoldForEveryRequest() {
        let seeds: [UInt64] = [1, 0xC0FFEE, 987_654_321]
        let gearSets = WorkoutBuilderFixture.allGearSets
        let lock = NSLock()
        var problems: [String] = []
        var workouts = 0, nothing = 0
        // One gear set per worker: the sweep is 511,488 builds, each checked with its swap and Add offers.
        DispatchQueue.concurrentPerform(iterations: gearSets.count) { g in
            let gear = gearSets[g]
            var local: [String] = [], w = 0, n = 0
            for (s, skipped) in WorkoutBuilderFixture.skipSets.enumerated() {
                for focus in WorkoutFocus.allCases {
                    for effort in WorkoutEffort.allCases {
                        for minutes in [15, 40, 90] {
                            let request = WorkoutRequest(minutes: minutes, gear: gear, focus: focus, skipped: skipped, effort: effort)
                            // Several seeds overall, one per request, to keep the sweep fast.
                            let seed = seeds[(g + s + minutes) % seeds.count] &+ UInt64(g * 131 + s)
                            switch WorkoutPlanner.build(request, bank: bank, history: RotationHistory(), seed: seed) {
                            case .workout(let items):
                                w += 1
                                local += violations(items, request)
                            case .nothingFits(let reason):
                                n += 1
                                local += violations(reason, request)
                            case .needsGear:
                                local.append("needsGear with gear chosen \(request)")
                            }
                        }
                    }
                }
            }
            lock.lock()
            problems += local.prefix(5)
            workouts += w
            nothing += n
            lock.unlock()
        }
        XCTAssertEqual(workouts + nothing, 256 * 37 * 6 * 3 * 3)
        XCTAssertGreaterThan(workouts, 0)
        XCTAssertTrue(problems.isEmpty, problems.prefix(20).joined(separator: "\n"))
    }

    /// With the shipped bank and at most two skipped areas, bodyweight core work always fits, so the
    /// sweep never reaches "nothing fits". These smaller banks reach each reason.
    func testNothingFitsNamesItsReason() {
        let benchPress = byId["wger-73"]! // barbell + bench
        let r = WorkoutRequest(gear: [.dumbbells], focus: .push)
        XCTAssertEqual(WorkoutPlanner.build(r, bank: [benchPress], history: RotationHistory(), seed: 1), .nothingFits(.equipment))
        let skipped = WorkoutRequest(gear: [.barbell, .bench], focus: .push, skipped: benchPress.skipFor)
        XCTAssertEqual(WorkoutPlanner.build(skipped, bank: [benchPress], history: RotationHistory(), seed: 1),
                       .nothingFits(.skippedAreas))
    }

    /// The test's own reading of 131e, written apart from the planner's bit form.
    private func inside(_ e: Exercise, _ r: WorkoutRequest) -> Bool {
        let owned = r.gear ?? []
        return e.gear.allSatisfy { owned.contains($0) } && !e.skipFor.contains { r.skipped.contains($0) }
            && (e.level == .standard || r.effort == .harder
                // 133k: a normal day with a pull-up bar and no cables gets its pull-ups.
                || (r.effort == .normal && e.slot == .pullV && !owned.contains(.cables)))
    }

    private func violations(_ items: [WorkoutItem], _ r: WorkoutRequest) -> [String] {
        var out: [String] = []
        func fail(_ m: String) { out.append("\(m) for \(r)") }
        if items.isEmpty { fail("empty workout") }
        let exercises = items.compactMap { byId[$0.exerciseId] }
        if exercises.count != items.count { fail("unknown id") }
        for e in exercises where !inside(e, r) { fail("\(e.id) outside the request") }
        // 133c: at most two of a family, never the same exercise twice.
        if Set(items.map(\.exerciseId)).count != items.count { fail("an exercise repeats") }
        var families: [String: Int] = [:]
        for e in exercises { families[e.family, default: 0] += 1 }
        for (family, n) in families where n > 2 { fail("\(n) of family \(family)") }
        let estimate = WorkoutPlanner.estimateSeconds(items, bank: byId)
        if estimate > r.minutes * 60 + 5 * 60 { fail("estimate \(estimate) s passes \(r.minutes) min by more than 5") }
        for item in items where item.sets < 1 || item.sets > 5 { fail("\(item.sets) sets") }
        // Every exercise is of the focus; core comes last (at most one for a non-core focus, 133d).
        let slots = Set(WorkoutPlanner.slots(for: r.focus))
        var inCore = false
        for e in exercises {
            if !slots.contains(e.slot) { fail("\(e.id) (\(e.slot)) off focus"); break }
            if e.slot == .core { inCore = true; continue }
            if inCore { fail("core not last \(exercises.map(\.slot))"); break }
        }
        if r.focus != .core, exercises.filter({ $0.slot == .core }).count > 1 { fail("more than one core") }
        // Swap offers and Add suggestions obey the same rules.
        for item in items {
            let offers = WorkoutPlanner.swapOffers(for: item, in: items, request: r, bank: bank, byId: byId)
            var otherFamilies: [String: Int] = [:]
            let otherIds = Set(items.filter { $0.id != item.id }.map(\.exerciseId))
            for other in otherIds { if let f = byId[other]?.family { otherFamilies[f, default: 0] += 1 } }
            for o in offers where !inside(o, r) || otherFamilies[o.family, default: 0] >= 2
                || otherIds.contains(o.id) || o.slot != byId[item.exerciseId]?.slot {
                fail("swap offer \(o.id)")
            }
        }
        let rowIds = Set(items.map(\.exerciseId))
        for s in WorkoutPlanner.addSuggestions(for: items, request: r, bank: bank, byId: byId)
        where !inside(s, r) || families[s.family, default: 0] >= 2 || rowIds.contains(s.id) {
            fail("add suggestion \(s.id)")
        }
        return out
    }

    private func violations(_ reason: NothingFitsReason, _ r: WorkoutRequest) -> [String] {
        let slots = WorkoutPlanner.slots(for: r.focus)
        let candidates = bank.filter { slots.contains($0.slot) && inside($0, r) }
        guard candidates.isEmpty else { return ["nothing fits, yet \(candidates.map(\.id)) fit \(r)"] }
        let gearFits = bank.filter { slots.contains($0.slot) && $0.gear.isSubset(of: r.gear ?? []) }
        let expected: NothingFitsReason = gearFits.isEmpty ? .equipment
            : gearFits.contains { $0.skipFor.isDisjoint(with: r.skipped) } ? .effort : .skippedAreas
        return reason == expected ? [] : ["reason \(reason), expected \(expected) for \(r)"]
    }

    // MARK: Hard rules, one at a time

    func testSecondSkippedAreaFiltersToo() {
        let r = WorkoutRequest(minutes: 90, gear: Set(Gear.allCases), focus: .fullBody, skipped: [.ankle, .shoulder])
        guard case .workout(let items) = WorkoutPlanner.build(r, bank: bank, history: RotationHistory(), seed: 3) else {
            return XCTFail("expected a workout")
        }
        for item in items {
            let e = byId[item.exerciseId]!
            XCTAssertFalse(e.skipFor.contains(.shoulder), e.id)
            XCTAssertFalse(e.skipFor.contains(.ankle), e.id)
        }
    }

    func testGearMustAllBeOwned() {
        // Dumbbells but no bench: nothing needing a bench.
        let r = WorkoutRequest(minutes: 90, gear: [.dumbbells], focus: .fullBody)
        for seed in UInt64(0)..<30 {
            guard case .workout(let items) = WorkoutPlanner.build(r, bank: bank, history: RotationHistory(), seed: seed) else {
                return XCTFail("expected a workout")
            }
            for item in items { XCTAssertFalse(byId[item.exerciseId]!.gear.contains(.bench), item.exerciseId) }
        }
        let split = byId["wger-1706"]! // dumbbells + bench
        XCTAssertFalse(WorkoutPlanner.allows(split, r))
    }

    func testHarderOnlyWhenEffortIsHarder() {
        let pullUp = byId["wger-475"]!
        XCTAssertFalse(WorkoutPlanner.allows(pullUp, WorkoutRequest(gear: [.pullUpBar, .cables], effort: .normal)))
        XCTAssertTrue(WorkoutPlanner.allows(pullUp, WorkoutRequest(gear: [.pullUpBar], effort: .normal)), "133k")
        XCTAssertFalse(WorkoutPlanner.allows(pullUp, WorkoutRequest(gear: [.pullUpBar], effort: .easier)))
        XCTAssertTrue(WorkoutPlanner.allows(pullUp, WorkoutRequest(gear: [.pullUpBar], effort: .harder)))
        // A bank where only a harder exercise fits: "nothing fits" names effort.
        XCTAssertEqual(WorkoutPlanner.build(WorkoutRequest(gear: [.pullUpBar], focus: .pull, effort: .easier), bank: [pullUp],
                                            history: RotationHistory(), seed: 1),
                       .nothingFits(.effort))
        guard case .workout = WorkoutPlanner.build(WorkoutRequest(gear: [.pullUpBar], focus: .pull, effort: .harder),
                                                   bank: [pullUp], history: RotationHistory(), seed: 1) else {
            return XCTFail("harder lets it in")
        }
    }

    func testNoGearChosenBuildsNothing() {
        XCTAssertEqual(WorkoutPlanner.build(WorkoutRequest(gear: nil), bank: bank, history: RotationHistory(), seed: 1),
                       .needsGear)
        // "No equipment" is a real pick.
        guard case .workout = WorkoutPlanner.build(WorkoutRequest(gear: []), bank: bank, history: RotationHistory(), seed: 1) else {
            return XCTFail("no equipment builds a workout")
        }
    }

    func testSwapOffersRespectTheFamilyCapOfOtherRows() throws {
        // Two squats of different families; offers for the second list fresh families first, may
        // repeat a family with one row (133c), and never repeat a family already at two.
        let r = WorkoutRequest(minutes: 40, gear: Set(Gear.allCases), focus: .lowerBody)
        let goblet = WorkoutPlanner.newItem(byId["wger-203"]!) // family squat
        let front = WorkoutPlanner.newItem(byId["wger-1640"]!) // family squat (second of it)
        let legPress = WorkoutPlanner.newItem(byId["wger-371"]!) // family press-legs
        let offers = WorkoutPlanner.swapOffers(for: legPress, in: [goblet, front, legPress], request: r, bank: bank)
        XCTAssertFalse(offers.isEmpty)
        XCTAssertFalse(offers.contains { $0.family == "squat" }, "two squat rows cap the family: \(offers.map(\.id))")
        XCTAssertTrue(offers.allSatisfy { $0.slot == .squat })
        // With one squat row, a second of its family is offered, after the fresh families.
        let oneRow = WorkoutPlanner.swapOffers(for: legPress, in: [goblet, legPress], request: r, bank: bank)
        XCTAssertTrue(oneRow.contains { $0.family == "squat" })
        let firstSquatFamily = oneRow.firstIndex { $0.family == "squat" }!
        let lastFresh = oneRow.lastIndex { $0.family != "squat" }!
        XCTAssertLessThan(lastFresh, firstSquatFamily, "fresh families come first: \(oneRow.map(\.id))")
        // The row's own family is fine to swap within, but never into another row's exercise.
        let own = WorkoutPlanner.swapOffers(for: goblet, in: [goblet], request: r, bank: bank)
        XCTAssertTrue(own.contains { $0.family == "squat" })
        XCTAssertFalse(own.contains { $0.id == "wger-203" })
    }

    func testManualAddMarksRowsOutsideTheRequest() throws {
        let r = WorkoutRequest(gear: [.dumbbells], skipped: [.shoulder])
        let bench = byId["wger-75"]! // dumbbells + bench, skipFor shoulder
        let marks = WorkoutPlanner.marks(for: bench, in: [], request: r, bank: byId)
        XCTAssertTrue(marks.contains(.needs(.bench)))
        XCTAssertTrue(marks.contains(.uses(.shoulder)))
        let goblet = byId["wger-203"]!
        XCTAssertEqual(WorkoutPlanner.marks(for: goblet, in: [], request: WorkoutRequest(gear: [.dumbbells]), bank: byId), [])
        let item = WorkoutPlanner.newItem(byId["wger-1640"]!) // family squat
        XCTAssertEqual(WorkoutPlanner.marks(for: goblet, in: [item], request: WorkoutRequest(gear: [.dumbbells]), bank: byId),
                       [.sameKindAs(exerciseId: "wger-1640")])
        XCTAssertTrue(WorkoutPlanner.marks(for: byId["wger-475"]!, in: [], request: WorkoutRequest(gear: [.pullUpBar, .cables]), bank: byId)
            .contains(.harder))
        XCTAssertFalse(WorkoutPlanner.marks(for: byId["wger-475"]!, in: [], request: WorkoutRequest(gear: [.pullUpBar]), bank: byId)
            .contains(.harder), "133k")
    }

    // MARK: Sets and estimate (131g)

    func testSetsRepsAndRestBySlot() {
        let squat = byId["wger-203"]!, curl = byId["wger-92"]!, crunch = byId["wger-167"]!, plank = byId["wger-458"]!
        XCTAssertEqual(WorkoutPlanner.prescription(squat, effort: .normal, position: 5),
                       .init(sets: 3, reps: 10, holdSeconds: nil, restSeconds: 90))
        XCTAssertEqual(WorkoutPlanner.prescription(curl, effort: .normal, position: 5),
                       .init(sets: 3, reps: 12, holdSeconds: nil, restSeconds: 60))
        XCTAssertEqual(WorkoutPlanner.prescription(crunch, effort: .normal, position: 5),
                       .init(sets: 3, reps: 10, holdSeconds: nil, restSeconds: 45))
        XCTAssertEqual(WorkoutPlanner.prescription(plank, effort: .normal, position: 5),
                       .init(sets: 3, reps: nil, holdSeconds: 30, restSeconds: 45))
        XCTAssertEqual(WorkoutPlanner.prescription(squat, effort: .easier, position: 0).sets, 2)
        XCTAssertEqual(WorkoutPlanner.prescription(squat, effort: .harder, position: 0).sets, 4)
        XCTAssertEqual(WorkoutPlanner.prescription(squat, effort: .harder, position: 1).sets, 4)
        XCTAssertEqual(WorkoutPlanner.prescription(squat, effort: .harder, position: 2).sets, 3)
        XCTAssertEqual(WorkoutPlanner.prescription(squat, effort: .normal, position: 0, extraSets: 9).sets, 5)
    }

    func testEstimateDoublesPerSideAndCountsRestBetweenSets() {
        let item = WorkoutItem(exerciseId: "x", savedName: "x", sets: 3, reps: 10, holdSeconds: nil, restSeconds: 90)
        // 3 x 40 + 2 x 90 + 60
        XCTAssertEqual(WorkoutPlanner.seconds(item, perSide: false), 360)
        // 3 x 80 + 2 x 90 + 60
        XCTAssertEqual(WorkoutPlanner.seconds(item, perSide: true), 480)
        let hold = WorkoutItem(exerciseId: "y", savedName: "y", sets: 3, reps: nil, holdSeconds: 25, restSeconds: 45)
        // 3 x 50 + 2 x 45 + 60 (side plank)
        XCTAssertEqual(WorkoutPlanner.seconds(hold, perSide: true), 300)
        let sidePlank = WorkoutPlanner.newItem(byId["wger-580"]!)
        XCTAssertEqual(WorkoutPlanner.estimateSeconds([sidePlank], bank: byId), 300)
        let split = WorkoutPlanner.newItem(byId["wger-1706"]!)
        XCTAssertEqual(WorkoutPlanner.estimateSeconds([split], bank: byId), 480)
    }

    func testLongWorkoutsFillTheTime() {
        let r = WorkoutRequest(minutes: 90, gear: [], focus: .core)
        guard case .workout(let items) = WorkoutPlanner.build(r, bank: bank, history: RotationHistory(), seed: 1) else {
            return XCTFail("expected a workout")
        }
        // Few bodyweight core exercises: the sets grow toward five.
        XCTAssertTrue(items.contains { $0.sets > 3 }, "\(items.map(\.sets))")
        XCTAssertLessThanOrEqual(WorkoutPlanner.estimateSeconds(items, bank: byId), 95 * 60)
    }

    func testNewRowNeverGuessesAWeight() {
        let goblet = byId["wger-203"]!
        XCTAssertNil(WorkoutPlanner.newItem(goblet).weight)
        let saved = WorkoutWeight(kg: 16, unit: .kg)
        XCTAssertEqual(WorkoutPlanner.newItem(goblet, weights: ["wger-203": saved]).weight, saved)
        // Bodyweight rows hold no weight even if one was saved.
        XCTAssertNil(WorkoutPlanner.newItem(byId["wger-1951"]!, weights: ["wger-1951": saved]).weight)
        let r = WorkoutRequest(minutes: 40, gear: [.dumbbells])
        guard case .workout(let items) = WorkoutPlanner.build(r, bank: bank, history: RotationHistory(), seed: 9) else {
            return XCTFail("expected a workout")
        }
        XCTAssertTrue(items.allSatisfy { $0.weight == nil })
    }

    // MARK: Rotation (131h)

    func testSameSeedAndHistoryGiveTheSameWorkout() {
        let r = WorkoutRequest(minutes: 40, gear: [.dumbbells, .bench], focus: .fullBody)
        let a = WorkoutPlanner.build(r, bank: bank, history: RotationHistory(), seed: 42)
        let b = WorkoutPlanner.build(r, bank: bank, history: RotationHistory(), seed: 42)
        XCTAssertEqual(a, b)
    }

    func testASavedWorkoutChangesTheNextDraw() {
        let r = WorkoutRequest(minutes: 40, gear: [.dumbbells, .bench], focus: .fullBody)
        guard case .workout(let first) = WorkoutPlanner.build(r, bank: bank, history: RotationHistory(), seed: 42) else {
            return XCTFail("expected a workout")
        }
        let saved = SavedWorkout(name: "A", createdAt: Date(timeIntervalSince1970: 1000), savedAt: Date(timeIntervalSince1970: 1000),
                                 request: r, items: first)
        let history = RotationHistory.from([saved])
        guard case .workout(let second) = WorkoutPlanner.build(r, bank: bank, history: history, seed: 42) else {
            return XCTFail("expected a workout")
        }
        XCTAssertNotEqual(first.map(\.exerciseId), second.map(\.exerciseId))
        // Where a slot has another choice, the saved exercise isn't picked again.
        let firstIds = Set(first.map(\.exerciseId))
        let squatFirst = first.first { byId[$0.exerciseId]?.slot == .squat }!
        let squatSecond = second.first { byId[$0.exerciseId]?.slot == .squat }!
        XCTAssertNotEqual(squatFirst.exerciseId, squatSecond.exerciseId)
        XCTAssertFalse(firstIds.contains(squatSecond.exerciseId))
    }

    func testLeastRecentlyUsedWins() {
        let candidates = ["wger-203", "wger-1640", "wger-1951"].map { byId[$0]! }
        let history = RotationHistory(lastUsed: ["wger-203": Date(timeIntervalSince1970: 300),
                                                 "wger-1640": Date(timeIntervalSince1970: 100),
                                                 "wger-1951": Date(timeIntervalSince1970: 200)])
        var rng = SeededGenerator(seed: 1)
        XCTAssertEqual(WorkoutPlanner.rotationPick(candidates, history: history, rng: &rng).id, "wger-1640")
    }

    func testShuffleMovesAwayFromTheExercisesOnScreen() {
        let r = WorkoutRequest(minutes: 40, gear: Set(Gear.allCases), focus: .upperBody)
        guard case .workout(let first) = WorkoutPlanner.build(r, bank: bank, history: RotationHistory(), seed: 5) else {
            return XCTFail("expected a workout")
        }
        let history = RotationHistory().markingUsed(first.map(\.exerciseId), at: Date())
        guard case .workout(let next) = WorkoutPlanner.build(r, bank: bank, history: history, seed: 6) else {
            return XCTFail("expected a workout")
        }
        XCTAssertTrue(Set(first.map(\.exerciseId)).isDisjoint(with: next.map(\.exerciseId)))
    }

    // MARK: Request

    func testMinutesClampToTheButtons() {
        XCTAssertEqual(WorkoutRequest.clampMinutes(5), 15)
        XCTAssertEqual(WorkoutRequest.clampMinutes(200), 90)
        XCTAssertEqual(WorkoutRequest.clampMinutes(42), 40)
        XCTAssertEqual(WorkoutRequest.clampMinutes(43), 45)
        XCTAssertEqual(WorkoutRequest.minuteChoices.first, 15)
        XCTAssertEqual(WorkoutRequest.minuteChoices.last, 90)
        XCTAssertEqual(WorkoutRequest.minuteChoices.count, 16)
    }

    func testStartValues() {
        let fresh = WorkoutRequest.start(rememberedMinutes: nil, rememberedGear: nil)
        XCTAssertEqual(fresh, WorkoutRequest(minutes: 40, gear: nil, focus: .fullBody, skipped: [], effort: .normal))
        let back = WorkoutRequest.start(rememberedMinutes: 25, rememberedGear: [.bands])
        XCTAssertEqual(back.minutes, 25)
        XCTAssertEqual(back.gear, [.bands])
        XCTAssertEqual(back.skipped, [])
    }
}
