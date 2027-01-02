import SwiftUI
import SwiftData
import OpenCircuitKit
import ZeppKit
import UIKit   // UIApplication.openSettingsURLString for the Bluetooth-off / denied deep link (#134)

struct ContentView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isWideSplit) private var isWide
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// The system's minimum list row height, read outside Today's list (which lowers it to 0).
    @Environment(\.defaultMinListRowHeight) private var systemMinRowHeight
    /// Which wearable the app drives (#215, decision 1). The ring's scanner is read only while the
    /// ring is chosen, and the strap's connection only while the strap is, so the inactive driver is
    /// never constructed by this view.
    @State private var deviceChoice = ActiveDeviceChoiceStore.shared
    @State private var showHelioSetup = false
    /// The birthday and sex sheet (decision 105j), from the Today card or a Body age tile missing them.
    @State private var showProfilePrompt = false
    /// Read only so Today redraws (the card) and Body age reloads when the profile changes.
    @AppStorage(ProfileAge.birthDateKey) private var profileBirthDateRaw = ""
    @AppStorage(ProfileDefaultsStatus.sexKey) private var profileSexRaw = ""
    @AppStorage(ProfilePrompt.dismissedKey) private var profilePromptDismissed = false
    @State private var healthAuthorized = false
    /// Set when an explicit Authorize-Health attempt throws — the signature of a build WITHOUT the
    /// HealthKit entitlement (e.g. a free-Apple-ID sideload, which strips it). Drives the "needs the
    /// TestFlight build" note. Never set on a properly-provisioned build, where the request succeeds. (#104)
    @State private var healthUnavailable = false
    /// The one-time iOS Health permission sheet was already used (declined) — a plain
    /// `requestAuthorization` would silently no-op, so the authorize button must route to the
    /// Health app instead. Re-probed at launch, on foreground return, and after a live decline.
    @State private var healthPromptExhausted = false
    /// Tri-state Health share status (#132): distinguishes a full grant from a PARTIAL one (heart
    /// rate granted, another type — SpO₂/temp/sleep — denied), so the card can warn honestly instead
    /// of a blanket "Auto-syncing" that silently drops the denied metrics. Recomputed alongside
    /// `healthAuthorized` (launch / foreground / post-authorize / post-flush).
    @State private var healthShareState: HealthKitWriter.ShareState = .unauthorized
    /// Whether SLEEP specifically is reaching Apple Health (`.sleepAnalysis` share granted). Keyed on
    /// the sleep type rather than the heart-rate proxy `healthAuthorized` uses, because the Sleep
    /// card's edited-night notice makes a claim about what Health holds FOR SLEEP and must not make
    /// it on a partial grant (#132). Refreshed in `refreshHealthShareState`, i.e. at every point
    /// `healthAuthorized` is refreshed (launch / foreground / post-authorize / post-flush). Starts
    /// `false`: absent evidence, the sentence is dropped rather than guessed.
    @State private var mirrorsSleepToHealth = false
    /// Persisted per-metric Health write failures (#135) — a metric whose `save` actually threw
    /// (e.g. a category toggled off in Settings ▸ Health). Surfaced as an amber "hasn't synced" line.
    /// Names, so Recovery HRV's own failure (decision 59e) reads as itself, not as the regular HRV.
    @State private var healthWriteFailureNames: [String] = []
    @Environment(\.openURL) private var openURL
    @State private var lastWrite: String?
    /// Drives the "Bluetooth is off" explainer alert from the connect card's Turn-on-Bluetooth
    /// control (#134). iOS offers no programmatic BT toggle, so we explain + optionally deep-link
    /// to Settings rather than a silent no-op.
    @State private var showBluetoothOffAlert = false
    @State private var showWorkout = false
    /// THE running workout, owned here for the app's whole lifetime and handed to `WorkoutView`.
    ///
    /// ⚠️ It used to be a `@State` of the workout SHEET, which meant the only copy of a live session
    /// was destroyed by any sheet teardown — and the sheet's `.onDisappear` finalized it into Apple
    /// Health on the way out. A tester's ~55-minute evening walk on 2026-08-28 therefore appeared in
    /// Health and Bevel while OpenCircuit showed the "record a new activity" screen (report
    /// 2026-08-29, build 49). Ownership must stay ABOVE the sheet: a presentation may not own a
    /// recording.
    @State private var workoutManager = WorkoutSessionManager()
    /// Bumped whenever a workout ends, so the Activity tab's "Recent Workouts" card re-queries
    /// Apple Health and the just-finished session shows up without a relaunch.
    @State private var workoutHistoryToken = 0
    /// A workout the previous process was running when it died, offered back to the user (save to
    /// Apple Health, or discard). Non-nil presents the recovery alert. See
    /// `WorkoutSessionRecovery` for what the app is allowed to claim about it.
    @State private var recoverableWorkout: RecoveredWorkout?
    /// The one-time "local history was reset" notice (#243), non-nil while it is waiting to be seen.
    /// Its flag is cleared only when the user dismisses it; see `HistoryResetNotice`.
    @State private var historyResetNotice: HistoryResetNotice?
    /// The strap's workout (#227): the app's one recorder, outliving every sheet as `workoutManager` does.
    /// Built once, on first use (review-238 N2), idle and inert unless a strap workout starts.
    private var strapWorkouts: StrapWorkoutRecorder { .shared }
    @State private var showStrapWorkout = false
    /// A workout Live Activity link that arrived while the onboarding cover was up (#258), replayed
    /// once the cover has closed and any "Interrupted workout" alert has been answered.
    @State private var pendingWorkoutLink: WorkoutLinkTarget?
    @State private var showCalibration = false
    @StateObject private var calibration = CalibrationSessionManager()
    /// Raw-capture export state for the activity-channel probe (debug / RE — issue #93).
    @State private var probeExportURL: URL?
    @State private var showProbeShareSheet = false
    /// Women's health feature gate (#78). Matches the key in UserProfileSettingsView.
    @AppStorage("userProfile.womensHealthEnabled") private var womensHealthEnabled = false
    /// Headache-log feature gate. Same key as the Profile toggle, but read through
    /// `HeadacheDefaults.enabled` rather than a second copy of the raw string — the drift hazard the
    /// duplicated `userProfile.womensHealthEnabled` literal above already demonstrates.
    @AppStorage(HeadacheDefaults.enabled) private var headacheEnabled = false
    /// A headache just banked by the `opencircuit://headache/log` deep link (the Control Centre /
    /// Lock Screen control). Non-nil presents the log sheet on that entry so the user can correct
    /// it. See `handleQuickLogLink`.
    @State private var quickLogged: QuickLoggedHeadache?

    /// Persisted user ordering of the reorderable dashboard sections (long-press-drag QoL). Stored
    /// as a comma-joined list of `DashboardSection.rawValue`; unknown/duplicate entries are ignored
    /// and any newly-added sections are appended in canonical order, so a saved order survives app
    /// updates. See `sectionOrder` / `moveSection`.
    @AppStorage(TodayLayout.Keys.sectionOrder) private var sectionOrderRaw = ""
    /// The rest of the Edit Today layout (#394, decision 94): hidden cards, tile order, hidden tiles.
    /// Display-only: nothing but Today's rendering reads them. See `todayLayout`.
    @AppStorage(TodayLayout.Keys.hiddenSections) private var hiddenSectionsRaw = ""
    @AppStorage(TodayLayout.Keys.tileOrder) private var tileOrderRaw = ""
    @AppStorage(TodayLayout.Keys.hiddenTiles) private var hiddenTilesRaw = ""
    /// The Edit Today sheet.
    @State private var showEditToday = false
    /// The share-card sheet (#464): today's three scores as an image.
    @State private var showShareCard = false
    /// The device pill's popover: the full connection card (see `TodayDevicePill.swift`).
    @State private var showDeviceDetails = false
    // Release builds hide the ring RE surfaces until unlocked from the Profile footer (DeveloperTools).
    @AppStorage(DeveloperTools.unlockedKey) private var developerToolsUnlocked = false
    /// First-run onboarding gate (#103): false until the user finishes/skips the welcome flow, then
    /// it never auto-shows again. Re-openable from the profile screen's About section.
    @AppStorage(OnboardingView.completedKey) private var onboardingCompleted = false
    /// Live-observes the ring alarm config so the Sleep tab card updates immediately after edits.
    @AppStorage(RingAlarmController.Key.alarm) private var storedRingAlarmData = Data()
    /// Typed navigation-stack path for the Today tab. Reorderable cards push by appending a `Route`
    /// instead of wrapping in a `NavigationLink`, so the enclosing `List` doesn't draw its own row
    /// chevron on top of each card's custom one.
    @State private var path: [Route] = []

    /// The five-tab bottom navigation selection (#ui-overhaul).
    enum Tab: Hashable { case today, sleep, activity, trends, profile }
    @State private var selectedTab: Tab = .today

    /// Shared two-week trends cache, loaded once and reused by the Today hero, the Sleep tab
    /// (sleep graphs), the Activity tab (activity graphs), and the Trends tab (all-day vitals) —
    /// so the same metric can never disagree between tabs. Reloaded on launch, foreground return,
    /// and after a sync finishes. See `loadTrends()`.
    @State private var trends = TrendsData()
    /// When `trends` was last (re)loaded — the debounce input for `TrendsRefreshPolicy`.
    @State private var trendsLoadedAt: Date?
    /// True once a trends load has LANDED (`trendsLoadedAt` is stamped before the await, so it
    /// can't say that) — the Today header and tiles show a loading state until then (#216).
    @State private var trendsHaveLoaded = false
    /// The Helio Strap's newest stored stress and today's readings, for the Stress tile (#239, steer 3).
    /// nil when there is no strap reading in the last 24 h (always, ring-only).
    @State private var strapStress: StrapStressTile?
    /// The Helio Strap's newest stored PAI, for its Your Numbers tile (decisions 45, 49). nil when there
    /// is no strap PAI reading in the last 48 h (always, ring-only).
    @State private var strapPAI: StrapPAIReading?
    /// Body age (#426): loaded with the trends, on the same triggers.
    @State private var bodyAge: BodyAgeSummary?
    /// The PAI tile's explanation sheet (decision 49).
    @State private var showPAIInfo = false
    /// Rolling buffer of recent live readings feeding the liveline live chart during an on-demand
    /// measurement (HR or SpO₂). Accumulated from `session.liveHR`/`liveSpO2` onChange, reset when
    /// monitoring stops. Display units: bpm for HR, whole-percent for SpO₂.
    @State private var liveBuffer = LiveBuffer()
    /// Low / high of every reading in the current on-demand measurement (the buffer is trimmed to
    /// the chart's window, this isn't). Reset with the buffer.
    @State private var liveRange = LiveSessionRange()
    /// What Today's scores card last showed (decision 93), so the Recovery detail shows the card's
    /// own number rather than computing another one.
    @State private var todayScores: TodayScores?
    /// Today's Vitals Status report, computed ONCE by `TodayVitalsRunner` whatever the layout or scroll
    /// position (decision 95a). Recovery's third factor; the card only displays it.
    @State private var todayVitals = TodayVitals.pending
    /// Whether that report flagged possible fever signs, so the synthesis line only pairs skin
    /// temperature with resting HR when the Vitals Status card does.
    private var vitalsFeverSuspected: Bool { todayVitals.report?.feverSuspected == true }

    // Display units (#83) — SI is stored; only the display layer converts. Shared keys with settings.
    @AppStorage("units.temperature") private var tempUnitRaw = TemperatureUnit.localeDefault.rawValue
    @AppStorage("units.distance") private var distUnitRaw = DistanceUnit.localeDefault.rawValue

    /// Freshness timestamps mirrored from the UserDefaults-backed observability store (#44).
    /// Held in @State because UserDefaults writes (from the background task / a flush) don't
    /// publish to SwiftUI — we re-read them on the lifecycle hooks below.
    @State private var lastSyncAt: Date?
    @State private var lastHealthWriteAt: Date?
    private let observability = ObservabilityStore()

    /// Armed when a foreground activation wants a one-shot history sync, fired once the
    /// link is `ready`. A user "Scan & connect" never sets this, so the auto-refresh can't
    /// fire on top of a manual connect.
    @State private var pendingAutoSync = false
    /// Live heart rate when the app opens (decision 81): one foreground activation's memory.
    @State private var autoLiveHR = AutoLiveHeartRateCoordinator()
    /// Tracks whether the ring was at 100 % (charged) in the current connection so the
    /// charging-complete notification fires exactly once per charge cycle. (#86)
    @State private var batteryWasFull = false
    /// Last time the foreground auto-refresh ran a sync; debounces repeated foregrounds.
    @State private var lastForegroundSync: Date?
    /// Minimum spacing between foreground/reconnect auto-syncs — one bounded refresh, never a loop,
    /// conservative about battery/contention. One constant shared with the strap's activation sync
    /// (`ForegroundAutoSync.interval`, 300 s; the why is there).
    private static let autoSyncInterval: TimeInterval = ForegroundAutoSync.interval

    private let health = HealthKitWriter()

    private var ringActive: Bool { deviceChoice.isRing }
    /// Touch ONLY behind `ringActive`.
    private var scanner: RingScanner { RingScanner.shared }
    /// Touch ONLY behind `!ringActive`.
    private var helio: HelioConnection { HelioConnection.shared }
    /// The ring's session; nil while the Helio Strap is the chosen device, so every ring-only
    /// surface keyed on it stays hidden.
    private var session: RingSession? { ringActive ? scanner.session : nil }
    private var helioSession: HelioSession? { ringActive ? nil : helio.session }
    /// The strap's Measure (decision 30); nil with the ring chosen.
    private var strapLive: StrapLiveHeartRate? { helioSession.map { StrapLiveHeartRate(session: $0) } }
    /// The chosen device's reach for live heart rate on open (decision 81); nil while it has no session.
    private var autoLiveDriver: (any AutoLiveHeartRateDriver)? {
        if ringActive { return session.map { RingAutoLiveDriver(session: $0, foregroundSyncPending: pendingAutoSync) } }
        return helioSession.map { StrapAutoLiveDriver(session: $0) }
    }
    /// What a metric detail's Measure card needs (#245, decision 47): the live devices, plus THIS
    /// view's live buffer and session range. Handing the detail the same two values is what keeps
    /// one live feed — the number under the chart and the number on Today cannot disagree.
    private var measureSource: VitalMeasureSource {
        VitalMeasureSource(session: session, strapLive: strapLive, buffer: liveBuffer, range: liveRange)
    }
    private var connected: Bool {
        guard ringActive else { return false }
        if case .connected = scanner.state { return true } else { return false }
    }

    var body: some View {
        // Five-tab bottom navigation. Each tab wraps its own NavigationStack; the app-level lifecycle
        // (launch tasks, foreground refresh, Health flush, alerts, battery, onboarding) is attached to
        // the TabView below so it runs regardless of which tab is active — exactly once, not per tab.
        TabView(selection: $selectedTab) {
            todayTab
                .tabItem { Label("Today", systemImage: "house.fill") }
                .tag(Tab.today)
            sleepTab
                .tabItem { Label("Sleep", systemImage: "bed.double.fill") }
                .tag(Tab.sleep)
            activityTab
                .tabItem { Label("Activity", systemImage: "figure.run") }
                .tag(Tab.activity)
            trendsTab
                .tabItem { Label("Trends", systemImage: "chart.xyaxis.line") }
                .tag(Tab.trends)
            profileTab
                .tabItem { Label("Profile", systemImage: "person.crop.circle") }
                .tag(Tab.profile)
        }
        .adaptiveTabBar()
        .tint(Theme.accent)
#if DEBUG && targetEnvironment(simulator)
        .modifier(DemoScreenModifier())   // screenshot harness (#216); inert without -OCDemoData
        .onAppear {
            // `-OCDemoTab today|sleep|activity|trends|profile`: open on that tab, so a screenshot
            // matrix (iPhone Duo poses) needs no UI automation. Simulator + DEBUG only.
            guard DemoData.isRequested, let raw = UserDefaults.standard.string(forKey: "OCDemoTab") else { return }
            let tabs: [String: Tab] = ["today": .today, "sleep": .sleep, "activity": .activity,
                                       "trends": .trends, "profile": .profile]
            if let tab = tabs[raw] { selectedTab = tab }
        }
        .task {
            // `-OCDemoRotate landscape|portrait[,…]`: a few seconds after launch, rotate the scene the
            // way turning the phone does (each step 4 s after the last, e.g. `landscape,portrait`), so
            // a layout that only breaks on rotation can be screenshotted. Simulator + DEBUG only.
            guard DemoData.isRequested, let raw = UserDefaults.standard.string(forKey: "OCDemoRotate"),
                  let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first
            else { return }
            try? await Task.sleep(for: .seconds(6))
            for (i, step) in raw.split(separator: ",").enumerated() {
                if i > 0 { try? await Task.sleep(for: .seconds(4)) }
                let mask: UIInterfaceOrientationMask = step == "portrait" ? .portrait : .landscapeRight
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask))
            }
        }
