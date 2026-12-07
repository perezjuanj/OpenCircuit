import SwiftUI
import UIKit
import UserNotifications
import OpenCircuitKit

/// Body-measurement ENTRY unit for the Profile section (#151). Storage stays canonical kg/cm
/// (OpenCircuitKit's BMR math expects metric); this only picks which units the weight/height fields
/// present and edit in. Defaults to the locale's measurement system so a metric-region user enters
/// kg/cm out of the box. Kept local to this settings screen and mirrors the `DistanceUnit` shape in
/// OpenCircuitKit's `UnitPreferences`.
private enum BodyUnit: String, CaseIterable {
    case metric   = "metric"    // kg / cm
    case imperial = "imperial"  // lb + ft/in

    static var localeDefault: BodyUnit {
        if #available(iOS 16, *) {
            return Locale.current.measurementSystem == .us ? .imperial : .metric
        }
        return Locale.current.regionCode == "US" ? .imperial : .metric
    }
}

@MainActor
struct UserProfileSettingsView: View {
    @AppStorage(ProfileAge.birthDateKey) private var birthDateRaw = ""
    @AppStorage(ProfileAge.legacyAgeKey) private var legacyAge = ProfileAge.placeholder
    /// The age from the birthday (decision 105i). The two keys above are here only so the view redraws
    /// when either changes; the age itself always comes from `ProfileAge`.
    private var age: Int { ProfileAge.current() }
    @AppStorage("userProfile.weightKg") private var weightKg = 70.0
    /// When the user last edited the weight (#284), epoch seconds; 0 = never stamped. Lets a newer
    /// Apple Health body mass take over the calorie math without ever overwriting this field.
    @AppStorage(WeightResolver.Keys.manualSetAt) private var weightSetAtEpoch = 0.0
    @AppStorage(WeightResolver.Keys.healthKg) private var healthWeightKg = 0.0
    @AppStorage(WeightResolver.Keys.healthAt) private var healthWeightAtEpoch = 0.0
    @AppStorage("userProfile.heightCm") private var heightCm = 170.0
    @AppStorage("userProfile.sex") private var sexRaw = BiologicalSex.male.rawValue

    // Height is edited via local feet/inches buffers, seeded from `heightCm` on appear and
    // written back on change. Binding the text fields straight to a `heightCm`-derived value
    // reset them on every keystroke (the shared @AppStorage write re-rendered the field
    // mid-edit), which made the inches field nearly uneditable — couldn't enter 10/11. The
    // imperial weight field below had the identical problem for any 2+ digit value.
    @State private var heightFeetInput = 0
    @State private var heightInchesInput = 0
    /// Local lb editing buffer, seeded from `weightKg` on appear — mirrors the ft/in buffers
    /// above for the same reason (a live `weightKg`-converting Binding reset the field on
    /// every keystroke, so only the first digit of e.g. "250" would ever stick).
    @State private var weightLbInput = 0
    @Environment(\.locale) private var locale
    @FocusState private var isEditingMetricWeight: Bool
    @State private var metricWeightDraft: String?

    /// Presents the onboarding/welcome flow again from About ▸ "How it works" (#103).
    @State private var showOnboarding = false

    // Apple Health connection. Auth lives here so there's ALWAYS a reachable entry point — the
    // dashboard's authorize button is a post-sync nudge that only appears when there's un-synced
    // history. `health` queries the shared HKHealthStore, so its status matches the dashboard's.
    private let health = HealthKitWriter()
    private let historyInspector = HealthKitHistoryInspector()
    @State private var healthAuthorized = false
    @State private var healthUnavailable = false
    /// Tri-state Health share status (#132): a PARTIAL grant (heart rate on, another type off) must
    /// not read as a plain "Connected" while those metrics silently never reach Health.
    @State private var healthShareState: HealthKitWriter.ShareState = .unauthorized
    /// Persisted per-metric Health write failures (#135), surfaced here alongside the partial-grant
    /// state so Profile and the dashboard tell one consistent story. Names, so Recovery HRV's own
    /// failure (decision 59e) reads as itself, not as the regular HRV.
    @State private var healthWriteFailureNames: [String] = []
    /// The one-time iOS permission sheet was already used (declined) — `requestAuthorization`
    /// would silently no-op, so the button must route to the Health app instead. Re-probed on
    /// appear, on foreground return (the user may have just flipped the toggles), and after a
    /// live decline.
    @State private var healthPromptExhausted = false
    /// Decision 59c: the regular-HRV copy's switch, read by every flush (`RecoveryHRVDefaults`).
    @AppStorage(RecoveryHRVDefaults.writesRegularCopyKey) private var writesRegularHRV = true
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var historicalReport: HealthKitHistoryInspector.Report?
    @State private var historicalCheckError: String?
    @State private var historicalCheckRunning = false

    // Periodic background recording toggle — same UserDefaults key RingSession reads. Default true
    // so connected sessions keep recording fresh HR/SpO₂ samples without requiring a foreground
    // live-measure screen; flip off to save ring battery.
    @AppStorage(RingSession.autoMeasureEnabledKey) private var autoMeasureEnabled = true

    // Sleep schedule (manual). Persisted as minutes-since-midnight so it's timezone-free
    // and feeds OpenCircuitKit's `SleepWindow` math directly. Keys/defaults are shared with
    // `ManualSleepSchedule` via `SleepScheduleDefaults`. Disabled by default: until the
    // user opts in, the night-temp window keeps using the detected sleep span.
    @AppStorage(SleepScheduleDefaults.enabled) private var sleepEnabled = false
    @AppStorage(SleepScheduleDefaults.bedMinutes)
    private var bedMinutes = SleepScheduleDefaults.defaultBedMinutes
    @AppStorage(SleepScheduleDefaults.wakeMinutes)
    private var wakeMinutes = SleepScheduleDefaults.defaultWakeMinutes

