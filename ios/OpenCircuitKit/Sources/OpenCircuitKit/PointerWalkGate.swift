// The overnight clock floor for every AUTOMATIC ring request that walks the history pointer (#292,
// decision 102).
//
// WHY. The ring keeps ONE resume pointer for history it hasn't handed off (PROTOCOL.md §3), and a
// bare `07 00 00` fetch or a live-mode enter (which opens a sync and fetches) can move it. PR #290
// put `OvernightQuiet`'s clock floor on automatic history DRAINS only; every other automatic
// emitter still asked `isInSleepWindow` alone, and that can read "awake" mid-sleep (a nil window,
// a learner poisoned by a mis-staged night, a pre-dawn walk latch). A tester log on build 109 shows
// bare `07 00 00` writes attempted at background wakes through the early morning, inside the
// floor, while the drains were held.
//
// The rule (102a): `pointerQuiet = isInSleepWindow || OvernightQuiet.suppressAutomaticHistoryOpen`.
// An automatic emitter (not started by a tap on a control whose purpose is that measurement or
// sync) is held while it is true. Like the drain floor, it only ever ADDS quiet: from 11:00, or
// after this morning's walk, every emitter behaves exactly as before.

import Foundation

public enum PointerWalkGate {

    /// The automatic emitters decision 102a names. The raw value is the breadcrumb's name for it.
    public enum Emitter: String, CaseIterable, Codable, Sendable {
        /// The idle keepalive's `0x07`-vs-`0xD0` choice: `0xD0` (no pointer walk) while held.
        case keepalive = "keepalive"
        /// The queued device-status refresh (`0x07` fetches): defers, and stays queued, while held.
        case deviceStatusRefresh = "status-refresh"
        /// The periodic auto-measure's live enter: not idle for it while held.
        case autoMeasure = "auto-measure"
        /// The background capture's quick live read after its drain: skipped while held.
        case backgroundLiveRead = "background-live-read"
        /// The automatic live heart-rate read when the app opens: does not start while held.
        case openLiveRead = "open-live-read"
    }

    /// Whether an automatic emitter must hold now (102a). `clockQuiet` is
    /// `OvernightQuiet.suppressAutomaticHistoryOpen` for now.
    public static func holds(inSleepWindow: Bool, clockQuiet: Bool) -> Bool {
        inSleepWindow || clockQuiet
    }

    /// The floor held what the window alone would have let through: the case 102d's `pointer-quiet:`
    /// breadcrumb reports.
    public static func heldByFloorOnly(inSleepWindow: Bool, clockQuiet: Bool) -> Bool {
        !inSleepWindow && clockQuiet
    }

    /// The idle keepalive's write: `0xD0` statusQuery keeps the link warm without walking the pointer
    /// while held; otherwise the `07 00 00` fetch that elicits a fresh `0x10`/`0x87` descriptor.
    public static func keepaliveCommand(held: Bool) -> [UInt8] {
        held ? Command.statusQuery : Command.fetch
    }

    // MARK: - Each emitter's whole decision (102i-3)
    //
    // The app sites pass their raw state in and act on the answer, so the decision is the tested code,
    // not text at the site. `inSleepWindow` is `RingSession.isInSleepWindow`, `clockQuiet` is the floor.

    /// The keepalive's write: `0xD0` while the window or the floor holds, else `07 00 00`.
    public static func keepaliveCommand(inSleepWindow: Bool, clockQuiet: Bool) -> [UInt8] {
        keepaliveCommand(held: holds(inSleepWindow: inSleepWindow, clockQuiet: clockQuiet))
    }

    /// What the link is doing, as each site reads it. `syncing` is whichever sync flag the site has
    /// always used (`syncing` for the status refresh, `syncTask != nil` for auto-measure).
    public struct LinkState: Equatable, Sendable {
        public var ready: Bool
        public var syncing: Bool
        public var monitoring: Bool
        public var livePreparing: Bool
        public var workoutHolding: Bool
        public var calibrationCapturing: Bool

        public init(ready: Bool, syncing: Bool, monitoring: Bool, livePreparing: Bool,
                    workoutHolding: Bool, calibrationCapturing: Bool) {
            self.ready = ready
            self.syncing = syncing
            self.monitoring = monitoring
            self.livePreparing = livePreparing
            self.workoutHolding = workoutHolding
            self.calibrationCapturing = calibrationCapturing
        }

        /// Something else owns the link right now.
        public var busy: Bool { syncing || monitoring || livePreparing || workoutHolding || calibrationCapturing }
        /// Up, and nothing else is using it.
        public var idle: Bool { ready && !busy }
    }

    /// `maybeRequestDeviceStatusRefresh`'s choice once a refresh is pending and none is running.
    public enum StatusRefreshAction: Equatable, Sendable {
        /// Write the `07 00 00` fetches.
        case request
        /// Link not up: wait, request stays queued.
        case waitNotReady
        /// Link busy: wait, request stays queued.
        case deferBusy
        /// The window or the floor holds it: wait, request stays queued.
        case deferHeld

        /// Whether the gate was asked (the busy and not-ready cases never reach it).
        public var askedGate: Bool { self == .request || self == .deferHeld }
    }

