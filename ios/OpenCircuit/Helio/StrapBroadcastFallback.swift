import Foundation
import ZeppKit

// Decision 121 (#486): live heart rate falls back to Heart Rate Broadcast (HEALTH `83`, §5.5, §18.9)
// when the strap sends nothing. Field exports from hw 0.132.24.2 / fw 3.27.0.1 read `frames=0
// dropped=0, start reply 05 00, notify=confirmed` after 30 s, while hw 0.132.27.2 streams on the same
// firmware; people report that turning Heart Rate Broadcast on makes the stream work (🟡, user reports
// only, ZEPP_PROTOCOL.md §7.1). The rules below are pure and clock-injected; `HelioSession` drives
// them (`HelioSession+HeartRateBroadcast.swift`) through the EXISTING `ZeppSettingsEditor` sequence
// (fresh read, write one entry, re-read). No new opcode, no new GATT write.
//
// The one invariant every rule protects (121b): a strap whose stream sends a valid frame before the
// trigger never sees anything new — no read, no write, no extra start.

/// One stream's fallback (a Measure's or a workout's), from its start to its end.
struct StrapBroadcastFallback: Equatable {
    /// `broadcastFallbackAfter` (121a): a stream with zero valid frames this long after its start.
    static let triggerAfter: TimeInterval = 8
    /// 121d: valid frames within this long after the fallback make the strap "needs broadcast".
    static let framesWithin: TimeInterval = 10

    /// The fallback's outcome in one word, for the diagnostics line (121h). Machine text.
    enum Outcome: String, Equatable {
        /// A valid frame arrived before the trigger: nothing was sent.
        case notNeeded = "not needed"
        /// The strap didn't report HEALTH `83` on this connection (or its group couldn't be read).
        case notReported = "not reported"
        /// `83` reads off but the HEALTH group's version isn't one the spec describes (§17.3).
        case readOnly = "read-only"
        /// `83` already reads on: nothing was written.
        case alreadyOn = "already on"
        /// The write gate (`settingsWriteBlockedNow`) or the editor kept the attempt from running.
        case blocked
        /// The strap didn't take the write (the re-read shows off), or the fresh read refused it.
        case refused
        /// The setting is on after our write and valid frames came.
        case onFrames = "on, frames"
        /// The setting is on (or wasn't shown off) after our write and the stream stayed silent.
        case onSilent = "on, silent"
        /// A strap remembered as needing broadcast had it turned on at the stream's start (121d).
        case remembered
    }

    enum Stage: Equatable {
        /// Before the trigger, or after it while the gate or the editor isn't free.
        case waiting
        /// The read → write → re-read sequence is under way.
        case attempting
        /// Our write left and the re-read didn't show off; the start went out again at `since`.
        case on(since: Date)
        /// Nothing more is done for this stream.
        case finished
    }

    let startedAt: Date
    /// The strap and firmware were remembered as needing broadcast: the attempt starts at once.
    let remembered: Bool
    private(set) var stage: Stage = .waiting
    /// Provisional until the stage is `.finished` (e.g. `.blocked` while waiting, `.onSilent` while on).
    private(set) var outcome: Outcome?
    private(set) var validFrames = 0
    /// When our ON write left (the marker was written before it); nil while none did.
    private(set) var wroteAt: Date?
    /// The first valid frame after our write left, while the sequence was still running.
    private(set) var firstFrameAfterWriteAt: Date?
    /// When the re-read confirmed the setting on (121e's one Measure cutoff restart); nil otherwise.
    private(set) var confirmedOnAt: Date?

    init(startedAt: Date, remembered: Bool) {
        self.startedAt = startedAt
        self.remembered = remembered
    }

    var triggerAt: Date { remembered ? startedAt : startedAt.addingTimeInterval(Self.triggerAfter) }

    /// The re-read confirmed the setting on for this stream (121g's quiet line).
    var isOn: Bool { confirmedOnAt != nil }

    /// Whether our ON write may still leave now (the pre-read's reply would release it): only while the
    /// stream runs and nothing valid has arrived. A stream that ends, or starts reading, during the
    /// fresh read gets no write.
    func mayWrite(streamRunning: Bool) -> Bool { streamRunning && stage == .attempting && validFrames == 0 }

