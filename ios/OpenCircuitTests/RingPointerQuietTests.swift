import SwiftUI
import XCTest
import OpenCircuitKit
@testable import OpenCircuit

// #292, decision 102: every AUTOMATIC ring request that can walk the history pointer answers to the
// sleep window OR the overnight clock floor. A `RingSession` needs a real `CBPeripheral`, so these
// drive `RingPointerQuiet` (each emitter's site is one call into its decision there) with a
// steered clock, and the tripwire below pins that each emitter makes it. Every fixture is synthetic:
// rounded clock times on past October days, invented windows and walks.

@MainActor
private final class Clock {
    var now: Date
    init(_ now: Date) { self.now = now }
}

private let utc: Calendar = {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "UTC")!
    return c
}()

/// `"MM-dd HH:mm"` in October 2026, UTC.
private func at(_ s: String) -> Date {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(identifier: "UTC")
    f.dateFormat = "yyyy-MM-dd HH:mm"
    return f.date(from: "2026-\(s)")!
}

/// The learner pulled early by mis-staged nights (20:00 → 02:30: earliest wake 01:00, ceiling 07:00)
/// with a short walk at 02:00 that set the session's latch. At 03:00 the window reads awake.
private func poisonedWindowReadsAwake(at now: Date) -> Bool {
    SleepWindowGate.isInSleepWindow(now: now,
                                    nightWindow: DateInterval(start: at("10-06 20:00"), end: at("10-07 02:30")),
                                    isExplicit: false, morningWakeConfirmedAt: at("10-07 02:00"), fallback: { nil })
}

@MainActor
final class RingPointerQuietTests: XCTestCase {
    private let suite = "RingPointerQuietTests"
    private var defaults: UserDefaults!
    private var clock: Clock!
    private var quiet: RingPointerQuiet!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        clock = Clock(at("10-07 03:00"))
        quiet = makeQuiet()
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func makeQuiet() -> RingPointerQuiet {
        let clock = clock!
        return RingPointerQuiet(defaults: defaults, calendar: utc, now: { clock.now })
    }

    private var metricRecords: [MetricRecord] { ObservabilityStore(defaults).metricRecords() }
    private func lines(_ source: String) -> [String] { metricRecords.filter { $0.source == source }.map(\.detail) }

    /// The keepalive's write, as `RingSession.startKeepalive` makes it.
    private func keepaliveWrite(inSleepWindow: Bool) -> [UInt8] {
        quiet.keepaliveCommand(inSleepWindow: inSleepWindow)
    }

    // MARK: - 03:00, the window reads awake

    func testAtThreeAPoisonedWindowReadingAwakeLetsNoAutomaticEmitterWalk() {
        XCTAssertFalse(poisonedWindowReadsAwake(at: clock.now), "precondition: the window alone would let them through")
        let inWindow = poisonedWindowReadsAwake(at: clock.now)
        XCTAssertEqual(keepaliveWrite(inSleepWindow: inWindow), Command.statusQuery,
                       "the keepalive keeps the link warm with 0xD0, never 07 00 00")
        XCTAssertNotEqual(keepaliveWrite(inSleepWindow: inWindow), Command.fetch)
        for emitter in PointerWalkGate.Emitter.allCases {
            XCTAssertTrue(quiet.holds(emitter, inSleepWindow: inWindow), "\(emitter.rawValue) must hold")
        }
    }

    func testAtThreeANilWindowWithNoFallbackLetsNoAutomaticEmitterWalk() {
        let inWindow = SleepWindowGate.isInSleepWindow(now: clock.now, nightWindow: nil, isExplicit: false,
                                                       morningWakeConfirmedAt: nil, fallback: { nil })
        XCTAssertFalse(inWindow)
        for emitter in PointerWalkGate.Emitter.allCases {
            XCTAssertTrue(quiet.holds(emitter, inSleepWindow: inWindow), "\(emitter.rawValue) must hold")
        }
    }

    // MARK: - 12:00, exactly as before

    func testAtNoonAnAwakeWindowLetsEveryEmitterRunAsBefore() {
        clock.now = at("10-07 12:00")
        XCTAssertEqual(keepaliveWrite(inSleepWindow: false), Command.fetch)
        for emitter in PointerWalkGate.Emitter.allCases {
            XCTAssertFalse(quiet.holds(emitter, inSleepWindow: false), "\(emitter.rawValue) runs as on master")
        }
    }

    func testAtNoonTheWindowStillHoldsWhatItHeldBefore() {
        clock.now = at("10-07 12:00")
        XCTAssertEqual(keepaliveWrite(inSleepWindow: true), Command.statusQuery)
        for emitter in PointerWalkGate.Emitter.allCases {
            XCTAssertTrue(quiet.holds(emitter, inSleepWindow: true))
        }
    }

    // MARK: - Each emitter's decision, as its site asks it (102i-3)

    private let idle = PointerWalkGate.LinkState(ready: true, syncing: false, monitoring: false, livePreparing: false,
                                                 workoutHolding: false, calibrationCapturing: false)

    private func busy(_ keyPath: WritableKeyPath<PointerWalkGate.LinkState, Bool>) -> PointerWalkGate.LinkState {
        var l = idle
        l[keyPath: keyPath] = true
        return l
    }

    private let busyFlags: [WritableKeyPath<PointerWalkGate.LinkState, Bool>] =
        [\.syncing, \.monitoring, \.livePreparing, \.workoutHolding, \.calibrationCapturing]

