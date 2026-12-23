import XCTest
import ZeppKit
@testable import OpenCircuit

// Decision 121's pure rules (`StrapBroadcastFallback`, `StrapBroadcastRestore`) and their persisted
// stores, with an injected clock and a throwaway defaults suite. Every identity and firmware string
// is synthetic; every time is in the past.

@MainActor
final class StrapBroadcastFallbackRulesTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_760_000_000)
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "StrapBroadcastFallbackRulesTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

    // MARK: The trigger (121a, 121b)

    func testTheTriggerIsEightSecondsAfterTheStartOrAtOnceWhenRemembered() {
        var fallback = StrapBroadcastFallback(startedAt: t0, remembered: false)
        XCTAssertFalse(fallback.shouldStart(now: at(7.9), eligible: true, gateOpen: true, editorIdle: true))
        XCTAssertTrue(fallback.shouldStart(now: at(8), eligible: true, gateOpen: true, editorIdle: true))
        var remembered = StrapBroadcastFallback(startedAt: t0, remembered: true)
        XCTAssertTrue(remembered.shouldStart(now: t0, eligible: true, gateOpen: true, editorIdle: true))
    }

    func testAValidFrameBeforeTheTriggerEndsItForGood() {
        var fallback = StrapBroadcastFallback(startedAt: t0, remembered: false)
        XCTAssertFalse(fallback.noteValidFrame(now: at(3)))
        XCTAssertEqual(fallback.outcome, .notNeeded)
        for second in stride(from: 8.0, through: 120, by: 1) {
            XCTAssertFalse(fallback.shouldStart(now: at(second), eligible: true, gateOpen: true, editorIdle: true))
        }
        XCTAssertFalse(fallback.mayWrite(streamRunning: true))
    }

    func testAnIneligibleStreamNeverStarts() {
        var fallback = StrapBroadcastFallback(startedAt: t0, remembered: false)
        XCTAssertFalse(fallback.shouldStart(now: at(30), eligible: false, gateOpen: true, editorIdle: true))
        XCTAssertNil(fallback.outcome)
    }

    func testABlockedGateWaitsAndStartsOnceItOpens() {
        var fallback = StrapBroadcastFallback(startedAt: t0, remembered: false)
        XCTAssertFalse(fallback.shouldStart(now: at(8), eligible: true, gateOpen: false, editorIdle: true))
        XCTAssertEqual(fallback.outcome, .blocked)
        XCTAssertFalse(fallback.shouldStart(now: at(9), eligible: true, gateOpen: true, editorIdle: false))
        XCTAssertTrue(fallback.shouldStart(now: at(20), eligible: true, gateOpen: true, editorIdle: true))
        XCTAssertFalse(fallback.shouldStart(now: at(21), eligible: true, gateOpen: true, editorIdle: true), "once")
    }

    func testAtMostOneAttemptPerStream() {
        var fallback = StrapBroadcastFallback(startedAt: t0, remembered: false)
        XCTAssertTrue(fallback.shouldStart(now: at(8), eligible: true, gateOpen: true, editorIdle: true))
        fallback.finish(.refused)
        for second in stride(from: 9.0, through: 90, by: 1) {
            XCTAssertFalse(fallback.shouldStart(now: at(second), eligible: true, gateOpen: true, editorIdle: true))
        }
        XCTAssertEqual(fallback.outcome, .refused)
    }

    // MARK: The read (121a)

    func testTheReadDecidesWhetherToWrite() {
        func decide(_ value: ZeppConfigValue?, _ availability: ZeppSettingsSnapshot.Availability) -> (Bool, StrapBroadcastFallback.Outcome?) {
            var fallback = StrapBroadcastFallback(startedAt: t0, remembered: false)
            _ = fallback.shouldStart(now: at(8), eligible: true, gateOpen: true, editorIdle: true)
            let write = fallback.settingRead(value, availability: availability)
            return (write, fallback.outcome)
        }
        XCTAssertTrue(decide(.bool(false), .available) == (true, nil))
        XCTAssertTrue(decide(.bool(false), .readOnly) == (false, .readOnly))
        XCTAssertTrue(decide(.bool(true), .available) == (false, .alreadyOn))
        XCTAssertTrue(decide(nil, .notReported) == (false, .notReported))
    }

    func testAFrameDuringTheReadWithholdsTheWrite() {
        var fallback = StrapBroadcastFallback(startedAt: t0, remembered: false)
        _ = fallback.shouldStart(now: at(8), eligible: true, gateOpen: true, editorIdle: true)
        XCTAssertTrue(fallback.mayWrite(streamRunning: true))
        _ = fallback.noteValidFrame(now: at(8.5))
        XCTAssertFalse(fallback.mayWrite(streamRunning: true))
        XCTAssertFalse(fallback.settingRead(.bool(false), availability: .available))
        XCTAssertEqual(fallback.outcome, .notNeeded)
    }

    func testAStreamThatEndedGetsNoWrite() {
        var fallback = StrapBroadcastFallback(startedAt: t0, remembered: false)
        _ = fallback.shouldStart(now: at(8), eligible: true, gateOpen: true, editorIdle: true)
        XCTAssertFalse(fallback.mayWrite(streamRunning: false))
    }

    // MARK: After the write (121d, 121e)

    func testFramesWithinTenSecondsAfterTheFallbackAreRemembered() {
        var fallback = StrapBroadcastFallback(startedAt: t0, remembered: false)
        _ = fallback.shouldStart(now: at(8), eligible: true, gateOpen: true, editorIdle: true)
        _ = fallback.settingRead(.bool(false), availability: .available)
        fallback.writeLeft(now: at(8.2))
        XCTAssertFalse(fallback.turnedOn(confirmed: true, now: at(8.4)))
        XCTAssertTrue(fallback.isOn)
        XCTAssertEqual(fallback.outcome, .onSilent, "provisional")
        XCTAssertTrue(fallback.noteValidFrame(now: at(18.4)))
        XCTAssertEqual(fallback.outcome, .onFrames)
    }

    func testFramesLaterThanTenSecondsAreNotRemembered() {
        var fallback = StrapBroadcastFallback(startedAt: t0, remembered: false)
        _ = fallback.shouldStart(now: at(8), eligible: true, gateOpen: true, editorIdle: true)
        _ = fallback.settingRead(.bool(false), availability: .available)
        fallback.writeLeft(now: at(8))
        _ = fallback.turnedOn(confirmed: true, now: at(8))
        XCTAssertFalse(fallback.noteValidFrame(now: at(18.5)))
        XCTAssertEqual(fallback.outcome, .onFrames, "the stream works; it just isn't remembered")
    }

    func testFramesBeforeTheReReadCountFromTheWrite() {
        var fallback = StrapBroadcastFallback(startedAt: t0, remembered: false)
        _ = fallback.shouldStart(now: at(8), eligible: true, gateOpen: true, editorIdle: true)
        _ = fallback.settingRead(.bool(false), availability: .available)
        fallback.writeLeft(now: at(8))
        XCTAssertFalse(fallback.noteValidFrame(now: at(9)))
        XCTAssertTrue(fallback.turnedOn(confirmed: true, now: at(9.5)))
        XCTAssertEqual(fallback.outcome, .onFrames)
    }

    func testARememberedStreamNeverRemembersAgainAndForgetsWhenSilent() {
        var fallback = StrapBroadcastFallback(startedAt: t0, remembered: true)
        _ = fallback.shouldStart(now: t0, eligible: true, gateOpen: true, editorIdle: true)
        _ = fallback.settingRead(.bool(false), availability: .available)
        fallback.writeLeft(now: t0)
        XCTAssertFalse(fallback.turnedOn(confirmed: true, now: t0))
        XCTAssertEqual(fallback.outcome, .remembered)
        XCTAssertTrue(fallback.forgetsMemoryOnNoReading)
        XCTAssertFalse(fallback.noteValidFrame(now: at(2)))
        XCTAssertFalse(fallback.forgetsMemoryOnNoReading)
    }

    func testTheMeasureCutoffRestartsOnlyOnAConfirmedOn() {
        var fallback = StrapBroadcastFallback(startedAt: t0, remembered: false)
        XCTAssertEqual(fallback.measureCutoffBase(measureStart: t0), t0)
        _ = fallback.shouldStart(now: at(8), eligible: true, gateOpen: true, editorIdle: true)
        _ = fallback.settingRead(.bool(false), availability: .available)
        fallback.writeLeft(now: at(8))
        _ = fallback.turnedOn(confirmed: false, now: at(13))
        XCTAssertEqual(fallback.measureCutoffBase(measureStart: t0), t0, "unconfirmed: no restart")
        XCTAssertFalse(fallback.isOn)

        var confirmed = StrapBroadcastFallback(startedAt: t0, remembered: false)
        _ = confirmed.shouldStart(now: at(8), eligible: true, gateOpen: true, editorIdle: true)
        _ = confirmed.settingRead(.bool(false), availability: .available)
        confirmed.writeLeft(now: at(8))
        _ = confirmed.turnedOn(confirmed: true, now: at(9))
        XCTAssertEqual(confirmed.measureCutoffBase(measureStart: t0), at(9))
    }

    func testTheOutcomeWordsAreTheDecisionsWords() {
        XCTAssertEqual([StrapBroadcastFallback.Outcome.notNeeded, .notReported, .readOnly, .alreadyOn, .blocked, .refused,
                        .onFrames, .onSilent, .remembered].map(\.rawValue),
                       ["not needed", "not reported", "read-only", "already on", "blocked", "refused",
                        "on, frames", "on, silent", "remembered"])
    }

    func testARefusalMapsToItsWord() {
        XCTAssertEqual(HelioSession.fallbackOutcome(refusal: .busy, framesArrived: false), .blocked)
        XCTAssertEqual(HelioSession.fallbackOutcome(refusal: .readOnly(.heartRateBroadcast), framesArrived: false), .readOnly)
        XCTAssertEqual(HelioSession.fallbackOutcome(refusal: .notRead, framesArrived: false), .notReported)
        XCTAssertEqual(HelioSession.fallbackOutcome(refusal: .busy, framesArrived: true), .notNeeded)
    }

    // MARK: The restore (121c)

    func testTheRestoreOnlyEverWritesOffWhatReadsOn() {
        XCTAssertEqual(StrapBroadcastRestore.afterRead(.bool(false), availability: .available), .clearMarker)
        XCTAssertEqual(StrapBroadcastRestore.afterRead(.bool(true), availability: .available), .writeOff)
        XCTAssertEqual(StrapBroadcastRestore.afterRead(.bool(true), availability: .readOnly), .keep)
        XCTAssertEqual(StrapBroadcastRestore.afterRead(nil, availability: .notReported), .keep)
        XCTAssertEqual(StrapBroadcastRestore.afterWrite(readBack: .bool(false)), .clearMarker)
        XCTAssertEqual(StrapBroadcastRestore.afterWrite(readBack: .bool(true)), .keep)
        XCTAssertEqual(StrapBroadcastRestore.afterWrite(readBack: nil), .keep)
    }

    /// 121k: only a value just READ counts. A change of another HEALTH setting reads only its own
    /// family, so the snapshot's `83` there is older and never clears the marker.
    func testOnlyAFreshReadOfBroadcastCountsAsOff() {
        var snapshot = ZeppSettingsSnapshot()
        snapshot.merge(ZeppConfig.parseReadReply([0x04, 0x01, 0x08, 0x03, 0x01, 0x01, 0x83, 0x0b, 0x00])!,
                       requested: [0x83])
        XCTAssertEqual(snapshot.value(.heartRateBroadcast), .bool(false))
        let off = ZeppSettingsEditor.Change(setting: .heartRateBroadcast, from: .bool(true), to: .bool(false))
        let other = ZeppSettingsEditor.Change(setting: .stressMonitoring, from: .bool(true), to: .bool(false))
        let read: [ZeppSettingsEditor.Event] = [.read(group: ZeppConfig.healthGroup)]
        XCTAssertTrue(StrapBroadcastRestore.readsOff(read, serving: nil, snapshot: snapshot), "a group read")
        XCTAssertTrue(StrapBroadcastRestore.readsOff(read, serving: off, snapshot: snapshot), "their 83 change's pre-read")
        XCTAssertFalse(StrapBroadcastRestore.readsOff(read, serving: other, snapshot: snapshot), "another setting's family read")
        XCTAssertTrue(StrapBroadcastRestore.readsOff([.changedOnStrap(off, current: .bool(false))], serving: off, snapshot: snapshot))
        XCTAssertFalse(StrapBroadcastRestore.readsOff([.changedOnStrap(off, current: .bool(true))], serving: off, snapshot: snapshot))
        XCTAssertFalse(StrapBroadcastRestore.readsOff([.writeUnverified(off, failure: nil, .timedOut)], serving: off, snapshot: snapshot),
                       "unverified: no read shows off")
        XCTAssertFalse(StrapBroadcastRestore.readsOff([.refused(off, .readOnly(.heartRateBroadcast))], serving: off, snapshot: snapshot),
                       "refused")
    }

    func testAPersonTakingOverEndsTheStreamsFallback() {
        var fallback = StrapBroadcastFallback(startedAt: t0, remembered: false)
        fallback.personTookOver()
        XCTAssertFalse(fallback.shouldStart(now: at(8), eligible: true, gateOpen: true, editorIdle: true))
        XCTAssertFalse(fallback.mayWrite(streamRunning: true))
    }

    func testTheRestoreStartsOnlyWhenOwedIdleGatedAndNotStreaming() {
        XCTAssertTrue(StrapBroadcastRestore.mayStart(owed: true, streamRunning: false, gateOpen: true, editorIdle: true, triedThisConnection: false))
        XCTAssertFalse(StrapBroadcastRestore.mayStart(owed: false, streamRunning: false, gateOpen: true, editorIdle: true, triedThisConnection: false))
        XCTAssertFalse(StrapBroadcastRestore.mayStart(owed: true, streamRunning: true, gateOpen: true, editorIdle: true, triedThisConnection: false))
        XCTAssertFalse(StrapBroadcastRestore.mayStart(owed: true, streamRunning: false, gateOpen: false, editorIdle: true, triedThisConnection: false))
        XCTAssertFalse(StrapBroadcastRestore.mayStart(owed: true, streamRunning: false, gateOpen: true, editorIdle: false, triedThisConnection: false))
        XCTAssertFalse(StrapBroadcastRestore.mayStart(owed: true, streamRunning: false, gateOpen: true, editorIdle: true, triedThisConnection: true))
    }

    // MARK: Stores

    func testTheMarkerIsPerStrapAndVersioned() {
        let marker = StrapBroadcastRestoreMarker(defaults)
        XCTAssertEqual(StrapBroadcastRestoreMarker.key, "helio.broadcastRestoreOwed.v1")
        marker.set(strap: "S1", at: t0)
        XCTAssertTrue(marker.isOwed(strap: "S1"))
        XCTAssertFalse(marker.isOwed(strap: "S2"))
        XCTAssertTrue(StrapBroadcastRestoreMarker(defaults).isOwed(strap: "S1"), "persisted")
        marker.clear(strap: "S1")
        XCTAssertFalse(marker.isOwed(strap: "S1"))
        XCTAssertNil(defaults.object(forKey: StrapBroadcastRestoreMarker.key))
    }

    func testTheMemoryIsPerStrapAndFirmware() {
        let memory = StrapBroadcastMemory(defaults)
        XCTAssertEqual(StrapBroadcastMemory.key, "helio.broadcastNeeded.v1")
        memory.remember(strap: "S1", firmware: "1.0.0.1")
        memory.remember(strap: "S2", firmware: nil)
        XCTAssertTrue(memory.needsBroadcast(strap: "S1", firmware: "1.0.0.1"))
        XCTAssertFalse(memory.needsBroadcast(strap: "S1", firmware: nil), "unknown firmware: no match")
        XCTAssertTrue(memory.needsBroadcast(strap: "S1", firmware: "1.0.0.1"), "and nothing forgotten")
        XCTAssertFalse(memory.needsBroadcast(strap: "S2", firmware: "1.0.0.1"), "never remembered without firmware")
        XCTAssertFalse(memory.needsBroadcast(strap: "S1", firmware: "1.0.0.2"))
        XCTAssertFalse(memory.needsBroadcast(strap: "S1", firmware: "1.0.0.1"), "a changed firmware forgot it")
    }

    // MARK: Reset inventory (Troubleshooting/SyncStateReset.swift)

    /// Both keys are KEPT by "Reset sync state": the marker is a debt to the person's strap (clearing
    /// it would leave Heart Rate Broadcast on for good), and the memory decides what is written to the
    /// strap, not when a sync runs, which is all the reset clears.
    func testResetSyncStateKeepsBothKeys() {
        let reset = SyncStateReset(defaults: defaults, syncRunning: { false }, workoutRunning: { false },
                                   clearStrapBusyLatch: {})
        StrapBroadcastRestoreMarker(defaults).set(strap: "S1", at: t0)
        StrapBroadcastMemory(defaults).remember(strap: "S1", firmware: "1.0.0.1")
        XCTAssertEqual(reset.run(), .done)
        XCTAssertTrue(StrapBroadcastRestoreMarker(defaults).isOwed(strap: "S1"))
        XCTAssertTrue(StrapBroadcastMemory(defaults).needsBroadcast(strap: "S1", firmware: "1.0.0.1"))
        let cleared = Set(SyncStateReset.clearedKeys + SyncStateReset.staleOnlyKeys)
        XCTAssertFalse(cleared.contains(StrapBroadcastRestoreMarker.key))
        XCTAssertFalse(cleared.contains(StrapBroadcastMemory.key))
    }

    // MARK: Diagnostics text (121h)

    func testTheNoReadingLineCarriesTheFallbackFieldsOnlyWhenSet() {
        var report = StrapLiveMeasureReport(validFrames: 0, droppedFrames: 0, controlStatus: 0x00, elapsed: 30)
        report.notify = .confirmed
        XCTAssertEqual(HelioBreadcrumbs.liveMeasureNoReadingText(report),
                       "live HR measure: no reading after 30 s, frames=0 dropped=0, start reply 05 00, notify=confirmed")
        report.fallback = "on, silent"
        XCTAssertEqual(HelioBreadcrumbs.liveMeasureNoReadingText(report),
                       "live HR measure: no reading after 30 s, frames=0 dropped=0, start reply 05 00, notify=confirmed, unparseable=0, 0x2A37 chars=1, fallback=on, silent")
        report.fallback = nil
        report.heartRateCharacteristics = 2
        XCTAssertEqual(HelioBreadcrumbs.workoutHRNoReadingText(report),
                       "workout HR: no reading after 30 s, frames=0 dropped=0, start reply 05 00, notify=confirmed, unparseable=0, 0x2A37 chars=2")
    }

    func testTheFallbackAndRestoreLinesAreCountsAndWords() {
        var report = StrapLiveMeasureReport(validFrames: 41, droppedFrames: 2, controlStatus: 0x00, elapsed: 0)
        report.fallback = "on, frames"
        XCTAssertEqual(HelioBreadcrumbs.heartRateBroadcastFallbackText(report, workout: false),
                       "live HR measure: reading after the broadcast fallback, frames=41 dropped=2, unparseable=0, 0x2A37 chars=1, fallback=on, frames")
        XCTAssertEqual(HelioBreadcrumbs.heartRateBroadcastRestoreText("owed"), "heart rate broadcast (HEALTH 83) restore: owed")
    }
}
