// Which of the strap's workout records are offered for review (decision 91c), where each walk starts
// (91a), the one notification (91e) and what a saved record becomes (91d). Pure rules, synthetic times.

import XCTest
import OpenCircuitKit
@testable import ZeppKit

final class StrapWorkoutKeepTests: XCTestCase {

    private let now = date(1_790_100_000)
    /// A 25-minute record that ended an hour before `now`.
    private var window: DateInterval { DateInterval(start: now.addingTimeInterval(-3600 - 1500), duration: 1500) }

    private func verdict(_ window: DateInterval, owned: Bool = true, history: [DateInterval] = [],
                         otherSourceHistory: [DateInterval] = [],
                         deleted: [DateInterval] = [], discarded: [DateInterval] = [], now: Date? = nil) -> HelioStrapWorkoutKeep.Verdict {
        HelioStrapWorkoutKeep.verdict(window: window, owned: owned, history: history,
                                      otherSourceHistory: otherSourceHistory, deleted: deleted,
                                      discarded: discarded, now: now ?? self.now)
    }

    func testAnOwnedSettledRecordOfTenMinutesOrMoreIsKept() {
        XCTAssertEqual(verdict(window), .keep)
    }

    func testTheTenMinuteRuleOnBothSidesOfTheBoundary() {
        let start = now.addingTimeInterval(-3600)
        XCTAssertEqual(verdict(DateInterval(start: start, duration: 600)), .keep, "exactly 10 min is kept")
        XCTAssertEqual(verdict(DateInterval(start: start, duration: 599)), .drop(.tooShort), "a second less is not")
    }

    func testARecordIsJudgedOnlyFiveMinutesAfterItEnds() {
        let start = now.addingTimeInterval(-2000)
        XCTAssertEqual(verdict(DateInterval(start: start, end: now.addingTimeInterval(-300))), .keep, "ended exactly 5 min ago")
        XCTAssertEqual(verdict(DateInterval(start: start, end: now.addingTimeInterval(-299))), .notYet)
        XCTAssertEqual(verdict(DateInterval(start: start, end: now.addingTimeInterval(600))), .notYet, "ends in the future")
        XCTAssertFalse(HelioStrapWorkoutKeep.Verdict.notYet.isFinal)
        XCTAssertTrue(HelioStrapWorkoutKeep.Verdict.drop(.tooShort).isFinal)
    }

    func testARecordOlderThanTwoDaysIsDropped() {
        let twoDays: TimeInterval = 2 * 86_400
        XCTAssertEqual(verdict(DateInterval(start: now.addingTimeInterval(-twoDays - 1500), end: now.addingTimeInterval(-twoDays))), .keep,
                       "ended exactly two days ago")
        XCTAssertEqual(verdict(DateInterval(start: now.addingTimeInterval(-twoDays - 1501), end: now.addingTimeInterval(-twoDays - 1))),
                       .drop(.tooOld))
    }

    func testARecordTheStrapDoesNotWhollyOwnIsDropped() {
        XCTAssertEqual(verdict(window, owned: false), .drop(.notOwned))
    }

    func testAnOverlapWithHistoryDeletedOrDiscardedDrops() {
        let inside = DateInterval(start: window.start.addingTimeInterval(600), duration: 60)
        let touching = DateInterval(start: window.end, duration: 600)
        let apart = DateInterval(start: window.end.addingTimeInterval(1), duration: 600)
        let wellApart = DateInterval(start: window.end.addingTimeInterval(20 * 60), duration: 600)
        XCTAssertEqual(verdict(window, history: [inside]), .drop(.inHistory))
        XCTAssertEqual(verdict(window, history: [touching]), .drop(.inHistory), "touching ends count, as the tombstones' do")
        XCTAssertEqual(verdict(window, history: [apart]), .drop(.inHistory),
                       "a second apart is the continuation shape: it used to be kept, and saving it duplicated the workout")
        XCTAssertEqual(verdict(window, history: [wellApart]), .keep)
        XCTAssertEqual(verdict(window, deleted: [inside]), .drop(.deleted))
        XCTAssertEqual(verdict(window, deleted: [apart]), .keep)
        XCTAssertEqual(verdict(window, discarded: [window]), .drop(.discarded))
        XCTAssertEqual(verdict(window, discarded: [apart]), .keep)
    }

    // MARK: Adjoining a workout already accounted for (the duplicate the owner hit)

