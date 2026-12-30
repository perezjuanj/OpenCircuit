import XCTest
@testable import OpenCircuitKit

/// Decision 133: a push, pull, upper or lower session is made of its focus, balanced inside it,
/// compounds first, at most one core exercise and never core as filler. Swept over the gear sets
/// people actually name x skipped-area samples x minutes x seeds; the exhaustive 256-gear hard-rule
/// sweep stays in WorkoutPlannerTests (this file samples gear, and says so).
final class WorkoutCoachPlanTests: XCTestCase {
    private let bank = WorkoutBuilderFixture.exercises
    private let byId = WorkoutBuilderFixture.byId

    /// The combinations the brief names first, plus barbell and the full gym.
    static let gearSets: [Set<Gear>] = [
        [], [.dumbbells], [.dumbbells, .bench], [.bands], [.kettlebell], [.pullUpBar], [.barbell],
        Set(Gear.allCases),
    ]
    static let skipSets: [Set<BodyArea>] = [[], [.shoulder], [.knee], [.lowerBack, .wrist]]
    static let minutesList = [20, 40, 60, 90]
    static let seeds: [UInt64] = [1, 7, 0xC0FFEE]

    private func builds(_ check: (WorkoutRequest, [WorkoutItem], [Exercise]) -> [String]) -> [String] {
        var problems: [String] = []
        for gear in Self.gearSets {
            for skipped in Self.skipSets {
                for focus in WorkoutFocus.allCases {
                    for minutes in Self.minutesList {
                        for seed in Self.seeds {
                            let r = WorkoutRequest(minutes: minutes, gear: gear, focus: focus, skipped: skipped)
                            guard case .workout(let items) = WorkoutPlanner.build(r, bank: bank, history: RotationHistory(), seed: seed) else { continue }
                            let exercises = items.compactMap { byId[$0.exerciseId] }
                            problems += check(r, items, exercises).map { "\($0) [\(focus) \(gear.sorted().map(\.rawValue).joined(separator: "+")) skip=\(skipped.sorted().map(\.rawValue).joined(separator: "+")) \(minutes)min seed=\(seed)]" }
                        }
                    }
                }
            }
        }
        return problems
    }

    // MARK: Core is never filler (133d)

    func testAtMostOneCoreAlwaysLastAndNeverOnShortSessions() {
        let problems = builds { r, _, exercises in
            guard r.focus != .core else {
                return exercises.allSatisfy { $0.slot == .core } ? [] : ["core focus holds a non-core exercise"]
            }
            var out: [String] = []
            let coreCount = exercises.filter { $0.slot == .core }.count
            if coreCount > 1 { out.append("\(coreCount) core exercises") }
            if coreCount == 1, exercises.last?.slot != .core { out.append("core not last") }
            return out
        }
        XCTAssertTrue(problems.isEmpty, problems.prefix(12).joined(separator: "\n"))
    }

    /// The reported case: a 40-minute dumbbell pull day was one row, one curl and three core exercises.
    func testADumbbellPullDayIsMostlyPullWork() {
        for seed in UInt64(0)..<12 {
            let r = WorkoutRequest(minutes: 40, gear: [.dumbbells], focus: .pull)
            guard case .workout(let items) = WorkoutPlanner.build(r, bank: bank, history: RotationHistory(), seed: seed) else {
                return XCTFail("expected a workout")
            }
            let exercises = items.compactMap { byId[$0.exerciseId] }
            let core = exercises.filter { $0.slot == .core }.count
            let back = exercises.filter { !Set($0.muscles.primary).isDisjoint(with: [.lats, .traps, .lowerBack]) }.count
            let rear = exercises.filter { $0.family == "rear" }.count
            let curls = exercises.filter { $0.muscles.primary.contains(.biceps) }.count
            XCTAssertLessThanOrEqual(core, 1, "seed \(seed): \(items.map(\.savedName))")
            XCTAssertGreaterThanOrEqual(back, 2, "seed \(seed): \(items.map(\.savedName))")
            XCTAssertGreaterThanOrEqual(rear, 1, "seed \(seed): \(items.map(\.savedName))")
            XCTAssertGreaterThanOrEqual(curls, 1, "seed \(seed): \(items.map(\.savedName))")
            XCTAssertGreaterThanOrEqual(items.count - core, 4, "seed \(seed): \(items.map(\.savedName))")
        }
    }

    // MARK: The focus stays pure (133b)

