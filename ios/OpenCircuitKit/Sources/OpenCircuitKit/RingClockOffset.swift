// Ring clock offset — decision 109 (#438).
//
// The app decodes every ring counter as UTC seconds since `Command.syncEpoch` (PROTOCOL.md §5.6) and
// never sets the ring's clock (no time-set command is decoded). A ring whose own clock runs BEHIND
// the phone therefore stores a whole night, its stages and its vitals early by the same amount, and
// nothing caught it: the existing guards only clamp a clock that is AHEAD. Observed, cause unknown.
//
// This file is the whole correction, pure so it tests on the CLI:
//   • 109a/109g the estimator: one sample per `0x4c` page from its RAW newest counter, counted only
//     inside a STEADY LIVE RUN; the estimate is the minimum lag of the newest such run;
//   • 109b/109j(a) the behind-only rule: slow to engage (a steady run), immediate to remove (one
//     page that proves the correction too large), with a 10-min change hysteresis;
//   • 109c `corrected(_:by:)`, the ONE function that maps a raw ring counter to a corrected one, and
//     `correctedFrame(_:by:)`, which applies it once at arrival to every counter-bearing frame;
//   • 109d `shifted(_:by:)`, the same function applied to records already held;
//   • 109e `diagnosticsLine(now:)`.
//
// With no correction engaged every function here returns its input unchanged, so a ring on time is
// byte-identical to the app without this file. Ahead rings are never corrected (109b).
//
// WHY A RUN AND NOT THE MINIMUM OVER A DAY (109g). A correct ring handing over a late backlog
// (decision 103's trickle, FR05.011's page per open, a drain that ended early) also sends pages whose
// newest epoch lags receipt by hours, and with no near-now page in the last 24 h the plain minimum
// read that backlog's age as a slow clock. What separates the two is the RATE: on a slow clock the
// newest epoch advances with receipt time, so the lag stays flat; a backlog catching up makes it
// drift (the trickle hands over 150 s of epochs per 3-min keepalive, about 30 s more lag per page).
//
// DOCUMENTED LIMIT (109j(b)). A correct ring handing over a backlog at real-time rate (its lag flat
// for 60 min) with no backlog flagged looks exactly like a slow clock on the wire, and would engage.
// Not observed; it would self-correct at the first near-now page, which proves the correction too
// large and removes it before that page is corrected (109j(a)).

import Foundation

public struct RingClockOffset: Equatable, Sendable {

    // MARK: 109g — the estimator

    /// A steady live run needs at least this many consecutive samples…
    public static let minimumSamples = 6
    /// …whose receipt times span at least this long…
    public static let minimumSpan: TimeInterval = 60 * 60
    /// …where consecutive samples differ in lag by at most this…
    public static let maximumStep = 3 * 60
    /// …and the run's lags stay within this band.
    public static let maximumBand = 5 * 60
    /// A gap longer than this between two consecutive samples ends a run.
    public static let maximumGap: TimeInterval = 30 * 60
    /// The newest steady run counts only while its last sample is this recent (phone time).
    public static let window: TimeInterval = 24 * 3600
    /// A valid estimate of more than this, either way, is ignored (109g(4)).
    public static let plausibleLimit = 14 * 3600

    // MARK: 109b / 109j(a) — the rule

    /// A valid estimate of this or more engages a correction.
    public static let engageThreshold = 15 * 60
    /// Once engaged, ONE raw sample whose lag is more than this below the correction proves it too
    /// large: a ring whose clock is D behind can never deliver a record whose raw time is closer to
    /// the phone's clock than D. It is removed on that sample (109j(a)).
    public static let removeProof = 10 * 60
    /// Once engaged, the correction changes only for a valid estimate this far from it.
    public static let changeThreshold = 10 * 60

    /// Consecutive samples (receipt order) that may still be one steady run: what the estimator needs
    /// is their count, receipt span and lag band, so this is all it keeps. Receipt times are whole
    /// unix seconds, lags are seconds.
    public struct Run: Equatable, Sendable {
        public var count: Int64
        public var firstAt: Int64
        public var lastAt: Int64
        public var minimum: Int64
        public var maximum: Int64
        public var last: Int64

        public init(count: Int64, firstAt: Int64, lastAt: Int64, minimum: Int64, maximum: Int64, last: Int64) {
            self.count = count
            self.firstAt = firstAt
            self.lastAt = lastAt
            self.minimum = minimum
            self.maximum = maximum
            self.last = last
        }