    /// SHAPE A, the owner's own phone: OpenCircuit's indoor walk ended, and 1.5 s later the strap
    /// opened its own 48-minute record with the heart rate running straight on. `overlaps` is false
    /// across that gap, so the record was kept, announced, and saving it would have duplicated the
    /// workout in Apple Health. The mutant to watch: `adjoinGap` = 0 makes this `.keep`.
    func testTheStrapsOwnRecordStartingSecondsAfterOurWorkoutEndedIsDropped() {
        let ourWalk = DateInterval(start: now.addingTimeInterval(-4 * 3600), duration: 50 * 60 + 54.5)
        let continuation = DateInterval(start: ourWalk.end.addingTimeInterval(1.5), duration: 48 * 60)
        XCTAssertFalse(HelioStrapWorkoutKeep.overlaps(ourWalk, continuation), "1.5 s apart: no overlap at all")
        XCTAssertEqual(verdict(continuation, history: [ourWalk]), .drop(.inHistory))
    }

    func testTheAdjoinGapOnBothSidesOfTheBoundary() {
        let gap = HelioStrapWorkoutKeep.adjoinGap
        let ours = DateInterval(start: now.addingTimeInterval(-4 * 3600), duration: 1500)
        // Starting after our end.
        XCTAssertEqual(verdict(DateInterval(start: ours.end.addingTimeInterval(gap), duration: 1500), history: [ours]),
                       .drop(.inHistory), "exactly the gap after our end is still the same workout")
        XCTAssertEqual(verdict(DateInterval(start: ours.end.addingTimeInterval(gap + 1), duration: 1500), history: [ours]),
                       .keep, "a second past the gap is a new workout")
        // Ending before our start (the strap's record opened first).
        XCTAssertEqual(verdict(DateInterval(start: ours.start.addingTimeInterval(-1500 - 30), duration: 1500), history: [ours]),
                       .drop(.inHistory), "ending 30 s before our start")
        XCTAssertEqual(verdict(DateInterval(start: ours.start.addingTimeInterval(-1500 - gap), duration: 1500), history: [ours]),
                       .drop(.inHistory), "ending exactly the gap before our start")
        XCTAssertEqual(verdict(DateInterval(start: ours.start.addingTimeInterval(-1500 - gap - 1), duration: 1500), history: [ours]),
                       .keep)
    }

    /// The gap can't swallow a genuine second workout: a record 20 minutes after ours is kept.
    func testAGenuineSeparateWorkoutAfterOursIsStillKept() {
        let ours = DateInterval(start: now.addingTimeInterval(-5 * 3600), duration: 1500)
        let later = DateInterval(start: ours.end.addingTimeInterval(20 * 60), duration: 1500)
        XCTAssertEqual(verdict(later, history: [ours]), .keep)
    }

    /// SHAPE B: a workout another app recorded in Apple Health with the strap as its heart-rate
    /// source. The strap keeps its own record of it, and saving that duplicates the other app's
    /// workout. Dropped on overlap AND within the gap. Mutant: other-source windows ignored.
    func testARecordCoveredByAnotherAppsWorkoutInHealthIsDropped() {
        let theirs = DateInterval(start: window.start.addingTimeInterval(120), duration: 1200)
        XCTAssertEqual(verdict(window, otherSourceHistory: [theirs]), .drop(.inHealth))
        let adjoining = DateInterval(start: window.end.addingTimeInterval(90), duration: 1200)
        XCTAssertEqual(verdict(window, otherSourceHistory: [adjoining]), .drop(.inHealth),
                       "within the gap counts here too")
        let apart = DateInterval(start: window.end.addingTimeInterval(20 * 60), duration: 1200)
        XCTAssertEqual(verdict(window, otherSourceHistory: [apart]), .keep)
        XCTAssertEqual(verdict(window, otherSourceHistory: []), .keep, "nothing to dedupe against")
    }

    /// A deletion and a discard are the person's decision about ONE stretch, so they keep the exact
    /// `overlaps` test that `WorkoutTombstones.suppresses` uses — the gap must not widen them.
    func testADeletionOrDiscardIsNotWidenedByTheAdjoinGap() {
        let justBefore = DateInterval(start: window.start.addingTimeInterval(-600 - 1), duration: 600)
        XCTAssertFalse(HelioStrapWorkoutKeep.overlaps(justBefore, window))
        XCTAssertEqual(verdict(window, deleted: [justBefore]), .keep, "a deleted neighbour is not this record")
        XCTAssertEqual(verdict(window, discarded: [justBefore]), .keep)
        XCTAssertEqual(verdict(window, history: [justBefore]), .drop(.inHistory), "…but our own workout is")
    }

