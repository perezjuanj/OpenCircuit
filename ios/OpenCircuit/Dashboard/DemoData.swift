// DEBUG SIMULATOR-ONLY synthetic demo data for screenshots (#216). Compiled out of Release and out
// of every device build (`#if DEBUG && targetEnvironment(simulator)`).
//
// Launch a Debug simulator build with `-OCDemoData YES` (e.g. `xcrun simctl launch booted <bundle>
// -OCDemoData YES`) and, on a store holding no row of any type it writes, this seeds 30 days of
// SYNTHETIC ring data — sleep summaries, overnight HR/HRV/SpO₂/resp. rate, daytime HR + skin temp,
// and steps — so the Today tab can be reviewed by screenshot. Every value is generated from smooth
// formulas below; none of it comes from, or resembles a copy of, any real wearer's data. One
// existing night, sample, daytime temperature, step delta or daily total is enough for it to refuse
// (`holdsNoSeedableRows`): seeded samples are Health-flushable, so they must never mix into real data.

#if DEBUG && targetEnvironment(simulator)
import Foundation
import SwiftData
import UIKit
import OpenCircuitKit

enum DemoData {
    static let launchArgumentKey = "OCDemoData"

    static var isRequested: Bool { UserDefaults.standard.bool(forKey: launchArgumentKey) }

    /// `-OCDemoScrollY <points>`: after launch, scroll the Today list down that far, so a
    /// screenshot run can capture below the fold without UI automation. With `-OCDemoScreen`, the
    /// presented screen's list is scrolled instead (the Recovery detail's Vitals row at AX5).
    static let scrollKey = "OCDemoScrollY"

    /// `-OCDemoStrapSwitch YES` (#239): on top of the ring demo, a SYNTHETIC Helio Strap chosen at
    /// 10:30 today, so the per-device day charts and the strap's stress can be reviewed by screenshot.
    /// The switch is an in-memory override of `LocalStore.ownershipLog` for this launch only: nothing
    /// is persisted, and the app's real device choice is untouched.
    static let strapSwitchKey = "OCDemoStrapSwitch"
    static var isStrapSwitchRequested: Bool { isRequested && UserDefaults.standard.bool(forKey: strapSwitchKey) }
    static let demoStrapTimeline = SyncDeviceID.timeline(for: .zeppOS(model: "Helio Strap"),
                                                         identityID: "00000000-0000-4000-8000-00000000DE70")

    /// `-OCDemoTodayLayout hidden | all-hidden` (decision 94): Today drawn with a SYNTHETIC Edit Today
    /// layout instead of the saved one, for this launch only (nothing is written). `hidden` hides
    /// Calories, Daily Goals and the Steps and Skin temp tiles; `all-hidden` hides every card and tile
    /// that can be hidden, leaving the date, the scores card, the connection card, History & Sleep and
    /// the sources link.
    static let todayLayoutKey = "OCDemoTodayLayout"
    static var todayLayoutOverride: TodayLayout? {
        guard isRequested, let raw = UserDefaults.standard.string(forKey: todayLayoutKey) else { return nil }
        var layout = TodayLayout.standard
        switch raw {
        case "hidden":
            layout.setShown(.calories, false)
            layout.setShown(.goals, false)
            layout.setShown(TodayTileID.steps, false)
            layout.setShown(TodayTileID.skinTemp, false)
        case "all-hidden":
            for s in DashboardSection.allCases { layout.setShown(s, false) }
            for t in TodayTileID.allCases { layout.setShown(t, false) }
        default:
            return nil
        }
        return layout
    }

    /// `-OCDemoWeeklyReadState idle | writing | done | failed | empty` (#427): pins the "Your week" card's
    /// model state for screenshots, since the simulator's model can't answer. `done` shows the canned
    /// text below, built from the demo week itself so its numbers are the demo data's.
    static let weeklyReadStateKey = "OCDemoWeeklyReadState"
    /// `-OCDemoWeeklyReadToday YES`: Today draws the card on any weekday, so it can be screenshotted
    /// without waiting for the first day of the week.
    static var weeklyReadOnTodayAnyDay: Bool { isRequested && UserDefaults.standard.bool(forKey: "OCDemoWeeklyReadToday") }