        init(sample: Int64, at: Int64) {
            self.init(count: 1, firstAt: at, lastAt: at, minimum: sample, maximum: sample, last: sample)
        }

        public var span: TimeInterval { TimeInterval(lastAt - firstAt) }

        /// 109g(2): at least 6 samples over at least 60 min.
        public var isSteady: Bool { count >= RingClockOffset.minimumSamples && span >= RingClockOffset.minimumSpan }

        /// This run with `sample` appended, or nil when the sample starts a new run: received more
        /// than 30 min after (or before) the last one, a lag step over 3 min, or a band over 5 min.
        func extended(by sample: Int64, at: Int64) -> Run? {
            guard at >= lastAt, TimeInterval(at - lastAt) <= RingClockOffset.maximumGap,
                  abs(sample - last) <= Int64(RingClockOffset.maximumStep),
                  max(maximum, sample) - min(minimum, sample) <= Int64(RingClockOffset.maximumBand) else { return nil }
            return Run(count: count + 1, firstAt: firstAt, lastAt: at,
                       minimum: min(minimum, sample), maximum: max(maximum, sample), last: sample)
        }
    }

    /// A VALID estimate: seconds the ring's clock is behind the phone (negative = ahead), from the
    /// newest steady live run.
    public struct Estimate: Equatable, Sendable {
        public let seconds: Int
        public let samples: Int
        public let span: TimeInterval

        /// 109g(4): more than 14 h either way is not a clock this app will correct.
        public var isPlausible: Bool { abs(seconds) <= RingClockOffset.plausibleLimit }
    }

    /// The run the newest samples belong to, steady or not yet.
    public private(set) var current: Run?
    /// The newest run that was steady (it may be `current`, still growing).
    public private(set) var steady: Run?
    /// Seconds added to every raw ring counter, or nil when no correction is engaged. Always a whole
    /// number of minutes, and only ever engaged for a ring BEHIND the phone.
    public private(set) var correction: Int?

    public init(current: Run? = nil, steady: Run? = nil, correction: Int? = nil) {
        self.current = current
        self.steady = steady
        self.correction = correction
    }

    /// One sample: phone receipt time − (time of the page's newest record from its RAW counter +
    /// 150 s). Nil for anything but a `0x4c` page carrying at least one record.
    public static func sample(rawPage: [UInt8], receivedAt: Date) -> Int? {
        guard rawPage.first == Frame.responseID(Opcode.page4C),
              let newest = BulkSleep.records(fromPage: rawPage).map(\.counter).max() else { return nil }
        let end = TimeInterval(Int(newest) + Command.syncEpoch + BulkRecord.epochSeconds)
        return Int((receivedAt.timeIntervalSince1970 - end).rounded())
    }

    /// 109g(3): the minimum lag of the newest steady live run whose last sample is within the last
    /// 24 h, or nil (no valid estimate). Plausible or not: `observe` ignores an implausible one and
    /// the diagnostics line names it.
    public func estimate(now: Date) -> Estimate? {
        guard let steady, now.timeIntervalSince1970 - Double(steady.lastAt) < Self.window else { return nil }
        return Estimate(seconds: Int(steady.minimum), samples: Int(steady.count), span: steady.span)
    }

    /// 109b with 109j(a), for a VALID estimate. No valid estimate changes nothing. With none engaged,
    /// 15 min or more engages the estimate rounded to the nearest minute, anything less (or ahead)
    /// leaves none. Once engaged it moves only for an estimate 10 min or more away, and a move that
    /// would land under 15 min (or at zero or below) reads as none, so no correction under the engage
    /// threshold can ever be set (109b). A run more than 10 min below the correction has normally
    /// removed it already in `observe` (`removeProof`); a run at EXACTLY 10 min below is not proof
    /// and reaches this, which is why the floor is checked here too.
    public static func nextCorrection(current: Int?, estimate: Int?) -> Int? {
        guard let estimate else { return current }
        let rounded = Int((Double(estimate) / 60).rounded()) * 60
        guard let current else { return estimate >= engageThreshold ? rounded : nil }
        guard abs(estimate - current) >= changeThreshold else { return current }
        return rounded >= engageThreshold ? rounded : nil
    }

