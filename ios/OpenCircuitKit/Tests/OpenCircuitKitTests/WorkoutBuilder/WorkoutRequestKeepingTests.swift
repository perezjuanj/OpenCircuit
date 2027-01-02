import XCTest
@testable import OpenCircuitKit

/// Review S2/N3 of part 1: a late text-box answer never overrides a choice the person made while it
/// was read. Pinned here in the fast suite (the app's editor tests run it too, but only signed).
final class WorkoutRequestKeepingTests: XCTestCase {
    private let asked = WorkoutRequest(minutes: 40, gear: [.dumbbells], focus: .fullBody, skipped: [], effort: .normal)

    func testEveryFieldThePersonChangedStaysAsTheySetIt() {
        let reply = WorkoutRequest(minutes: 30, gear: [.bands], focus: .core, skipped: [.wrist], effort: .harder)
        let theirs = WorkoutRequest(minutes: 60, gear: [.kettlebell], focus: .upperBody, skipped: [.knee], effort: .easier)
        XCTAssertEqual(reply.keeping(changesFrom: asked, to: theirs), theirs)
        XCTAssertEqual(reply.keeping(Set(WorkoutRequest.Field.allCases), from: theirs), theirs)
    }

    func testFieldsThePersonLeftAloneComeFromTheReply() {
        let reply = WorkoutRequest(minutes: 30, gear: [.bands], focus: .core, skipped: [.wrist], effort: .harder)
        XCTAssertEqual(reply.keeping(changesFrom: asked, to: asked), reply)
        XCTAssertEqual(reply.keeping([], from: asked), reply)
    }

    /// One field at a time, for each field: only that one is kept.
    func testEachFieldIsKeptOnItsOwn() {
        let reply = WorkoutRequest(minutes: 30, gear: [.bands], focus: .core, skipped: [.wrist], effort: .harder)
        var theirs = asked
        theirs.minutes = 75
        XCTAssertEqual(reply.keeping(changesFrom: asked, to: theirs).minutes, 75)
        XCTAssertEqual(reply.keeping(changesFrom: asked, to: theirs).focus, .core)
        theirs = asked
        theirs.gear = []
        XCTAssertEqual(reply.keeping(changesFrom: asked, to: theirs).gear, [], "no equipment is a choice")
        XCTAssertEqual(reply.keeping(changesFrom: asked, to: theirs).minutes, 30)
        theirs = asked
        theirs.focus = .pull
        XCTAssertEqual(reply.keeping(changesFrom: asked, to: theirs).focus, .pull)
        XCTAssertEqual(reply.keeping(changesFrom: asked, to: theirs).skipped, [.wrist])
        theirs = asked
        theirs.skipped = [.knee, .hip]
        XCTAssertEqual(reply.keeping(changesFrom: asked, to: theirs).skipped, [.knee, .hip])
        XCTAssertEqual(reply.keeping(changesFrom: asked, to: theirs).effort, .harder)
        theirs = asked
        theirs.effort = .easier
        XCTAssertEqual(reply.keeping(changesFrom: asked, to: theirs).effort, .easier)
        XCTAssertEqual(reply.keeping(changesFrom: asked, to: theirs).gear, [.bands])
    }

    /// N3: 40 -> 45 -> 40 while reading is still a choice; end states alone can't see it.
    func testAChoiceChangedAndChangedBackStillCounts() {
        let reply = WorkoutRequest(minutes: 30, gear: [.dumbbells], focus: .fullBody, skipped: [], effort: .normal)
        XCTAssertEqual(asked.changedFields(to: asked), [], "end states see nothing")
        XCTAssertEqual(reply.keeping([.minutes], from: asked).minutes, 40)
    }

    func testChangedFieldsNamesExactlyTheDifferences() {
        var other = asked
        XCTAssertEqual(asked.changedFields(to: other), [])
        other.skipped = [.ankle]
        other.effort = .harder
        XCTAssertEqual(asked.changedFields(to: other), [.skipped, .effort])
        XCTAssertEqual(other.changedFields(to: asked), [.skipped, .effort])
        other = WorkoutRequest(minutes: 90, gear: nil, focus: .core, skipped: [.neck], effort: .easier)
        XCTAssertEqual(asked.changedFields(to: other), Set(WorkoutRequest.Field.allCases))
    }

    /// The reply's own skipped areas survive when the person changed something else.
    func testAReplysSkippedAreasSurviveAnotherChoice() {
        let reading = WorkoutRequestReading(skipped: [.shoulder])
        var theirs = asked
        theirs.focus = .lowerBody
        let merged = reading.applied(to: theirs).keeping(changesFrom: asked, to: theirs)
        XCTAssertEqual(merged.skipped, [.shoulder])
        XCTAssertEqual(merged.focus, .lowerBody)
    }
}