    /// Canned "model" text for the `done` state: a rewording of the demo week's own facts, kept only
    /// if it passes the same vet a real reply must (nil → the card keeps its template).
    static func weeklyReadCanned(_ s: WeeklyRead.Summary) -> (read: String?, plan: String?) {
        let facts = WeeklyRead.readFacts(s)
        var read = facts.lines.joined(separator: " ")
        if let paren = read.range(of: #" \([^)]*\)\."#, options: .regularExpression) { read.replaceSubrange(paren, with: ".") }
        read = "Last week, " + read.prefix(1).lowercased() + read.dropFirst()
        let lines = s.plan.map { rule -> String in
            switch rule {
            case .easierDays: return "Plan an easier day or two next week to help you recover."
            case .earlierBedtime(let n): return "Aim to get to bed about \(n) minutes earlier next week."
            case .regularBedtime: return "Try to go to bed within the same hour each night."
            case .moreWalks: return "Add a short walk on more days to reach your step goal."
            case .steady: return "Stick with this week's routine next week."
            }
        }
        let planFacts = WeeklyRead.planFacts(s)
        let planOK = zip(lines, planFacts).allSatisfy { if case .success = WeeklyRead.vetPlan($0, facts: $1) { return true }; return false }
        let readOK: Bool = { if case .success = WeeklyRead.vetRead(read, facts: facts) { return true }; return false }()
        return (readOK ? read : nil, planOK ? lines.joined(separator: "\n") : nil)
    }

    static func demoStrapSwitch(now: Date, calendar: Calendar = .current) -> Date {
        calendar.startOfDay(for: now).addingTimeInterval(10.5 * 3600)
    }

    /// A SYNTHETIC Measure-card state for `-OCDemoScreen metric-restingHR | metric-spo2` (#245): a
    /// simulator has no ring, so `VitalMeasureState.resolve` would always answer `.none` and the
    /// control could not be reviewed by screenshot. A ring that is ready and idle — the enabled
    /// start control, no measurement running. Simulator + DEBUG only, like everything in this file.
    @MainActor
    static func measureSource(for metric: TodayTile.Metric) -> VitalMeasureSource? {
        guard metric.measuredVital != nil else { return nil }
        return VitalMeasureSource(demoState: VitalMeasureState(control: .ring(active: false, enabled: true)))
    }

    @MainActor
    static func seedIfRequested(_ context: ModelContext, now: Date = Date()) {
        guard isRequested else { return }
        scheduleScrollIfRequested()
        if isStrapSwitchRequested {
            let log = DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: demoStrapSwitch(now: now))])
            LocalStore.ownershipLog = { log }
        }
        guard holdsNoSeedableRows(context) else { return }
        if isStrapSwitchRequested { seedDemoStrap(context, now: now) }

        let cal = Calendar.current
        let today = cal.startOfDay(for: now)
        let nights = 30

        // Deterministic wiggle in -1…1, so every run (and before/after) seeds identical data.
        func wiggle(_ i: Int, _ salt: Double) -> Double { sin(Double(i) * 1.7 + salt) * cos(Double(i) * 0.6 + salt * 2) }

        for n in 0..<nights {
            // n = 0 is last night (ending this morning), n = nights - 1 the oldest.
            let i = nights - 1 - n
            guard let wakeDay = cal.date(byAdding: .day, value: -n, to: today),
                  let bedDay = cal.date(byAdding: .day, value: -1, to: wakeDay) else { continue }
            let bed = bedDay.addingTimeInterval((23 * 60 + 5 + 20 * wiggle(i, 0.3)) * 60)
            let wake = wakeDay.addingTimeInterval((6 * 60 + 50 + 15 * wiggle(i, 1.1)) * 60)
            let inBedMin = Int(wake.timeIntervalSince(bed) / 60)
            let awake = 42 + Int(8 * wiggle(i, 2.0))
            let asleep = inBedMin - awake
            let deep = Int(Double(asleep) * 0.19), rem = Int(Double(asleep) * 0.23)
            // A gentle upward recovery trend over the fortnight, so the tiles have something to say.
            let progress = Double(i) / Double(nights - 1)
            let summary = StoredSleepSummary(
                night: SleepNightKey.night(inBedStart: bed, inBedEnd: wake, calendar: cal),
                asleepMin: asleep, deepMin: deep, lightMin: asleep - deep - rem, remMin: rem,
                awakeMin: awake, efficiency: Double(asleep) / Double(inBedMin),
                inBedStart: bed, inBedEnd: wake,
                sleepOnset: bed.addingTimeInterval(12 * 60), sleepWake: wake.addingTimeInterval(-6 * 60),
                updatedAt: wake,
                skinTempC: 33.55 + 0.22 * wiggle(i, 0.9),
                sleepScore: Int(74 + 8 * progress + 5 * wiggle(i, 0.5)),
                stressScore: Int(44 - 10 * progress + 4 * wiggle(i, 1.7)))
            // Last night's score is written the way a sync writes it: one composite call, its factors
            // saved with it, so the Sleep card offers "How this score is made" (`-OCDemoScreen sleep-score`).
            if n == 0 {
                let scored = SleepScoreFactors.scored(.init(
                    totalAsleep: TimeInterval(asleep * 60), timeAwake: TimeInterval(awake * 60),
                    efficiency: summary.efficiency, deep: TimeInterval(deep * 60),
                    light: TimeInterval((asleep - deep - rem) * 60), rem: TimeInterval(rem * 60),
                    restingHR: 54, tempOffsetC: 0.2), producer: .ring)
                summary.sleepScore = scored.score
                SleepScoreFactorStore.shared.set(scored, night: summary.night)
            }
            // A synthetic stage timeline: ~90-minute cycles, deeper early and more REM late, with a
            // couple of brief wakes. The oldest nights get none, so the "timeline isn't stored"
            // state is on screen too.
            if n < 20 { summary.hypnogramData = SleepHypnogramCodec.encode(demoHypnogram(bed: bed, wake: wake, salt: Double(i))) }
            context.insert(summary)

            // Overnight series every 5 minutes (SpO₂ / RR every 10).
            // Night-to-night variation on top of the trend, as real nights have.
            let hrvBase = 44 + 12 * progress + 5 * wiggle(i, 2.6)
            let hrBase = 56 - 3 * progress + 1.8 * wiggle(i, 3.1)
            let spo2Base = 0.962 + 0.006 * wiggle(i, 0.8)
            let rrBase = 14.6 + 0.5 * wiggle(i, 1.4)
            var t = bed, k = 0
            while t < wake {
                let w = wiggle(k + i * 97, 0.2)
                context.insert(StoredSample(kindRaw: MetricKind.heartRate.rawValue, start: t,
                                            end: t.addingTimeInterval(60), value: (hrBase + 3 * w).rounded()))
                context.insert(StoredSample(kindRaw: MetricKind.hrvSDNN.rawValue, start: t,
                                            end: t.addingTimeInterval(60), value: (hrvBase + 7 * w).rounded()))
                if k % 2 == 0 {
                    context.insert(StoredSample(kindRaw: MetricKind.spo2.rawValue, start: t,
                                                end: t.addingTimeInterval(60), value: spo2Base + 0.012 * w))
                    context.insert(StoredSample(kindRaw: MetricKind.respiratoryRate.rawValue, start: t,
                                                end: t.addingTimeInterval(60), value: rrBase + 0.6 * w))
                }
                t = t.addingTimeInterval(300); k += 1
            }

            // Daytime (for past days: 07:30–22:30; for today: up to now) HR, skin temp and steps.
            let dayEnd = n == 0 ? now : wakeDay.addingTimeInterval(22.5 * 3600)
            var d = wakeDay.addingTimeInterval(7.5 * 3600), j = 0
            var daySteps = 0
            while d < dayEnd {
                let w = wiggle(j + i * 31, 0.7)
                context.insert(StoredSample(kindRaw: MetricKind.heartRate.rawValue, start: d,
                                            end: d.addingTimeInterval(60), value: (74 + 12 * w).rounded()))
                if j % 4 == 0 { context.insert(StoredDaytimeTemp(time: d, celsius: 32.9 + 0.3 * w)) }
                let delta = max(0, Int(150 + 40 * wiggle(i, 0.4) + 110 * wiggle(j + i * 13, 1.9)))
                let end = min(d.addingTimeInterval(900), dayEnd)
                context.insert(StoredStepSample(start: d, end: end, delta: delta))
                daySteps += delta
                d = d.addingTimeInterval(900); j += 1
            }
            context.insert(StoredDaily(day: wakeDay, steps: daySteps, updatedAt: dayEnd))
            // Today's brisk morning walk, so the Strain dial has a real score (decision 93) rather than
            // the 0.0 an all-easy day reads: about 9 on the 0–21 scale once it has ended. Six 5-minute
            // readings, each covering its own span, on the 5-minute marks between the quarter-hour
            // readings above: no reading starts within 5 minutes of another, so none forms a
            // `RestingHR` sustained window and the walk can never become today's resting heart rate.
            if n == 0 {
                let walk: [(minute: Double, bpm: Double)] = [(5, 126), (10, 140), (20, 142), (25, 141), (35, 139), (40, 122)]
                for (minute, bpm) in walk {
                    let t = wakeDay.addingTimeInterval(8 * 3600 + minute * 60)
                    guard t.addingTimeInterval(300) <= now else { break }
                    context.insert(StoredSample(kindRaw: MetricKind.heartRate.rawValue, start: t,
                                                end: t.addingTimeInterval(300), value: bpm))
                }
            } else {
                // Decision 115g: an evening session on every past day, harder on some days than others, so
                // the strain history has a typical day and the suggested range shows. The same spacing rule
                // as the walk above: 5-minute readings on the marks between the quarter-hour readings.
                let marks: [Double] = [5, 10, 20, 25, 35, 40, 50, 55]
                let count = 5 + Int((2.5 + 2.5 * wiggle(i * 7, 0.9)).rounded())
                for (k, minute) in marks.prefix(count).enumerated() {
                    let t = wakeDay.addingTimeInterval(17 * 3600 + minute * 60)
                    let bpm = (138 + 8 * wiggle(i * 11 + k, 1.3)).rounded()
                    context.insert(StoredSample(kindRaw: MetricKind.heartRate.rawValue, start: t,
                                                end: t.addingTimeInterval(300), value: bpm))
                }
            }
        }
        try? context.save()
        DemoSleepNeed.applyIfRequested(context, now: now)
        DemoNaps.applyIfRequested(context, now: now)
    }

    /// The synthetic strap's afternoon: per-minute heart rate and all-day stress from the switch to
    /// now, with the strap off charging for 50 minutes (a hole in the charts, never a line across it),
    /// and every seventh stress minute without a reading. Smooth formulas only, like the ring's.
    @MainActor
    private static func seedDemoStrap(_ context: ModelContext, now: Date) {
        let device = demoStrapTimeline.rawValue
        let start = demoStrapSwitch(now: now)
        let charging = DateInterval(start: start.addingTimeInterval(90 * 60), duration: 50 * 60)
        var t = start, k = 0
        while t < now {
            defer { t = t.addingTimeInterval(60); k += 1 }
            if charging.contains(t) { continue }
            let x = Double(k)
            let hr = 71 + 9 * sin(x / 23) + 4 * sin(x / 5.3)
            context.insert(StoredSample(kindRaw: MetricKind.heartRate.rawValue, start: t, end: t, value: hr.rounded(),
                                        deviceID: device))
            guard k % 7 != 6 else { continue }
            let stress = 38 + 22 * sin(x / 41) + 8 * sin(x / 7.7)
            context.insert(StoredSample(kindRaw: MetricKind.stress.rawValue, start: t, end: t,
                                        value: max(0, min(100, stress.rounded())), deviceID: device))
        }
    }

    /// True only when the store holds no row of ANY type this seeder writes. A single real sample,
    /// step delta, temperature, daily total or night is enough to refuse: seeded `StoredSample`s are
    /// what `LocalStore.pendingHealthSamples()` hands to the Health flush, so mixing them into real
    /// data would send synthetic vitals to Apple Health. A count that can't be read refuses too.
    @MainActor
    static func holdsNoSeedableRows(_ context: ModelContext) -> Bool {
        func isEmpty<T: PersistentModel>(_: T.Type) -> Bool {
            (try? context.fetchCount(FetchDescriptor<T>())) == 0
        }
        return isEmpty(StoredSleepSummary.self) && isEmpty(StoredSample.self) && isEmpty(StoredDaytimeTemp.self)
            && isEmpty(StoredStepSample.self) && isEmpty(StoredDaily.self)
    }

    private static func demoHypnogram(bed: Date, wake: Date, salt: Double) -> [SleepSegment] {
        var out: [SleepSegment] = []
        var t = bed
        func add(_ minutes: Double, _ stage: SleepStage) {
            let end = min(t.addingTimeInterval(minutes * 60), wake)
            guard end > t else { return }
            out.append(SleepSegment(start: t, end: end, stage: stage))
            t = end
        }
        add(12, .awake)
        var cycle = 0
        while t < wake {
            let late = Double(cycle) / 4
            add(22 + 6 * sin(salt + Double(cycle)), .asleepCore)
            add(max(4, 34 - 22 * late + 5 * cos(salt * 1.3 + Double(cycle))), .asleepDeep)
            add(14, .asleepCore)
            add(10 + 16 * late, .asleepREM)
            if cycle % 2 == 1 { add(4, .awake) }
            cycle += 1
        }
        return out
    }

    @MainActor
    private static func scheduleScrollIfRequested() {
        let y = UserDefaults.standard.double(forKey: scrollKey)
        guard y > 0 else { return }
        // A lazy List only knows its full height once rows below the fold have loaded, so step
        // toward the target a few times, re-clamping to the (growing) content height each time.
        for attempt in 0..<10 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3 + Double(attempt) * 0.6) {
                let windows = UIApplication.shared.connectedScenes
                    .compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
                // The frontmost presented screen first (a demo screen's sheet), else the window.
                let fronts: [UIView] = windows.compactMap { w in
                    var vc = w.rootViewController
                    while let p = vc?.presentedViewController { vc = p }
                    return vc?.view ?? w
                }
                guard let list = fronts.lazy.compactMap({ firstVerticalScrollView(in: $0) }).first else { return }
                let maxY = max(list.contentSize.height - list.bounds.height + list.adjustedContentInset.bottom, 0)
                list.setContentOffset(CGPoint(x: 0, y: min(y, maxY) - list.adjustedContentInset.top), animated: false)
            }
        }
    }

    /// The first on-screen scroll view taller in content than in frame (the Today `List`).
    @MainActor
    private static func firstVerticalScrollView(in view: UIView) -> UIScrollView? {
        if let s = view as? UIScrollView, s.window != nil, !s.isHidden,
           s.contentSize.height > s.bounds.height + 1, s.bounds.width > 200 { return s }
        for sub in view.subviews { if let s = firstVerticalScrollView(in: sub) { return s } }
        return nil
    }
}
#endif

