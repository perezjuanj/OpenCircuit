// Daily goal progress card (#77) — steps, active calories, activity minutes, sleep.
//
// Goals are APP-SIDE ONLY. No values are written to the ring. Activity-minute goal
// sharpens once the activity-epoch payload is decoded (#93); the current estimate
// is the basic elevated-HR threshold from ExerciseMinutes.swift (#82).
//
// APK evidence: `TargetSyncModel` type 0=step / 1=calorie / 2=sleep / 3=bedSchedule;
// `workday_step_goal` / `weekend_step_goal` (pp.txt:111295); `calTarget`;
// `keySettingActivityDurationGoal`; `workdaySleepGoal` / `weekendSleepGoal`.

import SwiftUI
import SwiftData
import OpenCircuitKit

/// The card as placed in the app: it follows the calendar day (#297), re-creating its body (and so
/// its day-bound queries) when the day changes.
struct GoalsCardView: View {
    var body: some View {
        CurrentDayView("goals") { GoalsCardBody(dayStart: $0) }
    }
}

/// Today's heart-rate samples: that day only, so the query can never span two days (#297).
enum GoalsCardQueries {
    static func heartRate(dayStart: Date, calendar: Calendar = .current) -> FetchDescriptor<StoredSample> {
        let hrKind = MetricKind.heartRate.rawValue
        let dayEnd = DayRollover.nextDayStart(after: dayStart, calendar: calendar)
        return FetchDescriptor<StoredSample>(
            predicate: #Predicate { $0.kindRaw == hrKind && $0.start >= dayStart && $0.start < dayEnd && $0.value > 0 },
            sortBy: [SortDescriptor(\.start, order: .forward)])
    }
}

private struct GoalsCardBody: View {

    /// The day this instance was built for; `CurrentDayView` re-creates it when the day changes.
    private let dayStart: Date

    // MARK: Goal settings (shared with UserProfileSettingsView / GoalDefaults)
    @AppStorage(GoalDefaults.workdaySteps)    private var workdaySteps    = GoalDefaults.defaultWorkdaySteps
    @AppStorage(GoalDefaults.weekendSteps)    private var weekendSteps    = GoalDefaults.defaultWeekendSteps
    @AppStorage(GoalDefaults.activeKcal)      private var activeKcalGoal  = GoalDefaults.defaultActiveKcal
    @AppStorage(GoalDefaults.activityMinutes) private var actMinGoal      = GoalDefaults.defaultActivityMinutes
    @AppStorage(GoalDefaults.workdaySleepMin) private var workdaySleepMin = GoalDefaults.defaultWorkdaySleepMin
    @AppStorage(GoalDefaults.weekendSleepMin) private var weekendSleepMin = GoalDefaults.defaultWeekendSleepMin

    // Profile (for maxHR → exercise threshold, and the step/distance active-calorie estimate)
    @AppStorage(ProfileAge.birthDateKey) private var birthDateRaw = ""
    @AppStorage(ProfileAge.legacyAgeKey) private var legacyAge = ProfileAge.placeholder
    /// The age from the birthday (decision 105i). The two keys above are here only so the view redraws
    /// when either changes; the age itself always comes from `ProfileAge`.
    private var age: Int { ProfileAge.current() }
    // Decision 83c: a typed max HR (0 = Automatic) feeds the same calorie maths as the 220 - age formula.
    @AppStorage(HeartRateZoneDefaults.manualMaxHRKey) private var manualMaxHR = 0
    @AppStorage("userProfile.weightKg") private var weightKg = 70.0
    // #284: manual-entry date + cached latest Apple Health body mass; the newer one feeds the math.
    @AppStorage(WeightResolver.Keys.manualSetAt) private var weightSetAtEpoch = 0.0
    @AppStorage(WeightResolver.Keys.healthKg) private var healthWeightKg = 0.0
    @AppStorage(WeightResolver.Keys.healthAt) private var healthWeightAtEpoch = 0.0
    private var effectiveWeightKg: Double {
        WeightResolver.resolve(manualKg: weightKg, manualSetAtEpoch: weightSetAtEpoch,
                               healthKg: healthWeightKg, healthAtEpoch: healthWeightAtEpoch).kg
    }
    @AppStorage("userProfile.heightCm") private var heightCm = 170.0
    @AppStorage("userProfile.sex") private var sexRaw = BiologicalSex.male.rawValue

