import SwiftUI
import OpenCircuitKit
import ZeppKit

// The strap's workout screens (#227): the same layout as the ring's `WorkoutView` (sport picker →
// live session → summary, with its `SportButton` and `ZoneBarRow`), plus pause/resume and the
// strap's own honesty notes. The ring's view is not changed.

struct StrapWorkoutView: View {
    let recorder: StrapWorkoutRecorder
    /// Pause and End each ask first (#283).
    @State private var confirmPause = false
    @State private var confirmEnd = false
    let session: HelioSession?
    /// The strap's own workout records waiting for review (#226, decision 91d).
    var detected: StrapDetectedWorkouts = .shared
    @State private var reviewing: StrapDetectedWorkout?
    @Environment(\.dismiss) private var dismiss

    @ScaledMetric(relativeTo: .largeTitle) private var timerSize: CGFloat = 56
    @ScaledMetric(relativeTo: .title) private var hrSize: CGFloat = 40
    @AppStorage("units.distance") private var distUnitRaw = DistanceUnit.localeDefault.rawValue
    private var distanceUnit: DistanceUnit { DistanceUnit(rawValue: distUnitRaw) ?? .metric }

    /// The running workout has a saved workout's run (#504, 132d).
    private var runOwnsWorkout: Bool {
        WorkoutRunCoordinator.shared.owns(device: .strap, start: recorder.isRecording ? recorder.ledger?.start : nil)
    }