#if DEBUG && targetEnvironment(simulator)
import CoreLocation
import SwiftData
import SwiftUI

/// DEBUG-only: `-OCDemoScreen metric-hrv | trend-hrv | timeline | day-stress | pastNights | naps | liveHR |
/// sources | sources-<topic> | helio-setup | helio-setup-full | zepp-signin | recovery | recovery-stale | strain |
/// today-scores-states | today-edit | widgets | share-card | workout-active | strap-workout-active`
/// presents that screen full-screen on launch, so a screenshot run can reach it without UI
/// automation. `liveHR` renders the live-measure card's composition over a SYNTHETIC buffer — a
/// simulator has no ring to measure.
struct DemoScreenModifier: ViewModifier {
    @State private var screen: String?
    @AppStorage("units.temperature") private var tempUnitRaw = TemperatureUnit.localeDefault.rawValue

    func body(content: Content) -> some View {
        content
            .fullScreenCover(item: Binding(get: { screen.map(DemoScreenID.init) },
                                           set: { screen = $0?.id })) { id in
                if id.id == "today-edit" {
                    // The sheet brings its own NavigationStack.
                    DemoEditToday().demoViewport()
                } else {
                    NavigationStack { destination(id.id) }.demoViewport()
                }
            }
            .task {
                guard DemoData.isRequested, let s = UserDefaults.standard.string(forKey: "OCDemoScreen") else { return }
                try? await Task.sleep(for: .seconds(1.5))
                screen = s
            }
    }

