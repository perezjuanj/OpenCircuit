import Foundation
import OpenCircuitKit

// MARK: - A strap night starts at its first evening sleep (decision 136, #278)

/// Decision 136: the strap often leaves the evening's first sleep only in its activity minutes and starts
/// its `0x48` record after a still gap, so the night stored from the record starts late and the first
/// sleep becomes a nap (or nothing). An earlier part joins the night when the walk back from the night's
/// first in-bed start (decision 77a's walk, constants unchanged) reaches the part's end with nothing
/// ending it: the wearer stayed in bed. The gap is then sleep or awake-in-bed, judged on the whole gap.
///
/// Pure. Decision 136t: judged once, when the night is over (the store's evening step, right before the
/// night's first write to Apple Health), and the answer is kept: `join` judges, `apply` lays a kept answer
/// on any later delivery of the night. The store gathers the candidate parts (the stored naps and kept-out
/// blocks, then the remembered parts), the sleeps in the way, and the strap's own stored heart rate and
/// steps.
public enum HelioEveningJoin {

    // MARK: 136's constants

    /// 136a: an earlier part starts at or after this wall-clock hour of the evening before the night's key
    /// (recorded calendar). An earlier sleep is a nap of the day, not the night's start.
    public static let earliestStartHour = 18

    /// 136c: an asleep gap has fewer steps than this in total.
    public static let asleepGapStepLimit = 10

    /// 136c: an asleep gap's minutes with heart rate sit at most this far above the night's sleeping level
    /// (decision 77a's level) ...
    public static let asleepGapMarginBPM: Double = 5

    /// 136c: ... in at least this share (percent) of them.
    public static let asleepGapCalmPercent = 80

    /// 136c: a gap with heart rate in fewer than this share (percent) of its minutes is awake.
    public static let minHeartRateCoveragePercent = 50

    /// 136v: a night whose stored heart rate covers less than this share (percent) of the minutes of its
    /// first hour (`HelioInBedLeadIn.sleepingLevelSpan` from its first sleep) joins nothing, for good.
    public static let levelCoveragePercent = 50

    public typealias Night = HelioSleepSelection.Night

    /// 136c: what the gap between a joined part and the night is.
    public enum GapStage: Equatable, Sendable {
        /// One segment of generic sleep (`activityBlockStage`), inside the part's in-bed span.
        case asleep
        /// Awake in bed: no segment from here; decision 74's fill covers it from the stored heart rate.
        case awake
    }

    /// 136i: what one night's join did, as counts only.
    public struct Counts: Equatable, Sendable {
        public var joinedAsleep = 0
        public var joinedAwake = 0
        public var notJoined = 0
        public init(joinedAsleep: Int = 0, joinedAwake: Int = 0, notJoined: Int = 0) {
            self.joinedAsleep = joinedAsleep
            self.joinedAwake = joinedAwake
            self.notJoined = notJoined
        }
        public var joined: Int { joinedAsleep + joinedAwake }
        public var isEmpty: Bool { joined + notJoined == 0 }
    }

    /// One earlier part that joined, as kept (136w): the part as it was judged, and its gap's stage.
    public struct JoinedPart: Equatable, Sendable {
        public let part: Night
        public let gap: GapStage
        public init(part: Night, gap: GapStage) {
            self.part = part
            self.gap = gap
        }
    }

    /// The night with every earlier part that joined, the parts (nearest first), and the counts.
    public struct Result: Equatable {
        public let night: Night
        public let parts: [JoinedPart]
        public let counts: Counts
        /// 136v: the night is shorter than its first hour: nothing was judged, and nothing is kept.
        public let isPending: Bool
        public init(night: Night, parts: [JoinedPart] = [], counts: Counts, isPending: Bool = false) {
            self.night = night
            self.parts = parts
            self.counts = counts
            self.isPending = isPending
        }
    }

    /// 136a: 18:00 on the evening before `night`'s key, in its recorded calendar (wall clock, so a
    /// daylight-saving evening still reads 18:00). nil if the calendar can't say.
    public static func eveningFloor(of night: Night) -> Date? {
        let calendar = night.recordedCalendar
        let key = HelioSleepSelection.nightKey(of: night)
        guard let evening = calendar.date(byAdding: .day, value: -1, to: key) else { return nil }
        return calendar.date(bySettingHour: earliestStartHour, minute: 0, second: 0, of: evening)
    }

