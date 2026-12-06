// When a connected ring that sends nothing is "not streaming", and when it is only quiet (#442,
// decision 111).
//
// WHY. `RingSession` used to flag `notStreaming` the first time 10 s passed after the notify
// subscription with no data frame. Three ordinary things make a healthy ring silent that long: its
// own activity session (§5.5.1: no unsolicited pushes while one is open, the link stays UP), the
// overnight floor holding the app's own keepalive fetch (decision 102, so nothing elicits a reply),
// and reconnect churn re-arming the timer on every connect. The flag then also disabled manual
// Sync, so the data could not be pulled at all.
//
// The rule is a small state machine the app asks at each timer wake:
//   1. a data frame has arrived            -> `streaming` (nothing to say);
//   2. the first timeout has not passed    -> `streaming` (still waiting);
//   3. no probe sent yet                   -> `probe` (send ONE `0xD0`, which never walks the pointer);
//   4. a probe is out, second timeout not passed -> `streaming` (still waiting for the answer);
//   5. still silent, an activity session of THIS ring is open -> `activityQuiet` (neutral);
//   6. still silent                        -> `notStreaming` (the real warning).
//
// Pure (no Apple frameworks) so it unit-tests on the CLI.

import Foundation

public enum RingStreamWatchdog {

    /// Seconds after the notify subscription to wait for the first data frame, and again after the
    /// probe. 10 s is the value `RingSession` has always used.
    public static let timeout: TimeInterval = 10

    public enum Verdict: Equatable, Sendable {
        /// Nothing to show: a data frame arrived, or the wait is still running.
        case streaming
        /// The first timeout passed in silence and no probe has gone out on this connection.
        case probe
        /// Silent through the probe window and no activity session explains it: the warning.
        case notStreaming
        /// Silent through the probe window, but this ring has an activity session open: it sends
        /// less until that ends. A neutral line, not the warning.
        case activityQuiet
    }

    /// The outcome word of the one `stream-watchdog:` breadcrumb (decision 111d).
    public enum Outcome: String, Equatable, Sendable {
        case probeAnswered = "probe-answered"
        case stillSilent = "still-silent"
        case suppressedActivity = "suppressed-activity"
    }

    /// The metric-log source (and so the export prefix) of the breadcrumb.
    public static let breadcrumbSource = "stream-watchdog"

    /// - Parameters:
    ///   - dataFrameSeen: any non-`0x81` frame has arrived on this connection.
    ///   - probeSent: the one `0xD0` of this connection has already gone out.
    ///   - sinceSubscribe: seconds since the notify subscription was confirmed.
    ///   - activityOpen: an activity session of THIS ring is open now (`activitySessionOpen`).
    public static func verdict(dataFrameSeen: Bool, probeSent: Bool, sinceSubscribe: TimeInterval,
                               activityOpen: Bool) -> Verdict {
        if dataFrameSeen || sinceSubscribe < timeout { return .streaming }
        if !probeSent { return .probe }
        if sinceSubscribe < 2 * timeout { return .streaming }
        return activityOpen ? .activityQuiet : .notStreaming
    }

    /// How much longer `ring`'s open activity session can suppress the warning, or nil when none is
    /// open: its latest activity marker is a start, no later than `now`, and no older than
    /// `RingEventLog.openSessionCap`. Another ring's markers never count (each ring is paired on
    /// its own, as `activitySessions` does). A start older than the cap is treated as a lost end
    /// marker: it suppresses until the cap and no longer, and `RingStreamWatchdogDriver` re-checks
    /// the verdict when that time comes, so a lost end marker cannot hide a real warning past the cap.
    public static func activitySessionRemaining(ledger: RingActivityEventLedger, ring: String,
                                                now: Date) -> TimeInterval? {
        let markers = (ledger.events[ring] ?? [])
            .filter { $0.type == RingEventLog.activityType
                && ($0.value == RingEventLog.activityStart || $0.value == RingEventLog.activityEnd) }
            .sorted { $0.cursor < $1.cursor }
        guard let last = markers.last, last.value == RingEventLog.activityStart else { return nil }
        let age = now.timeIntervalSince(last.date)
        guard age >= 0, age <= RingEventLog.openSessionCap else { return nil }
        return RingEventLog.openSessionCap - age
    }

    /// Whether `ring` has an activity session open at `now` (`activitySessionRemaining`).
    public static func activitySessionOpen(ledger: RingActivityEventLedger, ring: String, now: Date) -> Bool {
        activitySessionRemaining(ledger: ledger, ring: ring, now: now) != nil
    }

    /// The breadcrumb's detail for a connection that reached the timeout: the outcome word only.
    public static func breadcrumb(_ outcome: Outcome) -> String { outcome.rawValue }
}
