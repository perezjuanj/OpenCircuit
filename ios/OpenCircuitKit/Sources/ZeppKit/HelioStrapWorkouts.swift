// The app's pure rules for the strap's own workout records (#226, decision 91): where each sync's walk
// starts and how far its cursor moves (91a, 91c), which records are offered for review (91c), when a
// newly offered one is announced (91e), and what a saved one becomes (91d). Same thresholds as the
// ring's detected-workout inbox (`AutomaticWorkoutDetector`, `AutomaticWorkoutInbox`,
// `AutomaticWorkoutAnnouncement`), which is not changed.

import Foundation
import OpenCircuitKit

// MARK: - Where the walk starts (91a)

public enum HelioWorkoutWalkPlan {

    /// The first-ever walk reaches this far back: the ring inbox's review window (91a).
    public static let lookback: TimeInterval = AutomaticWorkoutInbox.retention

    /// The first pass's *since*: the cursor (the newest stored or judged record's start, 91c), or
    /// `lookback` before `now` when there is none. Never more than `lookback` back however old the
    /// cursor is (every older record is past the inbox's two days), never before `notBefore` (decision
    /// 28: the strap's current ownership start), and whole seconds (the walk's *since* has seconds).
    public static func since(cursor: Date?, now: Date, notBefore: Date?) -> Date {
        let floor = now.addingTimeInterval(-lookback)
        var since = cursor.map { max($0, floor) } ?? floor
        if let notBefore { since = max(since, notBefore) }
        return Date(timeIntervalSince1970: since.timeIntervalSince1970.rounded(.down))
    }
}

/// The walk's cursor (91c), moved only over records judged for good. It stops before the first record
/// whose round failed (retried next sync, 91a) or whose verdict can still change (`notYet`), so a
/// later record judged in the same walk never carries it past one of them.
public struct HelioWorkoutWalkCursor: Equatable, Sendable {
    public private(set) var cursor: Date?
    private var blocked = false

    public init(previous: Date?) { cursor = previous }

    /// A record of the walk, in walk order. `final`: its verdict won't change on a later sync.
    public mutating func judged(start: Date, final: Bool) {
        guard !blocked else { return }
        guard final else { blocked = true; return }
        cursor = max(cursor ?? start, start)
    }

    /// A round of the walk failed: no later record moves the cursor this sync.
    public mutating func failed() { blocked = true }
}

// MARK: - Which records are offered (91c)

public enum HelioStrapWorkoutKeep {

    /// The ring's minimum (`AutomaticWorkoutDetector.minimumDuration`, 10 min; Juan's call, 91).
    public static let minimumDuration: TimeInterval = AutomaticWorkoutDetector.minimumDuration
    /// A record must have ended this long before the sync (§22.5: a record still running is unseen).
    public static let settle: TimeInterval = 5 * 60
    /// The inbox's review window (`AutomaticWorkoutInbox.retention`, two days).
    public static let retention: TimeInterval = AutomaticWorkoutInbox.retention

    /// How close to a workout already accounted for a record may start (or end) and still be the
    /// SAME stretch of exercise rather than a new one.
    ///
    /// WHY THIS IS NOT ZERO (read off the owner's own phone, prefs `workout.ownWindows.v1` +
    /// `strapWorkouts.detected.v1`): an OpenCircuit indoor walk's own window closed, and the strap
    /// opened its OWN record 1.5 s after our end — it then ran 48 min, and its first readings
    /// continue the workout's last minute (129 bpm). `overlaps` is false across a 1.5 s gap, so the
    /// inbox kept the record, announced it, and saving it would have written that same activity,
    /// heart rate and energy to Apple Health a second time. The strap does the same thing around a
    /// workout another app records with it as the heart-rate source.
    ///
    /// Two minutes is far more than the sub-second-to-seconds handover that produces the gap, and
    /// far less than the 10 min (`minimumDuration`) a record must last to be offered at all, so it
    /// cannot swallow a genuine second workout: back-to-back sessions would have to be under two
    /// minutes apart AND both at least ten minutes long.
    public static let adjoinGap: TimeInterval = 2 * 60

    public enum Reason: String, Equatable, Sendable {
        case tooShort, tooOld, notOwned, inHistory, inHealth, deleted, discarded
    }

    public enum Verdict: Equatable, Sendable {
        case keep
        case drop(Reason)
        /// Ended less than `settle` before now (or in the future): judged again on a later sync.
        case notYet

        public var isFinal: Bool { self != .notYet }
    }

    /// - Parameters:
    ///   - window: the record's `[start, start + duration)`.
    ///   - owned: the strap owns ALL of the window (decision 28; `DeviceOwnershipLog.ownsWholly`).
    ///   - history: the windows of the workouts already in the app's OWN history (our Apple Health
    ///     workouts, records saved from the inbox, and `OwnWorkoutWindows`).
    ///   - otherSourceHistory: the windows of workouts OTHER apps recorded in Apple Health (shape B:
    ///     the strap keeps its own record of a workout another app ran with it as the heart-rate
    ///     source). Best-effort — see `StrapDetectedWorkouts.healthHistory`.
    ///   - deleted: the windows of the workouts the person deleted (`WorkoutTombstones`).
    ///   - discarded: the windows of the records the person discarded.
    public static func verdict(window: DateInterval, owned: Bool, history: [DateInterval],
                               otherSourceHistory: [DateInterval] = [],
                               deleted: [DateInterval], discarded: [DateInterval], now: Date) -> Verdict {
        guard window.end <= now.addingTimeInterval(-settle) else { return .notYet }
        guard window.end >= now.addingTimeInterval(-retention) else { return .drop(.tooOld) }
        guard window.duration >= minimumDuration else { return .drop(.tooShort) }
        guard owned else { return .drop(.notOwned) }
        if let reason = covering(window, history: history, otherSourceHistory: otherSourceHistory,
                                 deleted: deleted, discarded: discarded) {
            return .drop(reason)
        }
        return .keep
    }