    /// The background loop's step once the drain was kicked and finished, on a long (processing) window.
    private func backgroundStep(inSleepWindow: Bool, syncing: Bool = false, allowLivePoll: Bool = true,
                                started: Bool = false) -> PointerWalkGate.BackgroundStep {
        quiet.backgroundStep(syncing: syncing, allowLivePoll: allowLivePoll, startedLiveRead: started,
                             inSleepWindow: inSleepWindow)
    }

    func testAtThreeEachSiteDecisionHoldsWhileTheWindowReadsAwake() {
        let inWindow = poisonedWindowReadsAwake(at: clock.now)
        XCTAssertFalse(inWindow, "precondition")
        XCTAssertEqual(quiet.keepaliveCommand(inSleepWindow: inWindow), Command.statusQuery)
        XCTAssertEqual(quiet.statusRefresh(link: idle, inSleepWindow: inWindow), .deferHeld, "no 07 00 00, request stays queued")
        XCTAssertFalse(quiet.autoMeasureMayStart(link: idle, inSleepWindow: inWindow), "no live enter")
        XCTAssertEqual(backgroundStep(inSleepWindow: inWindow), .exitQuiet, "no live read; the in-window exit fires")
        XCTAssertTrue(quiet.openLiveReadHeld(inSleepWindow: inWindow), "no live read on app open")
    }

    func testAtNoonEachSiteDecisionIsAsOnMaster() {
        clock.now = at("10-07 12:00")
        XCTAssertEqual(quiet.keepaliveCommand(inSleepWindow: false), Command.fetch)
        XCTAssertEqual(quiet.statusRefresh(link: idle, inSleepWindow: false), .request)
        XCTAssertTrue(quiet.autoMeasureMayStart(link: idle, inSleepWindow: false))
        XCTAssertEqual(backgroundStep(inSleepWindow: false), .startLiveRead)
        XCTAssertFalse(quiet.openLiveReadHeld(inSleepWindow: false))
        // And the window still holds by day, as on master.
        XCTAssertEqual(quiet.keepaliveCommand(inSleepWindow: true), Command.statusQuery)
        XCTAssertEqual(quiet.statusRefresh(link: idle, inSleepWindow: true), .deferHeld)
        XCTAssertFalse(quiet.autoMeasureMayStart(link: idle, inSleepWindow: true))
        XCTAssertEqual(backgroundStep(inSleepWindow: true), .exitQuiet)
        XCTAssertTrue(quiet.openLiveReadHeld(inSleepWindow: true))
    }

    func testABusyLinkIsAnsweredBeforeTheGateAndNeverCountedAsHeld() {
        for flag in busyFlags {
            for now in ["10-07 03:00", "10-07 12:00"] {
                clock.now = at(now)
                XCTAssertEqual(quiet.statusRefresh(link: busy(flag), inSleepWindow: false), .deferBusy, "\(flag) \(now)")
                XCTAssertFalse(quiet.autoMeasureMayStart(link: busy(flag), inSleepWindow: false), "\(flag) \(now)")
            }
        }
        var down = idle
        down.ready = false
        XCTAssertEqual(quiet.statusRefresh(link: down, inSleepWindow: false), .waitNotReady)
        XCTAssertFalse(quiet.autoMeasureMayStart(link: down, inSleepWindow: false))
        clock.now = at("10-07 03:00")
        XCTAssertEqual(backgroundStep(inSleepWindow: false, syncing: true), .wait, "the drain is still running")
        XCTAssertEqual(backgroundStep(inSleepWindow: false, allowLivePoll: false), .exitDrained)
        XCTAssertEqual(backgroundStep(inSleepWindow: false, started: true), .wait)
        XCTAssertEqual(quiet.heldCount(.deviceStatusRefresh), 0, "a busy refresh never counts as held by the floor")
        XCTAssertEqual(quiet.heldCount(.autoMeasure), 0)
        XCTAssertEqual(quiet.heldCount(.backgroundLiveRead), 0)
        XCTAssertTrue(lines(RingPointerQuiet.pointerQuietSource).isEmpty)
    }

    func testAHeldSiteDecisionRecordsItsBreadcrumb() {
        _ = quiet.statusRefresh(link: idle, inSleepWindow: false)
        _ = quiet.autoMeasureMayStart(link: idle, inSleepWindow: false)
        _ = backgroundStep(inSleepWindow: false)
        _ = quiet.openLiveReadHeld(inSleepWindow: false)
        _ = quiet.keepaliveCommand(inSleepWindow: false)
        XCTAssertEqual(Set(lines(RingPointerQuiet.pointerQuietSource)), Set(PointerWalkGate.Emitter.allCases.map {
            "hold \($0.rawValue) floor=overnight"
        }))
    }

    func testTheLieInReleasesEachSiteDecisionAfterAWalk() {
        clock.now = at("10-07 07:30")
        XCTAssertEqual(quiet.statusRefresh(link: idle, inSleepWindow: false), .deferHeld)
        XCTAssertFalse(quiet.autoMeasureMayStart(link: idle, inSleepWindow: false))
        clock.now = at("10-07 07:20")
        XCTAssertTrue(quiet.noteLieInWalk(stepDelta: 40, isRealIncrement: true, threshold: 20))
        clock.now = at("10-07 07:30")
        XCTAssertEqual(quiet.keepaliveCommand(inSleepWindow: false), Command.fetch)
        XCTAssertEqual(quiet.statusRefresh(link: idle, inSleepWindow: false), .request)
        XCTAssertTrue(quiet.autoMeasureMayStart(link: idle, inSleepWindow: false))
        XCTAssertEqual(backgroundStep(inSleepWindow: false), .startLiveRead)
        XCTAssertFalse(quiet.openLiveReadHeld(inSleepWindow: false))
    }

