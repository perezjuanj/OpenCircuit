import Foundation
import OpenCircuitKit
import SwiftData
import ZeppKit

// Decision 127 (#497): a nap candidate made of activity blocks alone is stored only near the strap's
// recent sleeping heart rate.
//
// The arithmetic is `HelioNapHeartRate` in ZeppKit; this file only gathers its inputs:
// - the candidate's own kind-sleep minutes, from the sync's fetched activity minutes (the minutes the
//   block was built from, 73b: every block nap is re-derived from them on every sync, 76d);
// - each night's level, from the strap's own STORED rows: nights the strap owns (decision 28a, the
//   device you went to bed with) and `.heartRate` samples carrying the strap's device id, in time it
//   owns (decision 28), the same rows decision 74's awake fill and decision 77's lead-in read.
//
// It never deletes or rewrites anything (127f): a candidate it keeps out is simply not saved.

extension LocalStore {

    /// Decision 127: whether `nap` (one of `HelioSleepSelection.naps`' naps, every other nap rule passed)
    /// is kept out as no nap: a candidate of activity blocks alone (127a) whose level is more than
    /// `HelioNapHeartRate.marginBPM` above the strap's sleeping level (127b–127d). False whenever it is
    /// not judged: it holds no block of `blocks`, or it holds one of `candidates` that is not a block
    /// (a `0x48` session's sleep), or the evidence is missing (127e).
    ///
    /// `candidates` are every sleep the nap split judged (`storeNaps`' candidates), `blocks` the sync's
    /// owned activity blocks that joined no night (76a), `minutes` the sync's fetched activity minutes.
    func helioNapIsAboveSleepingHeartRate(_ nap: HelioSleepSelection.Night, candidates: [HelioSleepSelection.Night],
                                          blocks: [HelioSleepSelection.Night], minutes: [ZeppActivityMinute],
                                          device: SyncDeviceID) -> Bool {
        helioNapHeartRateVerdict(nap, candidates: candidates, blocks: blocks, minutes: minutes, device: device)
            .map { !$0.keepsNap } ?? false
    }

    /// Decision 127: the verdict on `nap`, or nil when 127a leaves it unjudged.
    func helioNapHeartRateVerdict(_ nap: HelioSleepSelection.Night, candidates: [HelioSleepSelection.Night],
                                  blocks: [HelioSleepSelection.Night], minutes: [ZeppActivityMinute],
                                  device: SyncDeviceID) -> HelioNapHeartRate.Verdict? {
        func within(_ part: HelioSleepSelection.Night) -> Bool {
            nap.window.start <= part.window.start && part.window.end <= nap.window.end
        }
        // 127a: activity blocks alone. A stitched nap's window is the union of its parts. The second clause
        // (a `0x48` session's sleep inside the nap) is a BACKSTOP: a block within 60 min of a session joins
        // that session's sleep (73c), so on the production path a nap holding both should not occur.
        guard blocks.contains(where: within),
              !candidates.contains(where: { within($0) && !blocks.contains($0) }) else { return nil }
        return HelioNapHeartRate.verdict(napReadings: HelioNapHeartRate.napMinuteReadings(nap, minutes: minutes),
                                         nightLevels: helioSleepingNightLevels(before: nap.window.start, device: device))
    }

    /// Decision 127c: one level per strap night stored within `HelioNapHeartRate.nightLookBack` before
    /// `instant` (its recorded in-bed end in `(instant − 14 d, instant]`), oldest first, nil for a night
    /// with no strap heart rate in its asleep segments. A night is the strap's when the strap owns it
    /// (28a, `owner(ofNightFrom:to:)`); its asleep segments are the stored hypnogram's, the recorded one
    /// for a manually edited night (the strap's own staging, which the edit never touches; none kept:
    /// no level). Samples: `.heartRate` rows with `device`'s id, in time `device` owns.
    func helioSleepingNightLevels(before instant: Date, device: SyncDeviceID) -> [Double?] {
        let from = instant.addingTimeInterval(-HelioNapHeartRate.nightLookBack)
        let rows = FetchDescriptor<StoredSleepSummary>(
            predicate: #Predicate { $0.inBedEnd > from && $0.inBedEnd <= instant },
            sortBy: [SortDescriptor(\.inBedStart)])
        let log = Self.ownershipLog()
        let family = DeviceOwnershipLog.Family(timeline: device)
        let kindRaw = MetricKind.heartRate.rawValue
        let deviceID = device.rawValue
        return ((try? context.fetch(rows)) ?? [])
            .filter { $0.inBedEnd > $0.inBedStart && log.owner(ofNightFrom: $0.inBedStart, to: $0.inBedEnd) == family }
            .map { row -> Double? in
                let segments = SleepHypnogramCodec.decode(row.isManuallyEdited ? row.recordedHypnogramData : row.hypnogramData)
                guard let start = segments.map(\.start).min(), let end = segments.map(\.end).max(), end > start else { return nil }
                let samples = FetchDescriptor<StoredSample>(
                    predicate: #Predicate { $0.kindRaw == kindRaw && $0.deviceID == deviceID && $0.start >= start && $0.start < end && $0.value > 0 })
                let beats = ((try? context.fetch(samples)) ?? [])
                    .filter { log.owns(device, at: $0.start) }
                    .map { HelioInBedLeadIn.HeartRateMinute(time: $0.start, bpm: $0.value) }
                return HelioNapHeartRate.nightLevel(segments: segments, heartRate: beats)
            }
    }
}