    /// Why `window` is already accounted for, or nil when nothing covers it. THE one rule: `verdict`
    /// and the inbox's post-walk reconcile both go through here, so neither can drift from the other
    /// (they used to share only `overlaps`, and the reconcile is what removes a record the inbox is
    /// already holding).
    ///
    /// The app's own workouts and Apple Health's adjoin within `adjoinGap`; a deletion or a discard
    /// has to OVERLAP. A tombstone and a discard are the person's decision about one specific
    /// stretch, identified by its own window — widening those would throw away a neighbouring
    /// record they never saw, which is the opposite of what either gesture asked for.
    public static func covering(_ window: DateInterval, history: [DateInterval],
                                otherSourceHistory: [DateInterval],
                                deleted: [DateInterval], discarded: [DateInterval]) -> Reason? {
        if history.contains(where: { adjoinsOrOverlaps($0, window) }) { return .inHistory }
        if otherSourceHistory.contains(where: { adjoinsOrOverlaps($0, window) }) { return .inHealth }
        if deleted.contains(where: { overlaps($0, window) }) { return .deleted }
        if discarded.contains(where: { overlaps($0, window) }) { return .discarded }
        return nil
    }

    /// Whether two windows share time; touching ends count, as `WorkoutTombstones.suppresses` does.
    public static func overlaps(_ a: DateInterval, _ b: DateInterval) -> Bool {
        a.start <= b.end && b.start <= a.end
    }

    /// Whether two windows share time OR sit within `gap` of each other, in either order. Separate
    /// from `overlaps`, whose exact touching semantics `WorkoutTombstones` shares.
    /// `gap: 0` is `overlaps` — which is the bug this exists to fix, so never default it to zero.
    public static func adjoinsOrOverlaps(_ a: DateInterval, _ b: DateInterval,
                                        gap: TimeInterval = adjoinGap) -> Bool {
        a.start <= b.end.addingTimeInterval(gap) && b.start <= a.end.addingTimeInterval(gap)
    }
}

// MARK: - The one notification (91e)

public enum HelioStrapWorkoutAnnouncement {
    /// The ring's rule: only within 24 h of the workout's END (`AutomaticWorkoutAnnouncement.maxAge`).
    public static let maxAge: TimeInterval = AutomaticWorkoutAnnouncement.maxAge

    /// Announce a newly kept record once: within `maxAge` of its end, and never for a start already
    /// announced (the record's identity, 91c).
    public static func shouldAnnounce(start: Date, end: Date, announced: Set<Date>, now: Date) -> Bool {
        now.timeIntervalSince(end) <= maxAge && !announced.contains(start)
    }
}

// MARK: - What a saved record becomes (91d)

public enum HelioStrapWorkoutImport {

    /// The record as the strap workout summary the strap's Health write path takes: the chosen sport,
    /// the record's own window (no pauses, no link gaps), the strap's kcal (`16.1`) as the workout's
    /// energy, its average and maximum heart rate (`19.x`, else the readings'), and zones from the
    /// readings. No distance and no route: the strap has no GPS (§22.4).
    public static func summary(_ record: ZeppWorkoutRecord, sport: WorkoutSportType, zones: HeartRateZones) -> StrapWorkoutSummary {
        let window = record.summary.window
        let readings = samples(record)
        let bpms = readings.map(\.bpm)
        let summary = WorkoutSummary(
            sport: sport,
            startDate: window.start,
            endDate: window.end,
            avgHR: record.summary.averageHeartRate ?? (bpms.isEmpty ? nil : bpms.reduce(0, +) / bpms.count),
            maxHR: record.summary.maximumHeartRate ?? bpms.max(),
            estimatedActiveKcal: record.summary.kilocalories.map(Double.init),
            zoneBreakdown: HRZoneClassifier.timeInZonesHeld(hrSamples: readings, zones: zones, sessionEnd: window.end),
            distanceMeters: nil,
            hasRoute: false,
            hrSampleCount: readings.count,
            steps: nil,
            usedFormulaMaxHR: zones.maxHRIsAutomatic)
        return StrapWorkoutSummary(summary: summary, activeSeconds: window.duration, pauses: [], gaps: [])
    }

    /// The readings, each over its own second and never past the workout's end, one per instant.
    public static func samples(_ record: ZeppWorkoutRecord) -> [HRSample] {
        let end = record.summary.end
        var seen = Set<Date>()
        return record.heartRate
            .filter { $0.time < end && seen.insert($0.time).inserted }
            .sorted { $0.time < $1.time }
            .map { HRSample(bpm: $0.bpm, start: $0.time, end: min($0.time.addingTimeInterval(1), end)) }
    }
}