    // MARK: - The floor follows the phone's time zone (102i-1)

    func testAZoneChangeOnALiveSessionMovesTheFloorWithIt() {
        // 20:00 UTC: the floor is open in UTC, and it is 22:00 in a UTC+2 zone (inside 21:00-07:00).
        final class Zone { var tz = TimeZone(identifier: "UTC")! }
        let zone = Zone()
        let clock = clock!
        clock.now = at("10-06 20:00")
        let session = RingPointerQuiet(defaults: defaults, calendarProvider: {
            var c = Calendar(identifier: .gregorian)
            c.timeZone = zone.tz
            return c
        }, now: { clock.now })
        XCTAssertFalse(session.clockQuiet, "built in UTC: 20:00, the floor is open")
        XCTAssertEqual(session.keepaliveCommand(inSleepWindow: false), Command.fetch)

        zone.tz = TimeZone(secondsFromGMT: 2 * 3600)!
        XCTAssertTrue(session.clockQuiet, "the drain floor reads 22:00 in the new zone")
        XCTAssertFalse(HistoryDrainCadence.shouldDrain(.automatic, inSleepWindow: false, clockQuiet: session.clockQuiet, isDue: true))
        XCTAssertEqual(session.keepaliveCommand(inSleepWindow: false), Command.statusQuery, "and so does a 102a emitter")
        XCTAssertFalse(session.autoMeasureMayStart(link: idle, inSleepWindow: false))
    }

    func testTheProductionDefaultReadsTheCurrentZoneOnEveryCall() {
        let saved = NSTimeZone.default
        defer { NSTimeZone.default = saved }
        NSTimeZone.default = TimeZone(identifier: "UTC")!
        let clock = clock!
        clock.now = at("10-06 20:00")
        let session = RingPointerQuiet(defaults: defaults, now: { clock.now })   // no calendar: production
        XCTAssertFalse(session.clockQuiet)
        XCTAssertFalse(session.holds(.deviceStatusRefresh, inSleepWindow: false))

        NSTimeZone.default = TimeZone(secondsFromGMT: 2 * 3600)!
        XCTAssertTrue(session.clockQuiet, "the same session, after the zone change: 22:00")
        XCTAssertTrue(session.holds(.deviceStatusRefresh, inSleepWindow: false))
    }

    // MARK: - The lie-in

    func testTheLieInHoldsUntilAWalkStampedThroughTheStepPath() {
        clock.now = at("10-07 07:30")
        XCTAssertTrue(quiet.holds(.keepalive, inSleepWindow: false), "07:30, no walk yet: held")

        clock.now = at("10-07 07:20")
        XCTAssertTrue(quiet.noteLieInWalk(stepDelta: 40, isRealIncrement: true, threshold: 20))
        clock.now = at("10-07 07:30")
        for emitter in PointerWalkGate.Emitter.allCases {
            XCTAssertFalse(quiet.holds(emitter, inSleepWindow: false), "\(emitter.rawValue): released by the walk")
        }
        XCTAssertEqual(keepaliveWrite(inSleepWindow: false), Command.fetch)
    }

    func testOnlyARealMorningBoutStampsTheWalk() {
        clock.now = at("10-07 06:50")
        XCTAssertFalse(quiet.noteLieInWalk(stepDelta: 40, isRealIncrement: true, threshold: 20), "before 07:00")
        clock.now = at("10-07 07:20")
        XCTAssertFalse(quiet.noteLieInWalk(stepDelta: 19, isRealIncrement: true, threshold: 20), "below the bout floor")
        XCTAssertFalse(quiet.noteLieInWalk(stepDelta: 400, isRealIncrement: false, threshold: 20), "a bucket handed over at once")
        clock.now = at("10-07 07:30")
        XCTAssertTrue(quiet.holds(.autoMeasure, inSleepWindow: false))
        XCTAssertNil(quiet.lieInWalkAt)
    }

    func testAWalkFromYesterdayDoesNotReleaseThisMorning() {
        clock.now = at("10-06 07:20")
        XCTAssertTrue(quiet.noteLieInWalk(stepDelta: 40, isRealIncrement: true, threshold: 20))
        clock.now = at("10-07 07:30")
        XCTAssertTrue(quiet.holds(.openLiveRead, inSleepWindow: false))
    }

    // MARK: - What the floor never touches

    func testAManualSyncAtThreeStillDrains() {
        XCTAssertTrue(quiet.clockQuiet)
        XCTAssertTrue(HistoryDrainCadence.shouldDrain(.manual, inSleepWindow: false, clockQuiet: quiet.clockQuiet, isDue: false))
        XCTAssertFalse(HistoryDrainCadence.shouldDrain(.automatic, inSleepWindow: false, clockQuiet: quiet.clockQuiet, isDue: true))
    }

    func testTheDrainFloorIsTheSameClock() {
        for (now, expected) in [("10-06 20:59", false), ("10-06 21:00", true), ("10-07 06:59", true),
                                ("10-07 07:00", true), ("10-07 10:59", true), ("10-07 11:00", false)] {
            clock.now = at(now)
            XCTAssertEqual(quiet.clockQuiet, expected, now)
            XCTAssertEqual(quiet.holds(.keepalive, inSleepWindow: false), expected, now)
        }
    }

    // MARK: - Breadcrumbs (102d)

