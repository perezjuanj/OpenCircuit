// Body age inputs from the store (#426, decision 105). Read off the main actor like `TrendsData`, with
// the same per-device rule (decision 29): a reading counts only for the device that owned its time, so a
// switch day's heart rate is never counted twice. The model itself is the Kit's `BodyAge`; this file only
// gathers its inputs, back-fills the history (105d) and hands the screen a `BodyAgeSummary`.

import Foundation
import SwiftData
import OpenCircuitKit

/// What the tile and the detail page draw.
struct BodyAgeSummary: Equatable, Sendable {
    enum State: Equatable, Sendable {
        case normal
        case gated(BodyAge.Gate)
    }

    var state: State
    /// The profile age, nil while it is still the default.
    var realAge: Int?
    /// The stored history, oldest first (the chart takes the last 90 days).
    var entries: [BodyAgeHistoryEntry]
    var habits: [BodyAge.HabitRow] = []
    var activity: BodyAge.ActivityIndex?
    /// Workouts counted in today's activity window (the 7 complete days before today), after merging
    /// overlaps, and how many of those no OpenCircuit workout overlaps (logged only by other apps).
    var workoutsCounted = 0
    var otherAppWorkoutsCounted = 0

    static let chartDays = 90

    var profileSet: Bool {
        switch state {
        case .gated(.ageNotSet), .gated(.sexNotSet): return false
        default: return true
        }
    }

    /// The number to show: the newest stored value. None while age or sex is not set (105b).
    var shown: Double? { profileSet ? entries.last?.shown : nil }

    /// Rounded body age minus the real age: negative is younger.
    var yearsDelta: Int? {
        guard let shown, let realAge else { return nil }
        return Int(shown.rounded()) - realAge
    }

    /// The tile shows in every state, gated ones included, so a person can see what it is still waiting
    /// for ("Set age and sex", "8 of 14 days") instead of finding no tile at all. Decision 105e first hid it
    /// until the gates passed; testers then looked for it in Edit Today and couldn't find it (decision 105h).
    var tileAvailable: Bool { true }

    /// The entries of the last 90 days before `now`.
    func chartEntries(now: Date, calendar: Calendar = .current) -> [BodyAgeHistoryEntry] {
        let from = calendar.date(byAdding: .day, value: -Self.chartDays, to: calendar.startOfDay(for: now)) ?? now
        return entries.filter { $0.date > from }
    }
}

enum BodyAgeLoader {

    /// The Sendable snapshot the compute runs on.
    struct Inputs: Sendable {
        var hr: [HRSample]
        var reportedRHR: [HRSample]
        var stepsByDay: [Date: Int]
        var stepWindows: [StepWindow]
        /// Every stored night's in-bed window: exercise minutes leave them out.
        var inBed: [DateInterval]
        var nights: [SleepNeed.Night]
        var naps: [SleepNeed.Nap]
        /// Nightly average RMSSD keyed by the night's start of day.
        var nightlyHRV: [Date: Double]
        var activityIntervals: [DateInterval]
        /// Every app's workouts, overlaps merged (`BodyAge.mergedWorkouts`, decision 105k).
        var workouts: [DateInterval]
        /// The merged workouts no OpenCircuit workout overlaps: the ones only another app logged.
        var otherAppWorkouts: [DateInterval] = []
    }

    /// The workouts Body age counts (decision 105k): OpenCircuit's own and every other app's in Apple
    /// Health, read only, with overlaps merged so one session two apps logged counts once.
    struct WorkoutSet: Equatable, Sendable {
        var merged: [DateInterval]
        var otherAppOnly: [DateInterval]
    }

    static func workoutSet(own: [DateInterval], others: [DateInterval]) -> WorkoutSet {
        let merged = BodyAge.mergedWorkouts(own + others)
        let ownMerged = BodyAge.mergedWorkouts(own)
        let otherOnly = merged.filter { m in !ownMerged.contains { $0.start < m.end && $0.end > m.start } }
        return WorkoutSet(merged: merged, otherAppOnly: otherOnly)
    }