    // MARK: Data queries (bounded — no unbounded fetches)
    /// Today's step rollup.
    @Query private var todayDaily: [StoredDaily]
    /// Today's HR samples for active-kcal + exercise-minutes estimates, and the per-snapshot step
    /// deltas from yesterday's start, so active energy can be attributed to WHEN it was earned (a
    /// snapshot straddling midnight still contributes its in-day share). The steps must stay in
    /// lockstep with `HealthKitWriter.flushActiveCalories`: this card and Apple Health have to show
    /// the same number. Both are read off the main thread (`DashboardReads.todayActivity`, decision
    /// 75a); as `@Query`s they re-fetched on the main thread on every store save. nil until the first
    /// read lands.
    @State private var activityLoader = DashboardReadLoader<DashboardReads.TodayActivity>("goals")
    private var activity: DashboardReads.TodayActivity? { activityLoader.value }
    @Environment(\.modelContext) private var modelContext
    @Environment(\.storeRefreshSignal) private var injectedRefresh
    private var refresh: StoreRefreshSignal { injectedRefresh ?? .shared }
    /// Most recent sleep summary for last-night's sleep duration + sleep window exclusion.
    @Query private var latestSleep: [StoredSleepSummary]
    /// Today's naps (#nap-parity) — folded into the daily sleep total, matching RingConn's
    /// sleepNapAvgTimeLength. Detected OUTSIDE the main night, so no double-count.
    @Query private var todayNaps: [StoredNap]

    init(dayStart: Date) {
        self.dayStart = dayStart

        _todayNaps = Query(FetchDescriptor<StoredNap>(
            predicate: #Predicate { $0.start >= dayStart },
            sortBy: [SortDescriptor(\.start, order: .forward)]))

        _todayDaily = Query(
            filter: #Predicate<StoredDaily> { $0.day == dayStart },
            sort: \.day)

        var sleepDesc = FetchDescriptor<StoredSleepSummary>(
            sortBy: [SortDescriptor(\.night, order: .reverse)])
        sleepDesc.fetchLimit = 1
        _latestSleep = Query(sleepDesc)
    }

    // Active-kcal + exercise-minutes are HELD AS STATE and recomputed OFF the render path in
    // `.task(id:)` below — NOT read in `body`. They were computed vars that `body` evaluated ~10× per
    // pass (`progress` alone is read 4×, each rebuilding both), running the O(n) analytics over the
    // unbounded `todayHR` SYNCHRONOUSLY inside the background scene-update layout when a workout's
    // `stop()` batch-ingest invalidated the @Query — that blew the 10 s scene-update watchdog
    // (0x8BADF00D). As @State the body renders instantly and the analysis runs once per data change.
    // (Same fix as VitalsStatusCardView.)
    @State private var cachedActiveKcal: Double = 0
    @State private var cachedActivityMin: Double = 0
    /// Daily Activity Score (#95) — the weighted goal-attainment of the three activity rings
    /// below (steps, active kcal, exercise minutes). Held as @State and computed in the SAME
    /// off-main `.task` as the two estimates it consumes, so the score never runs analytics on
    /// the render / scene-update path. nil until the first compute lands.
    @State private var cachedActivityScore: ActivityScore.Result?

    /// Identity for the recompute `.task` — changes only when an input to the two estimates changes,
    /// so they re-run on new data (HR count grows, steps, profile, or last night) and never on an
    /// unrelated re-render.
    private var goalsInputsKey: String {
        "\(activity == nil ? "-" : "")\(activity?.heartRate.count ?? 0)|\(currentSteps)|\(activity?.steps.count ?? 0)|\(age)|\(manualMaxHR)|\(effectiveWeightKg)|\(heightCm)|\(sexRaw)|\(latestSleep.first?.night.timeIntervalSince1970 ?? 0)|\(workoutCreditsRevision)"
    }
    /// Bumped when a deleted workout's credited span is undone (#293), so the goals recompute.
    @AppStorage(HealthKitWriter.workoutCreditsRevisionKey) private var workoutCreditsRevision = 0

    // MARK: Computed values

    private var stepsGoal: Int {
        GoalDefaults.isWeekend() ? weekendSteps : workdaySteps
    }

    private var currentSteps: Int { todayDaily.first?.steps ?? 0 }

    private var profile: UserProfile {
        UserProfile(age: age, weightKg: max(effectiveWeightKg, 1), heightCm: max(heightCm, 1),
                    sex: BiologicalSex(rawValue: sexRaw) ?? .male,
                    manualMaxHR: manualMaxHR)
    }

    /// True when the newest stored night actually ended TODAY, so its minutes may be credited to
    /// today's Sleep ring. A days-old night (no overnight sync landed) is NOT credited — the ring
    /// stays empty rather than silently reading a stale night as last night (#147). Uses the SAME
    /// recency test as the Sleep card's missed-night banner (`MissedNight.endedToday`), so the two
    /// surfaces can never disagree about what counts as last night.
    private var sleepCredited: Bool {
        guard let s = latestSleep.first else { return false }
        return LastNight.isCredited(s)
    }

