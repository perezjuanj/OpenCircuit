// A morning backlog the ring trickles out is pulled to the end, never skipped by a new open
// (decision 103, refs #280 / #292).
//
// WHAT WAS SEEN (a tester's diagnostics export, build 109, RingConn Gen 3; described in our own
// words). The night was not lost overnight. A manual sync in the morning drained the sleep channel
// part of the way and the ring ENDED the drain on its `0x50`, so the app stopped asking. After that,
// each routine `07 00 00` keepalive banked one orphan page holding the NEXT sequential epoch(s): the
// ring still had the rest of the night and was handing it over a page at a time. An hour later an
// automatic background sync opened the channel and the ring jumped: a couple of head epochs, then
// only the last ~35 min, and about four hours were never delivered. Why a later open jumps is
// unknown (observed, cause unknown). What is known: on this ring `0x50` is not "the ring is empty".
//
// THE RULE.
//   103a. After a sleep-channel round the channel is NOT done while the newest delivered epoch lags
//         now by more than `lagThreshold` AND the last round or ask added new unique records; an
//         `0x50` no longer ends it in that state. Keep asking with bare `07 00 00` (the ask the
//         tester's ring answered with the next epochs) while each ask yields, inside
//         `foregroundWallBudget` and `DrainContinuation`'s background bound. An ask that yields
//         nothing ends it, as before. Within `lagThreshold` of now nothing changes.
//   103b. A sync that ends with the rule still true leaves `BacklogPending`. The next automatic
//         history work (and a manual Sync) first pulls with bare `07` asks, banked through the orphan
//         path, and only opens once the pull settles (lag cleared, or an ask yielded nothing). It
//         clears on either of those or after `pendingLifetime`.
//   103c. Every automatic ask goes through #418's floor (`holdsAutomaticAsk`); a manual Sync's own
//         asks are not floored, as on master.
//
// Pure rule + an async driver over `SleepBacklogLink`, so the loop `RingSession` runs is the loop the
// tests drive (a `RingSession` needs a real `CBPeripheral`).

import Foundation

public enum SleepBacklog {

    /// How far behind now the newest delivered epoch may be before the channel is not done (103a).
    public static let lagThreshold: TimeInterval = 20 * 60
    /// Wall time one sync may spend on backlog asks (103a/103b), from its first ask.
    public static let foregroundWallBudget: TimeInterval = 5 * 60
    /// A pending backlog older than this is dropped: the archive keeps 30 h (103b).
    public static let pendingLifetime: TimeInterval = 30 * 3600
    /// The smallest gap between consecutive delivered epochs that the `jump=` field reports (103d).
    public static let jumpGap: TimeInterval = 6 * 60

    /// The newest delivered epoch lags now by more than `lagThreshold`.
    public static func lags(newestEpoch: Date?, now: Date) -> Bool {
        guard let newestEpoch else { return false }
        return now.timeIntervalSince(newestEpoch) > lagThreshold
    }

    /// Why asking stopped while the lag rule was still true.
    public enum Halt: String, Equatable, Sendable {
        case budget, background, floor, link, cancelled
    }

    public enum Verdict: Equatable, Sendable {
        /// Send another bare `07 00 00`.
        case ask
        /// The newest delivered epoch is within `lagThreshold` of now.
        case caughtUp
        /// The last round or ask added no new unique record.
        case dry
        /// Still lagging and still yielding, but a bound stopped it: the backlog stays pending.
        case halted(Halt)

        /// The breadcrumb's `stop=` / `reason=` word.
        public var name: String {
            switch self {
            case .ask: return "ask"
            case .caughtUp: return "caught-up"
            case .dry: return "dry"
            case .halted(let h): return h.rawValue
            }
        }
    }

    /// After a sleep-channel round or a bare-`07` ask: ask again? (103a, 103b, 103c)
    ///
    /// - Parameters:
    ///   - budgetStartedAt: when this sync's first backlog ask went out (nil before the first).
    ///   - backgroundSecondsRemaining: nil in the foreground.
    ///   - floorHolds: #418's floor for an automatic ask (always false for a manual Sync). Consulted
    ///     only when an ask would otherwise go out, so it never logs a hold for an ask not wanted.
    public static func verdict(lastAskYielded: Bool, newestEpoch: Date?, now: Date,
                               budgetStartedAt: Date?, backgroundSecondsRemaining: TimeInterval?,
                               floorHolds: () -> Bool) -> Verdict {
        guard lastAskYielded else { return .dry }
        guard lags(newestEpoch: newestEpoch, now: now) else { return .caughtUp }
        if let budgetStartedAt, now.timeIntervalSince(budgetStartedAt) >= foregroundWallBudget {
            return .halted(.budget)
        }
        if let left = backgroundSecondsRemaining, left < DrainContinuation.minBackgroundSecondsForReopen {
            return .halted(.background)
        }
        if floorHolds() { return .halted(.floor) }
        return .ask
    }