    /// Every app's workouts overlapping `span` (decision 105k). Uses the strap inbox's Health read
    /// (`StrapDetectedWorkouts.healthHistory`, #424), whose read permission is already in the app's one
    /// Health request; nothing is written. When Health can't be read now (locked phone, a failed query)
    /// it falls back to the app's own workouts, as Body age read them before. A person who declined the
    /// workout read gets only OpenCircuit's own: HealthKit hides other apps' rows without an error.
    static func healthWorkouts(_ span: DateInterval) async -> WorkoutSet {
        let valid: (DateInterval) -> Bool = { $0.end > span.start && $0.end > $0.start }
        if let read = await StrapDetectedWorkouts.healthHistory(span) {
            return workoutSet(own: read.own.filter(valid), others: read.otherSources.filter(valid))
        }
        let own = await WorkoutHistoryReader().workouts(startingBefore: nil, limit: 120)
            .map { DateInterval(start: $0.start, end: max($0.start, $0.end)) }
            .filter(valid)
        return workoutSet(own: own, others: [])
    }

    struct Profile: Sendable {
        var age: Int?
        var sex: BiologicalSex?
        /// The profile as the energy maths reads it (defaults included), for max HR and zones.
        var profile: UserProfile
        var zoneSettings: HeartRateZoneSettings
        var goals: GoalHistory.Goals
        var nextWake: Date?
    }

    /// Days of samples read: the 30 retained plus the week the first back-filled day looks back on.
    static let lookbackDays = 37
    /// Days back-filled each load: what the 30 retained days of samples can support.
    static let computeDays = 30

    // MARK: Load

    @MainActor
    static func profileFromDefaults(_ defaults: UserDefaults = .standard, now: Date = Date()) -> Profile {
        let status = ProfileDefaultsStatus.current(defaults: defaults)
        let profile = HealthKitWriter.storedUserProfile(defaults)
        return Profile(age: status.age ? nil : profile.age, sex: status.sex ? nil : profile.sex, profile: profile,
                       zoneSettings: HeartRateZoneDefaults.settings(defaults),
                       goals: GoalHistory.Goals.fromDefaults(defaults),
                       nextWake: SleepNeedAdapter.nextWake(now: now, schedule: ManualSleepSchedule.fromDefaults(defaults)))
    }

    static func load(container: ModelContainer, store: BodyAgeHistoryStore = .standard,
                     now: Date = Date()) async -> BodyAgeSummary {
        // Decision 114d: after a time-zone change the history (and the step rows read below) is re-keyed
        // to this zone's midnights BEFORE new days merge, so a date never gets a second entry.
        await MainActor.run { _ = LocalStore(container: container).reconcileDayKeysIfZoneChanged(now: now, bodyAgeHistory: store) }
        let profile = await MainActor.run { profileFromDefaults(now: now) }
        let ownership = await MainActor.run { LocalStore.ownershipLog() }
        let from = Calendar.current.date(byAdding: .day, value: -lookbackDays, to: Calendar.current.startOfDay(for: now)) ?? now
        let workouts = await healthWorkouts(DateInterval(start: from, end: max(from, now)))
        let inputs = await Task.detached {
            var i = fetch(container: container, from: from, now: now, ownership: ownership, workouts: workouts.merged)
            i.otherAppWorkouts = workouts.otherAppOnly
            return i
        }.value
        return await Task.detached {
            let result = compute(inputs, profile: profile, history: store.load(), now: now)
            if result.changed { try? store.save(result.summary.entries) }
            return result.summary
        }.value
    }

    // MARK: Fetch

    /// The rows the decision-29 rule keeps: each reading only for the device that owned its time. An
    /// empty log keeps every row (a ring-only install), as `TrendsData` does.
    static func owned(_ rows: [(deviceID: String, sample: QuantitySample)],
                      ownership: DeviceOwnershipLog) -> [QuantitySample] {
        guard !ownership.isEmpty else { return rows.map(\.sample) }
        return rows.filter {
            ownership.isOwn(recordedBy: SyncDeviceID(rawValue: $0.deviceID), at: $0.sample.start,
                            by: ownership.owner(at: $0.sample.start))
        }.map(\.sample)
    }