    /// Asleep minutes credited to today's ring — the stored night's `asleepMin` only when it ended
    /// today, else 0 (empty ring). Don't gate on `asleepMin > 0`: a stale night has positive
    /// minutes too, so recency (not magnitude) is what decides.
    /// The credited night's in-bed window, when a night ended today. Naps overlapping it are excluded
    /// from the fold-in so they can never double-count against the night (a MANUAL nap has no
    /// auto-detection night guard, so this exclusion is required, not just belt-and-suspenders).
    private var creditedNightInterval: DateInterval? {
        guard sleepCredited, let s = latestSleep.first, s.inBedEnd > s.inBedStart else { return nil }
        return DateInterval(start: s.inBedStart, end: s.inBedEnd)
    }
    /// Today's nap sleep (#nap-parity), folded into the daily sleep total per RingConn — excluding any
    /// nap overlapping the credited night.
    private var napAsleepMin: Int {
        todayNaps.reduce(0) { sum, nap in
            if let n = creditedNightInterval, nap.effectiveStart < n.end && nap.effectiveEnd > n.start { return sum }
            return sum + nap.asleepMin
        }
    }
    /// Credited daily sleep = last night (if it ended today) + today's non-overlapping naps.
    private var creditedLastNightMin: Int {
        (sleepCredited ? (latestSleep.first?.asleepMin ?? 0) : 0) + napAsleepMin
    }
    /// True when there's any sleep to credit today (a night ended today, or a nap was logged).
    private var hasSleepCredit: Bool { sleepCredited || napAsleepMin > 0 }

    private var sleepGoalMin: Int {
        GoalDefaults.isWeekend() ? weekendSleepMin : workdaySleepMin
    }

    private var progress: DailyGoalProgress {
        DailyGoalProgress(
            steps:           GoalProgress(current: Double(currentSteps),     goal: Double(stepsGoal)),
            activeKcal:      GoalProgress(current: cachedActiveKcal,         goal: activeKcalGoal),
            activityMinutes: GoalProgress(current: cachedActivityMin,        goal: actMinGoal),
            sleepMinutes:    GoalProgress(current: Double(creditedLastNightMin), goal: Double(sleepGoalMin))
        )
    }

