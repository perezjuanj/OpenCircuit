// Decision 127 (#497): a nap candidate of activity blocks alone is a nap only near the strap's recent
// sleeping heart rate. Every minute, night and heart rate here is synthetic: round minutes, round bpm.

import XCTest
import OpenCircuitKit
@testable import ZeppKit

/// 2026-09-30T00:00:00Z: minute 1440 of every span below is this midnight (UTC).
private let reference: TimeInterval = 1_790_726_400

/// Minute `m` counted from the midnight before `reference`: 1380 is 23:00 the evening before.
private func at(_ m: Int) -> Date { date(reference - 86_400 + TimeInterval(m) * 60) }

private let sleeping: Double = 55

/// One activity minute at minute `m`, of `kind`, with heart-rate byte `raw` (`00`/`ff` = no reading).
private func minute(_ m: Int, raw: UInt8, kind: UInt8 = ZeppActivityMinute.kindSleep) -> ZeppActivityMinute {
    ZeppActivityMinute(time: at(m), kind: kind, intensity: 8, steps: 0, rawHeartRate: raw, unknown4: 0,
                       sleep: 0, deepSleep: 0, rem: 0)
}

/// A block as `activityBlocks` builds it: one `.inBed` over `from ..< to`, then its sleep minutes as
/// generic sleep (`stages`, each a minute span), no score.
private func block(_ from: Int, _ to: Int, stages: [(Int, Int)]? = nil) -> HelioSleepSelection.Night {
    let parts = (stages ?? [(from, to)]).map {
        SleepSegment(start: at($0.0), end: at($0.1), stage: HelioSleepSelection.activityBlockStage)
    }
    return HelioSleepSelection.Night(segments: [SleepSegment(start: at(from), end: at(to), stage: .inBed)] + parts,
                                     window: DateInterval(start: at(from), end: at(to)), strapScore: nil)
}

/// One stored heart-rate sample a minute over `from ..< to` at `bpm`.
private func beats(_ from: Int, _ to: Int, _ bpm: Double) -> [HelioInBedLeadIn.HeartRateMinute] {
    (from..<to).map { HelioInBedLeadIn.HeartRateMinute(time: at($0), bpm: bpm) }
}

final class HelioNapHeartRateTests: XCTestCase {
    private typealias Rule = HelioNapHeartRate

    // MARK: 127d: the constants

    func testTheMarginIsItsOwnProvisionalConstantAndNotTheLeadInMargin() {
        XCTAssertEqual(Rule.marginBPM, 12.5)
        XCTAssertNotEqual(Rule.marginBPM, HelioInBedLeadIn.heartRateMarginBPM)
        XCTAssertEqual(Rule.minReadingShare, 0.5)
        XCTAssertEqual(Rule.minNights, 3)
        XCTAssertEqual(Rule.nightLookBack, 14 * 86_400)
    }

    // MARK: 127b: the candidate's level

    /// The block's own kind-sleep minutes, one entry each; a minute outside its asleep segments (an
    /// awake gap inside the envelope, a minute before or after it) or of another kind is not its own.
    func testTheCandidatesMinutesAreItsOwnKindSleepMinutes() {
        let nap = block(780, 830, stages: [(780, 800), (803, 830)])
        var minutes = (775..<835).map { minute($0, raw: 60) }
        minutes[(800 - 775)] = minute(800, raw: 90, kind: 0x01)          // awake gap, another kind
        minutes[(801 - 775)] = minute(801, raw: 90)                      // in the gap, kind sleep: not a sleep segment
        let readings = Rule.napMinuteReadings(nap, minutes: minutes)
        XCTAssertEqual(readings.count, 20 + 27)
        XCTAssertEqual(Set(readings), [60])
    }

    /// A minute delivered twice counts once, with its reading when either copy has one.
    func testAMinuteDeliveredTwiceCountsOnce() {
        let nap = block(780, 800)
        let minutes = (780..<800).map { minute($0, raw: 0) } + (780..<800).map { minute($0, raw: 62) }
            + (780..<800).map { minute($0, raw: 0xFF) }
        XCTAssertEqual(Rule.napMinuteReadings(nap, minutes: minutes), Array(repeating: 62, count: 20))
    }

