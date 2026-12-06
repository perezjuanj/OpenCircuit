// A ring busy with its own activity session, and the automatic drains that come back empty while it
// is (decision 110, #441).
//
// WHAT HAPPENED (a tester's diagnostics export, build 112, Gen 2; described in our own words). The
// ring logged an activity-session start (`0x50` type `0x10` value `0f`, PROTOCOL.md §5.5.1) and no
// end for about 4 h. Two automatic background drains in that window each opened the all-day and sleep
// channels and got `ack=true outcome=empty`. Then the user started a workout, and its `sport-enter`
// priming drain on the SAME all-day channel delivered the whole window. The archive was contiguous
// afterwards: the ring recorded throughout and released nothing to the automatic opens.
//
// WHAT DIFFERS (110a, from the code, no capture). Before its all-day open the workout path writes bare
// `07 00 00` fetches (the reach-idle descriptor probe) and then opens the all-day channel ALONE. The
// automatic path opens straight away and opens both channels. Which difference (or the foreground)
// made the ring answer is 🟡 unknown; the retry below replays the workout path's pre-drain steps with
// commands the automatic paths already send, and nothing else. Its bare `07 00 00` goes out only when
// the last channel the drain opened was all-day (110h(a)): never as a sleep-pointer ask.
//
// THE RULE (110b). After an AUTOMATIC drain whose all-day channel ended `ack=true outcome=empty`, while
// this ring has an activity session open (or its last descriptor's work-mode byte is busy: not idle,
// not on charger `0x04`, not settling `0x01`, decision 110g(a)), the
// archive's newest epoch is more than 10 min old and nothing holds an automatic pointer walk: ONE
// retry, all-day only, at most once per session start marker. A retry that yields nothing ends it
// until a new start marker or a drain that delivers.
//
// Pure (no Apple frameworks) so every row is a CLI test.

import Foundation

public enum RingActivityDrain {

    // MARK: - The ring's activity state (110b, 110d)

    /// What the breadcrumb says about the ring's own activity session.
    public enum Activity: String, Codable, Sendable, CaseIterable {
        /// A start marker with no end after it, inside `RingEventLog.openSessionCap`.
        case open
        /// No such marker: never started, ended, or past the cap.
        case closed
        /// The ring's event log has overflowed (§5.5.1): newer markers are not on the wire.
        case unknown
    }

    /// The start marker of the session still open among ONE ring's markers, or nil. Open means the
    /// latest start has no end after it and is no older than `RingEventLog.openSessionCap`, the same cap
    /// `RingEventLog.activitySessions` puts on every session. A start followed by another start is
    /// superseded by it (its end was lost). An end with no start, or a start in the future, opens nothing.
    public static func openSessionStart(_ events: [RingEvent], now: Date) -> RingEvent? {
        let markers = events.filter { $0.type == RingEventLog.activityType
                && ($0.value == RingEventLog.activityStart || $0.value == RingEventLog.activityEnd) }
            .sorted { $0.cursor < $1.cursor }
        guard let last = markers.last, last.value == RingEventLog.activityStart else { return nil }
        let age = now.timeIntervalSince(last.date)
        guard age >= 0, age < RingEventLog.openSessionCap else { return nil }
        return last
    }

    /// The session state for `ring` from the persisted ledger.
    public static func activity(_ ledger: RingActivityEventLedger, ring: String, now: Date) -> Activity {
        if ledger.overflow[ring] != nil { return .unknown }
        return openSessionStart(ledger.events[ring] ?? [], now: now) == nil ? .closed : .open
    }

    /// `0x02`/`0x03`, the idle work-modes (§5.4); the same test as `RingSession.isIdleMode`.
    public static func isIdleMode(_ mode: UInt8) -> Bool { mode == 0x02 || mode == 0x03 }

    /// A work-mode byte that counts as "not idle" for 110b/110c. Decision 110g(a): `0x04` (on charger)
    /// and `0x01` (startup/settle) do NOT count, so a docked or settling ring never triggers a retry or
    /// a boundary read; any other non-idle byte (e.g. `0x06`, sport) does.
    public static func isBusyMode(_ mode: UInt8) -> Bool {
        !isIdleMode(mode) && mode != 0x04 && mode != 0x01
    }

    // MARK: - 110d breadcrumb fields