    @ViewBuilder
    private func destination(_ id: String) -> some View {
        if id.hasPrefix("metric-"), let m = TodayTile.Metric(rawValue: String(id.dropFirst(7))) {
            // As from a Today tile: on today's Day chart (#239), with the Measure card (#245).
            MetricDetailView(metric: m, tempUnitRaw: tempUnitRaw, startsOnDay: true,
                             measure: DemoData.measureSource(for: m))
        } else if id.hasPrefix("trend-"), let m = TodayTile.Metric(rawValue: String(id.dropFirst(6))) {
            MetricDetailView(metric: m, tempUnitRaw: tempUnitRaw)
        } else if id == "timeline" {
            DayDetailView(day: Date())
        } else if id == "day-stress" {
            MetricDayView(metric: .stress, tempUnitRaw: tempUnitRaw)
        } else if id == "pastNights" {
            SleepNightsBrowserView()
        } else if id == "naps" {
            DemoNapsScreen()
        } else if id == "workout-detail" {
            DemoWorkoutDetail.view
        } else if id == "workout-active" {
            DemoRingWorkoutActive()        // the ring's LIVE workout screen (a simulator has no ring)
        } else if id == "workout-idle" {
            DemoRingWorkoutIdle()          // the pre-start sport picker
        } else if id == "strap-workout-idle" {
            DemoStrapWorkoutIdle()         // the strap's pre-start picker under a full review list
        } else if id == "strap-workout-active" {
            DemoStrapWorkoutActive()       // the strap's LIVE workout screen
        } else if id == "export" {
            ExportView()   // #397: the export screen's copy in the doubled-string screenshots
        } else if id == "sources" {
            HealthSourcesView()
        } else if id.hasPrefix("sources-"), let t = HealthSourceTopic(rawValue: String(id.dropFirst(8))) {
            HealthSourcesView(focus: t)
        } else if id == "breathing" || id == "breathing-exhale" {
            // A box-breathing session frozen in its inhale (3 s) or exhale (11 s), over a synthetic HR.
            BreathingSessionView(source: VitalMeasureSource(demoState: VitalMeasureState(
                                     control: .ring(active: true, enabled: true), streaming: true,
                                     liveValue: 64, latestFrame: 64)),
                                 demoFrozenElapsed: id == "breathing" ? 3 : 11)
        } else if id == "helio-setup" {
            HelioSetupView()
        } else if id == "helio-setup-full" {
            // The whole page in one frame (a simulator can't scroll unattended): tall, then scaled down.
            GeometryReader { geo in
                HelioSetupView().frame(width: geo.size.width / 0.45, height: geo.size.height / 0.45)
                    .scaleEffect(0.45, anchor: .topLeading)
            }
        } else if id == "zepp-signin" {
            HelioKeySheet(onSaved: {}, onDone: {}, entry: .setupScreen)
        } else if id == "sleep-score" {
            DemoSleepScoreSheet()
        } else if id == "sleep-need" {
            DemoSleepNeedSheet()
        } else if id == "widgets" {
            DemoScoresWidgets()
        } else if id == "recovery" || id == "recovery-stale" || id == "strain" {
            DemoTodayScoresDetail(showsStrain: id == "strain", staleVitals: id == "recovery-stale")
        } else if id == "share-card" {
            DemoShareCard()   // #464, `-OCDemoShareLayout portrait|square|story`, `-OCDemoShareState scored|missing`
        } else if id == "today-scores-states" {
            DemoTodayScoresStates()
        } else if DemoWorkoutRun.screens.contains(id) {
            DemoWorkoutRun.screen(id)   // #504 part 2, with `-OCDemoSavedWorkouts 1` or more
        } else if id.hasPrefix("workout-builder") || id == "workout-editor" || id == "workout-options" || id == "exercise" || id == "workout-list" {
            DemoWorkouts.screen(id)   // #504: `-OCDemoSavedWorkouts 0|1|4` seeds the list
        } else if id == "bodyAge" || id == "bodyAge-tile" {
            DemoBodyAgeScreen(tileOnly: id == "bodyAge-tile")   // #426, `-OCDemoBodyAgeState`
        } else {
            DemoLiveCard()
        }
    }
}

