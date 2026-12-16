// Shared trends data + reusable chart sections.
//
// Previously all ~18 daily-trend charts + the loader lived privately inside TrendsView. The tabbed
// UI distributes those charts across three tabs (Trends = all-day vitals, Sleep = sleep graphs,
// Activity = activity graphs), so the loader and the section views are extracted here and reused —
// one source of truth, so a Sleep-tab chart can never drift from the same metric on the Trends tab.
//
// Loading is a synchronous main-actor SwiftData read (ModelContext is already main-actor), the same
// as the original TrendsView.loadData; callers run it in `.task` and cache the result in @State.

import SwiftUI
import SwiftData
import OpenCircuitKit

// MARK: - Loaded data

/// The result of one trends load: per-day rollup points + the "recent readings" lists.
struct TrendsData {
    var points: [TrendsEngine.DailyPoint] = []
    var recentRows: [RecentMetricRow] = []
    /// Per-day goal-ring completion, oldest→newest — the history behind the Goals card's four rings.
    /// DERIVED from `points` + the current goals; nothing new is stored (see `GoalHistory`).
    var goalDays: [GoalHistory.Day] = []
    /// Streak / met-count roll-up over `goalDays`.
    var goalSummary: GoalHistory.Summary = GoalHistory.summarize([], now: Date())
    /// Per-day resting HR over the same window (`RestingHR.dailyValues` with `RestingHR.dayCoverage`,
    /// the derivation Vitals Status uses), oldest first — the Today tab's Resting HR tile (#216). A day
    /// below the coverage floor is absent (#298). `DailyPoint` carries no resting HR.
    var restingHR: [RestingHR.DailyValue] = []
    /// Start time of the newest stored ring reading of any kind in the window, or nil when there is
    /// none — what the Today synthesis line judges freshness by (#216).
    var newestSampleAt: Date?
    /// Decision 29: who owned which time, as of this load. Empty for a ring-only install.
    var ownership = DeviceOwnershipLog()
    /// Decision 29: each night point's device (`owner(ofNightFrom:)`), keyed by the point's date.
    var nightOwners: [Date: DeviceOwnershipLog.Family] = [:]
    /// Today's strain so far (#216), for the Today Strain tile: today's heart rate from this same load
    /// through `DailyStrain` (→ `Strain.calculate`), against today's resting HR from `restingHR` above,
    /// so it never disagrees with the Resting HR tile. nil only before the first load lands.
    var todayStrain: DailyStrain.Reading?
    /// Each complete past day's final strain by `yyyy-MM-dd` (decision 115e, `StrainHistoryStore`), scored
    /// days only: the typical day behind today's suggested range. Empty before the first load lands.
    var strainHistory: [String: Double] = [:]
    /// What today's suggested range rests on (decision 115h): today's typical day once yesterday is in the
    /// history, kept all day, or still waiting for yesterday. Nil before the first load lands.
    var strainBasis: TargetStrain.Basis?

    /// `loaded` taking over from `current` on Today (decision 115j): a load that read today's typical day before
    /// its tier was saved keeps the tier `current` already has for that day, so the range never shows a
    /// re-scored Recovery tier, even for one frame. Everything else is `loaded` as it is.
    static func adopting(_ loaded: TrendsData, over current: TrendsData) -> TrendsData {
        var adopted = loaded
        adopted.strainBasis = loaded.strainBasis?.keepingTier(of: current.strainBasis)
        return adopted
    }

    /// Today's basis as the scores source hands it back once the tier is saved (decision 115i), keeping a tier
    /// already held for the same day (115j).
    mutating func adopt(strainBasis basis: TargetStrain.Basis) {
        strainBasis = basis.keepingTier(of: strainBasis)
    }

    /// The device a night point (`date` = its start of day) belongs to; the ring with an empty log.
    func nightOwner(_ date: Date) -> DeviceOwnershipLog.Family {
        nightOwners[Calendar.current.startOfDay(for: date)] ?? ownership.owner(at: dayMidpoint(date))
    }

    /// The device a calendar day belongs to: its owner at midday (a switch day goes to whoever held
    /// the middle of it). The ring with an empty log.
    func dayOwner(_ date: Date) -> DeviceOwnershipLog.Family { ownership.owner(at: dayMidpoint(date)) }

    private func dayMidpoint(_ date: Date) -> Date {
        Calendar.current.startOfDay(for: date).addingTimeInterval(12 * 3600)
    }

    static let lookbackDays = 14

    /// A per-metric "recent readings" list (newest first).
    struct RecentMetricRow: Identifiable {
        let metricKey: String
        let title: String
        let unit: String
        let color: Color
        let rows: [(time: Date, value: String)]
        var id: String { metricKey }
        var latest: (time: Date, value: String)? { rows.first }
    }

