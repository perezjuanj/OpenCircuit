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
}