private struct DemoScreenID: Identifiable { let id: String }

/// `-OCDemoSavedWorkouts 0|1|4` (#504): the saved-workouts list over SYNTHETIC workouts in a temporary
/// file (the real file is never touched). `-OCDemoScreen workout-builder | workout-builder-nothing |
/// workout-editor | exercise | workout-list` opens a builder screen. The builder's typed request is read
/// by a stub (a simulator may have no on-device model); `workout-builder-nothing` uses a bank without the
/// one exercise that fits every request, because the shipped bank never reaches "nothing fits".
enum DemoWorkouts {
    static let countKey = "OCDemoSavedWorkouts"

    static func fileIfRequested() -> SavedWorkoutFile? {
        guard DemoData.isRequested, UserDefaults.standard.object(forKey: countKey) != nil else { return nil }
        let count = UserDefaults.standard.integer(forKey: countKey)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("DemoSavedWorkouts.json")
        try? FileManager.default.removeItem(at: url)
        if let data = try? SavedWorkouts.encode(Array(workouts().prefix(count))) { try? data.write(to: url) }
        return SavedWorkoutFile(url: url)
    }

    static func workouts() -> [SavedWorkout] {
        guard let bank = ExerciseLibrary.readBundledBank() else { return [] }
        let now = Date()
        let specs: [(String, WorkoutRequest, Double)] = [
            ("Full body, dumbbells", WorkoutRequest(minutes: 40, gear: [.dumbbells], focus: .fullBody, skipped: [.shoulder]), 0),
            ("Leg day", WorkoutRequest(minutes: 50, gear: [.barbell, .bench, .machines], focus: .lowerBody), 3),
            ("Hotel room", WorkoutRequest(minutes: 15, gear: [], focus: .fullBody), 14),
            ("Push, cables and machines", WorkoutRequest(minutes: 45, gear: [.cables, .machines], focus: .push), 20),
        ]
        return specs.enumerated().compactMap { index, spec in
            guard case .workout(var items) = WorkoutPlanner.build(spec.1, bank: bank.exercises, history: RotationHistory(),
                                                                   seed: UInt64(7 + index)) else { return nil }
            // Weights on the first weighted rows only, so "Add weight" shows on the others.
            var weighted = 0
            for i in items.indices where bank.byId[items[i].exerciseId]?.takesWeight == true && weighted < 2 {
                items[i].weight = WorkoutWeight(kg: Double(14 + 4 * weighted), unit: .kg)
                weighted += 1
            }
            let date = now.addingTimeInterval(-spec.2 * 86_400)
            return SavedWorkout(name: spec.0, createdAt: date, savedAt: date, request: spec.1, items: items)
        }
    }

    struct StubReader: WorkoutRequestReader {
        func read(prompt: String) async throws -> WorkoutRequestReading {
            WorkoutRequestReading(minutes: 40, gear: [.dumbbells], focus: nil, skipped: [.shoulder], effort: nil)
        }
    }