    // MARK: Sendable snapshot (so the heavy compute can run off the main actor)
    //
    // The SwiftData @Model rows can't cross actors, so `fetchInputs` extracts what the compute needs
    // into these value types on the main actor; `computePoints` then runs the per-day Calories loop on
    // a detached task, matching how Goals/Vitals/WellnessBalance cards avoid the scene-update watchdog.

    struct SleepRow: Sendable {
        let night: Date
        let asleepMin, sleepScore, stressScore: Int
        let skinTempC: Double
        /// The recorded in-bed window, a strap night's lead-in included: what the dashboard, Goals,
        /// Wellness and the Health active-energy flushes take as the night (decision 79c).
        let inBedStart, inBedEnd: Date
        /// Where the night's SLEEP window starts (decision 77h): `inBedStart` without a strap night's
        /// lead-in. Only the vitals averages read it.
        let sleepStart: Date
    }
    struct TempRow: Sendable { let time: Date; let celsius: Double }
    struct StepRow: Sendable { let start: Date; let end: Date; let delta: Int }
    /// A nap's EFFECTIVE (post-edit) window + its asleep minutes — the same window the Goals card
    /// folds into today's Sleep ring.
    struct NapRow: Sendable { let start: Date; let end: Date; let asleepMin: Int }

    struct Inputs: Sendable {
        var summaryByNight: [Date: SleepRow]
        var stepsByDay: [Date: Int]
        var hr, hrv, spo2, rr: [QuantitySample]
        /// The device's own resting-HR records (decision 92: the strap's `0x3a`), same ownership filter.
        var restingReported: [QuantitySample] = []
        var temps: [TempRow]
        var stepDeltas: [StepRow]
        var naps: [NapRow]
        /// The ring's own activity sessions, for the #281 motion gate (`Calories.dailyEstimate`).
        var activityIntervals: [DateInterval]
        var profile: UserProfile
        var goals: GoalHistory.Goals
        var tempUnitRaw: String
    }

    /// Load the last two weeks of trends. BOTH the fetch and the per-day rollup run off the main
    /// actor; only the cheap recent-readings rows (which build SwiftUI `Color`s) stay on main.
    ///
    /// 🟢 MEASURED 2026-08-14 on a real device (39,434 `StoredSample` rows): one call fetches
    /// **24,959 rows** over the 14-day window — daytime temps 8,988, HR 6,472, RR 3,648, HRV 2,530,
    /// SpO₂ 1,908, step deltas 1,413. That fetch used to run `@MainActor`, and `ContentView` drives
    /// it from three places (first `.task`, `scenePhase == .active`, and `syncing → false`), so a
    /// first open that also syncs paid ~75 k row materializations ON THE MAIN THREAD. That is the
    /// "app is extremely slow when you first open it and it syncs" report.
    ///
    /// `ModelContainer` is `Sendable`; the background `ModelContext` is created, used and destroyed
    /// entirely inside the detached task, and nothing but the `Sendable` `Inputs` snapshot crosses
    /// back — the same pattern `RollupBackup.exportBeforeWipe` already uses off the main context.
    /// The profile is read on the caller's actor (a handful of UserDefaults keys) and passed in, so
    /// the detached task touches nothing main-actor-isolated.
    ///
    /// One deliberate semantic change: a second context sees only what has been SAVED, not the main
    /// context's in-flight edits. That is correct for every caller here — `LocalStore.ingest`,
    /// `saveSleepSummary` and `applySleepEdit` all `context.save()` before returning, and the
    /// `.syncFinished` trigger fires after the commit — so nothing this reads can be stranded in an
    /// unsaved main-context change. A future caller that reloads trends mid-transaction would be
    /// the exception, and should save first rather than reach back onto the main actor.
    /// `lookbackDays` defaults to the shared two-week window every tab uses; the Today metric
    /// detail chart (#216) passes 30 for its longer range.
    static func loadAsync(container: ModelContainer, tempUnitRaw: String,
                          lookbackDays: Int = TrendsData.lookbackDays) async -> TrendsData {
        // Decision 114j(1): after a time-zone change the day rows are re-keyed BEFORE this read, so the
        // Today tiles never show one zone's part of a split day.
        await MainActor.run { _ = LocalStore(container: container).reconcileDayKeysIfZoneChanged() }
        let profile = await MainActor.run { HealthKitWriter.storedUserProfile() }
        let ownership = await MainActor.run { LocalStore.ownershipLog() }
        // Goals live in UserDefaults, which `@AppStorage` also binds on the main actor; snapshot
        // them here alongside the profile so the detached work touches nothing main-isolated.
        let goals = await MainActor.run { GoalHistory.Goals.fromDefaults() }
        let inputs = await Task.detached {
            fetchInputs(container: container, profile: profile, goals: goals, tempUnitRaw: tempUnitRaw,
                        lookbackDays: lookbackDays, ownership: ownership)
        }.value
        let points = await Task.detached { computePoints(inputs) }.value
        let goalDays = await Task.detached { computeGoalDays(inputs, points: points) }.value
        let recentRows = await buildRecentMetricRows(inputs)
        let restingHR = await Task.detached { restingHRDaily(inputs.hr, reported: inputs.restingReported) }.value
        let nightOwners = inputs.summaryByNight.mapValues {
            ownership.owner(ofNightFrom: $0.inBedStart, to: $0.inBedEnd)
        }
        let todayStrain = await Task.detached { computeTodayStrain(inputs, restingHR: restingHR) }.value
        let (strainHistory, strainBasis) = await Task.detached {
            let store = StrainHistoryStore.standard, now = Date()
            let entries = store.refresh(container: container, profile: profile, ownership: ownership, now: now)
            return (StrainHistory.scored(entries), store.todayBasis(entries: entries, now: now))
        }.value
        return TrendsData(points: points, recentRows: recentRows,
                          goalDays: goalDays, goalSummary: GoalHistory.summarize(goalDays, now: Date()),
                          restingHR: restingHR, newestSampleAt: newestSample(inputs),
                          ownership: ownership, nightOwners: nightOwners, todayStrain: todayStrain,
                          strainHistory: strainHistory, strainBasis: strainBasis)
    }

