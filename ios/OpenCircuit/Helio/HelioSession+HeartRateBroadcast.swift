import Foundation
import ZeppKit

// Decision 121 (#486): the Heart Rate Broadcast fallback, driven by the session. The rules are pure
// (`StrapBroadcastFallback`, `StrapBroadcastRestore`); this file only moves them onto the session's
// ONE settings editor, through the existing §17.8 sequence (`ZeppSettingsEditor.read` / `.change`:
// fresh read, one entry, re-read). The editor's state machine is unchanged: an exchange the app runs
// for itself is told apart from a person's by `broadcast.exchange`, which only this file sets, and
// which only exists while the editor (single-flight) is busy with it.
//
// Gates (121f): every exchange starts only with the write gate open (`settingsWriteBlockedNow`: in
// front, not syncing, link ready) and the editor idle (a person's own change or read goes first and
// is never interrupted). A sync starting mid-exchange wins exactly as for a person's change: the
// pre-read's reply is refused and nothing is written.

/// The session's fallback and restore state (one per connection, like the session).
struct HelioBroadcastState {
    /// Which of the app's own exchanges the editor is running; nil when it runs none of ours.
    enum Exchange: Equatable { case fallbackRead, fallbackChange, restoreRead, restoreChange }

    /// The running stream's fallback; nil when no stream this session started is running.
    var fallback: StrapBroadcastFallback?
    var exchange: Exchange?
    /// A change decided but not yet issued (the editor was busy or the gate closed): issued from the
    /// tick when both are free. Only `.fallbackChange` or `.restoreChange`.
    var pendingChange: Exchange?
    /// A restore on this connection ended without clearing the marker (not reported, read-only, the
    /// strap kept it on, no answer): no second try until the next connection.
    var restoreTriedThisConnection = false
    /// A person's read that arrived while one of ours ran: run once ours ends (theirs goes first).
    var personReadOwed: [UInt8] = []
    /// The running stream's fallback line was emitted (at most once per stream).
    var lineSent = false
    var marker = StrapBroadcastRestoreMarker()
    var memory = StrapBroadcastMemory()
}

extension HelioSession {

    // MARK: Gates

    /// §17.8 step 1 for the app's own exchange: settings readable and a write may leave now.
    private var broadcastGateOpen: Bool { canReadStrapSettings && settingsWriteBlockedNow == nil }
    private var broadcastEditorIdle: Bool { settingsEditor?.isBusy == false }

    /// The change a PERSON started and the editor is running, for the settings screen's "Saving to the
    /// strap…" (121f: the app's own write is never shown as theirs).
    var personSettingsChangeInFlight: ZeppSettingsEditor.Change? {
        broadcast.exchange == nil ? settingsEditor?.changeInFlight : nil
    }

    /// Whether a pre-read's reply may release its write now, as far as the app's own exchange goes:
    /// our ON write only while its stream runs with nothing valid, our OFF write only with no stream.
    var broadcastMayReleaseWrite: Bool {
        switch broadcast.exchange {
        case .fallbackChange?: return broadcast.fallback?.mayWrite(streamRunning: liveHeartRateRunning) == true
        case .restoreChange?: return !liveHeartRateRunning
        case .fallbackRead?, .restoreRead?, nil: return true
        }
    }

    // MARK: Stream hooks (called by HelioSession)

    /// A stream this session started (a Measure, or a workout that didn't take one over).
    func broadcastStreamStarted(now: Date) {
        let remembered = broadcast.memory.needsBroadcast(strap: identityID, firmware: firmwareVersion)
        broadcast.fallback = StrapBroadcastFallback(startedAt: now, remembered: remembered)
        broadcast.lineSent = false
        heartRateBroadcastFallbackOn = false
        if remembered { broadcastTick(now: now) }   // 121d: on at the start, not after 8 s
    }

    /// A valid frame of the running stream (a Measure's or a workout's, never Tier 0's).
    func broadcastNoteValidFrame(now: Date) {
        guard var fallback = broadcast.fallback else { return }
        let remember = fallback.noteValidFrame(now: now)
        broadcast.fallback = fallback
        if remember { broadcast.memory.remember(strap: identityID, firmware: firmwareVersion) }
    }

    /// The running stream ended (a stop, a cutoff, backgrounding). Restores at once when it may.
    func broadcastStreamEnded(now: Date, owner: LiveHeartRateOwner?) {
        emitFallbackLineIfDue(owner: owner)
        broadcast.fallback = nil
        if broadcast.pendingChange == .fallbackChange { broadcast.pendingChange = nil }
        heartRateBroadcastFallbackOn = false
        broadcastTick(now: now)
    }

