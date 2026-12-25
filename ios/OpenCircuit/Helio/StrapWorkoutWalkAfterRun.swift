// Decision 125 (#226): the strap's workout records are read in the background too.
//
// Every background wake runs through `HelioBackgroundSyncService.run`, which owns the session's history
// sync, and decision 91g (2a) keeps the workout walk out of an owned sync: there it would come before the
// run's Apple Health flush, and a long walk could outlast the task and cost the night. That reason stands.
// What changes is the accepted cost: a run that ended `.synced` now walks AFTER its flush has returned, on
// the same live session, inside the run's own time. These are the pure rules that walk follows. Each
// takes its clock as an argument.

import Foundation
import OpenCircuitKit
import UserNotifications
import ZeppKit

// MARK: - 125b: the walk's budget

/// When the walk after a background run's flush may start, and when it must stop.
enum StrapWorkoutWalkBudget {
    /// The walk starts only with at least this long left before its deadline.
    ///
    /// Basis, measured against the simulated strap's round structure (`StrapBackgroundWalkTests`
    /// pins the sequence): reading ONE record and learning there is no next one takes 8 phone writes,
    /// each answered by the strap before the next can go: `01 05`, `02`, `03 09` (the summary round),
    /// `01 06`, `02`, `03 09` (the detail round), then `01 05` for the next pass, answered zero-length,
    /// and its `03 09`. At an allowance of about half a second per exchange on a background link that
    /// is 4 s; 5 s leaves a little room for a record's heart-rate track, which arrives as many data
    /// packets inside the second `02`. Starting with less would most likely end in a stopped round and
    /// nothing new.
    ///
    /// NOT MEASURED ON A REAL STRAP: how long the Helio takes per exchange, per data packet, or to open
    /// a workout round is unknown. If real walks are routinely cut at the deadline, this is the number
    /// to revisit, with a timed capture.
    static let minimumToStart: TimeInterval = 5

    /// The walk's deadline, measured from the run's start (125b, 125k). The run's flush reserve is spent
    /// by then. A BGTask kind's run (app refresh, processing, Sleep Focus: `keepsAfterRunReserve`) stops
    /// `HelioWakePolicy.afterRunReserve` before its `timeout`, so the alert passes that follow it still get
    /// that time. A catch-up's deadline is its `timeout`: `HelioWakePolicy.catchUpTimeout` already takes
    /// the reserve off the assertion's remaining time, except below 14 s, where the timeout's 10 s floor
    /// (`HelioWakePolicy.minimumCatchUp`) eats into it; such a run rarely gets as far as a walk.
    static func deadline(runStart: Date, timeout: TimeInterval, keepsAfterRunReserve: Bool) -> Date {
        let reserve = keepsAfterRunReserve ? HelioWakePolicy.afterRunReserve : 0
        return runStart.addingTimeInterval(max(0, timeout - reserve))
    }

    static func mayStart(now: Date, deadline: Date) -> Bool {
        deadline.timeIntervalSince(now) >= minimumToStart
    }

    /// The walk is stopped `HelioSession.walkStopReplyWait` before its deadline, so the stop's wait for
    /// the strap's owed reply ends inside it (125i).
    static func mustStop(now: Date, deadline: Date) -> Bool {
        now >= deadline.addingTimeInterval(-HelioSession.walkStopReplyWait)
    }
}

/// What the walk after a background run's flush did, for the run's caller and the tests. The run log
/// row is written before it starts and never mentions it (125a: one row per run).
enum HelioBackgroundWalk: Equatable {
    /// Less than `StrapWorkoutWalkBudget.minimumToStart` was left after the flush.
    case noTime
    /// Not started: the session wasn't idle and ready, a workout or live stream held the link, the
    /// task had already ended, or the strap doesn't own the present (nothing to walk).
    case notStarted
    /// The walk ran to an end of its own.
    case finished(ZeppWorkoutWalk.End)
    /// The deadline, the task's end or a workout stopped it (`ZeppWorkoutWalk.stop()`): an open round
    /// gets `03 09`, the records already judged stay, the cursor stops before the open record.
    case stopped
    /// It ended without finishing: the link dropped, or something on the link (a sync asked for, live
    /// heart rate, find) took it over.
    case cut
}

// MARK: - 125d: the owed walk

/// "This strap's workout walk is owed": a completed strap sync whose walk didn't finish. Persisted per
/// strap timeline, so a kill at any point leaves it set. Written when a sync's history fetch finishes,
/// BEFORE any walk starts, and cleared only by a walk that finished (`clears(after:)`) or by a sync
/// that finds nothing to walk.
///
/// SyncStateReset (decision 119b): KEPT. It is a debt, like the strap's owed `04 00`
/// (`strapWorkout.orphanStopOwed.v1`), not a timing belief: clearing it would make the app forget a walk
/// it owes, and a reset must never make the app do less.
struct StrapWorkoutWalkOwed {
    nonisolated static let key = "strapWorkouts.walkOwed.v1"

