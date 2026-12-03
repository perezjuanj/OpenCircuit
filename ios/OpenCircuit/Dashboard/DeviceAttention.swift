import Foundation

/// Whether Today's in-list connection card shows (decision 108c): ONLY when the person must act.
/// One pure predicate over the existing state of each device. Transient states (scanning at launch,
/// connecting, syncing, measuring, charging, not worn) never show it: the chip and the Device sheet
/// carry them. Nothing is lost by hiding the card: the Device sheet renders it unchanged.
enum DeviceAttention {
    /// The ring's inputs, each read from the property the ring card reads.
    struct Ring: Equatable {
        var scannerState: RingScanner.State
        var btAvailability: RingScanner.BTAvailability
        /// Rings found by the scan in progress.
        var discoveredCount: Int
        var hasSavedRing: Bool
        /// Link up and subscribed, but the ring sends only status replies (#54).
        var notStreaming: Bool
        /// A user measurement timed out without a reading.
        var userMeasureFailed: Bool
        /// The ring has stopped recording (`RecorderStall`).
        var recorderStalled: Bool
    }

    /// The strap's inputs: `HelioStatus.kind` plus whether it reports recording warnings.
    struct Strap: Equatable {
        var kind: HelioStatus.Kind
        var hasRecordingWarnings: Bool
    }

    static func needsCard(ring r: Ring) -> Bool {
        // A failed measurement and a stopped recorder show on the ring card in any link state.
        if r.userMeasureFailed || r.recorderStalled { return true }
        switch r.scannerState {
        case .connected:
            return r.notStreaming
        case .noRingFound, .poweredOff, .unauthorized:
            return true
        case .scanning:
            return r.discoveredCount > 1          // several rings found: choose one
        case .connecting:
            return false
        case .idle:
            switch r.btAvailability {
            case .poweredOff, .denied: return true
            case .ready, .notDetermined: return !r.hasSavedRing   // no device saved yet
            }
        }
    }

    static func needsCard(strap s: Strap) -> Bool {
        if s.hasRecordingWarnings { return true }
        switch s.kind {
        case .notSetUp, .keyNeeded, .keyRejected, .bluetoothOff, .bluetoothDenied,
             .notFound, .strapBusy, .unsupported:
            return true
        case .searching, .connecting, .authenticating, .settingUp, .syncing, .ready, .disconnected:
            return false
        }
    }
}
