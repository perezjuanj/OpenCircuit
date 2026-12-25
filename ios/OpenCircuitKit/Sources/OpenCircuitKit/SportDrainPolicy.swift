// When the ring's workout (sport, `0x02`) channel is read in the background, and when it is still owed.
//
// WHY. The channel used to be foreground-only, so a workout the ring recognised stayed on the ring
// until the app was opened AND that open ran a full drain. The background drain runs about hourly
// and stamps the same clock the app-open throttle reads, so an open just after one was skipped too,
// workout channel included. The workout then surfaced a day or more late, or not at all once it aged
// out of the two-day inbox.
//
// HOW. The background history drain is unchanged: it reads the vitals channels, commits, and writes
// Apple Health, and leaves the sport channel OWED. A separate sport pass follows it, and later wakes
// retry while the channel is owed. The pass never runs before a commit or a Health write, so a slow
// or long workout channel can't delay a night or the day's vitals.
//
// Pure (no Apple frameworks) so every row is a CLI test.

import Foundation

public enum SportDrainPolicy {

    /// Background seconds that must be left before a pass opens the channel: its three writes (~1 s) and
    /// the no-page cut a silent ring runs into (`RingSession.drainEmptyNoPagesCap`, 12 s), plus 2 s.
    public static let minBackgroundSeconds: TimeInterval = 15

    /// A pass that is still reading stops when this little background time is left. Nothing is lost:
    /// every `0x4d` page is saved as it arrives, and the channel stays owed.
    public static let stopBackgroundSeconds: TimeInterval = 5

    /// How long a wake waits after the last pass before it tries an owed channel again, so a ring that
    /// never empties it isn't asked on every ~2.5 min wake.
    public static let retryInterval: TimeInterval = 10 * 60

    /// Whether a background pass may open the sport channel now.
    /// - Parameter sleepBacklogPending: the ring still holds part of a night, which the next sync pulls
    ///   with bare `07` asks (decision 103). Those continue the LAST opened channel, so opening sport
    ///   here could point them at the wrong one.
    public static func mayOpenInBackground(secondsRemaining: TimeInterval, sleepBacklogPending: Bool) -> Bool {
        !sleepBacklogPending && secondsRemaining >= minBackgroundSeconds
    }

    /// Seconds a pass waits for a first page or end signal (`RingSession.drainEmptyNoPagesCap`), for more
    /// pages after one, and in total (`RingSession.drainTickCeiling`).
    static let noPagesCap = 12
    static let quietAfterPages = 3
    static let ceiling = 180

    /// Why a running pass ends now, or nil to keep waiting. Asked once a second.
    /// - Parameters:
    ///   - tick: seconds since the open.
    ///   - quietTicks: seconds since the last page.
    public static func passExit(_ trace: HistoryChannelTrace, tick: Int, quietTicks: Int, linkUp: Bool,
                                inBackground: Bool, secondsRemaining: TimeInterval) -> HistoryChannelExitReason? {
        if trace.endMarkerCount > 0 { return .endMarker }
        if !linkUp { return .linkUnusable }
        if mustStop(inBackground: inBackground, secondsRemaining: secondsRemaining) { return .cancelled }
        if trace.sawAnyPage || trace.sawEmptyHistorySignal {
            if quietTicks >= quietAfterPages { return .quietAfterPages }
        } else if tick >= noPagesCap {
            return .quietNoPages
        }
        return tick >= ceiling ? .hardTimeout : nil
    }

    /// Whether a running pass must stop now.
    static func mustStop(inBackground: Bool, secondsRemaining: TimeInterval) -> Bool {
        inBackground && secondsRemaining < stopBackgroundSeconds
    }

    /// Whether these channel reads emptied the sport channel: the ring said so, with its end marker or
    /// with the "already at the end" ACK. Pages that merely stopped don't count: a dropped link and a
    /// ring that releases one chunk per open (PROTOCOL.md §5.5) look the same.
    public static func emptied(_ traces: [HistoryChannelTrace]) -> Bool {
        traces.contains {
            guard $0.label == HistoryDrainPlan.sportStep.label else { return false }
            if $0.exitReason == .endMarker { return true }
            return $0.exitReason == .quietAfterPages && $0.sawEmptyHistorySignal && !$0.sawAnyPage
        }
    }
}

/// The sport stream a stopped pass left behind. The ring goes on sending it, so without this its pages
/// and its `0x50` would be counted for whichever channel the next drain opens, and end that channel early.
public struct StraySportStream: Equatable, Sendable {
    /// Silence that means the stream is over: the same three seconds a drained channel gets.
    public static let quiet: TimeInterval = 3
    /// How long a drain waits for the stream before it opens anyway. `claims` still sorts the frames then.
    public static let waitCap: TimeInterval = 10