    func testEveryExerciseBelongsToTheFocus() {
        let problems = builds { r, _, exercises in
            let slots = Set(WorkoutPlanner.slots(for: r.focus))
            return exercises.filter { !slots.contains($0.slot) }.map { "\($0.id) (\($0.slot)) off focus" }
        }
        XCTAssertTrue(problems.isEmpty, problems.prefix(12).joined(separator: "\n"))
    }

    // MARK: Compounds before isolations (133a)

    func testCompoundsComeBeforeIsolations() {
        let problems = builds { _, _, exercises in
            var sawIsolation = false
            for e in exercises where e.slot != .core {
                if e.kind == .isolation { sawIsolation = true } else if sawIsolation {
                    return ["compound \(e.id) after an isolation: \(exercises.map { "\($0.id)(\($0.kind))" })"]
                }
            }
            return []
        }
        XCTAssertTrue(problems.isEmpty, problems.prefix(12).joined(separator: "\n"))
    }

    // MARK: Families loosen to two, never three, never the same twice (133c)

    func testFamiliesCapAtTwoDistinctExercises() {
        let problems = builds { _, items, exercises in
            var out: [String] = []
            if Set(items.map(\.exerciseId)).count != items.count { out.append("an exercise repeats") }
            var families: [String: Int] = [:]
            for e in exercises { families[e.family, default: 0] += 1 }
            for (family, n) in families where n > 2 { out.append("\(n) of family \(family)") }
            return out
        }
        XCTAssertTrue(problems.isEmpty, problems.prefix(12).joined(separator: "\n"))
    }

    /// The second of a family comes only when no fresh family fits: with every distinct dumbbell
    /// row family available, a 40-minute pull day never doubles a family before using the rear one.
    func testSecondOfAFamilyOnlyOnceFreshFamiliesRanOut() {
        // Dumbbells only: pullH families are row (1 exercise), rear (1), shrug (1), superman (1).
        // A pull day picks all four before any family doubles.
        let r = WorkoutRequest(minutes: 90, gear: [.dumbbells], focus: .pull)
        guard case .workout(let items) = WorkoutPlanner.build(r, bank: bank, history: RotationHistory(), seed: 2) else {
            return XCTFail("expected a workout")
        }
        let pullH = items.compactMap { byId[$0.exerciseId] }.filter { $0.slot == .pullH }
        let families = pullH.map(\.family)
        XCTAssertEqual(Set(families).count, families.count,
                       "with four distinct pullH families no family doubles: \(families)")
    }

    // MARK: Balance inside the focus (133b)

    /// Pull: back work at least equal to biceps work, a rear-delt pick when the equipment has one,
    /// and a vertical pull when a bar or cables are in the gear.
    func testPullBalancesBackRearDeltsAndBiceps() {
        let problems = builds { r, _, exercises in
            guard r.focus == .pull, r.minutes >= 40 else { return [] }
            var out: [String] = []
            let back = exercises.filter { !Set($0.muscles.primary).isDisjoint(with: [.lats, .traps, .lowerBack]) }.count
            let biceps = exercises.filter { $0.muscles.primary.contains(.biceps) }.count
            if back < biceps { out.append("back \(back) under biceps \(biceps): \(exercises.map(\.id))") }
            let rearAllowed = bank.contains { $0.family == "rear" && WorkoutPlanner.allows($0, r) }
            if rearAllowed, !exercises.contains(where: { $0.family == "rear" }) {
                out.append("no rear-delt work though the gear has one")
            }
            let verticalAllowed = bank.contains { $0.slot == .pullV && $0.kind == .compound && WorkoutPlanner.allows($0, r) }
            if verticalAllowed, !exercises.contains(where: { $0.slot == .pullV }) {
                out.append("no vertical pull though the gear has one")
            }
            return out
        }
        XCTAssertTrue(problems.isEmpty, problems.prefix(12).joined(separator: "\n"))
    }

    /// Push: chest, shoulders and triceps are all covered whenever the gear covers them.
    func testPushCoversChestShouldersTriceps() {
        let problems = builds { r, _, exercises in
            guard r.focus == .push, r.minutes >= 40 else { return [] }
            var out: [String] = []
            let worked = Set(exercises.flatMap { $0.muscles.primary + $0.muscles.secondary })
            for muscle in [MuscleGroup.chest, .shoulders, .triceps] {
                let possible = bank.contains { e in
                    Set(WorkoutPlanner.slots(for: .push)).contains(e.slot) && e.slot != .core
                        && WorkoutPlanner.allows(e, r) && (e.muscles.primary + e.muscles.secondary).contains(muscle)
                }
                if possible, !worked.contains(muscle) { out.append("push misses \(muscle)") }
            }
            return out
        }
        XCTAssertTrue(problems.isEmpty, problems.prefix(12).joined(separator: "\n"))
    }