    /// The link dropped: nothing can be written on it. The marker (if any) waits for the next connection.
    func broadcastLinkLost(owner: LiveHeartRateOwner?) {
        emitFallbackLineIfDue(owner: owner)
        broadcast.fallback = nil
        broadcast.exchange = nil
        broadcast.pendingChange = nil
        heartRateBroadcastFallbackOn = false
    }

    /// The no-reading report's fallback fields (121h), and 121d's forgetting.
    func broadcastDecorate(_ report: inout StrapLiveMeasureReport) {
        report.fallback = broadcast.fallback?.outcome?.rawValue
        if broadcast.fallback?.forgetsMemoryOnNoReading == true { broadcast.memory.forget(strap: identityID) }
    }

    /// A person changed the switch themselves in the app (121k, replacing half of 121c). Either way the
    /// fallback never turns it on again for the running stream. Their ON clears the marker at the tap:
    /// from then on the setting is theirs and the app must never turn it off. Their OFF does NOT: the
    /// marker stays until a read or re-read shows off (`broadcastObservePersonRead`), so an OFF that is
    /// refused, unverified, or lost to backgrounding, a sync, a dropped link or a killed app is still
    /// carried out by the restore at its next allowed moment.
    func broadcastPersonChanged(to value: ZeppConfigValue) {
        heartRateBroadcastFallbackOn = false   // it is the person's setting now, not the fallback's
        if var fallback = broadcast.fallback {
            fallback.personTookOver()
            broadcast.fallback = fallback
        }
        if broadcast.pendingChange == .fallbackChange { broadcast.pendingChange = nil }
        guard value == .bool(true), broadcast.marker.isOwed(strap: identityID) else { return }
        broadcast.marker.clear(strap: identityID)
        onEvent(.heartRateBroadcastRestore("cleared, turned on in the app"))   // i18n: machine
    }

    /// 121k: an output the app didn't drive read HEALTH `83` as off: nothing is owed any more.
    func broadcastObservePersonRead(_ events: [ZeppSettingsEditor.Event], serving: ZeppSettingsEditor.Change?, now: Date) {
        guard let snapshot = settingsEditor?.snapshot,
              StrapBroadcastRestore.readsOff(events, serving: serving, snapshot: snapshot),
              broadcast.marker.isOwed(strap: identityID) else { return }
        restoreStep(.clearMarker, how: "read off", now: now)
    }

    /// A person's settings read while one of ours runs: deferred, not refused, until ours ends.
    func broadcastDefersPersonRead(_ groups: [UInt8]) -> Bool {
        guard broadcast.exchange != nil else { return false }
        for group in groups where !broadcast.personReadOwed.contains(group) { broadcast.personReadOwed.append(group) }
        return true
    }

    // MARK: Time

    /// The fallback's trigger and the owed restore, re-checked on every tick (a gate is an invariant
    /// over the stream, not an entry check, 121f).
    func broadcastTick(now: Date) {
        // Cheap checks first: a stream past its trigger, or no stream at all (a restore may be owed).
        if broadcast.exchange == nil, var fallback = broadcast.fallback, fallback.stage == .waiting, now >= fallback.triggerAt {
            let eligible = liveHeartRateRunning && isAuthenticated && !heartRateNotifyFailed
            let start = fallback.shouldStart(now: now, eligible: eligible, gateOpen: broadcastGateOpen,
                                             editorIdle: broadcastEditorIdle)
            broadcast.fallback = fallback
            if start { beginFallback(now: now) }
        }
        issuePendingChange(now: now)
        guard broadcast.exchange == nil, broadcast.pendingChange == nil, !liveHeartRateRunning,
              !broadcast.restoreTriedThisConnection, broadcast.marker.isOwed(strap: identityID),
              StrapBroadcastRestore.mayStart(owed: true, streamRunning: liveHeartRateRunning, gateOpen: broadcastGateOpen,
                                             editorIdle: broadcastEditorIdle,
                                             triedThisConnection: broadcast.restoreTriedThisConnection) else { return }
        beginRestore(now: now)
    }

    // MARK: The fallback (121a)

    private func beginFallback(now: Date) {
        guard let editor = settingsEditor, editor.isOffered(group: ZeppConfig.healthGroup) else {
            finishFallback(.notReported)
            return
        }
        // "Read HEALTH `83` if it isn't known on this connection."
        if editor.hasRead(group: ZeppConfig.healthGroup) {
            decideFallback(now: now)
            return
        }
        broadcast.exchange = .fallbackRead
        if !driveSettingsEditor({ try $0.read(groups: [ZeppConfig.healthGroup], now: now) }) {
            broadcast.exchange = nil
            finishFallback(.notReported)
        }
    }