    /// 136a: the earlier parts among `candidates` for a night whose first in-bed start is `inBedStart`:
    /// the candidates that end at or before it, stitched by the one rule naps are stitched by (`stitch`,
    /// so a part is what the nap judgement would have seen as one sleep), each starting at or after
    /// `floor`. Latest first.
    public static func earlierParts(_ candidates: [Night], before inBedStart: Date, floor: Date) -> [Night] {
        HelioSleepSelection.stitch(candidates.filter { $0.window.end <= inBedStart && $0.window.end > $0.window.start })
            .filter { $0.window.start >= floor }
            .sorted { $0.window.end > $1.window.end }
    }

    /// 136c: whether `gap` is asleep or awake in bed, judged on the whole gap, never minute by minute.
    /// Asleep: the gap's steps total under `asleepGapStepLimit`, heart rate in at least
    /// `minHeartRateCoveragePercent` of its minutes, and at least `asleepGapCalmPercent` of those at most
    /// `level` + `asleepGapMarginBPM`. A minute's heart rate is its highest reading (the walk's rule). A
    /// gap of no length is asleep (nothing in it is awake).
    public static func gapStage(_ gap: DateInterval, level: Double, heartRate: [HelioInBedLeadIn.HeartRateMinute],
                                steps: [HelioInBedLeadIn.StepMinute]) -> GapStage {
        guard gap.duration > 0 else { return .asleep }
        let total = steps.filter { $0.start < gap.end && $0.end > gap.start }.reduce(0) { $0 + $1.steps }
        let ceiling = level + asleepGapMarginBPM
        var minutes = 0, covered = 0, calm = 0
        var minuteEnd = gap.end
        while minuteEnd > gap.start {
            let minuteStart = max(minuteEnd.addingTimeInterval(-60), gap.start)
            defer { minuteEnd = minuteStart }
            minutes += 1
            guard let highest = heartRate.filter({ $0.time >= minuteStart && $0.time < minuteEnd }).map(\.bpm).max() else { continue }
            covered += 1
            if highest <= ceiling { calm += 1 }
        }
        guard covered * 100 >= minutes * minHeartRateCoveragePercent else { return .awake }
        guard total < asleepGapStepLimit, calm * 100 >= covered * asleepGapCalmPercent else { return .awake }
        return .asleep
    }

    /// 136b-136d: `night` (a strap night holding a session record, before the awake fill and the lead-in)
    /// with its earlier parts joined.
    ///
    /// - `candidates`: the strap's own sleeps the store found before the night (136e's sources, one copy of
    ///   each stretch of time, never a manual or edited nap, never the other device's sleep).
    /// - `blockers`: every other sleep near the night. A part that overlaps one, or with one in its gap,
    ///   is not joined (the walk would run over another sleep).
    /// - `ownedSince`: the start of the strap's ownership stretch holding the night's start: a part that
    ///   starts before it is not wholly the strap's.
    /// - `heartRate`, `steps`: the strap's own stored rows (the walk's inputs, 77b).
    ///
    /// The nearest earlier part joins when 77a's walk back from the night's first in-bed start reaches its
    /// end (`HelioInBedLeadIn.reaches`). Then the same from that part's in-bed start to the next one, with
    /// the SAME sleeping level (the night's own, from its first sleep). The joined night must stay an
    /// overnight sleep of the night's own key and at most `maxNightLength`; the first part that would
    /// break any of this is not joined, nor is anything before it. The night keeps its own score and zone.
    /// A night that is no overnight sleep, has no sleeping level, or whose first hour's heart rate covers
    /// less than `levelCoveragePercent` of it, joins nothing (136v). A night shorter than its first hour is
    /// not judged (`isPending`).
    public static func join(_ night: Night, candidates: [Night], blockers: [DateInterval], ownedSince: Date,
                            heartRate: [HelioInBedLeadIn.HeartRateMinute], steps: [HelioInBedLeadIn.StepMinute]) -> Result {
        let firstSleep = night.segments.filter({ isAsleep($0.stage) }).map(\.start).min()
        if let firstSleep, night.window.end < firstSleep.addingTimeInterval(HelioInBedLeadIn.sleepingLevelSpan) {
            return Result(night: night, counts: Counts(), isPending: true)
        }
        guard let floor = eveningFloor(of: night) else { return Result(night: night, counts: Counts()) }
        let parts = earlierParts(candidates, before: night.window.start, floor: floor)
        guard !parts.isEmpty else { return Result(night: night, counts: Counts()) }
        var counts = Counts(notJoined: parts.count)
        guard HelioSleepSelection.isOvernightSleep(night), let firstSleep,
              levelIsCovered(firstSleep: firstSleep, heartRate: heartRate),
              let level = HelioInBedLeadIn.sleepingLevel(firstSleep: firstSleep, heartRate: heartRate) else {
            return Result(night: night, counts: counts)
        }
        counts.notJoined = 0
        let key = HelioSleepSelection.nightKey(of: night)
        var current = night
        var joinedParts: [JoinedPart] = []
        for (index, part) in parts.enumerated() {
            let inBedStart = current.window.start
            let reach = DateInterval(start: part.window.start, end: inBedStart)
            let joins = part.window.end <= inBedStart
                && part.window.start >= ownedSince
                && !blockers.contains { $0.start < reach.end && reach.start < $0.end }
                && HelioInBedLeadIn.reaches(inBedStart: inBedStart, firstSleep: firstSleep, heartRate: heartRate,
                                            steps: steps, earliest: part.window.end)
            let stage = gapStage(DateInterval(start: min(part.window.end, inBedStart), end: inBedStart),
                                 level: level, heartRate: heartRate, steps: steps)
            let joined = joins ? joinedNight(part, stage: stage, current) : nil
            guard let joined, HelioSleepSelection.isOvernightSleep(joined), HelioSleepSelection.nightKey(of: joined) == key,
                  joined.window.duration <= HelioSleepSelection.maxNightLength else {
                counts.notJoined += parts.count - index
                break
            }
            current = joined
            joinedParts.append(JoinedPart(part: part, gap: stage))
            if stage == .asleep { counts.joinedAsleep += 1 } else { counts.joinedAwake += 1 }
        }
        return Result(night: current, parts: joinedParts, counts: counts)
    }

