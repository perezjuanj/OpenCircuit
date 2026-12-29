// AutomaticWorkoutDetection.swift — reconstruct potential workouts from the ring's
// store-and-forward sport stream (#179).
//
// RingConn's automatic recognition runs on the ring. Captures prove that `05 23 01/00 00` toggles
// it and channel 0x02 drains `0x4d` pages containing 10-second HR/step records. The official 4.2.1
// UI states that a continuous workout must last at least 10 minutes. No stable activity-type field
// exists in the captured records; walk/run can only be suggested from cadence, so the UI requires
// explicit type confirmation and leaves stationary activities unlabeled.

import Foundation

/// Decoder for a historical sport page (`0x4d`).
public enum HistoricalSportFrame {
    public static let opcode: UInt8 = 0x4d
    public static let recordLength = 11
    public static let intervalSeconds: TimeInterval = 10

    public struct Sample: Equatable, Codable, Sendable {
        /// End of the 10-second interval, in the ring's cursor space.
        public let cursor: UInt32
        public let heartRate: Int?
        public let steps: Int
        /// Five still-undecoded quality/perfusion bytes retained for future classifier RE.
        public let auxiliary: [UInt8]

        public init(cursor: UInt32, heartRate: Int?, steps: Int, auxiliary: [UInt8] = []) {
            self.cursor = cursor
            self.heartRate = heartRate
            self.steps = steps
            self.auxiliary = auxiliary
        }

        public var endDate: Date {
            Date(timeIntervalSince1970: TimeInterval(Command.syncEpoch) + TimeInterval(cursor))
        }
    }

    /// Decode all complete 11-byte records from one XOR-valid `0x4d` page.
    ///
    /// Byte 2 is a remaining-record/page countdown, not the number of records in this frame.
    /// The payload therefore runs from byte 3 through the byte before the XOR trailer.
    public static func decode(_ frame: [UInt8]) -> [Sample]? {
        guard frame.count >= 4,
              frame[0] == opcode,
              Frame.isValid(frame) else { return nil }

        let payload = Array(frame[3 ..< frame.count - 1])
        guard payload.count % recordLength == 0 else { return nil }

        return stride(from: 0, to: payload.count, by: recordLength).map { offset in
            let record = Array(payload[offset ..< offset + recordLength])
            let cursor = UInt32(record[0]) << 24
                | UInt32(record[1]) << 16
                | UInt32(record[2]) << 8
                | UInt32(record[3])
            let bpm = Int(record[4])
            return Sample(
                cursor: cursor,
                heartRate: LiveHR.validBPM.contains(bpm) ? bpm : nil,
                steps: Int(record[5]),
                auxiliary: Array(record[6 ..< recordLength])
            )
        }
    }
}

/// Inclusive range of ring cursors covered by a bout. This — not the first-sample cursor — is the
/// durable identity of a detected workout: the first cursor MOVES whenever the two-day retention
/// prune eats the bout's head or pages arrive out of order across drains, and keying notified/
/// dismissed state to it let one stuck 19.7 h bout re-notify 10× and survive 4 dismissals
/// (device-proven 2026-08-17). Overlap, not equality, is the "same bout" test.
public struct CursorSpan: Codable, Equatable, Sendable {
    public let start: UInt32
    public let end: UInt32

    public init(start: UInt32, end: UInt32) {
        self.start = start
        self.end = end
    }

    /// Degenerate single-cursor span.
    public init(point: UInt32) {
        self.start = point
        self.end = point
    }

    /// Migrate a v1 head-cursor bookkeeping entry. A v1 cursor is the bout head AS OF the moment it
    /// was recorded, and the retention prune only ever moves a head FORWARD — so the bout the
    /// cursor belonged to lies within `retention` AFTER it, never before. A degenerate point span
    /// provably fails here: on the field device every recorded head was a past prune cutoff, so by
    /// the next rebuild the surviving span started strictly after it (review 2026-08-17, MAJOR).
    /// Widening forward by the retention window restores the overlap; the over-suppression risk is
    /// bounded to bouts starting within 48 h after an already-reviewed head, and stale spans are
    /// pruned away once they can no longer overlap anything (`prunedToRelevant`).
    public static func migratedFromLegacyCursor(
        _ cursor: UInt32,
        retention: TimeInterval = AutomaticWorkoutInbox.retention
    ) -> CursorSpan {
        CursorSpan(start: cursor, end: cursor &+ UInt32(max(retention, 0)))
    }

