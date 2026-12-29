import Foundation

/// Decision 120d's `sleep-veto` breadcrumb (#482): what the night-scoping step's removing post-filters
/// did to an overnight block, and when the stale-remnant backstop declined a remnant. Counts and clock
/// times only, never an HR value. The app records the lines into the metric log, and the diagnostics
/// export prints them with the history drains.
///
/// Per staging run there is at most ONE veto line (the latest-ending judged block that overlaps
/// 00:00–06:00 local) and one remnant line. `Budget` keeps a bundle from flooding: the same night
/// re-stages on every drain, so a line is recorded only when its key (gate, block start, kept)
/// changes, and at most `Budget.linesPerWindow` lines per `Budget.window`.
public enum SleepVetoBreadcrumb {
    /// The metric-log source tag (and so the export's prefix).
    public static let source = "sleep-veto"

    public struct Line: Equatable, Sendable {
        public enum Kind: String, Codable, Sendable { case veto, remnant }
        public let kind: Kind
        /// The text recorded, e.g. `gate=hr block=23:00-06:30 vitals=84 kept=yes`.
        public let detail: String
        /// What makes two runs' lines "the same" for the budget: a re-staging of the same night
        /// repeats it even as the block grows.
        public let key: String
    }

    /// The lines one staging run produces (`BulkSleep.latestNight`'s scope), in `timeZone`.
    public static func lines(for scope: BulkSleep.NightScope, timeZone: TimeZone) -> [Line] {
        var calendar = MachineFormat.calendar
        calendar.timeZone = timeZone
        let clock = MachineFormat.dateFormatter("HH:mm", timeZone: timeZone)
        let day = MachineFormat.dateFormatter("yyyy-MM-dd HH:mm", timeZone: timeZone)
        var out: [Line] = []
        if let veto = scope.vetoes
            .filter({ overlapsSmallHours(start: $0.start, end: $0.end, calendar: calendar) })
            .max(by: { $0.end < $1.end }) {
            let kept = veto.kept ? "yes" : "no"
            out.append(Line(kind: .veto,
                            detail: "gate=\(veto.gate.rawValue) block=\(clock.string(from: veto.start))-"
                                + "\(clock.string(from: veto.end)) vitals=\(veto.vitals) kept=\(kept)",
                            key: "gate=\(veto.gate.rawValue) start=\(day.string(from: veto.start)) kept=\(kept)"))
        }
        if let start = scope.declinedRemnantStart {
            out.append(Line(kind: .remnant, detail: "remnant declined start=\(clock.string(from: start))",
                            key: "remnant start=\(day.string(from: start))"))
        }
        return out
    }

    /// Whether `[start, end]` overlaps 00:00–06:00 local on any day it touches.
    static func overlapsSmallHours(start: Date, end: Date, calendar: Calendar) -> Bool {
        guard end > start else { return false }
        var day = calendar.startOfDay(for: start)
        while day < end {
            guard let six = calendar.date(bySettingHour: 6, minute: 0, second: 0, of: day),
                  let next = calendar.date(byAdding: .day, value: 1, to: day) else { return false }
            if start < six && end > day { return true }
            day = next
        }
        return false
    }

    /// The breadcrumb's budget, persisted by the app between staging runs.
    public struct Budget: Codable, Equatable, Sendable {
        public static let window: TimeInterval = 12 * 3600
        public static let linesPerWindow = 8

        public var windowStart: Date?
        public var used = 0
        /// The key of the last line recorded, per `Line.Kind` raw value.
        public var lastKey: [String: String] = [:]

        public init() {}

        /// Whether to record `line` now, updating the budget when it is.
        public mutating func admit(_ line: Line, now: Date) -> Bool {
            guard lastKey[line.kind.rawValue] != line.key else { return false }
            if let start = windowStart, now.timeIntervalSince(start) < Self.window, now >= start {
                guard used < Self.linesPerWindow else { return false }
            } else {
                windowStart = now
                used = 0
            }
            used += 1
            lastKey[line.kind.rawValue] = line.key
            return true
        }
    }
}
