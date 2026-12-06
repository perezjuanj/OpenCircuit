import XCTest
import OpenCircuitKit
@testable import OpenCircuit

/// The stale-history warning's evidence (#447): which drains count, and that newer epochs reset the
/// count even when the drain that brought them was cut off before the ring's end signal.
final class RecorderStallEvidenceAppTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!
    private let now = Date(timeIntervalSince1970: 1_788_000_000)

    override func setUp() {
        super.setUp()
        suite = "recorder-stall-evidence.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func store(_ ring: String) -> EpochArchiveStore { EpochArchiveStore(namespace: ring, defaults) }

    private func verdict(_ s: EpochArchiveStore) -> RecorderStall.Verdict {
        RecorderStall.verdict(newestEpochAt: s.archiveHeadAt, completedDrainsSinceHeadMoved: s.unmovedCompletedDrains,
                              isCharging: false, now: now)
    }

    func testAnInterruptedDrainThatBroughtNewerEpochsResetsTheCount() {
        let head = now.addingTimeInterval(-3 * 3600)
        let s = store("ring-reset")
        s.noteEpochDrain(headAt: head, completed: true)
        s.noteEpochDrain(headAt: head, completed: true)
        s.noteEpochDrain(headAt: head, completed: true)
        XCTAssertEqual(s.unmovedCompletedDrains, 2)

        s.noteEpochDrain(headAt: head.addingTimeInterval(150), completed: false)
        XCTAssertEqual(s.unmovedCompletedDrains, 0, "newer epochs reset the count without an end signal")
        XCTAssertEqual(s.archiveHeadAt, head.addingTimeInterval(150))
    }

    func testAnInterruptedDrainWithOnlyOlderEpochsNeitherResetsNorCounts() {
        let head = now.addingTimeInterval(-3 * 3600)
        let s = store("ring-stale")
        s.noteEpochDrain(headAt: head, completed: true)
        s.noteEpochDrain(headAt: head, completed: true)
        XCTAssertEqual(s.unmovedCompletedDrains, 1)

        s.noteEpochDrain(headAt: head.addingTimeInterval(-150), completed: false)
        s.noteEpochDrain(headAt: head, completed: false)
        XCTAssertEqual(s.unmovedCompletedDrains, 1)
        XCTAssertEqual(s.archiveHeadAt, head)
    }

    func testARingThatStoppedRecordingStillWarnsAfterTwoEndedEmptyDrains() {
        let head = now.addingTimeInterval(-3 * 3600)
        var ended = HistoryChannelTrace(label: "all-day", channel: 0x03)
        ended.sawSyncAck = true; ended.endMarkerCount = 1; ended.exitReason = .endMarker
        let s = store("ring-stall")
        s.noteEpochDrain(headAt: head, completed: true)
        s.noteEpochDrain(headAt: head, completed: RecorderStall.countsAsCompletedDrain(ended))
        XCTAssertEqual(verdict(s), .unknownNotDrained)
        s.noteEpochDrain(headAt: head, completed: RecorderStall.countsAsCompletedDrain(ended))
        XCTAssertEqual(verdict(s), .stalled(since: head))
    }

    /// The app feeds the store through the Kit predicate, not an inline outcome filter, and only for
    /// the channels that carry epochs (a sport drain would manufacture a stall on every workout sync).
    func testTheDrainEvidenceGoesThroughTheEndSignalPredicate() throws {
        let source = PointerWalkTripwire.stripComments(
            try String(contentsOf: PointerWalkTripwire.appRoot.appendingPathComponent("BLE/RingSession.swift"), encoding: .utf8))
        let body = try XCTUnwrap(PointerWalkTripwire.body(of: "noteDrainForStallEvidence", in: source))
        let lines = body.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        XCTAssertTrue(lines.contains(
            "epochArchiveStore.noteEpochDrain(headAt: captured, completed: RecorderStall.countsAsCompletedDrain(trace))"))
        XCTAssertFalse(body.contains(".outcome"), "no inline outcome filter next to the predicate")
        XCTAssertFalse(body.contains("sportStep"), "sport drains never count")
        XCTAssertEqual(source.components(separatedBy: "noteEpochDrain(").count - 1, 1, "one feeding site")
    }
}
