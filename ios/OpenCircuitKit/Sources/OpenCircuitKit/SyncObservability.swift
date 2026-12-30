// Observability/alerting policy (#44). As an always-on tracker the app can fail silently —
// a throttled background task, a revoked Health grant, a ring left off the charger. This holds
// the PURE decision logic for when to warn the user (staleness + low-battery thresholds and the
// per-condition debounce) plus a bounded ring-buffer helper, so the policy unit-tests on the CLI
// without any Apple frameworks. The UserDefaults persistence + UNUserNotificationCenter glue
// lives in the app target (Observability/ObservabilityStore.swift).

import Foundation

/// The silent-failure conditions worth a local notification.
public enum SyncAlert: String, CaseIterable, Codable, Sendable {
    case notSynced       // no successful ring sync in > staleSyncThreshold
    case lowBattery      // ring battery at/under lowBatteryThreshold
    case healthAuthLost  // Health share access was granted before and is now off
    /// The ring is connected and answering, but has written no `0x4c` epoch history for hours —
    /// so heart rate, SpO2, HRV, respiratory rate and SLEEP are all being lost right now.
    /// APPENDED AT THE END, never inserted: `alertsToFire` returns survivors in `allCases`
    /// declaration order and the `String` rawValue keys the persisted `obs.alertLastFired` ledger.
    /// 🟢 Added after a proven incident where this state ran 19 h 56 m and cost a whole night with
    /// no warning of any kind — see `EpochRecordingHealth` for why it is invisible without this.
    case notRecording
}

/// Thresholds + debounce for the silent-failure alerts. Pure value type: the app feeds it the
/// current observed state and the last time each alert fired, and it returns which alerts should
/// fire now — never firing the same condition twice inside `renotifyInterval`.
public struct SyncAlertPolicy: Sendable, Equatable {
    /// No successful sync in this long → `notSynced`.
    public var staleSyncThreshold: TimeInterval
    /// Ring battery at/under this percent → `lowBattery`.
    public var lowBatteryThreshold: Int
    /// Minimum spacing between repeat notifications of the SAME condition (anti-spam).
    public var renotifyInterval: TimeInterval

    public init(staleSyncThreshold: TimeInterval = 6 * 3600,
                lowBatteryThreshold: Int = 15,
                renotifyInterval: TimeInterval = 6 * 3600) {
        self.staleSyncThreshold = staleSyncThreshold
        self.lowBatteryThreshold = lowBatteryThreshold
        self.renotifyInterval = renotifyInterval
    }

    /// The conditions currently true, ignoring debounce.
    /// - `lastSuccessfulSync == nil` is treated as "no baseline yet" (a brand-new user who has
    ///   never synced is NOT nagged) — staleness only fires relative to a prior success.
    /// - `batteryPercent == nil` (e.g. the background session is torn down) skips the battery
    ///   check rather than firing a false low-battery alert.
    /// - `healthAuthLost` only fires when Health was authorized before (`healthEverAuthorized`)
    ///   and is now off — so a user who simply never opted into Health isn't told it "broke".
    /// - `notRecording` is decided by `EpochRecordingHealth` and passed in already classified, so
    ///   this policy stays a pure threshold/debounce layer and the "is the ring writing history"
    ///   judgement lives in one place. Defaulted to `.recording` so every existing caller is
    ///   unchanged and can never accidentally raise it.
    public func activeConditions(now: Date,
                                 lastSuccessfulSync: Date?,
                                 batteryPercent: Int?,
                                 healthAuthorized: Bool,
                                 healthEverAuthorized: Bool,
                                 recording: EpochRecordingHealth.Status = .recording) -> Set<SyncAlert> {
        var conditions: Set<SyncAlert> = []
        if let last = lastSuccessfulSync, now.timeIntervalSince(last) > staleSyncThreshold {
            conditions.insert(.notSynced)
        }
        if let battery = batteryPercent, battery <= lowBatteryThreshold {
            conditions.insert(.lowBattery)
        }
        if healthEverAuthorized && !healthAuthorized {
            conditions.insert(.healthAuthLost)
        }
        if recording.isStalled {
            conditions.insert(.notRecording)
        }
        return conditions
    }

    /// Which alerts to actually post now: an active condition whose last notification is older
    /// than `renotifyInterval` (or never sent). Returned in a stable `SyncAlert.allCases` order.
    public func alertsToFire(now: Date,
                             lastSuccessfulSync: Date?,
                             batteryPercent: Int?,
                             healthAuthorized: Bool,
                             healthEverAuthorized: Bool,
                             lastFired: [SyncAlert: Date],
                             recording: EpochRecordingHealth.Status = .recording) -> [SyncAlert] {
        let active = activeConditions(now: now,
                                      lastSuccessfulSync: lastSuccessfulSync,
                                      batteryPercent: batteryPercent,
                                      healthAuthorized: healthAuthorized,
                                      healthEverAuthorized: healthEverAuthorized,
                                      recording: recording)
        return SyncAlert.allCases.filter { alert in
            guard active.contains(alert) else { return false }
            if let fired = lastFired[alert], now.timeIntervalSince(fired) < renotifyInterval {
                return false
            }
            return true
        }
    }
}

/// Append-and-cap helper for a fixed-size ring buffer (the background-task outcome log, #44).
/// Trims from the FRONT so the newest `limit` entries survive. Pure so the app's JSON-in-
/// UserDefaults log stays trivially testable.
public enum BoundedLog {
    public static func appendCapped<Element>(_ element: Element,
                                             to list: [Element],
                                             limit: Int) -> [Element] {
        guard limit > 0 else { return [] }
        var out = list
        out.append(element)
        if out.count > limit { out.removeFirst(out.count - limit) }
        return out
    }
}

/// Whether a `session?.syncing` change observed by the dashboard means A HISTORY SYNC CONCLUDED —
/// the only transition the sync-activity recorder may treat as an outcome.
///
/// The dashboard observes the OPTIONAL projection `session?.syncing`, which also changes whenever
/// the session OBJECT under it is swapped. `RingScanner` rebuilds the session on every
/// connect/restore and nils it at every teardown — including the end of EVERY background read
/// (`endBackgroundReadRearming`), which re-arms a standing reconnect. So nil → false is the
/// ordinary "a fresh session was installed" lifecycle step, not a sync result. Recording it wrote
/// one failed "session replaced — no drain ran" row per healthy background connect, and overnight
/// — where the quiet gate holds the drain before `syncing` ever flips (decisions 102/113) — those
/// were the ONLY rows, so a build-114 tester export read as "every background attempt fails"
/// while the link was provably fine (same-minute ok rows, stream-watchdog probes answered).
///
/// true → false still concludes: either the drain finished on the live session, or a session that
/// WAS syncing got torn down and replaced inside one main-actor turn (`didConnect` /
/// `willRestoreState`) — the genuine mid-sync swap #188 built the "session replaced" row for,
/// which the replacement session's empty `lastDrainTraces` still reports. Supersedes decision
/// 113d(3), which kept the nil → false rows as a churn tell; the churn evidence lives in the
/// drain traces (`HistoryChannelOutcome.cancelled`/`.linkDown`), the `history-drain` lines and
/// the `bgphase` breadcrumbs, none of which can fire on a healthy idle reconnect.
public enum SyncConclusionRule {
    /// `previous`/`current` are the `onChange`'s old and new `session?.syncing` values.
    public static func concluded(previous: Bool?, current: Bool?) -> Bool {
        previous == true && current == false
    }
}
