// Decision 136 (#278): a strap night starts at its first evening sleep when the wearer stayed in bed.
// Every minute, night, heart rate and step count here is synthetic: spans on round minutes, round beats
// per minute, nights wholly in the past.

import XCTest
import OpenCircuitKit
@testable import ZeppKit

/// 2026-09-30T00:00:00Z: minute 1440 of every span below is this midnight (UTC).
private let reference: TimeInterval = 1_790_726_400

/// Minute `m` counted from the midnight before `reference`: 1260 is 21:00 the evening before.
private func at(_ m: Int) -> Date { date(reference - 86_400 + TimeInterval(m) * 60) }

private let utcZone = TimeZone(identifier: "UTC")!

/// The night's sleeping level in these fixtures.
private let sleeping: Double = 60

private func beats(_ from: Int, _ to: Int, _ bpm: Double = sleeping) -> [HelioInBedLeadIn.HeartRateMinute] {
    (from..<to).map { HelioInBedLeadIn.HeartRateMinute(time: at($0), bpm: bpm) }
}

private func stepsAt(_ m: Int, _ count: Int) -> HelioInBedLeadIn.StepMinute {
    HelioInBedLeadIn.StepMinute(start: at(m), end: at(m + 1), steps: count)
}

final class HelioEveningJoinTests: XCTestCase {
    private typealias Join = HelioEveningJoin
    private typealias Night = HelioSleepSelection.Night

    /// The record: 23:30 to 06:30.
    private let bed = 1410, wake = 1830

    private func record(_ from: Int, _ to: Int, zone: TimeZone? = utcZone) -> Night {
        Night(segments: [SleepSegment(start: at(from), end: at(to), stage: .inBed),
                         SleepSegment(start: at(from), end: at(to), stage: .asleepCore)],
              window: DateInterval(start: at(from), end: at(to)), strapScore: 80, recordedTimeZone: zone)
    }

    /// An activity sleep block over `from ..< to` (decision 73b's shape).
    private func block(_ from: Int, _ to: Int, zone: TimeZone? = utcZone) -> Night {
        Night(segments: [SleepSegment(start: at(from), end: at(to), stage: .inBed),
                         SleepSegment(start: at(from), end: at(to), stage: HelioSleepSelection.activityBlockStage)],
              window: DateInterval(start: at(from), end: at(to)), strapScore: nil, recordedTimeZone: zone)
    }

    /// The night's own heart rate after its first sleep minute, at the sleeping level.
    private var nightBeats: [HelioInBedLeadIn.HeartRateMinute] { beats(bed, bed + 60) }

    private func join(_ parts: [Night], gap: [HelioInBedLeadIn.HeartRateMinute], steps: [HelioInBedLeadIn.StepMinute] = [],
                      night: Night? = nil, blockers: [DateInterval] = [], ownedSince: Date = .distantPast) -> Join.Result {
        Join.join(night ?? record(bed, wake), candidates: parts, blockers: blockers, ownedSince: ownedSince,
                  heartRate: gap + nightBeats, steps: steps)
    }

    private func startMinute(_ result: Join.Result) -> Int {
        Int((result.night.window.start.timeIntervalSince(at(0)) / 60).rounded())
    }

    private func asleepMinutes(_ result: Join.Result) -> Int {
        Int((SleepStaging.totalAsleep(result.night.segments) / 60).rounded())
    }

    // MARK: Field shapes

    /// A first part of 60 min, a 90 min still gap at the sleeping level, then the record: one night from
    /// the first part, the gap one generic-sleep segment inside the part's in-bed span.
    func testAStillGapAtSleepingLevelJoinsTheFirstPartAsSleep() {
        let result = join([block(1260, 1320)], gap: beats(1320, bed))
        XCTAssertEqual(startMinute(result), 1260)
        XCTAssertEqual(result.night.window.end, at(wake))
        XCTAssertEqual(asleepMinutes(result), 60 + 90 + 420)
        XCTAssertEqual(result.counts, Join.Counts(joinedAsleep: 1))
        XCTAssertTrue(result.night.segments.contains(SleepSegment(start: at(1320), end: at(bed), stage: HelioSleepSelection.activityBlockStage)))
        XCTAssertEqual(result.night.inBedSpans, [DateInterval(start: at(1260), end: at(bed)), DateInterval(start: at(bed), end: at(wake))])
        XCTAssertEqual(result.night.strapScore, 80)
        XCTAssertEqual(result.night.recordedTimeZone, utcZone)
    }