    /// The two fields every `history-drain` breadcrumb gains: `act=open|closed|unknown` and
    /// `mode=<descriptor work-mode byte, hex>|-`. Shape words only, no times or values.
    public static func breadcrumbFields(activity: Activity, mode: UInt8?) -> String {
        "act=\(activity.rawValue) mode=\(mode.map(hex) ?? "-")"
    }

    private static func hex(_ byte: UInt8) -> String {
        let digits = String(byte, radix: 16)
        return "0x" + (digits.count < 2 ? "0" : "") + digits
    }

    /// The retry's `trigger=` word in its own `history-drain` line.
    public static let retryTrigger = "activity-retry"

    // MARK: - 110b the retry decision

    /// How stale the archive's newest epoch must be before a retry is worth it. Under this, the ring is
    /// demonstrably handing its epochs over and an empty all-day channel just means "caught up".
    public static let staleAfter: TimeInterval = 10 * 60

    /// Background seconds the retry needs: one bare `07 00 00` ask with no page (`backlogAskNoPageCap`,
    /// 6 s), the open's three writes (~1 s) and an empty channel's no-page cut (`drainEmptyNoPagesCap`,
    /// 12 s), plus a second of margin. Pages that do arrive keep the drain's own background-task
    /// assertion alive, and its expiry banks them (the drain's existing path), so nothing is lost if
    /// iOS ends the window anyway.
    public static let minBackgroundSeconds: TimeInterval = 20

    /// The channel outcome the rule reads for one drain: `.complete` when any all-day round of it added
    /// records (a reopened channel's last round is often `.empty` after a good first round), else the
    /// last all-day round's own outcome, or nil when the drain never opened the all-day channel.
    public static func allDayOutcome(_ traces: [HistoryChannelTrace]) -> HistoryChannelOutcome? {
        let allDay = traces.filter { $0.label == HistoryDrainPlan.allDayStep.label }
        if allDay.contains(where: { $0.recordsAdded > 0 }) { return .complete }
        return allDay.last?.outcome
    }

    /// The newest epoch among `records`, which the caller passes in the corrected time base (the
    /// archive and the drain buffer are both corrected at arrival, decision 109).
    public static func newestEpoch(_ records: [BulkRecord]) -> Date? {
        records.map { $0.date(epoch: Command.syncEpoch) }.max()
    }

    /// Whether a drain with this all-day outcome delivered records (re-arms a spent retry).
    public static func delivered(_ outcome: HistoryChannelOutcome?) -> Bool {
        outcome == .complete || outcome == .partial
    }

    /// What the once-per-marker limit is keyed on (110b, 110h(b)).
    public struct RetryKey: Equatable, Sendable {
        /// `start:<RAW cursor>` for a ledger session, or `mode` for a busy descriptor with none.
        public let id: String
        /// The session's start in the corrected time base; nil for `mode`.
        public let sessionStart: Date?

        public init(id: String, sessionStart: Date?) {
            self.id = id
            self.sessionStart = sessionStart
        }
    }

    public static let modeKeyID = "mode"

    /// The open session's start marker, keyed on its RAW (uncorrected) cursor so a decision-109
    /// correction move (`RingActivityEventLedger.shift`) cannot make the same physical marker look new
    /// (110h(b)); or, with no ledger session, the busy descriptor itself. nil = no reason to retry.
    /// `correction` is the one the ledger's cursors are currently in (corrected = raw + correction).
    public static func retryKey(openStart: RingEvent?, descriptorMode: UInt8?, correction: Int?) -> RetryKey? {
        if let openStart {
            let raw = RingClockOffset.corrected(openStart.cursor, by: -(correction ?? 0))
            return RetryKey(id: "start:\(raw)", sessionStart: openStart.date)
        }
        if let mode = descriptorMode, isBusyMode(mode) { return RetryKey(id: modeKeyID, sessionStart: nil) }
        return nil
    }

    /// 110h(a): whether the retry may send its bare `07 00 00` before its all-day open. Only when the
    /// last channel THIS drain opened was all-day (the foreground `[sleep, all-day]` order): an ask
    /// after a sleep open would be a sleep-pointer ask outside decision 103's rules, and after a sport
    /// open it would ask that channel. Otherwise the retry runs the all-day reopen alone, whose own
    /// open sequence already ends in the all-day `07 00 00`.
    public static func retryAsks(afterLastOpened channel: UInt8?) -> Bool {
        channel == Command.syncChannelAllDay
    }

