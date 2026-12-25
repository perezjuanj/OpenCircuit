// When one drain pass may open the ring's workout (sport, `0x02`) channel, and when a pass that
// didn't still owes it.
//
// WHY. The channel used to be foreground-only, so a workout the ring recognised stayed on the ring
// until the app was opened AND that open ran a full drain. The background drain runs about hourly
// and stamps the same clock the app-open throttle reads, so an open just after one was skipped too,
// workout channel included. The person then heard about the workout a day or more late, or not at
// all once it aged out of the two-day inbox.
//
// WHAT AN EMPTY CHECK COSTS. In the two ring diagnostics exports at hand (Gen 2 FR02.023 and Gen 3
// FR05.013, December 2026; health data, not in the repo) every sport open that found nothing was
// ACKed and closed by its own `0x50`, so it ends on the end marker, not on the 12 s no-page cut.
//
// Pure (no Apple frameworks) so every row is a CLI test.

import Foundation

public enum SportDrainPolicy {

    /// Background seconds that must be left before the channel is opened: its three writes (~1 s) and
    /// the no-page cut a silent ring runs into (`RingSession.drainEmptyNoPagesCap`, 12 s), plus 2 s.
    /// Being cut anyway loses nothing: each `0x4d` page is saved as it arrives, and the vitals pages
    /// before it are banked by the drain's own expiry handler.
    public static let minBackgroundSeconds: TimeInterval = 15

    /// Whether a background pass may open the sport channel now, after its vitals channels.
    /// - Parameter sleepBacklogPending: the ring still holds part of a night, which the next sync pulls
    ///   with bare `07` asks (decision 103). Those continue the LAST opened channel, so opening sport
    ///   here could point them at the wrong one.
    public static func mayOpenInBackground(secondsRemaining: TimeInterval, sleepBacklogPending: Bool) -> Bool {
        !sleepBacklogPending && secondsRemaining >= minBackgroundSeconds
    }

    /// Whether this drain emptied the sport channel: any round of it ended on the ring's end marker, or
    /// went quiet after delivering. A silent, cut-off or never-opened channel did not.
    public static func completed(_ traces: [HistoryChannelTrace]) -> Bool {
        traces.contains {
            $0.label == HistoryDrainPlan.sportStep.label
                && ($0.exitReason == .endMarker || $0.exitReason == .quietAfterPages)
        }
    }

    /// The app-open throttle with owed workouts folded in: an open that would be skipped because a drain
    /// ran recently still syncs when that drain left the sport channel unread. At most once per
    /// `interval`, so a ring that never answers the channel can't make every reconnect sync.
    public static func openIsThrottled(drainThrottled: Bool, sportOwed: Bool, lastOwedOpenAt: Date?,
                                       now: Date, interval: TimeInterval) -> Bool {
        guard drainThrottled, sportOwed else { return drainThrottled }
        guard let last = lastOwedOpenAt else { return false }
        return abs(now.timeIntervalSince(last)) < interval
    }
}
