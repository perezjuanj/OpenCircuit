import Foundation
import OpenCircuitKit
import SwiftData
import ZeppKit

// Decision 136 (#278): a strap night starts at its first evening sleep when the wearer stayed in bed.
//
// The rule is `HelioEveningJoin` in ZeppKit; this file only gathers its inputs from the STORE (136e). Later
// syncs do not fetch the evening's activity minutes again (the activity re-fetch starts at the night's
// end once its record arrives), so on every delivery of the night the earlier parts come from, in this
// order for any stretch of time:
//   1. this sync's own sleeps before the night (its activity blocks, an evening session record);
//   2. else the strap's auto nap stored from one, or the block decision 127 kept out (127j);
//   3. else the remembered part (136l, `LocalStore+HelioEveningMemory.swift`);
//   4. else the stored night's own earlier fragments (a night already joined).
// A window the wearer refused (a nap edited or deleted, 136l) is in the way, whichever source holds it.
// So a re-delivery or an extension of the night derives the same night, and no union delete can remove
// the joined part or its gap from Apple Health.
//
// WHOSE ROWS. Heart rate: `.heartRate` samples carrying the strap's device id. Steps: `StoredStepSample`
// rows in time the strap owns (the lead-in's rule, `LocalStore+HelioLeadIn.swift`): nothing is read
// before the strap's ownership start, and a part that starts before it never joins.

extension LocalStore {