    func testTheLevelIsTheMedianAndNeedsAReadingInHalfTheMinutes() {
        XCTAssertEqual(Rule.napLevel([60, 61, 70]), 61)
        XCTAssertEqual(Rule.napLevel([60, 62]), 61)
        XCTAssertEqual(Rule.napLevel([60, nil]), 60, "exactly half")
        XCTAssertEqual(Rule.napLevel(Array(repeating: 60, count: 50) + Array(repeating: nil, count: 50)), 60)
        XCTAssertNil(Rule.napLevel(Array(repeating: 60, count: 49) + Array(repeating: nil, count: 51)), "49%")
        XCTAssertNil(Rule.napLevel([nil, nil]))
        XCTAssertNil(Rule.napLevel([]))
    }

    // MARK: 127c: the sleeping level

    /// Only the night's asleep segments: a lead-in (`.inBed` + `.awake` before the first fragment), an
    /// awake stage and an awake fill read well above sleep and never count.
    func testANightsLevelReadsOnlyItsAsleepSegments() {
        let segments = [
            SleepSegment(start: at(1260), end: at(1800), stage: .inBed),
            SleepSegment(start: at(1260), end: at(1380), stage: .awake),          // lead-in
            SleepSegment(start: at(1380), end: at(1500), stage: .asleepCore),
            SleepSegment(start: at(1500), end: at(1560), stage: .awake),
            SleepSegment(start: at(1560), end: at(1620), stage: .asleepDeep),
            SleepSegment(start: at(1620), end: at(1680), stage: .asleepREM),
        ]
        let heartRate = beats(1260, 1380, 80) + beats(1380, 1500, 54) + beats(1500, 1560, 80)
            + beats(1560, 1620, 50) + beats(1620, 1680, 58) + beats(1680, 1800, 80)
        // 120 at 54, 60 at 50, 60 at 58: median of the 240 asleep minutes is 54.
        XCTAssertEqual(Rule.nightLevel(segments: segments, heartRate: heartRate), 54)
        XCTAssertNil(Rule.nightLevel(segments: segments, heartRate: beats(1260, 1380, 80)), "lead-in only")
        XCTAssertNil(Rule.nightLevel(segments: segments, heartRate: []))
    }

    func testTheSleepingLevelIsTheMedianOfAtLeastThreeUsableNights() {
        XCTAssertEqual(Rule.sleepingLevel(nightLevels: [50, 55, 60]), 55)
        XCTAssertEqual(Rule.sleepingLevel(nightLevels: [50, 54, 56, 70]), 55)
        XCTAssertEqual(Rule.sleepingLevel(nightLevels: [50, nil, 55, nil, 60]), 55)
        XCTAssertNil(Rule.sleepingLevel(nightLevels: [50, 55]))
        XCTAssertNil(Rule.sleepingLevel(nightLevels: [50, nil, 55, nil]))
        XCTAssertNil(Rule.sleepingLevel(nightLevels: []))
    }

    // MARK: 127d/127e: the rule

    func testMoreThanTheMarginAboveIsNoNapAndExactlyTheMarginStillIs() {
        let nights: [Double?] = [sleeping, sleeping, sleeping]
        for delta in 0...20 {
            let readings: [Int?] = Array(repeating: Int(sleeping) + delta, count: 30)
            let verdict = Rule.verdict(napReadings: readings, nightLevels: nights)
            XCTAssertEqual(verdict, delta > 12 ? .aboveSleepingLevel : .nearSleepingLevel, "+\(delta) bpm")
            XCTAssertEqual(verdict.keepsNap, delta <= 12, "+\(delta) bpm")
        }
        XCTAssertEqual(Rule.verdict(napReadings: [67, 68], nightLevels: [55, 55, 55]), .nearSleepingLevel, "67.5 is exactly 12.5 above")
        XCTAssertEqual(Rule.verdict(napReadings: [68], nightLevels: [55, 55, 55]), .aboveSleepingLevel, "13 above")
        XCTAssertEqual(Rule.verdict(napReadings: [70], nightLevels: [55, 55, 55]), .aboveSleepingLevel)
        XCTAssertEqual(Rule.verdict(napReadings: [40], nightLevels: [55, 55, 55]), .nearSleepingLevel, "below the sleeping level is near it")
    }