    var body: some View {
        NavigationStack {
            Group {
                switch recorder.state {
                case .idle:
                    if let reviewing {
                        StrapDetectedWorkoutReview(item: reviewing, detected: detected) { self.reviewing = nil }
                    } else {
                        idleView
                    }
                case .active:
                    // A saved workout's run (#504, 132d) in place of the live screen; a workout started
                    // the old way looks as before.
                    if runOwnsWorkout {
                        WorkoutRunView(coordinator: .shared)
                    } else {
                        activeView
                    }
                case .finishing:
                    ProgressView("Saving workout…").padding()
                case .measuringRecovery(let summary, let saved), .finished(let summary, let saved):
                    summaryView(summary, saved: saved)
                        // 84j: the summary going away (Done, the sheet dismissed) saves an indoor workout
                        // still waiting for its distance prompt. Saves only; it ends no recording.
                        .onDisappear { recorder.summaryDismissed() }
                case .error(let message):
                    VStack(spacing: 16) {
                        Image(systemName: "exclamationmark.triangle.fill").font(.largeTitle).foregroundStyle(.orange)
                        Text("Workout error").font(.title3.weight(.semibold))
                        Text(message).font(.caption).foregroundStyle(.secondary)
                        Button("Dismiss") { recorder.reset(); dismiss() }.buttonStyle(.bordered)
                    }
                    .padding()
                }
            }
            .navigationTitle("Workout")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if recorder.state == .idle { Button("Cancel") { dismiss() } }
                    // The run screen keeps the list button on the right, so Minimize moves left.
                    // A value still being typed is saved first; an invalid one keeps the screen up (132q-1).
                    if recorder.isRecording && runOwnsWorkout {
                        Button("Minimize") { if WorkoutRunCoordinator.shared.prepareToMinimize() { dismiss() } }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    // As the ring's: closing the sheet only puts the recording in the background.
                    if recorder.isRecording && !runOwnsWorkout { Button("Minimize") { dismiss() } }
                }
            }
        }
    }

    // MARK: Idle

    private var idleView: some View {
        StartWorkoutScaffold(sport: recorder.selectedSport,
                             detail: recorder.asksWrist
                                ? (recorder.strapWrist == .left ? StrapWorkoutCopy.leftWrist : StrapWorkoutCopy.rightWrist) : nil,
                             canStart: recorder.canStart(session),
                             start: { recorder.start() }) {
            StrapDetectedWorkoutSection(items: detected.items) { reviewing = $0 }
            Text("SELECT SPORT")
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 110))], spacing: 12) {
                ForEach(WorkoutSportType.allCases, id: \.rawValue) { sport in
                    SportButton(sport: sport, selected: recorder.selectedSport == sport) {
                        recorder.selectedSport = sport
                    }
                }
            }
            if recorder.asksWrist {
                StrapWristPicker(wrist: Binding(get: { recorder.strapWrist }, set: { recorder.strapWrist = $0 }))
            }
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "info.circle").foregroundStyle(.secondary)
                Text(StrapWorkoutCopy.idleInfo(recorder.selectedSport))
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color(.secondarySystemGroupedBackground)))
            if recorder.selectedSport.isOutdoor {
                HStack(spacing: 6) {
                    Image(systemName: "location.fill").foregroundStyle(.blue)
                    Text("GPS route will be captured using your phone's location.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        } notes: {
            if let pending = WorkoutShortcutInbox.shared.pending, pending.sport == recorder.selectedSport {
                Label("Your shortcut starts this workout as soon as the strap is ready. Close this to cancel.",
                      systemImage: "bolt.fill")
                    .font(.caption).foregroundStyle(.blue)
                    .multilineTextAlignment(.center)
            }
            if let reason = startBlockedReason {
                Text(reason).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
        }
    }

    private var startBlockedReason: String? {
        guard let session else { return String(localized: "Connect the strap to start a workout.") }
        if session.syncing { return String(localized: "Waiting for the strap's sync to finish…") }
        if !session.ready { return String(localized: "Connect the strap to start a workout.") }
        if !session.canStreamHeartRate { return String(localized: "Workouts need the strap's live heart rate, which needs its key.") }
        return nil
    }

    // MARK: Active

    private var activeView: some View {
        // The readouts scroll when the viewport is too short for them; Pause and End stay pinned
        // below (see `LiveWorkoutScaffold` — they used to be laid out off-screen in landscape).
        LiveWorkoutScaffold {
            VStack(spacing: 4) {
                Text(Self.clock(recorder.activeSeconds))
                    .font(.system(size: timerSize, weight: .bold, design: .monospaced))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .lineLimit(1).minimumScaleFactor(0.5)
                    .foregroundStyle(recorder.isPaused ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                Text(recorder.isPaused ? String(localized: "PAUSED") : recorder.selectedSport.displayName.uppercased())
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(recorder.isPaused ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
            }
            .padding(.top, 8)

            HStack(spacing: 16) {
                VStack(spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        if let hr = recorder.currentHR, !recorder.linkDown {
                            Text("\(hr)").font(.system(size: hrSize, weight: .bold, design: .rounded))
                                .monospacedDigit().contentTransition(.numericText())
                                .lineLimit(1).minimumScaleFactor(0.5)
                                .foregroundStyle(recorder.currentHRIsStale ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                        } else {
                            Text("--").font(.system(size: hrSize, weight: .bold, design: .rounded))
                                .lineLimit(1).minimumScaleFactor(0.5).foregroundStyle(.secondary)
                        }
                        Text("bpm").font(.subheadline).foregroundStyle(.secondary)
                    }
                    if recorder.linkDown {
                        Text("strap disconnected").font(.caption2).foregroundStyle(.orange)
                    } else if recorder.currentHR == nil || recorder.currentHRIsStale {
                        Text("measuring…").font(.caption2).foregroundStyle(.orange)
                    } else {
                        Text("Heart Rate").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                VStack(spacing: 4) {
                    Text("\(recorder.hrSampleCount)").font(.title2.weight(.semibold)).monospacedDigit()
                    Text("Readings").font(.caption2).foregroundStyle(.secondary)
                }
                if recorder.selectedSport.isOutdoor {
                    Spacer()
                    VStack(spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 2) {
                            Text(OnScreenFormat.string(format: "%.2f", distanceUnit.convert(fromMeters: recorder.location.distanceMeters ?? 0)))
                                .font(.title2.weight(.semibold)).monospacedDigit()
                            Text(distanceUnit.symbol).font(.caption).foregroundStyle(.secondary)
                        }
                        HStack(spacing: 3) {
                            if recorder.location.gpsActive {
                                Image(systemName: "location.fill").font(.caption2).foregroundStyle(.blue)
                            }
                            Text("Distance").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(.horizontal)

            // An indoor run or walk (#339): cadence and the step-based distance.
            if IndoorStepWorkout.applies(to: recorder.selectedSport) {
                IndoorRunLiveStats(cadence: recorder.liveCadence, estimatedMeters: recorder.liveEstimatedMeters,
                                   distanceUnit: distanceUnit)
                    .padding(.horizontal)
            }

            // The strap's workout mode (#359, 89e): its swing count and its own kcal, when its frames
            // carry them. Heart rate above stays the 0x2A37 stream (89d).
            if recorder.strapSwings != nil || recorder.strapKilocalories != nil {
                HStack(spacing: 16) {
                    if let swings = recorder.strapSwings {
                        VStack(spacing: 4) {
                            Text("\(swings)").font(.title2.weight(.semibold)).monospacedDigit()
                                .contentTransition(.numericText())
                            Text("Swings").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if let kcal = recorder.strapKilocalories {
                        Text(StrapWorkoutCopy.strapEstimate(kcal)).font(.subheadline).foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
                .padding(.horizontal)
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text("HR ZONES (live)").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(HRZone.allCases, id: \.rawValue) { zone in
                    ZoneBarRow(zone: zone,
                               seconds: recorder.liveZoneBreakdown.seconds(in: zone),
                               fraction: recorder.liveZoneBreakdown.fraction(in: zone),
                               rangeText: recorder.activeZones.rangeText(of: zone))
                }
                if let note = recorder.activeZones.fallbackNote {
                    Text(note).font(.caption2).foregroundStyle(.secondary)
                }
                HeartRateZonesLink()
            }
            .padding(.horizontal)

            Spacer()

            if recorder.linkDown {
                notice("antenna.radiowaves.left.and.right.slash",
                       String(localized: "The strap is disconnected. The workout keeps running, and heart rate resumes when it reconnects."))
            } else if recorder.isPaused {
                notice("pause.circle", String(localized: "Paused. Time, heart rate and distance aren't counted until you resume."))
            }
            if recorder.workoutModeStatus == .unavailable {
                // 89c: one quiet line, nothing alarming: live heart rate still flows.
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "info.circle").foregroundStyle(.secondary)
                    Text(StrapWorkoutCopy.workoutModeUnavailable).font(.caption2).foregroundStyle(.secondary)
                }
                .padding(.horizontal)
            }
            if recorder.strapHRSilent {
                // Triage 2026-12-18: heart rate isn't arriving (the diagnostics line says why);
                // say so instead of a silent "--" for the whole workout.
                notice("heart.slash", StrapWorkoutCopy.heartRateSilent)
            }
            if recorder.strapBroadcastOn { Text(StrapLiveHeartRate.broadcastOnCopy).font(.caption2).foregroundStyle(.secondary).padding(.horizontal) }   // decision 121g
            if recorder.location.keepAliveUnavailable {
                notice("exclamationmark.triangle.fill",
                       String(localized: "Location is off, so tracking will pause when the screen locks. Keep the app open, or enable location for OpenCircuit in Settings."))
            }

            // Pause asks first, End needs a hold and then asks (#283): one mis-tap must not do either.
        } controls: {
            HStack(spacing: 12) {
                Button {
                    if recorder.isPaused { recorder.resume() } else { confirmPause = true }
                } label: {
                    Label(recorder.isPaused ? String(localized: "Resume") : String(localized: "Pause"),
                          systemImage: recorder.isPaused ? "play.fill" : "pause.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                HoldToEndButton(title: String(localized: "End")) { confirmEnd = true }
            }
            .padding()
            .confirmationDialog("Pause this workout?", isPresented: $confirmPause, titleVisibility: .visible) {
                Button("Pause") { recorder.pause() }
                Button("Keep Going", role: .cancel) {}
            } message: {
                Text("Time, heart rate and distance stop counting until you resume.")
            }
            .confirmationDialog("End this workout?", isPresented: $confirmEnd, titleVisibility: .visible) {
                Button("End and Save", role: .destructive) { Task { await recorder.end() } }
                Button("Keep Going", role: .cancel) {}
            } message: {
                Text("It will be saved to Apple Health.")
            }
        }
    }

    private func notice(_ icon: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon).foregroundStyle(.orange)
            Text(text).font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.horizontal)
    }

    // MARK: Summary

    private func summaryView(_ result: StrapWorkoutSummary, saved: Bool) -> some View {
        let summary = result.summary
        return ScrollView {
            VStack(spacing: 20) {
                // A saved workout's sets (#504, 132m), when its log matches this workout.
                WorkoutRunSummarySets(device: .strap, start: summary.startDate, savedToHealth: saved)
                    .padding(.horizontal)
                VStack(spacing: 6) {
                    Image(systemName: summary.sport.systemImageName).font(.system(size: 40)).foregroundStyle(.blue)
                    Text(summary.sport.displayName).font(.title2.weight(.bold))
                    Text(summary.startDate.formatted(date: .abbreviated, time: .shortened))
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                .padding(.top)

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                    statCell(String(localized: "Duration"), Self.duration(result.activeSeconds))
                    statCell(String(localized: "Avg HR"), summary.avgHR.map { String(localized: "\(String($0)) bpm") } ?? "--")
                    statCell(String(localized: "Max HR"), summary.maxHR.map { String(localized: "\(String($0)) bpm") } ?? "--")
                    statCell(String(localized: "Active Cal (est.)"), summary.estimatedActiveKcal.map { String(localized: "\(String(Int($0.rounded()))) kcal") } ?? "--")
                    statCell(String(localized: "HR Readings"), "\(summary.hrSampleCount)")
                    if let distance = summary.distanceMeters {
                        statCell(String(localized: "Distance"), UnitsFormatter.distance(distance, unit: distanceUnit, fractionDigits: 2))
                    }
                    // The strap's workout mode (#359, 89e), when its frames carried them.
                    if let swings = recorder.strapSwings {
                        statCell(String(localized: "Swings"), "\(swings)")
                    }
                    if let kcal = recorder.strapKilocalories {
                        statCell(String(localized: "Strap estimate"), String(localized: "\(String(kcal)) kcal"))
                    }
                }
                .padding(.horizontal)

                VStack(alignment: .leading, spacing: 8) {
                    Text("HR ZONE DISTRIBUTION").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    if summary.zoneBreakdown.totalZoneSeconds > 0 {
                        ForEach(HRZone.allCases, id: \.rawValue) { zone in
                            ZoneBarRow(zone: zone, seconds: summary.zoneBreakdown.seconds(in: zone),
                                       fraction: summary.zoneBreakdown.fraction(in: zone))
                        }
                    } else {
                        Text("No HR zone data captured (no readings from the strap).")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal)

                // Heart rate recovery (#337): the countdown and Skip while the window is open, then
                // the result or why there is none.
                recoverySection
                    .padding(.horizontal)

                // An indoor run or walk (#339): cadence, the distance and the treadmill prompt.
                if let indoor = recorder.indoorRun {
                    IndoorRunSummarySection(finish: indoor, distanceUnit: distanceUnit)
                        .padding(.horizontal)
                }

                // Training load, and the VO₂ max estimate for an outdoor run (#232) — the ring's
                // section, over the strap's heart rate. An indoor run's comes from its prompt (#339).
                WorkoutTrainingMetricsSection(summary: summary,
                                              vo2Outcome: recorder.indoorRun?.vo2MaxOutcome ?? recorder.vo2MaxOutcome,
                                              vo2HealthStatus: recorder.indoorRun.map(\.vo2MaxHealthStatus) ?? recorder.vo2MaxHealthStatus,
                                              distanceUnit: distanceUnit)
                    .padding(.horizontal)

                VStack(alignment: .leading, spacing: 6) {
                    noteRow("iphone", .secondary, StrapWorkoutCopy.totalsNote(hasRoute: summary.hasRoute,
                                                                             workoutMode: recorder.workoutModeStatus))
                    if recorder.strapKilocalories != nil {
                        noteRow("info.circle", .secondary, StrapWorkoutCopy.strapEstimateNote)
                    }
                    if !result.pauses.isEmpty {
                        noteRow("pause.circle", .secondary,
                                StrapWorkoutCopy.paused(result.pauses.count,
                                                        for: Self.duration(result.pauses.reduce(0) { $0 + $1.duration })))
                    }
                    if result.gapSeconds >= 1 {
                        noteRow("antenna.radiowaves.left.and.right.slash", .orange,
                                String(localized: "No heart rate for \(Self.duration(result.gapSeconds)) while the strap was disconnected. That time has no readings and no zone time."))
                    }
                    if recorder.showsLowHeartRateNote {
                        // Decision 88: informational, display only.
                        noteRow("info.circle", .secondary, StrapWorkoutLowHeartRateNote.text)
                    }
                    if summary.estimatedActiveKcal != nil {
                        noteRow("info.circle", .secondary, summary.hrSampleCount > 0
                                ? String(localized: "Active calories are an ESTIMATE (from your heart rate, active time, age and body mass; not strap sensor data).")
                                : String(localized: "Active calories are an ESTIMATE (from GPS distance x body mass; no heart rate was recorded)."))
                    }
                    if summary.hrSampleCount > 0 {
                        // Diagnostic (on-demand HRV needs beat-to-beat intervals; whether the Helio
                        // sends them is unknown, ZEPP_PROTOCOL.md §7.1).
                        noteRow("waveform.path.ecg", .secondary, recorder.rrIntervalCount > 0
                                ? String(localized: "The strap sent beat-to-beat (RR) intervals during this workout (\(String(recorder.rrIntervalCount))).")
                                : String(localized: "The strap sent no beat-to-beat (RR) intervals during this workout, only heart rate."))
                    }
                    if summary.hasRoute {
                        noteRow("location.fill", .blue, saved ? String(localized: "GPS route captured and saved to Apple Health.") : String(localized: "GPS route captured."))
                    } else if summary.sport.isOutdoor {
                        noteRow("location.slash", .secondary, String(localized: "No GPS route — location access is off for OpenCircuit."))
                    }
                    if recorder.workoutSavePending {
                        // 84j: an indoor run or walk waits for its distance prompt (the note is in its section).
                        noteRow("clock", .secondary, String(localized: "Not in Apple Health yet: waiting for the treadmill distance."))
                    } else if saved {
                        noteRow("checkmark.circle", .green, String(localized: "Workout saved to Apple Health."))
                    } else {
                        noteRow("exclamationmark.triangle", .orange, String(localized: "Apple Health didn't accept this workout, so it isn't in Health."))
                    }
                }
                .padding(.horizontal)

                // Not while the recovery window is open: Skip ends it first.
                if !recorder.isMeasuringRecovery {
                    Button("Done") { recorder.reset(); dismiss() }
                        .buttonStyle(.borderedProminent)
                        .padding()
                }
            }
        }
    }

    @ViewBuilder
    private var recoverySection: some View {
        if recorder.isMeasuringRecovery, let mark = recorder.recoveryMarkAt {
            VStack(alignment: .leading, spacing: 8) {
                Text("HEART RATE RECOVERY").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let remaining = mark.timeIntervalSince(context.date)
                    HStack(alignment: .firstTextBaseline) {
                        Text(remaining > 0 ? Self.clock(remaining.rounded(.up)) : String(localized: "Last reading…"))
                            .font(.title2.weight(.bold)).monospacedDigit()
                        Spacer()
                        if let hr = recorder.currentHR, !recorder.currentHRIsStale {
                            Text("\(hr) bpm").font(.title3.weight(.semibold)).monospacedDigit().foregroundStyle(.red)
                        }
                    }
                }
                Text("Stay still for the most accurate recovery reading.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Skip") { recorder.skipRecovery() }
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity)
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemGroupedBackground)))
        } else if let outcome = recorder.heartRateRecovery {
            VStack(alignment: .leading, spacing: 6) {
                Text("HEART RATE RECOVERY").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Text(HeartRateRecoveryText.headline(outcome)).font(.subheadline.weight(.semibold))
                ForEach(HeartRateRecoveryText.reasons(outcome, closedBy: recorder.recoveryClosedBy), id: \.self) { reason in
                    Text(reason).font(.caption).foregroundStyle(.secondary)
                }
                if let note = Self.recoveryHealthNote(recorder.recoveryHealthStatus) {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// What reached Apple Health from the recovery window, when something didn't.
    static func recoveryHealthNote(_ status: (readings: HeartRateRecoveryHealthStatus?,
                                              cardioRecovery: HeartRateRecoveryHealthStatus?)?) -> String? {
        guard let status else { return nil }
        var notes: [String] = []
        switch status.readings {
        case .failed?: notes.append(String(localized: "The heart rate after End didn't reach Apple Health."))
        case .notConnected?: notes.append(String(localized: "The heart rate after End isn't in Apple Health: Health isn't connected."))
        default: break
        }
        switch status.cardioRecovery {
        case .saved?: notes.append(String(localized: "1-minute recovery saved to Apple Health as Cardio Recovery."))
        case .sharingOff?: notes.append(String(localized: "Cardio Recovery isn't saved: it's turned off for OpenCircuit in Apple Health."))
        case .notConnected?: notes.append(String(localized: "Cardio Recovery isn't saved: Apple Health hasn't allowed it yet. OpenCircuit asks the next time it opens."))
        case .failed?: notes.append(String(localized: "Apple Health didn't accept the Cardio Recovery value."))
        case nil: break
        }
        return notes.isEmpty ? nil : notes.joined(separator: " ")
    }

    private func statCell(_ label: String, _ value: String) -> some View {
        VStack(spacing: 4) {
            Text(value).font(.title3.weight(.bold)).monospacedDigit()
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemGroupedBackground)))
    }

    private func noteRow(_ icon: String, _ color: Color, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon).foregroundStyle(color).frame(width: 16)
            Text(text).font(.caption).foregroundStyle(.secondary)
        }
    }

    // MARK: Formatting (the ring's shapes)

    static func clock(_ seconds: TimeInterval) -> String {
        let t = Int(seconds)
        let h = t / 3600, m = (t % 3600) / 60, s = t % 60
        return h > 0 ? OnScreenFormat.string(format: "%d:%02d:%02d", h, m, s) : OnScreenFormat.string(format: "%02d:%02d", m, s)
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let t = Int(seconds)
        let h = t / 3600, m = (t % 3600) / 60, s = t % 60
        return h > 0 ? OnScreenFormat.string(format: String(localized: "%dh %02dm"), h, m) : OnScreenFormat.string(format: String(localized: "%dm %02ds"), m, s)
    }
}

// MARK: - The Activity tab's entry

/// The strap's WORKOUT card, the ring's card's twin (`ContentView.workoutCard`), with the same way
/// back into a running session.
struct StrapWorkoutCard: View {
    let recorder: StrapWorkoutRecorder
    @Binding var show: Bool

    var body: some View {
        Button { show = true } label: {
            OCCard {
                HStack(spacing: 8) {
                    Image(systemName: "figure.run").foregroundStyle(.blue)
                    Text("WORKOUT").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                }
                if recorder.isRecording {
                    Label("\(recorder.isPaused ? "Paused" : "Recording") \(recorder.selectedSport.displayName) — tap to open",
                          systemImage: recorder.isPaused ? "pause.circle" : "record.circle")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(recorder.isPaused ? .orange : .red)
                } else {
                    Text("Record a workout with the strap's heart rate, zones + GPS route (outdoor)")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Hooks on the dashboard

/// Everything the strap's workout hangs on `ContentView`, in one modifier: the sheet, the launch-time
/// recovery offer and landing pass, and the interrupted-workout alert. For a ring-only install the
/// launch work reads one absent file and does nothing.
struct StrapWorkoutHooks: ViewModifier {
    let recorder: StrapWorkoutRecorder
    let session: HelioSession?
    let ringManager: WorkoutSessionManager
    @Binding var show: Bool
    let onWorkoutsChanged: () -> Void

    /// The alert's answers, order-free (#296).
    private var recoveryAlert: StrapRecoveryAlert {
        StrapRecoveryAlert(recorder: recorder, onSaved: onWorkoutsChanged)
    }

    func body(content: Content) -> some View {
        content
            // One app-lifetime observer handles either active device; it pauses locally and asks
            // before resuming after the last call ends (#283).
            .modifier(WorkoutCallPausePrompt(coordinator: .shared))
            .onAppear {
                WorkoutCallPauseCoordinator.shared.start(ring: ringManager)
                // Review-indoor-run-b S3: an indoor workout saved after its prompt (84j) reloads the
                // history and Today's recent workouts once it is in Health, not when the sheet closed.
                recorder.onDeferredWorkoutSaved = onWorkoutsChanged
                ringManager.onDeferredWorkoutSaved = onWorkoutsChanged
                // #226 (91d): a strap record saved from the review appears in the history.
                StrapDetectedWorkouts.shared.onWorkoutsChanged = onWorkoutsChanged
            }
            .task {
                recorder.resolveOrphan()
                recorder.landPendingHeartRate()
                if recorder.recoverable != nil { show = false }
            }
            .sheet(isPresented: $show, onDismiss: {
                onWorkoutsChanged()
                // A terminal state must not outlive its sheet (the ring's rule, same reason).
                switch recorder.state {
                case .finished, .error: recorder.reset()
                // Closed by anything but Skip while the recovery window is open (#337): the window
                // ends with what it has, then the summary goes as above.
                case .measuringRecovery:
                    recorder.skipRecovery()
                    recorder.reset()
                default: break
                }
            }) {
                StrapWorkoutView(recorder: recorder, session: session)
                    // The countdown stays up until Skip or the window's end (82b).
                    .interactiveDismissDisabled(recorder.isMeasuringRecovery)
            }
            .alert("Interrupted workout", isPresented: Binding(
                get: { recoveryAlert.isPresented },
                set: { recoveryAlert.setPresented($0) })
            ) {
                // A saved workout's set log is kept on Save and deleted on Discard (#504, 132l).
                Button("Save to Health") {
                    StrapRecoveryAnswers.save(recoveryAlert, recorder: recorder, runs: .shared)
                }
                Button("Discard", role: .destructive) {
                    StrapRecoveryAnswers.discard(recoveryAlert, recorder: recorder, runs: .shared)
                }
                Button("Not Now", role: .cancel) { recoveryAlert.notNow() }
            } message: {
                if let recovered = recorder.recoverable { Text(Self.message(recovered)) }
            }
    }

    static func message(_ recovered: RecoveredStrapWorkout) -> String {
        let start = recovered.ledger.start.formatted(date: .abbreviated, time: .shortened)
        let readings = recovered.samples.count
        let sport = recovered.sport.displayName, length = StrapWorkoutView.duration(recovered.activeSeconds)
        // One whole sentence per count (#397, decision 101a): German needs the count's noun in the
        // dative after "with", which a separately translated count fragment can't give. N other than
        // 1 reads as the plural in every shipped language.
        return (readings == 1
            ? String(localized: "OpenCircuit closed during a strap workout on \(start). It can be saved as \(sport), \(length) long, with 1 heart-rate reading. It ends at the last reading the app received, so it may be short. The GPS route isn't kept.")
            : String(localized: "OpenCircuit closed during a strap workout on \(start). It can be saved as \(sport), \(length) long, with \(String(readings)) heart-rate readings. It ends at the last reading the app received, so it may be short. The GPS route isn't kept."))
            // 89n: Discard can't take back what the strap saved in its own workout mode.
            + (recovered.workoutMode?.ranWithWorkoutMode == true ? " " + StrapWorkoutCopy.strapMayKeepRecord : "")
    }
}

/// The strap workout screen's copy that depends on the strap's workout mode (#359, decision 89).
enum StrapWorkoutCopy {
    /// 89n, verbatim: a discard can't remove what the strap saved (its end always saves, 89j).
    static let strapMayKeepRecord = String(localized: "The strap may still keep a record of this workout in Zepp.")

    /// 90c, verbatim: the wrist control for tennis and pickleball.
    static let wristLabel = String(localized: "Strap on")
    static let leftWrist = String(localized: "Left wrist")
    static let rightWrist = String(localized: "Right wrist")

    /// 89c, verbatim: the one quiet line of a fallback.
    static let workoutModeUnavailable = String(localized: "Strap workout mode unavailable for this sport; recording continues.")

    /// Triage 2026-12-18: the stream is on but nothing valid has arrived (or it couldn't be turned
    /// on). True whatever the cause; the diagnostics bundle carries the counts and codes.
    static let heartRateSilent = String(localized: "No heart rate is arriving from the strap. Time, steps and distance still count.")

    /// 89e: the strap's own kcal, live and on the summary's line.
    static func strapEstimate(_ kcal: Int) -> String { String(localized: "Strap estimate · \(String(kcal)) kcal") }

    /// "Paused 2 times for 1:05 in total; …". One whole sentence per count (#397, decision 101a); N
    /// other than 1 reads as the plural in every shipped language.
    static func paused(_ n: Int, for total: String) -> String {
        n == 1 ? String(localized: "Paused 1 time for \(total) in total; that time isn't counted.")
            : String(localized: "Paused \(String(n)) times for \(total) in total; that time isn't counted.")
    }

    static let strapEstimateNote = String(localized: "The strap estimate is the strap's own calorie count from its workout mode. Apple Health gets OpenCircuit's estimate above, not this one.")

    /// Before Start: what the workout does for the sport picked.
    static func idleInfo(_ sport: WorkoutSportType) -> String {
        let common = String(localized: "OpenCircuit records this workout on your phone: heart rate from the strap once a second, and your phone's location outdoors.")
        let gap = String(localized: "If the strap disconnects, the workout keeps running and the gap is shown; nothing is filled in.")
        guard ZeppWorkoutSport.forSport(sport) != nil else {
            return String(localized: "\(common) The strap keeps no workout record of its own. \(gap)")
        }
        return String(localized: "\(common) It also starts the strap's own workout mode, which reads better during hard effort; the strap then saves its own record of the workout, which the Zepp app shows. \(gap)")
    }

    /// The summary's first note: whose totals these are, and what the strap kept.
    static func totalsNote(hasRoute: Bool, workoutMode: StrapWorkoutModeStatus) -> String {
        let totals = hasRoute
            ? String(localized: "Duration, calories and zones are OpenCircuit's own, worked out on your phone from the strap's live heart rate and your phone's location.")
            : String(localized: "Duration, calories and zones are OpenCircuit's own, worked out on your phone from the strap's live heart rate.")
        switch workoutMode {
        case .none: return totals + String(localized: " The strap made no record of this workout.")
        // 89o (d), verbatim.
        case .running: return totals + String(localized: " The strap also recorded this workout in its workout mode.")
        case .starting, .unavailable: return totals
        }
    }
}

/// Decision 90c: which wrist the strap is on, before a tennis or pickleball workout starts.
struct StrapWristPicker: View {
    @Binding var wrist: StrapWrist

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(StrapWorkoutCopy.wristLabel)
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Picker(StrapWorkoutCopy.wristLabel, selection: $wrist) {
                Text(StrapWorkoutCopy.leftWrist).tag(StrapWrist.left)
                Text(StrapWorkoutCopy.rightWrist).tag(StrapWrist.right)
            }
            .pickerStyle(.segmented)
        }
    }
}

/// The interrupted-workout alert's Save and Discard, with the saved workout's set log (#504, 132l): kept
/// on Save, deleted on Discard. The log is found by the workout's start, read from the recorder's offer
/// at the tap: SwiftUI may run the alert's `isPresented` setter (which hides `recoverable`) before or
/// after the button's action (#296), and the offer outlives that hide, as the ring's snapshot does.
@MainActor
enum StrapRecoveryAnswers {
    static func save(_ alert: StrapRecoveryAlert, recorder: StrapWorkoutRecorder, runs: WorkoutRunCoordinator) {
        let start = recorder.offeredRecoveryStart ?? recorder.recoverable?.ledger.start
        alert.save()
        runs.recoverySaved(device: .strap, start: start)
    }

    static func discard(_ alert: StrapRecoveryAlert, recorder: StrapWorkoutRecorder, runs: WorkoutRunCoordinator) {
        let start = recorder.offeredRecoveryStart ?? recorder.recoverable?.ledger.start
        alert.discard()
        runs.recoveryDiscarded(device: .strap, start: start)
    }
}