#endif
            // Shared trends cache: load once, then refresh on foreground return and after each sync.
            // Every hook goes through `TrendsRefreshPolicy` — at a cold launch `.task` and
            // `scenePhase == .active` both fire within a frame or two of each other, and one load
            // reads ~25 k rows (🟢 measured). A finished sync is never debounced; see the policy.
            .task { await loadTrends(.appeared) }
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return }
                Task { await loadTrends(.foregrounded) }
                // Also covers a process launched in the background that the user then opens (#243).
                surfaceHistoryResetNotice()
            }
            .onChange(of: session?.syncing) { _, syncing in
                if syncing == false { Task { await loadTrends(.syncFinished) } }
            }
            // The Helio Strap (#215): one modifier, so this chain stays within the type-checker's reach.
            .modifier(HelioDashboardHooks(
                syncing: helioSession?.syncing, choice: deviceChoice.current, showSetup: $showHelioSetup,
                // The strap's live heart rate feeds the same liveline card as the ring's (decision 30).
                liveHRAt: helioSession?.liveHRAt, liveRunning: helioSession?.liveHeartRateRunning,
                onLiveReading: {
                    if let hr = strapLive?.liveHR { appendLive(Double(hr)) }
                },
                onLiveRunningChanged: { resetLive() },
                // Its connection already wrote the store and flushed Apple Health; refresh the dashboard
                // and run the post-sync passes the ring's `session.syncing` hook runs (review-224b F-1).
                syncEnd: HelioSyncEndActions(
                    reloadTrends: { Task { await loadTrends(.syncFinished) } },
                    refreshObservability: { refreshObservability() },
                    // Review-236 S1: a sync that ended in the background already had its pass from
                    // the connection's sync-end hook; one pass per sync (`StrapSyncAlertPass`).
                    evaluateHealthAlerts: {
                        if let strap = helioSession, !StrapSyncAlertPass.claim(strap) { return }
                        evaluateHealthAlerts()
                    },
                    // With the strap chosen only the bedtime reminder can fire (`ringReminders`).
                    evaluateReminders: { evaluateReminders(includeSedentary: false) }),
                // A switch made from Profile ▸ Device: hand the store to the newly chosen driver.
                onChoiceChanged: { choice in
                    // Switched to the ring mid-workout: the strap's link is already closed (its stream
                    // stopped with `04 00`), so the strap workout ends here and keeps what it recorded.
                    if choice != .helioStrap, strapWorkouts.isRecording { Task { await strapWorkouts.end() } }
                    if choice == .helioStrap { helio.setLocalStore(LocalStore(modelContext)) }
                    else { scanner.setLocalStore(LocalStore(modelContext)) }
                    Task { await loadTrends(.syncFinished) }
                }))
            // The strap's workout (#227): its sheet, the interrupted-workout offer, the landing pass.
            // …and "Start Workout" from Shortcuts / Siri / the Action button (WorkoutShortcutIntent.swift).
            .modifier(workoutHooks)
            // Feed / reset the liveline live-vitals buffer as on-demand readings arrive.
            .onChange(of: session?.liveHR) { _, hr in
                if session?.monitoring == true, session?.liveMode == .hr, let hr { appendLive(Double(hr)) }
            }
            .onChange(of: session?.liveSpO2) { _, s in
                // liveSpO2 is already a whole percent (0x15 byte[14]), so no ×100 scaling.
                if session?.monitoring == true, session?.liveMode == .spo2, let s { appendLive(Double(s)) }
            }
            .onChange(of: session?.monitoring) { _, m in if m != true { resetLive() } }
            // Also clear on a live-mode switch (HR↔SpO₂ mid-measure keeps `monitoring` true), so the
            // new metric's chart doesn't plot leftover points from the previous mode.
            .onChange(of: session?.liveMode) { _, _ in resetLive() }
            .onAppear {
                // Wire persistence into the scanner/session so the (currently gated)
                // epoch-sync decoder can persist Layer-A records once enabled. #24
                if ringActive {
                    scanner.setLocalStore(LocalStore(modelContext))
                } else {
                    helio.setLocalStore(LocalStore(modelContext))
                }
#if DEBUG && targetEnvironment(simulator)
                // Screenshot fixtures (#216): simulator only, and a no-op unless launched with
                // `-OCDemoData YES` on a store with no rows of any seeded type.
                DemoData.seedIfRequested(modelContext)
#endif
            }
            // First-run onboarding (#103): full-screen on first launch only, until completed/skipped.
            .fullScreenCover(isPresented: Binding(
                get: { !onboardingCompleted },
                set: { _ in }),   // only onDone finishes: a forced dismissal never marks it seen (F2)
                onDismiss: {
                    // Onboarding's permissions step may have just granted Health: show it on Today.
                    healthAuthorized = health.isShareAuthorized
                    if healthAuthorized { observability.markHealthEverAuthorized() }
                    refreshHealthShareState()
                    resolveOrphanedWorkoutSnapshot()   // the orphan check waited for it (F2)
                    replayPendingWorkoutLink()         // then the link it held (#258)
                    surfaceHistoryResetNotice()        // and the reset notice (#243)
                }) {
                OnboardingView { onboardingCompleted = true }
            }
            .modifier(DayKeyZoneChangeObserver { Task { await loadTrends(.storeRekeyed) } })   // decision 114b/114j(1)/114k(4)
            .task {
                // Register the headache-feature defaults once per launch, so a raw
                // `UserDefaults.bool(forKey:)`/`integer(forKey:)` read outside an `@AppStorage`
                // wrapper (the Diagnostics export, and Phase 2's gate bookkeeping) sees the
                // documented default rather than a spurious `false`/`0`. `HealthAlertDefaults` and
                // `ReminderDefaults` self-register from inside their own accessors
                // (`HealthAlertDefaults.thresholds`, `evaluateReminders`); the headache keys have no
                // such accessor yet, so the launch path owns it.
                HeadacheDefaults.register()
                // T6 — ORPHANED workout-in-progress flag (crash mid-workout): if the app was KILLED
                // during a workout, `stop()`/`endSportSession()` never ran, so the DURABLE flag is
                // still set on this fresh process with NO live workout to resume (full session resume
                // is out of scope for this pass — follow-up). Left set, it would suppress the morning
                // whole-night backlog drain FOREVER and age a night out of the ring's buffer (#119
                // lane). So at launch: detect it (flag set + no live hold), CLEAR it, and re-arm the
                // deferred drain. `session?.workoutHolding != true` is defensive — a genuine same-
                // process workout sets the flag AFTER this `.task` runs and holds the ring, so it can
                // never be cleared here; only a crash orphan reaches this branch.
                if WorkoutSessionManager.isWorkoutInProgressPersisted, session?.workoutHolding != true {
                    ringLog.notice("workout: orphaned in-progress flag at launch — clearing and re-arming the deferred drain (T6)")
                    WorkoutSessionManager.clearWorkoutInProgressFlag()
                    pendingAutoSync = true
                    maybeAutoSyncOnReady()   // fires now if the link is already ready; else onChange(ready) will
                }
                // OFFER A CRASH-ORPHANED WORKOUT BACK rather than deleting the last evidence of it.
                // Until now the branch above (plus `endOrphanedActivitiesAtLaunch`) was the app's
                // entire response to a crash mid-workout: clear a boolean, end the Live Activity,
                // and lose the session in silence. The snapshot a running session persists is what
                // makes recovery possible; `WorkoutSessionRecovery.decide` owns what may be claimed
                // from it — notably that the workout ended when the app last SAW it, never at "now".
                //
                // Deliberately OUTSIDE the in-progress-flag branch: that flag is cleared the first
                // time a launch sees it, so a user who answers "Not now" would never be asked again
                // and the workout would be stranded. Keyed on the snapshot instead, which survives
                // until it is explicitly resolved.
                resolveOrphanedWorkoutSnapshot()
                // Tell the user if the last-resort store wipe ran (#243). Held back by its alert
                // while the interrupted-workout offer above is up, then shown.
                surfaceHistoryResetNotice()
                // Reflect any prior Health authorization so the UI shows the mirrored state,
                // and backfill anything the background refresh persisted while we were away.
                // Runs in `.task` (after first frame), never `.onAppear` — a synchronous store
                // read there once blocked the launch render into a black screen. #14
                healthAuthorized = health.isShareAuthorized
                if healthAuthorized { observability.markHealthEverAuthorized() }
                refreshHealthShareState()   // partial-grant (#132) + persisted write failures (#135)
                refreshObservability()
                // Decision 114b: day keys follow the phone's time zone. BEFORE the sentinel repair below,
                // in this same task, so the two can't interleave: the reconcile is synchronous on the main
                // actor, and the repair then subtracts each sentinel minute from the day
                // `startOfDay(row.start)` names in the zone in force now, which is exactly the row the
                // reconcile filed that minute under. The other way round, a sentinel minute on a row keyed
                // in the old zone would be deleted without being subtracted, and the reconcile would then
                // find more steps in the rows than in the samples and could only move them.
                // 114j(1): a reconcile that changed anything reloads the trends behind the Today tiles,
                // which may have been read before it saved. `.storeRekeyed` passes the debounce without
                // announcing a finished sync to open day charts (114k(4)).
                if LocalStore(modelContext).reconcileDayKeysIfZoneChanged() == .reconciled(changed: true) {
                    Task { await loadTrends(.storeRekeyed) }
                }
                // One-time repair: the strap's `ff` "no reading" step minutes used to be stored
                // and mirrored as 255 real steps (see StrapStepSentinelRepair). Runs BEFORE the
                // flush below, so a sentinel row still pending its mirror is removed rather than
                // written to Apple Health; its Health deletes keep retrying here until they land.
                await StrapStepSentinelRepair(store: LocalStore(modelContext),
                                              health: StrapStepSentinelHealthStore()).run()
                if healthAuthorized {
                    // #129: an already-authorized user who UPGRADED to a build that ADDED a writable
                    // type (e.g. skin temp's switch to `.bodyTemperature`) is never re-prompted — every
                    // `requestAuthorization` call site is gated on `!healthAuthorized` — so the new type
                    // stays `.notDetermined`: its writes silently fail AND it never appears in Health's
                    // Data Access screen to toggle on manually. Reconcile it here before the flush.
                    await reconcileNewlyAuthorizableShareTypes()
                    flushHealth()
                } else {
                    // Declined-before detection: the one-time sheet may be used up, in which
                    // case the authorize button must deep-link to Health instead of no-opping.
                    healthPromptExhausted = (await health.authorizationPromptAvailable()) == false
                }
#if DEBUG
                // #152: the BP estimate is served by the localhost desktop estimator (127.0.0.1:8765),
                // so only poll it in DEBUG — a Release build makes no loopback request on launch.
                await calibration.refreshLatestEstimateIfNeeded(minInterval: 0)
#endif
            }
            // Foreground auto-refresh: reconnect to the last-known ring and pull fresh data
            // when the app becomes active, so opening it after a while shows updated vitals
            // without a manual Scan/Sync.
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    // Decision 113a: the scene coming to the front in the lie-in with a ring chosen is
                    // wake evidence (`.active` only on an unlocked phone with the app on screen, never a
                    // background launch). Stamped before the foreground sync is asked, so the open's own
                    // drain sees the floor released; once per morning, so a flap adds nothing.
                    if ringActive { RingPointerQuiet().noteMorningOpen() }
                    handleForegroundActivation()
                    // Decision 81: after the foreground sync was asked for, never before it.
                    autoLiveHR.sceneChanged(to: phase, choice: deviceChoice.current, driver: autoLiveDriver)
                    refreshObservability()        // pick up anything a background run wrote
                    evaluateForegroundAlerts()    // live battery + Health-auth check (#44)
#if DEBUG
                    // #152: dev-only localhost BP-estimate poll; never runs in Release.
                    Task { await calibration.refreshLatestEstimateIfNeeded() }
