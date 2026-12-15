// The wearable battery widget's snapshot (#465, decision 117b): what the app hands the widget.
//
// SHARED SOURCE: compiled into BOTH the app target and the `ScoresWidget` extension, like the Today
// scores snapshot, but a SEPARATE file with its own codec: the scores snapshot is untouched. The app
// WRITES this file when a wearable's battery changes and when a device is saved or forgotten
// (`BatteryWidgetPublisher`); the extension only READS it and draws it (`BatteryWidgetDisplay`). Nothing
// here talks Bluetooth or reads a device.
//
// One entry per SAVED wearable, in the order the app lists them. An unknown level is ABSENT (never 0),
// and a device that was forgotten is simply not in the list.

import Foundation

/// The one low-battery line, shared by Today's device pill and this widget so they never disagree
/// ("≤ 20 %", the ring card's red battery).
enum BatteryLevelThreshold {
    static let low = 20

    static func isLow(percent: Int, charging: Bool) -> Bool { !charging && percent <= low }
}

enum BatteryWidgetKind {
    static let battery = "OpenCircuitWearableBattery"
}

extension ScoresWidgetAppGroup {
    /// The battery snapshot file inside the group container; nil when the group isn't provisioned.
    static var batterySnapshotURL: URL? {
        guard let id = identifier,
              let dir = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id) else { return nil }
        return dir.appendingPathComponent("wearable-battery-widget.json")
    }
}

/// The wearable families the widget names. The label is a generic family word, never a product name.
enum BatteryWidgetFamily: String, Codable, CaseIterable {
    case ring, strap

    var label: String {
        switch self {
        case .ring:  return String(localized: "batteryWidget.family.ring", defaultValue: "Ring", comment: "Battery widget: the wearable ring's family name")
        case .strap: return String(localized: "batteryWidget.family.strap", defaultValue: "Strap", comment: "Battery widget: the wearable strap's family name")
        }
    }
}

struct BatteryWidgetSnapshot: Codable, Equatable {
    static let currentVersion = 1
    /// A reading older than this is drawn dimmed with its "as of" time.
    static let staleAfter: TimeInterval = 6 * 3600
    /// More devices than the app can have saved: a file with more is not ours.
    static let maxDevices = 4

    var version: Int
    var writtenAt: Date
    var devices: [Device]

    /// One saved wearable. `percent` and `readAt` come together or not at all: a device saved but not
    /// read yet has neither.
    struct Device: Codable, Equatable {
        /// Opaque and stable per saved device (the app's own saved identifier); matches entries across writes.
        var id: String
        var family: BatteryWidgetFamily
        var percent: Int?
        /// Nil when the device doesn't say.
        var charging: Bool?
        var readAt: Date?

        enum CodingKeys: String, CodingKey {
            case id, family, percent = "pct", charging, readAt = "at"
        }
    }

    enum CodingKeys: String, CodingKey {
        case version = "v", writtenAt = "at", devices
    }

    /// A saved device as the app knows it, with no reading.
    struct SavedDevice: Equatable {
        var id: String
        var family: BatteryWidgetFamily
    }

    /// The snapshot for exactly these saved devices: a device that is still saved keeps its last reading,
    /// a new one starts unread, and one that is gone (forgotten) is dropped.
    static func reconciled(previous: BatteryWidgetSnapshot?, saved: [SavedDevice], now: Date) -> BatteryWidgetSnapshot {
        var seen = Set<String>()
        var devices: [Device] = []
        for device in saved where !device.id.isEmpty && seen.insert(device.id).inserted {
            if let old = previous?.devices.first(where: { $0.id == device.id && $0.family == device.family }) {
                devices.append(old)
            } else {
                devices.append(Device(id: device.id, family: device.family, percent: nil, charging: nil, readAt: nil))
            }
        }
        return BatteryWidgetSnapshot(version: currentVersion, writtenAt: now,
                                     devices: Array(devices.prefix(maxDevices)))
    }

    /// This snapshot with one saved device's new reading, or nil when that device isn't in it (an
    /// unsaved device never gets an entry) or the level isn't a percentage.
    func recording(id: String, percent: Int, charging: Bool?, at: Date, now: Date) -> BatteryWidgetSnapshot? {
        guard (0...100).contains(percent), let index = devices.firstIndex(where: { $0.id == id }) else { return nil }
        var copy = self
        copy.devices[index].percent = percent
        copy.devices[index].charging = charging
        copy.devices[index].readAt = at
        copy.writtenAt = now
        return copy
    }

    /// Same devices and readings, whenever written.
    func sameContent(as other: BatteryWidgetSnapshot) -> Bool { devices == other.devices }

    /// The same saved devices (ids and families), readings aside.
    func sameDeviceList(as other: BatteryWidgetSnapshot) -> Bool {
        devices.map { [$0.id, $0.family.rawValue] } == other.devices.map { [$0.id, $0.family.rawValue] }
    }
}

// MARK: - Codec

/// Strict on the way in: anything that isn't exactly a current-version snapshot is no snapshot at all,
/// so the widget falls back to its "open the app" state rather than drawing a half-read file.
enum BatteryWidgetCodec {
    static let topLevelKeys: Set<String> = ["v", "at", "devices"]
    static let requiredDeviceKeys: Set<String> = ["id", "family"]
    static let optionalDeviceKeys: Set<String> = ["pct", "charging", "at"]

    static func encode(_ snapshot: BatteryWidgetSnapshot) -> Data? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(snapshot)
    }

    static func decode(_ data: Data) -> BatteryWidgetSnapshot? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == topLevelKeys,
              (object["v"] as? Int) == BatteryWidgetSnapshot.currentVersion,
              let devices = object["devices"] as? [[String: Any]],
              devices.count <= BatteryWidgetSnapshot.maxDevices else { return nil }
        for device in devices {
            let keys = Set(device.keys)
            guard requiredDeviceKeys.isSubset(of: keys),
                  keys.isSubset(of: requiredDeviceKeys.union(optionalDeviceKeys)) else { return nil }
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let snapshot = try? decoder.decode(BatteryWidgetSnapshot.self, from: data),
              snapshot.writtenAt.timeIntervalSince1970.isFinite,
              snapshot.devices.allSatisfy(isValid),
              Set(snapshot.devices.map(\.id)).count == snapshot.devices.count else { return nil }
        return snapshot
    }

    private static func isValid(_ device: BatteryWidgetSnapshot.Device) -> Bool {
        guard !device.id.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        switch (device.percent, device.readAt) {
        case (nil, nil):
            return device.charging == nil
        case let (percent?, readAt?):
            return (0...100).contains(percent) && readAt.timeIntervalSince1970.isFinite
        default:
            return false
        }
    }
}