    public enum Skip: String, Equatable, Sendable {
        /// A manual, Sleep Focus or workout-prime drain: only automatic drains retry.
        case notAutomatic
        /// The all-day channel delivered, never opened, or failed in a way that isn't the ring's
        /// clean "nothing for you" (`.empty`).
        case notEmpty
        /// No session open and the descriptor is not busy: idle, on charger, settling, or never read.
        case noSession
        /// This session's retry was spent and yielded nothing.
        case spent
        /// The archive's newest epoch is under `staleAfter` old: the ring is handing data over.
        case fresh
        /// Backgrounded with under `minBackgroundSeconds` left.
        case noBudget
        /// The sleep window or the overnight clock floor holds automatic pointer walks (#292).
        case pointerQuiet
    }

    public enum Decision: Equatable, Sendable {
        /// Retry once, and key the once-per-marker limit on `key`.
        case retry(key: RetryKey)
        case skip(Skip)
    }

    /// The whole 110b decision. Cheap inputs are plain values; `newestEpoch` (reads the archive) and
    /// `pointerQuiet` (records a `pointer-quiet:` breadcrumb when it holds) are asked last and only when
    /// every other condition already says retry, so a ring with no open session pays for neither.
    ///
    /// - Parameters:
    ///   - automatic: the drain was an automatic one (`HistoryDrainCadence.Request.automatic`, not the
    ///     workout prime).
    ///   - allDayOutcome: `allDayOutcome(_:)` of this drain.
    ///   - openStart: `openSessionStart` for this ring, nil when closed or when the log overflowed.
    ///   - descriptorMode: the last descriptor's work-mode byte `[2]`, nil before the first one.
    ///   - correction: the decision-109 correction the ledger's cursors are in (for the raw key).
    ///   - isSpent: whether this key's retry was already spent (`RingActivityRetryLedger.isSpent`).
    ///   - backgroundSecondsRemaining: nil in the foreground.
    ///   - newestEpoch: the archive's newest epoch in the corrected time base (decision 109).
    ///   - pointerQuiet: `holdsAutomaticPointerWalk(.keepalive)`; the retry's bare `07 00 00` is the
    ///     keepalive's own write, so it answers to the keepalive's hold, as decision 103c's asks do.
    public static func decide(automatic: Bool,
                              allDayOutcome: HistoryChannelOutcome?,
                              openStart: RingEvent?,
                              descriptorMode: UInt8?,
                              correction: Int?,
                              isSpent: (RetryKey) -> Bool,
                              backgroundSecondsRemaining: TimeInterval?,
                              now: Date,
                              newestEpoch: () -> Date?,
                              pointerQuiet: () -> Bool) -> Decision {
        guard automatic else { return .skip(.notAutomatic) }
        guard allDayOutcome == .empty else { return .skip(.notEmpty) }
        guard let key = retryKey(openStart: openStart, descriptorMode: descriptorMode, correction: correction)
        else { return .skip(.noSession) }
        guard !isSpent(key) else { return .skip(.spent) }
        if let remaining = backgroundSecondsRemaining, remaining < minBackgroundSeconds { return .skip(.noBudget) }
        if let newest = newestEpoch(), now.timeIntervalSince(newest) <= staleAfter { return .skip(.fresh) }
        guard !pointerQuiet() else { return .skip(.pointerQuiet) }
        return .retry(key: key)
    }

    // MARK: - 110c the foreground boundary read

    /// One quarter-hour step bucket (§5.4 `[4:6]`, #192).
    public static let quarter: TimeInterval = 15 * 60
    /// How close to a roll the boundary read goes out: the steps between the last read and the roll
    /// are the ones a quarter loses, so this is the most a quarter can still lose with the read in.
    public static let boundaryReadLead: TimeInterval = 60
    /// When inside the lead window the loop looks (so a descriptor already on its way can land first).
    public static let boundaryCheckBefore: TimeInterval = 40

    /// The phone time of the ring's next quarter-hour roll after `now`. The ring rolls at :00/:15/:30/:45
    /// of ITS clock, which reads `now − correction` when decision 109 corrects it (corrected = raw +
    /// correction). Every real UTC offset is a whole number of quarter hours, so UTC quarters are local ones.
    public static func nextQuarterRoll(after now: Date, correction: Int?) -> Date {
        let shift = TimeInterval(correction ?? 0)
        let ring = now.timeIntervalSince1970 - shift
        let next = (floor(ring / quarter) + 1) * quarter
        return Date(timeIntervalSince1970: next + shift)
    }

