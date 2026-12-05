// Ring clock offset — decision 109 (#438).
//
// The app decodes every ring counter as UTC seconds since `Command.syncEpoch` (PROTOCOL.md §5.6) and
// never sets the ring's clock (no time-set command is decoded). A ring whose own clock runs BEHIND
// the phone therefore stores a whole night, its stages and its vitals early by the same amount, and
// nothing caught it: the existing guards only clamp a clock that is AHEAD. Observed, cause unknown.
//
// This file is the whole correction, pure so it tests on the CLI:
//   • 109a the estimator: one sample per `0x4c` page from its RAW newest counter, the estimate is the
//     minimum over the last 24 h of phone time, valid only with enough samples over enough time;
//   • 109b the behind-only rule with its hysteresis;
//   • 109c `corrected(_:by:)`, the ONE function that maps a raw ring counter to a corrected one, and
//     `correctedFrame(_:by:)`, which applies it once at arrival to every counter-bearing frame;
//   • 109d `shifted(_:by:)`, the same function applied to records already held;
//   • 109e `diagnosticsLine(now:)`.
//
// With no correction engaged every function here returns its input unchanged, so a ring on time is
// byte-identical to the app without this file. Ahead rings are never corrected (109b).

import Foundation

public struct RingClockOffset: Equatable, Sendable {

    // MARK: 109a — estimator

    /// Samples older than this (phone time) leave the estimate.
    public static let window: TimeInterval = 24 * 3600
    /// A valid estimate needs at least this many samples…
    public static let minimumSamples = 6
    /// …whose receipt times span at least this long.
    public static let minimumSpan: TimeInterval = 30 * 60

    // MARK: 109b — the rule

    /// A valid estimate of this or more engages a correction.
    public static let engageThreshold = 15 * 60
    /// Once engaged, the correction changes only for a valid estimate this far from it.
    public static let changeThreshold = 10 * 60

    /// Samples received within one phone minute share a bucket: a drain delivers dozens of pages a
    /// second, and the estimate needs only their minimum, count and receipt span. So the window is
    /// kept at one-minute resolution, and the persisted state stays small (at most one bucket per
    /// minute of the last 24 h).
    public struct Bucket: Equatable, Sendable {
        public var firstAt: Int64
        public var lastAt: Int64
        public var minimum: Int64
        public var count: Int64

        public init(firstAt: Int64, lastAt: Int64, minimum: Int64, count: Int64) {
            self.firstAt = firstAt
            self.lastAt = lastAt
            self.minimum = minimum
            self.count = count
        }
    }

    /// A VALID estimate: seconds the ring's clock is behind the phone (negative = ahead).
    public struct Estimate: Equatable, Sendable {
        public let seconds: Int
        public let samples: Int
        public let span: TimeInterval
    }

    public private(set) var buckets: [Bucket]
    /// Seconds added to every raw ring counter, or nil when no correction is engaged. Always a
    /// positive whole number of minutes (only a ring BEHIND the phone is corrected).
    public private(set) var correction: Int?

