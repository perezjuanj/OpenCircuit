import Foundation

/// What the strap's connection is doing, in plain language (decision 7's key states included).
/// One mapping for the Today card, the setup screen and the device screen, so they never disagree.
struct HelioStatus: Equatable {
    enum Tone: Equatable { case neutral, working, good, attention }

    /// The key states of decision 7, plus the connection's.
    enum Kind: Equatable {
        case bluetoothOff, bluetoothDenied
        case notSetUp, keyNeeded
        case searching, notFound, connecting, authenticating, settingUp
        case keyRejected, keyRefused, strapBusy, unsupported
        case syncing, ready, disconnected
    }

    let kind: Kind
    let title: String
    let detail: String?
    let tone: Tone

    /// Link to the key guide (docs/HELIO_KEY_EXTRACTION.md), for the key states.
    static let keyGuideURL = URL(string: "https://github.com/perezjuanj/OpenCircuit/blob/master/docs/HELIO_KEY_EXTRACTION.md")!

    /// Where the key comes from (`docs/HELIO_KEY_EXTRACTION.md`: Zepp's servers create it at pairing;
    /// OpenCircuit reads it from an email-and-password Zepp account). The in-app sign-in is the only way
    /// shown here; the computer route lives in the setup screen's Troubleshooting section. One constant
    /// for the setup screen's "Before you start" and onboarding's first steps, so the two can't fork
    /// (review-256 F1, F9).
    static let keyOriginCopy = String(localized: "The strap talks only to an app that knows its 16-byte key. Zepp's servers create the key once, when you pair the strap in the Zepp app. OpenCircuit gets it for you when you sign in once to your Zepp account with its email and password. Syncing never signs in to Zepp.")

    /// Decision 6's coexistence copy, verbatim.
    static let dontUnpairCopy = String(localized: "Don't unpair the strap in the Zepp app; unpairing makes the key stop working.")
    /// The direct instruction for a strap that is actually held (strap busy / not found / searching).
    static let zeppBluetoothCopy = String(localized: "To let OpenCircuit connect, turn off Bluetooth for Zepp (Settings ▸ Zepp ▸ Bluetooth) or delete the Zepp app.")

    /// Setup and onboarding copy: Zepp can stay installed, and what to do if it takes the strap's link.
    /// The status lines keep `zeppBluetoothCopy` as the direct instruction.
    static let zeppCoexistCopy = String(localized: "Zepp can stay installed. While Zepp is running it can take the strap's link, and a sync then reports the strap busy. If that happens, close Zepp or turn off its Bluetooth (Settings ▸ Zepp ▸ Bluetooth). Start workouts in OpenCircuit (Activity tab ▸ Workout).")

    /// - Parameters:
    ///   - connection: `HelioConnection.state`.
    ///   - phase: the live session's phase, nil without a session.
    ///   - hasKey / keyRejected: from the key store.
    ///   - hasSavedStrap: a strap was connected on this phone before.
    ///   - keyRefused: the key has refusals on record but isn't marked rejected (decision 122b).
    static func from(connection: HelioConnection.State, phase: HelioSession.Phase?, hasKey: Bool,
                     keyRejected: Bool, hasSavedStrap: Bool, endedBusy: Bool = false,
                     keyRefused: Bool = false) -> HelioStatus {
        switch connection {
        case .bluetoothOff:
            return .init(kind: .bluetoothOff, title: String(localized: "Bluetooth is off"),
                         detail: String(localized: "Turn Bluetooth on to reach the strap."), tone: .attention)
        case .bluetoothDenied:
            return .init(kind: .bluetoothDenied, title: String(localized: "Bluetooth not allowed"),
                         detail: String(localized: "Allow OpenCircuit in Settings ▸ Privacy & Security ▸ Bluetooth."), tone: .attention)
        case .searching:
            return .init(kind: .searching, title: String(localized: "Looking for the strap…"),
                         detail: String(localized: "Keep it close to the phone. ") + zeppBluetoothCopy, tone: .working)
        case .notFound:
            return .init(kind: .notFound, title: String(localized: "No Helio Strap found"),
                         detail: String(localized: "Make sure it's charged and nearby. ") + zeppBluetoothCopy, tone: .attention)
        case .connecting:
            return .init(kind: .connecting, title: String(localized: "Connecting…"),
                         detail: String(localized: "The phone reconnects whenever the strap is in range."), tone: .working)
        case .idle:
            if !hasSavedStrap && !hasKey {
                return .init(kind: .notSetUp, title: String(localized: "Not set up"), detail: String(localized: "Add the strap's key to connect."), tone: .neutral)
            }
            if keyRejected { return rejected }
            if !hasKey { return keyNeeded }
            if keyRefused { return refused }
            if endedBusy { return busy }
            return .init(kind: .disconnected, title: String(localized: "Not connected"), detail: nil, tone: .neutral)
        case .connected:
            break
        }
        switch phase {
        case nil, .starting?:
            return .init(kind: .connecting, title: String(localized: "Connecting…"), detail: nil, tone: .working)
        case .keyless?:
            return keyNeeded
        case .keyRejected?:
            return rejected
        case .keyRefused?:
            return refused
        case .authenticating?:
            return .init(kind: .authenticating, title: String(localized: "Checking the key…"), detail: nil, tone: .working)
        case .strapBusy?:
            return busy
        case .unsupported?:
            return .init(kind: .unsupported, title: String(localized: "Not supported"),
                         detail: String(localized: "This device doesn't offer what OpenCircuit needs."), tone: .attention)
        case .settingUp?:
            return .init(kind: .settingUp, title: String(localized: "Connected, getting ready…"), detail: nil, tone: .working)
        case .syncing?:
            return .init(kind: .syncing, title: String(localized: "Syncing history…"), detail: nil, tone: .working)
        case .ready?:
            return .init(kind: .ready, title: String(localized: "Connected"), detail: nil, tone: .good)
        }
    }

    static let busy = HelioStatus(
        kind: .strapBusy, title: String(localized: "Strap busy"),
        detail: String(localized: "Another phone or app seems to hold the strap. ") + zeppBluetoothCopy, tone: .attention)

    static let keyNeeded = HelioStatus(
        kind: .keyNeeded, title: String(localized: "Key needed"),
        detail: String(localized: "Without the key the strap shares only live heart rate, and only if its Heart Rate Broadcast setting is on in the Zepp app."),
        tone: .attention)

    /// Decision 122f: between refusals of a key that worked. The Zepp app is a common cause, not a proven one.
    static let refused = HelioStatus(
        kind: .keyRefused, title: String(localized: "Strap refused the key"),
        detail: String(localized: "The strap refused the saved key, which worked before. OpenCircuit tries it again by itself. A common cause is the Zepp app signed in on this phone: sign out of Zepp or turn off its Bluetooth (Settings ▸ Zepp ▸ Bluetooth)."),
        tone: .attention)

    static let rejected = HelioStatus(
        kind: .keyRejected, title: String(localized: "Key rejected"),
        detail: String(localized: "The strap refused the saved key. It stops working after the strap is unpaired in Zepp or reset. Get the key again and replace it."),
        tone: .attention)
}
