import XCTest
@testable import OpenCircuitKit

/// Decision 132p: "Only 3 exercises fit your options." when a build gives fewer than 4 rows and is more
/// than 10 minutes under the asked time. The skip stays strict: nothing outside the options is added.
final class FewExercisesFitTests: XCTestCase {
    private let bank = WorkoutBuilderFixture.exercises
    private let byId = WorkoutBuilderFixture.byId

    private func build(_ request: WorkoutRequest, seed: UInt64 = 1) -> [WorkoutItem] {
        guard case .workout(let items) = WorkoutPlanner.build(request, bank: bank, history: RotationHistory(), seed: seed)
        else { return [] }
        return items
    }

    /// The review's case: only dumbbells, shoulder skipped, upper body, 40 min gives 3 rows, about 26 min.
    func testAShortBuildSaysHowManyFit() {
        let request = WorkoutRequest(minutes: 40, gear: [.dumbbells], focus: .upperBody, skipped: [.shoulder])
        let items = build(request)
        XCTAssertLessThan(items.count, 4)
        XCTAssertFalse(items.isEmpty)
        XCTAssertEqual(WorkoutPlanner.fewFit(items, askedMinutes: 40, bank: byId), items.count)
        for item in items {
            let exercise = byId[item.exerciseId]!
            XCTAssertTrue(WorkoutPlanner.allows(exercise, request), "\(item.exerciseId) is outside the options")
        }
    }

    func testAFullBuildSaysNothing() {
        let items = build(WorkoutRequest(minutes: 40, gear: [.dumbbells]))
        XCTAssertGreaterThanOrEqual(items.count, 4)
        XCTAssertNil(WorkoutPlanner.fewFit(items, askedMinutes: 40, bank: byId))
    }

    func testTheEdgesOfTheRule() throws {
        let items = build(WorkoutRequest(minutes: 40, gear: [.dumbbells], focus: .upperBody, skipped: [.shoulder]))
        let estimate = WorkoutPlanner.estimateSeconds(items, bank: byId)
        // Exactly 10 minutes under is not "more than 10".
        let askedAtEdge = (estimate + 600) / 60
        if (estimate + 600) % 60 == 0 {
            XCTAssertNil(WorkoutPlanner.fewFit(items, askedMinutes: askedAtEdge, bank: byId))
        }
        XCTAssertEqual(WorkoutPlanner.fewFit(items, askedMinutes: askedAtEdge + 1, bank: byId), items.count)
        XCTAssertNil(WorkoutPlanner.fewFit(items, askedMinutes: (estimate + 599) / 60, bank: byId))
        XCTAssertNil(WorkoutPlanner.fewFit([], askedMinutes: 90, bank: byId), "nothing fits has its own state")
        let four = Array(repeating: try XCTUnwrap(items.first), count: 4)
        XCTAssertNil(WorkoutPlanner.fewFit(four, askedMinutes: 90, bank: byId), "4 rows never say it")
    }

    /// Over every focus, a sample of gear sets and skips: the line shows exactly when the rule says.
    func testTheRuleOverManyBuilds() {
        var shown = 0
        for gear in WorkoutBuilderFixture.allGearSets where gear.count <= 2 {
            for skipped in [Set<BodyArea>(), [.shoulder], [.knee, .lowerBack]] {
                for focus in WorkoutFocus.allCases {
                    for minutes in [20, 40, 90] {
                        let request = WorkoutRequest(minutes: minutes, gear: gear, focus: focus, skipped: skipped)
                        let items = build(request, seed: UInt64(minutes))
                        let few = WorkoutPlanner.fewFit(items, askedMinutes: minutes, bank: byId)
                        let expected = !items.isEmpty && items.count < 4
                            && minutes * 60 - WorkoutPlanner.estimateSeconds(items, bank: byId) > 600
                        XCTAssertEqual(few != nil, expected)
                        if few != nil { shown += 1 }
                    }
                }
            }
        }
        XCTAssertGreaterThan(shown, 0)
    }
}