    /// Feed one frame as it ARRIVED (raw, before any correction). Only a `0x4c` page is a sample, and
    /// none is taken while `sampling` is false (a backlog is pending or being pulled, 109g(1)).
    /// Returns the delta D when the correction engaged, changed or was removed (109d shifts what is
    /// held by D in the same step); nil when it stayed as it was. The caller corrects the frame only
    /// AFTER this, so a page that removes the correction is itself stored at its raw time.
    @discardableResult
    public mutating func observe(rawFrame: [UInt8], receivedAt: Date, sampling: Bool = true) -> Int? {
        guard let sample = Self.sample(rawPage: rawFrame, receivedAt: receivedAt) else { return nil }
        // 109j(a): proof that the engaged correction is too large, on ANY page (a lag can only be
        // too SMALL for a clock D behind if that clock is not D behind; a backlog page lags more,
        // never less). Every run held so far is proven wrong with it (the steady one AND the one in
        // progress), so the proving sample starts a fresh run and only a new 60-min steady run (109g)
        // may re-engage.
        // An implausible sample (over 14 h either way, 109g(4)) proves nothing.
        if let engaged = correction, sample < engaged - Self.removeProof, abs(sample) <= Self.plausibleLimit {
            correction = nil
            steady = nil
            current = nil
            if sampling { record(sample: sample, receivedAt: receivedAt) }
            return -engaged
        }
        guard sampling else { return nil }
        record(sample: sample, receivedAt: receivedAt)
        let valid = estimate(now: receivedAt).flatMap { $0.isPlausible ? $0.seconds : nil }
        let next = Self.nextCorrection(current: correction, estimate: valid)
        guard next != correction else { return nil }
        let delta = (next ?? 0) - (correction ?? 0)
        correction = next
        return delta
    }

    mutating func record(sample: Int, receivedAt: Date) {
        let at = Int64(receivedAt.timeIntervalSince1970.rounded(.down))
        let lag = Int64(sample)
        let run = current?.extended(by: lag, at: at) ?? Run(sample: lag, at: at)
        current = run
        if run.isSteady { steady = run }
    }

    // MARK: 109c — the one counter correction

    /// THE mapping from a raw ring counter to a corrected one (also the 109d shift, with a negative
    /// delta to undo). `0` and `0xFFFFFFFF` are sentinels, and a result outside the counter's range
    /// leaves the counter as it was.
    public static func corrected(_ counter: UInt32, by seconds: Int) -> UInt32 {
        guard seconds != 0, counter != 0, counter != .max else { return counter }
        let moved = Int64(counter) + Int64(seconds)
        guard moved > 0, moved < Int64(UInt32.max) else { return counter }
        return UInt32(moved)
    }

    /// The frame with every ring counter it carries passed through `corrected(_:by:)`, or the frame
    /// itself when `seconds` is nil or zero. An XOR trailer is patched by exactly the bytes that
    /// changed, so a valid frame stays valid and an invalid one stays invalid.
    ///
    /// Counter-bearing frames (layouts in PROTOCOL.md):
    ///   • `0x4c` §5.3 — 23-byte records from byte 3, counter at record [0:4], XOR trailer;
    ///   • `0x47` §5.2 — 47-byte records from byte 3, counter at record [0:4], XOR trailer;
    ///   • `0x4d` (#179) — 11-byte records from byte 3, cursor at record [0:4], XOR trailer;
    ///   • `0x4e` (#90) — cursor at [1:5], XOR trailer;
    ///   • `0x50` §5.5 — no trailer; 6-byte entries from byte 3, cursor at entry [2:6] (§5.5.1), or
    ///     the older 8-/12-byte end-of-history shapes `EpochRecord.parseEndOfHistory` reads.
    /// Not here, on purpose: `0x48` (its counter counts samples down; its session cursor only
    /// IDENTIFIES a burst, and moving it mid-burst would split one night in two), `0x12`/`0x13`
    /// (sample sequence counters), `0x11` (heartbeat event counter), and every descriptor.
    public static func correctedFrame(_ frame: [UInt8], by seconds: Int?) -> [UInt8] {
        guard let seconds, seconds != 0, let opcode = frame.first else { return frame }
        var out = frame
        switch opcode {
        case 0x4C: correctRecords(&out, length: BulkRecord.length, trailer: true, seconds: seconds)
        case 0x47: correctRecords(&out, length: EpochRecord.ppgRecordSize, trailer: true, seconds: seconds)
        case 0x4D: correctRecords(&out, length: HistoricalSportFrame.recordLength, trailer: true, seconds: seconds)
        case 0x4E:
            guard out.count >= 8 else { return frame }
            let x = correctCounter(&out, at: 1, seconds: seconds)
            out[out.count - 1] ^= x
        case 0x50:
            if out.count >= 3 + RingEventLog.entryLength, (out.count - 3) % RingEventLog.entryLength == 0 {
                for entry in stride(from: 3, to: out.count, by: RingEventLog.entryLength) {
                    _ = correctCounter(&out, at: entry + 2, seconds: seconds)
                }
            } else if out.count == 12 {
                _ = correctCounter(&out, at: 4, seconds: seconds)
                _ = correctCounter(&out, at: 8, seconds: seconds)
            } else if out.count == 8 {
                _ = correctCounter(&out, at: 4, seconds: seconds)
            }
        default:
            return frame
        }
        return out
    }