    /// The per-day resting-HR series (`restingHR` above) from the window's HR rows. #298: a day below
    /// `RestingHR.dayCoverage` has no value, so the tile falls back to the last day that has one
    /// (labelled with that day) and today's strain to the newest earlier day.
    /// Decision 92: a day the device reported its own resting HR for (`reported`) shows that value.
    nonisolated static func restingHRDaily(_ hr: [QuantitySample], reported: [QuantitySample] = [],
                                           calendar: Calendar = .current) -> [RestingHR.DailyValue] {
        func bpm(_ rows: [QuantitySample]) -> [HRSample] {
            rows.filter { $0.value > 0 }.map { HRSample(bpm: Int($0.value), start: $0.start, end: $0.end) }
        }
        return RestingHR.dailyValues(hr: bpm(hr), calendar: calendar, daytimeCoverage: RestingHR.dayCoverage,
                                     reported: bpm(reported))
    }

    /// Today's strain so far (#216): midnight → now, from the HR this load already fetched (already
    /// filtered to each time's own device, decision 29). Resting HR is today's `RestingHR` value — the
    /// Resting HR tile's headline — or, before today has one, the newest earlier day's.
    nonisolated private static func computeTodayStrain(_ i: Inputs, restingHR: [RestingHR.DailyValue],
                                                       now: Date = Date(),
                                                       calendar: Calendar = .current) -> DailyStrain.Reading {
        let today = calendar.startOfDay(for: now)
        let window = DateInterval(start: today, end: max(now, today))
        let hr = i.hr.filter { $0.value > 0 && window.contains($0.start) }
            .map { HRSample(bpm: Int($0.value), start: $0.start, end: $0.end) }
        let rhr = restingHR.first { $0.day == today }?.bpm
            ?? restingHR.filter { $0.day < today }.max { $0.day < $1.day }?.bpm
        return DailyStrain.reading(hr: hr, window: window, age: i.profile.age, restingHR: rhr,
                                   manualMaxHR: i.profile.manualMaxHR)
    }

    /// Newest reading start across every series the window fetched.
    nonisolated private static func newestSample(_ i: Inputs) -> Date? {
        let starts: [Date?] = [i.hr.last?.start, i.hrv.last?.start, i.spo2.last?.start, i.rr.last?.start,
                               i.temps.map(\.time).max(), i.stepDeltas.map(\.end).max()]
        return starts.compactMap { $0 }.max()
    }