    /// 121a/121f: whether the attempt starts now. `eligible`: the stream this session started still
    /// runs, authenticated, its notify enable not failed. `gateOpen`: a write may leave now and the
    /// settings can be read. `editorIdle`: no config exchange in flight (a person's goes first).
    mutating func shouldStart(now: Date, eligible: Bool, gateOpen: Bool, editorIdle: Bool) -> Bool {
        guard stage == .waiting, validFrames == 0, now >= triggerAt, eligible else { return false }
        guard gateOpen, editorIdle else {
            outcome = .blocked   // provisional: tried once the gate opens during the stream
            return false
        }
        stage = .attempting
        outcome = nil
        return true
    }

    /// A valid frame of this stream. true when "needs broadcast" should be remembered (121d): frames
    /// were absent before the fallback and valid ones came within 10 s after it.
    mutating func noteValidFrame(now: Date) -> Bool {
        validFrames += 1
        switch stage {
        case .waiting:
            // Before the trigger (121b), or while it waited for the gate: the strap streams after all.
            stage = .finished
            if outcome == nil { outcome = .notNeeded }
            return false
        case .attempting:
            if wroteAt != nil, firstFrameAfterWriteAt == nil { firstFrameAfterWriteAt = now }
            return false
        case .on(let since):
            stage = .finished
            outcome = remembered ? .remembered : .onFrames
            return !remembered && now.timeIntervalSince(since) <= Self.framesWithin
        case .finished:
            return false
        }
    }

    /// The attempt's read of HEALTH `83`. true when the ON write should go out.
    mutating func settingRead(_ value: ZeppConfigValue?, availability: ZeppSettingsSnapshot.Availability) -> Bool {
        guard stage == .attempting else { return false }
        guard validFrames == 0 else {
            finish(.notNeeded)
            return false
        }
        switch value {
        case .bool(true)?:
            finish(.alreadyOn)
            return false
        case .bool(false)?:
            guard availability == .available else {
                finish(.readOnly)
                return false
            }
            return true
        default:
            finish(.notReported)
            return false
        }
    }

    /// Our ON write left the phone (the marker was persisted just before).
    mutating func writeLeft(now: Date) {
        guard stage == .attempting, wroteAt == nil else { return }
        wroteAt = now
    }

    /// The sequence ended after our write left, and the re-read didn't show off. `confirmed`: the
    /// re-read showed on (false: it never answered, or no longer reports the setting). Returns
    /// whether to remember the strap; the caller sends the start once more either way.
    mutating func turnedOn(confirmed: Bool, now: Date) -> Bool {
        guard stage == .attempting, let wroteAt else { return false }
        if confirmed { confirmedOnAt = now }
        if let first = firstFrameAfterWriteAt {
            stage = .finished
            outcome = remembered ? .remembered : .onFrames
            return !remembered && first.timeIntervalSince(wroteAt) <= Self.framesWithin
        }
        stage = .on(since: now)
        outcome = remembered ? .remembered : .onSilent
        return false
    }

    /// 121k: the person changed the switch themselves: nothing more is done for this stream (the
    /// outcome so far is kept for the diagnostics line).
    mutating func personTookOver() {
        stage = .finished
    }

    /// The attempt ended without turning the setting on.
    mutating func finish(_ outcome: Outcome) {
        stage = .finished
        self.outcome = outcome
    }

    /// 121e: where a Measure's 30 s no-reading cutoff counts from — its start, or once, the moment
    /// the re-read confirmed the setting on.
    func measureCutoffBase(measureStart: Date) -> Date { confirmedOnAt ?? measureStart }

    /// 121d: a remembered strap whose stream is silent anyway falls to the no-reading result and is
    /// forgotten.
    var forgetsMemoryOnNoReading: Bool { remembered && validFrames == 0 }
}

/// 121c's restore as pure decisions: the app turns the setting off again only if this app turned it
/// on (the persisted marker), never while a stream runs, never past the write gate, and at most one
/// unsuccessful try per connection. A person's OFF that never reached the strap leaves the marker, so
/// the restore carries it out (121k); their ON clears it at the tap.
enum StrapBroadcastRestore {
    enum Step: Equatable {
        /// The setting reads off: the marker clears (their choice, or ours undone). Nothing is written.
        case clearMarker
        /// The setting reads on and may be written: write it off.
        case writeOff
        /// Not reported, read-only, or unknown: nothing is written and the marker stays.
        case keep
    }

