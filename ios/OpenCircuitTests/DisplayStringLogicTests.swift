import XCTest
@testable import OpenCircuit
import OpenCircuitKit

/// #397 (S5): logic decides on states, never on display words. Each check runs with every catalog
/// lookup marked (`CatalogLookupMarker`), which is what a translation looks like to string comparisons.
final class DisplayStringLogicTests: XCTestCase {
    @MainActor func testTheStrapCardHidesTheRoutineStatusWhateverItsWords() {
        let routine = HelioSyncResult()
        var failed = HelioSyncResult(); failed.roundsFailed = 2
        CatalogLookupMarker.run {
            let routineText = HelioSession.status(for: routine)
            XCTAssertTrue(CatalogLookupMarker.isMarked(routineText))
            XCTAssertNil(HelioConnectionCard.extraStatusLine(status: routineText, routine: HelioSession.isRoutine(routine),
                                                             lastSyncAt: Date()))
            let failedText = HelioSession.status(for: failed)
            XCTAssertEqual(HelioConnectionCard.extraStatusLine(status: failedText, routine: HelioSession.isRoutine(failed),
                                                               lastSyncAt: Date()), failedText)
        }
        XCTAssertNil(HelioConnectionCard.extraStatusLine(status: "Syncing…", routine: false, lastSyncAt: nil))
    }

    func testRecoveryHeadlineSaysNotMeasuredWhateverItsWords() {
        let none = HeartRateRecovery.Outcome(peak: nil, oneMinute: .notMeasured(.noWorkoutHeartRate),
                                             twoMinutes: .notMeasured(.noWorkoutHeartRate))
        let headline = CatalogLookupMarker.run { HeartRateRecoveryText.headline(none) }
        XCTAssertTrue(headline.contains("not measured"), headline)
        XCTAssertFalse(headline.contains("Not measured"), headline)
        XCTAssertEqual(HeartRateRecoveryText.headline(none), "Heart rate recovery: not measured")
    }

    @MainActor func testTheLiveReadoutSpeaksItsUnitWhateverTheSymbol() {
        let spoken = CatalogLookupMarker.run {
            LiveVitalReadout.accessibilityText(value: 72, unit: .beatsPerMinute, range: nil)
        }
        XCTAssertTrue(spoken.contains("beats per minute"), spoken)
        XCTAssertEqual(LiveVitalReadout.accessibilityText(value: 72, unit: .beatsPerMinute, range: nil), "72 beats per minute")
        XCTAssertEqual(LiveVitalReadout.accessibilityText(value: 97, unit: .percent, range: 95...98), "97 percent, 95 to 98 so far")
    }
}