    /// Calm but a little above the sleeping level: joined, awake in bed (no segment from the join; the
    /// awake fill covers it later).
    func testAGapAboveTheSleepingMarginJoinsAsAwake() {
        let result = join([block(1260, 1320)], gap: beats(1320, bed, sleeping + 8))
        XCTAssertEqual(startMinute(result), 1260)
        XCTAssertEqual(asleepMinutes(result), 60 + 420)
        XCTAssertEqual(result.counts, Join.Counts(joinedAwake: 1))
        XCTAssertEqual(result.night.inBedSpans, [DateInterval(start: at(1260), end: at(1320)), DateInterval(start: at(bed), end: at(wake))])
    }

    /// A trip out of bed 10 min before the record: the night stays split.
    func testATripOutOfBedInTheGapKeepsItSplit() {
        let result = join([block(1260, 1320)], gap: beats(1320, bed), steps: [stepsAt(bed - 10, 30)])
        XCTAssertEqual(result.night, record(bed, wake))
        XCTAssertEqual(result.counts, Join.Counts(notJoined: 1))
    }

    /// An evening doze two hours before bed with walking and a raised heart rate between: stays a nap.
    func testAnEveningDozeWithWalkingBetweenStaysApart() {
        let gap = beats(1230, 1290, 90) + beats(1290, bed)
        let result = join([block(1170, 1230)], gap: gap, steps: [stepsAt(1250, 40)])
        XCTAssertEqual(result.night, record(bed, wake))
        XCTAssertEqual(result.counts, Join.Counts(notJoined: 1))
    }

    /// Two evening parts before one record: the chain joins both, each judged with the night's own level.
    func testTwoEveningPartsChainWithTheNightsLevel() {
        let parts = [block(1140, 1180), block(1260, 1320)]
        let both = join(parts, gap: beats(1180, 1260) + beats(1320, bed))
        XCTAssertEqual(startMinute(both), 1140)
        XCTAssertEqual(both.counts, Join.Counts(joinedAsleep: 2))
        // A step burst between the two parts: only the nearer one joins.
        let one = join(parts, gap: beats(1180, 1260) + beats(1320, bed), steps: [stepsAt(1200, 30)])
        XCTAssertEqual(startMinute(one), 1260)
        XCTAssertEqual(one.counts, Join.Counts(joinedAsleep: 1, notJoined: 1))
        // The level is the night's: a gap between the parts at the parts' own (higher) level is awake.
        let higher = join(parts, gap: beats(1180, 1260, sleeping + 10) + beats(1320, bed))
        XCTAssertEqual(higher.counts, Join.Counts(joinedAsleep: 1, joinedAwake: 1))
    }

    // MARK: Boundaries

    func testTenStepsInOneMinuteEndsTheWalkAndNineDoNot() {
        XCTAssertEqual(join([block(1260, 1320)], gap: beats(1320, bed), steps: [stepsAt(1360, 10)]).counts, Join.Counts(notJoined: 1))
        XCTAssertEqual(join([block(1260, 1320)], gap: beats(1320, bed), steps: [stepsAt(1360, 9)]).counts, Join.Counts(joinedAsleep: 1))
    }

    func testNineStepsInTotalAreAsleepAndTenAreAwake() {
        let nine = (0..<9).map { stepsAt(1330 + 5 * $0, 1) }
        let ten = (0..<10).map { stepsAt(1330 + 5 * $0, 1) }
        XCTAssertEqual(join([block(1260, 1320)], gap: beats(1320, bed), steps: nine).counts, Join.Counts(joinedAsleep: 1))
        XCTAssertEqual(join([block(1260, 1320)], gap: beats(1320, bed), steps: ten).counts, Join.Counts(joinedAwake: 1))
    }

