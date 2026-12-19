import SwiftUI

/// The Today card while the Helio Strap is the chosen device (#215): connection and key state,
/// battery, last sync, "Sync now", and live heart rate when the strap sends it. It takes the place of
/// the ring's connection card; nothing ring-only is shown. The strap's stress and PAI are Your Numbers
/// tiles, not lines on this card (decision 49).
struct HelioConnectionCard: View {
    let connection: HelioConnection
    var onSetUp: () -> Void = {}
    /// Cached like `HelioSetupView`'s (review-224 N8): `hasKey` is a Keychain query, so it is read on
    /// appear and whenever the link or session phase moves, not on every render.
    @State private var hasKey = HelioKeyStore.shared.hasKey
    @State private var keyRejected = HelioKeyStore.shared.isRejected
    @State private var showRecordingWarnings = false

    private var session: HelioSession? { connection.session }

    private func refreshKeyState() {
        hasKey = HelioKeyStore.shared.hasKey
        keyRejected = HelioKeyStore.shared.isRejected
    }

    private var status: HelioStatus {
        HelioStatus.from(connection: connection.state, phase: session?.phase,
                         hasKey: hasKey, keyRejected: keyRejected,
                         hasSavedStrap: HelioConnection.hasSavedStrap,
                         endedBusy: connection.endedBusy)
    }

    var body: some View {
        OCCard {
            HStack(spacing: 8) {
                KeylineGlyph(.activity, size: 16).foregroundStyle(Theme.accent)
                Text("HELIO STRAP").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                if let battery = session?.batteryPercent {
                    Text(session?.charging == true ? String(localized: "\(String(battery)) %, charging") : "\(battery) %")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .accessibilityLabel("Battery \(battery) percent")
                }
            }
            HelioStatusRow(status: status)
            actions
            liveHeartRate
            if let warnings = session?.recordingWarnings, !warnings.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { showRecordingWarnings.toggle() }
                    } label: {
                        HStack(spacing: 4) {
                            Text("The strap isn't recording everything").font(.caption.weight(.semibold))
                            Spacer(minLength: 4)
                            Image(systemName: showRecordingWarnings ? "chevron.up" : "chevron.down")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if showRecordingWarnings {
                        ForEach(warnings, id: \.self) { Text($0).font(.caption2).foregroundStyle(.secondary) }
                        // Point at Measurement only when it can change them now (review-240 N3).
                        Text(session?.canFixRecordingWarningsHere == true
                             ? String(localized: "Turn these on in Helio Strap ▸ Measurement.")
                             : String(localized: "Turn these on in the Zepp app's health monitoring settings.")).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .onAppear { refreshKeyState() }
        .onChange(of: connection.state) { _, _ in refreshKeyState() }
        .onChange(of: session?.phase) { _, _ in refreshKeyState() }
    }

    @ViewBuilder
    private var actions: some View {
        switch status.kind {
        case .notSetUp, .keyNeeded, .keyRejected:
            Button(status.kind == .notSetUp ? String(localized: "Set up the strap") : String(localized: "Add the key"), action: onSetUp)
                .buttonStyle(.borderedProminent)
        case .notFound, .disconnected, .strapBusy:
            Button("Try again") { connection.reconnectNow() }
                .buttonStyle(.bordered)
        case .ready, .syncing:
            HStack {
                if let last = session?.lastSyncAt {
                    Text("Synced \(last.formatted(.relative(presentation: .named)))")
                        .font(.caption).foregroundStyle(.secondary)
                } else if let text = session?.syncStatus {
                    Text(text).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(session?.syncing == true ? String(localized: "Syncing…") : String(localized: "Sync now")) { session?.syncHistory(manual: true) }
                    .buttonStyle(.bordered)
                    .disabled(session?.syncing == true)
            }
            if let text = Self.extraStatusLine(status: session?.syncStatus, routine: session?.syncStatusIsRoutine == true,
                                               lastSyncAt: session?.lastSyncAt) {
                Text(text).font(.caption2).foregroundStyle(.secondary)
            }
        default:
            EmptyView()
        }
    }

    /// The second status line under "Synced <time>": only a status that says more than the routine
    /// "Synced" / "Up to date". Decided on the session's state, never on the (localized) words (#397).
    static func extraStatusLine(status: String?, routine: Bool, lastSyncAt: Date?) -> String? {
        guard let status, lastSyncAt != nil, !routine else { return nil }
        return status
    }

    /// Keyless heart rate only (decision 7, Tier 0): what the strap pushes without a key, shown as a
    /// readout, never a control. With the key, live heart rate is the Measure control on the Vitals
    /// card and the Live Heart Rate card, exactly like the ring's (decision 30).
    @ViewBuilder
    private var liveHeartRate: some View {
        if let session, !session.canStreamHeartRate,
           let bpm = session.liveHR, let at = session.liveHRAt, Date().timeIntervalSince(at) < 120 {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                KeylineGlyph(.heart, size: 14).foregroundStyle(Theme.hr)
                Text("\(bpm)").font(.title2.weight(.semibold).monospacedDigit())
                Text("bpm, live").font(.caption).foregroundStyle(.secondary)
                Spacer()
            }
            .accessibilityElement(children: .combine)
        }
    }
}