    private func decideFallback(now: Date) {
        guard var fallback = broadcast.fallback, let snapshot = settingsEditor?.snapshot else { return }
        let write = fallback.settingRead(snapshot.value(.heartRateBroadcast),
                                         availability: snapshot.availability(.heartRateBroadcast))
        broadcast.fallback = fallback
        if write {
            broadcast.pendingChange = .fallbackChange
            issuePendingChange(now: now)
        }
    }

    private func finishFallback(_ outcome: StrapBroadcastFallback.Outcome) {
        guard var fallback = broadcast.fallback else { return }
        fallback.finish(outcome)
        broadcast.fallback = fallback
    }

    // MARK: The restore (121c)

    private func beginRestore(now: Date) {
        guard let editor = settingsEditor, editor.isOffered(group: ZeppConfig.healthGroup) else {
            broadcast.restoreTriedThisConnection = true
            return
        }
        if editor.hasRead(group: ZeppConfig.healthGroup) {
            // The change's own fresh read is the read: `from` on, so an OFF found there clears.
            broadcast.pendingChange = .restoreChange
            issuePendingChange(now: now)
            return
        }
        broadcast.exchange = .restoreRead
        if !driveSettingsEditor({ try $0.read(groups: [ZeppConfig.healthGroup], now: now) }) {
            broadcast.exchange = nil
            broadcast.restoreTriedThisConnection = true
        }
    }

    private func restoreStep(_ step: StrapBroadcastRestore.Step, how: String, now: Date) {
        switch step {
        case .clearMarker:
            broadcast.marker.clear(strap: identityID)
            onEvent(.heartRateBroadcastRestore("done, \(how)"))   // i18n: machine
        case .writeOff:
            broadcast.pendingChange = .restoreChange
            issuePendingChange(now: now)
        case .keep:
            broadcast.restoreTriedThisConnection = true
        }
    }

    // MARK: Issuing a change

    /// A decided change goes out once the editor is idle and the gate open; dropped if it no longer
    /// applies (the stream ended or read; the marker cleared; a stream started under a restore).
    private func issuePendingChange(now: Date) {
        guard let pending = broadcast.pendingChange, broadcast.exchange == nil else { return }
        switch pending {
        case .fallbackChange:
            guard broadcast.fallback?.mayWrite(streamRunning: liveHeartRateRunning) == true else {
                broadcast.pendingChange = nil
                if broadcast.fallback?.validFrames ?? 0 > 0 { finishFallback(.notNeeded) }
                return
            }
        case .restoreChange:
            guard broadcast.marker.isOwed(strap: identityID), !liveHeartRateRunning else {
                broadcast.pendingChange = nil
                return
            }
        case .fallbackRead, .restoreRead:
            broadcast.pendingChange = nil
            return
        }
        guard broadcastGateOpen, broadcastEditorIdle else { return }   // waits; never forced
        broadcast.pendingChange = nil
        broadcast.exchange = pending
        let turnOn = pending == .fallbackChange
        let change = ZeppSettingsEditor.Change(setting: .heartRateBroadcast, from: .bool(!turnOn), to: .bool(turnOn))
        if !driveSettingsEditor({ try $0.change(change, now: now) }) {
            broadcast.exchange = nil
            if turnOn { finishFallback(.refused) } else { broadcast.restoreTriedThisConnection = true }
        }
    }

    // MARK: The editor's output for our exchange (called by performSettings)

    /// Before the output's messages leave: our ON write is preceded by the persisted marker (121c).
    func broadcastWillSend(_ out: ZeppSettingsEditor.Output, now: Date) {
        guard broadcast.exchange == .fallbackChange,
              out.messages.contains(where: { $0.endpoint == ZeppEndpoint.config && $0.payload.first == 0x05 }) else { return }   // §17.2 write
        let firstTime = !broadcast.marker.isOwed(strap: identityID)
        broadcast.marker.set(strap: identityID, at: now)
        if var fallback = broadcast.fallback {
            fallback.writeLeft(now: now)
            broadcast.fallback = fallback
        }
        if firstTime { onEvent(.heartRateBroadcastRestore("owed")) }   // i18n: machine
    }

