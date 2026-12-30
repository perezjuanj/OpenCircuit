// WorkoutView.swift — Workout session UI: sport picker → live session → summary.
//
// Structure:
//   • Idle:    sport picker + Start button
//   • Active:  live duration, live HR, zone bars, GPS distance (outdoor)
//   • Summary: duration, avg/max HR, 5-zone bar chart, distance (outdoor), HealthKit note
//
// IMPORTANT — Issue #45 (live HR flakiness):
//   Live HR during a workout is best-effort. The ring's 0x95→0x15 on-demand poll has no
//   background refresh and frequently misses updates during a long session. HR gaps are
//   displayed honestly; the data shown is ONLY from actual decoded readings — never
//   fabricated or interpolated. A disclaimer note is shown during active sessions.

import SwiftUI
import SwiftData
import OpenCircuitKit

// MARK: - Main view

struct WorkoutView: View {
    let session: RingSession?
    /// The running session — OWNED BY `ContentView`, not by this sheet.
    ///
    /// ⚠️ This was `@State private var manager = WorkoutSessionManager()`, and that single line was
    /// the tester-reported data-loss defect of 2026-08-29 (build 49): the live workout existed
    /// ONLY inside the sheet, so every sheet teardown destroyed it (and `.onDisappear` finalized it
    /// into Apple Health on the way out). Do not move ownership back in here — a sheet is a
    /// presentation, and a recording session must outlive it. `WorkoutSessionManager` is
    /// `@Observable`, so a plain `let` still re-renders this view on every state change.
    let manager: WorkoutSessionManager
    @State private var detectedCandidate: AutomaticWorkoutDetector.Candidate?
    /// Pause and End each ask first (#283): a single mis-tap must not pause or end a session.
    @State private var confirmPause = false
    @State private var confirmEnd = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    // Headline metrics scale with Dynamic Type while keeping their deliberately-large base size
    // (was fixed .system(size:), so the numbers users came to read stayed frozen while labels grew).
    @ScaledMetric(relativeTo: .largeTitle) private var timerSize: CGFloat = 56
    @ScaledMetric(relativeTo: .title) private var hrSize: CGFloat = 40

    // Distance display unit (#83) — same key/default as UserProfileSettingsView. Storage stays in
    // metres (manager.distanceMeters); only the display converts. @AppStorage re-renders the live
    // and summary distance when the user flips the toggle. `?? .metric` mirrors the temp sites.
    @AppStorage("units.distance") private var distUnitRaw = DistanceUnit.localeDefault.rawValue
    private var distanceUnit: DistanceUnit { DistanceUnit(rawValue: distUnitRaw) ?? .metric }

    /// True while a session is starting/active (recording in progress).
    /// The running workout has a saved workout's run (#504, 132d).
    private var runOwnsWorkout: Bool {
        WorkoutRunCoordinator.shared.owns(device: .ring, start: manager.runWorkoutStart)
    }

