import XCTest
@testable import OpenCircuitKit

/// Decision 131r: a workout built for some equipment uses it where a slot allows.
final class PickedEquipmentTests: XCTestCase {
    private let bank = WorkoutBuilderFixture.exercises

    static let pickedSets: [(String, Set<Gear>)] = [
        ("dumbbells", [.dumbbells]), ("kettlebell", [.kettlebell]), ("bands", [.bands]),
        ("barbell+bench", [.barbell, .bench]),
    ]

    /// Share of rows that use at least one piece of the picked equipment, full body, 40 min, normal,
    /// empty history, 200 seeds. Printed for the record.
    func testShareOfRowsUsingThePickedEquipment() {
        for (label, gear) in Self.pickedSets {
            let request = WorkoutRequest(minutes: 40, gear: gear, focus: .fullBody)
            var rows = 0, using = 0
            for seed in 0..<200 {
                guard case .workout(let items) = WorkoutPlanner.build(request, bank: bank, history: RotationHistory(),
                                                                      seed: UInt64(seed)) else { continue }
                rows += items.count
                using += items.filter { !(WorkoutBuilderFixture.byId[$0.exerciseId]!.gear.isDisjoint(with: gear)) }.count
            }
            print("PICKED-SHARE gear=\(label) rows=\(rows) using=\(using) share=\(String(format: "%.3f", Double(using) / Double(max(rows, 1))))")
        }
    }

    /// Over 200 seeds: a non-core row that needs no equipment appears only when every allowed
    /// equipment exercise of its slot is of a family another row already holds.
    func testEveryNonCoreSlotUsesThePickedEquipmentWhenItCan() {
        let byId = WorkoutBuilderFixture.byId
        for (label, gear) in Self.pickedSets {
            let request = WorkoutRequest(minutes: 40, gear: gear, focus: .fullBody, skipped: [], effort: .normal)
            let allowed = WorkoutPlanner.filter(bank, request)
            var checked = 0
            for seed in 0..<200 {
                guard case .workout(let items) = WorkoutPlanner.build(request, bank: bank, history: RotationHistory(),
                                                                      seed: UInt64(seed)) else {
                    return XCTFail("\(label) seed \(seed): expected a workout")
                }
                for row in items {
                    let e = byId[row.exerciseId]!
                    guard e.slot != .core else { continue }
                    checked += 1
                    if !e.gear.isEmpty { continue }
                    let otherFamilies = Set(items.filter { $0.id != row.id }.map { byId[$0.exerciseId]!.family })
                    let open = allowed.filter { $0.slot == e.slot && !$0.gear.isEmpty && !otherFamilies.contains($0.family) }
                    XCTAssertTrue(open.isEmpty, "\(label) seed \(seed): \(e.id) in \(e.slot) while \(open.map(\.id)) fit")
                }
            }
            XCTAssertGreaterThan(checked, 200, label)
        }
    }

    /// Full body with dumbbells: each slot that has an allowed dumbbell exercise of a family no other
    /// slot needs gets a dumbbell row, every seed.
    func testDumbbellSlotsGetDumbbells() {
        let request = WorkoutRequest(minutes: 40, gear: [.dumbbells], focus: .fullBody)
        let byId = WorkoutBuilderFixture.byId
        for seed in 0..<200 {
            guard case .workout(let items) = WorkoutPlanner.build(request, bank: bank, history: RotationHistory(),
                                                                  seed: UInt64(seed)) else { return XCTFail() }
            for slot: ExerciseSlot in [.squat, .hinge, .pullH, .lunge, .biceps, .triceps] {
                guard let row = items.first(where: { byId[$0.exerciseId]!.slot == slot }) else { continue }
                XCTAssertTrue(byId[row.exerciseId]!.gear.contains(.dumbbells), "seed \(seed) \(slot): \(row.exerciseId)")
            }
        }
    }

    /// No equipment picked: the same workouts as before 131r (pinned from the build before the change).
    func testNoEquipmentPickedIsUnchanged() {
        let golden: [(WorkoutFocus, UInt64, [String])] = [
            (.fullBody, 1, ["wger-1951", "wger-1733", "wger-1551", "gw-single-leg-glute-bridge", "wger-999", "wger-1243", "everkinetic-1036"]),
            (.fullBody, 7, ["wger-1951", "wger-1733", "wger-1086", "gw-single-leg-glute-bridge", "wger-999", "wger-1243", "wger-1572"]),
            (.fullBody, 42, ["wger-1951", "wger-1733", "wger-1551", "gw-single-leg-glute-bridge", "wger-999", "wger-1243", "wger-1091"]),
            (.upperBody, 1, ["wger-1551", "everkinetic-1036", "gw-dead-bug-heel-slide", "wger-580", "wger-1091", "wger-1572"]),
            (.upperBody, 42, ["wger-1551", "wger-458", "wger-167", "gw-dead-bug-heel-slide", "wger-1572", "wger-580"]),
            (.lowerBody, 1, ["wger-1951", "wger-1733", "wger-265", "wger-999", "wger-1243", "wger-458", "everkinetic-1036", "gw-dead-bug-heel-slide"]),
            (.lowerBody, 7, ["wger-1951", "wger-1733", "gw-single-leg-glute-bridge", "wger-999", "wger-1243", "wger-458", "wger-167"]),
            (.push, 7, ["wger-1551", "wger-1572", "everkinetic-1036", "wger-580", "wger-1091", "gw-dead-bug-heel-slide"]),
            (.pull, 42, ["wger-458", "gw-dead-bug-heel-slide", "wger-167", "wger-1572", "wger-580"]),
            (.core, 7, ["wger-1091", "wger-580", "wger-1572", "everkinetic-1036", "gw-dead-bug-heel-slide"]),
        ]
        for (focus, seed, ids) in golden {
            let r = WorkoutRequest(minutes: 40, gear: [], focus: focus)
            guard case .workout(let items) = WorkoutPlanner.build(r, bank: bank, history: RotationHistory(), seed: seed) else {
                return XCTFail("\(focus) \(seed)")
            }
            XCTAssertEqual(items.map(\.exerciseId), ids, "\(focus) \(seed)")
        }
    }