    func testAHoldIsOneLineAtItsStartAndOneAtItsEndNeverOnePerTick() {
        for _ in 0..<5 { _ = quiet.holds(.keepalive, inSleepWindow: false) }
        XCTAssertEqual(lines(RingPointerQuiet.pointerQuietSource), ["hold keepalive floor=overnight"])
        XCTAssertEqual(quiet.heldCount(.keepalive), 5)

        clock.now = at("10-07 12:00")
        _ = quiet.holds(.keepalive, inSleepWindow: false)
        _ = quiet.holds(.keepalive, inSleepWindow: false)
        XCTAssertEqual(lines(RingPointerQuiet.pointerQuietSource),
                       ["hold keepalive floor=overnight", "end keepalive held=5 by=release"])
    }

    func testANewSessionInsideTheSameHoldDoesNotLogItAgain() {
        _ = quiet.holds(.deviceStatusRefresh, inSleepWindow: false)
        let reconnected = makeQuiet()
        _ = reconnected.holds(.deviceStatusRefresh, inSleepWindow: false)
        XCTAssertEqual(lines(RingPointerQuiet.pointerQuietSource), ["hold status-refresh floor=overnight"])
        XCTAssertEqual(reconnected.heldCount(.deviceStatusRefresh), 2)
    }

    func testAWindowThatHoldsByItselfIsNotTheFloorsHold() {
        _ = quiet.holds(.autoMeasure, inSleepWindow: true)
        XCTAssertTrue(lines(RingPointerQuiet.pointerQuietSource).isEmpty)
    }

    func testTheLieInHoldIsNamed() {
        clock.now = at("10-07 08:00")
        _ = quiet.holds(.backgroundLiveRead, inSleepWindow: false)
        XCTAssertEqual(lines(RingPointerQuiet.pointerQuietSource), ["hold background-live-read floor=lie-in"])
    }

    func testTheSleepWindowLineIsRecordedOnlyWhenTheValueChanges() {
        let learned = DateInterval(start: at("10-06 22:00"), end: at("10-07 08:00"))
        func note(_ now: String) {
            clock.now = at(now)
            quiet.noteSleepWindow(SleepWindowGate.resolve(now: clock.now, nightWindow: learned, isExplicit: false,
                                                          morningWakeConfirmedAt: nil, fallback: { nil }))
        }
        note("10-06 21:00")
        note("10-06 21:30")
        note("10-06 23:00")
        note("10-07 03:00")
        note("10-07 06:00")
        note("10-07 13:00")
        // utc calendar → the breadcrumb's clock times are UTC.
        XCTAssertEqual(lines(RingPointerQuiet.sleepWindowSource), [
            "in=0 branch=learned-before-start window=22:00-08:00",
            "in=1 branch=learned-deep-night window=22:00-08:00",
            "in=0 branch=learned-ceiling window=22:00-08:00",
        ])
    }

    func testBothBreadcrumbsReachTheActivityLogAndTheDiagnosticsExports() {
        quiet.noteSleepWindow(SleepWindowGate.resolve(now: clock.now, nightWindow: nil, isExplicit: false,
                                                      morningWakeConfirmedAt: nil, fallback: { nil }))
        _ = quiet.holds(.keepalive, inSleepWindow: false)

        let activity = ActivityLogExport.machineLines(periodLabel: "24h", records: [], metricRecords: metricRecords,
                                                      now: at("10-07 12:00"), timeZone: TimeZone(identifier: "UTC"))
        XCTAssertTrue(activity.contains("[2026-10-07 03:00] sleep-window: in=0 branch=no-window window=none"), "\(activity)")
        XCTAssertTrue(activity.contains("[2026-10-07 03:00] pointer-quiet: hold keepalive floor=overnight"), "\(activity)")

        let fmt = MachineFormat.dateFormatter("yyyy-MM-dd HH:mm", timeZone: TimeZone(identifier: "UTC"))
        let diagnostics = DiagnosticsReport.pointerQuietSection(metricRecords) { $0.map(fmt.string(from:)) ?? "—" }
        XCTAssertEqual(diagnostics.first, "# Sleep window and overnight pointer holds (latest 2 of 2)")
        XCTAssertTrue(diagnostics.contains("  2026-10-07 03:00  sleep-window: in=0 branch=no-window window=none"), "\(diagnostics)")
        XCTAssertTrue(diagnostics.contains("  2026-10-07 03:00  pointer-quiet: hold keepalive floor=overnight"), "\(diagnostics)")

        // The ring's diagnostics bundle prints the section (`build` needs a live `RingSession`).
        let report = try? String(contentsOf: PointerWalkTripwire.appRoot.appendingPathComponent("Diagnostics/DiagnosticsReport.swift"),
                                 encoding: .utf8)
        let build = PointerWalkTripwire.body(of: "build", in: PointerWalkTripwire.stripComments(report ?? ""))
        XCTAssertTrue(build?.contains("pointerQuietSection(observability.metricRecords()") ?? false)
    }

    func testTheDiagnosticsSectionSaysWhenThereIsNothing() {
        XCTAssertEqual(DiagnosticsReport.pointerQuietSection([]) { _ in "" },
                       ["# Sleep window and overnight pointer holds (latest 0 of 0)", "  (none recorded)"])
    }
}

// MARK: - The automatic live heart-rate read on app open (102a)

@MainActor
private final class HeldDriver: AutoLiveHeartRateDriver {
    let quiet: RingPointerQuiet
    var inSleepWindow = false
    var sessionReady = true
    var syncing = false
    var syncStillToDecide = false
    var owner: AutoLiveHeartRate.Owner = .none
    var streamStarts = 0
    private(set) var starts = 0

    init(quiet: RingPointerQuiet) { self.quiet = quiet }