#endif
                } else if phase == .background {
                    autoLiveHR.sceneChanged(to: phase, choice: deviceChoice.current, driver: autoLiveDriver)   // decision 81d
                    // Don't leave a user-initiated foreground scan/picker running once we leave the
                    // foreground — a nil-filtered scan yields nothing in the background and just keeps
                    // the radio engaged. Preserves the active ring (cancelScan, not stop).
                    if ringActive, case .scanning = scanner.state { scanner.cancelScan() }
                }
            }
            // Decision 81: live heart rate on open starts, or keeps waiting, as the link, the sync and the
            // stream's owner change. Observes only; it never starts or delays a sync.
            .modifier(AutoLiveHeartRateObserver(facts: autoLiveDriver?.facts) {
                autoLiveHR.evaluate(choice: deviceChoice.current, driver: autoLiveDriver)
            })
            // Fire the armed one-shot sync the moment the (re)connected link is ready.
            .onChange(of: session?.ready) { _, ready in
                if ready == true { maybeAutoSyncOnReady() }
            }
            // Seamless Apple Health mirroring: whenever a history sync finishes or live
            // monitoring stops (both persist fresh samples to the store), push whatever's
            // pending to Health. Each metric is watermark-gated, so this never double-writes
            // and is a no-op until the user has authorized Health.
            // Only the activity-log row is limited to a finished sync (`SyncConclusionRule`). The
            // optional projection also flips to `false` when a FRESH session is installed where none
            // was (nil → false, on every background wake), and that used to record a failed "session
            // replaced — no drain ran" row per healthy connect. #188's genuine mid-sync swap still
            // records: it is observed as true → false with empty drain traces.
            // The Health flush, alerts and reminders keep running on a fresh session too: its flush
            // is what writes a night the previous session saved but never got into Health.
            .onChange(of: session?.syncing) { previousSyncing, syncing in
                if syncing == false {
                    if SyncConclusionRule.concluded(previous: previousSyncing, current: syncing) {
                        recordForegroundSync()
                    }
                    flushHealth()
                    evaluateHealthAlerts()   // #73/#85: a fresh sync may cross a threshold
                    // #145: evaluate the sedentary reminder only now, against the freshly-synced
                    // `lastActivityAt` — so it can't fire on stale pre-sync data right after a walk.
                    // This runs whenever syncing flips to false (even if no new frames), so a
                    // genuinely-inactive user still gets the nudge.
                    evaluateReminders(includeSedentary: true)
                }
            }
            .onChange(of: session?.monitoring) { _, monitoring in
                if monitoring == false { flushHealth() }
            }
            // T6 — RESCHEDULE, NOT DROP: a workout hold just released (endSportSession/endWorkoutHR
            // flip `workoutHolding` false), so re-arm and run the whole-night backlog drain that T6
            // suppressed during the workout. Without this the deferred morning night would never
            // drain until the next foreground/reconnect and could age out of the ring's buffer
            // (#119 lane). `maybeAutoSyncOnReady` re-checks all its own gates (ready/monitoring/
            // syncing/throttle), so this is a no-op when nothing is due. WorkoutSessionManager
            // clears the durable flag BEFORE `endSportSession()` flips this, so the guard passes.
            .onChange(of: session?.workoutHolding) { _, holding in
                if holding == false {
                    pendingAutoSync = true
                    maybeAutoSyncOnReady()
                }
            }
            .sheet(isPresented: $showCalibration, onDismiss: {
                Task { await calibration.refreshLatestEstimateIfNeeded(minInterval: 2) }
            }) {
                CalibrationSessionView(manager: calibration, session: session)
            }
            // Probe/raw-capture share sheet — hoisted to the TabView so it presents regardless of which
            // tab triggered it (the DEBUG "Share raw history capture" button lives in the Today sync
            // card, while the activity probe now lives in Background Activity and uses that screen's own sheet).
            .sheet(isPresented: $showProbeShareSheet) {
                if let url = probeExportURL { ShareActivityView(url: url) }
            }
            // Deep links, hoisted to the TabView so they land whichever tab is showing. Three hosts
            // share the app's single registered scheme: `opencircuit://workout/active` (the workout
            // Live Activity's tap target), `opencircuit://today[/sleep|/recovery|/strain|/sources]`
            // (the Today scores widgets, #398) and `opencircuit://headache/log?when=…` (the Control
            // Centre / Lock Screen control). Workout is checked first, then the scores link, and the
            // headache handler is the fall-through. Each parser is strict and returns nil/false for
            // anything that isn't its own link, so none can swallow another's.
            .onOpenURL { url in
                if WorkoutQuickLink.isActiveSession(url) {
                    handleActiveWorkoutLink()
                } else if let route = ScoresQuickLink.parse(url) {
                    handleScoresLink(route)
                } else {
                    handleQuickLogLink(url)
                }
            }
            // Crash-orphan recovery: a workout the previous process was running when it died.
            .alert("Interrupted Workout", isPresented: Binding(
                get: { recoverableWorkout != nil },
                set: { if !$0 { recoverableWorkout = nil } })
            ) {
                Button("Save to Health") { saveRecoverableWorkout() }
                Button("Discard", role: .destructive) { discardRecoverableWorkout() }
                Button("Not Now", role: .cancel) { recoverableWorkout = nil }
            } message: {
                if let recoverableWorkout { Text(recoveryMessage(recoverableWorkout)) }
            }
            // A link held under the onboarding cover waits for the recovery alert's answer (#258).
            .onChange(of: workoutRecoveryAlertShowing) { _, showing in
                guard !showing, pendingWorkoutLink != nil else { return }
                // Let the alert finish dismissing first: a sheet asked for in the same turn can be dropped.
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(400))
                    replayPendingWorkoutLink()
                }
            }
            // The one-time "local history was reset" notice (#243). SwiftUI will not present it over
            // the alert above or a sheet, so it waits for those to close.
            .modifier(HistoryResetNoticeAlert(
                notice: $historyResetNotice,
                heldBack: recoverableWorkout != nil || showWorkout || showStrapWorkout || quickLogged != nil))
            // The correction sheet for a JUST-BANKED quick log. The row is already stored by the
            // time this appears (see `handleQuickLogLink`), so dismissing without saving still
            // leaves the label captured — that is the point of the whole path.
            .sheet(item: $quickLogged, onDismiss: {
                // Mirror it into Apple Health once the user has finished correcting it, rather than
                // on arrival: an immediate write would be superseded by any edit and cost a
                // delete-then-rewrite through their Health store for nothing.
                flushHealth()
            }) { logged in
                quickLogCorrectionSheet(onset: logged.onset)
            }
            // Battery: TTE + charging-complete notification (#86).
            // Edit Today (decision 94): a gated card's hidden flag lives only while its feature is on.
            .onAppear { dropHiddenFlagsForFeaturesOff() }
            .onChange(of: todayGates) { _, _ in dropHiddenFlagsForFeaturesOff() }
            .onChange(of: session?.batteryPercent) { _, pct in
                guard let pct else { return }
                let charging = session?.inferredCharging ?? false
                if BatteryTTE.justReachedFull(percent: pct, inferredCharging: charging,
                                              wasFull: batteryWasFull) {
                    batteryWasFull = true
                    let store = LocalStore(modelContext)
                    Task { await HealthNotificationCenter().postChargingComplete(store: store) }
                }
                if pct < 100 { batteryWasFull = false }
            }
    }

    // MARK: - Tabs (five-tab bottom navigation)

    /// TODAY — the glanceable "now": the date, the pinned scores card (Sleep · Recovery · Strain),
    /// connection, the live-measure strip, then the reorderable tiles / vitals / calories / goals /
    /// cycle / sync cards. Middle sections stay
    /// long-press-draggable (the reorder QoL), so this tab keeps a `List`.
    private var todayTab: some View {
        Group {
            if isWide {
                // Wide: the list stays at phone width on the left; whatever a tap appends to `path`
                // (a tile's chart, the timeline, cycle, headache…) opens on the right. Until a
                // choice is made the right column shows today's timeline, so it is never blank.
                NavigationSplitView(columnVisibility: .constant(.doubleColumn)) {
                    todayList
                        .navigationTitle("Today")
                        .toolbar { editTodayButton }
                        .navigationSplitViewColumnWidth(min: 340, ideal: 390, max: 440)
                } detail: {
                    NavigationStack {
                        destination(for: path.last ?? .timeline)
                            .id(path.last)
                    }
                }
                .navigationSplitViewStyle(.balanced)
                // Only the newest selection is shown, so don't let the history grow while wide.
                .onChange(of: path) { _, new in
                    if new.count > 1, let last = new.last { path = [last] }
                }
            } else {
                NavigationStack(path: $path) {
                    todayList
                        .navigationTitle("Today")
                        .toolbar { editTodayButton }
                        .navigationDestination(for: Route.self) { route in destination(for: route) }
                }
            }
        }
        // Today's one Vitals Status computation, behind the whole tab and outside the lazy list, so the
        // verdict exists whether its card is shown, hidden, below the fold or moved (decision 95a).
        .background { TodayVitalsRunner(onChange: { todayVitals = $0 }) }
        // The wearable battery widget's snapshot (#465, decision 117b): both devices' levels, and a device saved or
        // forgotten. Here and not on `body`'s chain, which is already at the type-checker's limit.
        .background { Color.clear.batteryWidgetFeed(ring: session, strap: helioSession, choice: deviceChoice.current) }
        // What PAI is, from the strap's PAI tile (decision 49): a sheet, as there is nothing to chart.
        .sheet(isPresented: $showPAIInfo) { StrapPAIInfoSheet() }
        .sheet(isPresented: $showProfilePrompt) {
            ProfilePromptSheet(onDone: { showProfilePrompt = false })
                .presentationDetents([.large])
        }
        .onChange(of: profileBirthDateRaw) { _, _ in reloadBodyAge() }
        .onChange(of: profileSexRaw) { _, _ in reloadBodyAge() }
        .sheet(isPresented: $showEditToday) {
            EditTodaySheet(layout: todayLayout, gates: todayGates, tiles: todayTileAvailability,
                           onFinish: saveTodayLayout)
        }
        .sheet(isPresented: $showShareCard) {
            if let todayScores { ShareCardSheet(scores: todayScores) }
        }
    }

    /// The share button waits for settled scores: a still-loading dial has no reason to draw yet.
    private var shareCardReady: Bool { todayScores.map(ShareCardContent.isReady) ?? false }

    /// Today's trailing items: the device pill (link + battery; a tap opens the full connection card)
    /// and the Edit button (decision 94), which opens the Edit Today sheet.
    @ToolbarContentBuilder
    private var editTodayButton: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button { showDeviceDetails = true } label: { TodayDevicePill(summary: deviceSummary) }
                .popover(isPresented: $showDeviceDetails, arrowEdge: .top) {
                    ViewThatFits(in: .vertical) {
                        deviceDetailsBody
                        ScrollView { deviceDetailsBody }
                    }
                    .frame(width: 340)
                    .presentationCompactAdaptation(.popover)
                }
                #if DEBUG
                .task {   // screenshot hook: `-OCDemoDevicePopover YES` opens the popover
                    guard UserDefaults.standard.bool(forKey: "OCDemoDevicePopover") else { return }
                    try? await Task.sleep(for: .seconds(3))
                    showDeviceDetails = true
                }
                #endif
        }
        // Its own glass capsule, not one shared with Edit.
        if #available(iOS 26.0, *) {
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button { showShareCard = true } label: { KeylineGlyph(.share, size: 20, relativeTo: .body) }
                .disabled(!shareCardReady)
                .accessibilityLabel("Share today's scores")
                .accessibilityHint(shareCardReady ? String(localized: "Makes an image of Sleep, Recovery and Strain")
                                                 : String(localized: "Available once today's scores have loaded"))
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button("Edit") { showEditToday = true }
                .accessibilityHint("Show, hide and reorder Today's cards and tiles")
        }
    }

    /// The active device's full connection card, as the pill's popover shows it.
    private var deviceDetailsBody: some View {
        Group {
            if ringActive {
                connectionCard
            } else {
                HelioConnectionCard(connection: helio, onSetUp: {
                    // Close the popover first: a sheet raised while it is still dismissing is dropped.
                    showDeviceDetails = false
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(450))
                        showHelioSetup = true
                    }
                })
            }
        }
        .padding(12)
    }

    // MARK: Today device pill

    /// The full connection card stays on the Today list only while it has something to act on or
    /// read (`TodayDeviceCard`); otherwise the pill in the top bar stands in for it.
    private var deviceCardInline: Bool {
        #if DEBUG
        if Self.demoPill != nil { return false }
        #endif
        if ringActive {
            var stalled = false
            if case .stalled = recorderStallVerdict { stalled = true }
            return TodayDeviceCard.ringInline(scanner.state, reconnectStalled: scanner.reconnectStalled,
                                              notStreaming: session?.notStreaming == true,
                                              measureFailed: session?.userMeasureFailed == true,
                                              recorderStalled: stalled)
        }
        return TodayDeviceCard.strapInline(strapStatusKind,
                                           hasRecordingWarnings: !(helioSession?.recordingWarnings.isEmpty ?? true))
    }

    /// The strap's status kind for the pill. The key flags only split the not-connected states
    /// (not set up / key needed / rejected / disconnected), which are all a down link here, so the
    /// Keychain isn't queried on every render (the card reads it itself).
    private var strapStatusKind: HelioStatus.Kind {
        HelioStatus.from(connection: helio.state, phase: helioSession?.phase, hasKey: true, keyRejected: false,
                         hasSavedStrap: HelioConnection.hasSavedStrap, endedBusy: helio.endedBusy).kind
    }

    #if DEBUG
    /// Screenshot hook: `-OCDemoDevicePill up|low|charging|syncing` pins the pill to a connected state.
    private static let demoPill = UserDefaults.standard.string(forKey: "OCDemoDevicePill")
    #endif

    private var deviceSummary: TodayDeviceSummary {
        #if DEBUG
        if let demo = Self.demoPill {
            return TodayDeviceSummary(device: deviceChoice.current, link: .up,
                                      battery: demo == "low" ? 14 : demo == "charging" ? 63 : 76,
                                      charging: demo == "charging", busy: demo == "syncing")
        }
        #endif
        if ringActive {
            let link = TodayDeviceCard.ringLink(scanner.state, reconnectStalled: scanner.reconnectStalled)
            return TodayDeviceSummary(device: deviceChoice.current, link: link,
                                      battery: link == .up ? session?.batteryPercent : nil,
                                      charging: session?.charging == true,
                                      batteryStale: session?.batteryStale == true,
                                      busy: link == .working || session?.syncing == true,
                                      needsAttention: deviceCardInline)
        }
        let link = TodayDeviceCard.strapLink(strapStatusKind)
        return TodayDeviceSummary(device: deviceChoice.current, link: link,
                                  battery: link == .up ? helioSession?.batteryPercent : nil,
                                  charging: helioSession?.charging == true,
                                  busy: link == .working || helioSession?.syncing == true,
                                  needsAttention: deviceCardInline)
    }

    /// The Today list itself (the reorderable cards), shared by the compact stack and the wide
    /// left column.
    private var todayList: some View {
        List {
            Group {
                // The date, then Sleep · Recovery · Strain with the day's sentence (decision 93), first.
                TodayDateRow()
                todayScoresCard
            }
            .modifier(TodayRowStyle(minRowHeight: systemMinRowHeight))
            // The cards below come and go with sync, link, Health and live-measure state. Each one is
            // a row that is always there and collapses to nothing, never an `if` at the list level:
            // inserting or removing a row above the viewport throws the list's scroll position (a
            // tester's Today snapped to the top mid-scroll). See `TodayCollapsibleRow`.
            //
            // The connection card only while it needs the user; otherwise the top bar's device
            // pill stands in for it, and a tap there opens this same card.
            TodayCollapsibleRow(isShown: deviceCardInline) {
                if ringActive {
                    connectionCard
                } else {
                    HelioConnectionCard(connection: helio, onSetUp: { showHelioSetup = true })
                }
            }
            // First-run Health authorization banner (#143) — right under the connection card.
            TodayCollapsibleRow(isShown: !healthAuthorized && HealthKitWriter.isAvailable) {
                healthAuthBanner
            }
            // Birthday and sex (decision 105j): until both are set, or "Not now".
            TodayCollapsibleRow(isShown: showsProfilePromptCard) {
                profilePromptCard
            }
            TodayCollapsibleRow(isShown: liveMeasureShown) {
                liveMeasureCard
            }
            Group {
                ForEach(visibleSections) { section in
                    sectionView(section)
                }
                .onMove(perform: moveSection)
                // Where every number on this tab comes from (App Review 1.4.1): one tap from Today.
                HealthSourcesButton(title: String(localized: "How these numbers are worked out: sources & methods"))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .modifier(TodayRowStyle(minRowHeight: systemMinRowHeight))
        }
        // A collapsed row is 0 pt tall, not the list's minimum row height of blank space; the fixed
        // rows keep the system minimum themselves (`TodayRowStyle`).
        .environment(\.defaultMinListRowHeight, 0)
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Theme.pageBackground)
        // Pull-to-refresh mirrors the "Sync from ring" button (same guards). See `forceSync`.
        .refreshable { await forceSync() }
    }

    /// Today's scores card (decision 93): one model from the newest night and today's strain. The
    /// sentence is built from that same model's Recovery, and the model is kept for the Recovery detail.
    private var todayScoresCard: some View {
        TodayScoresSource(strain: trends.todayStrain, trendsLoaded: trendsHaveLoaded, vitals: todayVitals,
                          strainBasis: trends.strainBasis, onStrainBasis: { trends.adopt(strainBasis: $0) }) { scores in
            TodayScoresCard(scores: scores, sentence: synthesisSentence(scores.report),
                            briefFacts: synthesisInput(scores.report).flatMap(TodaySynthesis.briefFacts),
                            onSleep: { selectedTab = .sleep },
                            onRecovery: { path.append(.recovery) },
                            onStrain: { path.append(.strain) })
                .onAppear { todayScores = scores; ScoresWidgetPublisher.publish(scores) }
                .onChange(of: scores) { _, new in todayScores = new; ScoresWidgetPublisher.publish(new) }
        }
    }

    /// Whether `liveMeasureCard` has anything to show: the same three branches it draws.
    private var liveMeasureShown: Bool {
        session?.monitoring == true || strapLive?.measuring == true || strapLive?.noReading == true
    }

    /// The liveline live-vitals hero — shown ONLY during an on-demand HR/SpO₂ measurement, when the
    /// animated momentum line is genuinely live. Hidden otherwise (the vitals card carries the
    /// resting numbers). This is the "live" half of the hybrid charting decision.
    @ViewBuilder
    private var liveMeasureCard: some View {
        if let session, session.monitoring == true {
            let isHR = session.liveMode == .hr
            // Small on Today (nil/0 = still warming up); the big readout and chart are on the
            // Measure card in the metric detail, one tap away.
            LiveMeasureStrip(title: isHR ? String(localized: "Live heart rate") : String(localized: "Live SpO₂"),
                             value: (isHR ? session.liveHR : session.liveSpO2).flatMap { $0 > 0 ? $0 : nil },
                             unit: isHR ? .beatsPerMinute : .percent, tint: isHR ? Theme.hr : Theme.spo2,
                             pulses: isHR, sessionRange: liveRange, buffer: liveBuffer)
            .modifier(OpensMeasureDetail { path.append(.metric((isHR ? MeasuredVital.heartRate : .spo2).detailMetric)) })
        } else if let strapLive, strapLive.measuring {
            // The strap's measurement on the same card (decision 30); heart rate only, no SpO₂.
            LiveMeasureStrip(title: String(localized: "Live heart rate"), value: strapLive.liveHR, unit: .beatsPerMinute, tint: Theme.hr,
                             pulses: true, sessionRange: liveRange, buffer: liveBuffer)
            .modifier(OpensMeasureDetail { path.append(.metric(MeasuredVital.heartRate.detailMetric)) })
        } else if let strapLive, strapLive.noReading {
            // Triage 2026-12-18: a Measure that got nothing used to end silently and the strip just
            // vanished, which a tester read as "stuck on measuring at 0 bpm". Say what happened and
            // what to do — matched to the recorded cause — and a tap still opens the detail, whose
            // Measure card can try again.
            LiveMeasureNoReadingStrip(text: strapLive.noReadingText)
                .modifier(OpensMeasureDetail { path.append(.metric(MeasuredVital.heartRate.detailMetric)) })
        }
    }

    /// SLEEP — last night's sleep card, a sleep-duration hero, the sleep-graph history, and a
    /// Sleep Focus setup shortcut.
    private var sleepTab: some View {
        SplitTab {
            ViewportPinnedScrollView {
                VStack(spacing: Theme.sectionSpacing) {
                    let sleepHours = heroPoints { $0.sleepMinutes.map { Double($0) / 60.0 } }
                    if sleepHours.count >= 2, let last = sleepHours.last {
                        heroCard(title: String(localized: "Sleep"), systemImage: "bed.double.fill", tint: Theme.sleep,
                                 points: sleepHours, value: OnScreenFormat.string(format: "%.1f", last.1), unit: String(localized: "h asleep"),
                                 metricUnit: "h", metricDecimals: 1)
                    }
                    sleepCard
                    if showsSmartAlarmSleepCard {
                        smartAlarmSleepCard
                    }
                    // Browse any of the last 30 nights with its stage chart (#216).
                    DetailLink { SleepNightsBrowserView() } label: {
                        card {
                            HStack(spacing: 8) {
                                KeylineGlyph(.calendar, size: 16).foregroundStyle(Theme.sleep)
                                Text("PAST NIGHTS").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                Spacer()
                                KeylineGlyph(.chevronRight, size: 12, relativeTo: .caption).foregroundStyle(.tertiary)
                            }
                            Text("Browse earlier nights and their sleep stages")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    // Naps in their own section (tester request), not only inside the night's detail
                    // row (#nap-separate-section). Always shown, like PAST NIGHTS: the destination
                    // handles the empty state, and Add/edit are hidden there when `onNap` is nil —
                    // so the subtitle only offers editing in the state that actually has it, rather
                    // than promising a strap wearer something the screen behind it never shows.
                    DetailLink { NapsBrowserView(onNap: !ringActive ? nil : { originalStart, window in
                        await scanner.applyNapEdit(originalStart: originalStart, window: window)
                    }) } label: {
                        card {
                            HStack(spacing: 8) {
                                KeylineGlyph(.sun, size: 16).foregroundStyle(.yellow)
                                Text("NAPS").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                Spacer()
                                KeylineGlyph(.chevronRight, size: 12, relativeTo: .caption).foregroundStyle(.tertiary)
                            }
                            Text(ringActive ? String(localized: "Browse and edit every nap, in one place")
                                            : String(localized: "Browse every nap, in one place"))
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    // Wide: the trends live in the right-hand column instead (`sleepTrends`), so the
                    // right pane never repeats last night, which the card on the left already shows.
                    if !isWide { sleepTrends() }
                    // Wide: once a Past Nights or Sleep Focus screen has replaced the right pane, this
                    // is the way back to the trends.
                    if isWide && !trends.points.isEmpty {
                        DetailLink { sleepTrendsPane } label: {
                            card {
                                HStack(spacing: 8) {
                                    KeylineGlyph(.activity, size: 16).foregroundStyle(Theme.sleep)
                                    Text("SLEEP TRENDS").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                    Spacer()
                                    KeylineGlyph(.chevronRight, size: 12, relativeTo: .caption).foregroundStyle(.tertiary)
                                }
                                Text("Score, stress, duration, heart rate and HRV over time")
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    DetailLink { SleepFocusSyncSetupView() } label: {
                        card {
                            HStack(spacing: 8) {
                                Image(systemName: "moon.zzz.fill").foregroundStyle(Theme.sleep)
                                Text("SLEEP FOCUS SYNC").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                            }
                            Text("Set up automatic bedtime detection via the iOS Sleep Focus")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                }
                .padding()
            }
            .background(Theme.pageBackground)
            .navigationTitle("Sleep")
        } emptyDetail: {
            // Trends are new information next to the last-night card; the nights browser would
            // repeat that same night's stages. With no trends yet, fall back to the browser.
            if trends.points.isEmpty {
                SleepNightsBrowserView()
            } else {
                sleepTrendsPane
            }
        }
    }

    private var showsSmartAlarmSleepCard: Bool {
        guard ringActive else { return false }
#if DEBUG && targetEnvironment(simulator)
        return true
#else
        if let gen = session?.firmwareInfo.generation, gen != .unknown {
            return RingVibration.isSupported(gen)
        }
        return RingMetadataStore().load().generation == RingGeneration.gen3.rawValue
#endif
    }

    private var smartAlarmSleepCard: some View {
        let alarm = (try? JSONDecoder().decode(RingAlarm.self, from: storedRingAlarmData)) ?? RingAlarm()
        let window = alarm.clampedSmartWindowMinutes
        let endDate = Calendar.current.date(bySettingHour: alarm.hour, minute: alarm.minute, second: 0, of: Date())
        let startParts = alarm.smartWindowStartComponents
        let startDate = Calendar.current.date(bySettingHour: startParts.hour, minute: startParts.minute, second: 0, of: Date())
        let formattedTime = endDate.map { $0.formatted(date: .omitted, time: .shortened) } ?? ""
        let formattedStart = startDate.map { $0.formatted(date: .omitted, time: .shortened) } ?? ""
        let statusText = alarm.isEnabled ? (window > 0 ? "\(formattedStart) – \(formattedTime)" : formattedTime) : String(localized: "Off")
        let effectiveMode = RingAlarmController.shared.effectiveWakeMode(for: alarm)
        return DetailLink { RingVibrationView(session: session) } label: {
            card {
                VStack(alignment: .leading, spacing: 6) {
                    if dynamicTypeSize.isAccessibilitySize {
                        HStack {
                            Image(systemName: "alarm.waves.left.and.right").foregroundStyle(Theme.sleep)
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                        }
                        Text("SMART WAKE ALARM")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(statusText)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(alarm.isEnabled ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        HStack(spacing: 8) {
                            Image(systemName: "alarm.waves.left.and.right").foregroundStyle(Theme.sleep)
                            Text("SMART WAKE ALARM").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            Spacer()
                            Text(statusText)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(alarm.isEnabled ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                        }
                    }
                    if alarm.isEnabled, window > 0 {
                        switch effectiveMode {
                        case .alarm:
                            Text("Phone alarm when you move, up to \(String(window)) min early")
                                .font(.subheadline).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        case .both:
                            Text("Ring buzz and phone alarm when you move, up to \(String(window)) min early")
                                .font(.subheadline).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        case .buzz:
                            Text("Silent ring buzz when you move, up to \(String(window)) min early")
                                .font(.subheadline).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else if alarm.isEnabled {
                        switch effectiveMode {
                        case .alarm:
                            Text("Phone alarm at your scheduled wake time")
                                .font(.subheadline).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        case .both:
                            Text("Ring buzz and phone alarm at your scheduled wake time")
                                .font(.subheadline).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        case .buzz:
                            Text("Silent ring buzz at your scheduled wake time")
                                .font(.subheadline).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        Text("Wake up when you move with a silent buzz on your ring")
                            .font(.subheadline).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .buttonStyle(.plain)
    }

    /// The wide right pane's default, and what the "Sleep Trends" row reopens.
    private var sleepTrendsPane: some View {
        ScrollView {
            VStack(spacing: Theme.sectionSpacing) { sleepTrends(showsHeader: false) }
                .padding()
        }
        .background(Theme.pageBackground)
        .navigationTitle("Sleep Trends")
    }

    @ViewBuilder
    private func sleepTrends(showsHeader: Bool = true) -> some View {
        if !trends.points.isEmpty {
            // The wide pane's navigation title already says "Sleep Trends".
            if showsHeader {
                OCSectionHeader(String(localized: "Sleep Trends"), systemImage: "chart.xyaxis.line", tint: Theme.sleep)
            }
            SleepTrendsSection(points: trends.points, tempUnitRaw: tempUnitRaw)
        }
    }

    /// ACTIVITY — a steps hero, workout entry, goals, calories, and the activity-graph history.
    private var activityTab: some View {
        SplitTab {
            ScrollView {
                VStack(spacing: Theme.sectionSpacing) {
                    let stepPts = heroPoints { $0.steps.map(Double.init) }
                    if stepPts.count >= 2, let last = stepPts.last {
                        heroCard(title: String(localized: "Activity"), systemImage: "figure.walk", tint: Theme.steps,
                                 points: stepPts, value: Int(last.1).formatted(), unit: String(localized: "steps"),
                                 metricUnit: "", metricDecimals: 0)
                    }
                    // "My workouts" (#504, decision 131n): build and save a strength workout, directly
                    // above the WORKOUT card on either device or none. Hidden while a workout records,
                    // so the way back to it stays on top.
                    if !workoutIsRecording && !strapWorkouts.isRecording {
                        MyWorkoutsCard(recoveryNeedsImprovement: todayScores?.recovery.result?.tier == .needsImprovement)
                    }
                    // Workouts record the ring's live heart rate and native sport mode: ring only (#215).
                    if ringActive { workoutCard }
                    // The strap's workout (#227): its live heart rate and the phone's GPS. Still shown
                    // while one is recording after a switch, so it can always be ended.
                    if !ringActive || strapWorkouts.isRecording {
                        StrapWorkoutCard(recorder: strapWorkouts, show: $showStrapWorkout)
                    }
                    // The app's own workout history, read back out of Apple Health (no SwiftData
                    // model, no schema version). Before this a finished workout was visible exactly
                    // once — on the summary screen — which is the other half of the tester's "it
                    // ended up in my Apple Health … but I didn't see it in Open Circuit".
                    RecentWorkoutsCard(reloadToken: workoutHistoryToken,
                                       onWorkoutsChanged: { workoutHistoryToken += 1 })
                    card { GoalsCardView() }
                    // The same four rings, for the days BEFORE today. Derived from the shared trends
                    // cache — no extra fetch, no new stored column (see `GoalHistory`).
                    // Wide: the history lives in the right-hand column instead (`activityHistory`).
                    if !isWide { activityHistory }
                    caloriesCard
                    if !isWide { activityTrends }
                }
                .padding()
            }
            .background(Theme.pageBackground)
            .navigationTitle("Activity")
        } emptyDetail: {
            ScrollView {
                VStack(spacing: Theme.sectionSpacing) {
                    activityHistory
                    activityTrends
                }
                .padding()
            }
            .background(Theme.pageBackground)
            .navigationTitle("Activity History")
        }
    }

    @ViewBuilder
    private var activityHistory: some View {
        if !trends.goalDays.isEmpty {
            OCSectionHeader(String(localized: "Goal Rings History"), systemImage: "circle.dashed", tint: Theme.steps)
            GoalRingsHistorySection(days: trends.goalDays, summary: trends.goalSummary)
        }
    }

    @ViewBuilder
    private var activityTrends: some View {
        if !trends.points.isEmpty {
            OCSectionHeader(String(localized: "Activity Trends"), systemImage: "chart.bar.fill", tint: Theme.steps)
            GoalRingsTrendsSection(days: trends.goalDays)
            ActivityTrendsSection(points: trends.points, distUnitRaw: distUnitRaw)
        }
    }

    /// TRENDS — all-day body-vital history + recent readings + per-day drill-down (TrendsView).
    private var trendsTab: some View {
        SplitTab {
            TrendsView()
        } emptyDetail: {
            DayDetailView(day: Date())
        }
    }

    /// PROFILE — settings, device info, background activity, and the debug / RE surfaces.
    private var profileTab: some View {
        SplitTab {
            ScrollView {
                VStack(spacing: Theme.sectionSpacing) {
                    DetailLink { UserProfileSettingsView() } label: {
                        card {
                            CardTitleRow(title: String(localized: "SETTINGS")) {
                                Image(systemName: "gearshape.fill").foregroundStyle(Theme.accent)
                            } trailing: {
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                            }
                            Text("Profile, Apple Health, goals, alerts, reminders, units, export")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    deviceChoiceCard
                    if ringActive {
                        deviceInfoCard
                    } else {
                        helioDeviceCard
                    }
                    DetailLink { ActivityLogView(session: session) } label: {
                        card {
                            CardTitleRow(title: String(localized: "BACKGROUND ACTIVITY")) {
                                Image(systemName: "clock.arrow.circlepath").foregroundStyle(.teal)
                            } trailing: {
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                            }
                            Text("Sync history and Apple Health activity")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    // Where every health number comes from (App Review 1.4.1), one tap from Profile.
                    DetailLink { HealthSourcesView() } label: {
                        card {
                            CardTitleRow(title: String(localized: "SOURCES & METHODS")) {
                                Image(systemName: "book.closed.fill").foregroundStyle(Theme.accent)
                            } trailing: {
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                            }
                            Text("How each health number is worked out, with links to the published research")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    brandFooter
                }
                .padding()
            }
            .background(Theme.pageBackground)
            .navigationTitle("Profile")
        } emptyDetail: {
            UserProfileSettingsView()
        }
    }

    /// Brand mark + version + maker credit, closing out the Profile tab.
    ///
    /// This is where an app's own logo conventionally lives — the settings/about surface — rather
    /// than on the main screen, where it costs the user real estate and tells them nothing they
    /// don't already know. Pairing it with the version string also makes the one thing people
    /// actually come looking for ("what build am I on?") easy to find and quote in a bug report.
    private var brandFooter: some View {
        VStack(spacing: 8) {
            Image("AppLogo")
                .resizable()
                .scaledToFit()
                .frame(height: 56)
                // Decorative: the wordmark directly below already names the app, so announcing the
                // image too would make VoiceOver read "OpenCircuit" twice in a row.
                .accessibilityHidden(true)
            Text("OpenCircuit").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            Text(Self.versionString).font(.caption2).foregroundStyle(.tertiary).monospacedDigit()
                // Hidden switch for TestFlight testers: reveals (or hides again) the ring RE tools.
                .onTapGesture(count: DeveloperTools.unlockTapCount) { developerToolsUnlocked.toggle() }
            #if !DEBUG
            if developerToolsUnlocked {
                Text("Developer tools on").font(.caption2).foregroundStyle(.tertiary)
            }
            #endif
            // The maker credit sits under the brand mark here, not in Settings ▸ About.
            VStack(spacing: 2) {
                Text("Made with love")
                    .font(.caption).foregroundStyle(.secondary)
                Link("StandardSoftware.io", destination: URL(string: "https://standardsoftware.io")!)
                    .font(.caption)
            }
            .padding(.top, 4)
            // OpenCircuit is free with no ads or subscription — this is the one ask, placed next to
            // the maker credit rather than anywhere it could interrupt actually using the app. Same
            // destination as the Profile ▸ Settings ▸ About link (`UserProfileSettingsView`).
            Link(destination: URL(string: "https://buymeacoffee.com/standardsoftware")!) {
                HStack(spacing: 5) {
                    Image(systemName: "cup.and.saucer.fill")
                    Text("Support Development")
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(Theme.accent)
            }
            .padding(.top, 10)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 8)
        .padding(.bottom, 24)
    }

    /// "Version 1.0 (43)" from the bundle — never hardcoded, so it can't drift from the build that
    /// is actually running (project.yml is the single source of truth for both numbers).
    private static var versionString: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "—"
        let build = info?["CFBundleVersion"] as? String ?? "—"
        return String(localized: "Version \(short) (\(build))")
    }

    // MARK: - Tab helpers

    /// Reload the shared two-week trends cache. Both the fetch and the per-day compute run off the
    /// main actor (see `TrendsData.loadAsync`); `TrendsRefreshPolicy` decides whether this
    /// particular trigger has earned the work at all.
    @MainActor
    private func loadTrends(_ reason: TrendsRefreshPolicy.Reason) async {
        // An open day chart reloads itself from the store after every finished sync (#239).
        if reason == .syncFinished { SyncRevision.shared.syncFinished() }
        guard TrendsRefreshPolicy.shouldReload(reason: reason, lastLoadedAt: trendsLoadedAt) else { return }
        // Stamped BEFORE the await, not after: two triggers can arrive in the same run-loop turn
        // (cold launch fires `.appeared` and `.foregrounded` a frame apart), and stamping on
        // completion would let the second one pass this guard while the first is still in flight —
        // which is the exact double-load being fixed.
        trendsLoadedAt = Date()
        // The strap's stress for its tile (#239, steer 3), on the same triggers as the tiles —
        // launch, foreground return, every finished sync, a device switch — and from the store, so it
        // survives a sync without a stress round, a relaunch and a background wake. Loaded alongside
        // the trends, not after them, so it adds nothing before `trendsHaveLoaded` (review-242c NIT 2).
        // Captured here, on the main actor: `async let` evaluates its expression in a child task, which
        // must not touch the view's `modelContext` or `@AppStorage`. `ModelContainer` is Sendable.
        let container = modelContext.container
        let unitRaw = tempUnitRaw
        async let loadedTrends = TrendsData.loadAsync(container: container, tempUnitRaw: unitRaw)
        async let loadedStress = StrapStressTile.loadAsync(container: container)
        // The strap's PAI for its tile (decisions 45, 49), on the same triggers and off the main actor
        // for the same reasons — `0x0d` arrives about daily, so reading it from the store is what keeps
        // the number on the tile after a sync that brought no record, and after a relaunch.
        async let loadedPAI = StrapPAIReading.loadAsync(container: container)
        // Body age (#426, decision 105d): reads the same store off the main actor and back-fills its own
        // history file. Awaited last, so the tiles never wait for it.
        async let loadedBodyAge = BodyAgeLoader.load(container: container)
        // Decision 115j: a load that read today's typical day before its tier was saved keeps the saved tier.
        trends = TrendsData.adopting(await loadedTrends, over: trends)
        strapStress = await loadedStress
        strapPAI = await loadedPAI
        trendsHaveLoaded = true
        bodyAge = await loadedBodyAge
    }

    /// Append one live reading (already in display units) to the liveline buffer, stamped now.
    private func appendLive(_ value: Double) {
        liveBuffer.append(value: value, at: Date().timeIntervalSince1970)
        liveRange.include(value)
    }

    /// Clear the live chart and the session low / high together.
    private func resetLive() {
        liveBuffer.reset()
        liveRange.reset()
    }

    /// Project the shared trends points into (date, value) pairs for a hero sparkline, dropping days
    /// with no value for that metric.
    private func heroPoints(_ pick: (TrendsEngine.DailyPoint) -> Double?) -> [(Date, Double)] {
        trends.points.compactMap { p in pick(p).map { (p.date, $0) } }
    }

    /// A tab hero: accent header + a big value that reads out the scrubbed day + a summary sparkline.
    /// `metricUnit`/`metricDecimals` format that scrub read-out (e.g. "h" + 1 decimal for sleep).
    @ViewBuilder
    private func heroCard(title: String, systemImage: String, tint: Color,
                          points: [(Date, Double)], value: String, unit: String,
                          metricUnit: String = "", metricDecimals: Int = 0) -> some View {
        HeroCard(title: title, systemImage: systemImage, tint: tint, points: points,
                 value: value, unit: unit, metricUnit: metricUnit, metricDecimals: metricDecimals)
    }

    // MARK: Dashboard section ordering (long-press to reorder)

    /// The full canonical-or-saved order of reorderable sections. The decode (which drops ids this
    /// build no longer has, `vitals` among them) lives in `DashboardSectionOrder` so a test can pin it.
    private var sectionOrder: [DashboardSection] { todayLayout.sections }

    /// The Edit Today layout Today draws (decision 94): the saved one, or a demo override.
    private var todayLayout: TodayLayout {
#if DEBUG && targetEnvironment(simulator)
        if let demo = DemoData.todayLayoutOverride { return demo }
#endif
        return savedTodayLayout
    }

    /// The saved Edit Today layout, decoded from its four keys by `TodayLayout`.
    private var savedTodayLayout: TodayLayout {
        TodayLayout(stored: .init(sectionOrder: sectionOrderRaw, hiddenSections: hiddenSectionsRaw,
                                  tileOrder: tileOrderRaw, hiddenTiles: hiddenTilesRaw))
    }

    /// The opt-in features that decide whether the Cycle and Headache cards exist at all.
    private var todayGates: TodayFeatureGates {
        TodayFeatureGates(womensHealth: womensHealthEnabled, headache: headacheEnabled)
    }

    /// Which strap tiles would show right now, so the Edit sheet lists only those.
    private var todayTileAvailability: TodayTileAvailability {
        let now = Date()
        return TodayTileAvailability(stress: strapStress?.isFresh(now: now) == true,
                                     pai: MetricTilesSection.paiTile(strapPAI, now: now) != nil,
                                     bodyAge: bodyAge?.tileAvailable == true)
    }

    /// Done in the Edit sheet: write the keys back, only when something changed (Cancel hands back the
    /// layout the sheet opened on, which writes nothing).
    private func saveTodayLayout(_ layout: TodayLayout) {
        writeTodayLayout(layout.droppingHiddenFlags(gatedOffBy: todayGates))
    }

    /// A card hidden while its feature was on must come back shown when the feature is turned on again:
    /// its hidden flag is dropped whenever the feature is seen off (launch and every switch change).
    private func dropHiddenFlagsForFeaturesOff() {
        writeTodayLayout(savedTodayLayout.droppingHiddenFlags(gatedOffBy: todayGates))
    }

    private func writeTodayLayout(_ layout: TodayLayout) {
#if DEBUG && targetEnvironment(simulator)
        // A demo layout is for this launch only: never written.
        if DemoData.todayLayoutOverride != nil { return }
#endif
        guard layout != savedTodayLayout else { return }
        let stored = layout.stored
        sectionOrderRaw = stored.sectionOrder
        hiddenSectionsRaw = stored.hiddenSections
        tileOrderRaw = stored.tileOrder
        hiddenTilesRaw = stored.hiddenTiles
    }

    /// The Today metric tiles (#216), built from the shared trends load.
    private var todayTiles: [TodayTile] {
        TodayTiles.build(trends: trends, tempUnit: TemperatureUnit(rawValue: tempUnitRaw) ?? .celsius)
    }

    /// The Today synthesis sentence (#216) — deterministic rules in `TodaySynthesis`, about the
    /// Recovery the scores card shows (`report`).
    private func synthesisSentence(_ report: ReadinessReport) -> String {
        // Before the first trends load there is nothing to judge — and "no ring data yet" would be
        // a false claim to a wearer who has plenty.
        guard let input = synthesisInput(report) else { return String(localized: "Gathering today's numbers…") }
        return TodaySynthesis.sentence(input)
    }

    /// The synthesis input for `report`; nil before the first trends load. Shared by the fixed
    /// sentence and the on-device brief (`TodayBriefSentence`), so both speak about the same numbers.
    private func synthesisInput(_ report: ReadinessReport) -> TodaySynthesis.Input? {
        guard trendsHaveLoaded else { return nil }
        // Built from the whole trends load, whatever the Edit Today layout hides (decision 94c).
        return todayLayout.sentenceInput(trends: trends,
                                         tempUnit: TemperatureUnit(rawValue: tempUnitRaw) ?? .celsius,
                                         readiness: report,
                                         feverSuspected: vitalsFeverSuspected,
                                         lastSyncAt: lastSyncAt)
    }

    /// The sections actually rendered right now — `sectionOrder` minus any feature-gated card that's
    /// switched off (the women's-health cycle calendar and the headache log, both opt-in) and any card
    /// hidden in Edit Today.
    private var visibleSections: [DashboardSection] {
        WeeklyReadToday.sections(todayLayout.shownSections(gates: todayGates))
    }

    /// Apply a long-press-drag reorder and persist the result. The merge rule is
    /// `DashboardSectionOrder.reordered`, so what is written back is pinned by a test.
    private func moveSection(from source: IndexSet, to destination: Int) {
        sectionOrderRaw = DashboardSectionOrder.encode(
            DashboardSectionOrder.reordered(full: sectionOrder, visible: visibleSections,
                                            from: source, to: destination))
    }

    /// Map a Today-tab section id to its card view (the reorderable middle). Sleep, workout, and
    /// trends moved to their own tabs, so they're no longer Today sections.
    @ViewBuilder
    private func sectionView(_ section: DashboardSection) -> some View {
        switch section {
        case .metrics:      MetricTilesSection(tiles: todayTiles, order: todayLayout.shownTiles,
                                               isLoading: !trendsHaveLoaded,
                                               onSelect: { path.append(.metric($0)) },
                                               onTimeline: { path.append(.timeline) },
                                               strapStress: strapStress,
                                               onStress: { path.append(.strapStress) },
                                               strapPAI: strapPAI,
                                               onPAI: { showPAIInfo = true },
                                               bodyAge: bodyAge,
                                               onBodyAge: openBodyAge)
        case .weeklyRead:   WeeklyReadCard(reloadToken: Int(trends.newestSampleAt?.timeIntervalSince1970 ?? 0))
        case .vitalsStatus: vitalsStatusCard
        case .calories:     caloriesCard
        case .goals:        card { GoalsCardView() }
        case .cycle:        cycleCalendarCard
        case .headache:     headacheCard
        case .sync:         syncCard
        }
    }

    /// Destination view for a programmatic navigation `Route` (Today-tab pushes). Device info and
    /// the (former) trends push are now a NavigationLink / a tab respectively.
    @ViewBuilder
    private func destination(for route: Route) -> some View {
        switch route {
        case .cycle:       CycleCalendarView()
        case .headache:    HeadacheSignalsView()
        case .activityLog: ActivityLogView(session: session)
        case .metric(let m): MetricDetailView(metric: m, tempUnitRaw: tempUnitRaw, startsOnDay: true,
                                             measure: measureSource)
        case .timeline:      DayDetailView(day: Date())
        case .dayMetric(let m): MetricDayView(metric: m, tempUnitRaw: tempUnitRaw)
        case .recovery:
            // The card's own model (I2). It is always set before the dial can be tapped; the fallback
            // builds the same model from the same row rather than guessing an empty state.
            if let todayScores {
                RecoveryDetailView(scores: todayScores, tiles: todayTiles,
                                   onMetric: { path.append(.metric($0)) })
            } else {
                TodayScoresSource(strain: trends.todayStrain, trendsLoaded: trendsHaveLoaded, vitals: todayVitals,
                                  strainBasis: trends.strainBasis, onStrainBasis: { trends.adopt(strainBasis: $0) }) {
                    RecoveryDetailView(scores: $0, tiles: todayTiles, onMetric: { path.append(.metric($0)) })
                }
            }
        case .strain:
            StrainDetailView(reading: trends.todayStrain, onHeartRate: { path.append(.metric(.restingHR)) },
                             target: todayScores?.target, recoveryTier: todayScores?.recovery.result?.tier)
        case .sources:
            HealthSourcesView()
        case .bodyAge:
            if let bodyAge {
                BodyAgeDetailView(summary: bodyAge)
            } else {
                ProgressView()
            }
        }
    }

    // MARK: - Workout deep link + crash-orphan recovery

    /// Handle `opencircuit://workout/active` — the workout Live Activity's tap target.
    ///
    /// Tester report 2026-08-29 (build 49): tapping the Live Activity "opened the app but with the
    /// record a new activity screen open and I don't know where the currently recording activity
    /// went." With the session now owned here rather than by the sheet, re-presenting the sheet
    /// lands on the LIVE session (`WorkoutView` switches on `manager.recordingState`), which is what
    /// the tap has always implied. The Activity tab is selected too, so dismissing the sheet leaves
    /// the user somewhere that makes sense rather than back on Today.
    @MainActor
    private func handleActiveWorkoutLink() {
        // Not under the onboarding cover (#258): a sheet presented from under it forced the cover
        // down, was never shown itself, and left `showWorkout` stuck true (a dead WORKOUT card).
        // Held instead, and replayed from the cover's `onDismiss`. Read fresh, as in
        // `resolveOrphanedWorkoutSnapshot`.
        // The strap's workout has its own sheet (#227); never recording for a ring-only user.
        switch WorkoutLinkGate.onLink(
            onboardingCompleted: UserDefaults.standard.bool(forKey: OnboardingView.completedKey),
            strapRecording: strapWorkouts.isRecording) {
        case .hold(let target):
            pendingWorkoutLink = target
        case .open(let target):
            openWorkoutSheet(target)
        }
    }

    @MainActor
    private func openWorkoutSheet(_ target: WorkoutLinkTarget) {
        selectedTab = .activity
        switch target {
        case .strap: showStrapWorkout = true
        case .ring: showWorkout = true
        }
    }

    /// Either "Interrupted workout" alert (the ring's or the strap's) still waiting for an answer.
    private var workoutRecoveryAlertShowing: Bool {
        recoverableWorkout != nil || strapWorkouts.recoverable != nil
    }

    // MARK: - Start Workout shortcut

    /// The strap workout's hooks and the shortcut's, as ONE modifier built outside `body`: the body's
    /// chain is at the edge of what the type checker solves in time, and a second `.modifier` there
    /// (or one more statement in the cover's `onDismiss`) tipped it over.
    private var workoutHooks: some ViewModifier {
        StrapWorkoutHooks(recorder: strapWorkouts, session: helioSession, ringManager: workoutManager,
                          show: $showStrapWorkout,
                          onWorkoutsChanged: { workoutHistoryToken += 1 })
            .concat(workoutShortcutHooks)
            .concat(workoutRunHooks)
    }

    // MARK: - Running a saved workout (#504, decision 132c)

    /// The workout page's Start, handed down to the card's sheet.
    private var workoutRunHooks: WorkoutRunHooks {
        WorkoutRunHooks(launcher: WorkoutRunLauncher(block: savedWorkoutStartBlock,
                                                     start: { await startSavedWorkout($0) }),
                        ringManager: workoutManager, openRingSheet: { openWorkoutSheet(.ring) })
    }

    /// Why a saved workout can't start right now, from the shortcut's own gates; nil = it can.
    private var savedWorkoutStartBlock: WorkoutRunStartBlock? {
        let ready: Bool, noKey: Bool, syncing: Bool
        if ringActive {
            ready = session?.ready == true
            noKey = false
            syncing = session?.syncing == true || session?.workoutHolding == true
        } else {
            ready = helioSession?.ready == true
            noKey = helioSession?.canStreamHeartRate == false
            syncing = helioSession?.syncing == true
        }
        return WorkoutRunStart.block(.init(
            recording: workoutIsRecording || strapWorkouts.isRecording,
            recoveryWaiting: workoutRecoveryAlertShowing,
            deviceReady: ready, strapWithoutKey: noKey, syncing: syncing,
            shortcutGateOpen: workoutShortcutDeviceReady))
    }

    /// Starts a Strength workout on the chosen device through the shortcut's own steps, and the run of
    /// `workout` on it only if the recorder really started. Then the workout sheet opens, once the
    /// card's sheet (hidden with the card while a workout records) has gone.
    @MainActor
    private func startSavedWorkout(_ workout: SavedWorkout) async -> Bool {
        guard savedWorkoutStartBlock == nil else { return false }
        let device: WorkoutShortcutStart.Device = ringActive ? .ring : .strap
        let recorder: any WorkoutRunRecording = ringActive ? RingRunRecorder(workoutManager) : StrapRunRecorder(strapWorkouts)
        let started = await WorkoutRunCoordinator.shared.start(
            workout, rows: WorkoutRunRows.rows(for: workout, library: .shared), recorder: recorder) {
            // Asked again after the permission question: the device may have gone meanwhile.
            guard savedWorkoutStartBlock == nil, prepareShortcutWorkout(.strengthTraining, on: device) else { return false }
            switch device {
            case .ring:
                guard let session else { return false }
                workoutManager.start(session: session, store: LocalStore(modelContext))
            case .strap:
                strapWorkouts.start()
            }
            return true
        }
        guard started else { return false }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(450))
            openWorkoutSheet(device.linkTarget)
        }
        return true
    }

    /// The shortcut's triggers (`WorkoutShortcutHooks`).
    private var workoutShortcutHooks: WorkoutShortcutHooks {
        WorkoutShortcutHooks(
            inbox: .shared,
            onboardingCompleted: onboardingCompleted,
            deviceReady: workoutShortcutDeviceReady,
            recoveryAlertShowing: workoutRecoveryAlertShowing,
            sheetOpen: showWorkout || showStrapWorkout,
            selectedSport: ringActive ? workoutManager.selectedSport : strapWorkouts.selectedSport,
            apply: { applyWorkoutShortcut() })
    }

    /// The chosen device can start a workout this moment: each Start button's own rule (the ring
    /// connected, not syncing and not holding the link, T1; the strap authenticated and streaming).
    /// A finished summary or an error screen still on the recorder counts as startable, because the
    /// shortcut clears it first (`prepareShortcutWorkout`).
    private var workoutShortcutDeviceReady: Bool {
        if ringActive {
            guard let session, session.ready, !session.syncing, !session.workoutHolding else { return false }
            switch workoutManager.recordingState {
            case .idle, .finished, .error: return true
            case .starting, .active, .finishing: return false
            }
        }
        guard let strap = helioSession, strap.ready, strap.canStreamHeartRate, !strap.syncing else { return false }
        switch strapWorkouts.state {
        case .idle, .finished, .error: return true
        // A saved workout's recovery window: the shortcut ends it first (#337).
        case .measuringRecovery: return true
        case .active, .finishing: return false
        }
    }

    /// Apply a waiting "Start Workout" shortcut request (`WorkoutShortcutStart` decides what).
    @MainActor
    private func applyWorkoutShortcut() {
        let inbox = WorkoutShortcutInbox.shared
        guard let request = inbox.pending else { return }
        let device: WorkoutShortcutStart.Device = ringActive ? .ring : .strap
        let context = WorkoutShortcutStart.Context(
            device: device,
            onboardingCompleted: UserDefaults.standard.bool(forKey: OnboardingView.completedKey),
            recoveryAlertShowing: workoutRecoveryAlertShowing,
            ringRecording: workoutIsRecording,
            strapRecording: strapWorkouts.isRecording,
            deviceReady: workoutShortcutDeviceReady)
        switch WorkoutShortcutStart.decide(request, context: context, now: Date()) {
        case .hold:
            return
        case .showRunning(let running):
            inbox.clear()
            openWorkoutSheet(running.linkTarget)
        case .start(let device, let sport):
            inbox.clear()
            guard prepareShortcutWorkout(sport, on: device) else { return }
            switch device {
            case .ring:
                guard let session else { return }
                workoutManager.start(session: session, store: LocalStore(modelContext))
            case .strap:
                strapWorkouts.start()
            }
            openWorkoutSheet(device.linkTarget)
        case .waitForDevice(let device, let sport):
            _ = prepareShortcutWorkout(sport, on: device)
            openWorkoutSheet(device.linkTarget)
        case .giveUp(let device, let sport):
            inbox.clear()
            _ = prepareShortcutWorkout(sport, on: device)
            openWorkoutSheet(device.linkTarget)
        case .openWithoutType(let device):
            // 89k: a strap-only sport with the ring chosen. Nothing starts and the shortcut selects
            // nothing: the person picks a ring sport on the sheet.
            inbox.clear()
            openWorkoutSheet(device.linkTarget)
        }
    }

    /// Clear a finished summary or an error screen from the device's recorder and select `sport` on
    /// it. Only an idle recorder's type is ever changed: a workout still being written to Health
    /// (`.finishing`) keeps its own. False when the recorder isn't idle afterwards.
    @MainActor
    private func prepareShortcutWorkout(_ sport: WorkoutSportType, on device: WorkoutShortcutStart.Device) -> Bool {
        switch device {
        case .ring:
            switch workoutManager.recordingState {
            case .finished, .error: workoutManager.reset()
            default: break
            }
            guard case .idle = workoutManager.recordingState else { return false }
            workoutManager.selectedSport = sport
        case .strap:
            strapWorkouts.endRecoveryForNewWorkout()   // a recovery window ends at a new start (82b)
            strapWorkouts.reset()   // acts on a finished summary or an error only
            guard strapWorkouts.state == .idle else { return false }
            strapWorkouts.selectedSport = sport
        }
        return true
    }

    /// Open the sheet a link held under the onboarding cover asked for (#258), once nothing is in
    /// its way; otherwise keep it pending for the next call.
    @MainActor
    private func replayPendingWorkoutLink() {
        guard let target = WorkoutLinkGate.replay(
            pending: pendingWorkoutLink,
            onboardingCompleted: UserDefaults.standard.bool(forKey: OnboardingView.completedKey),
            recoveryAlertShowing: workoutRecoveryAlertShowing) else { return }
        pendingWorkoutLink = nil
        openWorkoutSheet(target)
    }

    /// Look for a workout the previous process was running when it died and, if there is a
    /// defensible one, offer it back. No-op when there is no snapshot, when the snapshot describes
    /// nothing worth claiming, or when a workout is genuinely live in THIS process.
    @MainActor
    private func resolveOrphanedWorkoutSnapshot() {
        // Not while onboarding is up (review-256 F2): an alert raised under the cover dismissed it
        // through its binding and wrote the completion flag unseen. The cover's `onDismiss` runs this
        // again once it has finished dismissing; the snapshot is untouched until then.
        // Read fresh, not `onboardingCompleted` (review-256b N1): inside `onDismiss` that captured
        // value is stale, still false right after Skip/Done wrote the flag. And `onDismiss` also
        // fires on a forced dismissal (the deep-link launch) while the flag really is still false.
        guard UserDefaults.standard.bool(forKey: OnboardingView.completedKey) else { return }
        // A live session in this process owns the snapshot — never offer to "recover" a workout the
        // user is still recording. (`recordingState` is `.idle` at launch; this guard matters
        // because the snapshot outlives a Not-now answer and this runs on the launch task.)
        if case .idle = workoutManager.recordingState {} else { return }
        guard session?.workoutHolding != true else { return }

        switch WorkoutSessionManager.recoveryDecision(snapshot: WorkoutSessionManager.persistedSessionSnapshot) {
        case .nothingToRecover:
            return
        case .discard(let refusal):
            // Nothing defensible to save (no observed span, a future-dated snapshot from a clock
            // that moved backwards, or a workout the user deleted). Drop it silently — asking the
            // user about a workout we could not describe would be worse than saying nothing.
            ringLog.notice("workout: discarding orphaned session snapshot (\(refusal.rawValue, privacy: .public))")
            WorkoutSessionManager.clearSessionSnapshot()
        case .offer(let recovered):
            ringLog.notice("workout: offering an interrupted session back to the user")
            // A cold launch through `opencircuit://workout/active` (tapping a Live Activity the
            // dead process left on the Lock Screen) opens the workout sheet in the same run-loop
            // turn as this. SwiftUI will not reliably present a sheet and an alert at once, and the
            // sheet in that state is just the idle picker — so close it and let the alert be the
            // one thing on screen. Nothing is lost: the picker is one tap away afterwards.
            showWorkout = false
            recoverableWorkout = recovered
        }
    }

    /// The recovery alert's body. States the span the app can actually defend and — when the HR
    /// series died with the process — says so, rather than letting a save look richer than it is.
    private func recoveryMessage(_ recovered: RecoveredWorkout) -> String {
        let df = DateFormatter(); df.dateStyle = .none; df.timeStyle = .short
        let minutes = Int((recovered.durationSeconds / 60).rounded())
        let dayFmt = DateFormatter(); dayFmt.dateStyle = .medium; dayFmt.timeStyle = .none
        // Whole sentences (#397, decision 101a): the date, the span and the readings' sentence used to
        // be glued from fragments.
        let day = dayFmt.string(from: recovered.start)
        let (from, to) = (df.string(from: recovered.start), df.string(from: recovered.end))
        var text = String(localized: "OpenCircuit closed during a workout on \(day), \(from)–\(to) (\(String(minutes)) min).")
        // Honest about the ceiling: the end is the last moment we OBSERVED the session, so a
        // recovered workout can only ever be as long as, or shorter than, the real one.
        text += String(localized: " That end time is when the app last saw the workout running, so it may be short.")
        if recovered.hrSampleCount > 0 {
            let n = recovered.hrSampleCount
            text += recovered.activeKcal != nil ? PluralCopy.recoveredReadingsLostWithCalories(n)
                : PluralCopy.recoveredReadingsLost(n)
        } else {
            text += String(localized: " No heart-rate readings were captured before it stopped.")
        }
        return text
    }

    /// Pick up the "local history was reset" notice if the last-resort wipe left one (#243).
    /// Foreground only: a scene can connect while the app is still in the background, and that
    /// launch must neither show nor clear it. Not under onboarding either, for the reason
    /// `resolveOrphanedWorkoutSnapshot` gives (an alert raised under the cover dismisses it).
    /// Reading is not clearing: the flag goes only when the alert is dismissed, so a launch that
    /// never presents it does not lose it.
    @MainActor
    private func surfaceHistoryResetNotice() {
        guard historyResetNotice == nil,
              UserDefaults.standard.bool(forKey: OnboardingView.completedKey) else { return }
        historyResetNotice = HistoryResetNotice.pending(
            isBackground: UIApplication.shared.applicationState == .background)
    }

    @MainActor
    private func saveRecoverableWorkout() {
        guard let recovered = recoverableWorkout else { return }
        recoverableWorkout = nil
        // Its set log, if a saved workout ran on it, is kept and closed (#504, 132l).
        WorkoutRunCoordinator.shared.recoverySaved(device: .ring, start: recovered.start)
        // Clear the snapshot BEFORE the async write, not after: a second launch racing this one
        // must not be able to offer (and write) the same workout twice. A failed write is reported
        // to the log rather than re-armed — HealthKit rejecting a save is not a reason to keep
        // prompting on every launch.
        WorkoutSessionManager.clearSessionSnapshot()
        Task {
            // 84l: a store, so an indoor run's persisted readings land as a normal save's do.
            let saved = await workoutManager.saveRecoveredWorkout(recovered, store: LocalStore(modelContext))
            ringLog.notice("workout: recovered-session save to Health returned \(saved, privacy: .public)")
            if saved { workoutHistoryToken += 1 }
        }
    }

    @MainActor
    private func discardRecoverableWorkout() {
        // The workout is gone, and so is its set log (#504, 132l). Read before the snapshot is cleared:
        // the alert's binding may have cleared `recoverableWorkout` already.
        let start = recoverableWorkout?.start ?? WorkoutSessionManager.persistedSessionSnapshot?.startDate
        WorkoutRunCoordinator.shared.recoveryDiscarded(device: .ring, start: start)
        recoverableWorkout = nil
        WorkoutSessionManager.clearSessionSnapshot()
        workoutManager.discardPendingReadings()   // 84l: an indoor run's readings go with it
    }

    // MARK: - Today scores widget deep link (#398)

    /// A tap on a Today scores widget (#398): the dial's own screen, as the card's dial opens it.
    private func handleScoresLink(_ route: ScoresQuickLink.Route) {
        switch ScoresQuickLink.destination(route) {
        case .sleepTab:
            selectedTab = .sleep
        case let .today(stack):
            selectedTab = .today
            path = stack
        }
    }

    // MARK: - Headache quick-log deep link (#183)

    /// Handle `opencircuit://headache/log?when=…`, opened by the Control Centre / Lock Screen
    /// control (`WorkoutWidget/HeadacheLogControl.swift`).
    ///
    /// The row is STORED FIRST and the sheet is opened on it second. That order is the whole design:
    /// a headache label that isn't captured in the moment is usually never captured at all, so the
    /// user must not have to complete a form — or even keep the app open — for the label to exist.
    /// Correction is optional, and the entry stays fully editable and deletable from that sheet and
    /// from the history screen afterwards.
    ///
    /// Near-duplicates are handled by `HeadacheQuickLog.record`, which folds a second log within two
    /// hours into the existing entry rather than creating a second row for one headache. It also
    /// flips `HeadacheDefaults.enabled` on once the row is stored, so the log the user just wrote to
    /// is actually reachable in the UI.
    @MainActor
    private func handleQuickLogLink(_ url: URL) {
        guard let when = HeadacheQuickLink.parse(url) else { return }
        let store = LocalStore(modelContext)
        guard let outcome = try? HeadacheQuickLog.record(onset: when.resolvedOnset(),
                                                         severityRaw: nil, store: store) else {
            // The store write failed (it throws only on a SwiftData save error). Say nothing and
            // present nothing rather than opening a sheet on a row that isn't there.
            return
        }
        selectedTab = .today
        quickLogged = QuickLoggedHeadache(onset: outcome.onset)
    }

    /// The log sheet opened on a just-banked quick log, in EDIT mode — so the severity, the time
    /// (including the yesterday path's admitted noon placeholder), symptoms and notes are all one
    /// tap away, and "Delete this entry" is there for a mis-tap.
    @ViewBuilder
    private func quickLogCorrectionSheet(onset: Date) -> some View {
        // Re-fetched by its store key rather than captured, because the entry is a `@Model` and a
        // reference held in view state can outlive the row. The ±1 s window (not an equality fetch)
        // absorbs the sub-second round-trip a `Date` makes through the store's Double column; the
        // nearest match is taken rather than the first, so a neighbouring row can't be picked up
        // instead — though the two-hour merge rule means there should never be one that close.
        if let entry = (try? LocalStore(modelContext)
            .headacheEntries(from: onset.addingTimeInterval(-1), to: onset.addingTimeInterval(1)))?
            .min(by: { abs($0.onset.timeIntervalSince(onset)) < abs($1.onset.timeIntervalSince(onset)) }) {
            HeadacheLogSheet(editing: entry, onDelete: { deleteQuickLogged(onset: $0) }) { draft in
                try LocalStore(modelContext).saveHeadacheEntry(
                    onset: draft.onset, end: draft.end, severityRaw: draft.severityRaw,
                    symptoms: draft.symptoms, customSymptoms: draft.customSymptoms,
                    factors: draft.factors, notes: draft.notes,
                    originalOnset: draft.originalOnset)
            }
        }
    }

    /// Delete a quick-logged entry and any Apple Health sample it already wrote, so a mis-tap
    /// doesn't leave an orphan behind in Health. Mirrors `HeadacheSignalsView.delete`.
    @MainActor
    private func deleteQuickLogged(onset: Date) {
        // Drop the sheet's reference BEFORE destroying the row: the delete invalidates the model
        // object, and the re-render it triggers would otherwise re-read a deleted instance while
        // rebuilding the sheet (a SwiftData trap, not a graceful nil).
        quickLogged = nil
        let store = LocalStore(modelContext)
        let staleUUIDs = (try? store.deleteHeadacheEntry(onset: onset)) ?? []
        if !staleUUIDs.isEmpty {
            Task { await HealthKitWriter().deleteHeadacheSamples(uuidStrings: staleUUIDs) }
        }
    }

    // MARK: Pull-to-refresh

    /// Pull-to-refresh handler — mirrors the "Sync from ring" button (same guards), and holds the
    /// refresh control until the bounded history sync settles so the swipe reads as real work. If a
    /// ring is saved but not yet connected/ready, it kicks a reconnect + arms the one-shot sync (the
    /// same path as a foreground activation) instead of doing nothing.
    @MainActor
    private func forceSync() async {
        if !ringActive {
            // The Helio Strap (#215): the same pull-to-refresh, through its own session.
            guard let strap = helioSession, strap.ready else {
                handleForegroundActivation()
                return
            }
            strap.syncHistory(manual: true)
            for _ in 0 ..< 1_200 where strap.syncing {   // ~120 s cap, like the ring's hold below
                try? await Task.sleep(for: .milliseconds(100))
            }
            return
        }
        guard let session, session.ready else {
            // No live/ready session — try to (re)connect to a saved ring and arm a sync for when
            // the link comes up (no-op if there's no saved ring).
            handleForegroundActivation()
            return
        }
        // Respect the Sync button's guards: never fight a live read / in-flight sync. A silent ring
        // is NOT a guard (decision 111c): a manual drain is the best probe, it either brings data
        // (which clears the flag) or logs `noAck`.
        guard !session.syncing, !session.monitoring else { return }
        session.syncHistory(manual: true)   // user-initiated: bypass the overnight-quiet gate
        // `syncHistory()` latches `syncing` from inside its own Task, so wait briefly for it to
        // start, then hold until it finalizes. The drain now covers TWO channels (sleep 0x00 +
        // all-day 0x03), each with its own end-marker/quiet/tick-cap watchdog (which extends while the
        // ring is still streaming, so a big backlog can outlast the hold below), so the hold cap is
        // sized for both; a degraded sync that exceeds it just releases the spinner while the
        // remaining channel commits in the background (the flag-flip guard, so it can't hang forever).
        for _ in 0 ..< 20 {            // ~1 s: wait for the sync to latch on
            if session.syncing { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        for _ in 0 ..< 950 {           // ~95 s cap: hold until BOTH channels' drain finalizes
            if !session.syncing { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    // MARK: Foreground auto-refresh

    /// On foreground: reconnect by identifier (no scan) to the saved ring and ARM a single
    /// debounced history sync for when the link is ready. Conservative: skips entirely if
    /// there's no saved ring or the user is mid-measurement, and never loops.
    private func handleForegroundActivation() {
        if !ringActive {
            // The Helio Strap (#215): a standing reconnect to the saved strap, which syncs on connect.
            helio.setLocalStore(LocalStore(modelContext))
            // Decision 78f: a Sleep Focus end iOS didn't report is noticed on coming to the front; the
            // strap flush below waits for this read (78h N-1).
            SleepFocusDetection.startForegroundCheck()
            helio.reconnectFromForeground()   // decision 122b: a refused key may be tried again now
            return
        }
        guard scanner.hasSavedRing else { return }      // never connected — nothing to do
        if session?.monitoring == true { return }       // don't interrupt a live measurement
        scanner.reconnectKnownPeripheral()              // idempotent: no-op if already connected
        if session?.syncing != true { pendingAutoSync = true }
        // If the link is already up, kick the sync now; otherwise onChange(ready) will.
        if session?.ready == true { maybeAutoSyncOnReady() }
    }

    /// One-shot, debounced history sync once the link is `ready`. Only fires for an armed
    /// foreground activation (not a user Scan), and not while a sync/live read is running.
    /// `syncHistory()` is itself bounded (watchdog), and the descriptor stream refreshes
    /// steps/temp meanwhile — so this is a single bounded refresh, not a poll loop.
    private func maybeAutoSyncOnReady() {
        // `!session.workoutHolding`: don't fire a foreground-return history sync during an active
        // workout — it contends with the busy ring and can knock the `0x4e` sport stream off (#90).
        // `!WorkoutSessionManager.isWorkoutInProgressPersisted` (T6): also suppress off the DURABLE
        // app-side flag, which — unlike the in-memory `workoutHolding` — survives a crash-relaunch,
        // so the once-a-morning whole-night backlog drain can't take the link (`syncTask != nil`)
        // and starve a just-(re)started workout of native `0x4e` HR. Both `else { return }` misses
        // leave `pendingAutoSync` SET, so this is a RESCHEDULE (re-fired on workout end via the
        // `workoutHolding` onChange, or on the next `ready`), never a silent drop (#119 lane).
        guard pendingAutoSync, let session, session.ready,
              !session.monitoring, !session.syncing, !session.workoutHolding,
              !WorkoutSessionManager.isWorkoutInProgressPersisted else { return }
        // Throttle off the most recent of the in-memory open drain OR the PERSISTED last drain (#churn):
        // `lastForegroundSync` alone RESET on every app relaunch, so a fresh launch (or a background
        // relaunch on a ring reconnect) always re-synced — the "open the app → wait ~30 s before I can
        // start a workout" churn. The archive's `lastDrainAt` survives relaunch, so a reconnect/
        // relaunch within the interval of the last real drain is skipped. Decision 113c: only a drain
        // that really ran counts. `lastSuccessfulSync` is not read here: a background run whose drain
        // the overnight gate held still records one, and that held the morning's open back.
        // A drain that left detected workouts on the ring doesn't throttle the open that would fetch them.
        let drainedRecently = HistoryDrainCadence.foregroundSyncThrottled(lastDrainAt: session.lastHistoryDrainAt, lastOpenDrainAt: lastForegroundSync, now: Date(), interval: Self.autoSyncInterval)
        if session.openSyncThrottled(drainThrottled: drainedRecently, interval: Self.autoSyncInterval) {
            pendingAutoSync = false   // drained recently (this session OR a prior one) — skip the re-sync
            return
        }
        pendingAutoSync = false
        // Decision 113j-1: the window-bypassing open request only while the app is on screen right now;
        // a pending arm fired in the background (a background `ready`, the T6 launch task, a workout
        // ending while backgrounded) asks `.automatic` as before. The live state, never a cached one.
        if session.syncHistoryOnAppOpen(appInForeground: UIApplication.shared.applicationState != .background) { lastForegroundSync = Date() }
    }

    // MARK: Observability (#44)

    /// Re-read the persisted freshness timestamps into @State (UserDefaults writes don't publish
    /// to SwiftUI on their own).
    private func refreshObservability() {
        lastSyncAt = observability.lastSuccessfulSync
        lastHealthWriteAt = observability.lastHealthWrite
    }

    /// A history sync just finished — record its outcome so "Last successful sync" reflects
    /// manual/auto refreshes too, not only BGTask runs. Success = the session actually received
    /// frames on this connection. Labelled by where the app WAS when it finished (this runs from a
    /// SwiftUI `onChange`, which also fires while backgrounded). Reached ONLY through
    /// `SyncConclusionRule.concluded` (true → false): a fresh session appearing with no sync in
    /// flight (nil → false) is session lifecycle, not an outcome, and records nothing — it used to
    /// land one failed "session replaced" row per healthy background connect (and per overnight
    /// wake, whose drain the quiet gate holds before `syncing` ever flips).
    private func recordForegroundSync() {
        // Read the DRAIN TRACES, not live session state (#188). The old test was
        // `session?.lastFrameAt != nil`, and `lastFrameAt` is stamped by EVERY inbound frame and
        // never reset — so it is nil only on a brand-new `RingSession`. "no frames received"
        // therefore never meant "the ring stayed silent"; it meant "this session object is fresh",
        // i.e. a session swap. Both 2026-08-04 testers hit that row while the ring was actively
        // streaming a full night at them, which is precisely the misdirection that hid this bug.
        //
        // A drain that ran and found nothing is a SUCCESS (the periodic empty poll is the healthy
        // common case) — only "no drain ran at all" is a failure.
        let traces = session?.lastDrainTraces ?? []
        let pages = traces.reduce(0) { $0 + $1.page4CCount + $1.page47Count }
        let records = traces.reduce(0) { $0 + $1.recordsAdded }
        // Adoption is deliberately excluded from `recordsAdded`, so read it separately — otherwise a
        // drain that rescues a whole night off the unattributed buffer while pulling nothing new
        // logs "ring returned no history", which is the opposite of what happened (#188).
        let adopted = session?.lastAdoptedRecordCount ?? 0
        let ranADrain = !traces.isEmpty
        var detail: String
        if !ranADrain {
            detail = "session replaced — no drain ran"   // i18n: machine (sync-outcome detail for the activity log)
        } else if pages > 0 || records > 0 || adopted > 0 {
            detail = "synced from ring — \(records) epochs, \(pages) pages"   // i18n: machine (sync-outcome detail for the activity log)
            if adopted > 0 { detail += " (+\(adopted) adopted)" }   // i18n: machine (sync-outcome detail for the activity log)
        } else {
            detail = "ring returned no history ("   // i18n: machine (sync-outcome detail for the activity log)
                + traces.map { "\($0.label)=\($0.outcome.rawValue)" }.joined(separator: " ") + ")"
        }
        if traces.contains(where: \.openedOntoLiveStream) {
            detail += " — opened onto a live stream"   // i18n: machine (sync-outcome detail for the activity log)
        }
        if let anomalies = session?.lastSyncAnomalies, !anomalies.isEmpty {
            detail += " — anomaly: \(anomalies.map(\.rawValue).joined(separator: ", "))"   // i18n: machine (sync-outcome detail for the activity log)
        }
        let kind: TaskRecord.Kind = UIApplication.shared.applicationState == .active
            ? .foreground : .backgroundSync
        observability.recordSyncOutcome(kind: kind, success: ranADrain, detail: detail)
        refreshObservability()
    }

    /// #129: re-prompt an ALREADY-authorized user for a newly-added writable HealthKit type.
    ///
    /// Every `requestAuthorization` call site is gated on `!healthAuthorized`, so a user who upgrades
    /// to a build that adds a writable type — e.g. skin temp's switch from `.basalBodyTemperature` to
    /// `.bodyTemperature` — is never asked for it. The new type stays `.notDetermined`, which means its
    /// writes silently fail AND it never appears in Health's Data Access screen (so it can't even be
    /// toggled on manually). When `statusForAuthorizationRequest` still reports the set as requestable
    /// (a `.notDetermined` type remains), re-run `requestAuthorization` so iOS prompts for JUST the new
    /// type and registers it. Self-limiting: once the user answers, the type is determined and
    /// `authorizationPromptAvailable()` flips false, so this never re-fires (a decline lands the type in
    /// the `.sharingDenied` "not reaching Health" banner instead). Uses the existing `allTypes` set,
    /// which deliberately excludes the non-shareable correlation types (#121/#128) — no new auth-crash risk.
    ///
    /// THIS IS ALSO THE HEAL FOR THE BUILD-50 WORKOUT PERMISSION LOOP, and it needed no new code:
    /// that loop left `HKWorkoutType`/`HKSeriesType` SHARE back at `.notDetermined` (deduced in
    /// `HealthKitWriter.authorizationReadTypes`), both are in `allTypes`, so the existing probe
    /// already reports `.shouldRequest` and this re-asks for exactly those rows. What the branch
    /// removed — the second, `toShare: []` request in `WorkoutHistoryReader` — is what could undo
    /// the grant afterwards; with it gone, the answer sticks.
    ///
    /// THIS IS ALSO HOW A READ-HALF ADDITION REACHES EXISTING INSTALLS. Workout READ joined
    /// `authorizationReadTypes` (the strap inbox's dedupe against OTHER apps' workouts — the long
    /// note there has the build-50 history and the owner's decision), and the probe passes the read
    /// set by name, so an install that authorized under the old sets reports `.shouldRequest`
    /// exactly once: this reconcile runs the one request, iOS shows just the new Workouts read row,
    /// and the answer — either answer — flips the probe to `.unnecessary` for good. No other type
    /// changed, so that one row is the whole sheet.
    ///
    /// ⚠️ UNVERIFIED ON DEVICE. That this fires once and then goes quiet is a code trace plus the
    /// `.notDetermined` deduction, not an observation — `HKHealthStore` is not mockable and the
    /// simulator reports every type `.notDetermined`. The falsifying check is step E of the lane's
    /// device script: if a Health sheet returns on the SECOND cold launch after answering it, this
    /// path is looping and the deduction is wrong.
    @MainActor
    private func reconcileNewlyAuthorizableShareTypes() async {
        guard await health.authorizationPromptAvailable() == true else { return }
        try? await health.requestAuthorization()
        healthAuthorized = health.isShareAuthorized
        refreshHealthShareState()
    }

    /// Foreground alert evaluation with a LIVE battery reading (the background path can't see
    /// battery once its session is torn down) and a fresh Health-auth probe (so a revocation made
    /// in Settings while we were away is caught). Latches "ever authorized" so an auth-lost alert
    /// can be told apart from a user who simply never opted into Health.
    private func evaluateForegroundAlerts() {
        let wasAuthorized = healthAuthorized
        let authorized = health.isShareAuthorized
        healthAuthorized = authorized
        refreshHealthShareState()   // a partial grant or a toggle flipped in Health while away (#132/#135)
        if authorized {
            observability.markHealthEverAuthorized()
            healthPromptExhausted = false
            // The user just enabled OpenCircuit in the Health app and came back (the only way
            // authorization flips on outside the button) — backfill the whole store now so
            // Health fills in immediately rather than on the next sync.
            if !wasAuthorized { flushHealth() }
        } else {
            Task { healthPromptExhausted = (await health.authorizationPromptAvailable()) == false }
        }
        let battery = session?.batteryPercent
        // ⚠️ THE `notRecording` DETECTOR IS DELIBERATELY NOT WIRED HERE — see `EpochRecordingHealth`.
        // Adversarial review proved the inputs available at this call site cannot support it: the
        // `.heartRate` cursor is WORN-evidence (an unworn epoch decodes no HR at all) and the
        // overnight-quiet gate suppresses drains for 8-10 h by design while the keepalive keeps the
        // ring "answering" — so it would have fired on a healthy ring every morning, and whenever the
        // ring sat off-finger beside the phone. It needs DRAIN OUTCOMES, not sample cursors.
        // `evaluate` defaults `recording:` to `.recording`, so omitting it keeps the alert inert.
        Task { await LocalAlertCenter().evaluate(batteryPercent: battery, healthAuthorized: authorized) }
        evaluateHealthAlerts()
        // Pre-sync pass: wear + bedtime only. The sedentary rule is deferred to the post-sync
        // handler so it never fires on a stale `lastActivityAt` right after activity (#145).
        evaluateReminders(includeSedentary: false)
    }

    /// Evaluate the app-side reminders (#84: sedentary / wear / bedtime) against the current
    /// session and persisted UserDefaults state, routing survivors through the shared notification
    /// engine (quiet hours + anti-spam backoff). `includeSedentary` is `false` on the pre-sync
    /// scene-active pass so the move reminder never fires on a stale `lastActivityAt` (#145); it is
    /// evaluated with `true` only after a foreground sync lands fresh step data. Wear + bedtime run
    /// on every pass since they don't depend on fresh steps.
    private func evaluateReminders(includeSedentary: Bool) {
        // The sedentary and wear reminders read the ring's own live signals (its descriptor stream,
        // its saved-ring list, its last-frame stamp), so with the Helio Strap chosen they would judge
        // a device that isn't worn: ring only (#215). The bedtime reminder is the wearer's own
        // schedule and runs for either device (review-224 S4).
        let d = UserDefaults.standard
        SleepScheduleDefaults.register(d)
        let bedMinutes  = d.integer(forKey: SleepScheduleDefaults.bedMinutes)
        let wakeMinutes = d.integer(forKey: SleepScheduleDefaults.wakeMinutes)
        let sleepEnabled = d.bool(forKey: SleepScheduleDefaults.enabled)
        let s = session                     // nil with the strap chosen
        let ringReminders = ringActive
        // The wear reminder needs the store for its worn-evidence input (newest HR device
        // timestamp). Built here on the main actor, like `evaluateHealthAlerts` does.
        let store = LocalStore(modelContext)
        Task {
            await HealthNotificationCenter().evaluateReminders(
                session: s,
                sleepBedMinutes: bedMinutes,
                sleepWakeMinutes: wakeMinutes,
                sleepEnabled: sleepEnabled,
                includeSedentary: includeSedentary,
                ringReminders: ringReminders,
                store: store)
        }
    }

    /// Evaluate the user's body-vital alert rules (#73 high-HR / low-SpO2 / elevated-HR-while-inactive
    /// and #85 skin-temp / fever) against the latest stored + just-synced readings, posting any that
    /// cross a threshold through the ONE shared notification engine (quiet hours + anti-spam backoff).
    private func evaluateHealthAlerts() {
        let store = LocalStore(modelContext)
        let s = session
        Task { await HealthNotificationCenter().evaluate(store: store, session: s) }
    }

    // MARK: Connection

    private var connectionCard: some View {
        card {
            HStack(spacing: 8) {
                Circle().fill(connected ? .green : .secondary).frame(width: 10, height: 10)
                Text(statusText).font(.subheadline.weight(.medium))
                // Top-of-screen freshness cue so opening the app reads as "updating" without
                // scrolling to the sync card. Shows while the foreground auto-refresh (or a
                // manual sync) is pulling fresh data.
                if session?.syncing == true {
                    ProgressView().controlSize(.small)
                    Text("Updating…").font(.caption).foregroundStyle(.secondary)
                } else if session?.autoMeasuring == true {
                    ProgressView().controlSize(.small)
                    Text("Recording vitals…").font(.caption).foregroundStyle(.secondary)
                } else if session?.userMeasuring == true, session?.livePreparing == true {
                    // User-initiated: draining the history backlog before live mode starts (#55).
                    ProgressView().controlSize(.small)
                    Text("Preparing…").font(.caption).foregroundStyle(.secondary)
                } else if userMeasureInProgress {
                    // Polling — sensor warming up; no raw byte shown (#55).
                    ProgressView().controlSize(.small)
                    Text(measureStatusText).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                // Ring battery (a device stat, not a body vital) sits with the connection. When
                // no 0x10/0x87 descriptor has arrived recently, gray it and show "as of Xm ago"
                // so a minutes-old % doesn't read as current (#36 / #57). Uses the dedicated
                // battery-freshness window (batteryStale, ~120 s) rather than the broader
                // liveReadingsStale (360 s) — battery updates only on descriptor frames, not
                // the 2-s live-HR polls that keep liveReadingsStale fresh during monitoring.
                if let b = session?.batteryPercent {
                    let stale = session?.batteryStale == true   // (#57) dedicated battery freshness
                    let charging = session?.charging == true     // (#61) decoded [2]==0x04, definite
                    VStack(alignment: .trailing, spacing: 0) {
                        // Charging (#61): green % + ⚡ — takes precedence over stale/low-battery red
                        // (a charging frame is by definition fresh, and "low but charging" reads green).
                        HStack(spacing: 3) {
                            Image(systemName: batteryIcon(b))
                            Text("\(b)%")
                            if charging { Image(systemName: "bolt.fill").font(.caption2) }
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(charging ? AnyShapeStyle(Color.green)
                                         : stale ? AnyShapeStyle(.tertiary)
                                         : AnyShapeStyle(b <= 20 ? Color.red : Color.secondary))
                        if let asOf = batteryAsOf {
                            Text(asOf).font(.caption2).foregroundStyle(.tertiary)
                        }
                        // Time-to-FULL (#61) while charging: needs the rising charge slope, so it
                        // shows "estimating…" for the first ~2 pp of a charge, then "~Xh to full".
                        if charging {
                            if b >= 100 {
                                Text("Full").font(.caption2).foregroundStyle(.tertiary)
                            } else if let ttf = BatteryTTE.timeToFull(session?.batteryChargeSamples ?? []),
                                      ttf > 0 {
                                Text("~\(tteString(ttf)) to full")
                                    .font(.caption2).foregroundStyle(.tertiary)
                            } else {
                                Text("estimating time to full…")
                                    .font(.caption2).foregroundStyle(.tertiary)
                            }
                        }
                        // Time-to-empty (#86): shown whenever discharging. With the persisted
                        // history it's available almost always; right after a charge (no discharge
                        // slope yet) it shows "estimating…" until ~2 pp have drained. Suppressed
                        // while charging (decoded byte or rising-% inference) and when stale.
                        if session?.charging != true, session?.inferredCharging != true, !stale {
                            if let samples = session?.batteryTTESamples,
                               let tte = BatteryTTE.timeToEmpty(samples) {
                                Text("~\(tteString(tte)) left")
                                    .font(.caption2).foregroundStyle(.tertiary)
                            } else {
                                Text("estimating time left…")
                                    .font(.caption2).foregroundStyle(.tertiary)
                            }
                        }
                        // Charging-case battery (#89): shown only while the ring is docked in the
                        // case (the decoded [17] byte). ⚡ when the case itself is charging.
                        if let cs = session?.caseBattery {
                            HStack(spacing: 2) {
                                Image(systemName: "suitcase.fill").font(.caption2)
                                Text("Case \(cs.percent)%").font(.caption2)
                                if cs.isCharging { Image(systemName: "bolt.fill").font(.caption2) }
                            }
                            .foregroundStyle(cs.isCharging ? AnyShapeStyle(Color.green) : AnyShapeStyle(.tertiary))
                        }
                    }
                }
            }
            // Link up + subscribed but the ring sends only status replies, no data (#54). The
            // official app is NOT the fix — a never-activated ring streams on our SM3 auth alone
            // (#106, confirmed out-of-box on Gen 3 FR05.005) — so point at the real causes
            // (off-wrist / another app holding the ring) instead of spinning forever.
            if connected, session?.notStreaming == true { notStreamingHint }
            // Silent, but only because the ring is tracking its own activity (#442, decision 111b):
            // a neutral line, not the warning.
            if connected, session?.notStreaming != true, session?.ringActivityQuiet == true { ringActivityQuietHint }
            // Connected + streaming, but the ring is on the charger (#61, confirmed byte) or reads
            // off-wrist (#56, estimated) — surface it instead of silently backing the auto-measure
            // off. notStreaming takes precedence (a silent ring's wear state is meaningless),
            // and we hide it during an active measurement so it can't contradict the "measuring" cue.
            if connected, session?.notStreaming != true, session?.ringActivityQuiet != true,
               session?.monitoring != true,
               session?.charging == true || session?.appearsNotWorn == true {
                notWornHint
            }
            // User-initiated measure timed out without locking a reading. Persists until the
            // user taps Measure again (which clears it naturally). (#55)
            if session?.userMeasureFailed == true { measureFailedHint }
            recorderStallNotice
            if !connected {
                switch scanner.state {
                case .scanning:
                    // >1 ring nearby on a fresh scan → let the user pick; otherwise we're still
                    // looking (a lone ring auto-connects after a short settle).
                    if scanner.discovered.count > 1 {
                        ringPicker
                    } else {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Searching for ring…")
                                .font(.subheadline).foregroundStyle(.secondary)
                            Spacer()
                            Button("Cancel") { scanner.cancelScan() }.font(.subheadline)
                        }
                    }
                case .connecting:
                    // The status line above already says "Connecting…" (or, after repeated failures,
                    // "Ring unreachable — reconnecting automatically"). A pending connect has no
                    // timeout, so give the user an escape hatch. Cancel is now STICKY (#140): it calls
                    // forgetActiveRing() so hasSavedRing → false and the foreground auto-refresh won't
                    // silently re-arm the reconnect (the old disconnect() left it re-armable). When the
                    // reconnect has stalled, relabel it "Stop reconnecting" to match the calmer status.
                    HStack {
                        Spacer()
                        Button(scanner.reconnectStalled ? String(localized: "Stop Reconnecting") : String(localized: "Cancel")) {
                            scanner.forgetActiveRing()
                        }.font(.subheadline)
                    }
                case .noRingFound:
                    noRingFoundCard   // #139: terminal, actionable "no ring found" with hints
                default:
                    // .idle / .poweredOff / .unauthorized — the actionable connect control depends on
                    // whether Bluetooth is usable RIGHT NOW (#134), not just the scanner's own state,
                    // so a tap gives feedback instead of a silent no-op when BT is off/denied/ungranted.
                    connectControl
                }
            }
        }
        // iOS exposes no programmatic Bluetooth toggle, so the "Turn on Bluetooth" control explains
        // where to enable it and (optionally) deep-links to Settings, rather than doing nothing (#134).
        .alert("Bluetooth Is Off", isPresented: $showBluetoothOffAlert) {
            Button("Open Settings") { openURL(Self.settingsURL) }
            Button("OK", role: .cancel) {}
        } message: {
            Text("Turn Bluetooth on in Control Center or Settings, then tap Scan & Connect.")
        }
    }

    // MARK: Connect control (#134/#139) — the actionable button(s) shown when not connected

    /// The connect control shown when no ring is connected and we're not mid-scan/connect. Switches on
    /// the live Bluetooth availability (#134) so the user gets a real next step — a system prompt, a
    /// Settings deep-link, or an explainer — instead of a silent no-op. `.ready`/`.notDetermined` both
    /// route through `scanner.start()`: it lazily creates the central (firing the system prompt on
    /// first use, #142) and the pending-scan path runs the scan once Bluetooth reports `.poweredOn`.
    @ViewBuilder
    private var connectControl: some View {
        switch scanner.btAvailability {
        case .ready, .notDetermined:
            scanButton
        case .poweredOff:
            Button {
                showBluetoothOffAlert = true
            } label: {
                Label("Turn On Bluetooth", systemImage: "dot.radiowaves.left.and.right")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
        case .denied:
            VStack(spacing: 6) {
                Button {
                    openURL(Self.settingsURL)
                } label: {
                    Label("Allow Bluetooth in Settings", systemImage: "gear")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                Text("OpenCircuit needs Bluetooth to find your ring. Enable it in Settings ▸ OpenCircuit ▸ Bluetooth, then come back and tap Scan & Connect.")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// The standard "Scan & connect" button. Extracted so the availability switch above can reuse it
    /// for both `.ready` and `.notDetermined` (a first-run tap creates the central and prompts).
    private var scanButton: some View {
        Button {
            scanner.start()
        } label: {
            Label("Scan & Connect", systemImage: "dot.radiowaves.left.and.right")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
    }

    /// Terminal "no ring found" card (#139): a scan that turned up nothing is now an actionable dead
    /// end — headline + product-accurate hints + a prominent "Search again" — instead of silently
    /// reverting to "Ready". BT-off/denied is handled earlier by the availability branches, so this
    /// copy assumes Bluetooth is fine and points at the real culprits (charging case / official app /
    /// range).
    private var noRingFoundCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("No ring found").font(.subheadline.weight(.medium))
            VStack(alignment: .leading, spacing: 4) {
                noRingHint(String(localized: "Take the ring out of its charging case and put it on."))
                noRingHint(String(localized: "Close the official RingConn app — it can hold the Bluetooth connection (only one app can connect to the ring at a time)."))
                noRingHint(String(localized: "Keep the ring within a few feet of your phone."))
                if scanner.hasSavedRing {
                    noRingHint(String(localized: "A ring you’ve paired before reconnects automatically once it’s back in range."))
                }
            }
            Button {
                scanner.start()
            } label: {
                Label("Search Again", systemImage: "arrow.clockwise")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// One bulleted hint row for the no-ring-found card.
    private func noRingHint(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "circle.fill").font(.system(size: 5)).foregroundStyle(.tertiary)
                .padding(.top, 6)
            Text(text).font(.caption).foregroundStyle(.secondary)
        }
    }

    /// App-settings deep link (`UIApplication.openSettingsURLString`) — the app's own Settings page,
    /// which exposes its Bluetooth permission toggle. iOS doesn't allow deep-linking straight to the
    /// system BT switch, so the poweredOff alert also mentions Control Center. (#134)
    private static let settingsURL = URL(string: UIApplication.openSettingsURLString)!

    /// The ring list shown on the dashboard when a fresh "Scan & connect" finds more than one ring.
    /// (Switching rings later uses the dedicated picker sheet in Device Info.) Tapping a row connects
    /// to that ring and makes it active. The "Last used" badge marks the previously active ring; rows
    /// are ordered active-first, then by name (a stable key), with a per-row signal glyph for proximity.
    private var ringPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(scanner.choosingRing ? String(localized: "Choose a ring") : String(localized: "Multiple rings found — pick one"))
                .font(.subheadline.weight(.medium))
            ForEach(sortedDiscoveredRings) { ring in
                Button {
                    scanner.connect(to: ring.id)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "dot.radiowaves.left.and.right")
                        VStack(alignment: .leading, spacing: 1) {
                            Text(ring.name.isEmpty ? "RingConn" : ring.name)
                                .font(.subheadline.weight(.medium))
                            if ring.id.uuidString == scanner.activeRingID {
                                Text("Last used").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Image(systemName: "antenna.radiowaves.left.and.right")
                            .foregroundStyle(signalStyle(ring.rssi))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.08)))
            }
            Button("Cancel") { scanner.cancelScan() }.font(.subheadline)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Discovered rings ordered for the picker: the active/last-used ring first, then by NAME. A
    /// stable key (not live RSSI) is deliberate — sorting by RSSI made rows jump several times a
    /// second as advertisements refreshed. The per-row signal glyph still conveys proximity.
    private var sortedDiscoveredRings: [RingScanner.DiscoveredRing] {
        scanner.discovered.sorted { lhs, rhs in
            let lActive = lhs.id.uuidString == scanner.activeRingID
            let rActive = rhs.id.uuidString == scanner.activeRingID
            if lActive != rActive { return lActive }
            if lhs.name != rhs.name { return lhs.name < rhs.name }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    /// RSSI is negative dBm; closer to 0 = stronger. Fade the signal glyph by proximity so the user
    /// can tell which physical ring is nearest.
    private func signalStyle(_ rssi: Int) -> some ShapeStyle {
        if rssi > -65 { return AnyShapeStyle(.primary) }
        if rssi > -80 { return AnyShapeStyle(.secondary) }
        return AnyShapeStyle(.tertiary)
    }

    /// Shown when `RingSession.notStreaming` — the ring is connected but not delivering data (#54).
    /// The copy no longer tells users to "activate" in the official app: #106 confirmed a ring that
    /// had never been signed into the official app streams on our SM3 auth alone, and the same
    /// tester saw this banner appear transiently and clear on its own.
    private var notStreamingHint: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Ring isn't streaming").font(.subheadline.weight(.medium))
                Text("Connected, but the ring hasn't sent data yet. Check that it's on your finger and off the charger, and fully close the official RingConn app if it's running — only one app can connect to the ring at a time. This often clears on the next reconnect.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.12)))
    }

    /// Shown when the ring is silent because it is tracking an activity of its own (#442, decision
    /// 111b): neutral info, no warning colour. Manual Sync stays available.
    private var ringActivityQuietHint: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle").foregroundStyle(.secondary)
            Text("The ring is tracking an activity, so it sends less until that ends. Your data catches up afterwards.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Shown when the ring is on the charger or reads off-wrist (auto-measure paused; manual
    /// Measure/Sync are never blocked). When the decoded charging byte confirms the charger
    /// (#61, `RingSession.charging`) the copy is definite; otherwise it's the off-wrist proxy
    /// (auto-measures that never lock + a cold skin-temp reading, #56), labelled an estimate.
    private var notWornHint: some View {
        let onCharger = session?.charging == true
        return HStack(spacing: 6) {
            Image(systemName: onCharger ? "bolt.circle" : "pause.circle")
                .foregroundStyle(.secondary)
            Text(onCharger
                 ? String(localized: "Ring is on the charger — auto-measure paused")
                 : String(localized: "Ring may not be on your finger — auto-measure paused"))
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A user (non-auto) measurement that's converging but hasn't locked yet — covers both HR
    /// and SpO₂ modes. Only true AFTER the preparing (drain) phase so "Preparing…" and
    /// "Measuring…" are distinct states in the connection-card header. (#55)
    private var userMeasureInProgress: Bool {
        session?.userMeasuring == true
            && session?.monitoring == true
            && session?.livePreparing == false
            && (session?.liveMode == .hr ? session?.liveHR == nil : session?.liveSpO2 == nil)
    }
    /// Status copy for the polling phase of a user-initiated measure. No raw byte shown —
    /// the warmup byte value is a low-level sentinel that reads as noise to the user. Instead,
    /// "Hold still" when frames are arriving (liveHRWarmup != nil) proves contact without
    /// exposing internals; a plain "Measuring" covers SpO₂ and the no-frame case. (#55)
    private var measureStatusText: String {
        if session?.liveMode == .hr {
            if session?.liveHRWarmup != nil { return String(localized: "Hold still — getting a reading") }
            return String(localized: "Measuring heart rate…")
        }
        return String(localized: "Measuring SpO₂…")
    }
    /// Inline failure banner: shown when a user-initiated measure timed out without a lock.
    /// Styled like `notStreamingHint` (orange, inside the connection card) for visual consistency.
    /// Dismissed naturally when the user taps Measure again. (#55)
    private var measureFailedHint: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Reading timed out").font(.subheadline.weight(.medium))
                Text(session?.userMeasureFailedMessage
                     ?? String(localized: "Couldn't get a reading — make sure the ring is worn snugly and not on the charger, then hold still."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.12)))
    }

    /// "as of Xm ago" for the connection-header battery, shown once the battery reading goes
    /// stale (#36 / #57). Anchored to `batteryFetchedAt` (the last 0x10/0x87 descriptor that
    /// carried a valid %) rather than `lastFrameAt` (any frame), so a 2-s HR poll doesn't
    /// keep the timestamp artificially fresh while the actual battery reading is minutes old.
    private var batteryAsOf: String? {
        guard session?.batteryStale == true, let at = session?.batteryFetchedAt else { return nil }
        return String(localized: "as of ") + Self.rel.localizedString(for: at, relativeTo: Date())
    }

    private static let rel: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter(); f.unitsStyle = .abbreviated; return f
    }()

    /// Human-readable battery time-to-empty string (#86): "Xh Ym" or just "Xm" for < 1 h.
    private func tteString(_ tte: TimeInterval) -> String {
        let totalMin = Int(tte / 60)
        let d = totalMin / 1440
        let h = (totalMin % 1440) / 60
        let m = totalMin % 60
        if d > 0 { return h > 0 ? String(localized: "\(String(d))d \(String(h))h") : String(localized: "\(String(d))d") }
        if h > 0 { return m > 0 ? String(localized: "\(String(h))h \(String(m))m") : String(localized: "\(String(h))h") }
        return String(localized: "\(String(max(totalMin, 1)))m")
    }

    /// SF Symbol for the ring's battery level.
    private func batteryIcon(_ pct: Int) -> String {
        switch pct {
        case ..<13: return "battery.0percent"
        case ..<38: return "battery.25percent"
        case ..<63: return "battery.50percent"
        case ..<88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }

    // MARK: Recorder stall (shown in the ring's connection card)

    /// A stale archive and repeated completed drains justify reporting the last history we received.
    @ViewBuilder
    private var recorderStallNotice: some View {
        if case .stalled(let since) = recorderStallVerdict {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Latest ring history is from \(since, format: .dateTime.hour().minute())")
                        .font(.caption.weight(.semibold))
                    Text("Syncing returned no newer history.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .padding(.bottom, 8)
        }
    }

    /// Evidence for `recorderStallNotice`, read from the per-ring archive store the drain path
    /// writes (`noteEpochDrain`). Both inputs are persisted, so the verdict survives the
    /// reconnects a stalled ring tends to produce.
    private var recorderStallVerdict: RecorderStall.Verdict {
        guard let session else { return .recording }
        let evidence = session.recorderStallEvidence
        return RecorderStall.verdict(newestEpochAt: evidence.headAt,
                                     completedDrainsSinceHeadMoved: evidence.unmovedDrains,
                                     isCharging: session.charging || session.inferredCharging)
    }

    /// Vitals Status (#72): compares the latest day's resting HR / overnight SpO₂ / overnight HRV /
    /// skin temp to the user's PERSONAL 7–30 day baseline and surfaces normal / watch / anomaly with
    /// the contributing signals (incl. suspected fever). Display only: the report is Today's one
    /// computation (`TodayVitalsRunner` on `todayTab`), so the card's row being built or not changes nothing.
    private var vitalsStatusCard: some View {
        VitalsStatusCardView(report: todayVitals.report)
    }

    /// Dedicated, always-visible sleep section below vitals. Reads the persisted nightly summary
    /// so the most recent night stays on screen all day — across reconnects and syncs — and
    /// reflects a just-finished sync instantly via the live staged segments. (See SleepCardView.)
    private var sleepCard: some View {
        // Sleep edits and naps are the ring's (its epoch archive proves coverage, and naps route
        // through its scanner): with the Helio Strap chosen they are hidden, not left broken (#215).
        // A night the other device keeps is never shown as the ring's reading (review-224c S-3).
        SleepCardView(liveSegments: SleepCardView.liveSegments(session?.stagedSegments ?? [],
                                                              outcome: session?.lastSleepPersistOutcome),
                      liveEpochCoverage: session?.stagedEpochCoverage,
                      lastSyncAt: lastSyncAt,
                      mirrorsSleepToHealth: mirrorsSleepToHealth,
                      sleepPersistOutcome: session?.lastSleepPersistOutcome,
                      onEditSleep: !ringActive ? nil : { night, times, uiCoverage in
                          await session?.applySleepEdit(night: night, times: times,
                                                        uiCoverage: uiCoverage) ?? nil
                      },
                      // Same helper `applySleepEdit` validates against, so the picker's range and
                      // the server-side check are computed from one place (#188 fallout).
                      sleepEditDataCoverage: !ringActive ? nil : { onset, wake in
                          session?.sleepEditDataCoverage(recordedOnset: onset, recordedWake: wake)
                      },
                      onNap: !ringActive ? nil : { originalStart, window in
                          // Through the scanner, not session — nap add/edit works offline (no ring needed).
                          await scanner.applyNapEdit(originalStart: originalStart, window: window)
                      })
    }

    /// Workout session card — taps through to WorkoutView (#75/#179). Detected bouts take priority
    /// so the two-day review window is visible without hiding manual workout recording.
    private var workoutCard: some View {
        Button {
            showWorkout = true
        } label: {
            card {
                HStack(spacing: 8) {
                    Image(systemName: "figure.run").foregroundStyle(.blue)
                    Text("WORKOUT")
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption).foregroundStyle(.tertiary)
                }
                // An IN-APP way back to a running session. The Live Activity's `widgetURL` is the
                // lock-screen route; this is the one for a user who is already in the app, and it
                // is why closing the workout sheet is now safe rather than a way to lose the
                // recording (tester report 2026-08-29).
                if workoutIsRecording {
                    Label("Recording \(workoutManager.selectedSport.displayName) — tap to open",
                          systemImage: "record.circle")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(.red)
                } else if let count = session?.automaticWorkoutCandidates.count, count > 0 {
                    Label("\(count) workouts ready to review", systemImage: "sparkles")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(.blue)
                } else {
                    Text("Record a workout with heart-rate zones and an outdoor GPS route")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $showWorkout, onDismiss: {
            // Re-query Health so a workout the user just finished appears in the list below. The
            // sheet closing no longer ends anything — see the ownership note on `workoutManager`.
            workoutHistoryToken += 1
            // A TERMINAL state must not outlive the sheet that displayed it. The summary and the
            // error screen are cleared by their own "Done"/"Dismiss" buttons, which is all a
            // per-sheet `@State` manager ever needed — it was rebuilt on the next presentation.
            // Now that the manager lives for the app's lifetime, swiping the summary away instead
            // of tapping Done would strand `recordingState` on `.finished` forever: re-opening the
            // workout card would show the PREVIOUS workout's summary and there would be no way to
            // reach the sport picker. Reset only `.finished`/`.error` — never `.starting`,
            // `.active` or `.finishing`, which is the whole point of the ownership move.
            switch workoutManager.recordingState {
            case .finished, .error: workoutManager.reset()
            default: break
            }
        }) {
            WorkoutView(session: session, manager: workoutManager)
        }
    }

    /// True while the app-owned session is starting or active.
    private var workoutIsRecording: Bool {
        switch workoutManager.recordingState {
        case .starting, .active: return true
        default: return false
        }
    }

    /// Cycle calendar nav card — taps through to CycleCalendarView (#78).
    /// Only rendered when `womensHealthEnabled` (settings toggle). All predictions
    /// are labeled as estimates in the destination view.
    private var cycleCalendarCard: some View {
        Button {
            path.append(.cycle)
        } label: {
            card {
                HStack(spacing: 8) {
                    Image(systemName: "calendar.badge.clock").foregroundStyle(.pink)
                    Text("CYCLE CALENDAR")
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption).foregroundStyle(.tertiary)
                }
                Text("Log periods, view predictions, fertile window (estimates only)")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
    }

    /// Headache log nav card — taps through to HeadacheSignalsView. Only rendered when
    /// `headacheEnabled` (settings toggle). Phase 1 is a LOG: the user records headaches they
    /// actually had and they mirror into Apple Health. Nothing on this route detects, scores or
    /// predicts a headache, so the card carries no claim of its own — `HeadacheCardView` draws its
    /// own surface (as `VitalsStatusCardView` does) rather than being wrapped in `card { }` here.
    private var headacheCard: some View {
        // Deliberately NOT wrapped in an outer `Button` the way `cycleCalendarCard` is: this card
        // carries its own controls ("Log a headache", the Apple Health import prompt), and a Button
        // nested inside another Button's label does not receive its own taps — the outer hit area
        // swallows them, which would break the feature's primary action. The card takes the push as
        // a closure instead and drives it from its own header button.
        HeadacheCardView(onOpenDetail: { path.append(.headache) })
    }

    /// Calories on the home page. Headline is today's estimated burn; secondary lines break out
    /// resting BMR + active energy so the app stays honest about derived calories.
    private var caloriesCard: some View {
        card { CaloriesCardView() }
    }

    // MARK: Sync + Health

    /// Prominent "is this thing actually working?" line (#44): when we last pulled from the ring
    /// and when we last wrote to Apple Health, tapping through to the full background-activity log.
    private var freshnessRow: some View {
        Button {
            path.append(.activityLog)
        } label: {
            HStack(spacing: 16) {
                freshnessStat(String(localized: "Last sync"), lastSyncAt)
                Divider().frame(height: 30)
                freshnessStat(String(localized: "Saved to Health"), lastHealthWriteAt)
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }
        }
        .buttonStyle(.plain)
    }

    private func freshnessStat(_ label: String, _ date: Date?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            Text(date.map { Self.rel.localizedString(for: $0, relativeTo: Date()) } ?? String(localized: "Never"))
                .font(.subheadline.weight(.medium))
                .foregroundStyle(date == nil ? .secondary : .primary)
        }
    }

    private var syncCard: some View {
        card {
            HStack {
                Text("History & Sleep").font(.headline)
                Spacer()
                if session?.syncing == true { ProgressView() }
            }
            freshnessRow
            Divider()
            // Ring only: the Helio Strap's "Sync now" is on its own card (#215).
            if ringActive {
            Button {
                session?.syncHistory(manual: true)   // user-initiated: drains both channels (0x00 sleep + 0x03 all-day), bypasses overnight-quiet gate
            } label: {
                Label(session?.syncing == true ? String(localized: "Syncing…") : String(localized: "Sync from Ring"),
                      systemImage: "arrow.triangle.2.circlepath")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(session?.ready != true || session?.syncing == true
                      || session?.monitoring == true)       // stop live before syncing; a silent ring may still be synced (decision 111c)
            }

            // On-demand push of everything already captured into Apple Health. "Sync from ring"
            // above pulls fresh data off the ring; this forces what's ALREADY in the store into
            // Health right now — no ring required (store → Health) and bypassing the 20-min sleep
            // settle margin. Closes the gap where a just-ended night (e.g. after Sleep Focus turns
            // off, before the ring has handed over the last epochs) sits unwritten until the margin
            // elapses or the app is next opened. Safe: `flushHealth` dedups via the per-kind Health
            // watermark, so a redundant tap writes nothing new.
            Button {
                flushHealth(finalized: true)
            } label: {
                Label("Sync to Apple Health", systemImage: "heart.text.square.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(!healthAuthorized)
            if !healthAuthorized {
                Text("Authorize Apple Health below to enable syncing.")
                    .font(.caption2).foregroundStyle(.secondary)
            }

#if DEBUG
            // #152: "One-time historic pull" and "Forensic sweep" are reverse-engineering capture
            // tools — they dump the raw BLE exchange / probe unresolved channel selectors for Mac-side
            // decoding, not something an end user can act on. Keep them out of Release. The legitimate
            // "Sync from ring" button + freshness above and the sync-status/Health-mirror rows below
            // stay visible. `.disabled(...)` guards preserved for the DEBUG build.
            // Ring-only RE tools: hidden while the Helio Strap is the chosen device (#215).
            if ringActive {
            Button {
                session?.captureHistoricPull()
            } label: {
                Label(session?.capturingHistoricPull == true ? "Capturing historic pull…" : "One-time historic pull",
                      systemImage: "externaldrive.badge.timemachine")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(session?.ready != true || session?.syncing == true
                      || session?.capturingHistoricPull == true
                      || session?.monitoring == true
                      || session?.probing == true
                      || session?.notStreaming == true)

            Button {
                session?.captureForensicSweep()
            } label: {
                Label(session?.capturingForensicSweep == true ? "Running forensic sweep…" : "Forensic sweep (known + unknown)",
                      systemImage: "waveform.path.ecg.rectangle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(session?.ready != true || session?.syncing == true
                      || session?.capturingHistoricPull == true
                      || session?.capturingForensicSweep == true
                      || session?.monitoring == true
                      || session?.probing == true
                      || session?.notStreaming == true)
            }
#endif

            if session?.monitoring == true {
                Text("Stop the live reading before syncing.").font(.caption2).foregroundStyle(.secondary)
            }
#if DEBUG
            // #152: the calibration/BP block is a developer tool — it talks to the localhost desktop
            // estimator (CalibrationSupport.defaultBaseURL = http://127.0.0.1:8765) and the BP number
            // is produced by that server, not on-device. Keep it out of Release so production users
            // never see a "Start calibration session" button they can't make work. (The shipping user
            // rows above — freshness, Sync from ring, Health mirror — are untouched.)
            // Ring-only (raw ring PPG): hidden while the Helio Strap is the chosen device (#215).
            if ringActive {
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Calibration & BP").font(.headline)
                    Spacer()
                    if session?.calibrationCapturing == true { ProgressView() }
                }
                if let estimate = calibration.latestEstimate,
                   let sbp = estimate.meanSBPMmhg,
                   let dbp = estimate.meanDBPMmhg {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(Int(sbp.rounded())) / \(Int(dbp.rounded())) mmHg")
                            .font(.title3.weight(.semibold))
                            .monospacedDigit()
                        Text("Estimated from calibrated ring PPG")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("No blood-pressure estimate saved yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if !calibration.latestEstimateStatus.isEmpty {
                    Text(calibration.latestEstimateStatus)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Button {
                    showCalibration = true
                } label: {
                    Label(session?.calibrationCapturing == true ? "Capturing..." : "Start calibration session",
                          systemImage: "waveform.path.ecg")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(session?.ready != true || session?.syncing == true
                          || session?.monitoring == true
                          || session?.calibrationCapturing == true
                          || session?.notStreaming == true)

                Button {
                    Task { await calibration.refreshLatestEstimate(force: true) }
                } label: {
                    Label("Refresh BP estimate", systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(calibration.isRefreshingEstimate)
                Text("This workflow uses the local calibration server to upload cuff readings, raw ring PPG, and optional Apple Watch ECG.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            }
#endif
            if let status = session?.syncStatus, session?.syncing != true {
                Text(status).font(.caption).foregroundStyle(.secondary)
            }
#if DEBUG
            // #152: status/log surfaces for the DEBUG-only RE capture tools above (historic pull +
            // forensic sweep, incl. the raw-BLE-log share button). Gated so Release shows none of them.
            if let status = session?.historicPullStatus, session?.capturingHistoricPull != true {
                Text(status).font(.caption).foregroundStyle(.secondary)
            }
            if let status = session?.forensicSweepStatus, session?.capturingForensicSweep != true {
                Text(status).font(.caption).foregroundStyle(.secondary)
            }
            if let log = session?.rawCaptureLog, !log.isEmpty, session?.capturingHistoricPull != true {
                Button("Share raw history capture") { shareProbeCapture(log) }
                    .font(.caption)
            }
#endif
            if ringActive {
            Text("Use OpenCircuit as the sole sync app for this ring. Overnight sleep and heart-rate history are written after the morning history sync rather than as a live overnight stream on the home screen.")
                .font(.caption2)
                .foregroundStyle(.secondary)
            } else {
                Text("History comes from the strap's own memory each time it connects and syncs. The strap keeps everything, so a missed sync catches up next time.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
#if DEBUG
            // #152: these two captions describe the DEBUG-only RE capture tools ("raw BLE exchange" /
            // "probes the unresolved channel selectors … for Mac-side reverse engineering"). Gated with
            // the buttons they explain so Release never mentions them.
            if ringActive {
            Text("The one-time historic pull uses the same known two-channel drain as normal sync, but also records the raw BLE exchange so you can map exactly what was present on the ring at pull time.")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text("Forensic sweep goes further: it drains the known history channels first, then probes the unresolved channel selectors into the same raw log for Mac-side reverse engineering.")
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
#endif

            // Health mirror STATUS lives here once authorized (the first-run authorize prompt now
            // lives in the top-of-dashboard banner — #143 — so it isn't duplicated here). Show the
            // status line when there are recent records OR something needs attention (a partial
            // grant — #132 — or a persisted write failure — #135), so the honest amber warning
            // surfaces even on an empty-ring day; stay silent otherwise (no persistent green banner).
            if healthAuthorized, session?.historySamples.isEmpty == false || healthNeedsAttention {
                Divider()
                healthRow
            }
        }
    }

    /// The authorized-state Health status line + the last-write detail. The unauthorized authorize
    /// prompt is `healthAuthPrompt`, rendered by the top-of-dashboard banner (#143), not here.
    private var healthRow: some View {
        VStack(spacing: 8) {
            healthStatusLine
            if let lastWrite {
                Text(lastWrite).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// Authorized-state status: the honest amber warning when a metric is denied (#132) or its
    /// write is failing (#135), otherwise the green "auto-syncing" reassurance. Tapping the warning
    /// deep-links into the Health app so the user can flip the missing type back on.
    @ViewBuilder private var healthStatusLine: some View {
        let attention = healthAttentionNames
        if attention.isEmpty {
            // Mirroring is automatic after every sync; this is just a reassurance line.
            Label("Auto-syncing to Apple Health", systemImage: "checkmark.seal.fill")
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
        } else {
            Button {
                openURL(HealthKitWriter.healthAppURL)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Label("Some metrics aren't reaching Apple Health",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange)
                    Text("\(attention.joined(separator: ", ")) — tap to turn them on in Health.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
        }
    }

    /// The state-driven Health authorize control (#143 extraction): the deep-link when the one-time
    /// iOS sheet is exhausted, the normal request path otherwise, and the sideload "unavailable"
    /// note. Reused by both the top-of-dashboard banner and (historically) the sync card, so the
    /// request/probe logic lives in exactly one place. Callers gate it on `!healthAuthorized`.
    @ViewBuilder private var healthAuthPrompt: some View {
        if healthPromptExhausted {
            // iOS shows the Health permission sheet once, ever — after a decline,
            // requestAuthorization is a silent no-op (the "dead button" bug). Route to the
            // Health app's own toggles instead; foreground return re-probes and backfills.
            Button {
                openURL(HealthKitWriter.healthAppURL)
            } label: {
                Label("Turn On Access in Health", systemImage: "heart.text.square")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            Text("Health access was declined earlier, and iOS only shows that prompt once. In Health: profile picture ▸ Privacy ▸ Apps ▸ OpenCircuit — switch on what you'd like to share, then come back. Syncing resumes automatically.")
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Button {
                Task {
                    do {
                        try await health.requestAuthorization()
                    } catch {
                        // The request throws when the HealthKit entitlement is absent — the
                        // signature of a free-Apple-ID sideload (the entitlement is paid-account
                        // only and gets stripped on re-sign). Surface it instead of failing
                        // silently; the app still works as a local dashboard. (#104)
                        healthUnavailable = true
                    }
                    healthAuthorized = health.isShareAuthorized
                    if healthAuthorized {
                        healthUnavailable = false
                        observability.markHealthEverAuthorized()
                    } else {
                        // A decline just now uses up the one-time sheet — flip the button
                        // to the Health-app route immediately, not on the next launch.
                        healthPromptExhausted =
                            (await health.authorizationPromptAvailable()) == false
                    }
                    refreshHealthShareState()   // reflect a partial grant / cleared failures (#132/#135)
                    flushHealth()   // backfill everything already in the store
                }
            } label: {
                Label("Authorize Apple Health", systemImage: "heart.text.square")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(!HealthKitWriter.isAvailable)
            if healthUnavailable {
                Text("Apple Health isn't available on this device or build. OpenCircuit still works as a local dashboard.")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// Re-evaluated on every render: the `@AppStorage` mirrors above make a save or a dismissal redraw.
    private var showsProfilePromptCard: Bool {
        _ = (profileBirthDateRaw, profileSexRaw, profilePromptDismissed)
        return ProfilePrompt.showsTodayCard()
    }

    private var profilePromptCard: some View {
        card {
            ProfilePromptCard(legacyAge: ProfileAge.resolved(),
                              missingBirthday: !ProfilePrompt.hasBirthday(),
                              missingSex: !ProfilePrompt.hasSex(),
                              onAdd: { showProfilePrompt = true },
                              onDismiss: { ProfilePrompt.dismiss() })
        }
    }

    /// The Body age tile: with age or sex missing, straight to the sheet that sets them (decision
    /// 105j); otherwise the detail page.
    private func openBodyAge() {
        if let bodyAge, !bodyAge.profileSet {
            showProfilePrompt = true
        } else {
            path.append(.bodyAge)
        }
    }

    /// Body age reads the profile, so a new birthday or sex reloads it (only it: the tiles don't).
    private func reloadBodyAge() {
        let container = modelContext.container
        Task { bodyAge = await BodyAgeLoader.load(container: container) }
    }

    /// First-run Health authorization banner (#143). Directly under the connection card so a new
    /// user is routed to authorize Health — the app's entire purpose — WITHOUT scrolling past the
    /// Sync / historic-pull / forensic-sweep / calibration tooling to the buried authorize button.
    /// Gated on `!healthAuthorized` at the call site, so it vanishes the moment auth succeeds.
    private var healthAuthBanner: some View {
        card {
            VStack(alignment: .leading, spacing: 8) {
                Label("Connect Apple Health", systemImage: "heart.text.square")
                    .font(.headline)
                Text("Turn on Apple Health to start saving your device's data.")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                healthAuthPrompt
            }
        }
    }

    /// True when Health is authorized but a metric is either DENIED (partial grant, #132) or has a
    /// persisted write FAILURE (#135) — drives the amber warning instead of the green line.
    private var healthNeedsAttention: Bool { !healthAttentionNames.isEmpty }

    /// Friendly names of the metrics not reaching Health: the partial-grant denied types (#132)
    /// unioned with the persisted per-metric write failures (#135), de-duplicated and sorted.
    private var healthAttentionNames: [String] {
        var names = Set<String>()
        if case .partial(let denied) = healthShareState {
            names.formUnion(HealthKitWriter.friendlyNames(for: denied))
        }
        names.formUnion(healthWriteFailureNames)
        return names.sorted()
    }

    /// Recompute the honest Health status surfaces (#132/#135): the partial-grant tri-state and the
    /// persisted per-metric write failures. Cheap; called wherever `healthAuthorized` is refreshed
    /// (launch, foreground return, post-authorize, post-flush), since the user can toggle types in
    /// the Health app while away.
    private func refreshHealthShareState() {
        healthShareState = health.shareState
        healthWriteFailureNames = HealthKitWriter.healthWriteFailureNames()
        mirrorsSleepToHealth = health.isSleepShareAuthorized
    }

    // MARK: Device Info (#79)

    /// Profile ▸ Device (#215): the one-device picker, in both modes.
    private var deviceChoiceCard: some View {
        DetailLink { DeviceChoiceView() } label: {
            card {
                HStack(spacing: 8) {
                    Text("DEVICE").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Spacer()
                    Text(deviceChoice.current.displayName).font(.caption).foregroundStyle(.secondary)
                    KeylineGlyph(.chevronRight, size: 12, relativeTo: .caption).foregroundStyle(.tertiary)
                }
            }
        }
        .buttonStyle(.plain)
    }

    /// The Helio Strap's device screen (#215), in place of the ring's Device Info.
    private var helioDeviceCard: some View {
        DetailLink { HelioDeviceInfoView(connection: helio) } label: {
            card {
                HStack(spacing: 8) {
                    Text("HELIO STRAP").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Spacer()
                    if let firmware = helioSession?.firmwareVersion {
                        Text(firmware).font(.caption).foregroundStyle(.secondary)
                    }
                    KeylineGlyph(.chevronRight, size: 12, relativeTo: .caption).foregroundStyle(.tertiary)
                }
                Text("Battery, key, settings, Find My Strap, alarms").font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
    }

    /// Taps through to the read-only device information screen (FW version / generation /
    /// manufacturer / MAC address). Lives on the Profile tab; pushes onto that tab's own stack via a
    /// value-less NavigationLink (not the Today `path`).
    private var deviceInfoCard: some View {
        DetailLink {
            DeviceInfoView(session: session)
        } label: {
            card {
                CardTitleRow(title: String(localized: "DEVICE INFO")) {
                    Image(systemName: "cpu").foregroundStyle(.teal)
                } trailing: {
                    if let v = session?.firmwareInfo.version, !v.isEmpty {
                        Text(v).font(.caption).foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption).foregroundStyle(.tertiary)
                }
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: Debug

    /// Write the probe's captured raw frames to a temp file and present the share sheet — same
    /// pattern as `ExportView.runExport`, just for the RE capture instead of stored samples.
    private func shareProbeCapture(_ log: [String]) {
        let fileName = "opencircuit-activity-probe-\(Int(Date().timeIntervalSince1970)).log"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        do {
            try log.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            probeExportURL = url
            showProbeShareSheet = true
        } catch {
            ringLog.error("activity probe: failed to write capture file: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: Helpers

    /// Legacy card wrapper — now routes through the shared `OCCard` design-system surface so every
    /// card across the tabs shares one look (rounded 20pt, soft light-mode lift). `@escaping` because
    /// `OCCard` stores the content closure.
    private func card<Content: View>(@ViewBuilder _ content: @escaping () -> Content) -> some View {
        OCCard { content() }
    }

    /// Push everything pending to Apple Health (scalars + sleep + step delta), each gated by
    /// its own watermark so it never double-writes. Safe to call liberally — it's a no-op
    /// until the user authorizes and whenever nothing is pending.
    /// Mirror everything staged in the store into Apple Health.
    ///
    /// `finalized` forwards to the sleep write gate: the automatic post-drain flush leaves it
    /// `false` so an in-progress night stays behind the 20-min quiet margin (writing it each drain
    /// would lay down overlapping sleep samples). A user-initiated "Sync to Apple Health" tap passes
    /// `true` — the same authoritative "this night is done" signal the Sleep Focus-end path uses — so
    /// a just-ended night reaches Health immediately instead of waiting on the settle margin. It never
    /// fabricates sleep: real segments are still required and the sleep watermark keeps later flushes
    /// append-only.
    private func flushHealth(finalized: Bool = false) {
        let store = LocalStore(modelContext)
        if !ringActive {
            // The Helio Strap (#215): its timeline's pending samples (`HelioConnection.flushStrap`'s
            // kinds, HRV included since decision 44) and the nights of its last sync, through the same
            // writer. Never the ring's segments.
            let timeline = helioSession?.timeline ?? HelioConnection.savedPeripheralID.map {
                SyncDeviceID.timeline(for: .zeppOS(model: HelioSession.displayName), identityID: $0)
            }
            guard let timeline else { return }
            let nights = helioSession?.lastSyncResult?.nights.map(\.segments) ?? []
            guard healthAuthorized else {
                // Decision 136u: the evening step runs on every strap flush, also one that writes nothing.
                _ = HelioConnection.strapNights(nights, store: store, timeline: timeline, now: Date(),
                                                finalization: SleepFocusFinalization.nights(inMemory: nil, flushStartsAt: Date(), defaults: .standard))
                return
            }
            Task {
                await SleepFocusDetection.awaitForegroundCheck()
                let r = await HelioConnection.flushStrap(health, store: store, timeline: timeline, nights: nights)
                refreshHealthShareState()
                if r.wroteAnything {
                    observability.recordHealthWrite()
                    refreshObservability()
                    lastWrite = r.syncedToHealthLead
                        + (r.sleepSegments > 0 ? String(localized: ", \(String(r.sleepSegments)) sleep segments") : "")
                        + (r.steps > 0 ? String(localized: ", \(String(r.steps)) steps") : "")
                }
            }
            return
        }
        guard healthAuthorized else { return }
        // `healthSleepSegments` encodes the staged-vs-coarse policy once (prefer the HR-aware,
        // onset-trimmed staging — issue #15 — and fall back to coarse only when no overnight block
        // was staged; empty on a non-worn night). The background BGTask reads the same property.
        var segments = session?.healthSleepSegments ?? []
        // When the session is nil or fresh (reconnect / relaunch after a previous drain), the
        // in-memory segment arrays are empty and the sleep write would be silently skipped —
        // leaving last night's data stuck in StoredSleepSummary and never reaching HealthKit.
        // Fall back to the segments persisted in the epoch-archive store by the drain that
        // committed them. The `.sleep` cursor in LocalStore guards against double-writing even
        // if the persisted segments are reused across multiple flush calls.
        if segments.isEmpty {
            let persisted = scanner.loadLastCommittedSleepSegments()
            segments = !persisted.staged.isEmpty ? persisted.staged : persisted.coarse
            if !segments.isEmpty {
                ringLog.notice("flushHealth: session segments empty — using \(segments.count) persisted segments (fallback path)")
            }
        }
        Task {
            let r = await health.flushToHealth(store: store, sleepSegments: segments,
                                               sleepFinalized: finalized)
            // Reflect any per-metric write failure (or its clearing) this flush just persisted, so
            // the sync card's amber warning is accurate without waiting for a foreground return (#135).
            refreshHealthShareState()
            if r.sleepSegments > 0 {
                // Clear the persisted segments now that they're confirmed written to HealthKit.
                scanner.clearLastCommittedSleepSegments()
            }
            if r.wroteAnything {
                observability.recordHealthWrite()
                refreshObservability()
                let summary = "samples=\(r.samples)"
                    + (r.sleepSegments > 0 ? " sleep=\(r.sleepSegments)" : "")
                    + (r.steps > 0 ? " steps=\(r.steps)" : "")
                    + (r.distanceM > 0 ? " dist=\(Int(r.distanceM.rounded()))m" : "")
                    + (r.restingDays > 0 ? " rhr=\(r.restingDays)d" : "")
                    + (r.naps > 0 ? " naps=\(r.naps)" : "")
                    + r.recoveryHRVLogSuffix
                print("[OC] healthKit WROTE \(summary)")
                lastWrite = r.syncedToHealthLead
                    + (r.sleepSegments > 0 ? String(localized: ", \(String(r.sleepSegments)) sleep segments") : "")
                    + (r.steps > 0 ? String(localized: ", \(String(r.steps)) steps") : "")
                    + (r.distanceM > 0 ? String(localized: ", \(String(Int(r.distanceM.rounded())))m est.") : "")
                    + (r.restingDays > 0 ? String(localized: ", \(String(r.restingDays)) resting HR") : "")
                    + (r.passiveHours > 0 ? String(localized: ", \(String(r.passiveHours))h resting energy") : "")
                    + (r.activeKcal > 0 ? String(localized: ", \(String(Int(r.activeKcal.rounded()))) active kcal") : "")
                    + (r.exerciseMinutes > 0 ? String(localized: ", \(String(Int(r.exerciseMinutes.rounded()))) min exercise (est.)") : "")
                    + (r.naps > 0 ? PluralCopy.naps(r.naps) : "")
            } else {
                print("[OC] healthKit flush: nothing new to write (authorized=\(health.isShareAuthorized))\(r.recoveryHRVLogSuffix)")
            }
        }
    }

    private var statusText: String {
        switch scanner.state {
        case .idle: return String(localized: "Ready")
        case .noRingFound: return String(localized: "No ring found")
        case .poweredOff: return String(localized: "Bluetooth off")
        case .unauthorized: return String(localized: "Bluetooth not authorized")
        case .scanning: return String(localized: "Scanning…")
        case .connecting(let n):
            // After repeated failed reconnects, swap the permanent "Connecting…" for a calm note
            // (#35). The backoff count is NOT a charging signal — we never claim the ring is
            // charging from the reconnect count (#41 / #60). "Ring unreachable" is the honest state.
            // If the last session's battery trend was strictly rising (🟢 proxy), append an honest
            // "inferred charging" hint — labeled so to avoid overstating certainty (#60).
            if scanner.reconnectStalled {
                let chargingHint = lastInferredCharging ? String(localized: " · inferred charging") : ""
                return String(localized: "Ring unreachable\(chargingHint) — reconnecting automatically")
            }
            return String(localized: "Connecting to \(n)…")
        case .connected(let n): return n
        }
    }

    /// The charging inference from the last session, persisted to UserDefaults before session
    /// teardown (#60). Readable during the reconnect-backoff window when session == nil.
    private var lastInferredCharging: Bool {
        UserDefaults.standard.bool(forKey: "battery.inferredCharging")
    }
}

/// What ContentView runs when a strap sync ends (#215), in order. A list so a test can pin it: the
/// bedtime reminder only fires if something evaluates it inside its window, and for the strap that is
/// this hook or a foreground activation (review-224b F-1).
enum HelioSyncEndStep: CaseIterable {
    case reloadTrends
    case refreshObservability
    case evaluateHealthAlerts
    case evaluateReminders

    /// Runs every step, in order: what the hook's `onSyncFinished` does (review-224c N-b).
    static func runAll(_ perform: (HelioSyncEndStep) -> Void) {
        for step in allCases { perform(step) }
    }

    /// Whether a change of the session's `syncing` ends a sync: true → false, or true → nil (the link
    /// dropped mid-sync and the session went). Once per sync.
    static func syncEnded(from old: Bool?, to new: Bool?) -> Bool { old == true && new != true }
}

/// What a strap sync's end does, one action per `HelioSyncEndStep`. The step → action mapping and the
/// "once per sync" rule live HERE, not in the view, and `HelioDashboardHooks` only forwards each
/// `syncing` change to `syncingChanged`, so a test drives exactly what the hook runs (review-224d N-2).
struct HelioSyncEndActions {
    var reloadTrends: () -> Void
    var refreshObservability: () -> Void
    var evaluateHealthAlerts: () -> Void
    var evaluateReminders: () -> Void

    /// Every step's action, in `HelioSyncEndStep` order.
    func run() {
        HelioSyncEndStep.runAll { step in
            switch step {
            case .reloadTrends: reloadTrends()
            case .refreshObservability: refreshObservability()
            case .evaluateHealthAlerts: evaluateHealthAlerts()
            case .evaluateReminders: evaluateReminders()
            }
        }
    }

    /// The hook's whole reaction to a change of the session's `syncing`.
    func syncingChanged(from old: Bool?, to new: Bool?) {
        if HelioSyncEndStep.syncEnded(from: old, to: new) { run() }
    }
}

/// ContentView's Helio Strap hooks (#215): the end of a strap sync, a device switch, and the setup sheet.
private struct HelioDashboardHooks: ViewModifier {
    let syncing: Bool?
    let choice: ActiveDeviceChoice
    @Binding var showSetup: Bool
    let liveHRAt: Date?
    let liveRunning: Bool?
    let onLiveReading: () -> Void
    let onLiveRunningChanged: () -> Void
    let syncEnd: HelioSyncEndActions
    let onChoiceChanged: (ActiveDeviceChoice) -> Void

    func body(content: Content) -> some View {
        content
            // true → false (finished) or true → nil (the link dropped mid-sync and the session went).
            .onChange(of: syncing) { old, now in syncEnd.syncingChanged(from: old, to: now) }
            .onChange(of: choice) { _, now in onChoiceChanged(now) }
            // Each strap reading has its own timestamp, so a steady heart rate still plots every second.
            .onChange(of: liveHRAt) { _, _ in onLiveReading() }
            .onChange(of: liveRunning) { _, _ in onLiveRunningChanged() }
            .sheet(isPresented: $showSetup) { NavigationStack { HelioSetupView() } }
    }
}

/// The one-time "local history was reset" alert (#243). Not presented while `heldBack` (another
/// alert or a sheet is up); dismissing it is the acknowledgement that clears the flag and its date.
private struct HistoryResetNoticeAlert: ViewModifier {
    @Binding var notice: HistoryResetNotice?
    let heldBack: Bool

    func body(content: Content) -> some View {
        content
            .alert(HistoryResetNotice.title, isPresented: Binding(
                get: { notice != nil && !heldBack },
                set: { shown in
                    guard !shown, notice != nil else { return }
                    HistoryResetNotice.acknowledge()
                    notice = nil
                })
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                if let notice { Text(notice.message()) }
            }
    }
}

/// Programmatic navigation targets pushed onto the Today tab's `NavigationStack` path. Using a typed
/// route (vs a `NavigationLink` per card) keeps the `List` from drawing its own disclosure chevron on
/// top of the cards' custom ones.
enum Route: Hashable {
    case cycle, headache, activityLog
    /// A Today metric tile's detail (#216), opening on today's day chart (#239).
    case metric(TodayTile.Metric)
    /// Today's timeline: every metric's day chart, stacked (#239).
    case timeline
    /// One metric's day chart: the strap's stress (#239).
    case dayMetric(DayTimeline.Metric)
    /// What went into today's Recovery, from the scores card (decision 93).
    case recovery
    /// Today's strain, from the scores card (decision 93).
    case strain
    /// How the scores are worked out, from the scores widget's disclaimer (#398).
    case sources
    /// Body age and what moves it, from its Your Numbers tile (#426).
    case bodyAge

    /// Where the strap's Stress tile and its card reading go: today's stress chart (#239, steer 3).
    static let strapStress = Route.dayMetric(.stress)
}

/// A headache the quick-log deep link just stored, identified by its `onset` — the store key — so
/// `.sheet(item:)` re-presents on a NEW quick log while staying stable across re-renders of the
/// same one. Carries only the key, never the `@Model`: a model reference held in view state can be
/// re-read after the row is deleted, which SwiftData traps on rather than nils out.
private struct QuickLoggedHeadache: Identifiable {
    let onset: Date
    var id: Date { onset }
}

/// Home-page calories card. Headline = today's estimated burn; secondary lines break it
/// into resting (BMR prorated over the elapsed day) + active (HR/step estimate), then the
/// static BMR/max-HR reference figures. Body inputs come from the profile page — the ring
/// transmits none of them.
///
/// This wrapper follows the calendar day (#297). The two sheets and their state live HERE, outside the
/// re-keyed `CurrentDayView`, so a day change never dismisses a Profile edit in progress; the body
/// is handed the two actions that present them.
struct CaloriesCardView: View {
    @State private var showEstimateInfo = false
    @State private var showProfile = false

    var body: some View {
        CurrentDayView("calories") {
            CaloriesCardBody(dayStart: $0,
                             onSetUpProfile: { showProfile = true },
                             onShowEstimateInfo: { showEstimateInfo = true })
        }
        .sheet(isPresented: $showEstimateInfo) { CaloriesEstimateInfoSheet() }
        .sheet(isPresented: $showProfile) {
            NavigationStack {
                UserProfileSettingsView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showProfile = false }
                        }
                    }
            }
        }
    }
}

private struct CaloriesCardBody: View {
    /// The day this instance was built for; `CurrentDayView` re-creates it when the day changes (#297).
    private let dayStart: Date
    private let onSetUpProfile: () -> Void
    private let onShowEstimateInfo: () -> Void
    // Shared @AppStorage keys with UserProfileSettingsView (single source of truth).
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

    /// Today's HR samples (for the active-calorie TRIMP estimate) and the per-snapshot step deltas
    /// (the time-attributed active-energy estimate), read off the main thread
    /// (`DashboardReads.todayActivity`, decision 75a). The HR read matches GoalsCardView's exactly:
    /// the same one-day window AND the `value > 0` guard, so a stray 0-bpm sample can't skew the
    /// active-calorie estimate and the two cards read the same today's-HR set; the step read is the
    /// same as `GoalsCardView`'s, so this card, the Goals rings and Apple Health can never disagree.
    /// nil until the first read lands.
    @State private var activityLoader = DashboardReadLoader<DashboardReads.TodayActivity>("calories")
    private var activity: DashboardReads.TodayActivity? { activityLoader.value }
    @Environment(\.modelContext) private var modelContext
    @Environment(\.storeRefreshSignal) private var injectedRefresh
    private var refresh: StoreRefreshSignal { injectedRefresh ?? .shared }
    /// Today's step rollup — drives the step/distance active-calorie fallback when HR is sparse.
    @Query private var todayDaily: [StoredDaily]
    /// Latest sleep window, excluded from elevated-HR activity just like the Goals card.
    @Query private var latestSleep: [StoredSleepSummary]

    init(dayStart: Date, onSetUpProfile: @escaping () -> Void, onShowEstimateInfo: @escaping () -> Void) {
        self.dayStart = dayStart
        self.onSetUpProfile = onSetUpProfile
        self.onShowEstimateInfo = onShowEstimateInfo
        _todayDaily = Query(filter: #Predicate<StoredDaily> { $0.day == dayStart }, sort: \.day)
        var sleepDesc = FetchDescriptor<StoredSleepSummary>(
            sortBy: [SortDescriptor(\.night, order: .reverse)])
        sleepDesc.fetchLimit = 1
        _latestSleep = Query(sleepDesc)
    }

    /// Active kcal HELD AS STATE, recomputed off the render path in `.task(id:)` — NOT read in `body`.
    /// `activeToday` maps + runs `Calories.activeKcal` over the unbounded today's-HR set and was read
    /// TWICE per `body` pass; run SYNCHRONOUSLY inside a background scene-update (a workout `stop()`
    /// batch-ingest invalidates the @Query) that blew the 10 s watchdog (0x8BADF00D, same as
    /// GoalsCardView / VitalsStatusCardView). As @State the body renders instantly.
    @State private var cachedActiveKcal: Double = 0
    /// Identity for the recompute `.task` — the HR count, today's steps, and the profile inputs.
    private var caloriesInputsKey: String {
        "\(activity == nil ? "-" : "")\(activity?.heartRate.count ?? 0)|\(todayDaily.first?.steps ?? 0)|\(activity?.steps.count ?? 0)|\(age)|\(manualMaxHR)|\(effectiveWeightKg)|\(heightCm)|\(sexRaw)|\(latestSleep.first?.night.timeIntervalSince1970 ?? 0)|\(workoutCreditsRevision)"
    }
    /// Bumped when a deleted workout's credited span is undone (#293), so the estimate recomputes.
    @AppStorage(HealthKitWriter.workoutCreditsRevisionKey) private var workoutCreditsRevision = 0

    private var profile: UserProfile {
        UserProfile(age: age, weightKg: max(effectiveWeightKg, 1), heightCm: max(heightCm, 1),
                    sex: BiologicalSex(rawValue: sexRaw) ?? .male,
                    manualMaxHR: manualMaxHR)
    }
    private var maxHR: Int { profile.maxHR }

    /// Resting kcal accrued so far today: full-day BMR scaled by the elapsed fraction of today.
    private var restingToday: Double {
        let dayStart = Calendar.current.startOfDay(for: Date())
        let fraction = Date().timeIntervalSince(dayStart) / 86_400
        return Calories.bmrKcalPerDay(profile: profile) * fraction
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "flame.fill").foregroundStyle(.orange)
                Text("CALORIES").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("\(Int((restingToday + cachedActiveKcal).rounded()))")
                    .font(.system(size: 40, weight: .bold, design: .rounded))
                    .monospacedDigit().contentTransition(.numericText())
                Text("kcal today").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            }
            Text("Resting \(Int(restingToday.rounded())) · Active (est.) \(Int(cachedActiveKcal.rounded()))")
                .font(.caption).foregroundStyle(.secondary)
            // "max HR" here is the 220-age zone/calorie reference, NOT an observed peak.
            let defaultsNow = ProfileDefaultsStatus.current()
            Text(CaloriesReferenceLine.text(bmr: Int(Calories.bmrKcalPerDay(profile: profile).rounded()),
                                            maxHR: maxHR, age: age, status: defaultsNow,
                                            manualMaxHR: manualMaxHR))
                .font(.caption2).foregroundStyle(.secondary)
            HStack(spacing: 12) {
                // Buttons, never a NavigationLink: inside the Today List a link is hoisted to the
                // whole row and a tap anywhere on the card would open Profile.
                if defaultsNow.anyDefault {
                    Button(action: onSetUpProfile) {
                        Text("Set Up Profile").font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.borderless)
                }
                Button(action: onShowEstimateInfo) {
                    Label("How These Are Estimated", systemImage: "info.circle")
                        .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.borderless)
                HeartRateZonesLink()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // Recompute the active-kcal estimate OFF the main actor (0x8BADF00D fix). d338484 moved this
        // to `.task` but a View's `.task` still runs on the MAIN actor — deferred, not off-loaded —
        // so a workout `stop()` ingest that invalidated the @Query still dragged this O(n) map+math
        // onto the main thread during the background scene-update snapshot, and the crash recurred.
        // Snapshot the SwiftData rows to Sendable value types HERE (main actor), then run the pure
        // Kit math on `Task.detached` and publish the result back.
        //
        // Decision 75a/75b: today's HR and step rows are read off the main thread too, again whenever
        // the store-change signal moves, and mapped on the detached task.
        .task(id: DashboardReadKey(version: refresh.version, bound: dayStart)) {
            let dayStart = dayStart
            activityLoader.request(DashboardReadKey(version: refresh.version, bound: dayStart),
                                   container: modelContext.container) {
                await DashboardReads.todayActivity(container: $0, dayStart: dayStart)
            }
        }
        .task(id: caloriesInputsKey) {
            guard let activity else { return }
            let steps = todayDaily.first?.steps ?? 0
            let profile = profile
            let sleepWindow: DateInterval? = latestSleep.first.flatMap { s in
                guard s.inBedStart > Date.distantPast, s.inBedEnd > s.inBedStart else { return nil }
                return DateInterval(start: s.inBedStart, end: s.inBedEnd)
            }
            let dayStart = Calendar.current.startOfDay(for: Date())
            // #281 motion gate (off by default): the ring's own activity sessions.
            let activityIntervals = RingActivityEventLedger.load().corroboratingIntervals(now: Date())
            let creditedWorkoutIntervals = HealthKitWriter.workoutCreditedSpans(day: dayStart)
            cachedActiveKcal = await Task.detached {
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
                ).activeKcal
            }.value
        }
        // #284: refresh the cached Apple Health body mass (lazy, read-only, silent when unavailable).
        .task { await HealthKitWeightReader().refreshCache() }
    }
}