    /// Off-main fetch + extraction into the `Sendable` `Inputs` snapshot.
    ///
    /// Every descriptor comes from `LocalStore`'s `nonisolated static` builders — deliberately NOT
    /// hand-copied here — so this background read and the main-actor `LocalStore` methods can never
    /// diverge into fetching different row sets.
    nonisolated private static func fetchInputs(container: ModelContainer,
                                                profile: UserProfile,
                                                goals: GoalHistory.Goals,
                                                tempUnitRaw: String,
                                                lookbackDays: Int,
                                                ownership: DeviceOwnershipLog) -> Inputs {
        let context = ModelContext(container)
        let cal = Calendar.current
        let now = Date()
        let lookbackStart = cal.date(byAdding: .day, value: -lookbackDays, to: now) ?? now

        var summaryByNight: [Date: SleepRow] = [:]
        for s in (try? context.fetch(LocalStore.recentSleepSummariesDescriptor(limit: lookbackDays))) ?? [] {
            summaryByNight[cal.startOfDay(for: s.night)] = SleepRow(
                night: s.night, asleepMin: s.asleepMin, sleepScore: s.sleepScore,
                stressScore: s.stressScore, skinTempC: s.skinTempC,
                inBedStart: s.inBedStart, inBedEnd: s.inBedEnd,
                sleepStart: s.recordedSleepWindowStart(log: ownership))   // 77h, 79a, 79b: the sleep window
        }
        var stepsByDay: [Date: Int] = [:]
        for d in (try? context.fetch(LocalStore.recentDailiesDescriptor(limit: lookbackDays))) ?? [] {
            stepsByDay[cal.startOfDay(for: d.day)] = d.steps
        }
        // Decision 29: with a switch on record, a reading counts only for the device that measured it
        // during its own time (the ring's catch-up of the strap's time is neither's "usual", and a
        // night's averages are its owner's). Empty log: every row, as before.
        func samples(_ kind: MetricKind) -> [QuantitySample] {
            let rows = (try? context.fetch(LocalStore.samplesDescriptor(kind: kind, from: lookbackStart, to: now))) ?? []
            guard !ownership.isEmpty else { return rows.compactMap(\.sample) }
            return rows.filter {
                ownership.isOwn(recordedBy: SyncDeviceID(rawValue: $0.deviceID), at: $0.start, by: ownership.owner(at: $0.start))
            }.compactMap(\.sample)
        }
        let temps = ((try? context.fetch(
            LocalStore.daytimeTemperaturesDescriptor(from: lookbackStart, to: now))) ?? [])
            .map { TempRow(time: $0.time, celsius: $0.celsius) }
        let stepDeltas = ((try? context.fetch(
            LocalStore.stepSamplesDescriptor(from: lookbackStart, to: now))) ?? [])
            .map { StepRow(start: $0.start, end: $0.end, delta: $0.delta) }
        // Naps are needed only by the goal-ring history: the Goals card folds them into the daily
        // sleep total (RingConn `sleepNapAvgTimeLength` parity), so the historical Sleep ring has to
        // fold them too or a nap day would silently score lower in the strip than it did on the day.
        let naps = ((try? context.fetch(
            LocalStore.napsDescriptor(from: lookbackStart, to: now))) ?? [])
            .map { NapRow(start: $0.effectiveStart, end: $0.effectiveEnd, asleepMin: $0.asleepMin) }
        return Inputs(summaryByNight: summaryByNight, stepsByDay: stepsByDay,
                      hr: samples(.heartRate), hrv: samples(.hrvSDNN),
                      spo2: samples(.spo2), rr: samples(.respiratoryRate),
                      restingReported: samples(.restingHeartRate),
                      temps: temps, stepDeltas: stepDeltas, naps: naps,
                      activityIntervals: RingActivityEventLedger.load().corroboratingIntervals(now: now),
                      profile: profile, goals: goals, tempUnitRaw: tempUnitRaw)
    }

