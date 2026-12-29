// The strap's own workout records, offered for review (#226, decision 91): the "DETECTED BY STRAP"
// inbox of the strap's Workout screen, the ring's detected-workout inbox done for the strap.
//
// `HelioStoreSink` hands every record the sync's walk delivers to `judge` (91c, the pure
// `HelioStrapWorkoutKeep`); the kept ones wait here until the person saves (one `HKWorkout` through the
// strap's own Health write path, `StrapWorkoutHealthWriting`, 91d) or discards them. After each walk,
// `reconcile` re-reads the app's workout history from Apple Health, drops what it now covers, and
// announces each newly kept record once (91e).
//
// Decision 91h: what guarantees the strap's record of OpenCircuit's OWN workout is never offered is the
// local `OwnWorkoutWindows` list, not Apple Health. The Health read is fail-closed: a read that failed
// (or a locked phone) keeps the previous cache and announces nothing; an empty read is not a failure.
// Decision 125e: a record left unannounced that way is asked about again (`reaskIfOwed`, from
// `StrapWorkoutAnnounceReask`) when the phone unlocks, when the app comes to the front and at the end of
// each background run. Since decision 125 the walk also runs in the background, after a run's flush.
//
// TWO DUPLICATE SHAPES the owner hit on his own phone, both fixed by `HelioStrapWorkoutKeep.covering`:
//   • (A) CONTINUATION. The strap opens its own record SECONDS after an OpenCircuit workout ends, with
//     the heart rate running straight on. A pure overlap test misses that gap, so the record was
//     offered and saving it duplicated the workout. Covered now by `adjoinGap` (two minutes).
//   • (B) ANOTHER APP. When a workout is recorded in another app with the strap as its heart-rate
//     source, the strap keeps a record of that too. Covered now by the other-source half of the
//     Health read (`state.otherSourceHistory`), which is best-effort — see `healthHistory`.
//
// UserDefaults, not SwiftData, like the ring's inbox (`RingSession`'s `workout.automaticDetection.*`
// keys): no model and no schema version. A record's heart rate is stored compactly (5 bytes a reading).

import Foundation
import HealthKit
import Observation
import UIKit
import UserNotifications
import OpenCircuitKit
import ZeppKit

/// One kept record, as the inbox stores it.
struct StrapDetectedWorkout: Codable, Equatable, Identifiable {
    let timelineRaw: String
    let start: Date
    let durationSeconds: Int
    let kilocalories: Int?
    let averageHeartRate: Int?
    let maximumHeartRate: Int?
    let minimumHeartRate: Int?
    let sportCode: UInt64?
    let raw2_13: UInt64?
    /// Each reading: u32 LE milliseconds after `start`, then the u8 bpm.
    let heartRateData: Data

    var id: Date { start }
    var end: Date { start.addingTimeInterval(TimeInterval(durationSeconds)) }
    var window: DateInterval { DateInterval(start: start, end: end) }
    var duration: TimeInterval { TimeInterval(durationSeconds) }
    var timeline: SyncDeviceID { SyncDeviceID(rawValue: timelineRaw) }
    /// The sport the review starts on: the record's own where the app has it, else Other (91d).
    var suggestedSport: WorkoutSportType { ZeppWorkoutSport.sport(forCode: sportCode) }

    init(_ record: ZeppWorkoutRecord, timeline: SyncDeviceID) {
        let s = record.summary
        timelineRaw = timeline.rawValue
        start = s.start
        durationSeconds = s.durationSeconds
        kilocalories = s.kilocalories
        averageHeartRate = s.averageHeartRate
        maximumHeartRate = s.maximumHeartRate
        minimumHeartRate = s.minimumHeartRate
        sportCode = s.sportCode
        raw2_13 = s.raw2_13
        var data = Data(capacity: record.heartRate.count * 5)
        for reading in record.heartRate {
            let ms = (reading.time.timeIntervalSince(s.start) * 1000).rounded()
            guard ms >= 0, ms <= Double(UInt32.max), (0...255).contains(reading.bpm) else { continue }
            let value = UInt32(ms)
            data.append(contentsOf: [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF), UInt8((value >> 16) & 0xFF),
                                     UInt8(value >> 24), UInt8(reading.bpm)])
        }
        heartRateData = data
    }

    var heartRate: [ZeppWorkoutHeartRate] {
        let bytes = [UInt8](heartRateData)
        return stride(from: 0, to: bytes.count - 4, by: 5).map { i in
            var ms: UInt32 = 0
            for k in 0..<4 { ms |= UInt32(bytes[i + k]) << UInt32(8 * k) }
            return ZeppWorkoutHeartRate(time: start.addingTimeInterval(TimeInterval(ms) / 1000), bpm: Int(bytes[i + 4]))
        }
    }

    var record: ZeppWorkoutRecord {
        ZeppWorkoutRecord(summary: ZeppWorkoutSummary(
            start: start, durationSeconds: durationSeconds, kilocalories: kilocalories,
            averageHeartRate: averageHeartRate, maximumHeartRate: maximumHeartRate, minimumHeartRate: minimumHeartRate,
            sportCode: sportCode, raw2_13: raw2_13), heartRate: heartRate)
    }
}

