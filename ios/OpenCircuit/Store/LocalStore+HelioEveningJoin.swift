import Foundation
import OpenCircuitKit
import SwiftData
import ZeppKit

// Decision 136 (#278): a strap night starts at its first evening sleep when the wearer stayed in bed.
//
// Decision 136t: judged ONCE, when the night is over, right before its first write to Apple Health, and the
// answer is kept. The rule is `HelioEveningJoin` in ZeppKit. This file is the one store step that judges
// (`judgeHelioEveningNights`, run by every strap flush through `HelioConnection.strapNights`, also when
// Health is unavailable, not authorized or the flush is skipped) and the one reader of the kept answer for a
// sync (`helioEveningVerdictApplied`, from `storeNights`). Before a night is judged nothing joins anywhere:
// its first part is what it is without 136.
//
// The parts come from the STORE only, in this order for any stretch of time: the strap's auto naps and the
// blocks decision 127 kept out (127j), then the remembered parts (136l/136p). Every sleep a sync saw before
// the night is one of those by the time the step runs. A window the wearer refused (a nap edited or deleted,
// 136l/136r) is in the way, whichever source holds it.
//
// WHOSE ROWS. Heart rate: `.heartRate` samples carrying the strap's device id. Steps: `StoredStepSample`
// rows in time the strap owns (the lead-in's rule, `LocalStore+HelioLeadIn.swift`): nothing is read
// before the strap's ownership start, and a part that starts before it never joins.

extension LocalStore {

    /// 136w: `night` (one of a sync's stitched strap nights, before the awake fill and the lead-in) with its
    /// kept answer laid on it (`HelioEveningJoin.apply`), and the answer's counts. `night` itself, with no
    /// counts, when it has no answer yet.
    func helioEveningVerdictApplied(_ night: HelioSleepSelection.Night) -> (night: HelioSleepSelection.Night, counts: HelioEveningJoin.Counts) {
        guard let verdict = helioEveningVerdict(for: night.window) else { return (night, HelioEveningJoin.Counts()) }
        return (HelioEveningJoin.apply(verdict.joinedParts(zone: night.recordedTimeZone), to: night), verdict.counts)
    }