    /// Shuffle changes the plan, and draws away from what is on screen even when that means a
    /// bodyweight exercise where the only equipment one is shown.
    func testShuffleChangesThePlan() {
        let byId = WorkoutBuilderFixture.byId
        for (label, gear) in Self.pickedSets {
            let r = WorkoutRequest(minutes: 40, gear: gear, focus: .fullBody)
            for seed in 0..<50 {
                guard case .workout(let first) = WorkoutPlanner.build(r, bank: bank, history: RotationHistory(),
                                                                      seed: UInt64(seed)) else { return XCTFail() }
                let onScreen = first.map(\.exerciseId)
                let history = RotationHistory().markingUsed(onScreen, at: Date(timeIntervalSince1970: 1000))
                guard case .workout(let next) = WorkoutPlanner.build(r, bank: bank, history: history, seed: UInt64(seed) + 1000,
                                                                     avoiding: Set(onScreen)) else { return XCTFail() }
                XCTAssertNotEqual(next.map(\.exerciseId), onScreen, "\(label) seed \(seed)")
                // A slot with another allowed choice of a free family never repeats what was shown.
                for row in next where onScreen.contains(row.exerciseId) {
                    let e = byId[row.exerciseId]!
                    let others = Set(next.filter { $0.id != row.id }.map { byId[$0.exerciseId]!.family })
                    let alternatives = WorkoutPlanner.filter(bank, r).filter {
                        $0.slot == e.slot && !onScreen.contains($0.id) && !others.contains($0.family)
                    }
                    XCTAssertTrue(alternatives.isEmpty, "\(label) seed \(seed): \(e.id) shown again over \(alternatives.map(\.id))")
                }
            }
        }
    }

    func testRotationPickPutsEquipmentFirstExceptInCore() throws {
        let pushUp = try XCTUnwrap(WorkoutBuilderFixture.byId["wger-1551"])
        let press = try XCTUnwrap(WorkoutBuilderFixture.byId["wger-1084"])
        // The bodyweight one is never used; the dumbbell one was used yesterday: equipment still wins.
        let history = RotationHistory(lastUsed: [press.id: Date(timeIntervalSince1970: 1000)])
        for seed in 0..<20 {
            var rng = SeededGenerator(seed: UInt64(seed))
            XCTAssertEqual(WorkoutPlanner.rotationPick([pushUp, press], history: history, rng: &rng,
                                                       preferEquipment: true).id, press.id)
            var rng2 = SeededGenerator(seed: UInt64(seed))
            XCTAssertEqual(WorkoutPlanner.rotationPick([pushUp, press], history: history, rng: &rng2,
                                                       preferEquipment: false).id, pushUp.id, "core: least recently used")
            var rng3 = SeededGenerator(seed: UInt64(seed))
            XCTAssertEqual(WorkoutPlanner.rotationPick([pushUp, press], history: history, rng: &rng3,
                                                       preferEquipment: true, avoiding: [press.id]).id, pushUp.id,
                           "Shuffle draws away from the shown one")
        }
    }

    func testCoreSlotIsExempt() {
        // With cables the one cable core exercise doesn't take the core slot every time: the core pick
        // still rotates over the bodyweight ones.
        let r = WorkoutRequest(minutes: 40, gear: [.cables], focus: .fullBody)
        var firstCore: [String] = []
        for seed in 0..<50 {
            guard case .workout(let items) = WorkoutPlanner.build(r, bank: bank, history: RotationHistory(),
                                                                  seed: UInt64(seed)) else { continue }
            if let core = items.first(where: { WorkoutBuilderFixture.byId[$0.exerciseId]!.slot == .core }) {
                firstCore.append(core.exerciseId)
            }
        }
        XCTAssertGreaterThan(firstCore.count, 40)
        XCTAssertTrue(firstCore.contains { $0 != "wger-1194" }, "core is exempt from equipment first")
    }

    func testSwapOffersListEquipmentFirst() throws {
        let r = WorkoutRequest(minutes: 40, gear: [.dumbbells, .bench], focus: .fullBody)
        guard case .workout(let items) = WorkoutPlanner.build(r, bank: bank, history: RotationHistory(), seed: 3) else {
            return XCTFail()
        }
        var sawMixed = false
        for item in items {
            let offers = WorkoutPlanner.swapOffers(for: item, in: items, request: r, bank: bank)
            let firstBodyweight = offers.firstIndex { $0.gear.isEmpty } ?? offers.count
            XCTAssertFalse(offers[firstBodyweight...].contains { !$0.gear.isEmpty }, item.exerciseId)
            if firstBodyweight > 0 && firstBodyweight < offers.count { sawMixed = true }
        }
        XCTAssertTrue(sawMixed, "at least one row offers both kinds")
    }
}