/// What one Apple Health workout read found, split by who recorded it.
///
/// Two lists and not one, because they carry DIFFERENT guarantees. `own` is a convenience cache of
/// workouts this app wrote, and `OwnWorkoutWindows` already guarantees those independently of any
/// Health read (decision 91h) — losing it costs nothing. `otherSources` is the only thing that knows
/// about another app's workout, and it is best-effort: it is empty whenever workout READ access is
/// not granted, which cannot be told apart from "no other app recorded anything". Keeping them apart
/// keeps that difference legible at every use.
struct StrapWorkoutHistoryRead: Equatable {
    var own: [DateInterval] = []
    var otherSources: [DateInterval] = []
}

/// Everything the inbox persists, in one value under one key.
struct StrapWorkoutInboxState: Codable, Equatable {
    struct Window: Codable, Equatable {
        let start: Date
        let end: Date
        var interval: DateInterval { DateInterval(start: start, end: max(start, end)) }
    }

    /// Kept records waiting for review, newest first.
    var pending: [StrapDetectedWorkout] = []
    /// Records the person discarded (91d: for good).
    var discarded: [Window] = []
    /// Records the person saved to Apple Health from here, so a re-delivery never comes back even
    /// before Health's history is read again.
    var saved: [Window] = []
    /// The app's own workouts as Apple Health last listed them (`reconcile`).
    var history: [Window] = []
    /// The workouts OTHER apps have in Apple Health, as `reconcile` last listed them: the strap keeps
    /// its own record of a workout another app ran with it as the heart-rate source, and offering that
    /// back duplicates the other app's workout. Best-effort (see `StrapDetectedWorkouts.healthHistory`).
    var otherSourceHistory: [Window] = []
    /// Starts already announced (91e).
    var announced: [Date] = []
    /// The walk's cursor per strap timeline (91c).
    var cursors: [String: Date] = [:]

    init() {}

    /// Hand-written so a key MISSING from the stored JSON decodes to its default instead of throwing.
    ///
    /// Swift's synthesized `init(from:)` does NOT fall back to a property's default value, and the
    /// loader is `try? decode(...) ?? StrapWorkoutInboxState()`: with the synthesized init, the first
    /// launch after a field is added would throw on every existing install and silently reset the
    /// WHOLE inbox — pending records, discards, saves, cursors and the announced set. Adding
    /// `otherSourceHistory` is exactly that change, so every field is read leniently from here on.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pending = try c.decodeIfPresent([StrapDetectedWorkout].self, forKey: .pending) ?? []
        discarded = try c.decodeIfPresent([Window].self, forKey: .discarded) ?? []
        saved = try c.decodeIfPresent([Window].self, forKey: .saved) ?? []
        history = try c.decodeIfPresent([Window].self, forKey: .history) ?? []
        otherSourceHistory = try c.decodeIfPresent([Window].self, forKey: .otherSourceHistory) ?? []
        announced = try c.decodeIfPresent([Date].self, forKey: .announced) ?? []
        cursors = try c.decodeIfPresent([String: Date].self, forKey: .cursors) ?? [:]
    }
}

@MainActor
@Observable
final class StrapDetectedWorkouts {
    nonisolated static let key = "strapWorkouts.detected.v1"
    static let shared = StrapDetectedWorkouts()

    private(set) var state: StrapWorkoutInboxState
    /// The ring's copy (91d): shown in the review when a Health write failed; nil otherwise.
    private(set) var saveError: String?
    private(set) var saving = false
    /// Called after a save landed, so the history and Today's recent workouts reload.
    @ObservationIgnored var onWorkoutsChanged: () -> Void = {}

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let writer: any StrapWorkoutHealthWriting
    /// nil = the read failed or Health can't be read now (91h): never taken as "no workouts".
    @ObservationIgnored private let historyWindows: @MainActor (DateInterval) async -> StrapWorkoutHistoryRead?
    @ObservationIgnored private let ownWindows: OwnWorkoutWindows
    @ObservationIgnored private let notify: @MainActor (StrapDetectedWorkout) async -> Bool
    @ObservationIgnored private let zones: @MainActor () async -> HeartRateZones
    @ObservationIgnored private let clock: () -> Date
    /// The inbox is the strap's: with the ring chosen it offers nothing (91f).
    @ObservationIgnored private let isStrapChosen: @MainActor () -> Bool
    /// Starts claimed for a notification in flight (the ring's in-memory claim).
    @ObservationIgnored private var announcing: Set<Date> = []