    // Daily goals (#77). Keys/defaults shared with GoalsCardView via `GoalDefaults`.
    @AppStorage(GoalDefaults.workdaySteps)    private var workdaySteps    = GoalDefaults.defaultWorkdaySteps
    @AppStorage(GoalDefaults.weekendSteps)    private var weekendSteps    = GoalDefaults.defaultWeekendSteps
    @AppStorage(GoalDefaults.activeKcal)      private var activeKcalGoal  = GoalDefaults.defaultActiveKcal
    @AppStorage(GoalDefaults.activityMinutes) private var actMinGoal      = GoalDefaults.defaultActivityMinutes
    @AppStorage(GoalDefaults.workdaySleepMin) private var workdaySleepMin = GoalDefaults.defaultWorkdaySleepMin
    @AppStorage(GoalDefaults.weekendSleepMin) private var weekendSleepMin = GoalDefaults.defaultWeekendSleepMin

    // Women's health toggle (#78). Off by default — users who don't want this feature
    // never see the cycle calendar card on the dashboard. Shared key with ContentView.
    @AppStorage("userProfile.womensHealthEnabled") private var womensHealthEnabled = false

    // Headache log toggle. Off by default — the dashboard card stays hidden until the user asks
    // for it. Shared key with ContentView, referenced through `HeadacheDefaults.enabled` rather
    // than a second copy of the literal (the `userProfile.womensHealthEnabled` string above is
    // typed out in both files, which is exactly the drift hazard we're not repeating).
    @AppStorage(HeadacheDefaults.enabled) private var headacheEnabled = false
    /// Distinct from the app-wide `showOnboarding` above — this is the headache-specific explainer.
    @State private var showHeadacheOnboarding = false
    /// Whether the morning signal is live. User-writable to OFF at any time; only the 21-night
    /// unlock (or an explicit resume) sets it true.
    @AppStorage(HeadacheDefaults.unlocked) private var headacheAlertsOn = false
    /// `yyyymmdd` of the day the morning signal first unlocked. 0 = never — before that there is
    /// nothing to switch, so the row is a status line rather than a dead toggle.
    @AppStorage(HeadacheDefaults.promotedOnDayKey) private var headachePromotedDay = 0

    /// The morning signal only becomes a real control once it has actually unlocked.
    private var headacheAlertsAvailable: Bool { headachePromotedDay != 0 || headacheAlertsOn }

    /// Present the explainer when the user has never seen it, OR has seen a version whose promises
    /// this build no longer keeps. Version 1 said "it won't notify you" — that is now false, and a
    /// latched Bool would have left the retraction undelivered forever.
    private func presentHeadacheOnboardingIfNeeded() {
        let d = UserDefaults.standard
        var seen = d.integer(forKey: HeadacheDefaults.onboardingVersion)
        // Migration: an install predating the version key that already saw the v1 explainer.
        if seen == 0, d.bool(forKey: HeadacheDefaults.onboardingShown) { seen = 1 }
        guard seen < HeadacheDefaults.currentOnboardingVersion else { return }
        d.set(HeadacheDefaults.currentOnboardingVersion, forKey: HeadacheDefaults.onboardingVersion)
        d.set(true, forKey: HeadacheDefaults.onboardingShown)
        showHeadacheOnboarding = true
    }

    // Unit preferences (#83). Default to locale-appropriate units out of the box.
    @AppStorage("units.temperature") private var tempUnitRaw = TemperatureUnit.localeDefault.rawValue
    @AppStorage("units.distance")    private var distUnitRaw = DistanceUnit.localeDefault.rawValue
    // Body-measurement entry unit (#151). Storage stays kg/cm; only the Profile weight/height
    // fields switch between kg/cm and lb + ft/in. Defaults to the locale's measurement system.
    @AppStorage("units.body")        private var bodyUnitRaw = BodyUnit.localeDefault.rawValue

    // Local calibration server + BP estimate Health writeback.
    @AppStorage(CalibrationDefaults.baseURLKey) private var calibrationBaseURL = CalibrationDefaults.defaultBaseURL
    @AppStorage(CalibrationDefaults.apiTokenKey) private var calibrationAPIToken = ""
    @AppStorage(CalibrationDefaults.autoWriteBPToHealthKey) private var autoWriteBPToHealth = false

    // Indoor-workout background keep-alive — shared key with WorkoutSessionManager. Off by default.
    // When on, an indoor workout runs a coarse location session purely to keep the app alive while
    // the screen is locked so HR keeps recording (costs battery; shows the blue location indicator).
    @AppStorage(WorkoutSessionManager.indoorKeepAliveEnabledKey) private var indoorKeepAlive = false
    // Pause a running workout when a call connects (WorkoutCallPauseCoordinator). On by default.
    @AppStorage(WorkoutCallPause.enabledKey) private var pauseOnCall = true

    // App-side reminder settings (#84). Keys/defaults shared with ReminderDefaults.
    @AppStorage(ReminderDefaults.sedentaryEnabled)     private var sedentaryEnabled    = true
    @AppStorage(ReminderDefaults.sedentaryIntervalMin) private var sedentaryIntervalMin = 50
    @AppStorage(ReminderDefaults.wearEnabled)          private var wearEnabled          = false
    @AppStorage(ReminderDefaults.bedtimeEnabled)       private var bedtimeEnabled       = false
    @AppStorage(ReminderDefaults.bedtimeMinutesBefore) private var bedtimeMinutesBefore = 30

    // Health-alert thresholds (#73) + skin-temp/fever toggle (#85) + the shared quiet-hours (DND)
    // window. Keys/defaults shared with the notification engine via `HealthAlertDefaults`.
    @AppStorage(HealthAlertDefaults.highHREnabled) private var highHREnabled = true
    @AppStorage(HealthAlertDefaults.highHRBpm) private var highHRBpm = HealthAlertDefaults.defaultHighHRBpm
    @AppStorage(HealthAlertDefaults.lowSpO2Enabled) private var lowSpO2Enabled = true
    @AppStorage(HealthAlertDefaults.lowSpO2Percent) private var lowSpO2Percent = HealthAlertDefaults.defaultLowSpO2Percent
    @AppStorage(HealthAlertDefaults.elevatedHREnabled) private var elevatedHREnabled = true
    @AppStorage(HealthAlertDefaults.elevatedHRBpm) private var elevatedHRBpm = HealthAlertDefaults.defaultElevatedHRBpm
    @AppStorage(HealthAlertDefaults.tempFeverEnabled) private var tempFeverEnabled = true
    @AppStorage(HealthAlertDefaults.quietEnabled) private var quietEnabled = false
    @AppStorage(HealthAlertDefaults.quietStartMinutes) private var quietStart = HealthAlertDefaults.defaultQuietStart
    @AppStorage(HealthAlertDefaults.quietEndMinutes) private var quietEnd = HealthAlertDefaults.defaultQuietEnd

