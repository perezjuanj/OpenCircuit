import Foundation
import OpenCircuitKit

/// The ring's side of the overnight clock floor (#280 decision 60 for drains, #292 decision 102 for
/// every other automatic pointer walker). Owns the floor's clock and its lie-in walk, answers
/// `PointerWalkGate` for each automatic emitter, and records the `sleep-window:` and `pointer-quiet:`
/// breadcrumbs (102d) into the metric log that the activity-log and diagnostics exports read.
///
/// Its own type, not more `RingSession` state, so the rule each emitter calls runs in tests: a
/// `RingSession` needs a real `CBPeripheral` and can't be built there. Breadcrumbs carry counts and
/// clock times only, never a health value.
@MainActor
final class RingPointerQuiet {
    /// The metric-log sources (and so the export prefixes) of the two breadcrumbs.
    static let pointerQuietSource = "pointer-quiet"
    static let sleepWindowSource = "sleep-window"

    /// When the lie-in walk was seen (decision 60). The key predates this type; keep it.
    static let lieInWalkAtKey = "drainGate.lieInWalkAt"
    /// `PointerQuietHolds`, persisted so a background reconnect inside a hold doesn't log it again.
    static let holdsKey = "pointerQuiet.holds.v1"
    /// The last `isInSleepWindow` value a `sleep-window:` line recorded.
    static let lastSleepWindowKey = "pointerQuiet.lastSleepWindowIn.v1"

    private let defaults: UserDefaults
    private let observability: ObservabilityStore
    private let calendar: Calendar
    private let clock: () -> Date

    init(defaults: UserDefaults = .standard, calendar: Calendar = .current, now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.observability = ObservabilityStore(defaults)
        self.calendar = calendar
        self.clock = now
    }

    var now: Date { clock() }

    var lieInWalkAt: Date? {
        get {
            let t = defaults.double(forKey: Self.lieInWalkAtKey)
            return t > 0 ? Date(timeIntervalSince1970: t) : nil
        }
        set { defaults.set(newValue?.timeIntervalSince1970 ?? 0, forKey: Self.lieInWalkAtKey) }
    }

    /// The wall-clock floor: 21:00–07:00 always, 07:00–11:00 until `lieInWalkAt`.
    var clockQuiet: Bool {
        OvernightQuiet.suppressAutomaticHistoryOpen(now: now, morningWalkAt: lieInWalkAt, calendar: calendar)
    }

    /// Whether the automatic `emitter` must hold now (102a), given the session's own window read.
    /// Records a `pointer-quiet:` line when the floor starts or stops holding this emitter kind.
    func holds(_ emitter: PointerWalkGate.Emitter, inSleepWindow: Bool) -> Bool {
        let t = now
        let floor = OvernightQuiet.suppressAutomaticHistoryOpen(now: t, morningWalkAt: lieInWalkAt, calendar: calendar)
        let before = loadHolds()
        var after = before
        if let line = after.record(emitter, inSleepWindow: inSleepWindow, clockQuiet: floor,
                                   lieIn: OvernightQuiet.isLieIn(t, calendar: calendar)) {
            observability.recordMetricEvent(source: Self.pointerQuietSource, detail: line, at: t)
            ringLog.notice("pointer-quiet: \(line, privacy: .public)")
        }
        if after != before, let data = try? JSONEncoder().encode(after) { defaults.set(data, forKey: Self.holdsKey) }
        return PointerWalkGate.holds(inSleepWindow: inSleepWindow, clockQuiet: floor)
    }

    /// Requests the floor's running hold of `emitter` has held (0 when none).
    func heldCount(_ emitter: PointerWalkGate.Emitter) -> Int { loadHolds().heldCount(emitter) }

    private func loadHolds() -> PointerQuietHolds {
        guard let data = defaults.data(forKey: Self.holdsKey),
              let holds = try? JSONDecoder().decode(PointerQuietHolds.self, from: data) else { return PointerQuietHolds() }
        return holds
    }

    /// Records a `sleep-window:` line when `isInSleepWindow`'s value changes (102d): the branch that
    /// decided it and the window's bounds as clock times.
    func noteSleepWindow(_ resolution: SleepWindowGate.Resolution) {
        guard defaults.object(forKey: Self.lastSleepWindowKey) as? Bool != resolution.isInWindow else { return }
        defaults.set(resolution.isInWindow, forKey: Self.lastSleepWindowKey)
        let line = resolution.breadcrumb(timeZone: calendar.timeZone)
        observability.recordMetricEvent(source: Self.sleepWindowSource, detail: line, at: now)
        ringLog.notice("sleep-window: \(line, privacy: .public)")
    }

    /// The lie-in walk (#280): a real same-day step increment of at least `threshold` between 07:00 and
    /// 11:00, stamped once per morning. Called from `RingSession`'s step handler with the same test as
    /// its wake latch. Returns whether this increment stamped the walk.
    @discardableResult
    func noteLieInWalk(stepDelta: Int, isRealIncrement: Bool, threshold: Int) -> Bool {
        let t = now
        guard isRealIncrement, stepDelta >= threshold,
              OvernightQuiet.isLieIn(t, calendar: calendar),
              !OvernightQuiet.hasMorningWalk(lieInWalkAt, now: t, calendar: calendar) else { return false }
        lieInWalkAt = t
        return true
    }
}