    /// The events of an output that belonged to our exchange. The person's notice was left untouched
    /// by the caller (121f); the snapshot, recording warnings and display cache updated as for any read.
    func broadcastHandle(_ events: [ZeppSettingsEditor.Event], now: Date) {
        for event in events {
            guard let exchange = broadcast.exchange else { break }
            switch (exchange, event) {
            case (.fallbackRead, .read(let group)) where group == ZeppConfig.healthGroup:
                broadcast.exchange = nil
                decideFallback(now: now)
            case (.fallbackRead, .readFailed):
                broadcast.exchange = nil
                finishFallback(.notReported)
            case (.fallbackChange, .changedOnStrap(_, let current)):
                broadcast.exchange = nil
                finishFallback(current == .bool(true) ? .alreadyOn : .notReported)
            case (.fallbackChange, .refused(_, let error)):
                broadcast.exchange = nil
                finishFallback(Self.fallbackOutcome(refusal: error, framesArrived: (broadcast.fallback?.validFrames ?? 0) > 0))
            case (.fallbackChange, .writeChecked(let check)):
                broadcast.exchange = nil
                if check.readBack == .bool(false) {
                    // The strap didn't take it: the re-read shows off, so nothing is owed.
                    finishFallback(.refused)
                    restoreStep(.clearMarker, how: "read off", now: now)
                } else {
                    fallbackTurnedOn(confirmed: check.readBack == .bool(true), now: now)
                }
            case (.fallbackChange, .writeUnverified):
                // Never confirmed: the marker stays and the restore still runs (121c).
                broadcast.exchange = nil
                fallbackTurnedOn(confirmed: false, now: now)
            case (.restoreRead, .read(let group)) where group == ZeppConfig.healthGroup:
                broadcast.exchange = nil
                guard let snapshot = settingsEditor?.snapshot else { break }
                restoreStep(StrapBroadcastRestore.afterRead(snapshot.value(.heartRateBroadcast),
                                                            availability: snapshot.availability(.heartRateBroadcast)),
                            how: "read off", now: now)
            case (.restoreRead, .readFailed):
                broadcast.exchange = nil
                broadcast.restoreTriedThisConnection = true
            case (.restoreChange, .changedOnStrap(_, let current)):
                broadcast.exchange = nil
                restoreStep(StrapBroadcastRestore.afterWrite(readBack: current), how: "read off", now: now)
            case (.restoreChange, .refused(_, .busy)):
                broadcast.exchange = nil   // the gate closed mid-read: tried again when it opens
            case (.restoreChange, .refused):
                broadcast.exchange = nil
                broadcast.restoreTriedThisConnection = true
            case (.restoreChange, .writeChecked(let check)):
                broadcast.exchange = nil
                restoreStep(StrapBroadcastRestore.afterWrite(readBack: check.readBack), how: "turned off", now: now)
            case (.restoreChange, .writeUnverified):
                broadcast.exchange = nil
                broadcast.restoreTriedThisConnection = true
            default:
                break   // reads of other groups, acks: the sequence continues
            }
        }
        if broadcast.exchange == nil, !broadcast.personReadOwed.isEmpty {
            let groups = broadcast.personReadOwed
            broadcast.personReadOwed = []
            readStrapSettings(groups: groups)
        }
        issuePendingChange(now: now)
    }

    nonisolated static func fallbackOutcome(refusal: ZeppSettingsEditor.Error, framesArrived: Bool) -> StrapBroadcastFallback.Outcome {
        if framesArrived { return .notNeeded }
        switch refusal {
        case .busy: return .blocked
        case .readOnly: return .readOnly
        case .notReported, .notRead, .groupNotOffered: return .notReported
        case .unchanged, .valueNotAllowed, .prerequisiteOff: return .refused
        }
    }

    private func fallbackTurnedOn(confirmed: Bool, now: Date) {
        guard var fallback = broadcast.fallback else { return }   // the stream ended: the marker carries it
        let remember = fallback.turnedOn(confirmed: confirmed, now: now)
        broadcast.fallback = fallback
        if remember { broadcast.memory.remember(strap: identityID, firmware: firmwareVersion) }
        heartRateBroadcastFallbackOn = fallback.isOn
        resendLiveHeartRateStart(now: now)   // "then send the stream's start (`04 01`) once more"
    }

    private func emitFallbackLineIfDue(owner: LiveHeartRateOwner?) {
        guard !broadcast.lineSent, let fallback = broadcast.fallback, fallback.validFrames > 0,
              let outcome = fallback.outcome, outcome != .notNeeded, let owner else { return }
        broadcast.lineSent = true
        var report = liveMeasureReport
        report.fallback = outcome.rawValue
        onEvent(.heartRateBroadcastFallback(report, workout: owner == .workout))
    }
}