    func testHeartRateAtTheTwoMarginsExactly() {
        let atAsleepMargin = join([block(1260, 1320)], gap: beats(1320, bed, sleeping + Join.asleepGapMarginBPM))
        XCTAssertEqual(atAsleepMargin.counts, Join.Counts(joinedAsleep: 1))
        let atWalkMargin = join([block(1260, 1320)], gap: beats(1320, bed, sleeping + HelioInBedLeadIn.heartRateMarginBPM))
        XCTAssertEqual(atWalkMargin.counts, Join.Counts(joinedAwake: 1))
        let above = join([block(1260, 1320)], gap: beats(1320, bed, sleeping + HelioInBedLeadIn.heartRateMarginBPM + 1))
        XCTAssertEqual(above.counts, Join.Counts(notJoined: 1))
    }

    /// 100 gap minutes with heart rate: 80 at the level is asleep, 79 is awake.
    func testEightyPercentCalmIsAsleepAndSeventyNineIsAwake() {
        let gapStart = bed - 100
        let eighty = beats(gapStart, gapStart + 80) + beats(gapStart + 80, bed, sleeping + 10)
        let seventyNine = beats(gapStart, gapStart + 79) + beats(gapStart + 79, bed, sleeping + 10)
        XCTAssertEqual(join([block(gapStart - 60, gapStart)], gap: eighty).counts, Join.Counts(joinedAsleep: 1))
        XCTAssertEqual(join([block(gapStart - 60, gapStart)], gap: seventyNine).counts, Join.Counts(joinedAwake: 1))
    }

    func testAGapOfTwoHoursJoinsAndOneMinuteMoreDoesNot() {
        XCTAssertEqual(join([block(bed - 180, bed - 120)], gap: beats(bed - 120, bed)).counts, Join.Counts(joinedAsleep: 1))
        XCTAssertEqual(join([block(bed - 181, bed - 121)], gap: beats(bed - 121, bed)).counts, Join.Counts(notJoined: 1))
    }

    func testAHoleOfTheLongestBridgedLengthJoinsAndOneMoreMinuteDoesNot() {
        let hole = HelioInBedLeadIn.maxHoleMinutes
        let bridged = beats(1320, 1360) + beats(1360 + hole, bed)
        let broken = beats(1320, 1360) + beats(1360 + hole + 1, bed)
        XCTAssertEqual(join([block(1260, 1320)], gap: bridged).counts.joined, 1)
        XCTAssertEqual(join([block(1260, 1320)], gap: broken).counts, Join.Counts(notJoined: 1))
    }

    func testAPartStartingAt1759IsNoEarlierPartAndOneAt1800Is() {
        // A record from 21:00, so a part ending at 19:00 is two hours before it.
        let night = record(1260, wake)
        func joined(_ part: Night) -> Join.Result {
            Join.join(night, candidates: [part], blockers: [], ownedSince: .distantPast,
                      heartRate: beats(1140, 1260) + beats(1260, 1320), steps: [])
        }
        let atSix = joined(block(1080, 1140))
        XCTAssertEqual(atSix.night.window.start, at(1080))
        XCTAssertEqual(atSix.counts, Join.Counts(joinedAsleep: 1))
        let before = joined(block(1079, 1140))
        XCTAssertEqual(before.night, night)
        XCTAssertEqual(before.counts, Join.Counts())
    }

    func testMissingHeartRate() {
        // None in the gap at all: the first hole longer than the bridge ends the walk.
        XCTAssertEqual(join([block(1260, 1320)], gap: []).counts, Join.Counts(notJoined: 1))
        // A reading every sixth minute: the walk bridges every hole, but under half the gap is covered.
        let sparse = stride(from: 1320, to: bed, by: 6).flatMap { beats($0, $0 + 1) }
        XCTAssertEqual(join([block(1260, 1320)], gap: sparse).counts, Join.Counts(joinedAwake: 1))
        // No heart rate in the night's first hour: no sleeping level, so the night joins nothing, for good
        // (136v: the night is judged once it is over, on what is stored).
        let noLevel = Join.join(record(bed, wake), candidates: [block(1260, 1320)], blockers: [], ownedSince: .distantPast,
                                heartRate: beats(1320, bed), steps: [])
        XCTAssertEqual(noLevel.night, record(bed, wake))
        XCTAssertEqual(noLevel.counts, Join.Counts(notJoined: 1))
        XCTAssertFalse(noLevel.isPending)
    }

