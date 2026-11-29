import Foundation
import OpenCircuitKit
import UserNotifications

// Observability/alerting glue for the always-on tracker (#44). The PURE policy (thresholds +
// debounce + ring-buffer trim) lives in OpenCircuitKit (`SyncObservability.swift`); this file is the
// app-side persistence + notification plumbing. Deliberately UserDefaults-backed, NOT SwiftData:
// a separate, schema-free store avoids a migration and a collision with the steps lane. Plain
// `struct` over `UserDefaults` (itself thread-safe), so the foreground UI and the background task
// can both record without an actor hop.

/// One recorded sync/background-task outcome for the user-visible activity log.
struct TaskRecord: Codable, Identifiable, Equatable {
    enum Kind: String, Codable {
        case appRefresh   // BGAppRefreshTask (short ~30 s window)
        case processing   // BGProcessingTask (longer window — gives background HR a chance, #45)
        case foreground   // a sync the user triggered / a foreground auto-refresh
        case cbWake       // a drain triggered by a BLE event while suspended (0x11 wake, #119)
        case sleepFocus   // a bounded sync when the configured Sleep Focus turns off
        /// A history drain that FINISHED while the app was not foreground-active — the periodic /
        /// keepalive drain run on a BLE wake. It used to be logged `foreground` (the logger is a
        /// SwiftUI `onChange`, which also runs while backgrounded), which mislabelled the
        /// 2026-09-27 post-walk drain the phone's own log shows ran NotVisible.
        case backgroundSync
    }
    var id = UUID()
    var date: Date
    var kind: Kind
    var success: Bool
    var detail: String?
}

/// One persisted metric-capture / persistence diagnostic event. Kept lightweight and bounded so
/// "captured but not stored" incidents survive beyond the transient Xcode/unified log.
struct MetricRecord: Codable, Identifiable, Equatable {
    var id = UUID()
    var date: Date
    var source: String
    var detail: String
}

/// One persisted history-sync evidence bundle. Kept separate from the human-readable activity log:
/// this is a machine-oriented breadcrumb for "why did sleep not land?" incidents.
struct HistorySyncEvidence: Codable, Identifiable, Equatable {
    var id = UUID()
    var date: Date
    var ringID: String
    var trigger: String
    /// ⚠️ A NIGHT ROW WAS WRITTEN — not "the stage path was taken" (#204). See
    /// `RingSession.recordHistorySyncEvidence` for why the old meaning was actively misleading.
    var sleepCommitted: Bool
    var stagedSleepSegments: Int
    var mergedRecordCount: Int
    var historySampleCount: Int
    var channels: [HistoryChannelTrace]
    /// Reconstructed raw 0x4c records captured this sync (fixed 23-byte records concatenated).
    /// Stored for a few days so a failed overnight sync can be replayed/analyzed later.
    ///
    /// ⚠️ THIS IS THIS DRAIN'S SLICE, NOT THE ARCHIVE (#203). It is encoded from the same
    /// `bulkRecords` array that `mergedRecordCount` counts, so those two can never disagree and a
    /// blob-vs-count check proves nothing. Epochs the app persisted through a drain whose evidence
    /// row is missing — the ring buffer is only `historySyncEvidenceLimit` deep — appear NOWHERE in
    /// the union of these blobs, and a replay then sees a data hole the app never had.
    var rawRecordBlob: Data
    /// Which branch of the sleep-summary write ran (`SleepPersistOutcome.rawValue`), or nil when
    /// this drain did not stage a night. Optional so a bundle written before #204 still decodes —
    /// a non-optional addition would fail `JSONDecoder` on the whole array and silently wipe the
    /// wearer's evidence history on upgrade (the trap `HistorySyncAssessment` documents).
    var nightRowOutcome: String?
}

/// Reads/writes the observability timestamps + bounded outcome log in UserDefaults.
struct ObservabilityStore {
    private let defaults: UserDefaults
    init(_ defaults: UserDefaults = .standard) { self.defaults = defaults }

    /// Keep the last N outcomes (newest survive — see `BoundedLog`). Small: this is a debug aid.
    /// Sized for the wake-driven world (#119): hourly `.cbWake` records ≈ 16/day, and the log
    /// must still cover a few nights back for "did last night sync?" diagnostics.
    static let logLimit = 80
    static let metricLogLimit = 400
    static let historySyncEvidenceLimit = 24
    static let historySyncEvidenceRetention: TimeInterval = 3 * 24 * 3600

