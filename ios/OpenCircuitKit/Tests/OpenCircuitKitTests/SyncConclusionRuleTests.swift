import XCTest
@testable import OpenCircuitKit

/// `SyncConclusionRule`: the dashboard's `session?.syncing` observers may treat ONLY a
/// true → false transition as a finished history sync. The optional projection also changes
/// when the session OBJECT is swapped (every connect/restore rebuilds it; every teardown nils
/// it), and recording those lifecycle flips wrote one failed "session replaced — no drain ran"
/// activity row per healthy background connect — the whole overnight log of a build-114 tester
/// export, whose drains the quiet gate held before `syncing` ever flipped.
final class SyncConclusionRuleTests: XCTestCase {

    func testADrainFinishingOnTheLiveSessionConcludes() {
        XCTAssertTrue(SyncConclusionRule.concluded(previous: true, current: false))
    }

    /// #188's designed case still records: a session torn down and replaced mid-sync inside one
    /// main-actor turn is observed as true → false, and the fresh session's empty drain traces
    /// make the recorder emit the genuine "session replaced" failure row.
    func testAMidSyncSwapIsObservedAsTrueToFalseAndStillConcludes() {
        XCTAssertTrue(SyncConclusionRule.concluded(previous: true, current: false))
    }

    /// A fresh session installed where none was (nil → false): every background wake, since the
    /// bounded read's teardown re-arms a standing reconnect. Lifecycle, not an outcome.
    func testAFreshSessionInstalledWhereNoneWasIsNotAnOutcome() {
        XCTAssertFalse(SyncConclusionRule.concluded(previous: nil, current: false))
    }

    func testASyncStartingIsNotAnOutcome() {
        XCTAssertFalse(SyncConclusionRule.concluded(previous: false, current: true))
        XCTAssertFalse(SyncConclusionRule.concluded(previous: nil, current: true))
    }

    /// A teardown mid-sync (link dropped) is observed as true → nil and records nothing — the
    /// interruption's evidence is the drain trace (`.cancelled`/`.linkDown`), not an activity row.
    func testATeardownToNilIsNotAnOutcome() {
        XCTAssertFalse(SyncConclusionRule.concluded(previous: true, current: nil))
        XCTAssertFalse(SyncConclusionRule.concluded(previous: false, current: nil))
        XCTAssertFalse(SyncConclusionRule.concluded(previous: nil, current: nil))
    }
}