    /// Pure, off-main per-day rollup — the heavy loop (Calories.dailyEstimate × up to 14 days).
    nonisolated private static func computePoints(_ i: Inputs) -> [TrendsEngine.DailyPoint] {
        let cal = Calendar.current
        var daytimeTempsByDay: [Date: [Double]] = [:]
        for t in i.temps { daytimeTempsByDay[cal.startOfDay(for: t.time), default: []].append(t.celsius) }

        var vitalsDays: Set<Date> = []
        for s in i.hr + i.hrv + i.spo2 + i.rr { vitalsDays.insert(cal.startOfDay(for: s.start)) }
        let allDays = Set(i.summaryByNight.keys).union(i.stepsByDay.keys).union(vitalsDays)
            .union(daytimeTempsByDay.keys).sorted()

        return allDays.map { day -> TrendsEngine.DailyPoint in
            let s = i.summaryByNight[day]
            // Decision 79c: the calories and exercise minutes leave out the night's whole in-bed window
            // (a strap night's lead-in included), as the dashboard does; decision 77h: the vitals
            // averages read its sleep window.
            let window = (s?.inBedStart ?? .distantPast) > Date.distantPast
                ? DateInterval(start: s!.inBedStart, end: s!.inBedEnd) : nil
            let sleepWindow = (s?.inBedStart ?? .distantPast) > Date.distantPast
                ? DateInterval(start: s!.sleepStart, end: s!.inBedEnd) : nil
            let dayWindow = DateInterval(start: day, end: cal.date(byAdding: .day, value: 1, to: day) ?? day)

            func avg(_ samples: [QuantitySample], in w: DateInterval?, minVal: Double = 0) -> Double? {
                guard let w else { return nil }
                let vals = samples.filter { w.contains($0.start) && $0.value > minVal }.map(\.value)
                guard !vals.isEmpty else { return nil }
                return vals.reduce(0, +) / Double(vals.count)
            }

            let daySteps = i.stepsByDay[day]
            let dayHRSamples = i.hr.filter { dayWindow.contains($0.start) }
                .map { HRSample(bpm: Int($0.value), start: $0.start, end: $0.end) }
            // Per-snapshot step windows for THIS day, so active energy is attributed to when it was
            // earned (see `Calories.dailyEstimate`). A day with no step rows degrades to the
            // pre-attribution number automatically. NOTE: Trends recomputes history from stored
            // samples, so days that predate attribution now read higher here than the
            // activeEnergyBurned samples already sitting in Apple Health for those days —
            // `flushActiveCalories` only ever writes TODAY and never backfills. Trends is
            // internally consistent; Health keeps what it was given at the time.
            let dayStepWindows = i.stepDeltas
                .filter { $0.end >= day && $0.start < dayWindow.end }
                .map { StepWindow(start: $0.start, end: $0.end, delta: $0.delta) }
            let activityEstimate: Calories.DailyEstimate? =
                (daySteps != nil || !dayHRSamples.isEmpty)
                ? Calories.dailyEstimate(hrSamples: dayHRSamples, steps: daySteps ?? 0,
                                         profile: i.profile, sleepWindow: window,
                                         stepWindows: dayStepWindows, dayStart: day,
                                         activityIntervals: i.activityIntervals)
                : nil
            // 🟢 ELEVATED MINUTES ARE HR-DERIVED, so with no retained HR the estimate returns a
            // real-looking `0.0` rather than "unknown". Left as 0 it scores a hard MISS, breaks the
            // goal-ring streak, and contradicts the history card's own promise that a metric with no
            // retained data is never counted as missed. It is also exactly the shape of the
            // sport-mode strand — the ring records ZERO epochs while steps stay current — so a
            // firmware strand would render as a run of solid 0% rings blaming the wearer.
            // `activeKcal` keeps its steps-only fallback, which is a genuine estimate; elevated
            // minutes have no such fallback.
            let hasHR = !dayHRSamples.isEmpty

            return TrendsEngine.DailyPoint(
                date:          day,
                steps:         daySteps,
                sleepMinutes:  (s?.asleepMin ?? 0) > 0 ? s?.asleepMin : nil,
                sleepScore:    (s?.sleepScore ?? 0) > 0 ? s?.sleepScore : nil,
                stressScore:   (s?.stressScore ?? 0) > 0 ? s?.stressScore : nil,
                skinTempC:     (s?.skinTempC ?? 0) > 0 ? s?.skinTempC : nil,
                dayTempC:      daytimeTempsByDay[day].flatMap { vals in
                    vals.isEmpty ? nil : vals.reduce(0, +) / Double(vals.count)
                },
                sleepHRAvg:    avg(i.hr, in: sleepWindow, minVal: TrendsEngine.minValidHR),
                sleepHRVAvg:   avg(i.hrv, in: sleepWindow),
                sleepSpO2Avg:  avg(i.spo2, in: sleepWindow),
                sleepRRAvg:    avg(i.rr, in: sleepWindow),
                dayHRAvg:      avg(i.hr, in: dayWindow, minVal: TrendsEngine.minValidHR),
                dayHRVAvg:     avg(i.hrv, in: dayWindow),
                daySpO2Avg:    avg(i.spo2, in: dayWindow),
                dayRRAvg:      avg(i.rr, in: dayWindow),
                activeEnergyKcal: activityEstimate?.activeKcal,
                distanceM:        daySteps.map { DistanceEstimate.meters(steps: $0) },
                exerciseMin:      hasHR ? activityEstimate?.elevatedMinutes : nil
            )
        }
    }

    // MARK: Goal-ring history

