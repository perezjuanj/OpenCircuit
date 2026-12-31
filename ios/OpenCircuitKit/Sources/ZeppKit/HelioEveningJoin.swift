import Foundation
import OpenCircuitKit

// MARK: - A strap night starts at its first evening sleep (decision 136, #278)

/// Decision 136: the strap often leaves the evening's first sleep only in its activity minutes and starts
/// its `0x48` record after a still gap, so the night stored from the record starts late and the first
/// sleep becomes a nap (or nothing). An earlier part joins the night when the walk back from the night's
/// first in-bed start (decision 77a's walk, constants unchanged) reaches the part's end with nothing
/// ending it: the wearer stayed in bed. The gap is then sleep or awake-in-bed, judged on the whole gap.
///
/// Pure: the store gathers the candidate parts (this sync's sleeps, else the stored nap or kept-out
/// block, else the stored night's own earlier fragments, 136e), the sleeps in the way, and the strap's
/// own stored heart rate and steps.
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

    /// 136k: the night is judged only once stored heart rate covers at least this share (percent) of the
    /// minutes of its whole first hour (`HelioInBedLeadIn.sleepingLevelSpan` from its first sleep).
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

    /// The night with every earlier part that joined, and the counts.
    public struct Result: Equatable {
        public let night: Night
        public let counts: Counts
        /// 136k: the night's sleeping level is not final yet (the night has not reached its whole first
        /// hour, or stored heart rate covers less than half of it): nothing was judged.
        public let isPending: Bool
        public init(night: Night, counts: Counts, isPending: Bool = false) {
            self.night = night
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
    /// A night that is no overnight sleep, or has no sleeping level, joins nothing.
    public static func join(_ night: Night, candidates: [Night], blockers: [DateInterval], ownedSince: Date,
                            heartRate: [HelioInBedLeadIn.HeartRateMinute], steps: [HelioInBedLeadIn.StepMinute]) -> Result {
        guard let floor = eveningFloor(of: night) else { return Result(night: night, counts: Counts()) }
        let parts = earlierParts(candidates, before: night.window.start, floor: floor)
        guard !parts.isEmpty else { return Result(night: night, counts: Counts()) }
        var counts = Counts()
        guard HelioSleepSelection.isOvernightSleep(night),
              let firstSleep = night.segments.filter({ isAsleep($0.stage) }).map(\.start).min() else {
            counts.notJoined = parts.count
            return Result(night: night, counts: counts)
        }
        // 136k: no judgement on a partial first hour. Until the level is final the night stays as it is
        // and nothing is counted, so the part stays what it is without 136 and nothing is pruned early.
        guard levelIsFinal(of: night, firstSleep: firstSleep, heartRate: heartRate),
              let level = HelioInBedLeadIn.sleepingLevel(firstSleep: firstSleep, heartRate: heartRate) else {
            return Result(night: night, counts: Counts(), isPending: true)
        }
        let key = HelioSleepSelection.nightKey(of: night)
        var current = night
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
            if stage == .asleep { counts.joinedAsleep += 1 } else { counts.joinedAwake += 1 }
        }
        return Result(night: current, counts: counts)
    }

    /// 136k/136q: whether `night`'s sleeping level is final: the night reaches `firstSleep +
    /// sleepingLevelSpan` (the whole first hour), a heart-rate minute at or after that hour's end is in
    /// `heartRate` (136q), and `heartRate` covers at least `levelCoveragePercent` of the hour's minutes.
    /// Then the level is the same number on every later delivery (the hour's stored heart rate no longer
    /// changes).
    public static func levelIsFinal(of night: Night, firstSleep: Date, heartRate: [HelioInBedLeadIn.HeartRateMinute]) -> Bool {
        let span = HelioInBedLeadIn.sleepingLevelSpan
        let end = firstSleep.addingTimeInterval(span)
        guard night.window.end >= end else { return false }
        // 136q: and the hour's heart rate is in. The strap delivers its minutes in order, so once a minute
        // at or after the hour's end is stored, the hour can't change.
        guard heartRate.contains(where: { $0.time >= end && $0.bpm > 0 }) else { return false }
        let covered = Set(heartRate.filter { $0.time >= firstSleep && $0.time < end && $0.bpm > 0 }
            .map { Int($0.time.timeIntervalSince(firstSleep) / 60) })
        return covered.count * 100 >= Int(span / 60) * levelCoveragePercent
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