    @MainActor @ViewBuilder
    static func screen(_ id: String) -> some View {
        switch id {
        case "workout-builder":
            WorkoutEditorView(model: WorkoutEditorModel(mode: .build, defaults: demoDefaults(), seed: { 11 }),
                              initialMessage: "40 min, just dumbbells, shoulder's bugging me",
                              reader: StubReader(), onClose: {})
        case "workout-builder-nothing":
            let bank = ExerciseLibrary.readBundledBank()
            let trimmed = bank.map { ExerciseBank(source: $0.source, commit: $0.commit, license: $0.license,
                                                  exercises: $0.exercises.filter { $0.id != "gw-dead-bug-heel-slide" }) }
            let library = trimmed.map { ExerciseLibrary(preloaded: $0) } ?? .shared
            let defaults = demoDefaults()
            let _ = defaults.set([String](), forKey: WorkoutBuilderSettings.gearKey)
            WorkoutEditorView(model: {
                let m = WorkoutEditorModel(mode: .build, library: library, defaults: defaults, seed: { 3 })
                m.change { $0.focus = .core; $0.skipped = Set(BodyArea.allCases) }
                return m
            }(), onClose: {})
        case "workout-options":
            WorkoutOptionsView(request: WorkoutRequest(minutes: 40, gear: [.dumbbells], skipped: [.shoulder]),
                               lowRecoveryNote: false, onCancel: {}, onBuild: { _ in })
        case "workout-editor":
            if let workout = workouts().first {
                WorkoutEditorView(model: WorkoutEditorModel(mode: .edit, workout: workout), onClose: {})
            }
        case "exercise":
            ExercisePageView(exerciseId: "wger-1084")
        default:
            SavedWorkoutsListView(onClose: {})
        }
    }

    /// A throwaway defaults domain, so a demo never changes the remembered gear and minutes.
    static func demoDefaults() -> UserDefaults {
        let d = UserDefaults(suiteName: "demo.workoutBuilder") ?? .standard
        d.removePersistentDomain(forName: "demo.workoutBuilder")
        return d
    }
}

/// `-OCDemoScreen naps` (#nap-separate-section): SYNTHETIC naps spread over several days, so the
/// Naps browser's day groups and its running total can be reviewed by screenshot. The ring demo
/// seeds no naps of its own, so without this the screen would only ever show its empty state.
///
/// Seeded into the demo store the way `DemoSleepNeed`'s single nap is, and ONLY when the store holds
/// no nap at all, so it can never duplicate or mix with another row. Every window is pre-marked as
/// already mirrored to Apple Health (`healthWritten`), so a synthetic nap is never offered to the
/// Health flush — `DemoSleepNeed`'s nap is the one seeded row that can be, and this one needn't be.
enum DemoNaps {
    static var isRequested: Bool { UserDefaults.standard.string(forKey: "OCDemoScreen") == "naps" }

    /// `-OCDemoNapsReadOnly YES`: render the state a Helio Strap wearer gets — `onNap` nil, so no
    /// Add, no chevrons, and no row that looks tappable and silently does nothing.
    static var isReadOnly: Bool { UserDefaults.standard.bool(forKey: "OCDemoNapsReadOnly") }

    /// Windows on whole 5-minute marks, as clock hours for the days before today (always in the
    /// past) and backwards from `now` for today, so the newest group is TODAY whatever time the
    /// screenshot runs: three days with naps, one day skipped, and a 3 h block that is a long nap.
    static func windows(now: Date, calendar: Calendar = .current) -> [(start: Date, minutes: Int)] {
        var out: [(start: Date, minutes: Int)] = []
        let startOfToday = calendar.startOfDay(for: now)
        // Today: a 45-minute nap ending an hour ago and a 20-minute one before lunch, both clamped
        // into today, so an early-morning run simply shows fewer rather than negative times.
        for (endsMinutesAgo, minutes) in [(60, 45), (240, 20)] {
            let end = now.addingTimeInterval(Double(-endsMinutesAgo) * 60)
            let start = end.addingTimeInterval(Double(-minutes) * 60)
            if start >= startOfToday { out.append((roundedTo5(start, calendar: calendar), minutes)) }
        }
        // Earlier days at fixed clock times.
        let earlier: [(daysAgo: Int, hour: Double, minutes: Int)] = [
            (1, 12.5, 30), (1, 15.0, 55), (1, 18.5, 25),
            (2, 14.0, 180),
            (4, 13.0, 40), (4, 16.5, 35),
        ]
        for e in earlier {
            guard let day = calendar.date(byAdding: .day, value: -e.daysAgo, to: startOfToday) else { continue }
            out.append((day.addingTimeInterval(e.hour * 3600), e.minutes))
        }
        return out
    }

    private static func roundedTo5(_ date: Date, calendar: Calendar) -> Date {
        let step = 5.0 * 60
        return Date(timeIntervalSinceReferenceDate: (date.timeIntervalSinceReferenceDate / step).rounded(.down) * step)
    }

    @MainActor
    static func applyIfRequested(_ context: ModelContext, now: Date) {
        guard DemoData.isRequested, isRequested else { return }
        // `-OCDemoNapsSettling YES` (decision 129): a nap that ended 25 minutes ago, not saved yet.
        if UserDefaults.standard.bool(forKey: "OCDemoNapsSettling") {
            let end = now.addingTimeInterval(-25 * 60)
            UserDefaults.standard.set(HelioSettlingNaps.encode([DateInterval(start: end.addingTimeInterval(-50 * 60), end: end)]),
                                      forKey: HelioSettlingNaps.key)
        } else {
            UserDefaults.standard.removeObject(forKey: HelioSettlingNaps.key)
        }
        guard (try? context.fetch(FetchDescriptor<StoredNap>()))?.isEmpty == true else { return }
        for w in windows(now: now) {
            let end = w.start.addingTimeInterval(Double(w.minutes) * 60)
            let row = StoredNap(start: w.start, end: end, asleepMin: w.minutes,
                                isLongNap: end.timeIntervalSince(w.start) >= NapDetection.longNapDuration,
                                healthWritten: true, updatedAt: now)
            row.healthWrittenStart = w.start
            row.healthWrittenEnd = end
            context.insert(row)
        }
        try? context.save()
    }
}