    /// Lower: quads, hamstrings and glutes are all covered whenever the gear covers them.
    func testLowerCoversQuadsHamstringsGlutes() {
        let problems = builds { r, _, exercises in
            guard r.focus == .lowerBody, r.minutes >= 40 else { return [] }
            var out: [String] = []
            let worked = Set(exercises.flatMap { $0.muscles.primary + $0.muscles.secondary })
            for muscle in [MuscleGroup.quads, .hamstrings, .glutes] {
                let possible = bank.contains { e in
                    Set(WorkoutPlanner.slots(for: .lowerBody)).contains(e.slot) && e.slot != .core
                        && WorkoutPlanner.allows(e, r) && (e.muscles.primary + e.muscles.secondary).contains(muscle)
                }
                if possible, !worked.contains(muscle) { out.append("lower misses \(muscle)") }
            }
            return out
        }
        XCTAssertTrue(problems.isEmpty, problems.prefix(12).joined(separator: "\n"))
    }

    /// Upper body balances push and pull: never two more exercises on one side than the other,
    /// counting the press and pull slots, when both sides have allowed exercises.
    func testUpperBalancesPushAndPull() {
        let problems = builds { r, _, exercises in
            guard r.focus == .upperBody else { return [] }
            let push = exercises.filter { $0.slot == .pushH || $0.slot == .pushV }.count
            let pull = exercises.filter { $0.slot == .pullH || $0.slot == .pullV }.count
            let pushPossible = bank.contains { ($0.slot == .pushH || $0.slot == .pushV) && WorkoutPlanner.allows($0, r) }
            let pullPossible = bank.contains { ($0.slot == .pullH || $0.slot == .pullV) && WorkoutPlanner.allows($0, r) }
            guard pushPossible, pullPossible else { return [] }
            return abs(push - pull) <= 1 ? [] : ["push \(push) vs pull \(pull): \(exercises.map(\.id))"]
        }
        XCTAssertTrue(problems.isEmpty, problems.prefix(12).joined(separator: "\n"))
    }

    // MARK: Sets grow within caps (133e)

    func testNoPrimaryMuscleEverPassesTwelveSets() {
        let problems = builds { r, items, exercises in
            var perMuscle: [MuscleGroup: Int] = [:]
            for (item, e) in zip(items, exercises) {
                for m in e.muscles.primary { perMuscle[m, default: 0] += item.sets }
            }
            return perMuscle.filter { $0.value > WorkoutPlanner.maxSetsPerMuscle }
                .map { "\($0.key) at \($0.value) sets" }
        }
        XCTAssertTrue(problems.isEmpty, problems.prefix(12).joined(separator: "\n"))
    }

    /// Core never grows past its base prescription: leftover time goes to the focus (133d).
    func testCoreSetsNeverGrow() {
        let problems = builds { r, items, exercises in
            guard r.focus != .core else { return [] }
            var out: [String] = []
            for (item, e) in zip(items, exercises) where e.slot == .core {
                let base = WorkoutPlanner.prescription(e, effort: r.effort, position: items.count - 1).sets
                if item.sets > base { out.append("core \(e.id) grew to \(item.sets) sets") }
            }
            return out
        }
        XCTAssertTrue(problems.isEmpty, problems.prefix(12).joined(separator: "\n"))
    }

    // MARK: Emphasis (133f)

    /// "Legs, hamstrings" shows clearly more hinge and leg-curl work than plain "legs": more sets on
    /// hamstring-primary exercises, or more sets in the hinge slot, for the same seed and gear.
    func testHamstringsEmphasisAddsHamstringWork() {
        for gear in [Set<Gear>([.dumbbells]), [.dumbbells, .bench], [.kettlebell], Set(Gear.allCases)] {
            for seed in Self.seeds {
                let plain = WorkoutRequest(minutes: 40, gear: gear, focus: .lowerBody)
                var emphasized = plain
                emphasized.emphasis = .hamstrings
                guard case .workout(let a) = WorkoutPlanner.build(plain, bank: bank, history: RotationHistory(), seed: seed),
                      case .workout(let b) = WorkoutPlanner.build(emphasized, bank: bank, history: RotationHistory(), seed: seed) else {
                    XCTFail("expected workouts"); continue
                }
                let moreHams = hamstringSets(b) > hamstringSets(a)
                let moreHinge = hingeSets(b) > hingeSets(a)
                XCTAssertTrue(moreHams || moreHinge,
                              "gear \(gear.sorted().map(\.rawValue)) seed \(seed): "
                                  + "hams \(hamstringSets(a))→\(hamstringSets(b)), hinge \(hingeSets(a))→\(hingeSets(b)): "
                                  + "\(a.map(\.savedName)) vs \(b.map(\.savedName))")
            }
        }
    }