    /// What `RingAutoLiveDriver` asks.
    func automaticStartHeld() -> Bool { quiet.openLiveReadHeld(inSleepWindow: inSleepWindow) }
    func startMeasure() { starts += 1; streamStarts += 1; owner = .measure }
    func stopMeasure() { owner = .none }
}

@MainActor
final class RingOpenLiveReadQuietTests: XCTestCase {
    private let suite = "RingOpenLiveReadQuietTests"
    private var defaults: UserDefaults!
    private var clock: Clock!
    private var driver: HeldDriver!
    private var coordinator: AutoLiveHeartRateCoordinator!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        clock = Clock(at("10-07 03:00"))
        let clock = clock!
        driver = HeldDriver(quiet: RingPointerQuiet(defaults: defaults, calendar: utc, now: { clock.now }))
        // The ring's setting is off by default; the person turned it on.
        defaults.set(true, forKey: ActiveDeviceChoice.ringConn.autoLiveHeartRateOnOpenKey)
        coordinator = AutoLiveHeartRateCoordinator(defaults: defaults)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func testOpeningTheAppAtThreeDoesNotStartTheRingsLiveRead() {
        XCTAssertTrue(ActiveDeviceChoice.ringConn.autoLiveHeartRateOnOpenEnabled(defaults), "precondition")
        coordinator.activate(choice: .ringConn, driver: driver, now: clock.now)
        XCTAssertEqual(driver.starts, 0)
        XCTAssertEqual(driver.quiet.heldCount(.openLiveRead), 1)
    }

    func testOpeningTheAppAtNoonStartsItAsBefore() {
        clock.now = at("10-07 12:00")
        coordinator.activate(choice: .ringConn, driver: driver, now: clock.now)
        XCTAssertEqual(driver.starts, 1)
    }

    func testAHeldStartIsNotSpentAndStartsOnceTheWalkReleasesIt() {
        clock.now = at("10-07 07:30")
        coordinator.activate(choice: .ringConn, driver: driver, now: clock.now)
        XCTAssertEqual(driver.starts, 0)
        clock.now = at("10-07 07:31")
        XCTAssertTrue(driver.quiet.noteLieInWalk(stepDelta: 40, isRealIncrement: true, threshold: 20))
        coordinator.evaluate(choice: .ringConn, driver: driver, now: clock.now)
        XCTAssertEqual(driver.starts, 1)
    }

    func testTheRingDriverAsksTheGateForTheOnOpenRead() throws {
        let source = PointerWalkTripwire.stripComments(
            try String(contentsOf: PointerWalkTripwire.appRoot.appendingPathComponent("Wearable/AutoLiveHeartRateOnOpen.swift"),
                       encoding: .utf8))
        XCTAssertTrue(source.contains(
            "func automaticStartHeld() -> Bool { session.pointerQuiet.openLiveReadHeld(inSleepWindow: session.isInSleepWindow) }"))
        let evaluate = try XCTUnwrap(PointerWalkTripwire.body(of: "evaluate", in: source))
        XCTAssertTrue(evaluate.contains("guard !driver.automaticStartHeld() else { return }"))
    }
}

// MARK: - The tripwire (102c)

/// Every app-tree site that writes `Command.fetch` (`07 00 00`), the keepalive's fetch-or-`0xD0`
/// choice, or a live enter (`startMonitoring(` / `startLiveMonitoring(`), with its classification as
/// measured on master plus #292. A new site, or a new call inside a listed function, fails until it is
/// classified here. Full-line `//` comments are stripped first; the match is the call text.
enum PointerWalkTripwire {
    enum Kind: String {
        /// Automatic: held by the window or the floor through `RingPointerQuiet` (102a).
        case automaticGated = "automatic (gated)"
        /// Started by a tap on a control whose purpose is that measurement, or by a workout or
        /// breathing session the person started (102b).
        case userInitiated = "user-initiated"
        /// Inside a history drain, whose automatic runs are already held by decision 60.
        case insideGatedDrain = "inside a gated drain"
        /// The live enter itself, reached only through `startMonitoring`, whose callers are classified.
        case liveEnter = "live enter (callers classified)"
        /// The declaration, not a call.
        case declaration = "declaration"
        /// Developer probes behind the Debug card.
        case debugOnly = "debug-only"
    }

    struct Site: Hashable {
        let file: String
        let function: String
        let call: String
    }

    /// `setLiveMode(` and `probeActivityChannels(` are here because each writes `Command.fetch` from a
    /// function another file could reach (102i-2): `setLiveMode` is now private, the probe is a Debug tool.
    static let calls = ["Command.fetch", "keepaliveCommand(", "startMonitoring(", "startLiveMonitoring(",
                        "setLiveMode(", "probeActivityChannels("]