    /// Whether to write the boundary read (`0xD0`, which never walks the pointer) now: a session open
    /// (or the descriptor not idle), the app in the foreground, outside the sleep window, an idle link,
    /// inside the last `boundaryReadLead` before the roll, and no descriptor yet inside that window.
    public static func boundaryReadDue(now: Date, nextRoll: Date, lastDescriptorAt: Date?,
                                       sessionOpen: Bool, foreground: Bool, inSleepWindow: Bool,
                                       linkIdle: Bool) -> Bool {
        guard sessionOpen, foreground, !inSleepWindow, linkIdle else { return false }
        let toRoll = nextRoll.timeIntervalSince(now)
        guard toRoll > 0, toRoll <= boundaryReadLead else { return false }
        guard let last = lastDescriptorAt else { return true }
        return last < nextRoll.addingTimeInterval(-boundaryReadLead)
    }

    /// When the boundary loop should look next: `boundaryCheckBefore` ahead of the coming roll, or, once
    /// past that point, the same point before the roll after it.
    public static func nextBoundaryCheck(after now: Date, correction: Int?) -> Date {
        let roll = nextQuarterRoll(after: now, correction: correction)
        let check = roll.addingTimeInterval(-boundaryCheckBefore)
        return check > now ? check : check.addingTimeInterval(quarter)
    }
}

/// The once-per-marker limit (110b, 110h(b)), per ring. Codable so it can live in UserDefaults and
/// outlive the session: every background reconnect builds a new `RingSession`. No SwiftData change.
///
/// A small set of spent keys per ring, each aged out `RingEventLog.openSessionCap` after it was spent
/// (no session can be open longer, and a key is spent only while its session is open), so the same
/// physical session retries at most once even when its key changes shape:
///   • a 109 correction move: keys use the RAW cursor (`RingActivityDrain.retryKey`), so they don't move;
///   • an overflow flip `start:X` → `mode`: a `mode` key is spent while ANY key is live;
///   • the flip back `mode` → `start:X`: `start:X` is spent when a `mode` retry was spent after X began.
public struct RingActivityRetryLedger: Codable, Equatable, Sendable {
    public struct Spent: Codable, Equatable, Sendable {
        public let id: String
        public let at: Date
    }

    /// Ring identifier → the keys whose retry was spent and yielded nothing, oldest first.
    public private(set) var spent: [String: [Spent]]

    /// Most keys kept per ring. A session spends one; the rest cover overflow flips and new markers.
    public static let maxPerRing = 4

    public init(spent: [String: [Spent]] = [:]) { self.spent = spent }

    public static let defaultsKey = "ring.activityDrainRetry.v2"

    public static func load(_ defaults: UserDefaults = .standard) -> RingActivityRetryLedger {
        guard let data = defaults.data(forKey: defaultsKey),
              let ledger = try? JSONDecoder().decode(Self.self, from: data) else { return .init() }
        return ledger
    }

    public func save(_ defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.defaultsKey) }
    }

    /// `ring`'s spent keys still inside `openSessionCap` of `now`.
    public func live(ring: String, now: Date) -> [Spent] {
        (spent[ring] ?? []).filter {
            let age = now.timeIntervalSince($0.at)
            return age >= 0 && age < RingEventLog.openSessionCap
        }
    }

    /// Whether `key`'s physical session already spent its retry (see the type's comment).
    public func isSpent(ring: String, key: RingActivityDrain.RetryKey, now: Date) -> Bool {
        let held = live(ring: ring, now: now)
        if held.contains(where: { $0.id == key.id }) { return true }
        guard let start = key.sessionStart else { return !held.isEmpty }
        return held.contains { $0.id == RingActivityDrain.modeKeyID && $0.at >= start }
    }

    /// A drain (any trigger) whose all-day channel delivered re-arms the retry.
    public mutating func noteDrain(ring: String, allDayOutcome: HistoryChannelOutcome?) {
        if RingActivityDrain.delivered(allDayOutcome) { spent[ring] = nil }
    }

    /// A retry ran: one that delivered re-arms, one that yielded nothing spends `key` (bounded, aged).
    public mutating func noteRetry(ring: String, key: RingActivityDrain.RetryKey, delivered: Bool, now: Date) {
        guard !delivered else { spent[ring] = nil; return }
        let kept = live(ring: ring, now: now) + [Spent(id: key.id, at: now)]
        spent[ring] = Array(kept.suffix(Self.maxPerRing))
    }
}