    public init(buckets: [Bucket] = [], correction: Int? = nil) {
        self.buckets = buckets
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

    /// The minimum sample over the last 24 h of phone time, or nil when it isn't valid yet.
    public func estimate(now: Date) -> Estimate? {
        let live = buckets.filter { Double($0.lastAt) > now.timeIntervalSince1970 - Self.window }
        guard let first = live.first, let last = live.last,
              let minimum = live.map(\.minimum).min() else { return nil }
        let count = Int(live.reduce(0) { $0 + $1.count })
        let span = TimeInterval(last.lastAt - first.firstAt)
        guard count >= Self.minimumSamples, span >= Self.minimumSpan else { return nil }
        return Estimate(seconds: Int(minimum), samples: count, span: span)
    }

    /// 109b. No valid estimate changes nothing; under 15 min (or ahead) means no correction; 15 min or
    /// more engages the estimate rounded to the nearest minute; once engaged it moves only for an
    /// estimate 10 min or more away.
    public static func nextCorrection(current: Int?, estimate: Int?) -> Int? {
        guard let estimate else { return current }
        guard estimate >= engageThreshold else { return nil }
        let rounded = Int((Double(estimate) / 60).rounded()) * 60
        guard let current else { return rounded }
        return abs(estimate - current) >= changeThreshold ? rounded : current
    }

    /// Feed one frame as it ARRIVED (raw, before any correction). Only a `0x4c` page is a sample.
    /// Returns the delta D when the correction engaged, changed or was removed (109d shifts what is
    /// held by D in the same step); nil when it stayed as it was.
    @discardableResult
    public mutating func observe(rawFrame: [UInt8], receivedAt: Date) -> Int? {
        guard let sample = Self.sample(rawPage: rawFrame, receivedAt: receivedAt) else { return nil }
        record(sample: sample, receivedAt: receivedAt)
        let next = Self.nextCorrection(current: correction, estimate: estimate(now: receivedAt)?.seconds)
        guard next != correction else { return nil }
        let delta = (next ?? 0) - (correction ?? 0)
        correction = next
        return delta
    }

    mutating func record(sample: Int, receivedAt: Date) {
        let at = Int64(receivedAt.timeIntervalSince1970.rounded(.down))
        let cutoff = receivedAt.timeIntervalSince1970 - Self.window
        buckets.removeAll { Double($0.lastAt) <= cutoff }
        if var last = buckets.last, last.firstAt / 60 == at / 60 {
            last.lastAt = max(last.lastAt, at)
            last.minimum = min(last.minimum, Int64(sample))
            last.count += 1
            buckets[buckets.count - 1] = last
        } else {
            buckets.append(Bucket(firstAt: at, lastAt: at, minimum: Int64(sample), count: 1))
        }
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
    /// `ring clock: ahead <H>h<MM>m, not corrected`, or `ring clock: not enough samples`. Durations
    /// and counts only, never a clock time. An engaged correction is never hidden: while the estimate
    /// has too few samples the line still names it.
    public func diagnosticsLine(now: Date) -> String {
        guard let estimate = estimate(now: now) else {
            return "ring clock: not enough samples" + (correction.map { " correction=\(Self.duration($0))" } ?? "")
        }
        if estimate.seconds < 0 {
            return "ring clock: ahead \(Self.duration(-estimate.seconds)), not corrected"
        }
        return "ring clock: behind \(Self.duration(estimate.seconds)) "
            + "(samples \(estimate.samples) over \(Int(estimate.span / 3600)) h) "
            + "correction=\(correction.map(Self.duration) ?? "none")"
    }

    /// `<H>h<MM>m`, rounded to the nearest minute.
    static func duration(_ seconds: Int) -> String {
        let minutes = Int((Double(seconds) / 60).rounded())
        // i18n: machine
        return "\(minutes / 60)h" + (minutes % 60 < 10 ? "0" : "") + "\(minutes % 60)m"
    }

    // MARK: Persistence (the app keeps it per ring in UserDefaults, next to the epoch archive)

    /// Compact binary form: an 8-byte header (`correction`, or `Int64.min` for none), then 32 bytes
    /// per bucket. Little-endian Int64s.
    public func encoded() -> Data {
        var out = Data()
        out.reserveCapacity(8 + 32 * buckets.count)
        func put(_ v: Int64) { withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) } }
        put(correction.map(Int64.init) ?? .min)
        for b in buckets { put(b.firstAt); put(b.lastAt); put(b.minimum); put(b.count) }
        return out
    }

    /// Decodes `encoded()`; a malformed blob reads as a fresh state (no correction).
    public static func decoded(_ data: Data) -> RingClockOffset {
        let bytes = [UInt8](data)
        guard bytes.count >= 8, (bytes.count - 8) % 32 == 0 else { return RingClockOffset() }
        func get(_ i: Int) -> Int64 {
            var v: Int64 = 0
            for k in 0..<8 { v |= Int64(bytes[i + k]) << (8 * Int64(k)) }
            return v
        }
        let head = get(0)
        let correction: Int? = head == .min || head <= 0 ? nil : Int(head)
        let buckets = stride(from: 8, to: bytes.count, by: 32).map {
            Bucket(firstAt: get($0), lastAt: get($0 + 8), minimum: get($0 + 16), count: get($0 + 24))
        }
        return RingClockOffset(buckets: buckets, correction: correction)
    }
}