    /// file + enclosing function + call → (count, kind).
    static let classified: [Site: (Int, Kind)] = [
        Site(file: "BLE/RingSession.swift", function: "probeActivityChannels", call: "Command.fetch"): (1, .debugOnly),
        Site(file: "BLE/RingSession.swift", function: "probeActivityChannels", call: "probeActivityChannels("): (1, .declaration),
        Site(file: "Observability/RingDebugToolsSection.swift", function: "activityProbeRow", call: "probeActivityChannels("): (1, .debugOnly),
        Site(file: "BLE/RingSession.swift", function: "setLiveMode", call: "setLiveMode("): (1, .declaration),
        Site(file: "BLE/RingSession.swift", function: "startMonitoring", call: "setLiveMode("): (1, .liveEnter),
        Site(file: "BLE/RingPointerQuiet.swift", function: "keepaliveCommand", call: "keepaliveCommand("): (2, .automaticGated),
        Site(file: "BLE/RingSession.swift", function: "startLiveMonitoring", call: "Command.fetch"): (2, .liveEnter),
        Site(file: "BLE/RingSession.swift", function: "startLiveMonitoring", call: "startLiveMonitoring("): (1, .declaration),
        Site(file: "BLE/RingSession.swift", function: "startKeepalive", call: "keepaliveCommand("): (1, .automaticGated),
        Site(file: "BLE/RingSession.swift", function: "autoMeasureOnce", call: "startMonitoring("): (1, .automaticGated),
        Site(file: "BLE/RingSession.swift", function: "startMonitoring", call: "startMonitoring("): (1, .declaration),
        Site(file: "BLE/RingSession.swift", function: "startMonitoring", call: "startLiveMonitoring("): (2, .liveEnter),
        Site(file: "BLE/RingSession.swift", function: "beginWorkoutHR", call: "startMonitoring("): (1, .userInitiated),
        Site(file: "BLE/RingSession.swift", function: "fallBackToLivePoll", call: "startMonitoring("): (1, .userInitiated),
        Site(file: "BLE/RingSession.swift", function: "awaitIdleDescriptor", call: "Command.fetch"): (1, .userInitiated),
        Site(file: "BLE/RingSession.swift", function: "rearmUserMeasure", call: "Command.fetch"): (1, .userInitiated),
        Site(file: "BLE/RingSession.swift", function: "setLiveMode", call: "Command.fetch"): (1, .liveEnter),
        Site(file: "BLE/RingSession.swift", function: "drainChannel", call: "Command.fetch"): (2, .insideGatedDrain),
        Site(file: "BLE/RingSession.swift", function: "captureProbeChannel", call: "Command.fetch"): (1, .debugOnly),
        Site(file: "BLE/RingSession.swift", function: "maybeRequestDeviceStatusRefresh", call: "Command.fetch"): (3, .automaticGated),
        // Decision 103c: the sleep-backlog ask. `SleepBacklogDriver` asks `BacklogLink.holdsAutomaticAsk`
        // before every automatic one (a manual Sync's own asks are not floored, as on master).
        Site(file: "BLE/RingSession.swift", function: "backlogAsk", call: "Command.fetch"): (1, .automaticGated),
        // Decision 124: the background workout pass. `startWorkoutPassIfOwed` asks the hold first.
        Site(file: "BLE/RingSession.swift", function: "readSportChannel", call: "Command.fetch"): (1, .automaticGated),
        Site(file: "BLE/RingSession.swift", function: "maybeProbeSmartAlarmHR", call: "startMonitoring("): (1, .automaticGated),
        Site(file: "BLE/RingScanner.swift", function: "captureForBackground", call: "startMonitoring("): (1, .automaticGated),
        Site(file: "Wearable/AutoLiveHeartRateOnOpen.swift", function: "startMeasure", call: "startMonitoring("): (1, .automaticGated),
        Site(file: "Breathing/BreathingSessionView.swift", function: "startHeartRate", call: "startMonitoring("): (1, .userInitiated),
        Site(file: "Breathing/BreathingSessionView.swift", function: "restartHeartRateIfEnded", call: "startMonitoring("): (1, .userInitiated),
        Site(file: "Dashboard/VitalMeasureCard.swift", function: "measureButton", call: "startMonitoring("): (1, .userInitiated),
    ]

    /// For each automatic site: the file, the function, and the code lines (trimmed, consecutive, blank and
    /// comment lines skipped) that function must hold, exactly. Each site is reduced to one call into a
    /// tested decision (`RingPointerQuiet` → `PointerWalkGate`), so an exact line also rejects a bypass
    /// appended to it. (`RingAutoLiveDriver.automaticStartHeld` shares its name with the protocol
    /// requirement, so `RingOpenLiveReadQuietTests` pins it by its whole line instead.)
    static let gates: [(file: String, function: String, lines: [String])] = [
        ("BLE/RingSession.swift", "startKeepalive", [
            "if !self.evaluatePeriodicDrain(trigger: nil) {",
            "self.write(self.pointerQuiet.keepaliveCommand(inSleepWindow: self.isInSleepWindow))",
            "}",
        ]),
        ("BLE/RingSession.swift", "maybeRequestDeviceStatusRefresh", [
            "switch pointerQuiet.statusRefresh(link: linkState(syncing: syncing), inSleepWindow: isInSleepWindow) {",
            "case .request:",
            "break",
            "case .waitNotReady:",
            "return",
            "case .deferBusy:",
        ]),
        ("BLE/RingSession.swift", "idleForAutoMeasure", [
            "private var idleForAutoMeasure: Bool {",
            "pointerQuiet.autoMeasureMayStart(link: linkState(syncing: syncTask != nil), inSleepWindow: isInSleepWindow)",
            "}",
        ]),
        ("BLE/RingSession.swift", "autoMeasureOnce", ["guard idleForAutoMeasure else { return nil }"]),
        ("BLE/RingSession.swift", "startAutoMeasure", ["if Self.autoMeasureEnabled, self.idleForAutoMeasure, !self.skipAutoMeasureProbe {"]),
        ("BLE/RingSession.swift", "linkState", [
            "PointerWalkGate.LinkState(ready: ready, syncing: syncing, monitoring: monitoring, livePreparing: livePreparing,",
            "workoutHolding: workoutHolding, calibrationCapturing: calibrationCapturing)",
            "}",
        ]),
        ("BLE/RingSession.swift", "backgroundStepAfterDrain", [
            "pointerQuiet.backgroundStep(syncing: syncing, allowLivePoll: allowLivePoll, startedLiveRead: startedLiveRead,",
            "inSleepWindow: isInSleepWindow)",
            "}",
        ]),
        ("BLE/RingScanner.swift", "captureForBackground", [
            "switch session.backgroundStepAfterDrain(allowLivePoll: allowLivePoll, startedLiveRead: startedLiveRead) {",
            "case .wait:",
            "break",
            "case .exitDrained:",
            "break poll",
            "case .exitQuiet:",
            "break poll",
            "case .startLiveRead:",
            "session.startMonitoring(mode: .hr, userInitiated: false, quickLiveRead: true)",
            "startedLiveRead = true",
            "}",
        ]),
        ("Wearable/AutoLiveHeartRateOnOpen.swift", "evaluate", ["guard !driver.automaticStartHeld() else { return }"]),
        ("BLE/RingSession.swift", "holdsAutomaticPointerWalk", [
            "pointerQuiet.holds(emitter, inSleepWindow: isInSleepWindow)",
            "}",
        ]),
        // Decision 103c: `SleepBacklogDriver` asks this before every automatic backlog ask.
        ("BLE/RingSession.swift", "holdsAutomaticAsk", [
            "func holdsAutomaticAsk() -> Bool { session.holdsAutomaticPointerWalk(.keepalive) }",
        ]),
        ("BLE/RingSession.swift", "maybeProbeSmartAlarmHR", [
            "guard pointerQuiet.autoMeasureMayStart(link: linkState(syncing: syncTask != nil || syncing), inSleepWindow: isInSleepWindow) else { return }",
        ]),
    ]