    /// Per-day goal-ring completion, derived from the SAME `DailyPoint`s the charts use plus the
    /// stored naps — no new persistence (see `GoalHistory`'s header for why deriving is the correct
    /// design here, and for the two honesty caveats the UI surfaces).
    ///
    /// SLEEP ATTRIBUTION — the one place this deliberately differs from `DailyPoint`:
    /// `DailyPoint.sleepMinutes` is keyed on `StoredSleepSummary.night`, which `SleepNightKey` sets
    /// to the day the night ENDS on (its wake day), and that is what the Sleep Duration chart plots. The Sleep RING is a different question — the
    /// Goals card credits "last night" to the day you WOKE UP on (`MissedNight.endedToday`) — so
    /// `GoalHistory.sleepCreditByDay` re-keys each night onto `MissedNight.nightWakeReference`'s day
    /// and folds in that day's non-overlapping naps, exactly as `GoalsCardView` does for today.
    /// Keying a night on any other day would move its ring away from the one the user actually
    /// saw that morning.
    nonisolated private static func computeGoalDays(_ i: Inputs,
                                                    points: [TrendsEngine.DailyPoint]) -> [GoalHistory.Day] {
        let cal = Calendar.current

        // Wake-day attribution + the nap fold-in are the subtle part, so they live in the Kit
        // (`GoalHistory.sleepCreditByDay`) where `swift test` covers them; this is only the
        // row → value-type mapping.
        let sleepCreditByDay = GoalHistory.sleepCreditByDay(
            nights: i.summaryByNight.values.map { row in
                let hasClock = row.inBedEnd > row.inBedStart
                return GoalHistory.NightSleep(
                    nightKey: cal.startOfDay(for: row.night),
                    inBedStart: hasClock ? row.inBedStart : nil,
                    inBedEnd: hasClock ? row.inBedEnd : nil,
                    asleepMinutes: row.asleepMin)
            },
            naps: i.naps.map {
                GoalHistory.NapSleep(start: $0.start, end: $0.end, asleepMinutes: $0.asleepMin)
            },
            calendar: cal)

        // A day can carry a sleep credit without appearing in `points` (the night is keyed to the
        // previous day there), so union both sets rather than iterating `points` alone.
        var byDay: [Date: TrendsEngine.DailyPoint] = [:]
        for p in points { byDay[cal.startOfDay(for: p.date)] = p }
        let allDays = Set(byDay.keys).union(sleepCreditByDay.keys)

        let inputs = allDays.map { day -> GoalHistory.DayInput in
            let p = byDay[day]
            return GoalHistory.DayInput(
                date: day,
                steps: p?.steps,
                activeKcal: p?.activeEnergyKcal,
                activityMinutes: p?.exerciseMin,
                sleepMinutes: sleepCreditByDay[day])
        }
        return GoalHistory.build(days: inputs, goals: i.goals, calendar: cal)
    }

    // MARK: Recent readings

    private static let recentRowsLimit = 12

    @MainActor
    private static func buildRecentMetricRows(_ i: Inputs) -> [RecentMetricRow] {
        let tempUnit = TemperatureUnit(rawValue: i.tempUnitRaw) ?? .celsius
        func recentRows(from samples: [QuantitySample], format: (QuantitySample) -> String) -> [(time: Date, value: String)] {
            Array(samples.suffix(recentRowsLimit).reversed()).map { (time: $0.start, value: format($0)) }
        }
        return [
            RecentMetricRow(metricKey: "steps", title: String(localized: "Steps"), unit: "", color: Theme.steps,
                rows: Array(i.stepDeltas.filter { $0.delta > 0 }.suffix(recentRowsLimit).reversed())
                    .map { (time: $0.end, value: String(localized: "+\(String($0.delta)) steps")) }),
            RecentMetricRow(metricKey: "heartRate", title: String(localized: "Heart Rate"), unit: String(localized: "bpm"), color: Theme.hr,
                rows: recentRows(from: i.hr.filter { $0.value > TrendsEngine.minValidHR }) {
                    String(localized: "\(String(Int($0.value.rounded()))) bpm") }),
            RecentMetricRow(metricKey: "spo2", title: String(localized: "SpO₂"), unit: "%", color: Theme.spo2,
                rows: recentRows(from: i.spo2.filter { $0.value > 0 }) {
                    "\(Int(($0.value * 100).rounded())) %" }),
            RecentMetricRow(metricKey: "temperature", title: String(localized: "Skin Temp"), unit: tempUnit.symbol, color: Theme.temp,
                rows: Array(i.temps.filter { $0.celsius > 0 }.suffix(recentRowsLimit).reversed())
                    .map { (time: $0.time,
                            value: OnScreenFormat.string(format: "%.1f \(tempUnit.symbol)", tempUnit.convert(fromCelsius: $0.celsius))) }),
            RecentMetricRow(metricKey: "hrv", title: String(localized: "HRV"), unit: String(localized: "ms"), color: Theme.hrv,
                rows: recentRows(from: i.hrv.filter { $0.value > 0 }) {
                    String(localized: "\(String(Int($0.value.rounded()))) ms") }),
            RecentMetricRow(metricKey: "rr", title: String(localized: "Respiratory Rate"), unit: UnitsFormatter.respiratoryRateUnit, color: Theme.rr,
                rows: recentRows(from: i.rr.filter { $0.value > 0 }) {
                    OnScreenFormat.string(format: "%.1f \(UnitsFormatter.respiratoryRateUnit)", $0.value) })
        ].filter { !$0.rows.isEmpty }
    }
}