    /// `adjoinsOrOverlaps` is a widening of `overlaps`, not a replacement: at `gap: 0` the two agree
    /// on every ordering, including touching ends.
    func testAdjoinsOrOverlapsAtZeroGapIsExactlyOverlaps() {
        let a = DateInterval(start: now.addingTimeInterval(-3000), duration: 600)
        let cases = [a,
                     DateInterval(start: a.end, duration: 600),                              // touching
                     DateInterval(start: a.end.addingTimeInterval(1), duration: 600),         // a second apart
                     DateInterval(start: a.start.addingTimeInterval(-600), duration: 600),     // touching, before
                     DateInterval(start: a.start.addingTimeInterval(-601), duration: 600),
                     DateInterval(start: a.start.addingTimeInterval(60), duration: 60)]        // inside
        for b in cases {
            XCTAssertEqual(HelioStrapWorkoutKeep.adjoinsOrOverlaps(a, b, gap: 0), HelioStrapWorkoutKeep.overlaps(a, b))
            XCTAssertEqual(HelioStrapWorkoutKeep.adjoinsOrOverlaps(b, a, gap: 0), HelioStrapWorkoutKeep.overlaps(b, a))
            XCTAssertEqual(HelioStrapWorkoutKeep.adjoinsOrOverlaps(a, b), HelioStrapWorkoutKeep.adjoinsOrOverlaps(b, a),
                           "symmetric at the real gap too")
        }
        XCTAssertGreaterThan(HelioStrapWorkoutKeep.adjoinGap, 0, "the whole point: the gap is not zero")
        XCTAssertLessThan(HelioStrapWorkoutKeep.adjoinGap, HelioStrapWorkoutKeep.minimumDuration,
                          "shorter than the shortest record that can be offered, so two real workouts can't merge")
    }

    /// `covering` is the one rule `verdict` and the inbox's reconcile share; it names which list hit.
    func testCoveringNamesTheListThatCoveredTheWindow() {
        let touching = DateInterval(start: window.end.addingTimeInterval(1.5), duration: 600)
        XCTAssertNil(HelioStrapWorkoutKeep.covering(window, history: [], otherSourceHistory: [], deleted: [], discarded: []))
        XCTAssertEqual(HelioStrapWorkoutKeep.covering(window, history: [touching], otherSourceHistory: [],
                                                      deleted: [], discarded: []), .inHistory)
        XCTAssertEqual(HelioStrapWorkoutKeep.covering(window, history: [], otherSourceHistory: [touching],
                                                      deleted: [], discarded: []), .inHealth)
        XCTAssertEqual(HelioStrapWorkoutKeep.covering(window, history: [], otherSourceHistory: [],
                                                      deleted: [window], discarded: []), .deleted)
        XCTAssertEqual(HelioStrapWorkoutKeep.covering(window, history: [], otherSourceHistory: [],
                                                      deleted: [], discarded: [window]), .discarded)
    }

    // MARK: Ownership (decision 28) through the real log

