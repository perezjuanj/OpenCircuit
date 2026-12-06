// The wake loop around `RingStreamWatchdog.verdict` (#442, decision 111g): the sequence of waits and
// effects, with every outside thing injected, so the sequence runs in tests with a fake clock.
//
// One driver per ring session (= per connection). `run()` is started at each notify subscription
// and cancelled by its owner; the probe flag lives in the driver, so a re-subscribe on the same
// connection never probes twice. The owner supplies:
//   - `sleep`: waits and answers whether it ran to the end (false = cancelled);
//   - `now`: a monotonic clock in seconds;
//   - the link's state (`subscribed`, `dataFrameSeen`, `linkBusy`), the open activity session's
//     remaining time, and the effects (`sendProbe`, `setNotStreaming`, `setActivityQuiet`, `record`).
//
// The sequence for a silent ring: probe at `timeout`, `notStreaming` at `2 * timeout`. A busy link
// (another owner holds it, 111g(c)) gets neither a probe nor a flag: the loop waits and looks again,
// so the probe goes out after the link is free. An open activity session turns the flag into
// `activityQuiet`, and the loop sleeps until that session crosses its cap and decides again
// (111g(b)): still no data frame, and `notStreaming` follows.

import Foundation

@MainActor
public final class RingStreamWatchdogDriver {

    public struct Hooks {
        public var sleep: (TimeInterval) async -> Bool
        public var now: () -> TimeInterval
        public var subscribed: () -> Bool
        public var dataFrameSeen: () -> Bool
        public var linkBusy: () -> Bool
        public var activityRemaining: () -> TimeInterval?
        public var sendProbe: () -> Void
        public var setNotStreaming: () -> Void
        public var setActivityQuiet: () -> Void
        public var record: (RingStreamWatchdog.Outcome) -> Void

        public init(sleep: @escaping (TimeInterval) async -> Bool,
                    now: @escaping () -> TimeInterval,
                    subscribed: @escaping () -> Bool,
                    dataFrameSeen: @escaping () -> Bool,
                    linkBusy: @escaping () -> Bool,
                    activityRemaining: @escaping () -> TimeInterval?,
                    sendProbe: @escaping () -> Void,
                    setNotStreaming: @escaping () -> Void,
                    setActivityQuiet: @escaping () -> Void,
                    record: @escaping (RingStreamWatchdog.Outcome) -> Void) {
            self.sleep = sleep
            self.now = now
            self.subscribed = subscribed
            self.dataFrameSeen = dataFrameSeen
            self.linkBusy = linkBusy
            self.activityRemaining = activityRemaining
            self.sendProbe = sendProbe
            self.setNotStreaming = setNotStreaming
            self.setActivityQuiet = setActivityQuiet
            self.record = record
        }
    }

    /// The one `0xD0` of this connection has gone out. Never reset.
    public private(set) var probeSent = false
    private var recorded = Set<RingStreamWatchdog.Outcome>()
    private let hooks: Hooks

    public init(hooks: Hooks) { self.hooks = hooks }

    /// A data frame arrived. If a probe went out and nothing else has been recorded for this
    /// connection, the probe was answered: the one breadcrumb. Cheap and idempotent: the owner calls
    /// it on every data frame.
    public func noteDataFrame() {
        guard probeSent, recorded.isEmpty else { return }
        recorded.insert(.probeAnswered)
        hooks.record(.probeAnswered)
    }

    private func record(_ outcome: RingStreamWatchdog.Outcome) {
        guard recorded.insert(outcome).inserted else { return }
        hooks.record(outcome)
    }

    /// Runs until a terminal outcome (`notStreaming`), a data frame, the end of the subscription, or
    /// cancellation. Each turn waits `RingStreamWatchdog.timeout`, except while quiet, which waits
    /// out the open session.
    public func run() async {
        let start = hooks.now()
        var quietWait: TimeInterval?
        while true {
            guard await hooks.sleep(quietWait ?? RingStreamWatchdog.timeout) else { return }
            guard hooks.subscribed() else { return }
            if hooks.dataFrameSeen() { noteDataFrame(); return }
            if hooks.linkBusy() {
                // Another owner holds the link: no probe, no flag. Look again after one short
                // timeout, never after the whole quiet wait again, or a busy moment at the cap wake
                // would keep `activityQuiet` up for another full session (111g(b)).
                if quietWait != nil { quietWait = RingStreamWatchdog.timeout }
                continue
            }
            let remaining = hooks.activityRemaining()
            switch RingStreamWatchdog.verdict(dataFrameSeen: false, probeSent: probeSent,
                                              sinceSubscribe: hooks.now() - start, activityOpen: remaining != nil) {
            case .streaming:
                continue
            case .probe:
                probeSent = true
                hooks.sendProbe()
            case .notStreaming:
                hooks.setNotStreaming()
                record(.stillSilent)
                return
            case .activityQuiet:
                if quietWait == nil {
                    hooks.setActivityQuiet()
                    record(.suppressedActivity)
                }
                // One second past the cap, so the session has crossed it when the loop decides again.
                quietWait = (remaining ?? 0) + 1
            }
        }
    }
}