    private var lastFrameAt: Date
    private var sawAck: Bool
    private var ended = false

    /// - Parameter pass: what the stopped pass had seen of its own channel.
    public init(pass: HistoryChannelTrace?, now: Date) {
        lastFrameAt = now
        sawAck = pass?.sawSyncAck ?? false
        ended = (pass?.endMarkerCount ?? 0) > 0
    }

    /// Whether the stream is over, by its own end marker or by silence. Three quiet seconds mean that
    /// only once the ring has answered the pass's open; an unanswered open gets the whole `waitCap`,
    /// because its late answer can't be told from the next channel's. `abs`: a moved clock can't hold it.
    public func isOver(now: Date) -> Bool {
        ended || abs(now.timeIntervalSince(lastFrameAt)) >= (sawAck ? Self.quiet : Self.waitCap)
    }

    /// Whether this inbound frame belongs to the stray stream and not to the open channel.
    /// - Parameter channel: the drain's open channel, nil while none is open.
    public mutating func claims(frame bytes: [UInt8], channel: HistoryChannelTrace?, now: Date) -> Bool {
        guard let opcode = bytes.first, !ended else { return false }
        let live = !isOver(now: now)
        switch opcode {
        case 0x4D:   // no other channel sends these, so one after a pause is still the stray stream's
            lastFrameAt = now
            return channel?.channel != HistoryDrainPlan.sportStep.channel
        case 0x82 where live && !sawAck:   // the pass was stopped before the ring answered its open
            sawAck = true
            lastFrameAt = now
            return true
        case 0x50 where live && channel?.sawSyncAck != true:   // an end before the channel's own open was answered
            ended = true
            return true
        default:
            return false
        }
    }
}

extension HistoryChannelTrace {
    /// `note(frame:)` for a workout pass: a `0x50` before the pass's own `0x82` is a late one from the
    /// drain before it, and must not read as "the sport channel is empty".
    public mutating func notePass(frame bytes: [UInt8]) {
        if bytes.first == 0x50, !sawSyncAck { return }
        note(frame: bytes)
    }
}

/// What the app remembers about one ring's sport channel. Persisted as one value per ring.
public struct SportDrainLedger: Codable, Equatable, Sendable {
    /// The last history drain or pass left the channel unread or unfinished.
    public private(set) var owed = false
    /// When the channel was last emptied.
    public private(set) var emptiedAt: Date?
    /// When a page last brought records the app didn't have, on the PHONE's clock.
    public private(set) var newRecordsAt: Date?
    /// When a background pass last opened the channel.
    public private(set) var passAt: Date?
    /// When an app open was last let through its throttle because the channel was owed.
    public private(set) var owedOpenAt: Date?

    public init() {}

    /// A history drain or a pass ended, having made these channel reads. While the ring's own activity
    /// session is open the channel stays owed even if it came back empty: the records may still be held
    /// back (decision 110), and the first wake after the session ends should ask again. With an event log
    /// that can't say, records that only just arrived need one more empty read to prove the workout is
    /// over (`AutomaticWorkoutAnnouncement.isSettled`); a later wake makes it, not the next hourly drain.
    public mutating func noteDrain(_ traces: [HistoryChannelTrace], activity: RingActivityDrain.Activity, now: Date) {
        let emptied = SportDrainPolicy.emptied(traces)
        let fresh = newRecordsAt.map { abs(now.timeIntervalSince($0)) < AutomaticWorkoutAnnouncement.settle } ?? false
        owed = !emptied || activity == .open || (activity == .unknown && fresh)
        if emptied { emptiedAt = now }
    }

    public mutating func noteNewRecords(now: Date) { newRecordsAt = now }

    public mutating func notePassStarted(now: Date) { passAt = now }

    /// Whether a background pass is wanted. Right after a drain it always is, while owed; a later wake
    /// waits out `retryInterval`. `abs`: a clock moved back must not hold it for days.
    public func wantsPass(afterDrain: Bool, now: Date) -> Bool {
        guard owed else { return false }
        guard !afterDrain, let last = passAt else { return true }
        return abs(now.timeIntervalSince(last)) >= SportDrainPolicy.retryInterval
    }

    /// The app-open throttle with the owed channel folded in: an open that would be skipped because a
    /// drain ran recently still syncs when that drain left the channel owed. At most once per
    /// `interval`, so a ring that never answers the channel can't make every reconnect sync.
    public mutating func openIsThrottled(drainThrottled: Bool, now: Date, interval: TimeInterval) -> Bool {
        guard drainThrottled, owed else { return drainThrottled }
        if let last = owedOpenAt, abs(now.timeIntervalSince(last)) < interval { return true }
        owedOpenAt = now
        return false
    }
}