    /// The function's code lines: trimmed, without blank (or stripped-comment) lines.
    static func codeLines(_ body: String) -> [String] {
        body.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// Whether `lines` appear consecutively in `body`'s code lines.
    static func holdsSequence(_ lines: [String], in body: String) -> Bool {
        let code = codeLines(body)
        guard code.count >= lines.count else { return false }
        return (0...(code.count - lines.count)).contains { Array(code[$0..<($0 + lines.count)]) == lines }
    }

    /// `ios/OpenCircuit`.
    static var appRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("OpenCircuit")
    }

    /// Every app-side Swift tree outside the Kit.
    static var scannedRoots: [URL] {
        let ios = appRoot.deletingLastPathComponent()
        return ["OpenCircuit", "Shared", "ScoresShared", "ScoresWidget", "WorkoutWidget"]
            .map { ios.appendingPathComponent($0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Drops every line whose first non-blank characters are `//` (doc comments included).
    static func stripComments(_ source: String) -> String {
        source.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces).hasPrefix("//") ? "" : $0 }
            .joined(separator: "\n")
    }

    private static let declaration = try! NSRegularExpression(
        pattern: #"^\s*(?:(?:@[A-Za-z]+(?:\([^)]*\))?|private(?:\(set\))?|fileprivate|internal|public|open|static|class|override|final|nonisolated|mutating|lazy)\s+)*(?:func|var)\s+([A-Za-z_][A-Za-z0-9_]*)\b"#)

    static func declaredName(_ line: String) -> String? {
        let range = NSRange(line.startIndex..., in: line)
        guard let m = declaration.firstMatch(in: line, range: range), let r = Range(m.range(at: 1), in: line) else { return nil }
        return String(line[r])
    }

    /// The text of `name`'s first body (from its declaration line to the brace that closes it).
    static func body(of name: String, in source: String) -> String? {
        let lines = source.components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: { declaredName($0) == name }) else { return nil }
        var depth = 0
        var opened = false
        var out: [String] = []
        for line in lines[start...] {
            out.append(line)
            for ch in line {
                if ch == "{" { depth += 1; opened = true }
                if ch == "}" { depth -= 1 }
            }
            if opened && depth <= 0 { break }
        }
        return opened ? out.joined(separator: "\n") : nil
    }

    /// Every match of `calls` in `source` (comments already stripped), named by its enclosing
    /// function: the innermost `func`/`var` whose opening brace is still open at the match, or the
    /// declaration the match sits on before its brace (a multi-line signature's `{` comes later).
    static func matches(in source: String) -> [(function: String, call: String)] {
        var out: [(function: String, call: String)] = []
        var stack: [String?] = []
        var pending: String?
        let patterns = calls.map { Array($0) }
        for line in source.components(separatedBy: "\n") {
            if let name = declaredName(line) { pending = name }
            let chars = Array(line)
            var i = 0
            while i < chars.count {
                let ch = chars[i]
                if ch == "{" {
                    stack.append(pending)
                    pending = nil
                } else if ch == "}" {
                    _ = stack.popLast()
                } else if let p = patterns.first(where: { chars[i...].starts(with: $0) }),
                          // `startMonitoring(` must not match inside `startLiveMonitoring(`.
                          !(String(p) == "startMonitoring(" && i > 0 && chars[i - 1].isLetter) {
                    let enclosing = pending ?? stack.reversed().compactMap { $0 }.first ?? "<top level>"
                    out.append((enclosing, String(p)))
                    i += p.count
                    continue
                }
                i += 1
            }
            // A declaration without a body on this line keeps waiting only while its signature runs on.
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if pending != nil, !(trimmed.hasSuffix(",") || trimmed.hasSuffix("(")) { pending = nil }
        }
        return out
    }

    /// Every matched site in the scanned trees, counted.
    static func scan() throws -> [Site: Int] {
        var found: [Site: Int] = [:]
        let ios = appRoot.deletingLastPathComponent().standardizedFileURL.path
        for root in scannedRoots {
            guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in walker where url.pathExtension == "swift" {
                let source = stripComments(try String(contentsOf: url, encoding: .utf8))
                var rel = String(url.standardizedFileURL.path.dropFirst(ios.count + 1))
                if rel.hasPrefix("OpenCircuit/") { rel = String(rel.dropFirst("OpenCircuit/".count)) }
                for m in matches(in: source) {
                    found[Site(file: rel, function: m.function, call: m.call), default: 0] += 1
                }
            }
        }
        return found
    }
}

final class PointerWalkTripwireTests: XCTestCase {