// MARK: - Reusable chart sections

/// All-day body vitals (HR / HRV / SpO₂ / RR / daytime skin temp) — the Trends tab's core.
struct AllDayVitalsSection: View {
    let points: [TrendsEngine.DailyPoint]
    let tempUnitRaw: String

    var body: some View {
        let avgs = TrendsEngine.rollingAverages(points)
        let tempUnit = TemperatureUnit(rawValue: tempUnitRaw) ?? .celsius
        VStack(spacing: 12) {
            MetricChartCard(title: String(localized: "Heart Rate"), unit: String(localized: "bpm"), color: Theme.hr,
                data: points.compactMap { p in p.dayHRAvg.flatMap { hr in hr > TrendsEngine.minValidHR ? (p.date, hr) : nil } },
                avg: avgs.dayHRAvg)
            MetricChartCard(title: String(localized: "HRV (RMSSD est.)"), unit: String(localized: "ms"), color: Theme.hrv,
                data: points.compactMap { p in p.dayHRVAvg.map { (p.date, $0) } },
                avg: avgs.dayHRVAvg)
            MetricChartCard(title: String(localized: "SpO₂"), unit: "%", color: Theme.spo2,
                data: points.compactMap { p in p.daySpO2Avg.map { (p.date, $0 * 100) } },
                avg: avgs.daySpO2Avg.map { $0 * 100 }, formatAvg: { OnScreenFormat.string(format: "%.1f", $0) })
            MetricChartCard(title: String(localized: "Respiratory Rate"), unit: UnitsFormatter.respiratoryRateUnit, color: Theme.rr,
                data: points.compactMap { p in p.dayRRAvg.map { (p.date, $0) } },
                avg: avgs.dayRRAvg, formatAvg: { OnScreenFormat.string(format: "%.1f", $0) })
            MetricChartCard(title: String(localized: "Skin Temp (daytime)"), unit: tempUnit.symbol, color: Theme.temp,
                data: points.compactMap { p in p.dayTempC.map { (p.date, tempUnit.convert(fromCelsius: $0)) } },
                avg: avgs.dayTempC.map { tempUnit.convert(fromCelsius: $0) }, formatAvg: { OnScreenFormat.string(format: "%.1f", $0) })
        }
    }
}

/// Sleep graphs (score / stress / duration / nightly temp / sleep-window vitals) — the Sleep tab.
struct SleepTrendsSection: View {
    let points: [TrendsEngine.DailyPoint]
    let tempUnitRaw: String

