import SwiftUI

/// The strap's on-demand live heart rate, shaped like the ring's Measure (decision 30): one round
/// heart control on the Measure card under the Resting HR detail's chart (`VitalMeasureCard`, #245),
/// and the same "Live Heart Rate" card on Today while it streams. A thin adapter over `HelioSession`;
/// the ring's path (`VitalMeasureCard.measureButton`, `RingSession.startMonitoring`) is untouched.
@MainActor
struct StrapLiveHeartRate {
    let session: HelioSession

    /// How long one measurement runs: the ring's heart-rate Measure budget (`RingSession`'s 90 s user
    /// measure). The spec sets no limit: the strap streams for as long as the app sends the 1 s
    /// keep-alive (ZEPP_PROTOCOL.md §7.1), and stops on `04 00`.
    nonisolated static let duration: TimeInterval = 90
    /// Said on the live card, so the stop is never a surprise.
    static let durationCopy = String(localized: "Stops by itself after 90 seconds.")
    /// Today's notice when a measurement ends with no valid reading (triage 2026-12-18): what
    /// happened and the one action, instead of the live card silently vanishing.
    nonisolated static let noReadingCopy = String(localized: "No reading from the strap. Make sure it's snug, then try again.")
    /// The Measure card's short form, shown where "measuring…" was (read by the nonisolated
    /// `VitalMeasureState.resolve`, so not actor-isolated).
    nonisolated static let noReadingShortCopy = String(localized: "no reading — try again")
    /// iOS reported the heart-rate subscription failed (triage 2026-12-18): dead air, not a loose
    /// strap, so the notice points at the one user-visible cause (a Bluetooth pairing request).
    nonisolated static let notAllowedCopy = String(localized: "The strap didn't allow the heart-rate stream. Look for a Bluetooth pairing request in iPhone Settings, then try again.")
    nonisolated static let notAllowedShortCopy = String(localized: "stream not allowed — check pairing")
    /// This connection can't stream at all (0x2A37 never discovered): only a fresh connection can
    /// change that, so the next step is reconnecting, not re-trying.
    nonisolated static let unavailableCopy = String(localized: "This strap didn't offer the heart-rate stream on this connection. Reconnect the strap and try again.")
    nonisolated static let unavailableShortCopy = String(localized: "stream not offered — reconnect strap")
    /// Decision 121g: one quiet line while the app's fallback has Heart Rate Broadcast on for the stream.
    static let broadcastOnCopy = String(localized: "Heart Rate Broadcast is on while measuring.")

    /// The control appears only when this connection can start a stream: authenticated, with the
    /// heart-rate endpoint and characteristic present (a keyless strap has nothing to start).
    var canMeasure: Bool { session.canStreamHeartRate }
    /// A Measure is running. A workout's stream is not a measurement: it has its own screen (#227).
    var measuring: Bool { session.liveHeartRateRunning && session.liveHeartRateOwner == .measure }
    /// A reading from THIS measurement only (the start clears the previous one), nil while warming up.
    var liveHR: Int? { measuring ? session.liveHR : nil }
    /// The last measurement ended with no valid reading (triage 2026-12-18): the strap sent nothing,
    /// or only the `00`/`ff` "no reading" placeholders, until the cutoff — or the stream never could
    /// run (`noReadingCause` says which). Shown as an actionable notice; cleared by the next start
    /// and by leaving the foreground.
    var noReading: Bool { session.measureEndedWithoutReading && !measuring }
    /// Why, so the notice says something true for each cause (never one the data doesn't prove).
    var noReadingCause: StrapMeasureNoReadingCause? { session.measureNoReadingCause }
    /// The cause-matched notice for Today's strip.
    var noReadingText: String {
        switch noReadingCause {
        case .notifyFailed: return Self.notAllowedCopy
        case .streamUnavailable: return Self.unavailableCopy
        case .silence, nil: return Self.noReadingCopy
        }
    }
    /// Authenticated but this connection can't stream (0x2A37 or 0x001D missing): the Measure card
    /// says so instead of silently hiding its control (triage 2026-12-18).
    var streamUnavailable: Bool { session.heartRateStreamUnavailable }
    /// Decision 121g: the fallback turned Heart Rate Broadcast on for this measurement.
    var broadcastOn: Bool { measuring && session.heartRateBroadcastFallbackOn }
    /// Like the ring's, not while a history sync or a workout holds the link.
    var disabled: Bool { session.syncing || session.liveHeartRateOwner == .workout }

    func toggle() {
        if measuring { session.stopLiveHeartRate() } else { session.startLiveHeartRate(duration: Self.duration) }
    }
}

/// The same 30 pt round control as the ring's `VitalMeasureCard.measureButton` for heart rate (a heart
/// in a grey circle; while running, a stop icon in a filled red circle with a pulse), driving the strap.
struct StrapMeasureButton: View {
    let live: StrapLiveHeartRate

    var body: some View {
        let active = live.measuring
        let color: Color = .red
        Button {
            live.toggle()
        } label: {
            Image(systemName: active ? "stop.fill" : "heart.fill")
                .font(.caption2.weight(.bold))
                .frame(width: 30, height: 30)
                .background(Circle().fill(active ? color : Color(.systemGray5)))
                .foregroundStyle(active ? .white : color)
                .symbolEffect(.pulse, isActive: active)
        }
        .buttonStyle(.plain)
        .disabled(live.disabled)
        .accessibilityLabel(active ? String(localized: "Stop measuring heart rate") : String(localized: "Measure heart rate"))
    }
}