    /// 136v: whether `heartRate` covers at least `levelCoveragePercent` of the minutes of the first hour
    /// from `firstSleep`.
    public static func levelIsCovered(firstSleep: Date, heartRate: [HelioInBedLeadIn.HeartRateMinute]) -> Bool {
        let span = HelioInBedLeadIn.sleepingLevelSpan
        let end = firstSleep.addingTimeInterval(span)
        let covered = Set(heartRate.filter { $0.time >= firstSleep && $0.time < end && $0.bpm > 0 }
            .map { Int($0.time.timeIntervalSince(firstSleep) / 60) })
        return covered.count * 100 >= Int(span / 60) * levelCoveragePercent
    }

    /// 136w: a kept answer laid on a delivery of its night: each part (nearest first) joined with its kept
    /// gap stage, never judged again. A part the night itself now covers is dropped, one it reaches into is
    /// cut at the night's start, and an asleep gap runs to the night's start as it is now.
    public static func apply(_ parts: [JoinedPart], to night: Night) -> Night {
        var current = night
        for joined in parts {
            let start = current.window.start
            guard joined.part.window.start < start else { continue }
            let segments = joined.part.segments.compactMap { segment -> SleepSegment? in
                let end = min(segment.end, start)
                return end > segment.start ? SleepSegment(start: segment.start, end: end, stage: segment.stage) : nil
            }
            let part = Night(segments: segments, window: DateInterval(start: joined.part.window.start, end: min(joined.part.window.end, start)),
                             strapScore: joined.part.strapScore, recordedTimeZone: joined.part.recordedTimeZone)
            current = joinedNight(part, stage: joined.gap, current)
        }
        return current
    }

    /// `part` and `night` as one night: the part's segments as they are, then the night's. An asleep gap
    /// widens the part's last in-bed span to the night's start and adds one generic-sleep segment over it,
    /// so the part and its gap are one fragment; an awake gap stays a gap (decision 74 fills it). The
    /// night's own score and recorded zone.
    static func joinedNight(_ part: Night, stage: GapStage, _ night: Night) -> Night {
        var segments = part.segments
        if !segments.contains(where: { $0.stage == .inBed && $0.end > $0.start }) {
            segments.insert(SleepSegment(start: part.window.start, end: part.window.end, stage: .inBed), at: 0)
        }
        let gapStart = part.window.end, gapEnd = night.window.start
        if stage == .asleep, gapEnd > gapStart,
           let last = segments.indices.filter({ segments[$0].stage == .inBed }).max(by: { segments[$0].end < segments[$1].end }) {
            segments[last] = SleepSegment(start: segments[last].start, end: gapEnd, stage: .inBed)
            segments.append(SleepSegment(start: gapStart, end: gapEnd, stage: HelioSleepSelection.activityBlockStage))
        }
        return Night(segments: segments + night.segments,
                     window: DateInterval(start: part.window.start, end: night.window.end),
                     strapScore: night.strapScore, recordedTimeZone: night.recordedTimeZone)
    }

    private static func isAsleep(_ stage: SleepStage) -> Bool {
        stage == .asleepCore || stage == .asleepDeep || stage == .asleepREM
    }
}