    /// Decision 136: `night` (one of this sync's stitched strap nights, before the awake fill and the
    /// lead-in) with its earlier evening parts joined (`HelioEveningJoin.join`), and the counts. `night`
    /// itself, with no counts, when it is no overnight sleep, the strap doesn't own its start, or nothing
    /// lies before it in the evening.
    ///
    /// `sleeps` are this sync's owned stitched sleeps (`ownedNights`, `night` among them) and `blocks` the
    /// owned activity blocks that joined no night (`ActivityJoin.aloneNights`).
    func helioEveningJoin(_ night: HelioSleepSelection.Night, sleeps: [HelioSleepSelection.Night],
                          blocks: [HelioSleepSelection.Night], device: SyncDeviceID) -> HelioEveningJoin.Result {
        let unchanged = HelioEveningJoin.Result(night: night, counts: HelioEveningJoin.Counts())
        let inBedStart = night.window.start
        let log = Self.ownershipLog()
        guard HelioSleepSelection.isOvernightSleep(night), let floor = HelioEveningJoin.eveningFloor(of: night),
              floor < inBedStart, log.owns(device, at: inBedStart) else { return unchanged }
        let ownedSince = log.ownershipStart(at: inBedStart)
        let zone = night.recordedTimeZone
        func overlaps(_ a: DateInterval, _ b: DateInterval) -> Bool { a.start < b.end && b.start < a.end }
        func near(_ window: DateInterval) -> Bool { window.end > floor && window.start < night.window.end }
        let reach = DateInterval(start: floor, end: inBedStart)

        // The night's own stored row (the one it overlaps): its earlier fragments are source 3, and it is
        // in nobody's way.
        let ownRow = try? sleepSummaryOverlapping(start: night.window.start, end: night.window.end)

        var candidates: [HelioSleepSelection.Night] = []
        var blockers: [DateInterval] = []
        /// Adds `sources` (one priority level): a source in time an earlier level already covers is left
        /// out; one that runs into the night is in the way, not a part.
        func add(_ sources: [HelioSleepSelection.Night], intoTheNightBlocks: Bool = true) {
            var level: [HelioSleepSelection.Night] = []
            for source in sources where near(source.window) {
                guard source.window.end <= inBedStart else {
                    if intoTheNightBlocks { blockers.append(source.window) }
                    continue
                }
                guard !candidates.contains(where: { overlaps($0.window, source.window) }) else { continue }
                level.append(source)
            }
            candidates += level
        }

        // 1. This sync's sleeps before the night.
        add(sleeps.filter { $0.window != night.window && $0.window.end <= inBedStart } + blocks)

        // 2. The strap's auto naps and the blocks decision 127 kept out. Never a manual or edited nap, a
        //    nap not wholly the strap's, or the nap a promotion made of a written night (decision 104):
        //    those are in the way.
        let demoted = Self.helioDemotedNapStarts()
        var stored: [HelioSleepSelection.Night] = []
        for nap in (try? naps(from: floor.addingTimeInterval(-86_400), to: night.window.end)) ?? [] {
            let window = DateInterval(start: min(nap.start, nap.effectiveStart), end: max(nap.end, nap.effectiveEnd))
            guard window.end > window.start, near(window) else { continue }
            guard !nap.isManuallyAdded, !nap.isManuallyEdited, !demoted.contains(nap.start),
                  log.ownsWholly(.zeppOS, from: nap.start, to: nap.end) else {
                blockers.append(window)
                continue
            }
            let segments = nap.stagedSegments ?? [SleepSegment(start: nap.start, end: nap.end, stage: .inBed),
                                                  SleepSegment(start: nap.start, end: nap.end, stage: HelioSleepSelection.activityBlockStage)]
            stored.append(HelioSleepSelection.Night(segments: segments, window: DateInterval(start: nap.start, end: nap.end),
                                                    strapScore: nil, recordedTimeZone: zone))
        }
        for span in helioKeptOutBlockSpans(from: floor.addingTimeInterval(-86_400), to: inBedStart) where near(span) {
            stored.append(HelioSleepSelection.Night(
                segments: [SleepSegment(start: span.start, end: span.end, stage: .inBed),
                           SleepSegment(start: span.start, end: span.end, stage: HelioSleepSelection.activityBlockStage)],
                window: span, strapScore: nil, recordedTimeZone: zone))
        }
        add(stored)

        // 2b. The remembered parts (136l): after this sync's sleeps and the stored naps. A remembered window
        //     that runs into the night is the night's own start seen early, never in the way.
        let memory = helioEveningMemory(from: floor.addingTimeInterval(-86_400), to: night.window.end)
        add(memory.parts.filter(near).map { span in
            HelioSleepSelection.Night(
                segments: [SleepSegment(start: span.start, end: span.end, stage: .inBed),
                           SleepSegment(start: span.start, end: span.end, stage: HelioSleepSelection.activityBlockStage)],
                window: span, strapScore: nil, recordedTimeZone: zone)
        }, intoTheNightBlocks: false)
        // A nap the wearer edited or deleted is refused (136l): in the way, whichever source holds it.
        blockers += memory.refused

        // 4. The stored night's own earlier fragments (a night already joined), without its lead-in and
        //    its awake fill. A fragment the night now reaches over is its own, never in the way.
        if let row = ownRow, !row.isManuallyEdited, row.isStrapNight(log: log), row.inBedStart < inBedStart {
            let window = DateInterval(start: row.inBedStart, end: row.inBedEnd)
            let recorded = SleepHypnogramCodec.decode(row.hypnogramData)
            let segments = HelioSleepSelection.withoutAwakeFill(HelioSleepSelection.withoutLeadIn(recorded))
            let base = HelioSleepSelection.windowWithoutLeadIn(recorded, window: window)
            let fragments = HelioSleepSelection.inBedSpans(of: segments, window: base)
                .filter { $0.end <= inBedStart && $0.end > $0.start }
                .map { span in
                    HelioSleepSelection.Night(segments: segments.filter { $0.start >= span.start && $0.end <= span.end },
                                              window: span, strapScore: nil, recordedTimeZone: zone)
                }
            add(fragments, intoTheNightBlocks: false)
        }

        // Every other sleep near the night: stored nights other than its own row (recorded and edited
        // windows, either device).
        let lo = floor.addingTimeInterval(-2 * 86_400), hi = night.window.end.addingTimeInterval(86_400)
        for row in (try? sleepSummaries(from: lo, to: hi)) ?? [] where row !== ownRow {
            if row.inBedEnd > row.inBedStart { blockers.append(DateInterval(start: row.inBedStart, end: row.inBedEnd)) }
            if row.isManuallyEdited, row.editedInBedEnd > row.editedInBedStart {
                blockers.append(DateInterval(start: row.editedInBedStart, end: row.editedInBedEnd))
            }
        }
        blockers = blockers.filter { near($0) }
        guard candidates.contains(where: { $0.window.end <= inBedStart && $0.window.start >= floor }) else { return unchanged }

        guard let firstSleep = night.segments
            .filter({ $0.stage == .asleepCore || $0.stage == .asleepDeep || $0.stage == .asleepREM })
            .map(\.start).min() else { return unchanged }
        let from = max(reach.start, ownedSince)
        // The first hour's heart rate, and (136q) whatever is stored after it up to an hour past the night's
        // end: a minute at or after the hour's end says the hour is in. Every reader filters by time.
        let levelEnd = firstSleep.addingTimeInterval(HelioInBedLeadIn.sleepingLevelSpan)
        let to = max(levelEnd, night.window.end).addingTimeInterval(HelioInBedLeadIn.sleepingLevelSpan)
        let kindRaw = MetricKind.heartRate.rawValue
        let deviceID = device.rawValue
        let heartRate = FetchDescriptor<StoredSample>(
            predicate: #Predicate { $0.kindRaw == kindRaw && $0.deviceID == deviceID && $0.start >= from && $0.start < to && $0.value > 0 },
            sortBy: [SortDescriptor(\.start)])
        let beats = ((try? context.fetch(heartRate)) ?? []).map { HelioInBedLeadIn.HeartRateMinute(time: $0.start, bpm: $0.value) }
        let stepRows = FetchDescriptor<StoredStepSample>(
            predicate: #Predicate { $0.start < inBedStart && $0.end > from && $0.delta > 0 })
        let steps = ((try? context.fetch(stepRows)) ?? []).map { HelioInBedLeadIn.StepMinute(start: $0.start, end: $0.end, steps: $0.delta) }
        return HelioEveningJoin.join(night, candidates: candidates, blockers: blockers, ownedSince: ownedSince,
                                     heartRate: beats, steps: steps)
    }

    /// Decision 104m's marks: the starts of the naps a promotion made of a written night (any night key).
    static func helioDemotedNapStarts() -> Set<Date> {
        let raw = UserDefaults.standard.array(forKey: demotedNapNearnessExemptKey) as? [[Double]] ?? []
        return Set(raw.filter { $0.count == 2 }.map { Date(timeIntervalSince1970: $0[0]) })
    }
}