    nonisolated static func fetch(container: ModelContainer, from: Date, now: Date,
                                  ownership: DeviceOwnershipLog, workouts: [DateInterval]) -> Inputs {
        let context = ModelContext(container)
        let cal = Calendar.current
        func samples(_ kind: MetricKind) -> [QuantitySample] {
            let rows = (try? context.fetch(LocalStore.samplesDescriptor(kind: kind, from: from, to: now))) ?? []
            return owned(rows.compactMap { r in r.sample.map { (deviceID: r.deviceID, sample: $0) } }, ownership: ownership)
        }
        func bpm(_ rows: [QuantitySample]) -> [HRSample] {
            rows.filter { $0.value > 0 }.map { HRSample(bpm: Int($0.value), start: $0.start, end: $0.end) }
        }
        let summaries = (try? context.fetch(LocalStore.recentSleepSummariesDescriptor(limit: lookbackDays))) ?? []
        var stepsByDay: [Date: Int] = [:]
        for d in (try? context.fetch(LocalStore.recentDailiesDescriptor(limit: lookbackDays))) ?? [] {
            stepsByDay[cal.startOfDay(for: d.day)] = d.steps
        }
        let stepWindows = ((try? context.fetch(LocalStore.stepSamplesDescriptor(from: from, to: now))) ?? [])
            .map { StepWindow(start: $0.start, end: $0.end, delta: $0.delta) }
        let naps = ((try? context.fetch(LocalStore.napsDescriptor(from: from, to: now))) ?? [])
            .map { SleepNeed.Nap(start: $0.effectiveStart, asleepMin: $0.asleepMin) }
        let hrv = samples(.hrvSDNN).filter { $0.value > 0 }
        var inBed: [DateInterval] = []
        var nights: [SleepNeed.Night] = []
        var nightlyHRV: [Date: Double] = [:]
        for s in summaries where s.inBedStart > .distantPast && s.inBedEnd > s.inBedStart {
            inBed.append(DateInterval(start: s.inBedStart, end: s.inBedEnd))
            let wake = s.sleepWake > .distantPast ? s.sleepWake : s.inBedEnd
            nights.append(SleepNeed.Night(wake: wake, inBedStart: s.inBedStart,
                                          sleepOnset: s.sleepOnset > .distantPast ? s.sleepOnset : nil,
                                          asleepMin: s.asleepMin))
            let start = s.recordedSleepWindowStart(log: ownership)
            if start < s.inBedEnd {
                let window = DateInterval(start: start, end: s.inBedEnd)
                let values = hrv.filter { window.contains($0.start) }.map(\.value)
                if !values.isEmpty { nightlyHRV[cal.startOfDay(for: s.night)] = values.reduce(0, +) / Double(values.count) }
            }
        }
        return Inputs(hr: bpm(samples(.heartRate)), reportedRHR: bpm(samples(.restingHeartRate)),
                      stepsByDay: stepsByDay, stepWindows: stepWindows, inBed: inBed, nights: nights, naps: naps,
                      nightlyHRV: nightlyHRV,
                      activityIntervals: RingActivityEventLedger.load().corroboratingIntervals(now: now),
                      workouts: workouts)
    }

    // MARK: Compute (pure)

    struct Computed {
        var summary: BodyAgeSummary
        var changed: Bool
    }

    /// Back-fills the last 30 days oldest first (105d), then builds what the screen draws.
    static func compute(_ i: Inputs, profile p: Profile, history: [BodyAgeHistoryEntry], now: Date,
                        calendar cal: Calendar = .current) -> Computed {
        let today = cal.startOfDay(for: now)
        let restingHR = RestingHR.dailyValues(hr: i.hr, calendar: cal, daytimeCoverage: RestingHR.dayCoverage,
                                              reported: i.reportedRHR)
        var activityDays = Set(i.stepsByDay.filter { $0.value > 0 }.keys.map { cal.startOfDay(for: $0) })
        for s in i.hr { activityDays.insert(cal.startOfDay(for: s.start)) }

        let zones = HeartRateZones(settings: p.zoneSettings, age: max(p.profile.age, 1),
                                   restingHR: restingHR.last?.bpm)
        let sessions = BodyAge.sessions(pieces: exercisePieces(i, maxHR: p.profile.maxHR, calendar: cal),
                                        workouts: i.workouts, hr: i.hr, zones: zones)

        var computed: [BodyAgeComputedDay] = []
        var todayOutcome = BodyAge.Outcome.gated(.stale)
        var todayIndex: BodyAge.ActivityIndex?
        for offset in stride(from: computeDays - 1, through: 0, by: -1) {
            guard let day = cal.date(byAdding: .day, value: -offset, to: today) else { continue }
            let index = BodyAge.activityIndex(sessions: sessions, window: BodyAge.activityWindow(before: day, calendar: cal),
                                              calendar: cal)
            let outcome = BodyAge.evaluate(.init(day: day, age: p.age, sex: p.sex, restingHR: restingHR,
                                                 activityDays: activityDays, pa: index.value), calendar: cal)
            if case .estimate(let r) = outcome, let age = p.age, let sex = p.sex {
                computed.append(BodyAgeComputedDay(date: day, result: r, sex: sex, age: age))
            }
            if offset == 0 { todayOutcome = outcome; todayIndex = index }
        }
        let merged = BodyAgeHistory.merging(history, computed: computed)
        let state: BodyAgeSummary.State
        switch todayOutcome {
        case .estimate:          state = .normal
        case .gated(let gate):   state = .gated(gate)
        }
        let window = BodyAge.activityWindow(before: today, calendar: cal)
        let inWindow: (DateInterval) -> Bool = { window.contains($0.start) && $0.start < window.end }
        let summary = BodyAgeSummary(state: state, realAge: p.age, entries: merged,
                                     habits: habits(i, profile: p, pa: todayIndex?.value, now: now, calendar: cal),
                                     activity: todayIndex,
                                     workoutsCounted: i.workouts.filter(inWindow).count,
                                     otherAppWorkoutsCounted: i.otherAppWorkouts.filter(inWindow).count)
        return Computed(summary: summary, changed: merged != history)
    }