    public func overlaps(_ other: CursorSpan) -> Bool {
        start <= other.end && other.start <= end
    }

    /// The ring-cursor span of a wall-clock window — e.g. a MANUAL workout, so the ring's buffered
    /// sport records for it are never offered back as an automatically detected workout
    /// (tester report 2026-09-27). Clamped at the epoch; `end < start` collapses to a point.
    public init(window: DateInterval) {
        func cursor(_ d: Date) -> UInt32 {
            let s = d.timeIntervalSince1970 - TimeInterval(Command.syncEpoch)
            return UInt32(clamping: Int64(max(s, 0).rounded(.down)))
        }
        let a = cursor(window.start), b = cursor(window.end)
        self.init(start: a, end: max(a, b))
    }
}

public extension [CursorSpan] {
    /// Drop spans that can no longer matter: `AutomaticWorkoutInbox.rebuild` only retains samples
    /// whose end lies within `retention` of `now`, so a span ending before that horizon can never
    /// overlap a future candidate. Bounds the otherwise append-only notified/resolved bookkeeping
    /// and caps how long a widened legacy span can over-suppress.
    func prunedToRelevant(
        now: Date,
        retention: TimeInterval = AutomaticWorkoutInbox.retention
    ) -> [CursorSpan] {
        let horizon = now.addingTimeInterval(-Swift.max(retention, 0))
            .timeIntervalSince1970 - TimeInterval(Command.syncEpoch)
        return filter { TimeInterval($0.end) >= horizon }
    }
}

/// Reconstructs retroactive potential-workout periods from historical sport samples.
public enum AutomaticWorkoutDetector {
    public enum SuggestedKind: String, Equatable, Sendable {
        case walking
        case running
    }

    public struct Candidate: Equatable, Identifiable, Sendable {
        public let start: Date
        public let end: Date
        public let samples: [HistoricalSportFrame.Sample]
        public let suggestedKind: SuggestedKind?

        /// Stable across retransmitted and later pages because it is the first ring cursor in the
        /// bout, not an app-generated UUID or the still-growing end cursor.
        public var id: UInt32 { samples.first?.cursor ?? 0 }

        /// The bout's durable identity for notified/dismissed bookkeeping. `id` (the first cursor)
        /// is only stable for SwiftUI list diffing within one rebuild; across rebuilds the prune
        /// and page arrival move it — see `CursorSpan`.
        public var cursorSpan: CursorSpan {
            CursorSpan(start: samples.first?.cursor ?? 0, end: samples.last?.cursor ?? 0)
        }

        public var duration: TimeInterval { end.timeIntervalSince(start) }
        public var steps: Int { samples.reduce(0) { $0 + $1.steps } }
        public var averageHeartRate: Double? {
            let values = samples.compactMap(\.heartRate)
            guard !values.isEmpty else { return nil }
            return Double(values.reduce(0, +)) / Double(values.count)
        }
        public var maximumHeartRate: Int? { samples.compactMap(\.heartRate).max() }

        public init(start: Date,
                    end: Date,
                    samples: [HistoricalSportFrame.Sample],
                    suggestedKind: SuggestedKind?) {
            self.start = start
            self.end = end
            self.samples = samples
            self.suggestedKind = suggestedKind
        }
    }

    /// RingConn 4.2.1's documented minimum continuous recognition period.
    public static let minimumDuration: TimeInterval = 10 * 60