    /// `first=HH:mm last=HH:mm jump=HH:mm>HH:mm` for delivered epochs (103d): the oldest and newest,
    /// and the largest gap of at least `jumpGap` between consecutive epochs in time order (`-` when none).
    public static func span(_ epochs: [Date], timeZone: TimeZone? = nil) -> String {
        guard !epochs.isEmpty else { return "first=- last=- jump=-" }   // i18n: machine (breadcrumb)
        let f = MachineFormat.dateFormatter("HH:mm", timeZone: timeZone)
        let sorted = epochs.sorted()
        var jump: (Date, Date)?
        for (a, b) in zip(sorted, sorted.dropFirst()) {
            let gap = b.timeIntervalSince(a)
            if gap >= jumpGap, gap > (jump.map { $0.1.timeIntervalSince($0.0) } ?? 0) { jump = (a, b) }
        }
        let jumpText = jump.map { "\(f.string(from: $0.0))>\(f.string(from: $0.1))" } ?? "-"
        return "first=\(f.string(from: sorted[0])) last=\(f.string(from: sorted[sorted.count - 1])) jump=\(jumpText)"
    }
}

/// 103b's persisted state: the ring still holds a backlog that a sync stopped pulling while it was
/// yielding. Lives in UserDefaults next to `EpochArchiveStore.lastDrainAt`, never in SwiftData.
public struct BacklogPending: Codable, Equatable, Sendable {
    /// The newest epoch delivered when the pull last stopped.
    public var newestEpoch: Date
    /// When it was first set (an update while pending keeps it, so expiry counts from here).
    public var setAt: Date

    public init(newestEpoch: Date, setAt: Date) {
        self.newestEpoch = newestEpoch
        self.setAt = setAt
    }

    public func isExpired(now: Date) -> Bool {
        now.timeIntervalSince(setAt) >= SleepBacklog.pendingLifetime
    }

    /// Whole minutes the newest epoch lags `now`.
    public func lagMinutes(now: Date) -> Int { Int(now.timeIntervalSince(newestEpoch) / 60) }
}

/// One open-and-stream round on a channel, as the drain loop sees it.
public struct SleepBacklogRound: Equatable {
    public var exitReason: HistoryChannelExitReason?
    /// The records this round put in the drain buffer, in arrival order.
    public var delivered: [BulkRecord]

    public init(exitReason: HistoryChannelExitReason?, delivered: [BulkRecord]) {
        self.exitReason = exitReason
        self.delivered = delivered
    }
}

/// What the drain loop needs from the ring session.
@MainActor
public protocol SleepBacklogLink: AnyObject {
    var now: Date { get }
    var isCancelled: Bool { get }
    /// Seconds iOS leaves this background run; nil in the foreground.
    var backgroundSecondsRemaining: TimeInterval? { get }
    /// Counters already in the archive or waiting to be banked (the pull's notion of "new").
    func archivedCounters() -> Set<UInt32>
    /// Counters in this sync's drain buffer (the reopen loop's notion of "new", as on master).
    func drainCounters() -> Set<UInt32>
    /// Open `step`'s channel and stream it until it ends.
    func drainRound(_ step: HistoryDrainPlan.Step, round: Int, allowContinuation: Bool) async -> SleepBacklogRound
    /// Send one bare `07 00 00` and wait out its answer. `inDrain`: the records land in the drain
    /// buffer; otherwise they are banked through the orphan path. nil when the write did not go out.
    func ask(inDrain: Bool) async -> [BulkRecord]?
    /// #418's floor for an automatic ask (`holdsAutomaticPointerWalk`).
    func holdsAutomaticAsk() -> Bool
    /// Record one `backlog:` breadcrumb.
    func noteBacklog(_ detail: String)
    /// 103b's persisted state for this ring.
    var pending: BacklogPending? { get set }
}

/// The drain loop for one sync: the pending pull (103b), each plan step's reopen rounds and the sleep
/// channel's lag continuation (103a), then settling the pending state.
@MainActor
public final class SleepBacklogDriver {
    private let link: SleepBacklogLink
    private let automatic: Bool
    private let timeZone: TimeZone?

    /// The sleep channel's last verdict this sync; nil when it was never judged.
    public private(set) var sleepVerdict: SleepBacklog.Verdict?

    /// - Parameter automatic: false only for a manual Sync, whose asks are not floored (103c).
    public init(link: SleepBacklogLink, automatic: Bool, timeZone: TimeZone? = nil) {
        self.link = link
        self.automatic = automatic
        self.timeZone = timeZone
    }

    /// The newest epoch the sleep backlog has delivered so far (the pending state's, before any ask).
    private var newest: Date?
    /// When this sync's first backlog ask went out: the wall budget runs from here.
    private var budgetStartedAt: Date?