    private var isRecording: Bool {
        switch manager.recordingState {
        case .starting, .active: return true
        default: return false
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                switch manager.recordingState {
                case .idle:
                    if let detectedCandidate {
                        detectedWorkoutReview(detectedCandidate)
                    } else {
                        idleView
                    }
                case .starting, .active:
                    // A saved workout's run (#504, 132d) shows in place of the live screen; a workout
                    // started the old way looks as before.
                    if runOwnsWorkout {
                        WorkoutRunView(coordinator: .shared)
                    } else {
                        activeView
                    }
                case .finishing:
                    ProgressView("Saving workout…")
                        .padding()
                case .finished(let summary):
                    summaryView(summary)
                        // 84j: the SUMMARY going away (Done, the sheet dismissed) saves an indoor workout
                        // still waiting for its distance prompt. Not the `.onDisappear { stop() }` the note
                        // below forbids: the workout has already ended, and this only saves it.
                        .onDisappear { manager.indoorRun?.endWait(.dismissed) }
                case .error(let msg):
                    VStack(spacing: 16) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.largeTitle).foregroundStyle(.orange)
                        Text("Workout error").font(.title3.weight(.semibold))
                        Text(msg).font(.caption).foregroundStyle(.secondary)
                        Button("Dismiss") { manager.reset(); dismiss() }
                            .buttonStyle(.bordered)
                    }
                    .padding()
                }
            }
            .navigationTitle("Workout")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if case .idle = manager.recordingState {
                        Button("Cancel") { dismiss() }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    // Leaving the sheet mid-workout is now a first-class action, not an accident to
                    // be blocked: the session lives in ContentView, so closing this only puts the
                    // recording in the background. Named "Minimize" so it can't be misread as
                    // "finish" — ending a workout is only ever the red Stop button below.
                    if isRecording && !runOwnsWorkout {
                        Button("Minimize") { dismiss() }
                    }
                }
                // The run screen keeps the list button on the right, so Minimize moves left.
                ToolbarItem(placement: .topBarLeading) {
                    if isRecording && runOwnsWorkout {
                        // A value still being typed is saved first; an invalid one keeps the screen up (132q-1).
                        Button("Minimize") { if WorkoutRunCoordinator.shared.prepareToMinimize() { dismiss() } }
                    }
                }
            }
        }
        // ⚠️ NO `.onDisappear { stop() }` HERE, AND NO `.interactiveDismissDisabled`.
        //
        // Tester report 2026-08-29 (build 49): "I tapped the live activity on my lock screen and it
        // opened the app but with the record a new activity screen open and I don't know where the
        // currently recording activity went… it still ended up in my Apple Health and Bevel as an
        // activity but I didn't see it in Open Circuit." That is precisely what an `.onDisappear`
        // calling `stop()` does — it FINALIZES the workout into HealthKit and resets the session —
        // and it fired on a teardown the user never asked for. Ending a workout must be an explicit
        // user action (the Stop button), so this sheet does nothing on disappear at all; the
        // interactive-dismiss block that used to paper over the same bug is gone with it.
        //
        // What #75 was protecting (a leaked poll/timer task, a ring left in live-HR/sport mode) is
        // preserved by ownership instead of teardown — see the ownership note in
        // `WorkoutSessionManager`. The running session stays reachable from the Live Activity
        // (`widgetURL` → `opencircuit://workout/active`) and the Activity tab's recording banner.
    }

    // MARK: - Idle

    private var idleView: some View {
        // Gate Start on the ring being ready AND not busy with a sync/workout-hold (T1).
        // Starting a workout issues SportStart (06 03), which our one-writer rule forbids
        // while a history sync (`syncing`) or a workout contention hold (`workoutHolding`)
        // owns the link — otherwise #174 absorbs the race with an 18 s wait + a motion-blind
        // poll and the workout gets no native 0x4e HR. Blocking Start at the source means
        // every workout that DOES start gets the clean native stream. RingSession is
        // @Observable, so the button re-enables automatically the moment `syncing` flips false.
        StartWorkoutScaffold(sport: manager.selectedSport,
                             canStart: session.map { Self.canStart($0) } ?? false,
                             start: startWorkout) {
            if let candidates = session?.automaticWorkoutCandidates, !candidates.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("DETECTED BY RING")
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    DetectedWorkoutList(items: candidates, start: \.start) { candidate in
                        Button { beginReview(candidate) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: candidate.suggestedKind == .running
                                      ? "figure.run" : candidate.suggestedKind == .walking
                                      ? "figure.walk" : "figure.mixed.cardio")
                                    .font(.title2).foregroundStyle(.blue).frame(width: 32)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(candidateTitle(candidate)).font(.subheadline.weight(.semibold))
                                    Text(candidateSubtitle(candidate))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                            }
                            .padding(12)
                            .background(RoundedRectangle(cornerRadius: 12)
                                .fill(Color(.secondarySystemGroupedBackground)))
                        }
                        .buttonStyle(.plain)
                    }
                    Text("Review within two days. The ring supplies the time, heart rate, and steps; confirm the activity type before saving.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }

            Text("SELECT SPORT")
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 110))], spacing: 12) {
                ForEach(WorkoutSportType.ringSports, id: \.rawValue) { sport in
                    SportButton(sport: sport, selected: manager.selectedSport == sport) {
                        manager.selectedSport = sport
                    }
                }
            }

            // Best-effort HR note (#45)
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "info.circle").foregroundStyle(.secondary)
                Text("Live heart rate is best-effort. Any gaps are shown as gaps — nothing is filled in.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color(.secondarySystemGroupedBackground)))

            if manager.selectedSport.isOutdoor {
                HStack(spacing: 6) {
                    Image(systemName: "location.fill").foregroundStyle(.blue)
                    Text("GPS route will be captured using your phone's location.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

        } notes: {
            if let pending = WorkoutShortcutInbox.shared.pending, pending.sport == manager.selectedSport {
                Label("Your shortcut starts this workout as soon as the ring is ready. Close this to cancel.",
                      systemImage: "bolt.fill")
                    .font(.caption).foregroundStyle(.blue)
                    .multilineTextAlignment(.center)
            }
            if session == nil || session?.ready != true {
                Text("Connect to the ring before starting a workout.")
                    .font(.caption2).foregroundStyle(.secondary)
            } else if session?.syncing == true || session?.workoutHolding == true {
                Text("Ring is finishing its sync — you can start a workout in a moment.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    /// Whether the ring can take a SportStart now (see the note on `idleView`).
    static func canStart(ready: Bool, syncing: Bool, workoutHolding: Bool) -> Bool {
        ready && !syncing && !workoutHolding
    }

    private static func canStart(_ session: RingSession) -> Bool {
        canStart(ready: session.ready, syncing: session.syncing, workoutHolding: session.workoutHolding)
    }

    /// Checks the gate again, not only through the button's disabled state: nothing after this does.
    private func startWorkout() {
        guard let session, Self.canStart(session) else { return }
        manager.start(session: session, store: LocalStore(modelContext))
    }

    // MARK: - Automatically detected workout review

    private func detectedWorkoutReview(_ candidate: AutomaticWorkoutDetector.Candidate) -> some View {
        ScrollView {
            VStack(spacing: 20) {
                VStack(spacing: 6) {
                    Image(systemName: "waveform.path.ecg.rectangle")
                        .font(.system(size: 38)).foregroundStyle(.blue)
                    Text("Detected Workout").font(.title2.weight(.bold))
                    Text(candidateSubtitle(candidate))
                        .font(.subheadline).foregroundStyle(.secondary)
                }

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                    statCell(String(localized: "Duration"), formattedDuration(candidate.duration))
                    statCell(String(localized: "Steps"), candidate.steps > 0 ? "\(candidate.steps)" : "--")
                    statCell(String(localized: "Avg HR"), candidate.averageHeartRate.map { String(localized: "\(String(Int($0.rounded()))) bpm") } ?? "--")
                    statCell(String(localized: "Max HR"), candidate.maximumHeartRate.map { String(localized: "\(String($0)) bpm") } ?? "--")
                }

                VStack(alignment: .leading, spacing: 10) {
                    Text("CONFIRM ACTIVITY")
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 110))], spacing: 12) {
                        ForEach(WorkoutSportType.ringSports, id: \.rawValue) { sport in
                            SportButton(sport: sport, selected: manager.selectedSport == sport) {
                                manager.selectedSport = sport
                            }
                        }
                    }
                }

                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "info.circle").foregroundStyle(.secondary)
                    Text("The activity type is suggested from your step rate, so check it before saving. No GPS route is available for a workout recognized after it ended.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                Button {
                    Task {
                        if await manager.importDetectedWorkout(candidate, as: manager.selectedSport) {
                            session?.resolveAutomaticWorkoutCandidate(candidate)
                            detectedCandidate = nil
                        }
                    }
                } label: {
                    Label("Add to Apple Health", systemImage: "heart.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                HStack {
                    Button("Back") { detectedCandidate = nil }
                    Spacer()
                    Button("Not a Workout", role: .destructive) {
                        session?.resolveAutomaticWorkoutCandidate(candidate)
                        detectedCandidate = nil
                    }
                }
                .buttonStyle(.bordered)
            }
            .padding()
        }
    }

    private func beginReview(_ candidate: AutomaticWorkoutDetector.Candidate) {
        switch candidate.suggestedKind {
        case .walking: manager.selectedSport = .walkingOutdoor
        case .running: manager.selectedSport = .runningOutdoor
        case nil: manager.selectedSport = .other
        }
        detectedCandidate = candidate
    }

    private func candidateTitle(_ candidate: AutomaticWorkoutDetector.Candidate) -> String {
        switch candidate.suggestedKind {
        case .walking: return String(localized: "Possible Walk")
        case .running: return String(localized: "Possible Run")
        case nil: return String(localized: "Possible Workout")
        }
    }

    private func candidateSubtitle(_ candidate: AutomaticWorkoutDetector.Candidate) -> String {
        let df = DateFormatter()
        df.dateStyle = Calendar.current.isDateInToday(candidate.start) ? .none : .medium
        df.timeStyle = .short
        return "\(df.string(from: candidate.start)) · \(formattedDuration(candidate.duration))"
    }

    // MARK: - Active

    private var activeView: some View {
        // The readouts scroll when the viewport is too short for them; Pause and End stay pinned
        // below (see `LiveWorkoutScaffold` — they used to be laid out off-screen in landscape).
        LiveWorkoutScaffold {
            // Duration
            VStack(spacing: 4) {
                Text(formattedElapsed)
                    .font(.system(size: timerSize, weight: .bold, design: .monospaced))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .lineLimit(1).minimumScaleFactor(0.5)
                    .foregroundStyle(manager.isPaused ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                Text(manager.isPaused ? String(localized: "PAUSED") : manager.selectedSport.displayName.uppercased())
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(manager.isPaused ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
            }
            .padding(.top, 8)

            // Live HR
            HStack(spacing: 16) {
                VStack(spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        // Show the last REAL reading; dim it once it ages out (the ring's spot-read
                        // can't lock under motion — we never pretend a held value is live, #45).
                        if let hr = manager.currentHR {
                            Text("\(hr)").font(.system(size: hrSize, weight: .bold, design: .rounded))
                                .monospacedDigit().contentTransition(.numericText())
                                .lineLimit(1).minimumScaleFactor(0.5)
                                .foregroundStyle(manager.currentHRIsStale ? AnyShapeStyle(.secondary)
                                                                          : AnyShapeStyle(.red))
                        } else {
                            Text("--").font(.system(size: hrSize, weight: .bold, design: .rounded))
                                .lineLimit(1).minimumScaleFactor(0.5)
                                .foregroundStyle(.secondary)
                        }
                        Text("bpm").font(.subheadline).foregroundStyle(.secondary)
                    }
                    if manager.currentHR == nil || manager.currentHRIsStale {
                        Text("measuring…").font(.caption2).foregroundStyle(.orange)
                    } else {
                        Text("Heart Rate").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                VStack(spacing: 4) {
                    Text("\(manager.hrSampleCount)")
                        .font(.title2.weight(.semibold)).monospacedDigit()
                    Text("Readings").font(.caption2).foregroundStyle(.secondary)
                }
                if manager.selectedSport.isOutdoor {
                    Spacer()
                    VStack(spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 2) {
                            Text(distanceText)
                                .font(.title2.weight(.semibold)).monospacedDigit()
                            Text(distanceUnit.symbol).font(.caption).foregroundStyle(.secondary)
                        }
                        HStack(spacing: 3) {
                            if manager.gpsActive {
                                Image(systemName: "location.fill")
                                    .font(.caption2).foregroundStyle(.blue)
                            }
                            Text("Distance").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(.horizontal)

            // An indoor run or walk (#339): cadence and the step-based distance from the ring's steps.
            if IndoorStepWorkout.applies(to: manager.selectedSport) {
                IndoorRunLiveStats(cadence: manager.liveCadence, estimatedMeters: manager.liveEstimatedMeters,
                                   distanceUnit: distanceUnit)
                    .padding(.horizontal)
            }

            Divider()

            // Live zone bars
            VStack(alignment: .leading, spacing: 8) {
                Text("HR ZONES (live)")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(HRZone.allCases, id: \.rawValue) { zone in
                    ZoneBarRow(
                        zone: zone,
                        seconds: manager.liveZoneBreakdown.seconds(in: zone),
                        fraction: manager.liveZoneBreakdown.fraction(in: zone),
                        rangeText: manager.activeZones?.rangeText(of: zone)
                    )
                }
                if let note = manager.activeZones?.fallbackNote {
                    Text(note).font(.caption2).foregroundStyle(.secondary)
                }
                HeartRateZonesLink()
            }
            .padding(.horizontal)

            Spacer()

            // Indoor keep-alive needs location to hold the app alive while locked; if it's not
            // granted, the opt-in can't work — say so rather than failing silently.
            if manager.keepAliveUnavailable {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text("Location is off, so tracking will pause when the screen locks. Keep the app open, or enable location for OpenCircuit in Settings.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                .padding(.horizontal)
            }

            // #45 disclaimer
            Text("Live heart rate is best-effort; gaps are shown as gaps.")
                .font(.caption2).foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)

            if manager.isPaused {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "pause.circle").foregroundStyle(.orange)
                    Text("Paused. Time, heart rate and distance aren't counted until you resume.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                .padding(.horizontal)
            }

            // Pause / Resume, and a hold-to-end (the confirmations are below).
        } controls: {
            HStack(spacing: 12) {
                Button {
                    if manager.isPaused { manager.resume() } else { confirmPause = true }
                } label: {
                    Label(manager.isPaused ? String(localized: "Resume") : String(localized: "Pause"),
                          systemImage: manager.isPaused ? "play.fill" : "pause.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(manager.recordingState != .active)
                HoldToEndButton(title: String(localized: "End")) { confirmEnd = true }
            }
            .padding()
            .confirmationDialog("Pause this workout?", isPresented: $confirmPause, titleVisibility: .visible) {
                Button("Pause") { manager.pause() }
                Button("Keep Going", role: .cancel) {}
            } message: {
                Text("Time, heart rate and distance stop counting until you resume.")
            }
            .confirmationDialog("End this workout?", isPresented: $confirmEnd, titleVisibility: .visible) {
                Button("End and Save", role: .destructive) { Task { await manager.stop() } }
                Button("Keep Going", role: .cancel) {}
            } message: {
                Text("It will be saved to Apple Health.")
            }
        }
    }

    // MARK: - Summary

    private func summaryView(_ summary: WorkoutSummary) -> some View {
        ScrollView {
            VStack(spacing: 20) {
                // A saved workout's sets (#504, 132m), when its log matches this workout.
                WorkoutRunSummarySets(device: .ring, start: summary.startDate,
                                      savedToHealth: manager.finishedWorkoutSavedToHealth)
                    .padding(.horizontal)
                // Header
                VStack(spacing: 6) {
                    Image(systemName: summary.sport.systemImageName)
                        .font(.system(size: 40)).foregroundStyle(.blue)
                    Text(summary.sport.displayName)
                        .font(.title2.weight(.bold))
                    Text(summarySubtitle(summary))
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                .padding(.top)

                // Stats grid
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                    statCell(String(localized: "Duration"), formattedDuration(manager.finishedActiveSeconds ?? summary.durationSeconds))
                    if let avg = summary.avgHR {
                        statCell(String(localized: "Avg HR"), String(localized: "\(String(avg)) bpm"))
                    } else {
                        statCell(String(localized: "Avg HR"), "--")
                    }
                    if let max = summary.maxHR {
                        statCell(String(localized: "Max HR"), String(localized: "\(String(max)) bpm"))
                    } else {
                        statCell(String(localized: "Max HR"), "--")
                    }
                    if let kcal = summary.estimatedActiveKcal {
                        statCell(String(localized: "Active Cal (est.)"), String(localized: "\(String(Int(kcal.rounded()))) kcal"))
                    } else {
                        statCell(String(localized: "Active Cal (est.)"), "--")
                    }
                    statCell(String(localized: "HR Readings"), "\(summary.hrSampleCount)")
                    if let dist = summary.distanceMeters {
                        statCell(String(localized: "Distance"), UnitsFormatter.distance(dist, unit: distanceUnit, fractionDigits: 2))
                    }
                }
                .padding(.horizontal)

                // Zone chart
                VStack(alignment: .leading, spacing: 8) {
                    Text("HR ZONE DISTRIBUTION").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    if summary.zoneBreakdown.totalZoneSeconds > 0 {
                        ForEach(HRZone.allCases, id: \.rawValue) { zone in
                            ZoneBarRow(
                                zone: zone,
                                seconds: summary.zoneBreakdown.seconds(in: zone),
                                fraction: summary.zoneBreakdown.fraction(in: zone)
                            )
                        }
                    } else {
                        Text("No HR zone data captured (insufficient readings).")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal)

                // An indoor run or walk (#339): cadence, the distance and the treadmill prompt.
                if let indoor = manager.indoorRun {
                    IndoorRunSummarySection(finish: indoor, distanceUnit: distanceUnit)
                        .padding(.horizontal)
                }

                // Training load, and the VO₂ max estimate for an outdoor run (#232). An indoor run's
                // comes from its prompt (#339).
                WorkoutTrainingMetricsSection(summary: summary,
                                              vo2Outcome: manager.indoorRun?.vo2MaxOutcome ?? manager.vo2MaxOutcome,
                                              vo2HealthStatus: manager.indoorRun.map(\.vo2MaxHealthStatus) ?? manager.vo2MaxHealthStatus,
                                              distanceUnit: distanceUnit)
                    .padding(.horizontal)

                // Honesty notes
                VStack(alignment: .leading, spacing: 6) {
                    if summary.hrSampleCount < 30 {
                        noteRow(icon: "exclamationmark.triangle", color: .orange,
                                text: String(localized: "Few HR readings captured (\(String(summary.hrSampleCount))). Live heart rate is best-effort — the ring may have missed updates."))
                    }
                    if summary.estimatedActiveKcal != nil {
                        // Label the ACTUAL source: an HR-based energy estimate when HR was captured,
                        // else the GPS-distance fallback (a zero-HR walk's calories come from
                        // distance x body mass).
                        noteRow(icon: "info.circle", color: .secondary,
                                text: summary.hrSampleCount > 0
                                    ? String(localized: "Active calories are an ESTIMATE (from your heart rate, duration, age and body mass — not ring sensor data).")
                                    : String(localized: "Active calories are an ESTIMATE (from GPS distance x body mass — HR didn't lock; not ring sensor data)."))
                    }
                    if summary.hasRoute {
                        noteRow(icon: "location.fill", color: .blue,
                                text: String(localized: "GPS route captured and saved to Apple Health."))
                    } else if summary.sport.isOutdoor {
                        noteRow(icon: "location.slash", color: .secondary,
                                text: String(localized: "No GPS route — location access is off for OpenCircuit."))
                    }
                    if manager.indoorRun?.savePending == true {
                        // 84j: an indoor run or walk waits for its distance prompt (the note is in its section).
                        noteRow(icon: "clock", color: .secondary,
                                text: String(localized: "Not in Apple Health yet: waiting for the treadmill distance."))
                    } else if manager.indoorRun?.workoutSaved == false {
                        noteRow(icon: "exclamationmark.triangle", color: .orange,
                                text: String(localized: "Apple Health didn't accept this workout, so it isn't in Health."))
                    } else {
                        noteRow(icon: "checkmark.circle", color: .green,
                                text: String(localized: "Workout saved to Apple Health."))
                    }
                }
                .padding(.horizontal)

                Button("Done") {
                    manager.reset()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .padding()
            }
        }
    }

    // MARK: - Helpers

    private var formattedElapsed: String {
        let t = Int(manager.elapsedSeconds)
        let h = t / 3600
        let m = (t % 3600) / 60
        let s = t % 60
        if h > 0 { return OnScreenFormat.string(format: "%d:%02d:%02d", h, m, s) }
        return OnScreenFormat.string(format: "%02d:%02d", m, s)
    }

    private var distanceText: String {
        let v = distanceUnit.convert(fromMeters: manager.distanceMeters ?? 0)
        return OnScreenFormat.string(format: "%.2f", v)
    }

    private func formattedDuration(_ seconds: TimeInterval) -> String {
        let t = Int(seconds)
        let h = t / 3600; let m = (t % 3600) / 60; let s = t % 60
        if h > 0 { return OnScreenFormat.string(format: String(localized: "%dh %02dm"), h, m) }
        return OnScreenFormat.string(format: String(localized: "%dm %02ds"), m, s)
    }

    private func summarySubtitle(_ s: WorkoutSummary) -> String {
        let df = DateFormatter(); df.dateStyle = .medium; df.timeStyle = .short
        return df.string(from: s.startDate)
    }

    @ViewBuilder
    private func statCell(_ label: String, _ value: String) -> some View {
        VStack(spacing: 4) {
            Text(value).font(.title3.weight(.bold)).monospacedDigit()
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12)
            .fill(Color(.secondarySystemGroupedBackground)))
    }

    @ViewBuilder
    private func noteRow(icon: String, color: Color, text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon).foregroundStyle(color).frame(width: 16)
            Text(text).font(.caption).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Sport button

struct SportButton: View {   // also the strap's picker (StrapWorkoutView, #227)
    let sport: WorkoutSportType
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: sport.systemImageName)
                    .font(.title2)
                Text(sport.displayName)
                    .font(.caption.weight(.medium))
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 12)
                .fill(selected
                      ? Color.blue.opacity(0.15)
                      : Color(.secondarySystemGroupedBackground)))
            .overlay(RoundedRectangle(cornerRadius: 12)
                .stroke(selected ? Color.blue : Color.clear, lineWidth: 2))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Zone bar row

struct ZoneBarRow: View {   // also the strap's zones (StrapWorkoutView, #227)
    let zone: HRZone
    let seconds: Double
    let fraction: Double
    /// The zone's bpm range ("120–139 bpm"), when the caller knows the zones in force.
    var rangeText: String?

    private var zoneColor: Color {
        switch zone {
        case .warmUp:    return .blue
        case .fatBurn:   return .green
        case .aerobic:   return .yellow
        case .anaerobic: return .orange
        case .extreme:   return .red
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 0) {
                Text(zone.displayName)
                    .font(.caption).foregroundStyle(.secondary)
                if let rangeText {
                    Text(rangeText).font(.caption2).foregroundStyle(.tertiary)
                }
            }
            .frame(width: 80, alignment: .leading)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color(.systemFill))
                        .frame(height: 14)
                    RoundedRectangle(cornerRadius: 4)
                        .fill(zoneColor.opacity(0.8))
                        .frame(width: max(geo.size.width * fraction, fraction > 0 ? 4 : 0),
                               height: 14)
                        .animation(.easeInOut(duration: 0.3), value: fraction)
                }
            }
            .frame(height: 14)
            Text(formattedTime)
                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                .frame(width: 44, alignment: .trailing)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.accessibilityLabel(zone: zone, seconds: seconds, rangeText: rangeText))
    }

    /// "Zone 2, 120 to 139 beats per minute, 3 minutes 10 seconds".
    static func accessibilityLabel(zone: HRZone, seconds: Double, rangeText: String?) -> String {
        var parts = [zone.displayName]
        if let rangeText {
            // The spoken words come from the catalog (#397): the range text's own "–"/"bpm" are the same in
            // every language, but what VoiceOver says for them is not.
            parts.append(rangeText.replacingOccurrences(of: "–", with: String(localized: "a11y.zoneRange.to", defaultValue: " to ", comment: "VoiceOver, between the two bpm of a zone range: 120 to 139 beats per minute"))
                .replacingOccurrences(of: "+ bpm", with: String(localized: "a11y.zoneRange.andUp", defaultValue: " beats per minute and up", comment: "VoiceOver, after the lower bound of the top zone: 180 beats per minute and up"))
                .replacingOccurrences(of: " bpm", with: String(localized: "a11y.zoneRange.bpm", defaultValue: " beats per minute", comment: "VoiceOver, after a zone range: 120 to 139 beats per minute")))
        }
        let t = Int(seconds)
        parts.append(t == 0 ? String(localized: "no time") : t < 60 ? String(localized: "\(String(t)) seconds") : String(localized: "\(String(t / 60)) minutes \(String(t % 60)) seconds"))
        return parts.joined(separator: ", ")
    }

    private var formattedTime: String {
        let t = Int(seconds)
        if t == 0 { return "  0:00" }
        let m = t / 60; let s = t % 60
        return OnScreenFormat.string(format: "%2d:%02d", m, s)
    }
}