    /// Decision 136u: the evening step. Every stored strap night that is over and may still go to Apple Health
    /// gets its answer, kept, and the row takes the joined parts. Returns the windows of the nights HELD for
    /// complete data (136v), which this flush must not offer to Health.
    ///
    /// A row is looked at when the strap owns it, it isn't edited, it has a hypnogram, it began within the
    /// backstop's lookback, its Health record allows it (`storedNightAwaitsHealth`: none, or the row extends
    /// the written span, 58b; so a night already written without an answer is never judged unless the strap
    /// extends it, 136z), and it is over: by `SleepHealthGate.isReadyToWrite` with `finalization` (the flush's
    /// own gate) and, for a night no sync `carried` here, by the backstop's own rule too (a later night
    /// exists, or `strapNewestNightHealthBuffer` has passed since its end, or `finalization` covers it).
    ///
    /// Such a row with no answer:
    /// - shorter than its first hour: no answer, written as is (judged before any later extension's rewrite);
    /// - the strap's activity cursor before the end of its first hour, and no more than
    ///   `strapNewestNightHealthBuffer` since its end: held, no answer. No activity cursor at all (136ac: no
    ///   activity round ever stored a minute, the first sync after pairing) holds nothing: there is no fetch
    ///   to wait for, and with no heart rate stored the answer is "not joined", master's result;
    /// - else judged (`HelioEveningJoin.join`) on what is stored, and the answer is kept.
    ///
    /// The night is rebuilt in the zone the strap recorded it in (136ad, `helioRecordedZone`), else the phone's,
    /// so 18:00 and its key are the recorded ones.
    ///
    /// Then the answer is applied (also an answer kept by an earlier flush whose save never happened, 136x): in
    /// ONE save the joined row and the removal of the naps its parts came from. Applying twice changes nothing.
    /// A night whose save fails is held too, so Health never gets it without its parts. Nothing at all with an
    /// empty ownership log (a ring-only install).
    @discardableResult
    func judgeHelioEveningNights(carried: [[SleepSegment]], timeline: SyncDeviceID, now: Date,
                                 finalization: SleepFocusFinalization.Nights = .none) -> [DateInterval] {
        let log = Self.ownershipLog()
        guard !log.isEmpty, let newest = newestSleepNightKey(notAfter: now) else { return [] }
        let family = DeviceOwnershipLog.Family(timeline: timeline)
        func overlaps(_ a: DateInterval, _ b: DateInterval) -> Bool { a.start < b.end && b.start < a.end }
        let carriedWindows = carried.compactMap { night -> DateInterval? in
            guard let start = night.map(\.start).min(), let end = night.map(\.end).max(), end > start else { return nil }
            return DateInterval(start: start, end: end)
        }
        let since = now.addingTimeInterval(-Self.strapNightHealthLookback)
        let descriptor = FetchDescriptor<StoredSleepSummary>(predicate: #Predicate { $0.inBedStart >= since },
                                                             sortBy: [SortDescriptor(\.night, order: .forward)])
        let activityCursor = helioFetchCursors(device: timeline)[.activity]
        var held: [DateInterval] = []
        for row in (try? context.fetch(descriptor)) ?? [] {
            guard row.inBedEnd > row.inBedStart, !row.isManuallyEdited,
                  log.owner(ofNightFrom: row.inBedStart, to: row.inBedEnd) == family else { continue }
            let recorded = SleepHypnogramCodec.decode(row.hypnogramData)
            guard let start = recorded.map(\.start).min(), let end = recorded.map(\.end).max(), end > start,
                  storedNightAwaitsHealth(storedNight: row.night, window: DateInterval(start: start, end: end)) else { continue }
            let nightEnd = max(row.inBedEnd, end)
            let stored = DateInterval(start: min(row.inBedStart, start), end: nightEnd)
            let isOver = SleepHealthGate.isReadyToWrite(latestSegmentEnd: nightEnd, now: now, finalized: finalization.finalizes(recorded))
                && (carriedWindows.contains { overlaps($0, stored) } || row.night < newest
                    || now.timeIntervalSince(nightEnd) > Self.strapNewestNightHealthBuffer
                    || finalization.finalizes(sleepStart: SleepFocusFinalization.sleepStart(of: recorded), nightEndingAt: nightEnd))
            guard isOver else { continue }
            let segments = HelioSleepSelection.withoutAwakeFill(HelioSleepSelection.withoutLeadIn(recorded))
            let base = HelioSleepSelection.Night(
                segments: segments, window: HelioSleepSelection.windowWithoutLeadIn(recorded, window: DateInterval(start: row.inBedStart, end: row.inBedEnd)),
                strapScore: nil, recordedTimeZone: helioRecordedZone(overlapping: DateInterval(start: row.inBedStart, end: row.inBedEnd)))
            var verdict = helioEveningVerdict(for: base.window)
            if verdict == nil {
                guard let firstSleep = segments.filter({ Self.isAsleepStage($0.stage) }).map(\.start).min() else { continue }
                let hourEnd = firstSleep.addingTimeInterval(HelioInBedLeadIn.sleepingLevelSpan)
                guard base.window.end >= hourEnd else { continue }
                if let activityCursor, activityCursor < hourEnd, now.timeIntervalSince(nightEnd) <= Self.strapNewestNightHealthBuffer {
                    held.append(stored)
                    continue
                }
                let result = judgeHelioEvening(base, firstSleep: firstSleep, device: timeline)
                guard !result.isPending else { continue }
                let judged = HelioEveningVerdicts.Verdict(
                    record: [base.window.start.timeIntervalSince1970, base.window.end.timeIntervalSince1970],
                    parts: result.parts.map { joined in
                        HelioEveningVerdicts.Verdict.Part(window: [joined.part.window.start.timeIntervalSince1970, joined.part.window.end.timeIntervalSince1970],
                                                        segments: joined.part.segments, gapAsleep: joined.gap == .asleep)
                    },
                    notJoined: result.counts.notJoined)
                // 136x: the answer first, then the row.
                Self.keepHelioEveningVerdict(judged, now: now)
                helioLog.notice("helio: evening step: joinedAsleep=\(result.counts.joinedAsleep, privacy: .public) joinedAwake=\(result.counts.joinedAwake, privacy: .public) notJoined=\(result.counts.notJoined, privacy: .public)")
                verdict = judged
            }
            guard let verdict else { continue }
            let joined = HelioEveningJoin.apply(verdict.joinedParts(zone: base.recordedTimeZone), to: base)
            guard joined != base else { continue }
            if !saveHelioEveningJoin(joined, record: base, device: timeline) { held.append(stored) }
        }
        return held
    }

    /// 136x: the save of a joined row. Replaceable only by tests (a save that fails, standing in for a stop
    /// between the kept answer and the row).
    static var eveningJoinWillSave: @MainActor () throws -> Void = {}

    /// 136x: `joined` stored over its row, and the strap's auto naps its parts came from removed, in the one
    /// save `saveHelioNight` makes. The night gets its awake fill and lead-in (136h); its skin temperature is
    /// judged over the record's own sleep (`record`), as without the join. A removed nap's Health span is
    /// remembered for the pruned-nap clean after the save, as `pruneAutoNaps` does.
    private func saveHelioEveningJoin(_ joined: HelioSleepSelection.Night, record: HelioSleepSelection.Night, device: SyncDeviceID) -> Bool {
        guard (try? Self.eveningJoinWillSave()) != nil else { return false }
        let parts = joined.window.start < record.window.start ? DateInterval(start: joined.window.start, end: record.window.start) : nil
        let naps = parts.map { autoNaps(overlapping: $0.start, to: $0.end) } ?? []
        let spans = naps.compactMap(prunedNapHealthSpan)
        for nap in naps { context.delete(nap) }
        let filled = helioAwakeFilled(joined, device: device)
        let night = helioWithLeadIn(filled, device: device)
        let outcome = try? saveHelioNight(night, device: device, replacingStoredCopy: true, temperatureSpans: record.sleepSpans)
        guard outcome == .inserted || outcome == .updated, !context.hasChanges else {
            context.rollback()
            return false
        }
        for span in spans { rememberPrunedNapHealthSpan(span) }
        return true
    }