    public static func statusRefresh(link: LinkState, inSleepWindow: Bool, clockQuiet: Bool) -> StatusRefreshAction {
        guard link.ready else { return .waitNotReady }
        guard !link.busy else { return .deferBusy }
        return holds(inSleepWindow: inSleepWindow, clockQuiet: clockQuiet) ? .deferHeld : .request
    }

    /// `idleForAutoMeasure`: the link is idle and nothing holds the live enter.
    public static func autoMeasureMayStart(link: LinkState, inSleepWindow: Bool, clockQuiet: Bool) -> Bool {
        link.idle && !holds(inSleepWindow: inSleepWindow, clockQuiet: clockQuiet)
    }

    /// `RingScanner.captureForBackground`'s step once its drain has been kicked.
    public enum BackgroundStep: Equatable, Sendable {
        /// The drain is still running, or the live read already started: keep polling.
        case wait
        /// A short (app-refresh) window: the drain finished, exit so the caller can flush.
        case exitDrained
        /// Held by the window or the floor: the live read is skipped, nothing more will arrive; exit.
        case exitQuiet
        /// Start the quick live read.
        case startLiveRead

        /// Whether the gate was asked.
        public var askedGate: Bool { self == .exitQuiet || self == .startLiveRead }
    }

    public static func backgroundStep(syncing: Bool, allowLivePoll: Bool, startedLiveRead: Bool,
                                      inSleepWindow: Bool, clockQuiet: Bool) -> BackgroundStep {
        guard !syncing else { return .wait }
        guard allowLivePoll else { return .exitDrained }
        guard !startedLiveRead else { return .wait }
        return holds(inSleepWindow: inSleepWindow, clockQuiet: clockQuiet) ? .exitQuiet : .startLiveRead
    }

    /// The ring's automatic live read on app open: held by the window or the floor.
    public static func openLiveReadHeld(inSleepWindow: Bool, clockQuiet: Bool) -> Bool {
        holds(inSleepWindow: inSleepWindow, clockQuiet: clockQuiet)
    }
}

/// The `pointer-quiet:` breadcrumb's state (102d): which emitter kinds the floor is holding now, and
/// how many requests each hold has held. One line when a hold starts and one when it ends (with the
/// count), never one per keepalive tick. Codable so a hold that outlives a session (every background
/// reconnect is a new one) is not logged again.
public struct PointerQuietHolds: Codable, Equatable, Sendable {
    /// Emitter raw value → requests held since its hold started. Absent = not held by the floor.
    private var counts: [String: Int] = [:]

    public init() {}

    /// Requests held in `emitter`'s running hold (0 when none is running).
    public func heldCount(_ emitter: PointerWalkGate.Emitter) -> Int { counts[emitter.rawValue] ?? 0 }

    /// The held history drain's kind (#454, decision 113d-2). The drain is decision 60's own gate, not
    /// one of 102a's emitters, so it is kept as its own kind here rather than a `PointerWalkGate.Emitter`.
    public static let drainKind = "drain"

    /// Requests held in the drain's running hold (0 when none is running).
    public var heldDrainCount: Int { counts[Self.drainKind] ?? 0 }

    /// Notes one decision for `emitter` and returns the breadcrumb line to record, if any.
    /// - Parameter lieIn: `OvernightQuiet.isLieIn(now)`, naming which part of the floor held it.
    public mutating func record(_ emitter: PointerWalkGate.Emitter, inSleepWindow: Bool, clockQuiet: Bool,
                                lieIn: Bool) -> String? {
        let key = emitter.rawValue
        if PointerWalkGate.heldByFloorOnly(inSleepWindow: inSleepWindow, clockQuiet: clockQuiet) {
            let previous = counts[key]
            counts[key] = (previous ?? 0) + 1
            guard previous == nil else { return nil }
            return "hold \(key) floor=\(lieIn ? "lie-in" : "overnight")"
        }
        guard let held = counts.removeValue(forKey: key) else { return nil }
        return "end \(key) held=\(held) by=\(inSleepWindow ? "window" : "release")"
    }

    /// Notes one gate decision on a history drain (`RingSession.syncHistory(request:)`) and returns the
    /// breadcrumb line to record, if any. Unlike an emitter's hold, a drain hold is ONE hold while any
    /// held request keeps arriving, whichever gate held it (113j-3): background wakes (`.automatic`,
    /// held by the window or the floor) interleave with Sleep Focus and app-open requests (held by the
    /// floor only), and a window-vs-floor change mid-hold is not an end. The start line names the gate
    /// that held the first request; the hold ends, with its count, at the first drain that runs. A
    /// manual sync is never held and neither starts nor ends it.
    public mutating func recordDrain(_ request: HistoryDrainCadence.Request, inSleepWindow: Bool, clockQuiet: Bool,
                                     lieIn: Bool) -> String? {
        guard request != .manual else { return nil }
        let key = Self.drainKind
        let held = !HistoryDrainCadence.shouldDrain(request, inSleepWindow: inSleepWindow, clockQuiet: clockQuiet, isDue: true)
        if held {
            let previous = counts[key]
            counts[key] = (previous ?? 0) + 1
            guard previous == nil else { return nil }
            let gate = clockQuiet ? "floor=\(lieIn ? "lie-in" : "overnight")" : "window"
            return "hold \(key) \(gate)"   // i18n: machine (pointer-quiet breadcrumb)
        }
        guard let count = counts.removeValue(forKey: key) else { return nil }
        return "end \(key) held=\(count) by=release"
    }
}
