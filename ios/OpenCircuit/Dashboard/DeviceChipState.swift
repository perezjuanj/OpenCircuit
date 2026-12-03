import Foundation

/// What the Today device chip shows (decision 108a): one pure mapping from the chosen device's
/// connection and battery to a glyph, a tint, an optional number and the VoiceOver sentence. It has no
/// device branches: the ring and the strap both reduce to `DeviceChipInputs`.
struct DeviceChipInputs: Equatable {
    enum Link: Equatable {
        /// Link up (the strap's `.ready` / `.syncing`, the ring's `.connected`).
        case connected
        /// Scanning, connecting, authenticating, getting ready.
        case searching
        /// Anything else: idle, no ring found, Bluetooth off, key problems.
        case notConnected
    }

    var deviceName: String
    var link: Link
    /// 0...100, nil while the device has sent none.
    var batteryPercent: Int?
    /// The ring's reading is minutes old; the strap has no such flag.
    var batteryStale: Bool = false
    var charging: Bool = false
    var syncing: Bool = false
    /// The relative last-sync phrase for VoiceOver ("6 seconds ago"), nil until a sync finished.
    var lastSyncedRelative: String?
}

struct DeviceChipState: Equatable {
    enum Tint: Equatable { case secondary, green, red }

    /// The Keyline glyph.
    let icon: KeylineIcon
    let tint: Tint
    /// The percentage to print beside the glyph; nil prints nothing.
    let number: Int?
    /// 1 normally, 0.4 when the device is not connected.
    let opacity: Double
    /// The battery glyph pulses (static under Reduce Motion).
    let pulses: Bool
    /// One sentence naming the device, its state, battery and last sync. The chip's hint is separate.
    let voiceOver: String

    static let fullFrom = 70
    static let mediumFrom = 30
    static let redBelow = 20

    static func make(_ i: DeviceChipInputs) -> DeviceChipState {
        var parts = [i.deviceName]
        let icon: KeylineIcon, tint: Tint, number: Int?, opacity: Double
        var pulses = false
        switch i.link {
        case .notConnected:
            (icon, tint, number, opacity) = (.bluetooth, .secondary, nil, 0.4)
            parts.append(DeviceChipCopy.stateNotConnected)
        case .searching:
            (icon, tint, number, opacity) = (.bluetoothSearching, .secondary, nil, 1)
            parts.append(DeviceChipCopy.stateLooking)
        case .connected:
            opacity = 1
            parts.append(i.syncing ? DeviceChipCopy.stateSyncing : DeviceChipCopy.stateConnected)
            pulses = i.syncing
            if let pct = i.batteryPercent.map({ min(max($0, 0), 100) }) {
                if i.charging {
                    // A charging frame is fresh by definition, and low-but-charging reads green.
                    (icon, tint, number) = (.batteryCharging, .green, pct)
                    parts.append(DeviceChipCopy.batteryCharging(pct))
                } else if i.batteryStale {
                    (icon, tint, number) = (.battery, .secondary, nil)
                    parts.append(DeviceChipCopy.batteryOutOfDate)
                } else {
                    icon = pct >= fullFrom ? .batteryFull : pct >= mediumFrom ? .batteryMedium : .batteryLow
                    (tint, number) = (pct < redBelow ? .red : .secondary, pct)
                    parts.append(DeviceChipCopy.battery(pct))
                }
            } else {
                (icon, tint, number) = (.battery, .secondary, nil)
                parts.append(DeviceChipCopy.batteryUnknown)
            }
        }
        if let rel = i.lastSyncedRelative { parts.append(DeviceChipCopy.synced(rel)) }
        return DeviceChipState(icon: icon, tint: tint, number: number, opacity: opacity, pulses: pulses,
                               voiceOver: DeviceChipCopy.sentence(parts: parts))
    }
}