    /// 136b-136d on the store: `night`'s earlier parts (the stored auto naps and kept-out blocks, then the
    /// remembered parts), the sleeps in the way, and the strap's own heart rate and steps from the evening
    /// floor (or its ownership start) to the end of the night's first hour.
    private func judgeHelioEvening(_ night: HelioSleepSelection.Night, firstSleep: Date, device: SyncDeviceID) -> HelioEveningJoin.Result {
        let inBedStart = night.window.start
        let log = Self.ownershipLog()
        guard HelioSleepSelection.isOvernightSleep(night), let floor = HelioEveningJoin.eveningFloor(of: night),
              floor < inBedStart, log.owns(device, at: inBedStart) else {
            return HelioEveningJoin.join(night, candidates: [], blockers: [], ownedSince: .distantPast, heartRate: [], steps: [])
        }
        let ownedSince = log.ownershipStart(at: inBedStart)
        let zone = night.recordedTimeZone
        func overlaps(_ a: DateInterval, _ b: DateInterval) -> Bool { a.start < b.end && b.start < a.end }
        func near(_ window: DateInterval) -> Bool { window.end > floor && window.start < night.window.end }
        func generic(_ span: DateInterval) -> HelioSleepSelection.Night {
            HelioSleepSelection.Night(segments: [SleepSegment(start: span.start, end: span.end, stage: .inBed),
                                                 SleepSegment(start: span.start, end: span.end, stage: HelioSleepSelection.activityBlockStage)],
                                      window: span, strapScore: nil, recordedTimeZone: zone)
        }
        let ownRow = try? sleepSummaryOverlapping(start: night.window.start, end: night.window.end)

        var candidates: [HelioSleepSelection.Night] = []
        var blockers: [DateInterval] = []
        /// Adds `sources` (one priority level): a source in time an earlier level already covers is left
        /// out; one that runs into the night is in the way (`intoTheNightBlocks`) or ignored.
        func add(_ sources: [HelioSleepSelection.Night], intoTheNightBlocks: Bool) {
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

        // The strap's auto naps and the blocks decision 127 kept out. Never a manual or edited nap, a nap not
        // wholly the strap's, or the nap a promotion made of a written night (decision 104): those are in the way.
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
            let span = DateInterval(start: nap.start, end: nap.end)
            stored.append(nap.stagedSegments.map {
                HelioSleepSelection.Night(segments: $0, window: span, strapScore: nil, recordedTimeZone: zone)
            } ?? generic(span))
        }
        stored += helioKeptOutBlockSpans(from: floor.addingTimeInterval(-86_400), to: inBedStart).filter(near).map(generic)
        add(stored, intoTheNightBlocks: true)

        // The remembered parts (136l), and the windows the wearer refused, in the way whichever source holds
        // them. A remembered window that runs into the night is the night's own start seen early.
        let memory = helioEveningMemory(from: floor.addingTimeInterval(-86_400), to: night.window.end)
        add(memory.parts.filter(near).map(generic), intoTheNightBlocks: false)
        blockers += memory.refused

        // Every other stored night near this one (recorded and edited windows, either device).
        let lo = floor.addingTimeInterval(-2 * 86_400), hi = night.window.end.addingTimeInterval(86_400)
        for row in (try? sleepSummaries(from: lo, to: hi)) ?? [] where row !== ownRow {
            if row.inBedEnd > row.inBedStart { blockers.append(DateInterval(start: row.inBedStart, end: row.inBedEnd)) }
            if row.isManuallyEdited, row.editedInBedEnd > row.editedInBedStart {
                blockers.append(DateInterval(start: row.editedInBedStart, end: row.editedInBedEnd))
            }
        }
        blockers = blockers.filter(near)

        let from = max(floor, ownedSince)
        let to = firstSleep.addingTimeInterval(HelioInBedLeadIn.sleepingLevelSpan)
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

    private static func isAsleepStage(_ stage: SleepStage) -> Bool {
        stage == .asleepCore || stage == .asleepDeep || stage == .asleepREM
    }

    /// Decision 104m's marks: the starts of the naps a promotion made of a written night (any night key).
    static func helioDemotedNapStarts() -> Set<Date> {
        let raw = UserDefaults.standard.array(forKey: demotedNapNearnessExemptKey) as? [[Double]] ?? []
        return Set(raw.filter { $0.count == 2 }.map { Date(timeIntervalSince1970: $0[0]) })
    }
}