    /// The correction THIS state applies to a frame at arrival.
    public func corrected(frame: [UInt8]) -> [UInt8] {
        Self.correctedFrame(frame, by: correction)
    }

    /// Whole records from byte 3 up to the trailer; a trailing partial record is left alone, as every
    /// decoder drops it.
    private static func correctRecords(_ frame: inout [UInt8], length: Int, trailer: Bool, seconds: Int) {
        guard frame.count >= 3 + length + (trailer ? 1 : 0) else { return }
        let end = frame.count - (trailer ? 1 : 0)
        var x: UInt8 = 0
        for record in stride(from: 3, through: end - length, by: length) {
            x ^= correctCounter(&frame, at: record, seconds: seconds)
        }
        if trailer { frame[frame.count - 1] ^= x }
    }

    /// Rewrites the big-endian counter at `offset`; returns the XOR of the bytes it changed.
    private static func correctCounter(_ frame: inout [UInt8], at offset: Int, seconds: Int) -> UInt8 {
        guard offset + 4 <= frame.count else { return 0 }
        let raw = UInt32(frame[offset]) << 24 | UInt32(frame[offset + 1]) << 16
            | UInt32(frame[offset + 2]) << 8 | UInt32(frame[offset + 3])
        let fixed = corrected(raw, by: seconds)
        var x: UInt8 = 0
        for k in 0..<4 {
            let byte = UInt8((fixed >> (24 - 8 * UInt32(k))) & 0xFF)
            x ^= frame[offset + k] ^ byte
            frame[offset + k] = byte
        }
        return x
    }

    // MARK: 109d — one time base for what is already held

    /// Records shifted by `delta` seconds through the same counter function.
    public static func shifted(_ records: [BulkRecord], by delta: Int) -> [BulkRecord] {
        guard delta != 0 else { return records }
        return records.compactMap { record in
            var raw = record.raw
            _ = correctCounter(&raw, at: 0, seconds: delta)
            return BulkRecord(raw)
        }
    }

    /// Counters (ledgers keyed by epoch counter) shifted by `delta` seconds.
    public static func shifted(_ counters: Set<UInt32>, by delta: Int) -> Set<UInt32> {
        guard delta != 0 else { return counters }
        return Set(counters.map { corrected($0, by: delta) })
    }

    // MARK: 109e — diagnostics

    /// `ring clock: behind <H>h<MM>m (samples N over H h) correction=<H>h<MM>m|none`, or
    /// `ring clock: ahead <H>h<MM>m, not corrected`, or `ring clock: not enough samples`, or (109g(4))
    /// `ring clock: implausible behind|ahead <H>h<MM>m (samples N over H h), ignored correction=…`.
    /// The span reads in minutes under an hour. Durations and counts only, never a clock time. An
    /// engaged correction is never hidden: with no valid estimate the line still names it.
    public func diagnosticsLine(now: Date) -> String {
        let engaged = "correction=\(correction.map(Self.duration) ?? "none")"
        guard let estimate = estimate(now: now) else {
            return "ring clock: not enough samples" + (correction == nil ? "" : " " + engaged)
        }
        let run = "(samples \(estimate.samples) over \(Self.span(estimate.span)))"
        let side = estimate.seconds < 0 ? "ahead" : "behind"
        if !estimate.isPlausible {
            return "ring clock: implausible \(side) \(Self.duration(abs(estimate.seconds))) \(run), ignored \(engaged)"
        }
        if estimate.seconds < 0 {
            return "ring clock: ahead \(Self.duration(-estimate.seconds)), not corrected"
        }
        return "ring clock: behind \(Self.duration(estimate.seconds)) \(run) \(engaged)"
    }

