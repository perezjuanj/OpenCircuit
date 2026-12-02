import XCTest
import OpenCircuitKit
@testable import ZeppKit

// Decision 104a/104e: the pure rules. The production path is pinned by the app's
// `StrapNightDemoteTests`; these pin each condition's edge. Synthetic times in a fixed UTC zone.
final class HelioNightPromotionTests: XCTestCase {
    private let utc = TimeZone(identifier: "UTC")!
    private let midnight = Date(timeIntervalSince1970: 1_789_862_400)   // 2026-09-20T00:00:00Z

    private func h(_ hours: Double) -> Date { midnight.addingTimeInterval(hours * 3600) }

    /// A sleep from `start` to `end` (hours), asleep throughout except `awake` hours at its start, and an
    /// in-bed layer from `inBedFrom` (a lead-in) when given.
    private func night(_ start: Double, _ end: Double, awake: Double = 0, inBedFrom: Double? = nil) -> HelioSleepSelection.Night {
        var segments = [SleepSegment(start: h(inBedFrom ?? start), end: h(end), stage: .inBed)]
        if awake > 0 { segments.append(SleepSegment(start: h(start), end: h(start + awake), stage: .awake)) }
        segments.append(SleepSegment(start: h(start + awake), end: h(end), stage: .asleepCore))
        return HelioSleepSelection.Night(segments: segments, window: DateInterval(start: h(inBedFrom ?? start), end: h(end)),
                                         strapScore: nil, recordedTimeZone: utc)
    }

    func testALaterLongerDisjointSleepOfTheSameKeyEndingInTheWakeWindowIsPromoted() {
        XCTAssertEqual(HelioSleepSelection.promotion(of: night(2.5, 8), over: night(-1, 0.5)), .promote)
    }

    func testTouchingEdgesAreNoOverlapButSharedTimeIs() {
        XCTAssertEqual(HelioSleepSelection.promotion(of: night(0.5, 8), over: night(-1, 0.5)), .promote, "touching")
        XCTAssertEqual(HelioSleepSelection.promotion(of: night(0.5 - 1.0 / 60, 8), over: night(-1, 0.5)), .overlaps)
    }

    func testAnotherNightKeyOrAnEndPastTheWakeWindowIsNotPromoted() {
        // The written sleep ended before midnight: the day before's key.
        XCTAssertEqual(HelioSleepSelection.promotion(of: night(2.5, 8), over: night(-3, -1)), .otherNightKey)
        // Ending at noon is outside the key's wake window (28d); 11:59 is inside.
        XCTAssertEqual(HelioSleepSelection.promotion(of: night(4, 12), over: night(-1, 0.5)), .endsOutsideWakeWindow)
        XCTAssertEqual(HelioSleepSelection.promotion(of: night(4, 12 - 1.0 / 60), over: night(-1, 0.5)), .promote)
    }

    func testOnlyLongerAsleepWinsNeverTheEnvelope() {
        XCTAssertEqual(HelioSleepSelection.promotion(of: night(3, 4.5), over: night(-1, 0.5)), .notLonger, "equal")
        XCTAssertEqual(HelioSleepSelection.promotion(of: night(3, 4.5 + 1.0 / 60), over: night(-1, 0.5)), .promote, "a minute more")
        // A long in-bed envelope (a lead-in) or awake time doesn't make it longer.
        XCTAssertEqual(HelioSleepSelection.promotion(of: night(3, 4, inBedFrom: 1), over: night(-1, 0.5)), .notLonger)
        XCTAssertEqual(HelioSleepSelection.promotion(of: night(2, 5, awake: 2), over: night(-1, 0.5)), .notLonger)
    }

    func testTheRehealCursorIsTheDayBeforeTheOldestKeyBoundedByTheWindowAndOwnership() {
        let key = h(0), now = h(48)
        let planned = h(24)
        XCTAssertEqual(HelioFetchPlan.sleepRehealCursor(nightKeys: [key, h(24)], plannedSince: planned, now: now, notBefore: nil), h(-24))
        XCTAssertNil(HelioFetchPlan.sleepRehealCursor(nightKeys: [key], plannedSince: h(-24), now: now, notBefore: nil),
                     "the plan already starts there")
        XCTAssertEqual(HelioFetchPlan.sleepRehealCursor(nightKeys: [key], plannedSince: planned, now: now, notBefore: h(-2).addingTimeInterval(30)),
                       h(-2).addingTimeInterval(60), "never before the ownership start, rounded up to its minute")
        XCTAssertNil(HelioFetchPlan.sleepRehealCursor(nightKeys: [key], plannedSince: planned, now: now, notBefore: h(24)),
                     "a night wholly before the ownership start")
        XCTAssertNil(HelioFetchPlan.sleepRehealCursor(nightKeys: [key], plannedSince: h(31 * 24), now: h(31 * 24 + 12), notBefore: nil),
                     "past the plan's 30-day reach")
        XCTAssertNil(HelioFetchPlan.sleepRehealCursor(nightKeys: [], plannedSince: planned, now: now, notBefore: nil))
    }
}