    private func hamstringSets(_ items: [WorkoutItem]) -> Int {
        items.reduce(0) { sum, item in
            guard let e = byId[item.exerciseId], e.muscles.primary.contains(.hamstrings) else { return sum }
            return sum + item.sets
        }
    }

    private func hingeSets(_ items: [WorkoutItem]) -> Int {
        items.reduce(0) { sum, item in
            guard let e = byId[item.exerciseId], e.slot == .hinge else { return sum }
            return sum + item.sets
        }
    }

    /// Every emphasis stays inside the focus: a biceps emphasis on a push day changes nothing off-focus.
    func testEmphasisNeverWidensTheFocus() {
        var checked = 0
        for emphasis in WorkoutEmphasis.allCases {
            for focus in WorkoutFocus.allCases {
                let r = WorkoutRequest(minutes: 40, gear: Set(Gear.allCases), focus: focus, emphasis: emphasis)
                guard case .workout(let items) = WorkoutPlanner.build(r, bank: bank, history: RotationHistory(), seed: 3) else { continue }
                let slots = Set(WorkoutPlanner.slots(for: focus))
                for item in items {
                    XCTAssertTrue(slots.contains(byId[item.exerciseId]!.slot), "\(emphasis) on \(focus): \(item.exerciseId)")
                }
                checked += 1
            }
        }
        XCTAssertEqual(checked, WorkoutEmphasis.allCases.count * WorkoutFocus.allCases.count)
    }

    /// The emphasis rides into the picks deterministically.
    func testSameSeedSamePlanWithEmphasis() {
        let r = WorkoutRequest(minutes: 40, gear: [.dumbbells, .bench], focus: .pull, emphasis: .back)
        let a = WorkoutPlanner.build(r, bank: bank, history: RotationHistory(), seed: 11)
        let b = WorkoutPlanner.build(r, bank: bank, history: RotationHistory(), seed: 11)
        XCTAssertEqual(a, b)
    }

    // MARK: The orchestrator's lifter review (133i)

    /// (a) Bodyweight never beats loaded work: with the full gym picked, up to an hour no non-core
    /// exercise is bodyweight and nothing band-only shows (c, d). At 75+ minutes the loaded variety
    /// runs out and a band or bodyweight move may close the long session, so the sweep stops at 60.
    /// Superman never appears on a full-gym pull day, and on any gear it never comes before an
    /// equipped pull exercise.
    func testLoadedGearBeatsBodyweightAndBands() {
        for focus in WorkoutFocus.allCases where focus != .core {
            for minutes in Self.minutesList where minutes <= 60 {
                for seed in Self.seeds {
                    let r = WorkoutRequest(minutes: minutes, gear: Set(Gear.allCases), focus: focus)
                    guard case .workout(let items) = WorkoutPlanner.build(r, bank: bank, history: RotationHistory(), seed: seed) else { continue }
                    for item in items {
                        let e = byId[item.exerciseId]!
                        guard e.slot != .core else { continue }
                        XCTAssertFalse(e.gear.isEmpty, "\(focus) \(minutes)min seed \(seed): bodyweight \(e.id) with a full gym")
                        XCTAssertNotEqual(e.gear, [.bands], "\(focus) \(minutes)min seed \(seed): band-only \(e.id) with a full gym")
                    }
                }
            }
        }
        // Dumbbells only: superman may close a pull day, never ahead of equipped pull work.
        for seed in Self.seeds {
            let r = WorkoutRequest(minutes: 60, gear: [.dumbbells], focus: .pull)
            guard case .workout(let items) = WorkoutPlanner.build(r, bank: bank, history: RotationHistory(), seed: seed) else { continue }
            if let superman = items.firstIndex(where: { $0.exerciseId == "wger-636" }) {
                let equippedAfter = items[(superman + 1)...].contains { item in
                    let e = byId[item.exerciseId]!
                    return (e.slot == .pullH || e.slot == .pullV) && !e.gear.isEmpty
                }
                XCTAssertFalse(equippedAfter, "seed \(seed): superman before equipped pull work: \(items.map(\.savedName))")
            }
        }
    }