    /// Group ordered 10-second samples into workout candidates. The period begins one sample
    /// interval before the first record's end timestamp, preserving the automatic-detection lead-in
    /// instead of reporting the later sync/confirmation time.
    public static func detect(
        samples: [HistoricalSportFrame.Sample],
        minimumDuration: TimeInterval = minimumDuration,
        maximumGap: TimeInterval = 30,
        minimumCoverage: Double = 0.7
    ) -> [Candidate] {
        guard !samples.isEmpty, minimumDuration > 0 else { return [] }

        // A retransmitted page can repeat cursors. Prefer the duplicate with a valid HR reading,
        // then sort once so grouping is deterministic across page order.
        var unique: [UInt32: HistoricalSportFrame.Sample] = [:]
        for sample in samples {
            if unique[sample.cursor]?.heartRate == nil || sample.heartRate != nil {
                unique[sample.cursor] = sample
            }
        }
        let ordered = unique.values.sorted { $0.cursor < $1.cursor }
        guard let first = ordered.first else { return [] }

        var groups: [[HistoricalSportFrame.Sample]] = [[first]]
        for sample in ordered.dropFirst() {
            let previous = groups[groups.count - 1].last!
            let gap = sample.endDate.timeIntervalSince(previous.endDate)
            if gap > 0, gap <= maximumGap {
                groups[groups.count - 1].append(sample)
            } else {
                groups.append([sample])
            }
        }

        return groups.compactMap { group in
            guard let first = group.first, let last = group.last else { return nil }
            let start = first.endDate.addingTimeInterval(-HistoricalSportFrame.intervalSeconds)
            let end = last.endDate
            let duration = end.timeIntervalSince(start)
            let observed = Double(group.count) * HistoricalSportFrame.intervalSeconds
            guard duration >= minimumDuration,
                  observed / duration >= min(max(minimumCoverage, 0), 1) else { return nil }

            let stepRate = Double(group.reduce(0) { $0 + $1.steps }) / duration * 60
            // Type is only a suggestion: 0x4d exposes cadence but not the ring classifier's label.
            // Stationary/cycling/rowing/yoga/basketball candidates intentionally remain unlabeled.
            let kind: SuggestedKind? = stepRate >= 130 ? .running : (stepRate >= 45 ? .walking : nil)
            return Candidate(start: start, end: end, samples: group, suggestedKind: kind)
        }
    }
}

/// Pure state transition for the app's two-day detected-workout inbox. Keeping this out of
/// `RingSession` makes retransmission, retention, and reviewed-item behavior replay-testable without
/// CoreBluetooth or UserDefaults; the app layer only persists the returned normalized samples.
public enum AutomaticWorkoutInbox {
    public struct State: Equatable, Sendable {
        public let samples: [HistoricalSportFrame.Sample]
        public let candidates: [AutomaticWorkoutDetector.Candidate]

        public init(samples: [HistoricalSportFrame.Sample],
                    candidates: [AutomaticWorkoutDetector.Candidate]) {
            self.samples = samples
            self.candidates = candidates
        }
    }

    public static let retention: TimeInterval = 2 * 24 * 60 * 60

    /// Merge page retransmissions, prune expired records, reconstruct bouts, and suppress any bout
    /// that overlaps a span the user already saved/dismissed. Prefer a duplicate with valid HR.
    ///
    /// Suppression is span-OVERLAP, not first-cursor equality: the retention prune below runs with
    /// `now` on every rebuild, so a long bout's first cursor advances as the cutoff crosses it, and
    /// an equality key resurrects the dismissed bout with a fresh head on every merge.
    public static func rebuild(
        existing: [HistoricalSportFrame.Sample],
        incoming: [HistoricalSportFrame.Sample],
        resolvedSpans: [CursorSpan],
        now: Date = Date(),
        retention: TimeInterval = retention
    ) -> State {
        var unique: [UInt32: HistoricalSportFrame.Sample] = [:]
        for sample in existing + incoming {
            if unique[sample.cursor]?.heartRate == nil || sample.heartRate != nil {
                unique[sample.cursor] = sample
            }
        }
        let cutoff = now.addingTimeInterval(-max(retention, 0))
        let retained = unique.values
            .filter { $0.endDate >= cutoff }
            .sorted { $0.cursor < $1.cursor }
        let candidates = AutomaticWorkoutDetector.detect(samples: retained)
            .filter { candidate in
                let span = candidate.cursorSpan
                return !resolvedSpans.contains { $0.overlaps(span) }
            }
        return State(samples: retained, candidates: candidates)
    }
}

