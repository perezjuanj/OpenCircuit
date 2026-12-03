import Foundation

/// Every string the Today device chip and its Device sheet add (decision 108). Whole sentences or
/// short phrases, so a translation can reorder them (#397). The device's own name comes from
/// `ActiveDeviceChoice`, never from a branch here.
enum DeviceChipCopy {
    static var sheetTitle: String { String(localized: "Device", comment: "Title of the sheet that opens from the Today device chip") }
    static var done: String { String(localized: "Done", comment: "Closes the Device sheet") }
    static var chipHint: String { String(localized: "Opens device status.", comment: "VoiceOver hint on the Today device chip") }

    static var stateConnected: String { String(localized: "connected", comment: "VoiceOver, device state: 'Helio Strap, connected, battery 76 percent'") }
    static var stateNotConnected: String { String(localized: "not connected", comment: "VoiceOver, device state") }
    static var stateLooking: String { String(localized: "looking for it", comment: "VoiceOver, device state while scanning or connecting") }
    static var stateSyncing: String { String(localized: "connected and syncing", comment: "VoiceOver, device state while a sync runs") }

    static func battery(_ percent: Int) -> String {
        String(localized: "battery \(String(percent)) percent", comment: "VoiceOver, battery level of the device")
    }
    static func batteryCharging(_ percent: Int) -> String {
        String(localized: "battery \(String(percent)) percent, charging", comment: "VoiceOver, battery level while charging")
    }
    static var batteryUnknown: String { String(localized: "battery level unknown", comment: "VoiceOver, no battery reading") }
    static var batteryOutOfDate: String { String(localized: "battery level out of date", comment: "VoiceOver, the last battery reading is old") }
    static func synced(_ relative: String) -> String {
        String(localized: "synced \(relative)", comment: "VoiceOver, when the device last synced: 'synced 6 seconds ago'")
    }

    static var lastSyncedNever: String { String(localized: "Not synced yet", comment: "Device sheet, no sync has finished") }
    static func lastSynced(_ relative: String) -> String {
        String(localized: "Last synced \(relative)", comment: "Device sheet: 'Last synced 6 seconds ago'")
    }
    static var syncNow: String { String(localized: "Sync now") }
    static var syncing: String { String(localized: "Syncing…") }

    /// One VoiceOver sentence: name, state, battery, synced, then the hint's sentence.
    static func sentence(parts: [String]) -> String {
        parts.joined(separator: ", ") + "."
    }
}