    private enum Key {
        static let lastSync = "obs.lastSuccessfulSync"
        static let lastHealthWrite = "obs.lastHealthWrite"
        static let bgLastRun = "obs.bgLastRun"
        static let bgLastScheduled = "obs.bgLastScheduled"
        static let log = "obs.taskLog"
        static let metricLog = "obs.metricLog"
        static let historySyncEvidence = "obs.historySyncEvidence"
        static let alertFired = "obs.alertLastFired"        // [SyncAlert.rawValue: epoch]
        static let healthEverAuthorized = "obs.healthEverAuthorized"
    }

    // MARK: Timestamps

    var lastSuccessfulSync: Date? { date(Key.lastSync) }
    var lastHealthWrite: Date? { date(Key.lastHealthWrite) }
    var bgLastRun: Date? { date(Key.bgLastRun) }
    var bgLastScheduled: Date? { date(Key.bgLastScheduled) }
    var healthEverAuthorized: Bool { defaults.bool(forKey: Key.healthEverAuthorized) }

    private func date(_ key: String) -> Date? {
        let t = defaults.double(forKey: key)
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }

    /// Latch that Health share access was granted at least once, so a LATER revocation can be
    /// distinguished from "never opted in" (gates the `healthAuthLost` alert).
    func markHealthEverAuthorized() { defaults.set(true, forKey: Key.healthEverAuthorized) }

    // MARK: Recording

    /// Record a sync attempt's outcome. A success bumps "last successful sync"; any
    /// background-originated run (not `.foreground`) bumps "last background run" so the user can
    /// see whether iOS is actually waking the app. Appends to the bounded log either way.
    func recordSyncOutcome(kind: TaskRecord.Kind, success: Bool, detail: String?, at now: Date = Date()) {
        if kind != .foreground { defaults.set(now.timeIntervalSince1970, forKey: Key.bgLastRun) }
        if success { defaults.set(now.timeIntervalSince1970, forKey: Key.lastSync) }
        append(TaskRecord(date: now, kind: kind, success: success, detail: detail))
    }

    /// Record that we mirrored data into Apple Health (drives the "Last Health write" line).
    func recordHealthWrite(at now: Date = Date()) {
        defaults.set(now.timeIntervalSince1970, forKey: Key.lastHealthWrite)
    }

    /// Record that we (re)submitted a BGTask request — lets the UI show "scheduled vs. last run"
    /// so a large gap reads as "iOS is throttling us", not "the app is broken".
    func recordScheduled(at now: Date = Date()) {
        defaults.set(now.timeIntervalSince1970, forKey: Key.bgLastScheduled)
    }

    // MARK: Bounded outcome log

    func records() -> [TaskRecord] {
        guard let data = defaults.data(forKey: Key.log),
              let list = try? JSONDecoder().decode([TaskRecord].self, from: data) else { return [] }
        return list
    }

    func records(since cutoff: Date) -> [TaskRecord] {
        records().filter { $0.date >= cutoff }
    }

    private func append(_ record: TaskRecord) {
        let capped = BoundedLog.appendCapped(record, to: records(), limit: Self.logLimit)
        if let data = try? JSONEncoder().encode(capped) { defaults.set(data, forKey: Key.log) }
    }

    // MARK: Metric persistence breadcrumbs

    func metricRecords() -> [MetricRecord] {
        guard let data = defaults.data(forKey: Key.metricLog),
              let list = try? JSONDecoder().decode([MetricRecord].self, from: data) else { return [] }
        return list
    }

    func metricRecords(since cutoff: Date) -> [MetricRecord] {
        metricRecords().filter { $0.date >= cutoff }
    }

    func recordMetricEvent(source: String, detail: String, at now: Date = Date()) {
        let record = MetricRecord(date: now, source: source, detail: detail)
        let capped = BoundedLog.appendCapped(record, to: metricRecords(), limit: Self.metricLogLimit)
        if let data = try? JSONEncoder().encode(capped) {
            defaults.set(data, forKey: Key.metricLog)
        }
    }

    // MARK: History-sync evidence

    func historySyncEvidence() -> [HistorySyncEvidence] {
        guard let data = defaults.data(forKey: Key.historySyncEvidence),
              let list = try? JSONDecoder().decode([HistorySyncEvidence].self, from: data) else { return [] }
        return list
    }

    func recordHistorySyncEvidence(_ entry: HistorySyncEvidence, at now: Date = Date()) {
        let cutoff = now.addingTimeInterval(-Self.historySyncEvidenceRetention)
        var rows = historySyncEvidence().filter { $0.date >= cutoff }
        rows.append(entry)
        if rows.count > Self.historySyncEvidenceLimit {
            rows.removeFirst(rows.count - Self.historySyncEvidenceLimit)
        }
        if let data = try? JSONEncoder().encode(rows) {
            defaults.set(data, forKey: Key.historySyncEvidence)
        }
    }

    // MARK: Alert debounce persistence (consumed by SyncAlertPolicy)