    /// 129a: the reported distances (#497, one wearer, 36 naps with a watch worn, rounded to 0.5 bpm). The
    /// margin keeps both naps the watch confirmed, wherever inside its rounding each really was, and drops
    /// 13 of the 34 it did not confirm. The first margin, 5, dropped both confirmed ones.
    func testTheMarginKeepsBothWatchConfirmedNaps() {
        let confirmed = [6.0, 12]
        let unconfirmed: [Double] = [2, 4, 5, 6, 7, 7, 7, 7.5, 8, 8, 9, 9, 9, 10, 10, 10.5, 11, 11, 12, 12, 12, 13, 14, 14,
                                     14.5, 15, 15, 16, 16, 17, 19, 19, 19, 22]
        XCTAssertEqual(unconfirmed.count, 34)
        for delta in confirmed { XCTAssertLessThanOrEqual(delta + 0.25, Rule.marginBPM) }
        XCTAssertEqual(unconfirmed.filter { $0 > Rule.marginBPM }.count, 13)
        XCTAssertEqual(confirmed.filter { $0 > 5 }.count, 2, "what the first margin dropped")
    }

    /// 127e: missing evidence keeps the candidate, however warm it is.
    func testMissingEvidenceKeepsTheCandidate() {
        let warm: [Int?] = Array(repeating: 90, count: 30)
        XCTAssertEqual(Rule.verdict(napReadings: warm, nightLevels: [55, 55]), .tooFewNights)
        XCTAssertEqual(Rule.verdict(napReadings: warm, nightLevels: [55, nil, nil, 55]), .tooFewNights)
        XCTAssertEqual(Rule.verdict(napReadings: [], nightLevels: [55, 55, 55]), .tooFewReadings)
        XCTAssertEqual(Rule.verdict(napReadings: Array(repeating: nil, count: 30), nightLevels: [55, 55, 55]), .tooFewReadings)
        XCTAssertEqual(Rule.verdict(napReadings: Array(repeating: 90, count: 49) + Array(repeating: nil, count: 51),
                                    nightLevels: [55, 55, 55]), .tooFewReadings)
        for verdict in [Rule.Verdict.tooFewNights, .tooFewReadings, .nearSleepingLevel] { XCTAssertTrue(verdict.keepsNap) }
        XCTAssertFalse(Rule.Verdict.aboveSleepingLevel.keepsNap)
    }

    /// 127g: which synthetic candidates pass at margins 3, 5, 8, 10 and 15 (the table in the PR). A
    /// candidate is its level above a sleeping level of 55 bpm, every minute with a reading.
    func testTheMarginTable() {
        let deltas = [0, 2, 3, 4, 5, 6, 7, 8, 9, 10, 12, 15, 16, 20]
        let expectedPass: [Double: Set<Int>] = [
            3: [0, 2, 3],
            5: [0, 2, 3, 4, 5],
            8: [0, 2, 3, 4, 5, 6, 7, 8],
            10: [0, 2, 3, 4, 5, 6, 7, 8, 9, 10],
            15: [0, 2, 3, 4, 5, 6, 7, 8, 9, 10, 12, 15],
        ]
        for (margin, passing) in expectedPass {
            let passed = Set(deltas.filter { delta in
                Rule.verdict(napReadings: Array(repeating: Int(sleeping) + delta, count: 30),
                             nightLevels: [sleeping, sleeping, sleeping], marginBPM: margin).keepsNap
            })
            XCTAssertEqual(passed, passing, "margin \(margin)")
        }
    }
}