/// `-OCDemoScreen naps`: the Naps browser over those synthetic naps, in its editable state by
/// default and read-only with `-OCDemoNapsReadOnly YES`. The editable state's sheet is wired to a
/// closure that only REPORTS success — like `DemoEditToday`, it opens and nothing is saved, because
/// the one real nap-write path (`RingScanner.applyNapEdit`) needs a ring a simulator doesn't have.
private struct DemoNapsScreen: View {
    var body: some View {
        NapsBrowserView(onNap: DemoNaps.isReadOnly ? nil : { _, _ in true })
    }
}

/// `-OCDemoScreen share-card` (#464, decision 116e): the share sheet over SYNTHETIC scores. `-OCDemoShareLayout`
/// picks the layout; `-OCDemoShareState low` a low Recovery, `missing` shows the empty dials with their reasons instead.
private struct DemoShareCard: View {
    var body: some View {
        let d = UserDefaults.standard
        let layout = d.string(forKey: "OCDemoShareLayout").flatMap(ShareCardLayout.init(rawValue:)) ?? .portrait
        let now = Date()
        let night = TodayScores.Night(nightKey: Calendar.current.startOfDay(for: now),
                                      inBedStart: now.addingTimeInterval(-9 * 3_600),
                                      inBedEnd: now.addingTimeInterval(-3_600),
                                      sleepScore: d.string(forKey: "OCDemoShareState") == "low" ? 38 : 84, stressScore: 40, asleepMin: 432)
        let missing = d.string(forKey: "OCDemoShareState") == "missing"
        let scores = TodayScores.build(night: missing ? nil : night, strain: nil, trendsLoaded: true, now: now)
        ShareCardSheet(scores: scores, date: now, layout: layout)
    }
}

/// `-OCDemoScreen today-edit` (decision 94): the Edit Today sheet over a SYNTHETIC layout: the headache
/// log on but its card hidden, women's health off (so no Cycle row), a ring install (no strap tiles).
/// Done and Cancel only close it; nothing is saved.
private struct DemoEditToday: View {
    var body: some View {
        var layout = TodayLayout.standard
        layout.setShown(.headache, false)
        return EditTodaySheet(layout: layout, gates: TodayFeatureGates(womensHealth: false, headache: true),
                              tiles: .ringOnly, onFinish: { _ in })
    }
}

/// `-OCDemoScreen sleep-score`: the Sleep Score breakdown sheet over the seeded demo night.
private struct DemoSleepScoreSheet: View {
    @Query(sort: \StoredSleepSummary.night, order: .reverse) private var nights: [StoredSleepSummary]

    var body: some View {
        if let breakdown = nights.first?.scoreBreakdown {
            SleepScoreBreakdownView(breakdown: breakdown)
        } else {
            Text("No score breakdown for this night").foregroundStyle(.secondary)
        }
    }
}

/// `-OCDemoScreen workout-detail` (#365): a SYNTHETIC 5.3 km outdoor run with a 2-minute pause and a
/// varying pace, so the Splits card shows whole splits and a partial one.
private enum DemoWorkoutDetail {
    @MainActor static var view: some View {
        let start = Date().addingTimeInterval(-3_600)
        var fixes: [CLLocation] = []
        var lat = 25.76, t = 0.0
        let pause = DateInterval(start: start.addingTimeInterval(900), end: start.addingTimeInterval(1_020))
        while t <= 1_800 {
            let at = start.addingTimeInterval(t)
            if !(pause.start...pause.end).contains(at) {
                fixes.append(CLLocation(coordinate: CLLocationCoordinate2D(latitude: lat, longitude: -80.19),
                                        altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: at))
                let speed = 3.0 + 0.4 * sin(t / 240)          // ~5:00–6:20 /km
                lat += speed * 2 / 111_000
            }
            t += 2
        }
        let meters = zip(fixes, fixes.dropFirst()).reduce(0.0) { sum, step in
            step.1.timestamp.timeIntervalSince(step.0.timestamp) > 2 ? sum : sum + step.1.distance(from: step.0)
        }
        let item = WorkoutHistoryReader.Item(id: UUID(), activityType: .running, start: start,
                                             end: start.addingTimeInterval(1_800), activeKcal: 412,
                                             distanceMeters: meters, avgHR: 152, maxHR: 171, pauses: [pause])
        return WorkoutDetailView(item: item, demoRoute: fixes)
    }
}

private struct DemoLiveCard: View {
    @State private var buffer: LiveBuffer = {
        var b = LiveBuffer()
        let now = Date().timeIntervalSince1970
        for k in 0..<45 {
            let t = Double(k) * 2
            b.append(value: (62 + 4 * sin(t / 9) + 2 * sin(t / 3.1)).rounded(), at: now - 90 + t)
        }
        return b
    }()

    var body: some View {
        ScrollView {
            LiveMeasureStrip(title: "Live heart rate", value: Int(buffer.latest), unit: .beatsPerMinute, tint: Theme.hr,
                             pulses: true,
                             sessionRange: buffer.points.reduce(into: LiveSessionRange()) { $0.include($1.value) },
                             buffer: buffer)
            .padding(16)
        }
        .background(Theme.pageBackground)
        .navigationTitle("Today")
    }
}

/// `-OCDemoScreen recovery | strain` (decision 93): the Recovery or Strain detail over the seeded demo
/// data, built from the same trends load and night row Today uses. `recovery-stale` (decision 98) moves
/// the runner's verdict one night earlier, so the detail shows a verdict Recovery doesn't count.
private struct DemoTodayScoresDetail: View {
    let showsStrain: Bool
    var staleVitals = false
    @Environment(\.modelContext) private var modelContext
    @AppStorage("units.temperature") private var tempUnitRaw = TemperatureUnit.localeDefault.rawValue
    @State private var trends = TrendsData()
    @State private var loaded = false
    @State private var vitals = TodayVitals.pending