    /// 103b. Before any open: while a backlog is pending, pull it with bare `07` asks (banked through
    /// the orphan path). Returns whether this sync may open a channel: only once the pull settled
    /// (the lag cleared, or an ask yielded nothing), never while it is still yielding.
    public func pullBeforeOpen() async -> Bool {
        guard let pending = link.pending else { return true }
        let now = link.now
        if pending.isExpired(now: now) {
            clear(pending, reason: "expired")
            return true
        }
        newest = pending.newestEpoch
        var known = link.archivedCounters()
        let run = await askWhileYielding(inDrain: false, known: &known, yielded: true)
        link.noteBacklog("pull asks=\(run.asks) added=\(run.delivered.count) stop=\(run.verdict.name) "
                         + SleepBacklog.span(run.delivered, timeZone: timeZone))
        sleepVerdict = run.verdict
        settle()
        if case .halted = run.verdict { return false }
        return true
    }

    /// One plan step: open, reopen while a quiet-without-`0x50` round keeps yielding (as on master),
    /// then, on the sleep channel only, keep asking while the newest delivered epoch lags (103a).
    public func drainStep(_ step: HistoryDrainPlan.Step, continuationAllowed: Bool) async {
        var known = link.drainCounters()
        var round = 0
        var last: SleepBacklogRound?
        var gained = 0
        while true {
            let result = await link.drainRound(step, round: round, allowContinuation: continuationAllowed)
            last = result
            if link.isCancelled || !continuationAllowed { return }
            let fresh = result.delivered.filter { known.insert($0.counter).inserted }
            gained = fresh.count
            if step.channel == Command.syncChannelSleep { noteNewest(fresh) }
            let background = link.backgroundSecondsRemaining
            guard DrainContinuation.shouldReopen(
                exitReason: result.exitReason, recordsAdded: gained, round: round,
                inBackground: background != nil, backgroundSecondsRemaining: background ?? 0)
            else { break }
            round += 1
        }
        // Sleep channel only (103e), and only after a round the ring answered to its end: a cancelled,
        // link-lost or timed-out round says nothing about what the ring still holds.
        guard step.channel == Command.syncChannelSleep,
              let exit = last?.exitReason, [.endMarker, .quietAfterPages, .quietNoPages].contains(exit)
        else { return }
        let run = await askWhileYielding(inDrain: true, known: &known, yielded: gained > 0)
        if run.asks > 0 {
            link.noteBacklog("continue asks=\(run.asks) added=\(run.delivered.count) stop=\(run.verdict.name) "
                             + SleepBacklog.span(run.delivered, timeZone: timeZone))
        }
        sleepVerdict = run.verdict
    }

    /// Settle 103b's state from this sync's sleep verdict: still lagging while yielding → pending;
    /// caught up or dry → cleared. A sync that never judged the sleep channel leaves it as it was.
    public func finish() { settle() }

    private func settle() {
        guard let verdict = sleepVerdict else { return }
        let now = link.now
        switch verdict {
        case .ask:
            return
        case .caughtUp, .dry:
            if let pending = link.pending { clear(pending, reason: verdict.name) }
        case .halted:
            guard let newest else { return }
            if var pending = link.pending {
                pending.newestEpoch = newest
                link.pending = pending
            } else {
                let pending = BacklogPending(newestEpoch: newest, setAt: now)
                link.pending = pending
                link.noteBacklog("set lag=\(pending.lagMinutes(now: now))m reason=\(verdict.name)")
            }
        }
    }

    private func clear(_ pending: BacklogPending, reason: String) {
        link.pending = nil
        let now = link.now
        let lag = max(pending.newestEpoch, newest ?? pending.newestEpoch)
        link.noteBacklog("clear lag=\(Int(now.timeIntervalSince(lag) / 60))m reason=\(reason)")
    }

    private func noteNewest(_ fresh: [BulkRecord]) {
        guard let top = fresh.map({ $0.date(epoch: Command.syncEpoch) }).max() else { return }
        newest = max(newest ?? top, top)
    }

    private struct AskRun {
        var asks = 0
        var delivered: [Date] = []
        var verdict: SleepBacklog.Verdict = .dry
    }

    /// Bare `07` asks while `SleepBacklog.verdict` says ask. `yielded`: whether what came before
    /// (the round, or the pending state) added new records.
    private func askWhileYielding(inDrain: Bool, known: inout Set<UInt32>, yielded: Bool) async -> AskRun {
        var run = AskRun()
        var lastYielded = yielded
        while true {
            if link.isCancelled { run.verdict = .halted(.cancelled); return run }
            let automatic = self.automatic
            let link = self.link
            let verdict = SleepBacklog.verdict(
                lastAskYielded: lastYielded, newestEpoch: newest, now: link.now, budgetStartedAt: budgetStartedAt,
                backgroundSecondsRemaining: link.backgroundSecondsRemaining,
                floorHolds: { automatic && link.holdsAutomaticAsk() })
            guard verdict == .ask else { run.verdict = verdict; return run }
            if budgetStartedAt == nil { budgetStartedAt = link.now }
            guard let records = await link.ask(inDrain: inDrain) else { run.verdict = .halted(.link); return run }
            run.asks += 1
            let fresh = records.filter { known.insert($0.counter).inserted }
            noteNewest(fresh)
            run.delivered += fresh.map { $0.date(epoch: Command.syncEpoch) }
            lastYielded = !fresh.isEmpty
        }
    }
}