    func alertLastFired() -> [SyncAlert: Date] {
        let raw = defaults.dictionary(forKey: Key.alertFired) as? [String: Double] ?? [:]
        var out: [SyncAlert: Date] = [:]
        for (k, v) in raw where v > 0 {
            if let alert = SyncAlert(rawValue: k) { out[alert] = Date(timeIntervalSince1970: v) }
        }
        return out
    }

    func markAlertsFired(_ alerts: [SyncAlert], at now: Date = Date()) {
        var raw = defaults.dictionary(forKey: Key.alertFired) as? [String: Double] ?? [:]
        for a in alerts { raw[a.rawValue] = now.timeIntervalSince1970 }
        defaults.set(raw, forKey: Key.alertFired)
    }
}

/// Posts the debounced silent-failure notifications (#44). One notification per condition per
/// `SyncAlertPolicy.renotifyInterval`; never spams. Authorization is requested LAZILY and
/// provisionally — the first time there's actually something to say — so a healthy user is never
/// prompted on launch and quiet alerts land in Notification Center without an upfront dialog.
struct LocalAlertCenter {
    var store = ObservabilityStore()
    var policy = SyncAlertPolicy()
    // Computed (not a stored property) so the synthesized memberwise init stays internal — i.e.
    // `LocalAlertCenter()` is callable from the other files that fire alerts.
    private var center: UNUserNotificationCenter { .current() }

    /// Evaluate the current state and post a debounced notification for each firing condition.
    /// No-op when nothing's wrong. `batteryPercent == nil` (e.g. the background session is already
    /// torn down) simply skips the low-battery check rather than firing falsely.
    /// `recording` is the already-classified verdict from `EpochRecordingHealth` (the caller owns
    /// the two timestamps it needs). Defaulted to `.recording` so a caller that cannot supply them
    /// behaves exactly as before and can never raise a false alarm.
    func evaluate(now: Date = Date(), batteryPercent: Int?, healthAuthorized: Bool,
                  recording: EpochRecordingHealth.Status = .recording) async {
        let fire = policy.alertsToFire(
            now: now,
            lastSuccessfulSync: store.lastSuccessfulSync,
            batteryPercent: batteryPercent,
            healthAuthorized: healthAuthorized,
            healthEverAuthorized: store.healthEverAuthorized,
            lastFired: store.alertLastFired(),
            recording: recording)
        guard !fire.isEmpty, await ensureAuthorized() else { return }
        for alert in fire { await post(alert) }
        store.markAlertsFired(fire, at: now)
    }

    private func ensureAuthorized() async -> Bool {
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return true
        case .notDetermined:
            // Provisional auth posts quietly (no upfront prompt) — appropriate for an alert the
            // user hasn't asked for but would want when something silently breaks.
            return (try? await center.requestAuthorization(options: [.alert, .sound, .provisional])) ?? false
        default:
            return false
        }
    }

    private func post(_ alert: SyncAlert) async {
        let content = UNMutableNotificationContent()
        let copy = Self.copy(for: alert)
        content.title = copy.title
        content.body = copy.body
        // One pending request per condition (stable id) — re-posting just refreshes it.
        let request = UNNotificationRequest(identifier: "obs.alert.\(alert.rawValue)",
                                            content: content, trigger: nil)
        try? await center.add(request)
    }

    /// Each silent-failure alert's text, pure so `AllNotificationsFitTests` can hold it to
    /// `NotificationBudget` (every notification must read in full when pressed and held).
    static func copy(for alert: SyncAlert) -> (title: String, body: String) {
        switch alert {
        case .notSynced:
            return (String(localized: "Not synced lately"),
                    String(localized: "OpenCircuit hasn't synced your device in a while. Open the app to refresh, and check Settings ▸ General ▸ Background App Refresh."))
        case .lowBattery:
            return (String(localized: "Ring battery low"),
                    String(localized: "Your RingConn battery is low — charge it soon to keep tracking."))
        case .healthAuthLost:
            return (String(localized: "Apple Health access off"),
                    String(localized: "OpenCircuit can no longer write to Apple Health. Re-enable it in Settings ▸ Health ▸ Data Access & Devices."))
        case .notRecording:
            // Names the SYMPTOM the wearer can verify (nothing new for hours) and the ONE action
            // that clears the proven cause, without asserting a cause we cannot confirm from here —
            // the ring's mode is not queryable. Deliberately concrete about what is being lost:
            // "not recording" is abstract, "heart rate and sleep" is not.
            return (String(localized: "Ring isn't recording"),
                    String(localized: "Your ring is connected but hasn't stored any heart rate or sleep data for several hours. Start a workout and stop it again — that usually clears it."))
        }
    }
}