    /// The ring's error copy for a failed "Add to Apple Health" (`WorkoutSessionManager.importDetectedWorkout`).
    static let saveFailedCopy = String(localized: "Apple Health did not accept the detected workout. It was not removed, so you can try again.")

    init(defaults: UserDefaults = .standard,
         writer: (any StrapWorkoutHealthWriting)? = nil,
         historyWindows: @escaping @MainActor (DateInterval) async -> StrapWorkoutHistoryRead? = StrapDetectedWorkouts.healthHistory,
         notify: @escaping @MainActor (StrapDetectedWorkout) async -> Bool = StrapDetectedWorkouts.postNotification,
         zones: @escaping @MainActor () async -> HeartRateZones = { await HeartRateZoneDefaults.currentZones() },
         isStrapChosen: @escaping @MainActor () -> Bool = { ActiveDeviceChoiceStore.shared.isHelio },
         clock: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.writer = writer ?? StrapWorkoutHealthWriter()
        self.historyWindows = historyWindows
        ownWindows = OwnWorkoutWindows(defaults)
        self.notify = notify
        self.zones = zones
        self.clock = clock
        self.isStrapChosen = isStrapChosen
        state = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(StrapWorkoutInboxState.self, from: $0) }
            ?? StrapWorkoutInboxState()
    }

    /// The records offered for review, newest first, none older than the inbox's two days. Nothing
    /// while the ring is the chosen device.
    var items: [StrapDetectedWorkout] {
        guard isStrapChosen() else { return [] }
        let cutoff = clock().addingTimeInterval(-HelioStrapWorkoutKeep.retention)
        return state.pending.filter { $0.end >= cutoff }.sorted { $0.start > $1.start }
    }

    // MARK: The walk (91a, 91c)

    func cursor(for timeline: SyncDeviceID) -> Date? { state.cursors[timeline.rawValue] }

    /// The verdict for one delivered record. A kept one is stored (re-delivery replaces it, never
    /// duplicates it); one dropped for good leaves the inbox if it was there.
    @discardableResult
    func judge(_ record: ZeppWorkoutRecord, timeline: SyncDeviceID, owned: Bool, now: Date) -> HelioStrapWorkoutKeep.Verdict {
        let verdict = HelioStrapWorkoutKeep.verdict(
            window: record.summary.window, owned: owned,
            history: (state.history + state.saved).map(\.interval) + ownWindows.windows,
            otherSourceHistory: state.otherSourceHistory.map(\.interval),
            deleted: WorkoutTombstones(defaults).entries.map { DateInterval(start: $0.start, end: max($0.start, $0.end)) },
            discarded: state.discarded.map(\.interval), now: now)
        switch verdict {
        case .keep:
            let item = StrapDetectedWorkout(record, timeline: timeline)
            state.pending.removeAll { $0.start == item.start }
            state.pending.append(item)
        case .drop:
            state.pending.removeAll { $0.start == record.start }
        case .notYet:
            break
        }
        persist(now: now)
        return verdict
    }

    func setCursor(_ cursor: Date?, for timeline: SyncDeviceID, now: Date) {
        guard let cursor, cursor != state.cursors[timeline.rawValue] else { return }
        state.cursors[timeline.rawValue] = cursor
        persist(now: now)
    }

    // MARK: After a walk (91c, 91e)

    /// Re-reads Apple Health's workouts, drops the pending records they, the app's own windows or a
    /// deletion now cover, then announces each newly kept record once. A read that failed (nil) keeps
    /// the previous cache and announces nothing (91h): that pass can't tell what is ours.
    ///
    /// The drop runs through the SAME `HelioStrapWorkoutKeep.covering` rule as `judge`, so a record
    /// already sitting in the inbox when the covering workout appears (or when this fix ships) leaves
    /// on the next reconcile, exactly as a freshly delivered one would be refused.
    func reconcile() async {
        let now = clock()
        let span = DateInterval(start: now.addingTimeInterval(-HelioStrapWorkoutKeep.retention - 86_400), end: now)
        let read = await historyWindows(span)
        if let read {
            state.history = read.own.map { StrapWorkoutInboxState.Window(start: $0.start, end: $0.end) }
            state.otherSourceHistory = read.otherSources.map { StrapWorkoutInboxState.Window(start: $0.start, end: $0.end) }
        }
        let deleted = WorkoutTombstones(defaults).entries.map { DateInterval(start: $0.start, end: max($0.start, $0.end)) }
        let history = (state.history + state.saved).map(\.interval) + ownWindows.windows
        let otherSources = state.otherSourceHistory.map(\.interval)
        // `discarded` is passed for parity with `judge` only: a discarded record is already out of
        // `pending`, and `judge` refuses anything overlapping one, so it can never match here.
        let discarded = state.discarded.map(\.interval)
        state.pending.removeAll { item in
            HelioStrapWorkoutKeep.covering(item.window, history: history, otherSourceHistory: otherSources,
                                           deleted: deleted, discarded: discarded) != nil
        }
        persist(now: now)
        guard read != nil else { return }
        await announce(now: now)
    }

    /// Decision 125e: `reconcile` again, only while a kept record is still due its one notification
    /// (a nil Health read held it back, or 125f's background detection couldn't ask for permission).
    /// Otherwise nothing is read. Concurrent asks can't announce twice: `announce` claims a record
    /// before its first await, and `announced` is persisted as each one is handled.
    func reaskIfOwed() async {
        guard StrapAnnouncementReaskRule.isOwed(items: items, announced: Set(state.announced).union(announcing), now: clock()) else { return }
        await reconcile()
    }

    private func announce(now: Date) async {
        let done = Set(state.announced).union(announcing)
        let due = items.filter { HelioStrapWorkoutAnnouncement.shouldAnnounce(start: $0.start, end: $0.end, announced: done, now: now) }
        guard !due.isEmpty else { return }
        announcing.formUnion(due.map(\.start))
        for item in due {
            let handled = await notify(item)
            announcing.remove(item.start)
            if handled {
                state.announced.append(item.start)
                persist(now: clock())
            }
        }
    }

    // MARK: Review (91d)

    /// One `HKWorkout` with the record's heart rate, through the strap's Health write path. On success
    /// the record leaves the inbox (and can't come back); on failure it stays, with the ring's copy.
    @discardableResult
    func save(_ item: StrapDetectedWorkout, as sport: WorkoutSportType) async -> Bool {
        guard !saving else { return false }
        saving = true
        saveError = nil
        defer { saving = false }
        let record = item.record
        // The ring's import uses the user's current zones too (`importDetectedWorkout`).
        let zones = await zones()
        var write = StrapWorkoutWrite(summary: HelioStrapWorkoutImport.summary(record, sport: sport, zones: zones),
                                      samples: HelioStrapWorkoutImport.samples(record), route: [], timeline: item.timeline)
        write.energyIsStrapReported = true
        guard await writer.save(write) else {
            saveError = Self.saveFailedCopy
            return false
        }
        state.pending.removeAll { $0.start == item.start }
        state.saved.append(.init(start: item.start, end: item.end))
        ownWindows.record(start: item.start, end: item.end, now: clock())
        persist(now: clock())
        onWorkoutsChanged()
        return true
    }

    /// Not a workout: gone for good, whatever the strap re-delivers.
    func discard(_ item: StrapDetectedWorkout) {
        state.pending.removeAll { $0.start == item.start }
        state.discarded.append(.init(start: item.start, end: item.end))
        persist(now: clock())
    }

    func clearSaveError() { saveError = nil }

    // MARK: Storage

    /// Bookkeeping older than any record the walk can still keep is dropped (91c: pruned at 2 days).
    private func persist(now: Date) {
        let cutoff = now.addingTimeInterval(-HelioStrapWorkoutKeep.retention)
        let bookkeepingCutoff = cutoff.addingTimeInterval(-86_400)
        state.pending.removeAll { $0.end < cutoff }
        state.discarded.removeAll { $0.end < bookkeepingCutoff }
        state.saved.removeAll { $0.end < bookkeepingCutoff }
        state.history.removeAll { $0.end < bookkeepingCutoff }
        state.otherSourceHistory.removeAll { $0.end < bookkeepingCutoff }
        state.announced.removeAll { $0 < bookkeepingCutoff.addingTimeInterval(-HelioStrapWorkoutKeep.retention) }
        if let data = try? JSONEncoder().encode(state) { defaults.set(data, forKey: Self.key) }
    }

    // MARK: Production collaborators

    /// The windows of the workouts in Apple Health that overlap `span`, split into OURS and other
    /// apps'. nil when Health can't be read now (locked phone, no Health) or the query failed (91h);
    /// an empty list is a real answer. Its own query, not `WorkoutHistoryReader.workouts`, which
    /// returns `[]` on any error.
    ///
    /// NOT scoped to `predicateForObjects(from: .default())` the way `WorkoutHistoryReader` is: the
    /// strap also keeps its own record of a workout ANOTHER app ran with it as the heart-rate source,
    /// and offering that back duplicates that app's workout. Ours are told apart by bundle id rather
    /// than `HKSource.default()`, which throws in an unsigned host.
    ///
    /// ⚠️ THE OTHER-SOURCE HALF IS STILL BEST-EFFORT. Workout READ is now in
    /// `HealthKitWriter.authorizationReadTypes` — the read half of the app's ONE request; the long
    /// note there carries the build-50 history, the owner's decision and the one-time upgrade
    /// re-prompt — so once the person allows it, HealthKit returns every app's workouts here. But
    /// READ status is hidden by design: a declined read returns only this app's own samples,
    /// indistinguishable from "no other app recorded anything", so `otherSources` can never be
    /// load-bearing — exactly the reason decision 91h made `OwnWorkoutWindows`, not a Health read,
    /// the guarantee for OUR OWN workouts. Nothing here weakens that: `own` is still
    /// only a cache, and the other-source list can only ever REMOVE an offer, never create one.
    static func healthHistory(_ span: DateInterval) async -> StrapWorkoutHistoryRead? {
        guard HKHealthStore.isHealthDataAvailable(), UIApplication.shared.isProtectedDataAvailable else { return nil }
        let predicate = HKQuery.predicateForSamples(withStart: span.start, end: span.end, options: [])
        let ourBundleID = Bundle.main.bundleIdentifier
        let store = HKHealthStore()
        return await withCheckedContinuation { (cont: CheckedContinuation<StrapWorkoutHistoryRead?, Never>) in
            let query = HKSampleQuery(sampleType: HKWorkoutType.workoutType(), predicate: predicate,
                                      limit: HKObjectQueryNoLimit, sortDescriptors: nil) { _, samples, error in
                guard error == nil else { return cont.resume(returning: nil) }
                var read = StrapWorkoutHistoryRead()
                for sample in samples ?? [] {
                    let window = DateInterval(start: sample.startDate, end: max(sample.startDate, sample.endDate))
                    if sample.sourceRevision.source.bundleIdentifier == ourBundleID { read.own.append(window) }
                    else { read.otherSources.append(window) }
                }
                cont.resume(returning: read)
            }
            store.execute(query)
        }
    }

    /// The notification's text, held to `NotificationBudget` like the ring's.
    nonisolated static func notificationCopy(duration: TimeInterval, start: Date, now: Date = Date(),
                                             calendar: Calendar = .current) -> (title: String, body: String) {
        let minutes = max(Int(duration / 60), 1)
        let durationText = minutes >= 90 ? String(localized: "\(String(minutes / 60))h \(String(minutes % 60))m") : String(localized: "\(String(minutes)) minutes")
        let time = calendar.isDate(start, inSameDayAs: now)
            ? start.formatted(date: .omitted, time: .shortened)
            : start.formatted(date: .abbreviated, time: .shortened)
        return (String(localized: "Workout recorded by your strap"),
                String(localized: "Your strap recorded about \(durationText) starting at \(time). Open Workouts to review it."))
    }

    /// The ring's authorization handling (`RingSession.postAutomaticWorkoutNotification`): asked lazily,
    /// a declined prompt is final (handled), only a transient enqueue error is retried. Decision 125f:
    /// never asked with the app not active; the record then stays unannounced (false) and is asked about
    /// again (`StrapWorkoutAnnounceReask`), which includes the app coming to the front.
    static func postNotification(_ item: StrapDetectedWorkout) async -> Bool {
        let center = UNUserNotificationCenter.current()
        let status = await center.notificationSettings().authorizationStatus
        switch StrapAnnouncementPermission.action(status: status, appIsActive: UIApplication.shared.applicationState == .active) {
        case .post:
            break
        case .askThenPost:
            let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
            guard granted else { return true }
        case .settledWithoutPosting:
            return true
        case .retryLater:
            return false
        }
        let copy = notificationCopy(duration: item.duration, start: item.start)
        let content = UNMutableNotificationContent()
        content.title = copy.title
        content.body = copy.body
        content.sound = .default
        let identifier = "workout.strapDetected.\(item.timelineRaw).\(Int(item.start.timeIntervalSince1970))"
        do {
            try await center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
            return true
        } catch {
            return false
        }
    }
}