    var body: some View {
        Group {
            if showsStrain {
                // Decision 115: the suggested range from the same scores model Today builds.
                // `-OCDemoStrainBasis waiting` (decision 115h): the state before yesterday's final strain is in.
                TodayScoresSource(strain: trends.todayStrain, trendsLoaded: loaded, vitals: vitals,
                                  strainBasis: UserDefaults.standard.string(forKey: "OCDemoStrainBasis") == "waiting"
                                      ? .waitingForYesterday(have: 13) : trends.strainBasis) { scores in
                    StrainDetailView(reading: loaded ? trends.todayStrain : nil, onHeartRate: {},
                                     target: scores.target, recoveryTier: scores.recovery.result?.tier)
                }
                .background { TodayVitalsRunner(onChange: { vitals = $0 }) }
            } else {
                // Today's one Vitals Status computation, as on Today, for Recovery's verdict.
                TodayScoresSource(strain: trends.todayStrain, trendsLoaded: loaded, vitals: vitals) { scores in
                    RecoveryDetailView(scores: scores,
                                       tiles: TodayTiles.build(points: trends.points, restingHR: trends.restingHR,
                                                               tempUnit: TemperatureUnit(rawValue: tempUnitRaw) ?? .celsius,
                                                               scope: .from(trends)))
                }
                .background { TodayVitalsRunner(onChange: { vitals = staleVitals ? Self.oneNightEarlier($0) : $0 }) }
            }
        }
        .task {
            trends = await TrendsData.loadAsync(container: modelContext.container, tempUnitRaw: tempUnitRaw)
            loaded = true
        }
    }

    /// The same verdict, dated one night earlier.
    private static func oneNightEarlier(_ v: TodayVitals) -> TodayVitals {
        guard let nights = v.nights else { return v }
        let cal = Calendar.current
        func earlier(_ n: NightDate) -> NightDate {
            let date = cal.date(from: DateComponents(year: n.year, month: n.month, day: n.day)) ?? Date()
            return NightDate(cal.date(byAdding: .day, value: -1, to: date) ?? date, calendar: cal)
        }
        var out = v
        out.nights = VitalsVerdictNights(oldest: earlier(nights.oldest), newest: earlier(nights.newest))
        return out
    }
}

/// `-OCDemoScreen today-scores-states` (decision 93): the scores card in its honest states, from
/// SYNTHETIC inputs only: (A) morning, last night not synced; (B) a night stored without a score;
/// (C) sleep alone with a hard day; then a fully scored day. Scaled to fit one screenshot.
private struct DemoTodayScoresStates: View {
    var body: some View {
        GeometryReader { geo in
            // A scroll container, so the stack is never squeezed to the screen's height (the dials
            // are flexible and would collapse); then the whole thing is scaled down to fit one shot.
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(Self.states().enumerated()), id: \.offset) { _, state in
                        Text(state.title).font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                        TodayScoresCard(scores: state.scores, sentence: state.sentence)
                    }
                }
                .padding()
            }
            .frame(width: geo.size.width / Self.scale, height: geo.size.height / Self.scale)
            .scaleEffect(Self.scale, anchor: .topLeading)
        }
        .background(Theme.pageBackground)
    }

    private static let scale: CGFloat = 0.62

    private struct Sample {
        let title: String
        let scores: TodayScores
        let sentence: String
    }

    private static func states(now: Date = Date()) -> [Sample] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: now)
        func night(daysAgo: Int, score: Int, stress: Int, asleep: Int) -> TodayScores.Night {
            let wake = today.addingTimeInterval(Double(-daysAgo) * 86_400 + 6.75 * 3600)
            let bed = wake.addingTimeInterval(-Double(asleep + 40) * 60)
            return .init(nightKey: cal.startOfDay(for: wake), inBedStart: bed, inBedEnd: wake,
                         sleepScore: score, stressScore: stress, asleepMin: asleep)
        }
        func strain(_ value: Double?, minutes: Int) -> DailyStrain.Reading {
            DailyStrain.Reading(strain: value, coveredSeconds: minutes * 60, latestSampleAt: now,
                                maxHR: 185, restingHR: 54)
        }
        func sentence(_ s: TodayScores, hrv: BaselineTrend.Direction? = nil, rhr: BaselineTrend.Direction? = nil) -> String {
            TodaySynthesis.sentence(.init(readiness: s.report.readiness, hrv: hrv, restingHR: rhr,
                                          lastNightSleepMinutes: s.report.lastNightAsleepMin,
                                          newestDataAt: now, now: now))
        }
        let a = TodayScores.build(night: night(daysAgo: 1, score: 81, stress: 40, asleep: 430),
                                  strain: strain(1.2, minutes: 90), trendsLoaded: true, now: now)
        let b = TodayScores.build(night: night(daysAgo: 0, score: 0, stress: 0, asleep: 401),
                                  strain: strain(nil, minutes: 4), trendsLoaded: true, now: now)
        let c = TodayScores.build(night: night(daysAgo: 0, score: 52, stress: 0, asleep: 308),
                                  strain: strain(15.2, minutes: 400), trendsLoaded: true, now: now)
        let d = TodayScores.build(night: night(daysAgo: 0, score: 85, stress: 33, asleep: 437),
                                  strain: strain(8.4, minutes: 300), trendsLoaded: true, now: now)
        return [
            Sample(title: "A · Morning, last night not synced yet", scores: a, sentence: sentence(a)),
            Sample(title: "B · Night stored without a score", scores: b, sentence: sentence(b)),
            Sample(title: "C · Sleep alone and a hard day", scores: c, sentence: sentence(c)),
            Sample(title: "Scored", scores: d, sentence: sentence(d, hrv: .within, rhr: .within)),
        ]
    }
}
#endif