    private struct Entry: Codable, Equatable {
        var owedSince: Date?
        var lastLift: Date?
    }

    let defaults: UserDefaults
    init(_ defaults: UserDefaults = .standard) { self.defaults = defaults }

    func isOwed(_ timeline: SyncDeviceID) -> Bool { entries[timeline.rawValue]?.owedSince != nil }

    /// When an owed walk last lifted the activation sync's throttle (`StrapWalkOwedThrottle`).
    func lastLift(_ timeline: SyncDeviceID) -> Date? { entries[timeline.rawValue]?.lastLift }

    func mark(_ timeline: SyncDeviceID, now: Date) {
        update(timeline) { if $0.owedSince == nil { $0.owedSince = now } }
    }

    func clear(_ timeline: SyncDeviceID) {
        update(timeline) { $0.owedSince = nil }
    }

    func recordLift(_ timeline: SyncDeviceID, now: Date) {
        update(timeline) { $0.lastLift = now }
    }

    /// Decision 125m: a forgotten strap's timeline is retired; its entry goes with it.
    func retire(_ timeline: SyncDeviceID) {
        var all = entries
        guard all.removeValue(forKey: timeline.rawValue) != nil else { return }
        save(all)
    }

    /// Whether a walk that ended this way leaves nothing owed. A walk stopped part-way, or one that hit
    /// its 40-record cap, still owes the rest.
    static func clears(after end: ZeppWorkoutWalk.End) -> Bool {
        switch end {
        case .noMoreRecords, .reachedNow, .refused, .storeFailed: return true
        case .cap, .stopped: return false
        }
    }

    private var entries: [String: Entry] {
        defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
    }

    private func update(_ timeline: SyncDeviceID, _ body: (inout Entry) -> Void) {
        var all = entries
        var entry = all[timeline.rawValue] ?? Entry()
        body(&entry)
        all[timeline.rawValue] = entry == Entry() ? nil : entry
        save(all)
    }

    private func save(_ all: [String: Entry]) {
        if all.isEmpty {
            defaults.removeObject(forKey: Self.key)
        } else if let data = try? JSONEncoder().encode(all) {
            defaults.set(data, forKey: Self.key)
        }
    }
}

/// 125d: an owed walk lifts the activation sync's 5-minute throttle (`HelioActivationSync`), at most
/// once per `ForegroundAutoSync.interval`. Without it, opening the app right after a background sync
/// that couldn't walk was throttled too, and the records waited for a later open.
enum StrapWalkOwedThrottle {
    static func lifts(owed: Bool, lastLift: Date?, now: Date, interval: TimeInterval = ForegroundAutoSync.interval) -> Bool {
        guard owed else { return false }
        guard let lastLift, now >= lastLift else { return true }   // never, or a clock that went back
        return now.timeIntervalSince(lastLift) >= interval
    }
}

// MARK: - 125e, 125f: the announcement that couldn't be made

/// 125e: whether the inbox owes a reconcile pass: a record it keeps is due its one notification
/// (`HelioStrapWorkoutAnnouncement`: within 24 h of its end, never twice) and hasn't had it. That is
/// the state a nil Health read leaves (91h: fail-closed, nothing announced), and the state 125f leaves
/// (a background detection that may not ask for permission). Derived from the stored inbox, so it
/// survives a kill.
enum StrapAnnouncementReaskRule {
    static func isOwed(items: [StrapDetectedWorkout], announced: Set<Date>, now: Date) -> Bool {
        items.contains { HelioStrapWorkoutAnnouncement.shouldAnnounce(start: $0.start, end: $0.end, announced: announced, now: now) }
    }
}

/// 125f: what the strap's detection notification does with the app's notification permission.
enum StrapAnnouncementPermission {
    enum Action: Equatable {
        /// Allowed: post it.
        case post
        /// Not asked yet and the app is in front: ask (the ring's lazy request), then post if allowed.
        case askThenPost
        /// Declined or restricted: nothing is posted, and that is final for this record.
        case settledWithoutPosting
        /// Not asked yet and the app is not active: never ask from the background. The record stays
        /// unannounced and is asked about again (`StrapWorkoutAnnounceReask`).
        case retryLater
    }

    static func action(status: UNAuthorizationStatus, appIsActive: Bool) -> Action {
        switch status {
        case .authorized, .provisional, .ephemeral: return .post
        case .notDetermined: return appIsActive ? .askThenPost : .retryLater
        case .denied: return .settledWithoutPosting
        @unknown default: return .settledWithoutPosting
        }
    }
}
