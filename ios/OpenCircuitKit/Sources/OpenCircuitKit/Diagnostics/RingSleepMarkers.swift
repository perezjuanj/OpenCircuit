// The ring's overnight `0x10` `07`/`08` event-log entries (docs/PROTOCOL.md §5.5.1), banked for the
// diagnostics bundle ONLY.
//
// WHY. The `0x50` event log carries `0x10` `07` -> `08` pairs that, on the one ring with a known time
// zone, sat only in its overnight window (e.g. 00:09 -> 08:34). They MAY be the ring's own sleep
// start / wake markers: if they are, a wake marker is the "the wearer is up" signal the morning
// overnight-quiet hold (decisions 60, 102, 113) currently has to infer from steps, an app open or
// the clock. That meaning is 🔴 UNCONFIRMED: nobody has compared the markers with a real wake. The
// app used to drop them (only `0f`/`0a` are banked, `RingActivityEventLedger`), so no export could
// settle it. This file keeps them and prints each pair beside the stored night it overlaps, so
// tester exports answer the question on real nights.
//
// NOTHING READS THIS FOR A DECISION. No gate, sync, alert, score or Health write consumes it; it is
// shown in the diagnostics export and nowhere else. Pure (no Apple frameworks) so it unit-tests on
// the CLI. Codable so the app keeps it in UserDefaults (no SwiftData schema change).

import Foundation

public enum RingSleepMarkers {
    /// `0x10` values seen only overnight on the corpus ring. 🔴 hypothesis: sleep start / wake.
    public static let startValue: UInt8 = 0x07
    public static let endValue: UInt8 = 0x08

    /// Whether `event` is one of the overnight markers this file banks.
    public static func isMarker(_ event: RingEvent) -> Bool {
        event.type == RingEventLog.activityType && (event.value == startValue || event.value == endValue)
    }

    /// Longest gap a `07` -> `08` pair may span and still be paired. A POLICY bound: a night plus a
    /// long lie-in. A `07` with no `08` inside it prints on its own.
    public static let maxPairSpan: TimeInterval = 18 * 3600

    /// How far outside a stored night a pair may sit and still be compared with it.
    public static let nightMatchSlack: TimeInterval = 3 * 3600

    /// One stored night to compare against. `editedStart`/`editedEnd` are the user's own window
    /// when the night was edited (a person's correction is the closest thing to ground truth the
    /// export has).
    public struct NightRef: Equatable, Sendable {
        public let start: Date
        public let end: Date
        public let editedStart: Date?
        public let editedEnd: Date?

        public init(start: Date, end: Date, editedStart: Date? = nil, editedEnd: Date? = nil) {
            self.start = start
            self.end = end
            self.editedStart = editedStart
            self.editedEnd = editedEnd
        }
    }

    /// A `07` and/or `08` marker, paired when an `08` follows a `07` within `maxPairSpan` with no
    /// other `07` between them.
    public struct Pair: Equatable, Sendable {
        public let start: Date?
        public let end: Date?
    }

    /// Pairs one ring's markers, oldest first. Duplicates (the ring re-sends its log) collapse.
    public static func pairs(_ events: [RingEvent]) -> [Pair] {
        let markers = Set(events.filter(isMarker)).sorted { $0.cursor < $1.cursor }
        var out: [Pair] = []
        var open: Date?
        for m in markers {
            if m.value == startValue {
                if let s = open { out.append(Pair(start: s, end: nil)) }
                open = m.date
            } else if let s = open, m.date.timeIntervalSince(s) <= maxPairSpan, m.date >= s {
                out.append(Pair(start: s, end: m.date))
                open = nil
            } else {
                if let s = open { out.append(Pair(start: s, end: nil)) }
                open = nil
                out.append(Pair(start: nil, end: m.date))
            }
        }
        if let s = open { out.append(Pair(start: s, end: nil)) }
        return out
    }

    /// The stored night a pair overlaps (widened by `nightMatchSlack`), the one with the largest
    /// overlap if several do.
    public static func matchingNight(_ pair: Pair, nights: [NightRef]) -> NightRef? {
        guard let lo = pair.start ?? pair.end, let hi = pair.end ?? pair.start else { return nil }
        func overlap(_ n: NightRef) -> TimeInterval {
            let a = max(lo, n.start.addingTimeInterval(-nightMatchSlack))
            let b = min(hi, n.end.addingTimeInterval(nightMatchSlack))
            return b.timeIntervalSince(a)
        }
        return nights.filter { overlap($0) >= 0 }.max { overlap($0) < overlap($1) }
    }

    /// Signed minutes `marker - reference`, rounded, with an explicit sign ("+12m", "-48m", "0m").
    public static func delta(_ marker: Date, _ reference: Date) -> String {
        let m = Int((marker.timeIntervalSince(reference) / 60).rounded())
        return m > 0 ? "+\(m)m" : "\(m)m"
    }

