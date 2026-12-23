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

// MARK: - Pre-start layout

/// The frame both pre-start workout screens use: the picker scrolls, and Start stays pinned under it.
///
/// Start used to be the last row of the scroll content, below the detected workouts, the sport grid
/// and the notes, so a few detected workouts put it more than a screen away. The bar also names the
/// sport that will start, because the grid can be scrolled off when the button is tapped.
struct StartWorkoutScaffold<Content: View, Notes: View>: View {
    let sport: WorkoutSportType
    /// Shown after the sport in the bar: a choice made in the picker that may be scrolled off (the wrist).
    var detail: String? = nil
    let canStart: Bool
    let start: () -> Void
    @ViewBuilder var content: () -> Content
    /// Why Start is off, or that a shortcut is about to start: it belongs beside the button.
    @ViewBuilder var notes: () -> Notes
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    /// Landscape at an accessibility size: with both notes in it the bar would take two thirds of the
    /// screen, so they lead the scroll content instead and the bar keeps only the button.
    static func notesScroll(typeSize: DynamicTypeSize, verticalSizeClass: UserInterfaceSizeClass?) -> Bool {
        typeSize.isAccessibilitySize && verticalSizeClass == .compact
    }

    var body: some View {
        let notesScroll = Self.notesScroll(typeSize: typeSize, verticalSizeClass: verticalSizeClass)
        ScrollView {
            VStack(spacing: 24) {
                if notesScroll { VStack(spacing: 8) { notes() } }
                content()
            }
            .padding()
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 8) {
                Button(action: start) {
                    VStack(spacing: 2) {
                        Label("Start Workout", systemImage: "play.fill")
                        Text([sport.displayName, detail].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption).opacity(0.85)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!canStart)
                if !notesScroll { notes() }
            }
            .padding(.horizontal)
            .padding(.vertical, 10)
            // The bar must not eat a short screen at the largest text sizes; past this size the picker
            // above it would have no room left.
            .dynamicTypeSize(...DynamicTypeSize.accessibility2)
            .background(.bar)
        }
    }
}

/// The detected workouts above the sport picker: the newest few, the rest behind one tap, so a busy
/// two days doesn't push the picker off the screen.
struct DetectedWorkoutList<Item: Identifiable, Row: View>: View {
    static var collapsedCount: Int { 2 }

    let items: [Item]
    /// The list orders itself, newest first, so the two shown collapsed are always the latest.
    let start: KeyPath<Item, Date>
    @ViewBuilder let row: (Item) -> Row
    @State private var showsAll = false

    static func visible(_ items: [Item], start: KeyPath<Item, Date>, showsAll: Bool) -> [Item] {
        let newestFirst = items.sorted { $0[keyPath: start] > $1[keyPath: start] }
        return showsAll ? newestFirst : Array(newestFirst.prefix(collapsedCount))
    }

    var body: some View {
        ForEach(Self.visible(items, start: start, showsAll: showsAll)) { row($0) }
        if items.count > Self.collapsedCount {
            Button(showsAll ? String(localized: "Show fewer") : String(localized: "Show all (\(String(items.count)))")) {
                withAnimation { showsAll.toggle() }
            }
            .font(.subheadline)
            .frame(maxWidth: .infinity)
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