    var body: some View {
        let avgs = TrendsEngine.rollingAverages(points)
        VStack(spacing: 12) {
            MetricChartCard(title: String(localized: "Sleep Score"), unit: "/100", color: Theme.sleep,
                data: points.compactMap { p in p.sleepScore.map { (p.date, Double($0)) } },
                avg: avgs.sleepScore)
            MetricChartCard(title: String(localized: "Overnight Stress"), unit: "/100", color: Theme.stress,
                data: points.compactMap { p in p.stressScore.map { (p.date, Double($0)) } },
                avg: avgs.stressScore)
            MetricChartCard(title: String(localized: "Sleep Duration"), unit: String(localized: "h"), color: Theme.accent,
                data: points.compactMap { p in p.sleepMinutes.map { (p.date, Double($0) / 60.0) } },
                avg: avgs.sleepMinutes.map { $0 / 60.0 }, formatAvg: { OnScreenFormat.string(format: "%.1f", $0) })
            if avgs.skinTempC != nil {
                let tempUnit = TemperatureUnit(rawValue: tempUnitRaw) ?? .celsius
                MetricChartCard(title: String(localized: "Skin Temp (nightly)"), unit: tempUnit.symbol, color: Theme.temp,
                    data: points.compactMap { p in p.skinTempC.flatMap { t in t > 0 ? (p.date, tempUnit.convert(fromCelsius: t)) : nil } },
                    avg: avgs.skinTempC.map { tempUnit.convert(fromCelsius: $0) }, formatAvg: { OnScreenFormat.string(format: "%.1f", $0) })
            }
            MetricChartCard(title: String(localized: "Sleep-Window HR"), unit: String(localized: "bpm"), color: Theme.hr,
                data: points.compactMap { p in p.sleepHRAvg.flatMap { hr in hr > TrendsEngine.minValidHR ? (p.date, hr) : nil } },
                avg: avgs.sleepHRAvg)
            MetricChartCard(title: String(localized: "Sleep-Window HRV (RMSSD est.)"), unit: String(localized: "ms"), color: Theme.hrv,
                data: points.compactMap { p in p.sleepHRVAvg.map { (p.date, $0) } },
                avg: avgs.sleepHRVAvg)
            MetricChartCard(title: String(localized: "Sleep-Window SpO₂"), unit: "%", color: Theme.spo2,
                data: points.compactMap { p in p.sleepSpO2Avg.map { (p.date, $0 * 100) } },
                avg: avgs.sleepSpO2Avg.map { $0 * 100 }, formatAvg: { OnScreenFormat.string(format: "%.1f", $0) })
            MetricChartCard(title: String(localized: "Sleep-Window RR"), unit: UnitsFormatter.respiratoryRateUnit, color: Theme.rr,
                data: points.compactMap { p in p.sleepRRAvg.map { (p.date, $0) } },
                avg: avgs.sleepRRAvg, formatAvg: { OnScreenFormat.string(format: "%.1f", $0) })
        }
    }
}

/// Activity graphs (steps / active energy / distance / exercise) — the Activity tab.
struct ActivityTrendsSection: View {
    let points: [TrendsEngine.DailyPoint]
    let distUnitRaw: String

    var body: some View {
        let avgs = TrendsEngine.rollingAverages(points)
        let distUnit = DistanceUnit(rawValue: distUnitRaw) ?? .metric
        VStack(spacing: 12) {
            MetricChartCard(title: String(localized: "Daily Steps"), unit: "", color: Theme.steps,
                data: points.compactMap { p in p.steps.map { (p.date, Double($0)) } },
                avg: avgs.steps, formatAvg: { "\(Int($0.rounded()).formatted())" }, clampsToData: false)
            MetricChartCard(title: String(localized: "Active Energy (est.)"), unit: String(localized: "kcal"), color: Theme.energy,
                data: points.compactMap { p in p.activeEnergyKcal.map { (p.date, $0) } },
                avg: avgs.activeEnergyKcal, clampsToData: false)
            MetricChartCard(title: String(localized: "Distance (est.)"), unit: distUnit.symbol, color: .indigo,
                data: points.compactMap { p in p.distanceM.map { (p.date, distUnit.convert(fromMeters: $0)) } },
                avg: avgs.distanceM.map { distUnit.convert(fromMeters: $0) }, formatAvg: { OnScreenFormat.string(format: "%.1f", $0) }, clampsToData: false)
            MetricChartCard(title: String(localized: "Exercise Time (est.)"), unit: String(localized: "min"), color: .mint,
                data: points.compactMap { p in p.exerciseMin.map { (p.date, $0) } },
                avg: avgs.exerciseMin, clampsToData: false)
        }
    }
}

/// Recent per-metric readings list — the newest stored timestamped readings per metric.
struct RecentReadingsSection: View {
    let rows: [TrendsData.RecentMetricRow]

    var body: some View {
        VStack(spacing: 12) {
            ForEach(rows) { metric in
                card(metric)
            }
        }
    }

    private func card(_ metric: TrendsData.RecentMetricRow) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(metric.title.uppercased())
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    if let latest = metric.latest {
                        Text(latest.value).font(.title3.weight(.semibold)).foregroundStyle(metric.color)
                        Text(Self.timestamp.string(from: latest.time)).font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("No readings").font(.subheadline).foregroundStyle(.tertiary)
                    }
                }
                Spacer()
                if !metric.unit.isEmpty {
                    Text(metric.unit).font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                }
            }
            ForEach(Array(metric.rows.enumerated()), id: \.offset) { _, row in
                HStack {
                    Text(row.value).font(.subheadline.weight(.medium)).monospacedDigit()
                    Spacer()
                    Text(Self.timestamp.string(from: row.time)).font(.caption).foregroundStyle(.secondary)
                }
                if row.time != metric.rows.last?.time { Divider().opacity(0.3) }
            }
        }
        .ocCardSurface()
    }

    private static let timestamp: DateFormatter = {
        let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .short; return f
    }()
}