    // MARK: View

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "target").foregroundStyle(.green)
                Text("DAILY GOALS").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            if let s = cachedActivityScore {
                HStack(alignment: .center, spacing: 8) {
                    Text("\(s.score)")
                        .font(.system(size: 34, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .foregroundStyle(activityTierColor(s.tier))
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Activity Score\u{B9}").font(.caption.weight(.semibold))
                        Text(activityTierLabel(s.tier)).font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Activity Score, estimate, \(s.score) out of 100, \(activityTierLabel(s.tier))")
            }
            HStack(spacing: 16) {
                goalRing(progress: progress.steps,
                         label: String(localized: "Steps"),
                         current: "\(currentSteps.formatted())",
                         goal: "\(stepsGoal.formatted())",
                         color: .green)
                goalRing(progress: progress.activeKcal,
                         label: String(localized: "Active kcal est."),
                         current: "\(Int(cachedActiveKcal))",
                         goal: "\(Int(activeKcalGoal))",
                         color: .orange)
                goalRing(progress: progress.activityMinutes,
                         label: String(localized: "Elevated HR\u{B9}"),
                         current: "\(Int(cachedActivityMin))",
                         goal: "\(Int(actMinGoal))",
                         color: .blue)
                goalRing(progress: progress.sleepMinutes,
                         label: String(localized: "Sleep"),
                         // "—" (not "0m") when no night ended today, so an empty ring reads as
                         // "no data yet", never "0 minutes slept" (#147).
                         current: hasSleepCredit ? formatDuration(creditedLastNightMin) : "—",
                         goal: formatDuration(sleepGoalMin),
                         color: .purple)
            }
            // Device copy is the device's (#257): the ring-only accuracy line shows only with the ring in use.
            Text(SharedScreenCopy.goalsFootnote(ActiveDeviceChoiceStore.shared.current))
                .font(.caption2).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // Recompute the two HR-derived estimates OFF the main actor (0x8BADF00D fix). d338484 moved
        // this to `.task`, but a View's `.task` still runs on the MAIN actor — so a workout `stop()`
        // ingest that invalidated the @Query still ran this O(n) map+analytics on the main thread
        // during the background scene-update snapshot, and the crash recurred. Snapshot the
        // SwiftData rows to Sendable value types HERE (main actor), then run the pure Kit math on
        // `Task.detached` and publish back. (Also maps `todayHR` ONCE instead of twice.)
        //
        // Decision 75a/75b: today's HR and step rows are read off the main thread too (ALL of today's
        // HR, no upper-hour cap, so this card matches CaloriesCardView and doesn't lag up to 59 min
        // behind it), again whenever the store-change signal moves, and mapped on the detached task.
        .task(id: DashboardReadKey(version: refresh.version, bound: dayStart)) {
            let dayStart = dayStart
            activityLoader.request(DashboardReadKey(version: refresh.version, bound: dayStart),
                                   container: modelContext.container) {
                await DashboardReads.todayActivity(container: $0, dayStart: dayStart)
            }
        }
        .task(id: goalsInputsKey) {
            guard let activity else { return }
            let steps = currentSteps
            let profile = profile
            let sleepWindow: DateInterval? = latestSleep.first.flatMap { s in
                guard s.inBedStart > Date.distantPast, s.inBedEnd > s.inBedStart else { return nil }
                return DateInterval(start: s.inBedStart, end: s.inBedEnd)
            }
            // #281 motion gate (off by default): the ring's own activity sessions.
            let activityIntervals = RingActivityEventLedger.load().corroboratingIntervals(now: Date())
            let creditedWorkoutIntervals = HealthKitWriter.workoutCreditedSpans(day: dayStart)
            let result = await Task.detached { () -> Calories.DailyEstimate in
                let samples = activity.heartRate.map { HRSample(bpm: Int($0.value), start: $0.start, end: $0.end) }
                let stepWindows = activity.steps.map { StepWindow(start: $0.start, end: $0.end, delta: $0.delta) }
                return Calories.dailyEstimate(
                    hrSamples: samples,
                    steps: steps,
                    profile: profile,
                    sleepWindow: sleepWindow,
                    stepWindows: stepWindows,
                    dayStart: dayStart,
                    activityIntervals: activityIntervals,
                    creditedWorkoutIntervals: creditedWorkoutIntervals
                )
            }.value
            cachedActiveKcal = result.activeKcal
            cachedActivityMin = result.elevatedMinutes
            // Score is pure + O(1) — fine on the main actor once the O(n) estimates it reads
            // have been published. Reuses the same goals the rings use so the two never disagree.
            cachedActivityScore = ActivityScore.score(.init(
                steps: steps, stepGoal: stepsGoal,
                activeMinutes: result.elevatedMinutes, activeMinutesGoal: actMinGoal,
                activeKcal: result.activeKcal, activeKcalGoal: activeKcalGoal))
        }
    }

    private func activityTierLabel(_ t: ActivityScore.Tier) -> String {
        switch t {
        case .excellent:        return String(localized: "Excellent")
        case .good:             return String(localized: "Good")
        case .needsImprovement: return String(localized: "Keep moving")
        }
    }

    private func activityTierColor(_ t: ActivityScore.Tier) -> Color {
        switch t {
        case .excellent:        return .green
        case .good:             return .teal   // dashboard mid/secondary accent (matches SleepCardView)
        case .needsImprovement: return .orange
        }
    }

    @ViewBuilder
    private func goalRing(progress p: GoalProgress, label: String,
                          current: String, goal: String, color: Color) -> some View {
        // Percent computed independently of the `p.met` branch below, so a met goal (which swaps the
        // percent Text for a checkmark) still exposes an accessible progress value instead of silence.
        // Truncate (not round) to match the visible ring percent (Int(p.fraction * 100)) exactly.
        let pct = Int(p.fraction * 100)
        let percentText = p.met ? String(localized: "goal met") : String(localized: "\(String(pct)) percent")
        // Spoken metric name without the estimate superscript (¹), which VoiceOver reads awkwardly.
        let spokenLabel = label.replacingOccurrences(of: "\u{B9}", with: "")
        VStack(spacing: 4) {
            ZStack {
                Circle()
                    .stroke(color.opacity(0.15), lineWidth: 7)
                Circle()
                    .trim(from: 0, to: p.fraction)
                    .stroke(color, style: StrokeStyle(lineWidth: 7, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.easeOut(duration: 0.5), value: p.fraction)
                if p.met {
                    Image(systemName: "checkmark")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(color)
                } else {
                    Text("\(Int(p.fraction * 100))%")
                        .font(.system(size: 9, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 52, height: 52)
            Text(current)
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .contentTransition(.numericText())
                .foregroundStyle(p.met ? color : .primary)
            Text(label)
                .font(.caption2).foregroundStyle(.secondary)
                .lineLimit(1).minimumScaleFactor(0.7)
            Text("/ \(goal)")
                .font(.caption2).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity)
        // One VoiceOver stop per ring: "Steps, 4,321 of 10,000, 47 percent" (was ~4 orphaned tokens).
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenLabel)
        .accessibilityValue("\(current) of \(goal), \(percentText)")
    }

    private func formatDuration(_ minutes: Int) -> String {
        let h = minutes / 60, m = minutes % 60
        if h > 0 && m > 0 { return String(localized: "\(String(h))h\(String(m))m") }
        if h > 0 { return String(localized: "\(String(h))h") }
        return String(localized: "\(String(m))m")
    }
}
