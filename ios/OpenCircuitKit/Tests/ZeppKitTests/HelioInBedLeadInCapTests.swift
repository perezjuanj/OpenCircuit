// Decision 123 (#488): a lead-in walk that runs into its cap (`HelioInBedLeadIn.maxLength`) with nothing
// ending it found no bedtime, so the night gets no lead-in. A walk ended by evidence (steps, a heart rate
// over the ceiling, a hole longer than `maxHoleMinutes`) or stopped by `earliest` before the cap is
// exactly what it was before (123b, 123c). Every minute, heart rate and step count here is synthetic:
// spans on round minutes, round beats per minute.

import XCTest
import OpenCircuitKit
@testable import ZeppKit

/// 2026-09-30T00:00:00Z: minute 1440 of every span below is this midnight (UTC).
private let reference: TimeInterval = 1_790_726_400

/// Minute `m` counted from the midnight before `reference`: 1380 is 23:00 the evening before.
private func at(_ m: Int) -> Date { date(reference - 86_400 + TimeInterval(m) * 60) }

private let sleeping: Double = 60
private let walking: Double = 95

private func beats(_ from: Int, _ to: Int, _ bpm: Double = sleeping) -> [HelioInBedLeadIn.HeartRateMinute] {
    (from..<to).map { HelioInBedLeadIn.HeartRateMinute(time: at($0), bpm: bpm) }
}

private func stepsAt(_ m: Int, _ count: Int) -> HelioInBedLeadIn.StepMinute {
    HelioInBedLeadIn.StepMinute(start: at(m), end: at(m + 1), steps: count)
}

final class HelioInBedLeadInCapTests: XCTestCase {
    private typealias LeadIn = HelioInBedLeadIn

    /// The first in-bed start and first sleep minute: 23:00.
    private let bed = 1380
    private var longest: Int { Int(LeadIn.maxLength / 60) }
    /// The cap's minute: `maxLength` before the in-bed start.
    private var cap: Int { bed - longest }

    private var night: [LeadIn.HeartRateMinute] { beats(bed, bed + 60) }

    private func walk(_ before: [LeadIn.HeartRateMinute], steps: [LeadIn.StepMinute] = [],
                      earliest: Date = .distantPast) -> LeadIn.Walk {
        LeadIn.walk(inBedStart: at(bed), firstSleep: at(bed), heartRate: before + night, steps: steps, earliest: earliest)
    }

    /// The lead-in's length in minutes (123a's `start`), or nil.
    private func leadIn(_ before: [LeadIn.HeartRateMinute], steps: [LeadIn.StepMinute] = [],
                        earliest: Date = .distantPast) -> Int? {
        LeadIn.start(inBedStart: at(bed), firstSleep: at(bed), heartRate: before + night, steps: steps, earliest: earliest)
            .map { Int((at(bed).timeIntervalSince($0) / 60).rounded()) }
    }

    // MARK: 123a: the cap is no bedtime

    func testAWalkThatRunsIntoTheCapWithNothingEndingItFindsNoBedtime() {
        XCTAssertNil(leadIn(beats(bed - longest - 60, bed)), "worn, still and calm for three hours: no bedtime found")
        XCTAssertNil(leadIn(beats(cap, bed)), "worn from exactly the cap's minute: still nothing ended the walk")
        XCTAssertTrue(walk(beats(cap, bed)).reachedCap)
    }

    func testAShortHoleBridgedIntoTheCapIsNoEvidence() {
        // The last `maxHoleMinutes` minutes before the cap have no heart rate: bridged, so the walk still
        // runs into the cap without anything ending it.
        let hole = LeadIn.maxHoleMinutes
        XCTAssertNil(leadIn(beats(cap + hole, bed)), "a bridged hole at the cap ends nothing")
        XCTAssertTrue(walk(beats(cap + hole, bed)).reachedCap)
    }

    // MARK: 123a/123c: a walk ended by evidence just under the cap is kept, to the minute

