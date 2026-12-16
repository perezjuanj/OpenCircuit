// The app's side of the wearable battery widget (#465, decision 117b): keep the battery snapshot in the
// App Group matching the saved wearables and their last known levels, and ask WidgetKit to redraw.
//
// Written when a wearable's battery level changes and when a device is saved or forgotten. The Today
// scores snapshot (`ScoresWidgetPublisher`) is untouched. Without a provisioned App Group (an unsigned
// build) there is no container and nothing is written.

import Foundation
import SwiftUI
import WidgetKit

/// What the publisher touches outside itself, so tests run it against memory.
struct BatteryWidgetEnvironment {
    var read: () -> Data?
    var write: (Data) -> Bool
    /// The wearables saved on this phone right now.
    var saved: @MainActor () -> [BatteryWidgetSnapshot.SavedDevice]
    var reload: () -> Void

    @MainActor static let live = BatteryWidgetEnvironment(
        read: { BatteryWidgetFile.url.flatMap { try? Data(contentsOf: $0) } },
        write: { data in
            guard let url = BatteryWidgetFile.url else { return false }
            return (try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil
        },
        saved: { BatteryWidgetSavedDevices.current() },
        reload: { WidgetCenter.shared.reloadTimelines(ofKind: BatteryWidgetKind.battery) })
}

enum BatteryWidgetFile {
    static var url: URL? { ScoresWidgetAppGroup.batterySnapshotURL }
}

@MainActor
enum BatteryWidgetSavedDevices {
    /// The saved wearables, read from the app's own saved-device records WITHOUT touching a scanner or
    /// session: the active ring, then the strap. A forgotten device is no longer in either record.
    static func current() -> [BatteryWidgetSnapshot.SavedDevice] {
        var devices: [BatteryWidgetSnapshot.SavedDevice] = []
        if let ring = ringID() { devices.append(.init(id: ring, family: .ring)) }
        if let strap = strapID() { devices.append(.init(id: strap, family: .strap)) }
        return devices
    }

    static func ringID() -> String? { RingScanner.persistedActiveRingID.flatMap { $0.isEmpty ? nil : $0 } }
    static func strapID() -> String? { HelioConnection.savedPeripheralID.flatMap { $0.isEmpty ? nil : $0 } }

    /// The snapshot family of a device the app drives. Exhaustive: a new device doesn't compile until
    /// it says which family label the widget uses.
    nonisolated static func family(_ choice: ActiveDeviceChoice) -> BatteryWidgetFamily {
        switch choice {
        case .ringConn:   return .ring
        case .helioStrap: return .strap
        }
    }
}

@MainActor
final class BatteryWidgetPublisher {
    static let shared = BatteryWidgetPublisher(environment: .live)

    /// The timeline is reloaded at most this often, unless the saved-device list changed.
    static let reloadInterval: TimeInterval = 15 * 60

    private let environment: BatteryWidgetEnvironment
    private var lastReload: Date?
    /// The saved list the last reconcile saw, so the frequent defaults-changed notification costs one
    /// comparison instead of a file read.
    private var lastSaved: [BatteryWidgetSnapshot.SavedDevice]?

    init(environment: BatteryWidgetEnvironment) { self.environment = environment }

    /// A fresh read stamps its time even when the level is unchanged (a file write only; the reload
    /// throttle below still applies), so a device that is read all day never goes stale.
    ///
    /// A saved device's battery level was read (or changed). `charging` is nil when the device doesn't say.
    func record(deviceID: String, family: BatteryWidgetFamily, percent: Int, charging: Bool?, now: Date = Date()) {
        let saved = environment.saved()
        guard saved.contains(.init(id: deviceID, family: family)) else { return }
        let previous = environment.read().flatMap(BatteryWidgetCodec.decode)
        let base = BatteryWidgetSnapshot.reconciled(previous: previous, saved: saved, now: now)
        guard let updated = base.recording(id: deviceID, percent: percent, charging: charging, at: now, now: now) else { return }
        commit(updated, previous: previous, now: now)
    }

    /// The ring session's reading, filed under the saved ring it came from.
    func recordRing(percent: Int, charging: Bool?, now: Date = Date()) {
        guard let id = BatteryWidgetSavedDevices.ringID() else { return }
        record(deviceID: id, family: .ring, percent: percent, charging: charging, now: now)
    }

    /// The strap session's reading, filed under the saved strap.
    func recordStrap(percent: Int, charging: Bool?, now: Date = Date()) {
        guard let id = BatteryWidgetSavedDevices.strapID() else { return }
        record(deviceID: id, family: .strap, percent: percent, charging: charging, now: now)
    }

    /// A device may have been saved or forgotten: make the snapshot's device list match what is saved.
    func reconcile(now: Date = Date(), force: Bool = false) {
        let saved = environment.saved()
        if !force, saved == lastSaved { return }
        lastSaved = saved
        let previous = environment.read().flatMap(BatteryWidgetCodec.decode)
        let next = BatteryWidgetSnapshot.reconciled(previous: previous, saved: saved, now: now)
        if let previous, previous.sameContent(as: next) { return }
        commit(next, previous: previous, now: now)
    }

    private func commit(_ snapshot: BatteryWidgetSnapshot, previous: BatteryWidgetSnapshot?, now: Date) {
        guard let data = BatteryWidgetCodec.encode(snapshot), environment.write(data) else { return }
        let listChanged = previous.map { !$0.sameDeviceList(as: snapshot) } ?? true
        if listChanged || lastReload.map({ now.timeIntervalSince($0) >= Self.reloadInterval }) ?? true {
            lastReload = now
            environment.reload()
        }
    }
}

/// Feeds the publisher from the live sessions: the ring's and the strap's battery, and any change to
/// which wearables are saved. One modifier on the root view keeps `ContentView`'s own hunk small.
struct BatteryWidgetFeed: ViewModifier {
    let ring: RingSession?
    let strap: HelioSession?
    let choice: ActiveDeviceChoice
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .onChange(of: ring?.batteryPercent) { _, _ in publishRing() }
            .onChange(of: ring?.batteryFetchedAt) { _, _ in publishRing() }
            .onChange(of: ring?.charging) { _, _ in publishRing() }
            .onChange(of: strap?.batteryPercent) { _, _ in publishStrap() }
            .onChange(of: strap?.batteryReadAt) { _, _ in publishStrap() }
            .onChange(of: strap?.charging) { _, _ in publishStrap() }
            .onChange(of: choice) { _, _ in BatteryWidgetPublisher.shared.reconcile(force: true) }
            .onChange(of: scenePhase) { _, phase in if phase == .active { BatteryWidgetPublisher.shared.reconcile(force: true) } }
            .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
                BatteryWidgetPublisher.shared.reconcile()
            }
            .onAppear { BatteryWidgetPublisher.shared.reconcile(force: true) }
    }

    private func publishRing() {
        guard let ring, let percent = ring.batteryPercent else { return }
        BatteryWidgetPublisher.shared.recordRing(percent: percent, charging: ring.charging)
    }

    private func publishStrap() {
        guard let strap, let percent = strap.batteryPercent else { return }
        BatteryWidgetPublisher.shared.recordStrap(percent: percent, charging: strap.charging)
    }
}

extension View {
    /// Keep the wearable battery widget's snapshot current (#465).
    func batteryWidgetFeed(ring: RingSession?, strap: HelioSession?, choice: ActiveDeviceChoice) -> some View {
        modifier(BatteryWidgetFeed(ring: ring, strap: strap, choice: choice))
    }
}