    /// System notification-authorization status, surfaced so the alert / quiet-hours / reminder
    /// settings warn when delivery is off (#136). Refreshed on appear + on scene-active (the user
    /// may flip it in iOS Settings while away). `.provisional`/`.ephemeral` still deliver (quietly),
    /// so they are treated as OK — no banner. Read-only here: opening Settings never itself requests
    /// authorization (the lazy-prompt design is preserved).
    @State private var notifStatus: UNAuthorizationStatus = .notDetermined

    /// The Profile age row's value: the age from the birthday, else a typed age from before decision
    /// 105i, else "Not set" (the 35 every number uses meanwhile is a placeholder, #232).
    static func ageRowValue(defaults: UserDefaults = .standard, now: Date = Date()) -> String {
        ProfileAge.resolved(defaults, now: now).map { String($0) } ?? notSet
    }

    /// The Profile rows' "nothing stored" value.
    static var notSet: String { String(localized: "Not set", comment: "Profile row value: nothing entered yet") }

    /// The Profile birthday row's value: the stored birthday as a date, else "Not set".
    static func birthdayRowValue(defaults: UserDefaults = .standard) -> String {
        guard let date = ProfileAge.birthDate(defaults) else { return notSet }
        return date.formatted(date: .abbreviated, time: .omitted)
    }

    /// The birthday picker sheet (decision 105i) and the date it is editing.
    @State private var showBirthdayPicker = false
    @State private var birthdayDraft = Date()

    /// The settings that drive only the ring (auto-record, BP write-back, the sedentary and wear
    /// reminders) are hidden while the Helio Strap is chosen; their stored values are untouched
    /// (#215, review-224 S4).
    private var ringChosen: Bool { ActiveDeviceChoiceStore.shared.isRing }

