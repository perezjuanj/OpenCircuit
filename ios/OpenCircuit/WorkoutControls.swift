// WorkoutControls.swift — the controls both devices' workout screens share (#283), so the ring's
// `WorkoutView` and the strap's `StrapWorkoutView` behave identically: a hold-to-end button and the
// call-pause coordinator.

import SwiftUI
import CallKit
import Observation
import OpenCircuitKit

// MARK: - Live workout layout

/// The frame both live workout screens use: while everything fits it is the single `VStack` the
/// screen has always been, and when it doesn't the readouts scroll with the controls pinned under
/// them — so Pause and End can never be laid out off-screen.
///
/// The bug this fixes (a tester on build 114, iPhone Duo): `activeView` was one plain `VStack`.
/// A `VStack` whose children are taller than the height proposed to it does not clip and does not
/// scroll — it lays them out past the bottom edge. In landscape the 56 pt timer, the heart-rate
/// row, the five zone bars and the honesty notes are taller than the screen, so the Pause / End row
/// was simply drawn off-screen with no gesture that could bring it back. Only portrait was tall
/// enough, which is exactly what the report said. Every short viewport has it: the Duo's inner
/// display in landscape, its outer display in either orientation, a standard iPhone in landscape,
/// and any viewport at an accessibility text size.
///
/// `ViewThatFits` makes the choice, so nothing is measured by hand: the first branch is the old
/// layout verbatim and is picked whenever its ideal height fits, which keeps portrait unchanged
/// (including the trailing `Spacer()` that pushes the honesty notes down to the controls). Hand
/// arithmetic over a `GeometryReader` was tried first and silently ate the last line of the notes
/// in portrait, because a `ScrollView` under an inline navigation bar carries content insets the
/// reader's height knows nothing about — the same class of mistake as #374's width pin.
struct LiveWorkoutScaffold<Readouts: View, Controls: View>: View {
    var spacing: CGFloat = 20
    @ViewBuilder var readouts: () -> Readouts
    @ViewBuilder var controls: () -> Controls

    var body: some View {
        ViewThatFits(in: .vertical) {
            // Tall enough: one stack, laid out exactly as it always was.
            VStack(spacing: spacing) {
                readouts()
                controls()
            }
            // Too short: the readouts scroll, the controls stay pinned and fully visible.
            VStack(spacing: 0) {
                ScrollView {
                    VStack(spacing: spacing) { readouts() }
                }
                // Opaque, so nothing from the scroll area shows through the bar at the sizes where
                // the readouts run right up to it (an accessibility text size in landscape).
                controls().background(Color(.systemBackground))
            }
        }
    }
}

// MARK: - Hold to end

/// End button that needs a deliberate hold: a plain tap does nothing but explain, and a fill grows
/// across the button while the finger stays down. Releasing early drains it back. Completing the
/// hold only calls `onHeld` — the caller still asks for confirmation (`.confirmationDialog`), so a
/// mis-hold cannot end a workout either.
///
/// VoiceOver / Switch Control users cannot hold, so the control carries an accessibility action that
/// calls `onHeld` directly; the confirmation dialog is still their safeguard.
struct HoldToEndButton: View {
    static let holdSeconds: Double = 1.0

    let title: String
    let onHeld: () -> Void

    @State private var progress: CGFloat = 0
    @State private var hint = false

    var body: some View {
        // The fill lives in `.background` so it never takes part in layout: a `GeometryReader` as a
        // ZStack child is greedy and stretched this button far taller than the Pause button beside it.
        // The label alone sets the height, matching a `.bordered` `.controlSize(.large)` button.
        Label(hint ? String(localized: "Hold to end") : title, systemImage: "stop.fill")
            .font(.headline)
            .foregroundStyle(progress > 0.5 ? Color.white : Color.red)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(alignment: .leading) {
                ZStack(alignment: .leading) {
                    Color.red.opacity(0.18)
                    GeometryReader { geo in
                        Color.red.frame(width: geo.size.width * progress)
                    }
                }
            }
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onLongPressGesture(minimumDuration: Self.holdSeconds, maximumDistance: 30, perform: {
            progress = 0
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            onHeld()
        }, onPressingChanged: { pressing in
            if pressing {
                withAnimation(.linear(duration: Self.holdSeconds)) { progress = 1 }
            } else {
                withAnimation(.easeOut(duration: 0.2)) { progress = 0 }
            }
        })
        // A tap that is not a hold says what to do instead of silently ignoring the touch.
        .simultaneousGesture(TapGesture().onEnded {
            hint = true
            Task { try? await Task.sleep(for: .seconds(1.5)); hint = false }
        })
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityHint("Touch and hold to end the workout, or use the activate action.")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { onHeld() }
    }
}