    // MARK: What never joins

    func testAnotherSleepInTheWayOrOverThePartStopsTheJoin() {
        XCTAssertEqual(join([block(1260, 1320)], gap: beats(1320, bed), blockers: [DateInterval(start: at(1340), end: at(1360))]).counts,
                       Join.Counts(notJoined: 1))
        XCTAssertEqual(join([block(1260, 1320)], gap: beats(1320, bed), blockers: [DateInterval(start: at(1250), end: at(1270))]).counts,
                       Join.Counts(notJoined: 1))
        // Touching the part's start is not in the way.
        XCTAssertEqual(join([block(1260, 1320)], gap: beats(1320, bed), blockers: [DateInterval(start: at(1200), end: at(1260))]).counts,
                       Join.Counts(joinedAsleep: 1))
    }

    func testAPartBeforeTheStrapsOwnershipStartNeverJoins() {
        XCTAssertEqual(join([block(1260, 1320)], gap: beats(1320, bed), ownedSince: at(1300)).counts, Join.Counts(notJoined: 1))
        XCTAssertEqual(join([block(1260, 1320)], gap: beats(1320, bed), ownedSince: at(1260)).counts, Join.Counts(joinedAsleep: 1))
    }

    func testANightThatIsNoOvernightSleepJoinsNothing() {
        // A record still going on before midnight: it doesn't end in its key's wake window. (Over an hour
        // long, so it is judged at all, 136v.)
        let evening = record(1290, 1430)
        let result = Join.join(evening, candidates: [block(1200, 1260)], blockers: [], ownedSince: .distantPast,
                               heartRate: beats(1260, 1430), steps: [])
        XCTAssertEqual(result.night, evening)
        XCTAssertEqual(result.counts, Join.Counts(notJoined: 1))
    }

    /// The re-derivation from the stored night: a part that ends exactly at the night's start (the first
    /// part with its asleep gap, as stored) joins with nothing to judge, and gives the same night.
    func testTheStoredFirstPartWithItsGapGivesTheSameNightAgain() {
        let first = join([block(1260, 1320)], gap: beats(1320, bed))
        let stored = first.night.segments.filter { $0.end <= at(bed) }
        let part = Night(segments: stored, window: DateInterval(start: at(1260), end: at(bed)), strapScore: nil, recordedTimeZone: utcZone)
        let again = join([part], gap: beats(1320, bed))
        XCTAssertEqual(Set(again.night.segments.map { [$0.start, $0.end] }), Set(first.night.segments.map { [$0.start, $0.end] }))
        XCTAssertEqual(again.night.window, first.night.window)
        XCTAssertEqual(asleepMinutes(again), asleepMinutes(first))
    }

    /// Two candidates within an hour of each other are one part (the nap rule's stitch): judged from the
    /// later one's end, joined whole.
    func testCandidatesWithinAnHourAreOnePart() {
        let result = join([block(1200, 1240), block(1270, 1320)], gap: beats(1240, 1270) + beats(1320, bed), steps: [stepsAt(1250, 30)])
        XCTAssertEqual(startMinute(result), 1200)
        XCTAssertEqual(result.counts, Join.Counts(joinedAsleep: 1))
    }

    // MARK: Calendars

