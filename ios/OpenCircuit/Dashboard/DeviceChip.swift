import SwiftUI

/// The compact device indicator beside Today's Edit button (decision 108a): a battery glyph and the
/// percentage, or just a link glyph while the device isn't connected. It names no device visually;
/// VoiceOver does, from the device descriptor. Tapping opens the Device sheet.
struct DeviceChip: View {
    let inputs: DeviceChipInputs
    let action: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false

    private var state: DeviceChipState {
        var inputs = inputs
#if DEBUG && targetEnvironment(simulator)
        inputs = DeviceChipDemo.apply(inputs)   // screenshot harness (decision 108); inert without -OCDemoDeviceChip
#endif
        return DeviceChipState.make(inputs)
    }

    private var tint: Color {
        switch state.tint {
        case .secondary: return .secondary
        case .green: return Theme.steps
        case .red: return Theme.hr
        }
    }

    var body: some View {
        let state = state
        Button(action: action) {
            HStack(spacing: 4) {
                KeylineGlyph(state.icon, size: 20)
                    .opacity(state.pulses && !reduceMotion && dim ? 0.35 : 1)
                // At accessibility sizes the number moves into the sheet so the chip never pushes Edit off.
                if let number = state.number, !typeSize.isAccessibilitySize {
                    Text("\(String(number))%")
                        .font(.subheadline.monospacedDigit())
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .foregroundStyle(tint)
            .opacity(state.opacity)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(state.voiceOver)
        .accessibilityHint(DeviceChipCopy.chipHint)
        .onAppear { startPulse(state.pulses) }
        .onChange(of: state.pulses) { _, now in startPulse(now) }
    }

    private func startPulse(_ on: Bool) {
        guard on, !reduceMotion else { dim = false; return }
        withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { dim = true }
    }
}

// MARK: - Adapters: the chosen device's existing state → the pure inputs

extension DeviceChipInputs.Link {
    init(_ state: RingScanner.State) {
        switch state {
        case .connected: self = .connected
        case .scanning, .connecting: self = .searching
        case .idle, .noRingFound, .poweredOff, .unauthorized: self = .notConnected
        }
    }

    init(_ kind: HelioStatus.Kind) {
        switch kind {
        case .ready, .syncing: self = .connected
        case .searching, .connecting, .authenticating, .settingUp: self = .searching
        case .bluetoothOff, .bluetoothDenied, .notSetUp, .keyNeeded, .notFound, .keyRejected,
             .strapBusy, .unsupported, .disconnected: self = .notConnected
        }
    }
}

extension DeviceChipInputs {
    /// The ring: the same session properties the ring card reads.
    @MainActor
    static func ring(name: String, scanner: RingScanner, session: RingSession?, lastSyncAt: Date?) -> DeviceChipInputs {
        return DeviceChipInputs(deviceName: name, link: Link(scanner.state), batteryPercent: session?.batteryPercent,
                                batteryStale: session?.batteryStale == true, charging: session?.charging == true,
                                syncing: session?.syncing == true, lastSyncedRelative: relative(lastSyncAt))
    }

    /// The strap: the same status mapping the strap card reads.
    @MainActor
    static func strap(name: String, connection: HelioConnection, status: HelioStatus) -> DeviceChipInputs {
        let session = connection.session
        return DeviceChipInputs(deviceName: name, link: Link(status.kind), batteryPercent: session?.batteryPercent,
                                charging: session?.charging == true, syncing: status.kind == .syncing,
                                lastSyncedRelative: relative(session?.lastSyncAt))
    }

    private static func relative(_ date: Date?) -> String? {
        date?.formatted(.relative(presentation: .named))
    }
}

extension DeviceAttention.Ring {
    /// Reads the properties the ring card reads. `recorderStalled` is evaluated only when asked.
    @MainActor
    init(scanner: RingScanner, session: RingSession?, recorderStalled: @autoclosure () -> Bool) {
        var healthy = false
#if DEBUG && targetEnvironment(simulator)
        healthy = DeviceChipDemo.hidesCard   // screenshot harness: a healthy device
#endif
        self.init(scannerState: healthy ? .connected("Demo") : scanner.state, btAvailability: scanner.btAvailability,
                  discoveredCount: healthy ? 0 : scanner.discovered.count, hasSavedRing: scanner.hasSavedRing,
                  notStreaming: !healthy && session?.notStreaming == true,
                  userMeasureFailed: !healthy && session?.userMeasureFailed == true,
                  recorderStalled: !healthy && session != nil && recorderStalled())
    }
}

extension HelioStatus {
    /// The status the strap card shows, from the connection and the (cached) key state.
    @MainActor
    static func current(connection: HelioConnection, hasKey: Bool, keyRejected: Bool) -> HelioStatus {
        from(connection: connection.state, phase: connection.session?.phase, hasKey: hasKey,
             keyRejected: keyRejected, hasSavedStrap: HelioConnection.hasSavedStrap, endedBusy: connection.endedBusy)
    }
}

extension DeviceAttention.Strap {
    @MainActor
    init(connection: HelioConnection, status: HelioStatus) {
        var healthy = false
#if DEBUG && targetEnvironment(simulator)
        healthy = DeviceChipDemo.hidesCard   // screenshot harness: a healthy device
#endif
        self.init(kind: healthy ? .ready : status.kind,
                  hasRecordingWarnings: !healthy && connection.session?.recordingWarnings.isEmpty == false)
    }
}