    static func mayStart(owed: Bool, streamRunning: Bool, gateOpen: Bool, editorIdle: Bool,
                         triedThisConnection: Bool) -> Bool {
        owed && !streamRunning && gateOpen && editorIdle && !triedThisConnection
    }

    /// A read of HEALTH `83` while a restore is owed.
    static func afterRead(_ value: ZeppConfigValue?, availability: ZeppSettingsSnapshot.Availability) -> Step {
        switch value {
        case .bool(false)?: return .clearMarker
        case .bool(true)?: return availability == .available ? .writeOff : .keep
        default: return .keep
        }
    }

    /// The re-read after our OFF write (or the fresh read that found it already changed).
    static func afterWrite(readBack: ZeppConfigValue?) -> Step {
        readBack == .bool(false) ? .clearMarker : .keep
    }

    /// 121k: whether an output the app did NOT drive just READ HEALTH `83` from the strap as off (a
    /// person's group read, their own change's pre-read or re-read, the editor's re-read of a group
    /// whose version changed). `serving` is the change the editor was running when the reply came. A
    /// change of another HEALTH setting reads only that setting's family, so its read says nothing
    /// about `83`, and the snapshot's `83` there is an older read: never taken as fresh.
    static func readsOff(_ events: [ZeppSettingsEditor.Event], serving: ZeppSettingsEditor.Change?,
                         snapshot: ZeppSettingsSnapshot) -> Bool {
        events.contains { event in
            switch event {
            case .writeChecked(let check) where check.change.setting == .heartRateBroadcast:
                return check.readBack == .bool(false)
            case .changedOnStrap(let change, let current) where change.setting == .heartRateBroadcast:
                return current == .bool(false)
            case .read(let group) where group == ZeppConfig.healthGroup
                && (serving == nil || serving?.setting == .heartRateBroadcast):
                return snapshot.value(.heartRateBroadcast) == .bool(false)
            default:
                return false
            }
        }
    }
}

/// 121c: "this app turned Heart Rate Broadcast on, and owes turning it off", per strap identity.
/// Written BEFORE the ON write leaves. Cleared only when a read or re-read shows off (the app's own, or
/// a person's: their own OFF clears it only once the strap shows off, 121k), or when the person turns
/// the switch ON themselves (from then on it is theirs). Survives a kill at every point (UserDefaults).
struct StrapBroadcastRestoreMarker {
    nonisolated static let key = "helio.broadcastRestoreOwed.v1"
    let defaults: UserDefaults
    init(_ defaults: UserDefaults = .standard) { self.defaults = defaults }

    private var owed: [String: Double] {
        defaults.dictionary(forKey: Self.key) as? [String: Double] ?? [:]
    }

    func isOwed(strap identity: String) -> Bool { owed[identity] != nil }

    func set(strap identity: String, at date: Date) {
        var all = owed
        all[identity] = date.timeIntervalSince1970
        defaults.set(all, forKey: Self.key)
    }

    func clear(strap identity: String) {
        var all = owed
        guard all.removeValue(forKey: identity) != nil else { return }
        if all.isEmpty { defaults.removeObject(forKey: Self.key) } else { defaults.set(all, forKey: Self.key) }
    }
}

/// 121d: straps (identity plus firmware version) whose stream needed Heart Rate Broadcast. A changed
/// firmware version forgets it; so does a remembered strap whose stream is silent anyway.
struct StrapBroadcastMemory {
    nonisolated static let key = "helio.broadcastNeeded.v1"
    let defaults: UserDefaults
    init(_ defaults: UserDefaults = .standard) { self.defaults = defaults }

    private var all: [String: String] {
        defaults.dictionary(forKey: Self.key) as? [String: String] ?? [:]
    }

    /// Remembered for this firmware. A different firmware version forgets the entry. An unknown
    /// firmware (not read on this connection) is never a match and forgets nothing.
    func needsBroadcast(strap identity: String, firmware: String?) -> Bool {
        guard let firmware, let saved = all[identity] else { return false }
        if saved == firmware { return true }
        forget(strap: identity)
        return false
    }

    func remember(strap identity: String, firmware: String?) {
        guard let firmware else { return }
        var entries = all
        entries[identity] = firmware
        defaults.set(entries, forKey: Self.key)
    }

    func forget(strap identity: String) {
        var entries = all
        guard entries.removeValue(forKey: identity) != nil else { return }
        if entries.isEmpty { defaults.removeObject(forKey: Self.key) } else { defaults.set(entries, forKey: Self.key) }
    }
}