// MARK: - Call pause

/// Pauses the running workout (ring or strap, whichever is recording) when a phone call connects
/// (incoming once answered, outgoing once picked up), unless "Pause during calls" is off in Settings,
/// and ASKS when it ends — it never resumes by itself, because the person may still be away from the
/// activity. Uses `CXCallObserver` only (call STATE, no entitlement, no call directory / reporting),
/// so it sees calls the system reports through CallKit: cellular, FaceTime, and VoIP apps that
/// integrate CallKit. A VoIP app that does not report to CallKit is invisible to it.
@Observable
@MainActor
final class WorkoutCallPauseCoordinator: NSObject, CXCallObserverDelegate {
    static let shared = WorkoutCallPauseCoordinator()

    /// True while the "paused for a call — resume?" question is on screen.
    var resumePromptVisible = false

    @ObservationIgnored private let observer = CXCallObserver()
    @ObservationIgnored private var tracker = WorkoutCallPause()
    @ObservationIgnored private var wasOnCall = false
    @ObservationIgnored private weak var ring: WorkoutSessionManager?
    @ObservationIgnored private var strap: StrapWorkoutRecorder { .shared }
    @ObservationIgnored private var started = false

    /// Begin observing. Idempotent; `ring` is the app-lifetime ring workout manager.
    func start(ring: WorkoutSessionManager) {
        self.ring = ring
        guard !started else { return }
        started = true
        observer.setDelegate(self, queue: .main)
    }

    nonisolated func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        Task { @MainActor [weak self] in self?.evaluate() }
    }

    private var onCall: Bool { observer.calls.contains { $0.hasConnected && !$0.hasEnded } }
    private var running: Bool { (ring?.isRunning ?? false) || strap.isRecording }
    private var paused: Bool { (ring?.isPaused ?? false) || strap.isPaused }

    private func evaluate() {
        let now = onCall
        defer { wasOnCall = now }
        if now && !wasOnCall {
            if tracker.callConnected(workoutRunning: running, workoutPaused: paused,
                                     pauseEnabled: WorkoutCallPause.isEnabled()) {
                ring?.pause()
                strap.pause()
            }
        } else if !now && wasOnCall {
            if tracker.allCallsEnded(workoutRunning: running, workoutPaused: paused) {
                resumePromptVisible = true
            }
        }
    }

    /// "Resume" on the prompt.
    func resumeAfterCall() {
        resumePromptVisible = false
        tracker.clear()
        ring?.resume()
        strap.resume()
    }

    /// "Stay paused" on the prompt: the person resumes from the workout screen when ready.
    func stayPaused() {
        resumePromptVisible = false
        tracker.clear()
    }
}

/// The "paused for a call — resume?" question. An alert (not a dialog) because it must reach the
/// person on whichever screen they come back to, with the workout sheet minimised or open.
struct WorkoutCallPausePrompt: ViewModifier {
    let coordinator: WorkoutCallPauseCoordinator

    func body(content: Content) -> some View {
        content.alert("Workout paused for a call", isPresented: Binding(
            get: { coordinator.resumePromptVisible },
            set: { if !$0 { coordinator.stayPaused() } })
        ) {
            Button("Resume") { coordinator.resumeAfterCall() }
            Button("Stay Paused", role: .cancel) { coordinator.stayPaused() }
        } message: {
            Text("Your workout paused when the call connected. Resume it now?")
        }
    }
}