    func testAStepBurstInTheCapsMinuteEndsTheWalkOneMinuteUnderTheCap() {
        XCTAssertEqual(leadIn(beats(cap - 60, bed), steps: [stepsAt(cap, 30)]), longest - 1)
        XCTAssertFalse(walk(beats(cap - 60, bed), steps: [stepsAt(cap, 30)]).reachedCap)
    }

    func testAHighHeartRateInTheCapsMinuteEndsTheWalkOneMinuteUnderTheCap() {
        XCTAssertEqual(leadIn(beats(cap - 60, cap, walking) + beats(cap + 1, bed) + beats(cap, cap + 1, walking)), longest - 1)
    }

    func testALongHoleEndingAtTheCapEndsTheWalkBeforeIt() {
        // `maxHoleMinutes` + 1 empty minutes, the last of them the cap's: the walk is ended by the strap
        // being off, not by the cap, so the lead-in is the worn stretch after the hole.
        let hole = LeadIn.maxHoleMinutes
        XCTAssertEqual(leadIn(beats(cap + hole + 1, bed)), longest - hole - 1)
        XCTAssertFalse(walk(beats(cap + hole + 1, bed)).reachedCap)
    }

    // MARK: 123b: `earliest` before the cap is unchanged; on the cap's minute the cap rule wins

    func testAWalkStoppedByEarliestBeforeTheCapIsUnchanged() {
        XCTAssertEqual(leadIn(beats(cap - 60, bed), earliest: at(cap + 1)), longest - 1, "a sleep ended a minute after the cap")
        XCTAssertEqual(leadIn(beats(cap - 60, bed), earliest: at(bed - 60)), 60, "a sleep ended an hour before bed")
        XCTAssertFalse(walk(beats(cap - 60, bed), earliest: at(cap + 1)).reachedCap)
    }

    func testEarliestOnTheCapsMinuteLetsTheCapRuleWin() {
        XCTAssertNil(leadIn(beats(cap - 60, bed), earliest: at(cap)), "earliest exactly at the cap")
        XCTAssertNil(leadIn(beats(cap - 60, bed), earliest: at(cap).addingTimeInterval(30)), "earliest inside the cap's minute")
        XCTAssertNil(leadIn(beats(cap - 60, bed), earliest: at(cap - 30)), "earliest before the cap: the cap is the floor")
    }

    // MARK: 123c: every lead-in under the cap is master's, to the minute (a sweep)

    /// Every ending of the walk, at every minute from the in-bed start back past the cap, against build
    /// 116's rule (`masterStart`, kept verbatim below): wherever the walk is ended by evidence or stopped
    /// by `earliest` after the cap's minute, the start is master's to the second; wherever it runs into
    /// the cap, it is nil where master stored the cap.
    func testEveryLeadInUnderTheCapIsIdenticalToMasters() {
        var compared = 0, capped = 0
        for back in 1...(longest + 10) {
            let m = bed - back
            let cases: [(String, [LeadIn.HeartRateMinute], [LeadIn.StepMinute], Date, Bool)] = [
                ("steps", beats(cap - 60, bed), [stepsAt(m, 30)], .distantPast, back <= longest),
                ("heart rate", beats(cap - 60, m, walking) + beats(m, m + 1, walking) + beats(m + 1, bed), [], .distantPast, back <= longest),
                ("strap off", beats(m + 1, bed), [], .distantPast, back + LeadIn.maxHoleMinutes <= longest),
                ("earliest", beats(cap - 60, bed), [], at(m), back < longest),
            ]
            for (label, before, steps, earliest, endsUnderTheCap) in cases {
                let new = LeadIn.start(inBedStart: at(bed), firstSleep: at(bed), heartRate: before + night, steps: steps, earliest: earliest)
                let old = Self.masterStart(inBedStart: at(bed), firstSleep: at(bed), heartRate: before + night, steps: steps, earliest: earliest)
                if endsUnderTheCap {
                    XCTAssertEqual(new, old, "\(label) \(back) min back: master's lead-in")
                    compared += 1
                } else {
                    XCTAssertNil(new, "\(label) \(back) min back: the walk ran into the cap")
                    if let old { XCTAssertGreaterThan(at(bed).timeIntervalSince(old), LeadIn.maxLength - Double(LeadIn.maxHoleMinutes + 1) * 60, label) }
                    capped += 1
                }
            }
        }
        XCTAssertGreaterThan(compared, 4 * (longest - LeadIn.maxHoleMinutes - 1), "the sweep compared every ending under the cap")
        XCTAssertGreaterThan(capped, 4 * 10, "and every ending past it")
    }

