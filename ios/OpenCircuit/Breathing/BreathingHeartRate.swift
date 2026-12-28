// Heart rate for the length of a breathing session.
//
// One Measure runs 90 s on both devices and a session runs up to 5 min. The session often finds a
// Measure already running, because one starts by itself when the app opens, so who started it can't
// decide whether heart rate goes on: the session keeps whichever Measure is running, and starts one
// when none is. At the end the reading is left on for one more Measure length, so it is still there on
// the heart-rate detail and on Today, and then stops by itself as any Measure does.

import Foundation
import OpenCircuitKit

/// What a breathing session needs from the active device's own Measure (never a new path to it).
@MainActor
protocol BreathingHeartRateDriver {
    /// A heart-rate Measure is running. Never true for a workout's stream or an automatic background read.
    var measuring: Bool { get }
    /// The person may start a Measure now, as the Measure card's button allows it.
    var canStart: Bool { get }
    /// The app may start one itself, mid-session: `canStart`, and nothing else is about to take the link.
    var canRestart: Bool { get }
    func start()
    /// Runs the Measure for one more length from now, with nothing sent to the device. False, with
    /// nothing changed, unless it is delivering readings: a silent one keeps its own end.
    func extend() -> Bool
    func stop()
}

/// A class, so the 10-a-second loop that calls `keep` doesn't redraw the screen each time.
@MainActor
final class BreathingHeartRateKeeper {
    /// Seconds between two starts, so a device that refuses is not asked on every pass of the loop.
    nonisolated static let retryAfter: TimeInterval = 5

    private(set) var active = false
    /// This session started a Measure, so one with nothing to show is its own to stop at the end.
    private var started = false
    private var lastStart = Date.distantPast

    func begin(_ driver: (any BreathingHeartRateDriver)?, now: Date) {
        active = true
        started = false
        lastStart = .distantPast
        guard let driver, !driver.measuring, driver.canStart else { return }
        start(driver, now: now)
    }

    /// Called through the session while the app is in front.
    func keep(_ driver: (any BreathingHeartRateDriver)?, now: Date) {
        guard active, let driver else { return }
        if driver.measuring {
            _ = driver.extend()
        } else if driver.canRestart, now.timeIntervalSince(lastStart) > Self.retryAfter {
            start(driver, now: now)
        }
    }

    /// The session is over (finished, ended early or closed). Only the first call counts.
    func end(_ driver: (any BreathingHeartRateDriver)?) {
        guard active else { return }
        active = false
        guard let driver, driver.measuring else { return }
        if !driver.extend(), started { driver.stop() }
    }

    private func start(_ driver: any BreathingHeartRateDriver, now: Date) {
        lastStart = now
        started = true
        driver.start()
    }
}

// MARK: Drivers

/// The strap: the session's Measure stream, as `StrapLiveHeartRate.toggle()` starts and stops it.
@MainActor
struct StrapBreathingDriver: BreathingHeartRateDriver {
    let live: StrapLiveHeartRate

    var measuring: Bool { live.measuring }
    var canStart: Bool { live.canMeasure && !live.disabled }
    /// The sync that runs when the app comes back to the front goes first (decision 81b).
    var canRestart: Bool { canStart && live.session.activationSyncSettled }
    func start() { live.session.startLiveHeartRate(duration: StrapLiveHeartRate.duration) }
    func extend() -> Bool { live.session.extendLiveHeartRate(duration: StrapLiveHeartRate.duration) }
    func stop() { live.session.stopLiveHeartRate() }
}

/// The ring: the calls the Measure button makes.
@MainActor
struct RingBreathingDriver: BreathingHeartRateDriver {
    let session: RingSession
    /// `VitalMeasureControl.ring`: the Measure button's own state for heart rate.
    let measuring: Bool
    let canStart: Bool

    var canRestart: Bool { canStart }
    func start() { session.startMonitoring(mode: .hr, userInitiated: true, quickLiveRead: true) }
    func extend() -> Bool { session.extendHeartRateMeasure() }
    func stop() { session.stopLiveMonitoring() }
}

extension VitalMeasureSource {
    /// The active device's Measure, nil with nothing that can measure right now.
    @MainActor
    var breathingDriver: (any BreathingHeartRateDriver)? {
        switch state(for: .heartRate).control {
        case .ring(let active, let enabled):
            return session.map { RingBreathingDriver(session: $0, measuring: active, canStart: enabled) }
        case .strap:
            return strapLive.map { StrapBreathingDriver(live: $0) }
        case .none:
            return nil
        }
    }

    /// The live device object behind this source. A reconnect makes a new one.
    var deviceID: ObjectIdentifier? {
        session.map { ObjectIdentifier($0) } ?? strapLive.map { ObjectIdentifier($0.session) }
    }
}