    /// (b) The exercise count follows the length, and leftover time becomes a fourth set on the
    /// main compounds before anything else.
    func testExerciseCountFollowsTheLength() {
        let problems = builds { r, items, exercises in
            let nonCore = exercises.filter { $0.slot != .core }.count
            let cap = WorkoutPlanner.maxNonCoreExercises(minutes: r.minutes)
            return nonCore <= cap ? [] : ["\(nonCore) non-core exercises over the cap \(cap)"]
        }
        XCTAssertTrue(problems.isEmpty, problems.prefix(12).joined(separator: "\n"))
        // 60 full-gym push and pull: the first compound carries four sets.
        for focus in [WorkoutFocus.push, .pull] {
            for seed in Self.seeds {
                let r = WorkoutRequest(minutes: 60, gear: Set(Gear.allCases), focus: focus)
                guard case .workout(let items) = WorkoutPlanner.build(r, bank: bank, history: RotationHistory(), seed: seed) else {
                    return XCTFail("expected a workout")
                }
                XCTAssertGreaterThanOrEqual(items[0].sets, 4,
                                            "\(focus) seed \(seed): \(items.map { "\($0.savedName) x\($0.sets)" })")
            }
        }
    }

    /// (c) A full-gym pull day carries at least three compound pulls (a second row or pulldown
    /// comes before the isolation fillers).
    func testPullWithAFullGymStacksCompoundPullsFirst() {
        for minutes in [45, 60, 90] {
            for seed in Self.seeds {
                let r = WorkoutRequest(minutes: minutes, gear: Set(Gear.allCases), focus: .pull)
                guard case .workout(let items) = WorkoutPlanner.build(r, bank: bank, history: RotationHistory(), seed: seed) else {
                    return XCTFail("expected a workout")
                }
                let compounds = items.filter { byId[$0.exerciseId]!.kind == .compound }.count
                XCTAssertGreaterThanOrEqual(compounds, 3,
                                            "\(minutes)min seed \(seed): \(items.map(\.savedName))")
            }
        }
    }

    /// (d) Push with a full gym holds three or four presses, never a stack of five.
    func testPushPressesStayAtThreeOrFour() {
        for minutes in [40, 60, 90] {
            for seed in Self.seeds {
                let r = WorkoutRequest(minutes: minutes, gear: Set(Gear.allCases), focus: .push)
                guard case .workout(let items) = WorkoutPlanner.build(r, bank: bank, history: RotationHistory(), seed: seed) else {
                    return XCTFail("expected a workout")
                }
                let presses = items.filter {
                    let e = byId[$0.exerciseId]!
                    return (e.slot == .pushH || e.slot == .pushV) && e.kind == .compound
                }.count
                XCTAssertLessThanOrEqual(presses, 4, "\(minutes)min seed \(seed): \(items.map(\.savedName))")
                if minutes >= 60 {
                    XCTAssertGreaterThanOrEqual(presses, 3, "\(minutes)min seed \(seed): \(items.map(\.savedName))")
                }
            }
        }
    }

    /// (e) Isolation rest is 60 s, compounds keep 90, core 45 -- everywhere.
    // MARK: 133k

    func testAPushDayNeverTrainsRearDelts() {
        let problems = builds { r, _, exercises in
            r.focus == .push && exercises.contains { $0.family == "rear" } ? ["rear delts on a push day"] : []
        }
        XCTAssertTrue(problems.isEmpty, problems.prefix(12).joined(separator: "\n"))
        // Swap and Add follow the same rule.
        let r = WorkoutRequest(gear: Set(Gear.allCases), focus: .push)
        let raise = WorkoutPlanner.newItem(byId["wger-256"]!)
        XCTAssertFalse(WorkoutPlanner.swapOffers(for: raise, in: [raise], request: r, bank: bank).contains { $0.family == "rear" })
        XCTAssertFalse(WorkoutPlanner.addSuggestions(for: [], request: r, bank: bank).contains { $0.family == "rear" })
    }

    func testAPullUpBarBringsPullUps() {
        for seed in Self.seeds {
            for minutes in Self.minutesList {
                let r = WorkoutRequest(minutes: minutes, gear: [.pullUpBar], focus: .pull)
                guard case .workout(let items) = WorkoutPlanner.build(r, bank: bank, history: RotationHistory(), seed: seed) else {
                    return XCTFail("expected a workout")
                }
                XCTAssertEqual(byId[items[0].exerciseId]?.family, "pullup", "\(items.map(\.savedName))")
            }
        }
    }