    func testOwnershipOfOnlyPartOfTheWindowDrops() {
        let family = DeviceOwnershipLog.Family.zeppOS
        let switchInside = DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: window.start.addingTimeInterval(-86_400)),
                                                        .init(family: .ringConn, since: window.start.addingTimeInterval(600))])
        let strapLater = DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: window.start.addingTimeInterval(60))])
        let strapBefore = DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: window.start)])
        XCTAssertEqual(verdict(window, owned: switchInside.ownsWholly(family, from: window.start, to: window.end)), .drop(.notOwned))
        XCTAssertEqual(verdict(window, owned: strapLater.ownsWholly(family, from: window.start, to: window.end)), .drop(.notOwned))
        XCTAssertEqual(verdict(window, owned: strapBefore.ownsWholly(family, from: window.start, to: window.end)), .keep)
    }

    // MARK: Where the walk starts and how its cursor moves

    func testTheFirstWalkStartsTwoDaysBackAndLaterOnesAtTheCursor() {
        XCTAssertEqual(HelioWorkoutWalkPlan.since(cursor: nil, now: now, notBefore: nil), now.addingTimeInterval(-2 * 86_400))
        let cursor = now.addingTimeInterval(-3600)
        XCTAssertEqual(HelioWorkoutWalkPlan.since(cursor: cursor, now: now, notBefore: nil), cursor)
        XCTAssertEqual(HelioWorkoutWalkPlan.since(cursor: now.addingTimeInterval(-9 * 86_400), now: now, notBefore: nil),
                       now.addingTimeInterval(-2 * 86_400), "never more than two days back")
        XCTAssertEqual(HelioWorkoutWalkPlan.since(cursor: nil, now: now, notBefore: now.addingTimeInterval(-600)),
                       now.addingTimeInterval(-600), "never before the strap's ownership start")
        XCTAssertEqual(HelioWorkoutWalkPlan.since(cursor: date(1_790_000_000.75), now: now, notBefore: nil), date(1_790_000_000),
                       "whole seconds")
    }

    func testTheCursorStopsBeforeAFailedOrUnsettledRecord() {
        var cursor = HelioWorkoutWalkCursor(previous: date(100))
        cursor.judged(start: date(200), final: true)
        cursor.judged(start: date(300), final: true)
        XCTAssertEqual(cursor.cursor, date(300))
        cursor.failed()
        cursor.judged(start: date(400), final: true)
        XCTAssertEqual(cursor.cursor, date(300), "a record after a failed round doesn't move it")

        var unsettled = HelioWorkoutWalkCursor(previous: nil)
        unsettled.judged(start: date(200), final: false)
        unsettled.judged(start: date(300), final: true)
        XCTAssertNil(unsettled.cursor)

        var never = HelioWorkoutWalkCursor(previous: date(500))
        never.judged(start: date(400), final: true)
        XCTAssertEqual(never.cursor, date(500), "never backwards")
    }

    // MARK: The notification

    func testANewRecordIsAnnouncedOnceAndNeverAfterADay() {
        let start = now.addingTimeInterval(-7200)
        let end = now.addingTimeInterval(-3600)
        XCTAssertTrue(HelioStrapWorkoutAnnouncement.shouldAnnounce(start: start, end: end, announced: [], now: now))
        XCTAssertFalse(HelioStrapWorkoutAnnouncement.shouldAnnounce(start: start, end: end, announced: [start], now: now))
        let dayOld = now.addingTimeInterval(-86_400)
        XCTAssertTrue(HelioStrapWorkoutAnnouncement.shouldAnnounce(start: dayOld.addingTimeInterval(-900), end: dayOld, announced: [], now: now))
        XCTAssertFalse(HelioStrapWorkoutAnnouncement.shouldAnnounce(start: dayOld.addingTimeInterval(-901), end: dayOld.addingTimeInterval(-1),
                                                                    announced: [], now: now))
    }

    // MARK: What a saved record becomes

    func testASavedRecordKeepsItsWindowKcalHeartRateAndSport() throws {
        let start = date(1_790_000_000)
        var readings = (0..<1500).map { ZeppWorkoutHeartRate(time: start.addingTimeInterval(TimeInterval($0)), bpm: 100 + $0 % 40) }
        readings.append(readings[10])   // a duplicate instant
        let record = ZeppWorkoutRecord(summary: try ZeppWorkoutSummary.parse(WorkoutRecordParserTests.exampleN), heartRate: readings)
        let zones = HeartRateZones(percentOfMax: 190)
        let summary = HelioStrapWorkoutImport.summary(record, sport: .pickleball, zones: zones)
        XCTAssertEqual(summary.summary.sport, .pickleball)
        XCTAssertEqual(summary.summary.startDate, start)
        XCTAssertEqual(summary.summary.endDate, start.addingTimeInterval(1500))
        XCTAssertEqual(summary.activeSeconds, 1500)
        XCTAssertEqual(summary.summary.estimatedActiveKcal, 150, "the strap's 16.1")
        XCTAssertEqual(summary.summary.avgHR, 110, "the strap's 19.1")
        XCTAssertEqual(summary.summary.maxHR, 130)
        XCTAssertEqual(summary.summary.hrSampleCount, 1500)
        XCTAssertNil(summary.summary.distanceMeters)
        XCTAssertFalse(summary.summary.hasRoute)
        XCTAssertTrue(summary.pauses.isEmpty)
        XCTAssertGreaterThan(summary.summary.zoneBreakdown.totalZoneSeconds, 0)

        let samples = HelioStrapWorkoutImport.samples(record)
        XCTAssertEqual(samples.count, 1500)
        XCTAssertEqual(samples.first, HRSample(bpm: 100, start: start, end: start.addingTimeInterval(1)))
        XCTAssertTrue(samples.allSatisfy { $0.end <= start.addingTimeInterval(1500) })
    }

    func testWithoutTheSummarysHeartRateTheReadingsGiveIt() throws {
        let start = date(1_790_000_000)
        let parsed = try ZeppWorkoutSummary.parse(WorkoutFixture.summary(start: 1_790_000_000, duration: 900, kcal: nil, hr: nil))
        let record = ZeppWorkoutRecord(summary: parsed, heartRate: [ZeppWorkoutHeartRate(time: start, bpm: 100),
                                                                    ZeppWorkoutHeartRate(time: start.addingTimeInterval(1), bpm: 110)])
        let summary = HelioStrapWorkoutImport.summary(record, sport: .other, zones: HeartRateZones(percentOfMax: 190))
        XCTAssertEqual(summary.summary.avgHR, 105)
        XCTAssertEqual(summary.summary.maxHR, 110)
        XCTAssertNil(summary.summary.estimatedActiveKcal, "no kcal is invented")
    }
}