    var body: some View {
        Form {
            Section("Profile") {
                // Decision 105i: the birthday, not a typed age, so the age goes up on its own. The row
                // opens a date picker; the age under it is worked out, never typed.
                Button {
                    birthdayDraft = ProfileAge.pickerStart()
                    showBirthdayPicker = true
                } label: {
                    LabeledContent("Birthday", value: Self.birthdayRowValue())
                }
                .foregroundStyle(.primary)
                .accessibilityHint(Text("Opens a date picker"))
                LabeledContent("Age", value: Self.ageRowValue())
                if ProfileAge.needsBirthday() {
                    Text("Add your birthday so your age goes up on its own. Until then OpenCircuit uses the age you entered.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                // Next to the age the max HR formula uses (decision 83): the zones, and a max HR of your own.
                NavigationLink {
                    HeartRateZonesSettingsView()
                } label: {
                    LabeledContent("Heart Rate Zones", value: HeartRateZoneSummary.profileRowValue(age: age))
                }
                LabeledContent("Weight") {
                    HStack(spacing: 4) {
                        if bodyUnit == .metric {
                            TextField("kg", text: Binding(
                                get: { metricWeightDraft ?? formattedMetricWeight },
                                set: { metricWeightDraft = $0 }
                            ))
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .focused($isEditingMetricWeight)
                            .onChange(of: isEditingMetricWeight) { _, isEditing in
                                if !isEditing { commitMetricWeight() }
                            }
                            .onSubmit {
                                commitMetricWeight()
                                isEditingMetricWeight = false
                            }
                            Text("kg").foregroundStyle(.secondary)
                        } else {
                            TextField("lb", value: $weightLbInput, format: .number)
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing)
                                .onChange(of: weightLbInput) { _, _ in commitWeight() }
                            Text("lb").foregroundStyle(.secondary)
                        }
                    }
                    // Seed the lb buffer from the current `weightKg` when the imperial field is
                    // (or becomes) visible — on first appear AND when the user flips the unit
                    // picker to imperial — mirroring the height ft/in seeding below (#151).
                    .onAppear { if bodyUnit == .imperial { seedWeightInput() } }
                    .onChange(of: bodyUnitRaw) { _, newRaw in
                        if newRaw == BodyUnit.imperial.rawValue {
                            // Switching to lb ends a kg edit: the kg field leaves without losing
                            // focus, so save its draft here, then seed lb from the result. A draft
                            // left behind would come back on the next switch to kg and be saved
                            // over a newer lb entry when Profile closes (#446).
                            commitMetricWeight()
                            seedWeightInput()
                        }
                    }
                }
                if let note = healthWeightNote {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
                LabeledContent("Height") {
                    HStack(spacing: 4) {
                        if bodyUnit == .metric {
                            // Metric path (#151): a single cm field bound to the canonical store. No
                            // ft/in local buffers, so `commitHeight()` can't clobber a cm entry.
                            TextField("cm", value: $heightCm, format: .number.precision(.fractionLength(0)))
                                .keyboardType(.decimalPad)
                                .multilineTextAlignment(.trailing)
                                .frame(maxWidth: 64)
                            Text("cm").foregroundStyle(.secondary)
                        } else {
                            TextField("ft", value: $heightFeetInput, format: .number)
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing)
                                .frame(maxWidth: 36)
                                .onChange(of: heightFeetInput) { _, _ in commitHeight() }
                            Text("ft").foregroundStyle(.secondary)
                            TextField("in", value: $heightInchesInput, format: .number)
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing)
                                .frame(maxWidth: 36)
                                .onChange(of: heightInchesInput) { _, newValue in
                                    // A typed value ≥12 (or negative) snaps back into 0...11.
                                    let clamped = min(max(newValue, 0), 11)
                                    if clamped != newValue { heightInchesInput = clamped }
                                    commitHeight()
                                }
                            Text("in").foregroundStyle(.secondary)
                        }
                    }
                    // Seed the ft/in buffers from the current `heightCm` when the imperial fields are
                    // (or become) visible — on first appear AND when the user flips the unit picker to
                    // imperial — so switching shows the converted value rather than a stale 0 ft 0 in
                    // (which would immediately commit and wipe the stored height). No-op for metric.
                    .onAppear { if bodyUnit == .imperial { seedHeightInputs() } }
                    .onChange(of: bodyUnitRaw) { _, newRaw in
                        if newRaw == BodyUnit.imperial.rawValue { seedHeightInputs() }
                    }
                }
                Picker("Sex", selection: $sexRaw) {
                    ForEach(BiologicalSex.allCases, id: \.rawValue) { sex in
                        Text(sex == .male ? String(localized: "Male") : String(localized: "Female")).tag(sex.rawValue)
                    }
                }
            }

            Section("Apple Health") {
                if healthAuthorized {
                    let missing = healthAttentionNames
                    if missing.isEmpty {
                        LabeledContent("Status") {
                            Label("Connected", systemImage: "checkmark.circle.fill")
                                .labelStyle(.titleAndIcon)
                                .foregroundStyle(.green)
                        }
                        Text(ProfileDeviceCopy.healthWriting(activeDevice))
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        // A partial grant (#132) or a persisted write failure (#135): don't claim a
                        // blanket "Connected" while these metrics silently never reach Health.
                        LabeledContent("Status") {
                            Label("Partial", systemImage: "exclamationmark.triangle.fill")
                                .labelStyle(.titleAndIcon)
                                .foregroundStyle(.orange)
                        }
                        Text("These aren't reaching Apple Health: \(missing.joined(separator: ", ")).")
                            .font(.caption).foregroundStyle(.secondary)
                        Button {
                            openURL(HealthKitWriter.healthAppURL)
                        } label: {
                            Label("Review in the Health App", systemImage: "heart.text.square")
                        }
                    }
                } else if HealthKitWriter.isAvailable {
                    if healthPromptExhausted {
                        // iOS shows the permission sheet once, ever — after a decline,
                        // requestAuthorization is a silent no-op (the "dead button" bug). The
                        // only remaining path is Health's own toggles, so take the user there.
                        Button {
                            openURL(HealthKitWriter.healthAppURL)
                        } label: {
                            Label("Turn On in the Health App", systemImage: "heart.text.square")
                        }
                        Text("Health access was declined earlier, and iOS only shows that prompt once. Tap above to open Health, then: profile picture ▸ Privacy ▸ Apps ▸ OpenCircuit — switch on what you'd like to share. It takes effect the moment you come back.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Button {
                            Task {
                                do {
                                    try await health.requestAuthorization()
                                } catch {
                                    // Thrown only when the HealthKit entitlement is absent — the
                                    // signature of a free-Apple-ID sideload (the entitlement is paid-
                                    // account only and is stripped on re-sign). Surface it; the app
                                    // still works as a local dashboard. (#104)
                                    healthUnavailable = true
                                }
                                await refreshHealthAuthState()
                            }
                        } label: {
                            Label("Connect Apple Health", systemImage: "heart.text.square")
                        }
                        if healthUnavailable {
                            Text("Apple Health isn't available on this device or build. OpenCircuit still works as a local dashboard.")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text(ProfileDeviceCopy.healthSummary(activeDevice))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Text("Apple Health isn't available on this device.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if HealthKitWriter.isAvailable, RecoveryHRVCopy.showsSwitch(recoveryHRVType: health.recoveryHRVType) {
                    Toggle(RecoveryHRVCopy.switchTitle, isOn: $writesRegularHRV)
                    Text(RecoveryHRVCopy.switchFooter)
                        .font(.caption).foregroundStyle(.secondary)
                }
                if HealthKitWriter.isAvailable {
                    Button {
                        Task { await runHistoricalHealthCheck() }
                    } label: {
                        Label("Check historical baseline data", systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90")
                    }
                    .disabled(historicalCheckRunning)
                    if historicalCheckRunning {
                        ProgressView("Scanning Apple Health history…")
                            .font(.caption)
                    }
                    if let historicalReport {
                        HistoricalHealthCheckView(report: historicalReport)
                    } else if let historicalCheckError {
                        Text(historicalCheckError)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Read the last 30 days of Apple Health history to see whether missing baseline inputs can be recovered there before adding a full reverse import.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .task { await refreshHealthAuthState() }
            .onChange(of: scenePhase) { _, phase in
                // Coming back from the Health app: reflect freshly-flipped toggles immediately.
                if phase == .active { Task { await refreshHealthAuthState() } }
            }

            if ringChosen {
                Section("Tracking") {
                    Toggle("Auto-record HR & SpO₂", isOn: $autoMeasureEnabled)
                    Text("While connected, OpenCircuit periodically records heart rate (~every 10 min) and blood oxygen in the background so the app and Apple Health pick up fresh samples without relying on a live home-screen reading. Uses more ring battery.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

#if DEBUG
            // App Store readiness: the calibration server is the same developer-only BP tool the Today
            // card already hides in Release (#152). It uploads raw PPG to an arbitrary URL and writes
            // unvalidated BP estimates to Apple Health, neither of which a store build may offer.
            Section("Calibration server") {
                TextField("Base URL", text: $calibrationBaseURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                SecureField("API token (optional)", text: $calibrationAPIToken)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if ringChosen {
                    Toggle("Write BP estimates to Apple Health", isOn: $autoWriteBPToHealth)
                }
                Text("Used by the cuff + PPG calibration flow. OpenCircuit uploads raw PPG to `/ppg/import`, optional ECG to `/ecg/raw-import`, and calibration metadata to `/calibration/session`.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
#endif

            Section("Sleep schedule") {
                Toggle("Use manual sleep schedule", isOn: $sleepEnabled)
                if sleepEnabled {
                    DatePicker("Bedtime", selection: bedTimeBinding,
                               displayedComponents: .hourAndMinute)
                    DatePicker("Wake", selection: wakeTimeBinding,
                               displayedComponents: .hourAndMinute)
                }
                Text("Bounds the overnight skin-temp window. When Apple Health is authorized, your iOS Sleep schedule is used instead.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Sleep Focus sync") {
                NavigationLink {
                    SleepFocusSyncSetupView()
                } label: {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Sync when Sleep Focus ends")
                            Text("One-time setup in iOS Settings")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "moon.zzz.fill")
                            .foregroundStyle(.indigo)
                    }
                }
                Text(ProfileDeviceCopy.sleepFocusNote(activeDevice))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Daily goals") {
                Stepper(value: $workdaySteps, in: 1_000...30_000, step: 500) {
                    LabeledContent("Weekday steps", value: workdaySteps.formatted())
                }
                Stepper(value: $weekendSteps, in: 1_000...30_000, step: 500) {
                    LabeledContent("Weekend steps", value: weekendSteps.formatted())
                }
                Stepper(value: $activeKcalGoal, in: 50...1_500, step: 25) {
                    LabeledContent("Active calories", value: String(localized: "\(String(Int(activeKcalGoal))) kcal"))
                }
                Stepper(value: $actMinGoal, in: 5...180, step: 5) {
                    LabeledContent("Elevated-HR minutes", value: String(localized: "\(String(Int(actMinGoal))) min"))
                }
                Stepper(value: $workdaySleepMin, in: 240...600, step: 15) {
                    LabeledContent("Weekday sleep", value: formatGoalSleep(workdaySleepMin))
                }
                Stepper(value: $weekendSleepMin, in: 240...600, step: 15) {
                    LabeledContent("Weekend sleep", value: formatGoalSleep(weekendSleepMin))
                }
                Text("Progress rings on the dashboard show today's goal vs. actual. Elevated-HR minutes are an estimate, not detected workout duration: they count time at or above half your age-estimated maximum heart rate while you are moving (steps around it, or a recorded workout), so a raised pulse while sitting still doesn't count. Active calories use those same periods, count only energy above resting, and fall back to steps. Record non-walking exercise (cycling, weights, rowing) as a workout so it is counted in full.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Health alerts") {
                notifAuthBanner
                Toggle("High heart rate", isOn: $highHREnabled)
                    .onChange(of: highHREnabled) { _, on in escalateNotifAuth(enabled: on) }
                if highHREnabled {
                    Stepper(value: $highHRBpm, in: 80...200, step: 5) {
                        LabeledContent("Notify above", value: String(localized: "\(String(highHRBpm)) bpm"))
                    }
                }
                Toggle("Low blood oxygen", isOn: $lowSpO2Enabled)
                    .onChange(of: lowSpO2Enabled) { _, on in escalateNotifAuth(enabled: on) }
                if lowSpO2Enabled {
                    Stepper(value: $lowSpO2Percent, in: 80...99) {
                        LabeledContent("Notify below", value: "\(lowSpO2Percent)%")
                    }
                }
                Toggle("Elevated HR while inactive", isOn: $elevatedHREnabled)
                    .onChange(of: elevatedHREnabled) { _, on in escalateNotifAuth(enabled: on) }
                if elevatedHREnabled {
                    Stepper(value: $elevatedHRBpm, in: 80...160, step: 5) {
                        LabeledContent("Sustained above", value: String(localized: "\(String(elevatedHRBpm)) bpm"))
                    }
                    Text("Notifies if heart rate stays above this for 10 minutes while inactive. Sharpens once activity detection lands.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text("Heart rate and blood oxygen alerts are sent only for readings from the last hour and a half. Older readings, such as ones that sync after a long gap, appear in your charts without an alert.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Skin-temp, fever & illness alerts", isOn: $tempFeverEnabled)
                    .onChange(of: tempFeverEnabled) { _, on in escalateNotifAuth(enabled: on) }
                Text("Illness signs alert when two or more of skin temperature, sleeping heart rate, HRV and breathing rate move away from your usual overnight. A cold often shows up this way before a fever does, if it ever does.")
                    .font(.caption).foregroundStyle(.secondary)
                Text(Self.medicalDisclaimer)
                    .font(.caption2).foregroundStyle(.secondary)
                HealthSourcesButton(topic: .illness)
            }
            .task {
            await refreshNotifAuthState()
            // Users who enabled this under a previous explainer never hit the toggle's onChange, so
            // the correction has to reach them on open too.
            if headacheEnabled { presentHeadacheOnboardingIfNeeded() }
        }
            .onChange(of: scenePhase) { _, phase in
                // Coming back from iOS Settings: reflect a freshly-flipped notification switch
                // (enabled or disabled) in the banner without an app relaunch (#136).
                if phase == .active { Task { await refreshNotifAuthState() } }
            }

            Section("Women's health") {
                Toggle("Show cycle calendar", isOn: $womensHealthEnabled)
                Text("Enables period logging, cycle predictions, and a menstrual-flow write to Apple Health. The feature is hidden by default — only turn it on if you want it. Predictions are estimates only and are not a contraception tool or medical advice.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Headache signals") {
                // No `escalateNotifAuth` on this toggle, unlike the four alert toggles above: this
                // feature schedules NO notification, so asking for notification authorization here
                // would burn the one-time system prompt (#133) on something that can never post.
                Toggle("Show headache log", isOn: $headacheEnabled)
                    // The explainer fires on the ENABLE edge only. The ask this feature makes is
                    // entirely front-loaded (log everything, for months, for something that may
                    // never pay off), and release notes never reach someone who flips a setting
                    // weeks after installing.
                    .onChange(of: headacheEnabled) { _, isOn in
                        guard isOn else { return }
                        presentHeadacheOnboardingIfNeeded()
                    }
                Text("Adds a headache log to the dashboard, and an \"overnight signals\" view showing whether last night looked unusual for you. You record when a headache started, when it eased off and how bad it was, and OpenCircuit mirrors each entry into Apple Health; headaches already in Apple Health can be imported. It never predicts headaches.")
                    .font(.caption).foregroundStyle(.secondary)

                // A REAL control, not a status line. It used to be a hardcoded "Off" label with
                // copy saying there was no switch — written when the alert was gated behind proof
                // and could not fire. It can now fire, so a user receiving it needs somewhere to
                // stop it. Without this their only options were disabling the whole feature (which
                // also hides their headache log) or revoking notification permission app-wide
                // (which would silence the fever and reminder alerts too).
                if headacheAlertsAvailable {
                    Toggle("Morning signal", isOn: $headacheAlertsOn)
                    Text("At most once in a morning, when the night stood out from your normal. It tells you what was measured — never that a headache is coming.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    LabeledContent("Morning signal", value: String(localized: "Not yet"))
                    Text("Needs about three weeks of scored nights before it can tell a stand-out night from an ordinary one. It'll switch itself on then, and you can turn it off here.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text(Self.headacheDisclaimer)
                    .font(.caption2).foregroundStyle(.secondary)
            }

            Section("Quiet hours") {
                Toggle("Mute alerts overnight", isOn: $quietEnabled)
                if quietEnabled {
                    DatePicker("From", selection: timeBinding($quietStart),
                               displayedComponents: .hourAndMinute)
                    DatePicker("To", selection: timeBinding($quietEnd),
                               displayedComponents: .hourAndMinute)
                }
                Text("Health alerts are muted during this window. Skin temperature and fever alerts, and the headache Morning signal, are held and arrive once it ends; heart rate and blood oxygen alerts from inside it are not sent later.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            // MARK: Reminders (#84)
            Section("Reminders") {
                if ringChosen {
                    Toggle("Sedentary / move reminder", isOn: $sedentaryEnabled)
                    if sedentaryEnabled {
                        Stepper(value: $sedentaryIntervalMin, in: 30...120, step: 10) {
                            LabeledContent("Remind after", value: String(localized: "\(String(sedentaryIntervalMin)) min inactive"))
                        }
                    }
                    Toggle("Wear reminder", isOn: $wearEnabled)
                }
                Toggle("Bedtime reminder", isOn: $bedtimeEnabled)
                if bedtimeEnabled {
                    Stepper(value: $bedtimeMinutesBefore, in: 15...60, step: 15) {
                        LabeledContent("Warn before bed", value: String(localized: "\(String(bedtimeMinutesBefore)) min"))
                    }
                }
                Text(ProfileDeviceCopy.remindersFooter(activeDevice))
                    .font(.caption).foregroundStyle(.secondary)
            }

            // MARK: Workouts
            Section("Workouts") {
                Toggle("Keep tracking when screen is off", isOn: $indoorKeepAlive)
                Text("For indoor workouts (strength, yoga), keep recording heart rate while your phone is locked. Uses location to stay active, so the blue location indicator shows and battery use is higher — no location is stored. Outdoor workouts always keep tracking via GPS.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Pause during calls", isOn: $pauseOnCall)
                Text("Pauses your workout when a call connects, incoming or outgoing, and asks whether to resume when it ends. Turn it off to keep recording through calls.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            // MARK: Units (#83)
            Section("Units") {
                Picker("Temperature", selection: $tempUnitRaw) {
                    Text("°C").tag(TemperatureUnit.celsius.rawValue)
                    Text("°F").tag(TemperatureUnit.fahrenheit.rawValue)
                }
                Picker("Distance", selection: $distUnitRaw) {
                    Text("km").tag(DistanceUnit.metric.rawValue)
                    Text("mi").tag(DistanceUnit.imperial.rawValue)
                }
                Picker("Body measurements", selection: $bodyUnitRaw) {
                    Text("kg, cm").tag(BodyUnit.metric.rawValue)
                    Text("lb, ft/in").tag(BodyUnit.imperial.rawValue)
                }
                Text("Affects how temperature, distance, and body measurements are shown throughout the app. Values are always stored in metric internally.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Shortcuts") {
                NavigationLink {
                    ShortcutsGuideView()
                } label: {
                    Label("Shortcuts guide", systemImage: "square.stack.3d.up")
                }
                Text("Vibrate your wearable or set its wake alarm from an automation.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            // MARK: Data export (#80)
            Section("Data export") {
                NavigationLink {
                    ExportView()
                } label: {
                    Label("Export health data", systemImage: "square.and.arrow.up")
                }
                Text(ProfileDeviceCopy.exportNote)
                    .font(.caption).foregroundStyle(.secondary)
            }

            // MARK: About / legal (#100 rebrand, #101 privacy)
            Section("About") {
                LabeledContent("App", value: "OpenCircuit")
                LabeledContent("Version", value: appVersion)
                NavigationLink {
                    HealthSourcesView()
                } label: {
                    Label("Sources & methods", systemImage: "book.closed")
                }
                Button {
                    showOnboarding = true
                } label: {
                    Label("How it works", systemImage: "sparkles")
                }
                Link(destination: URL(string: Self.privacyPolicyURL)!) {
                    Label("Privacy Policy", systemImage: "hand.raised")
                }
                Link(destination: URL(string: Self.supportDevelopmentURL)!) {
                    Label("Buy Me a Coffee", systemImage: "cup.and.saucer.fill")
                }
                // The same constant as onboarding's last page (#255), so the two can't drift apart.
                Text(DeviceCopy.disclaimer + String(localized: " Your data stays on your device and is written only to Apple Health — nothing is sent to any server."))
                    .font(.caption).foregroundStyle(.secondary)
            }

        }
        // A lazy Form row can be removed without its own disappearance callback when popped.
        .onDisappear { commitMetricWeight() }
        .navigationTitle("User Profile")
        .sheet(isPresented: $showBirthdayPicker) {
            BirthdayPickerSheet(date: $birthdayDraft) {
                ProfileAge.setBirthDate(birthdayDraft)
                showBirthdayPicker = false
            } onCancel: {
                showBirthdayPicker = false
            }
        }
        .sheet(isPresented: $showHeadacheOnboarding) {
            HeadacheOnboardingView()
        }
        .sheet(isPresented: $showOnboarding) {
            OnboardingView { showOnboarding = false }
        }
    }

    // MARK: Goal helpers

    /// Re-probe Health share status and whether the one-time permission sheet is still
    /// available. A live decline flips the button to the Health-app route on the spot; flipping
    /// the toggles in Health and returning flips it back to Connected.
    private func refreshHealthAuthState() async {
        healthAuthorized = health.isShareAuthorized
        // Recompute the honest partial-grant (#132) + persisted write-failure (#135) surfaces at the
        // same points, since the user can flip a type off in the Health app while away.
        healthShareState = health.shareState
        healthWriteFailureNames = HealthKitWriter.healthWriteFailureNames()
        if healthAuthorized {
            healthUnavailable = false
            healthPromptExhausted = false
        } else if HealthKitWriter.isAvailable {
            // nil = status unknown (entitlement-stripped sideload): keep the Connect button so
            // its tap path can throw and surface the sideload notice, as before.
            healthPromptExhausted = (await health.authorizationPromptAvailable()) == false
        }
    }

    // MARK: Notification-auth banner (#136) + full-auth escalation (#133)

    /// Warns when notifications can't reach the user so the alert / quiet-hours / reminder controls
    /// below don't read as "armed" when they're silently dropped (#136). Shown once at the top of the
    /// "Health alerts" section — it visually covers Quiet hours and Reminders too, which share the
    /// same app-wide authorization. `.authorized`/`.provisional`/`.ephemeral` all still deliver, so
    /// no banner then. Mirrors the "dead button" precedent in the Apple Health section above.
    @ViewBuilder private var notifAuthBanner: some View {
        switch notifStatus {
        case .denied:
            Label {
                Text("Notifications are turned off for OpenCircuit, so no alerts or reminders can be delivered.")
            } icon: {
                Image(systemName: "bell.slash.fill").foregroundStyle(.orange)
            }
            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            } label: {
                Label("Turn On in Settings", systemImage: "arrow.up.forward.app")
            }
        case .notDetermined:
            // Soft hint only — matches the lazy-authorization design (the engine prompts on the
            // first real post, #133). Do NOT eagerly request auth from this screen.
            Text("iOS will ask permission the first time an alert needs to fire.")
                .font(.caption).foregroundStyle(.secondary)
        default:
            EmptyView()
        }
    }

    /// Read (never request) the system notification-authorization status for the banner (#136).
    private func refreshNotifAuthState() async {
        notifStatus = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    /// Opting into a body-vital alert is a foreground consent moment: escalate a provisional (or
    /// not-yet-determined) grant to FULL alert+sound+badge auth so the alert the user JUST enabled
    /// won't deliver silently under a provisional grant the morning-summary/observability paths won
    /// first (#133). No-op when the toggle is turned OFF. The one-time flag guard + the actual
    /// request live in `HealthNotificationCenter.requestFullAuthorizationIfNeeded()` so the engine
    /// and the UI share one policy. Refreshes the banner afterward to reflect the new grant.
    private func escalateNotifAuth(enabled: Bool) {
        guard enabled else { return }
        Task {
            await HealthNotificationCenter().requestFullAuthorizationIfNeeded()
            await refreshNotifAuthState()
        }
    }

    /// Friendly names of metrics not reaching Health: partial-grant denied types (#132) unioned with
    /// persisted per-metric write failures (#135), de-duplicated and sorted. Empty ⇒ fully connected.
    private var healthAttentionNames: [String] {
        var names = Set<String>()
        if case .partial(let denied) = healthShareState {
            names.formUnion(HealthKitWriter.friendlyNames(for: denied))
        }
        names.formUnion(healthWriteFailureNames)
        return names.sorted()
    }

    /// The medical disclaimer paragraph, verbatim, shared by every section that touches a body
    /// signal (Health alerts, and the headache log). Hoisted to ONE constant rather than re-typed
    /// per section so the two can't drift into telling the user different things.
    private static var medicalDisclaimer: String { ProfileDeviceCopy.alertsDisclaimer }

    /// The device whose copy Profile's device lines use (decision 51e): the one in use.
    private var activeDevice: ActiveDeviceChoice { ActiveDeviceChoiceStore.shared.current }

    /// Headache-specific wording. The shared `medicalDisclaimer` above says the reminders "are
    /// based on your wearable's sensor data only" — neither clause is true of a Phase-1 headache log, which is
    /// typed by the user, derives nothing from the ring, and fires no reminder at all. Over-
    /// disclaiming is the safe direction, but a disclaimer that misdescribes the feature is its own
    /// kind of untrue, and this one has to carry the load-bearing sentence: we do not predict.
    private static let headacheDisclaimer =
        String(localized: "Note: OpenCircuit is not a medical device. A headache log is your own record, not a diagnosis, and OpenCircuit does not predict or detect headaches. If you feel unwell, consult a qualified medical professional.")

    private func formatGoalSleep(_ minutes: Int) -> String {
        let h = minutes / 60, m = minutes % 60
        return m > 0 ? String(localized: "\(String(h))h \(String(m))m") : String(localized: "\(String(h))h")
    }

    // MARK: About helpers
    /// Privacy policy (required for HealthKit). GitHub renders the markdown as a reachable page;
    /// swap for a GitHub Pages URL when one is set up (#101).
    private static let privacyPolicyURL = "https://github.com/perezjuanj/OpenCircuit/blob/master/docs/PRIVACY.md"
    /// OpenCircuit is free with no ads or subscription (#support). Same destination as the Profile
    /// tab footer's link (`ContentView.brandFooter`) — keep both in sync if this ever changes.
    private static let supportDevelopmentURL = "https://buymeacoffee.com/standardsoftware"
    private var appVersion: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—"
        return "\(v) (\(b))"
    }

    // MARK: Imperial display over metric storage
    // Storage stays kg/cm (OpenCircuitKit's BMR math expects metric); these bindings present
    // and edit it in lb / ft+in, converting on the way through. The imperial path is used only
    // when `bodyUnit == .imperial` (#151).

    /// Resolved body-measurement entry unit (#151), defaulting to metric if the stored raw is unknown.
    private var bodyUnit: BodyUnit { BodyUnit(rawValue: bodyUnitRaw) ?? .metric }

    private static let lbPerKg = 2.2046226218
    private static let cmPerIn = 2.54

    /// Says so when a newer Apple Health body mass is what the calorie math uses (#284); nil otherwise.
    private var healthWeightNote: String? {
        let r = WeightResolver.resolve(manualKg: weightKg, manualSetAtEpoch: weightSetAtEpoch,
                                       healthKg: healthWeightKg, healthAtEpoch: healthWeightAtEpoch)
        guard r.source == .appleHealth, let date = r.date else { return nil }
        let shown = bodyUnit == .metric
            ? OnScreenFormat.string(format: String(localized: "%.1f kg"), r.kg)
            : String(localized: "\(String(Int((r.kg * Self.lbPerKg).rounded()))) lb")
        return String(localized: "Calories use \(shown) from Apple Health (\(date.formatted(date: .abbreviated, time: .omitted))), newer than this entry.")
    }

    private var formattedMetricWeight: String {
        weightKg.formatted(.number.precision(.fractionLength(1)).locale(locale))
    }

    private func commitMetricWeight() {
        guard let draft = metricWeightDraft else { return }
        metricWeightDraft = nil
        guard draft != formattedMetricWeight,
              let kg = Self.committableMetricWeight(draft, locale: locale), kg != weightKg else { return }
        saveManualWeight(kg)
    }

    static func parseMetricWeight(_ draft: String, locale: Locale) -> Double? {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        var parsed: AnyObject?
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        var range = fullRange
        // NumberFormatter also parses valid prefixes, so require it to consume the whole draft.
        guard (try? formatter.getObjectValue(&parsed, for: text, range: &range)) != nil,
              range == fullRange,
              let kg = (parsed as? NSNumber)?.doubleValue, kg.isFinite else { return nil }
        return kg
    }

    /// What a finished kg draft saves: a whole localized number that is a body weight. Anything else
    /// (0, negative, a stray 1e20) keeps the saved weight, which feeds BMR, calories and Body age;
    /// Health only clamps it to 1 kg.
    static func committableMetricWeight(_ draft: String, locale: Locale) -> Double? {
        guard let kg = parseMetricWeight(draft, locale: locale), plausibleKg.contains(kg) else { return nil }
        return kg
    }

    static let plausibleKg: ClosedRange<Double> = 1 ... 700

    private func saveManualWeight(_ kg: Double) {
        weightKg = kg
        weightSetAtEpoch = Date().timeIntervalSince1970
    }

    /// Seed the local lb editing field from the stored weight. Done on appear (and when the
    /// unit picker switches to imperial) so the text field holds its own state and typing
    /// isn't reset by the shared `weightKg` store — see `weightLbInput` above (#151).
    private func seedWeightInput() {
        weightLbInput = Int((weightKg * Self.lbPerKg).rounded())
    }

    /// Write the local lb field back to `weightKg`, clamping to non-negative.
    private func commitWeight() {
        // Seeding the buffer on appear also lands here; an unchanged value is not an edit, and must
        // not stamp "last set" (#284).
        guard Int((weightKg * Self.lbPerKg).rounded()) != max(weightLbInput, 0) else { return }
        saveManualWeight(Double(max(weightLbInput, 0)) / Self.lbPerKg)
    }

    /// Total height in whole inches (rounded), the basis for the ft/in split.
    private var totalInches: Int { Int((heightCm / Self.cmPerIn).rounded()) }

    /// Seed the local ft/in editing fields from the stored height. Done on appear so the text
    /// fields hold their own state and typing isn't reset by the shared `heightCm` store.
    private func seedHeightInputs() {
        let total = totalInches
        heightFeetInput = total / 12
        heightInchesInput = total % 12
    }

    /// The cm to store for the typed ft/in, or nil when it equals the stored height in whole inches.
    /// Seeding the ft/in buffers on appear also lands in `commitHeight()`; an unchanged value is not
    /// an edit and must not write the key (it would clear the "default height" flag).
    static func heightCmToWrite(feet: Int, inches: Int, currentCm: Double) -> Double? {
        let total = max(feet, 0) * 12 + min(max(inches, 0), 11)
        guard total != Int((currentCm / cmPerIn).rounded()) else { return nil }
        return Double(total) * cmPerIn
    }

    /// Write the local ft/in fields back to `heightCm`, clamping inches to 0...11.
    private func commitHeight() {
        guard let cm = Self.heightCmToWrite(feet: heightFeetInput, inches: heightInchesInput,
                                            currentCm: heightCm) else { return }
        heightCm = cm
    }

    // MARK: Sleep-schedule bindings (minutes-since-midnight <-> Date for DatePicker)

    private var bedTimeBinding: Binding<Date> { timeBinding($bedMinutes) }
    private var wakeTimeBinding: Binding<Date> { timeBinding($wakeMinutes) }

    /// Bridges an `Int` minutes-since-midnight store to a `Date` an `.hourAndMinute`
    /// `DatePicker` can edit (anchored to today; only the time component is used).
    private func timeBinding(_ minutes: Binding<Int>) -> Binding<Date> {
        let cal = Calendar.current
        return Binding(
            get: {
                cal.startOfDay(for: Date())
                    .addingTimeInterval(TimeInterval(minutes.wrappedValue * 60))
            },
            set: { newValue in
                let c = cal.dateComponents([.hour, .minute], from: newValue)
                minutes.wrappedValue = SleepWindow.minutes(hour: c.hour ?? 0, minute: c.minute ?? 0)
            }
        )
    }

    private func runHistoricalHealthCheck() async {
        historicalCheckRunning = true
        historicalCheckError = nil
        defer { historicalCheckRunning = false }
        do {
            if !healthAuthorized {
                try await health.requestAuthorization()
                healthAuthorized = health.isShareAuthorized
            }
            historicalReport = try await historyInspector.inspectHistoricalCoverage()
            if historicalReport?.nightsFound == 0 {
                historicalCheckError = String(localized: "No qualifying overnight Apple Health sleep history was found in the last 30 days, or OpenCircuit does not have Health read permission yet.")
            }
        } catch {
            historicalReport = nil
            historicalCheckError = String(localized: "Couldn't read Apple Health history on this build.")
        }
    }
}

/// Profile's birthday picker (decision 105i): a date wheel limited to ages 13 to 120, saved only on Save.
struct BirthdayPickerSheet: View {
    @Binding var date: Date
    let onSave: () -> Void
    let onCancel: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    DatePicker("Birthday", selection: $date, in: ProfileAge.pickerRange(), displayedComponents: .date)
                        .datePickerStyle(.wheel)
                        .labelsHidden()
                        .frame(maxWidth: .infinity)
                } footer: {
                    Text("Your age goes up on your birthday. It sets your heart rate zones, calorie estimates and Body age.")
                }
            }
            .navigationTitle("Birthday")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: onCancel) }
                ToolbarItem(placement: .confirmationAction) { Button("Save", action: onSave) }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