/// Pure gate for the one-time "Possible workout detected" push. Kept out of `RingSession` so the
/// two field failure modes — a bout re-announced because its head cursor moved, and a days-old bout
/// announced as if it just happened — stay replay-testable without UserNotifications.
public enum AutomaticWorkoutAnnouncement {
    /// A push is only useful in the day after the bout ENDS; past this age the two-day review
    /// inbox is the surface, not a notification. 24 h (not 12) so a once-a-morning syncer still
    /// gets the push for yesterday morning's workout — the span-overlap dedup, not this age cut,
    /// is what prevents repeats (review 2026-08-17).
    public static let maxAge: TimeInterval = 24 * 3600

    /// How long after a bout's last record it counts as over. The strap's inbox uses the same 5 min.
    public static let settle: TimeInterval = 5 * 60

    /// Whether the bout is over, so its announced length is the whole workout. The app drains in the
    /// background, so a sync can land mid-workout, and a bout is announced only once.
    ///
    /// Settled `settle` after its last record, or after the phone last received a new one, whichever is
    /// later: `end` is on the ring's clock, which can run minutes slow uncorrected (decision 109). Then
    /// it depends on the ring's own event log. A closed activity session: over. An open one: never,
    /// because the ring can answer "empty" while it holds that session's records back (decision 110);
    /// the log itself drops a session whose end got lost after `RingEventLog.openSessionCap`. A log that
    /// can't say (`.unknown`): once the channel is emptied with that much time gone.
    public static func isSettled(
        end: Date,
        activity: RingActivityDrain.Activity,
        newRecordsAt: Date?,
        emptiedAt: Date?,
        now: Date
    ) -> Bool {
        let over = max(end, newRecordsAt ?? end).addingTimeInterval(settle)
        switch activity {
        case .open: return false
        case .closed: return now >= over
        case .unknown: return emptiedAt.map { $0 >= over } ?? false
        }
    }

    public static func shouldAnnounce(
        _ candidate: AutomaticWorkoutDetector.Candidate,
        announcedSpans: [CursorSpan],
        now: Date,
        maxAge: TimeInterval = maxAge
    ) -> Bool {
        guard now.timeIntervalSince(candidate.end) <= maxAge else { return false }
        let span = candidate.cursorSpan
        return !announcedSpans.contains { $0.overlaps(span) }
    }
}

/// Converts a user-confirmed candidate into the same analytics payload used by a live workout.
/// HealthKit remains an app-layer concern; this preparation is pure and preserves only real ring HR.
public enum AutomaticWorkoutConfirmation {
    public struct Prepared: Equatable, Sendable {
        public let summary: WorkoutSummary
        public let heartRateSamples: [HRSample]

        public init(summary: WorkoutSummary, heartRateSamples: [HRSample]) {
            self.summary = summary
            self.heartRateSamples = heartRateSamples
        }
    }

    public static func prepare(
        candidate: AutomaticWorkoutDetector.Candidate,
        sport: WorkoutSportType,
        profile: UserProfile,
        zones: HeartRateZones? = nil
    ) -> Prepared {
        let aggregator = WorkoutSessionAggregator(startDate: candidate.start, userAge: profile.age, zones: zones)
        for sample in candidate.samples {
            guard let bpm = sample.heartRate else { continue }
            aggregator.add(sample: HRSample(
                bpm: bpm,
                start: sample.endDate.addingTimeInterval(-HistoricalSportFrame.intervalSeconds),
                end: sample.endDate
            ))
        }
        let summary = aggregator.finalize(
            sport: sport,
            endDate: candidate.end,
            distanceMeters: nil,
            hasRoute: false,
            profile: profile,
            steps: candidate.steps > 0 ? candidate.steps : nil
        )
        return Prepared(summary: summary, heartRateSamples: aggregator.collectedSamples)
    }
}