    /// `<H>h<MM>m`, rounded to the nearest minute.
    static func duration(_ seconds: Int) -> String {
        let minutes = Int((Double(seconds) / 60).rounded())
        // i18n: machine
        return "\(minutes / 60)h" + (minutes % 60 < 10 ? "0" : "") + "\(minutes % 60)m"
    }

    /// `<H> h`, or `<M> min` under an hour.
    static func span(_ seconds: TimeInterval) -> String {
        // i18n: machine
        seconds < 3600 ? "\(Int(seconds / 60)) min" : "\(Int(seconds / 3600)) h"
    }

    // MARK: Persistence (the app keeps it per ring in UserDefaults, next to the epoch archive)

    /// Compact binary form, little-endian Int64s: `correction` (or `Int64.min` for none), then
    /// `current` and `steady`, each a presence flag and six fields. 120 bytes, whatever the history.
    public func encoded() -> Data {
        var out = Data()
        out.reserveCapacity(120)
        func put(_ v: Int64) { withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) } }
        put(correction.map(Int64.init) ?? .min)
        for run in [current, steady] {
            put(run == nil ? 0 : 1)
            let r = run ?? Run(count: 0, firstAt: 0, lastAt: 0, minimum: 0, maximum: 0, last: 0)
            for v in [r.count, r.firstAt, r.lastAt, r.minimum, r.maximum, r.last] { put(v) }
        }
        return out
    }

    /// Decodes `encoded()`; any other blob reads as a fresh state (no correction).
    public static func decoded(_ data: Data) -> RingClockOffset {
        let bytes = [UInt8](data)
        guard bytes.count == 120 else { return RingClockOffset() }
        func get(_ i: Int) -> Int64 {
            var v: Int64 = 0
            for k in 0..<8 { v |= Int64(bytes[i + k]) << (8 * Int64(k)) }
            return v
        }
        func run(_ i: Int) -> Run? {
            guard get(i) == 1 else { return nil }
            return Run(count: get(i + 8), firstAt: get(i + 16), lastAt: get(i + 24),
                       minimum: get(i + 32), maximum: get(i + 40), last: get(i + 48))
        }
        let head = get(0)
        return RingClockOffset(current: run(8), steady: run(64),
                               correction: head == .min || head <= 0 ? nil : Int(head))
    }
}

/// 109h. Records whose samples were already persisted when the correction moved (orphans banked and
/// persisted in the base they arrived in, then shifted with what the session holds). They keep their
/// place in a drain, and its sleep-commit credit, but their samples are never written a second time:
/// `LocalStore.ingest` dedups only by each kind's forward watermark, so the shifted copy of an SpO₂
/// or HRV sample lands above it. Empty unless a shift happened, so nothing changes without one.
public struct PersistedBeforeShift: Equatable, Sendable {
    public private(set) var counters: Set<UInt32> = []

    public init() {}

    /// The correction moved by `delta`: what is already marked moves with it, and `persisted` (records
    /// still in the OLD base whose samples were already written) joins it.
    public mutating func shift(by delta: Int, persisted: [BulkRecord]) {
        guard delta != 0 else { return }
        counters = RingClockOffset.shifted(counters.union(persisted.map(\.counter)), by: delta)
    }

    /// What the session holds that it has already persisted, in the base it is in now (before a shift
    /// moves it): banked orphans still waiting for adoption, and the drain's own buffer once committed,
    /// or before that only its adopted head (`bulkRecords` starts as the adopted orphans, then gets
    /// re-hydrated and wire records, none of them persisted yet).
    public static func alreadyPersisted(pendingAdoption: [BulkRecord], bulkRecords: [BulkRecord],
                                        bulkFinalized: Bool, adoptedRecordCount: Int) -> [BulkRecord] {
        pendingAdoption + (bulkFinalized ? bulkRecords : Array(bulkRecords.prefix(max(0, adoptedRecordCount))))
    }

    /// `records` without the marked ones, whose marks are spent by this call.
    public mutating func unpersisted(_ records: [BulkRecord]) -> [BulkRecord] {
        guard !counters.isEmpty else { return records }
        let out = records.filter { !counters.contains($0.counter) }
        counters.subtract(records.map(\.counter))
        return out
    }
}
