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
    /// When the app was opened in the lie-in (#454, decision 113a). Its own key, so the release line
    /// can name which of the two ended the hold.
    static let morningOpenAtKey = "drainGate.morningOpenAt"
    /// `PointerQuietHolds`, persisted so a background reconnect inside a hold doesn't log it again.
    static let holdsKey = "pointerQuiet.holds.v1"
    /// The last `isInSleepWindow` value a `sleep-window:` line recorded.
    static let lastSleepWindowKey = "pointerQuiet.lastSleepWindowIn.v1"

    private let defaults: UserDefaults
    private let observability: ObservabilityStore
    /// Resolved on EVERY read, never once per session: a connected session can outlive a time-zone
    /// change, and the floor's 21:00–07:00 must follow the phone's zone as `.current` did on each
    /// call before #292 (102i-1).
    private let calendarProvider: () -> Calendar
    private let clock: () -> Date

    /// - Parameter calendar: a FIXED calendar for tests; nil (production) reads `Calendar.current` on
    ///   every call.
    convenience init(defaults: UserDefaults = .standard, calendar: Calendar? = nil, now: @escaping () -> Date = Date.init) {
        if let calendar {
            self.init(defaults: defaults, calendarProvider: { calendar }, now: now)
        } else {
            self.init(defaults: defaults, calendarProvider: { Calendar.current }, now: now)
        }
    }

    /// - Parameter calendarProvider: asked on every read (tests change the zone between reads).
    init(defaults: UserDefaults = .standard, calendarProvider: @escaping () -> Calendar,
         now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.observability = ObservabilityStore(defaults)
        self.calendarProvider = calendarProvider
        self.clock = now
    }

    var now: Date { clock() }
    private var calendar: Calendar { calendarProvider() }

    var lieInWalkAt: Date? {
        get {
            let t = defaults.double(forKey: Self.lieInWalkAtKey)
            return t > 0 ? Date(timeIntervalSince1970: t) : nil
        }
        set { defaults.set(newValue?.timeIntervalSince1970 ?? 0, forKey: Self.lieInWalkAtKey) }
    }

    var morningOpenAt: Date? {
        get {
            let t = defaults.double(forKey: Self.morningOpenAtKey)
            return t > 0 ? Date(timeIntervalSince1970: t) : nil
        }
        set { defaults.set(newValue?.timeIntervalSince1970 ?? 0, forKey: Self.morningOpenAtKey) }
    }

    /// The wall-clock floor: 21:00–07:00 always, 07:00–11:00 until this morning's walk or open.
    var clockQuiet: Bool {
        OvernightQuiet.suppressAutomaticHistoryOpen(now: now, morningWalkAt: lieInWalkAt, morningOpenAt: morningOpenAt,
                                                    calendar: calendar)
    }

    /// Whether the automatic `emitter` must hold now (102a), given the session's own window read.
    /// Records a `pointer-quiet:` line when the floor starts or stops holding this emitter kind.
    func holds(_ emitter: PointerWalkGate.Emitter, inSleepWindow: Bool) -> Bool {
        let floor = clockQuiet
        note(emitter, inSleepWindow: inSleepWindow, clockQuiet: floor)
        return PointerWalkGate.holds(inSleepWindow: inSleepWindow, clockQuiet: floor)
    }

    // MARK: Each emitter's whole decision (102i-3)
    //
    // The site passes its raw state and acts on the answer; the decision is `PointerWalkGate`'s pure
    // function. The breadcrumb counts a request only when the gate was actually asked (a busy link
    // never counts as held by the floor).

    /// The idle keepalive's write: `0xD0` while held, else `07 00 00`.
    func keepaliveCommand(inSleepWindow: Bool) -> [UInt8] {
        let floor = clockQuiet
        note(.keepalive, inSleepWindow: inSleepWindow, clockQuiet: floor)
        return PointerWalkGate.keepaliveCommand(inSleepWindow: inSleepWindow, clockQuiet: floor)
    }

    /// `maybeRequestDeviceStatusRefresh`'s choice. The window is read only if the link is free.
    func statusRefresh(link: PointerWalkGate.LinkState, inSleepWindow: @autoclosure () -> Bool) -> PointerWalkGate.StatusRefreshAction {
        guard link.ready, !link.busy else {
            return PointerWalkGate.statusRefresh(link: link, inSleepWindow: false, clockQuiet: false)
        }
        let window = inSleepWindow()
        let floor = clockQuiet
        let action = PointerWalkGate.statusRefresh(link: link, inSleepWindow: window, clockQuiet: floor)
        if action.askedGate { note(.deviceStatusRefresh, inSleepWindow: window, clockQuiet: floor) }
        return action
    }

    /// `idleForAutoMeasure`. The window is read only if the link is idle.
    func autoMeasureMayStart(link: PointerWalkGate.LinkState, inSleepWindow: @autoclosure () -> Bool) -> Bool {
        guard link.idle else { return false }
        let window = inSleepWindow()
        let floor = clockQuiet
        note(.autoMeasure, inSleepWindow: window, clockQuiet: floor)
        return PointerWalkGate.autoMeasureMayStart(link: link, inSleepWindow: window, clockQuiet: floor)
    }

    /// `RingScanner.captureForBackground`'s step after its drain was kicked.
    func backgroundStep(syncing: Bool, allowLivePoll: Bool, startedLiveRead: Bool,
                        inSleepWindow: @autoclosure () -> Bool) -> PointerWalkGate.BackgroundStep {
        let before = PointerWalkGate.backgroundStep(syncing: syncing, allowLivePoll: allowLivePoll,
                                                    startedLiveRead: startedLiveRead, inSleepWindow: false, clockQuiet: false)
        guard before.askedGate else { return before }
        let window = inSleepWindow()
        let floor = clockQuiet
        note(.backgroundLiveRead, inSleepWindow: window, clockQuiet: floor)
        return PointerWalkGate.backgroundStep(syncing: syncing, allowLivePoll: allowLivePoll,
                                              startedLiveRead: startedLiveRead, inSleepWindow: window, clockQuiet: floor)
    }

    /// The ring's automatic live read on app open.
    func openLiveReadHeld(inSleepWindow: Bool) -> Bool {
        let floor = clockQuiet
        note(.openLiveRead, inSleepWindow: inSleepWindow, clockQuiet: floor)
        return PointerWalkGate.openLiveReadHeld(inSleepWindow: inSleepWindow, clockQuiet: floor)
    }

    /// Folds one asked decision into the persisted holds and records its `pointer-quiet:` line, if any.
    private func note(_ emitter: PointerWalkGate.Emitter, inSleepWindow: Bool, clockQuiet floor: Bool) {
        let t = now
        let before = loadHolds()
        var after = before
        if let line = after.record(emitter, inSleepWindow: inSleepWindow, clockQuiet: floor,
                                   lieIn: OvernightQuiet.isLieIn(t, calendar: calendar)) {
            recordPointerQuietLine(line, at: t)
        }
        saveHolds(after, ifChangedFrom: before)
    }

    private func recordPointerQuietLine(_ line: String, at t: Date) {
        observability.recordMetricEvent(source: Self.pointerQuietSource, detail: line, at: t)
        ringLog.notice("pointer-quiet: \(line, privacy: .public)")
    }

    private func saveHolds(_ after: PointerQuietHolds, ifChangedFrom before: PointerQuietHolds) {
        if after != before, let data = try? JSONEncoder().encode(after) { defaults.set(data, forKey: Self.holdsKey) }
    }

    /// Requests the floor's running hold of `emitter` has held (0 when none).
    func heldCount(_ emitter: PointerWalkGate.Emitter) -> Int { loadHolds().heldCount(emitter) }

    /// Requests the floor's running hold of history drains has held (0 when none).
    var heldDrainCount: Int { loadHolds().heldDrainCount }

    /// Folds one gate decision on a non-manual history drain into the persisted holds (113d-2), so a
    /// held drain is one `pointer-quiet:` line per transition plus a count, not one per wake. Called by
    /// `RingSession.syncHistory(request:)` with the values its gate read.
    func noteDrain(_ request: HistoryDrainCadence.Request, inSleepWindow: Bool, clockQuiet floor: Bool) {
        guard request != .manual else { return }
        let t = now
        let before = loadHolds()
        var after = before
        if let line = after.recordDrain(inSleepWindow: request.answersToSessionWindow && inSleepWindow, clockQuiet: floor,
                                        lieIn: OvernightQuiet.isLieIn(t, calendar: calendar)) {
            recordPointerQuietLine(line, at: t)
        }
        saveHolds(after, ifChangedFrom: before)
    }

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
        stampLieInRelease(at: t) { $0.lieInWalkAt = t }
        return true
    }

    /// The morning open (#454, decision 113a): the app's scene became `.active` with a ring as the
    /// active device. Stamped once per morning, and only in the lie-in (07:00-11:00), so an open
    /// before 07:00 stamps and releases nothing, and a flap stamps nothing a real open didn't.
    /// Returns whether this open stamped.
    @discardableResult
    func noteMorningOpen() -> Bool {
        let t = now
        guard OvernightQuiet.stampsMorningOpen(now: t, openAt: morningOpenAt, calendar: calendar) else { return false }
        stampLieInRelease(at: t) { $0.morningOpenAt = t }
        return true
    }

    /// Applies a walk or open stamp and records `lie-in released by=…` (113d-1) when it is the one that
    /// ended this morning's lie-in hold.
    private func stampLieInRelease(at t: Date, _ stamp: (RingPointerQuiet) -> Void) {
        let cal = calendar
        let wasReleased = OvernightQuiet.lieInRelease(walkAt: lieInWalkAt, openAt: morningOpenAt, now: t, calendar: cal) != nil
        stamp(self)
        guard !wasReleased,
              let by = OvernightQuiet.lieInRelease(walkAt: lieInWalkAt, openAt: morningOpenAt, now: t, calendar: cal) else { return }
        recordPointerQuietLine(OvernightQuiet.lieInReleaseLine(by), at: t)
    }
}