    /// The 18:00 floor is the recorded calendar's, never the phone's: a night recorded at UTC+2 judged on
    /// a phone in New York.
    func testTheEveningFloorIsTheRecordedZonesWallClock() {
        let saved = NSTimeZone.default
        NSTimeZone.default = TimeZone(identifier: "America/New_York")!
        defer { NSTimeZone.default = saved }
        let plus2 = TimeZone(secondsFromGMT: 7200)!
        // 18:00 at UTC+2 is minute 960 (16:00 UTC) of the evening.
        let night = record(bed, wake, zone: plus2)
        XCTAssertEqual(Join.eveningFloor(of: night), at(960))
        let gap = beats(1020, bed)
        let atFloor = join([block(960, 1020, zone: plus2)], gap: gap, night: night)
        XCTAssertEqual(atFloor.counts.joined, 0, "a gap over two hours never joins")
        XCTAssertEqual(Join.earlierParts([block(960, 1020, zone: plus2)], before: at(bed), floor: at(960)).count, 1)
        XCTAssertEqual(Join.earlierParts([block(959, 1020, zone: plus2)], before: at(bed), floor: at(960)).count, 0)
    }

    /// A daylight-saving night (New York, 2026-11-01, clocks back at 02:00): the floor is 18:00 on the
    /// wall clock of the evening before.
    func testTheEveningFloorOnADaylightSavingNight() throws {
        let newYork = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = newYork
        let evening = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 10, day: 31, hour: 22)))
        let morning = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 1, hour: 6)))
        let night = Night(segments: [SleepSegment(start: evening, end: morning, stage: .inBed),
                                     SleepSegment(start: evening, end: morning, stage: .asleepCore)],
                          window: DateInterval(start: evening, end: morning), strapScore: nil, recordedTimeZone: newYork)
        let floor = try XCTUnwrap(Join.eveningFloor(of: night))
        XCTAssertEqual(calendar.dateComponents([.day, .hour, .minute], from: floor), DateComponents(day: 31, hour: 18, minute: 0))
    }

    // MARK: 136v: what the night is judged on

    /// A night that reaches 59 min past its first sleep judges nothing: the part stays what it is and
    /// nothing is counted. At 60 min (the whole first hour) it joins.
    func testNothingIsJudgedBeforeTheNightReachesTheWholeFirstHour() {
        let short = join([block(1260, 1320)], gap: beats(1320, bed), night: record(bed, bed + 59))
        XCTAssertEqual(short.night, record(bed, bed + 59))
        XCTAssertEqual(short.counts, Join.Counts())
        XCTAssertTrue(short.isPending)
        let whole = join([block(1260, 1320)], gap: beats(1320, bed), night: record(bed, bed + 60))
        XCTAssertEqual(startMinute(whole), 1260)
        XCTAssertEqual(whole.counts, Join.Counts(joinedAsleep: 1))
        XCTAssertFalse(whole.isPending)
    }

    /// Heart rate in 29 of the first hour's 60 minutes: the night joins nothing, for good (136v); in 30
    /// (half) it joins.
    func testHeartRateUnderHalfTheFirstHourJoinsNothing() {
        func run(_ covered: Int) -> Join.Result {
            Join.join(record(bed, wake), candidates: [block(1260, 1320)], blockers: [], ownedSince: .distantPast,
                      heartRate: beats(1320, bed) + beats(bed, bed + covered), steps: [])
        }
        XCTAssertEqual(run(29).night, record(bed, wake))
        XCTAssertEqual(run(29).counts, Join.Counts(notJoined: 1))
        XCTAssertFalse(run(29).isPending)
        XCTAssertEqual(startMinute(run(30)), 1260)
        XCTAssertEqual(run(30).counts, Join.Counts(joinedAsleep: 1))
    }

    /// 136w: the kept parts laid on a later delivery give the night `join` gave, without judging again;
    /// a delivery whose start moved 5 min either way keeps the part and lays an asleep gap to its start
    /// as it is now; a delivery that now covers the part drops it; an awake gap stays a gap.
    func testAKeptAnswerLaidOnALaterDeliveryGivesTheSameNight() throws {
        let judged = join([block(1260, 1320)], gap: beats(1320, bed))
        XCTAssertEqual(judged.parts.map(\.gap), [.asleep])
        XCTAssertEqual(Join.apply(judged.parts, to: record(bed, wake)), judged.night)
        for moved in [-5, 5] {
            let night = Join.apply(judged.parts, to: record(bed + moved, wake))
            XCTAssertEqual(night.window, DateInterval(start: at(1260), end: at(wake)), "moved \(moved)")
            XCTAssertTrue(night.segments.contains(SleepSegment(start: at(1320), end: at(bed + moved), stage: HelioSleepSelection.activityBlockStage)),
                          "moved \(moved)")
        }
        XCTAssertEqual(Join.apply(judged.parts, to: record(1250, wake)), record(1250, wake), "a part the night covers is dropped")
        let cut = Join.apply(judged.parts, to: record(1300, wake))
        XCTAssertEqual(cut.window.start, at(1260), "a part the night reaches into is cut at its start")
        XCTAssertFalse(cut.segments.contains { $0.end > at(1300) && $0.start < at(1300) && $0.stage != .inBed })
        let awake = join([block(1260, 1320)], gap: beats(1320, bed, 68))
        XCTAssertEqual(awake.parts.map(\.gap), [.awake])
        XCTAssertEqual(Join.apply(awake.parts, to: record(bed, wake)), awake.night)
    }

    /// Heart rate in 29 of the first hour's 60 minutes: not joined, for good (136v; it was "nothing judged"
    /// while the night was judged during the night). In 30 (half) the night joins.
    func testUnderHalfTheFirstHourCoveredIsNotJoinedForGood() {
        func run(_ covered: Int) -> Join.Result {
            Join.join(record(bed, wake), candidates: [block(1260, 1320)], blockers: [], ownedSince: .distantPast,
                      heartRate: beats(1320, bed) + beats(bed, bed + covered) + beats(bed + 60, bed + 61), steps: [])
        }
        XCTAssertEqual(run(29).night, record(bed, wake))
        XCTAssertEqual(run(29).counts, Join.Counts(notJoined: 1))
        XCTAssertFalse(run(29).isPending)
        XCTAssertEqual(startMinute(run(30)), 1260)
        XCTAssertEqual(run(30).counts, Join.Counts(joinedAsleep: 1))
    }

    /// The whole hour covered and no heart-rate minute after it: judged, and the night joins (136t: the
    /// night is over when it is judged, so nothing waits for a later minute; 136q's wait is gone). A later
    /// minute, or one with no reading, changes nothing.
    func testTheWholeHourCoveredIsJudgedWithNoMinuteAfterIt() {
        func run(_ heartRate: [HelioInBedLeadIn.HeartRateMinute]) -> Join.Result {
            Join.join(record(bed, wake), candidates: [block(1260, 1320)], blockers: [], ownedSince: .distantPast,
                      heartRate: beats(1320, bed) + heartRate, steps: [])
        }
        XCTAssertEqual(startMinute(run(beats(bed, bed + 60))), 1260, "the hour, nothing after it")
        XCTAssertFalse(run(beats(bed, bed + 60)).isPending)
        XCTAssertEqual(startMinute(run(beats(bed, bed + 61))), 1260, "a minute at the hour's end")
        XCTAssertEqual(startMinute(run(beats(bed, bed + 60) + beats(bed + 75, bed + 76))), 1260, "a later minute")
        XCTAssertEqual(startMinute(run(beats(bed, bed + 60) + [HelioInBedLeadIn.HeartRateMinute(time: at(bed + 60), bpm: 0)])), 1260,
                       "a minute with no reading")
    }

    /// The level is the whole first hour's median: 15 min at 72 then 45 at 60 is a level of 60, so a gap
    /// at 72 (over level + 5) is awake, as it would be once the record's first minutes are history.
    func testTheLevelIsTheWholeFirstHoursMedian() {
        let result = Join.join(record(bed, wake), candidates: [block(1260, 1320)], blockers: [], ownedSince: .distantPast,
                               heartRate: beats(1320, bed, 72) + beats(bed, bed + 15, 72) + beats(bed + 15, bed + 60), steps: [])
        XCTAssertEqual(result.counts, Join.Counts(joinedAwake: 1))
    }
}