    // MARK: the walk keeps master's start for a capped walk (the app's no-rewrite rule, 123d)

    func testACappedWalkStillNamesTheStartAnEarlierBuildStored() {
        let capped = walk(beats(cap - 60, bed))
        XCTAssertTrue(capped.reachedCap)
        XCTAssertNil(capped.start)
        XCTAssertEqual(capped.startBeforeTheCapRule, at(cap), "what build 116 stored: the cap itself")
        XCTAssertEqual(capped.cap, at(cap))
        XCTAssertEqual(walk(beats(cap - 60, bed), earliest: at(cap - 30)).earliest, at(cap - 30), "the floor the app clamps a carried start to")
        XCTAssertEqual(capped.startBeforeTheCapRule,
                       Self.masterStart(inBedStart: at(bed), firstSleep: at(bed), heartRate: beats(cap - 60, bed) + night,
                                        steps: [], earliest: .distantPast))
        let ended = walk(beats(bed - 40, bed))
        XCTAssertFalse(ended.reachedCap)
        XCTAssertEqual(ended.start, at(bed - 40))
        XCTAssertEqual(ended.startBeforeTheCapRule, ended.start)
    }

    func testWithoutTheNightsOwnHeartRateNothingIsJudgedAndNothingReachesTheCap() {
        let none = LeadIn.walk(inBedStart: at(bed), firstSleep: at(bed), heartRate: beats(cap - 60, bed), steps: [], earliest: .distantPast)
        XCTAssertFalse(none.reachedCap)
        XCTAssertNil(none.start)
        XCTAssertNil(none.startBeforeTheCapRule)
    }

    // MARK: Build 116's rule, verbatim (the 123c oracle)

    private static func masterStart(inBedStart: Date, firstSleep: Date, heartRate: [LeadIn.HeartRateMinute],
                                    steps: [LeadIn.StepMinute], earliest: Date) -> Date? {
        let levelEnd = firstSleep.addingTimeInterval(LeadIn.sleepingLevelSpan)
        guard let level = LeadIn.median(heartRate.filter { $0.time >= firstSleep && $0.time < levelEnd }.map(\.bpm)) else { return nil }
        let ceiling = level + LeadIn.heartRateMarginBPM
        let floor = max(earliest, inBedStart.addingTimeInterval(-LeadIn.maxLength))
        let minute: TimeInterval = 60
        var start = inBedStart
        var holes = 0
        var minuteEnd = inBedStart
        while minuteEnd > floor {
            let minuteStart = max(minuteEnd.addingTimeInterval(-minute), floor)
            defer { minuteEnd = minuteStart }
            let stepCount = steps.filter { $0.start < minuteEnd && $0.end > minuteStart }.reduce(0) { $0 + $1.steps }
            if stepCount >= LeadIn.stepsThatEndIt { break }
            let bpm = heartRate.filter { $0.time >= minuteStart && $0.time < minuteEnd }.map(\.bpm)
            guard let highest = bpm.max() else {
                holes += 1
                if holes > LeadIn.maxHoleMinutes { break }
                continue
            }
            if highest > ceiling { break }
            start = minuteStart
            holes = 0
        }
        guard inBedStart.timeIntervalSince(start) >= LeadIn.minLength else { return nil }
        return start
    }
}