    /// The day-by-day exercise minutes (`ExerciseMinutes.elevatedPieces`, the app's rule), outside every
    /// in-bed window, with the motion evidence the Trends rollup gives it.
    static func exercisePieces(_ i: Inputs, maxHR: Int, calendar cal: Calendar) -> [ExerciseMinutes.ElevatedPiece] {
        let awake = i.hr.filter { s in !i.inBed.contains { $0.contains(s.start) } }
        var byDay: [Date: [HRSample]] = [:]
        for s in awake { byDay[cal.startOfDay(for: s.start), default: []].append(s) }
        return byDay.keys.sorted().flatMap { day -> [ExerciseMinutes.ElevatedPiece] in
            let end = cal.date(byAdding: .day, value: 1, to: day) ?? day
            let windows = i.stepWindows.filter { $0.end >= day && $0.start < end }
            let motion = ExerciseMinutes.MotionEvidence(stepWindows: windows, activityIntervals: i.activityIntervals,
                                                        creditedWorkoutIntervals: i.workouts)
            return ExerciseMinutes.elevatedPieces(hrSamples: byDay[day] ?? [], maxHR: maxHR, motion: motion)
        }
    }

    /// The 105c rows from the last 14 nights and the last 7 complete days.
    static func habits(_ i: Inputs, profile p: Profile, pa: Double?, now: Date,
                       calendar cal: Calendar) -> [BodyAge.HabitRow] {
        let recentNights = i.nights.sorted { $0.wake < $1.wake }.suffix(BodyAge.habitNights)
        let need = SleepNeed.compute(.init(nights: i.nights, naps: i.naps, now: now,
                                           workdayGoalMin: p.goals.workdaySleepMin,
                                           weekendGoalMin: p.goals.weekendSleepMin,
                                           nextWake: p.nextWake, calendar: cal)).needMin
        let onsets = recentNights.compactMap(\.sleepOnset).map {
            cal.component(.hour, from: $0) * 60 + cal.component(.minute, from: $0)
        }
        let window = BodyAge.activityWindow(before: now, calendar: cal)
        let days = (0..<BodyAge.habitDays).compactMap { cal.date(byAdding: .day, value: $0, to: window.start) }
        let stepDays = days.filter { (i.stepsByDay[$0] ?? 0) > 0 }
        let goal = stepDays.isEmpty ? 0
            : stepDays.map { p.goals.stepGoal(on: $0, calendar: cal) }.reduce(0, +) / stepDays.count
        // Exactly the last 7 nights' days (105c): keyed by the night's start day, today included, so last night
        // counts whether it began before or after midnight.
        let today = cal.startOfDay(for: now)
        let hrvFrom = cal.date(byAdding: .day, value: -(BodyAge.habitDays - 1), to: today) ?? today
        let hrvNights = i.nightlyHRV.filter { $0.key >= hrvFrom && $0.key <= today }
            .sorted { $0.key < $1.key }.map(\.value)
        return [BodyAge.sleepRow(asleepMinutes: recentNights.map(\.asleepMin), needMin: need),
                BodyAge.bedtimeRow(onsetMinutes: onsets),
                BodyAge.stepsRow(dailySteps: stepDays.map { i.stepsByDay[$0] ?? 0 }, goal: goal),
                p.age.flatMap { BodyAge.hrvRow(nightlyRMSSD: hrvNights, age: $0) },
                pa.map(BodyAge.activityRow)].compactMap { $0 }
    }
}
