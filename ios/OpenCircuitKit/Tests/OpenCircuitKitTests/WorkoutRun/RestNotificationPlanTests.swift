import XCTest
@testable import OpenCircuitKit

/// Decision 132i over the run: once per rest, cancelled on skip, change, pause, end or undo, and at
/// most one pending at any moment.
final class RestNotificationPlanTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    /// A fake notification centre driven exactly as the app drives the real one.
    private struct Centre {
        var pending: Date?
        var scheduled = 0
        var cancelled = 0
        mutating func follow(_ old: Date?, _ new: Date?) {
            let change = RestNotificationPlan.change(from: old, to: new)
            if change.cancel { pending = nil; cancelled += 1 }
            if let date = change.schedule { XCTAssertNil(pending, "at most one"); pending = date; scheduled += 1 }
        }
    }

    private func makeRun() -> WorkoutRun {
        let item = WorkoutItem(exerciseId: "a", savedName: "A", sets: 4, reps: 10, holdSeconds: nil, restSeconds: 60)
        return WorkoutRun(rows: [.init(item: item, name: "A", perSide: false)])
    }

    private func step(_ r: inout WorkoutRun, _ c: inout Centre, _ action: (inout WorkoutRun) -> Void) {
        let old = r.restNotificationDate
        action(&r)
        c.follow(old, r.restNotificationDate)
    }

    func testScheduledOncePerRest() {
        var r = makeRun(), c = Centre()
        step(&r, &c) { $0.logSet(at: t0) }
        XCTAssertEqual(c.pending, t0.addingTimeInterval(60))
        for s in stride(from: 1.0, to: 59, by: 1) { step(&r, &c) { $0.tick(now: t0.addingTimeInterval(s)) } }
        XCTAssertEqual(c.scheduled, 1)
        step(&r, &c) { $0.tick(now: t0.addingTimeInterval(60)) }
        XCTAssertEqual(c.scheduled, 1)
        XCTAssertEqual(c.cancelled, 1, "the delivered one is cleared when the rest ends")
    }

    func testCancelledOnSkipChangePauseEndAndUndo() {
        var r = makeRun(), c = Centre()
        step(&r, &c) { $0.logSet(at: t0) }
        step(&r, &c) { $0.skipRest(at: t0.addingTimeInterval(5)) }
        XCTAssertNil(c.pending, "skip")
        step(&r, &c) { $0.logSet(at: t0.addingTimeInterval(10)) }
        step(&r, &c) { $0.adjustRest(by: 15, at: t0.addingTimeInterval(11)) }
        XCTAssertEqual(c.pending, t0.addingTimeInterval(85), "change: moved")
        step(&r, &c) { $0.pause(at: t0.addingTimeInterval(12)) }
        XCTAssertNil(c.pending, "pause")
        step(&r, &c) { $0.resume(at: t0.addingTimeInterval(20)) }
        XCTAssertEqual(c.pending, t0.addingTimeInterval(93), "resumed: the rest runs again")
        step(&r, &c) { _ = $0.undo(at: t0.addingTimeInterval(21)) }
        XCTAssertNil(c.pending, "undo")
        step(&r, &c) { $0.logSet(at: t0.addingTimeInterval(30)) }
        // End: the app drops the run; the date becomes nil.
        let old = r.restNotificationDate
        c.follow(old, nil)
        XCTAssertNil(c.pending, "end")
    }

    func testNoChangeNoCall() {
        XCTAssertEqual(RestNotificationPlan.change(from: nil, to: nil), .init(cancel: false, schedule: nil))
        XCTAssertEqual(RestNotificationPlan.change(from: t0, to: t0), .init(cancel: false, schedule: nil))
        XCTAssertEqual(RestNotificationPlan.change(from: nil, to: t0), .init(cancel: false, schedule: t0))
        XCTAssertEqual(RestNotificationPlan.change(from: t0, to: nil), .init(cancel: true, schedule: nil))
    }
}