    func testABarbellPushDayPressesOverhead() {
        for seed in Self.seeds {
            for minutes in [40, 60, 90] {
                let r = WorkoutRequest(minutes: minutes, gear: [.barbell, .bench], focus: .push)
                guard case .workout(let items) = WorkoutPlanner.build(r, bank: bank, history: RotationHistory(), seed: seed) else {
                    return XCTFail("expected a workout")
                }
                XCTAssertTrue(items.contains { byId[$0.exerciseId]?.slot == .pushV }, "\(items.map(\.savedName))")
            }
        }
    }

    func testThreeLoadedPullsLeaveNoRoomForABodyweightOne() {
        let problems = builds { r, _, exercises in
            let loaded = exercises.filter { ($0.slot == .pullH || $0.slot == .pullV) && $0.kind == .compound && !$0.gear.isEmpty }
            let bodyweight = exercises.contains { $0.slot != .core && $0.gear.isEmpty }
            return r.focus == .pull && loaded.count >= 3 && bodyweight ? ["bodyweight pull beside three loaded ones"] : []
        }
        XCTAssertTrue(problems.isEmpty, problems.prefix(12).joined(separator: "\n"))
    }

    func testRestFollowsTheKind() {
        let problems = builds { _, items, exercises in
            var out: [String] = []
            for (item, e) in zip(items, exercises) {
                let want = e.slot == .core ? 45 : e.kind == .isolation ? 60 : 90
                if item.restSeconds != want { out.append("\(e.id) rests \(item.restSeconds), wants \(want)") }
            }
            return out
        }
        XCTAssertTrue(problems.isEmpty, problems.prefix(12).joined(separator: "\n"))
    }

    /// (f) A lower day keeps hamstring sets at or above half the quad sets whenever any hamstring
    /// work fits the gear.
    func testLowerKeepsHamstringsNearTheQuads() {
        let problems = builds { r, items, exercises in
            guard r.focus == .lowerBody else { return [] }
            var quads = 0, hams = 0
            for (item, e) in zip(items, exercises) {
                if e.muscles.primary.contains(.quads) { quads += item.sets }
                if e.muscles.primary.contains(.hamstrings) { hams += item.sets }
            }
            guard hams > 0 else { return [] }
            return quads <= 2 * hams ? [] : ["quads \(quads) over twice hams \(hams): \(exercises.map(\.id))"]
        }
        XCTAssertTrue(problems.isEmpty, problems.prefix(12).joined(separator: "\n"))
    }

    // MARK: Decoding stays compatible (133f)

    /// A SavedWorkouts file written by the pre-emphasis build (fixture generated at 172eb624, before
    /// the type changed) still decodes, and its requests read as no-emphasis.
    func testSavedWorkoutsFromThePreviousBuildStillDecode() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/savedworkouts-built-by-172eb624.json")
        let data = try Data(contentsOf: url)
        guard case .workouts(let workouts) = SavedWorkouts.decode(data) else {
            return XCTFail("fixture no longer decodes")
        }
        XCTAssertEqual(workouts.count, 3)
        let pull = try XCTUnwrap(workouts.first { $0.name == "Pull, dumbbells" })
        XCTAssertEqual(pull.request?.focus, .pull)
        XCTAssertEqual(pull.request?.emphasis, nil)
        XCTAssertEqual(pull.request?.skipped, [.knee, .lowerBack])
        XCTAssertEqual(pull.items.count, 3)
        XCTAssertEqual(pull.items[0].weight, WorkoutWeight(kg: 22.5, unit: .lb))
        XCTAssertEqual(pull.items[1].holdSeconds, 30)
        XCTAssertEqual(pull.items[2].exerciseId, "gone-in-v2")
        XCTAssertNil(try XCTUnwrap(workouts.first { $0.name == "Scratch, no request" }).request)
        // And a request saved WITH an emphasis decodes it back; one without the key stays nil.
        let encoded = try JSONEncoder().encode(WorkoutRequest(gear: [.dumbbells], focus: .lowerBody, emphasis: .hamstrings))
        let back = try JSONDecoder().decode(WorkoutRequest.self, from: encoded)
        XCTAssertEqual(back.emphasis, .hamstrings)
    }
}