    func testEveryPointerWalkingSiteInTheAppIsClassified() throws {
        let found = try PointerWalkTripwire.scan()
        XCTAssertFalse(found.isEmpty, "the scan found no source; check the path")
        for (site, count) in found {
            guard let (expected, kind) = PointerWalkTripwire.classified[site] else {
                XCTFail("unclassified pointer walker: \(site.file) \(site.function) `\(site.call)` ×\(count). Classify it in"
                        + " PointerWalkTripwire (decision 102a): automatic ones must ask RingPointerQuiet's decision.")
                continue
            }
            XCTAssertEqual(count, expected, "\(site.file) \(site.function) `\(site.call)` (\(kind.rawValue))")
        }
        for site in PointerWalkTripwire.classified.keys where found[site] == nil {
            XCTFail("classified site no longer found: \(site.file) \(site.function) `\(site.call)`")
        }
    }

    func testEveryAutomaticSiteAsksTheGate() throws {
        for (file, function, lines) in PointerWalkTripwire.gates {
            let source = PointerWalkTripwire.stripComments(
                try String(contentsOf: PointerWalkTripwire.appRoot.appendingPathComponent(file), encoding: .utf8))
            let body = try XCTUnwrap(PointerWalkTripwire.body(of: function, in: source), "\(file) \(function)")
            XCTAssertTrue(PointerWalkTripwire.holdsSequence(lines, in: body),
                          "\(file) \(function) must hold, exactly: \(lines.joined(separator: " / "))")
        }
    }

    /// 102i-2: a function in `RingSession` that writes `Command.fetch` is either `private` (so only
    /// classified code in that file can call it) or its own call text is scanned (so every caller, in
    /// any file, is classified).
    func testEveryFetchWriterIsPrivateOrHasItsCallersScanned() throws {
        let file = "BLE/RingSession.swift"
        let source = PointerWalkTripwire.stripComments(
            try String(contentsOf: PointerWalkTripwire.appRoot.appendingPathComponent(file), encoding: .utf8))
        let lines = source.components(separatedBy: "\n")
        let writers = Set(PointerWalkTripwire.classified.keys.filter { $0.file == file && $0.call == "Command.fetch" }.map(\.function))
        XCTAssertFalse(writers.isEmpty)
        for name in writers {
            let decl = try XCTUnwrap(lines.first { PointerWalkTripwire.declaredName($0) == name }, name)
            let isPrivate = decl.contains("private func") || decl.contains("fileprivate func")
            XCTAssertTrue(isPrivate || PointerWalkTripwire.calls.contains(name + "("),
                          "\(name) writes Command.fetch and is reachable from other files: make it private or scan `\(name)(`")
        }
    }

    func testTheExactLinePinRejectsABypassAppendedToIt() {
        let body = """
        private var idleForAutoMeasure: Bool {
            pointerQuiet.autoMeasureMayStart(link: linkState(syncing: syncTask != nil), inSleepWindow: isInSleepWindow)
                || (ready && !monitoring && syncTask == nil && !isInSleepWindow)
        }
        """
        let pin = PointerWalkTripwire.gates.first { $0.function == "idleForAutoMeasure" }!.lines
        XCTAssertFalse(PointerWalkTripwire.holdsSequence(pin, in: body))
    }

    /// A Measure tap, a workout, breathing, a drain or a probe never asks the floor (102b): a Measure
    /// tap at 03:00 still starts, and a manual sync still drains.
    func testNothingTheFloorLeavesAloneAsksIt() throws {
        let untouched = PointerWalkTripwire.classified.filter { $0.value.1 != .automaticGated }.keys
        for site in Set(untouched.map { "\($0.file)|\($0.function)" }) {
            let parts = site.split(separator: "|").map(String.init)
            let source = PointerWalkTripwire.stripComments(
                try String(contentsOf: PointerWalkTripwire.appRoot.appendingPathComponent(parts[0]), encoding: .utf8))
            let body = try XCTUnwrap(PointerWalkTripwire.body(of: parts[1], in: source), site)
            XCTAssertFalse(body.contains("holdsAutomaticPointerWalk"), "\(site) is not automatic and must not be held")
            XCTAssertFalse(body.contains("idleForAutoMeasure"), "\(site) is not automatic and must not be held")
        }
    }

    func testTheScanSeesThroughCommentsAndNamesTheEnclosingFunction() {
        let source = PointerWalkTripwire.stripComments("""
        // write(Command.fetch) in a comment
        func outer(a: Int,
                   b: Int) {
            /// Command.fetch
            func local() { x() }
            Task {
                write(Command.fetch)
            }
            startLiveMonitoring(quickLiveRead: true)
        }
        protocol P { func required() }
        var computed: Bool { startMonitoring(mode: .hr) }
        """)
        let found = PointerWalkTripwire.matches(in: source)
        XCTAssertEqual(found.map { "\($0.function) \($0.call)" },
                       ["outer Command.fetch", "outer startLiveMonitoring(", "computed startMonitoring("])
    }
}