    /// The diagnostics section: each pair beside the stored night it overlaps, plus a one-line
    /// summary. `format` renders a clock time the way the rest of the bundle does. Times and
    /// minute deltas only, never a health value.
    public static func diagnosticsSection(ledger: RingSleepMarkerLedger,
                                          nights: [NightRef],
                                          overflowHidden: [String: Int],
                                          format: (Date) -> String) -> [String] {
        var s: [String] = []
        s.append("# Ring sleep markers (0x50 type 0x10 07 -> 08, meaning UNCONFIRMED, last 14 days)")
        s.append("  compared with the stored night: start = marker 07 - stored bed, end = marker 08 - stored wake")
        let rings = Set(ledger.events.keys).union(overflowHidden.filter { $0.value > 0 }.keys).sorted()
        if rings.isEmpty { s.append("  (none seen)") }
        for ring in rings {
            if rings.count > 1 { s.append("  ring …\(ring.suffix(4)):") }
            s += ringLines(events: ledger.markers(ring: ring), nights: nights,
                           overflowHidden: overflowHidden[ring], format: format)
        }
        return s
    }

    /// One ring's lines of `diagnosticsSection`.
    static func ringLines(events: [RingEvent], nights: [NightRef], overflowHidden: Int?,
                          format: (Date) -> String) -> [String] {
        var s: [String] = []
        let all = pairs(events)
        if all.isEmpty { s.append("  (none seen)") }
        var endDeltas: [Int] = []
        for p in all {
            let span = "\(p.start.map(format) ?? "(no 07)") -> \(p.end.map(format) ?? "(no 08)")"
            guard let n = matchingNight(p, nights: nights) else {
                s.append("  \(span)  no stored night")
                continue
            }
            var line = "  \(span)  stored \(format(n.start)) -> \(format(n.end))"
            var parts: [String] = []
            if let st = p.start { parts.append("start \(delta(st, n.start))") }
            if let en = p.end {
                parts.append("end \(delta(en, n.end))")
                endDeltas.append(Int((en.timeIntervalSince(n.end) / 60).rounded()))
            }
            if let es = n.editedStart, let ee = n.editedEnd {
                var edited: [String] = []
                if let st = p.start { edited.append("start \(delta(st, es))") }
                if let en = p.end { edited.append("end \(delta(en, ee))") }
                parts.append("vs edited \(format(es)) -> \(format(ee)): " + edited.joined(separator: " "))
            }
            line += "  " + parts.joined(separator: ", ")
            s.append(line)
        }
        if !endDeltas.isEmpty {
            let sorted = endDeltas.map(abs).sorted()
            s.append("  summary: \(endDeltas.count) wake marker(s) beside a stored night, median |end| \(sorted[sorted.count / 2])m, max |end| \(sorted.last ?? 0)m")
        }
        if let hidden = overflowHidden, hidden > 0 {
            s.append("  ⚠️ event log OVERFLOWED (\(hidden) hidden): the ring shows only its oldest 40 entries, so newer markers are not visible")
        }
        return s
    }
}

/// Persisted, de-duplicated `07`/`08` markers across drains, per ring (see `RingSleepMarkers`).
public struct RingSleepMarkerLedger: Codable, Equatable, Sendable {
    public static let defaultsKey = "ringSleepMarkers.v1"
    /// Two weeks of nights: enough to compare against the stored nights the export prints.
    public static let retention: TimeInterval = 14 * 86_400
    /// Bound per ring, so a misbehaving log can't grow the blob without limit.
    public static let maxPerRing = 200

    public private(set) var events: [String: [RingEvent]]

    public init(events: [String: [RingEvent]] = [:]) { self.events = events }

    public static func load(_ defaults: UserDefaults = .standard) -> RingSleepMarkerLedger {
        guard let data = defaults.data(forKey: defaultsKey),
              let ledger = try? JSONDecoder().decode(Self.self, from: data) else { return .init() }
        return ledger
    }

    public func save(_ defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.defaultsKey) }
    }

    /// Bank one decoded frame from `ring`: its `07`/`08` markers, dropping duplicates and anything
    /// older than `retention` or more than an hour in the future. Other rings are pruned by age.
    public mutating func merge(_ frame: RingEventLog.Frame, ring: String, now: Date) {
        let lo = now.addingTimeInterval(-Self.retention)
        let hi = now.addingTimeInterval(3600)
        let keep = frame.events.filter(RingSleepMarkers.isMarker)
        events[ring] = Array(Array(Set((events[ring] ?? []) + keep))
            .filter { $0.date >= lo && $0.date <= hi }
            .sorted { $0.cursor < $1.cursor }
            .suffix(Self.maxPerRing))
        if events[ring]?.isEmpty == true { events[ring] = nil }
        for other in events.keys where other != ring {
            events[other] = events[other]?.filter { $0.date >= lo }
            if events[other]?.isEmpty == true { events[other] = nil }
        }
    }

    /// Decision 109d, as `RingActivityEventLedger.shift`: the ring re-sends the same window on every
    /// drain, so markers banked under the old clock correction move with it, or the next frame
    /// would add each marker a second time.
    public mutating func shift(ring: String, by delta: Int) {
        guard delta != 0, let held = events[ring] else { return }
        events[ring] = Array(Set(held.map {
            RingEvent(type: $0.type, value: $0.value, cursor: RingClockOffset.corrected($0.cursor, by: delta))
        })).sorted { $0.cursor < $1.cursor }
    }

    /// Every ring's markers, each ring kept apart (pairing across rings would be meaningless).
    public func markers(ring: String) -> [RingEvent] { events[ring] ?? [] }
}
