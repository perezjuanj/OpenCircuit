import SwiftUI
import XCTest
import OpenCircuitKit
@testable import OpenCircuit

// #292, decision 102: every AUTOMATIC ring request that can walk the history pointer answers to the
// sleep window OR the overnight clock floor. A `RingSession` needs a real `CBPeripheral`, so these
// drive `RingPointerQuiet` (the one call each emitter makes, `holdsAutomaticPointerWalk`) with a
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
        PointerWalkGate.keepaliveCommand(held: quiet.holds(.keepalive, inSleepWindow: inSleepWindow))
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
    func automaticStartHeld() -> Bool { quiet.holds(.openLiveRead, inSleepWindow: inSleepWindow) }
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
        XCTAssertTrue(source.contains("func automaticStartHeld() -> Bool { session.holdsAutomaticPointerWalk(.openLiveRead) }"))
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
        /// Automatic: held by `holdsAutomaticPointerWalk` (102a).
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

    static let calls = ["Command.fetch", "keepaliveCommand(", "startMonitoring(", "startLiveMonitoring("]

    /// file + enclosing function + call → (count, kind).
    static let classified: [Site: (Int, Kind)] = [
        Site(file: "BLE/RingSession.swift", function: "probeActivityChannels", call: "Command.fetch"): (1, .debugOnly),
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
        Site(file: "BLE/RingScanner.swift", function: "captureForBackground", call: "startMonitoring("): (1, .automaticGated),
        Site(file: "Wearable/AutoLiveHeartRateOnOpen.swift", function: "startMeasure", call: "startMonitoring("): (1, .automaticGated),
        Site(file: "Breathing/BreathingSessionView.swift", function: "startHeartRate", call: "startMonitoring("): (1, .userInitiated),
        Site(file: "Breathing/BreathingSessionView.swift", function: "restartHeartRateIfEnded", call: "startMonitoring("): (1, .userInitiated),
        Site(file: "Dashboard/VitalMeasureCard.swift", function: "measureButton", call: "startMonitoring("): (1, .userInitiated),
    ]

    /// For each automatic site: the file, the function, and the gate text that function must hold.
    /// (`RingAutoLiveDriver.automaticStartHeld` shares its name with the protocol requirement, so
    /// `RingOpenLiveReadQuietTests` pins it by its whole line instead.)
    static let gates: [(file: String, function: String, gate: String)] = [
        ("BLE/RingSession.swift", "startKeepalive",
         "PointerWalkGate.keepaliveCommand(held: self.holdsAutomaticPointerWalk(.keepalive))"),
        ("BLE/RingSession.swift", "maybeRequestDeviceStatusRefresh", "guard !holdsAutomaticPointerWalk(.deviceStatusRefresh) else"),
        ("BLE/RingSession.swift", "idleForAutoMeasure", "&& !holdsAutomaticPointerWalk(.autoMeasure)"),
        ("BLE/RingSession.swift", "autoMeasureOnce", "guard idleForAutoMeasure else"),
        ("BLE/RingSession.swift", "startAutoMeasure", "self.idleForAutoMeasure"),
        ("BLE/RingScanner.swift", "captureForBackground", "if session.holdsAutomaticPointerWalk(.backgroundLiveRead) { break }"),
        ("Wearable/AutoLiveHeartRateOnOpen.swift", "evaluate", "guard !driver.automaticStartHeld() else { return }"),
        ("BLE/RingSession.swift", "holdsAutomaticPointerWalk", "pointerQuiet.holds(emitter, inSleepWindow: isInSleepWindow)"),
        ("BLE/RingSession.swift", "holdsAutomaticAsk", "session.holdsAutomaticPointerWalk(.keepalive)"),
    ]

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
                        + " PointerWalkTripwire (decision 102a): automatic ones must hold on holdsAutomaticPointerWalk.")
                continue
            }
            XCTAssertEqual(count, expected, "\(site.file) \(site.function) `\(site.call)` (\(kind.rawValue))")
        }
        for site in PointerWalkTripwire.classified.keys where found[site] == nil {
            XCTFail("classified site no longer found: \(site.file) \(site.function) `\(site.call)`")
        }
    }

    func testEveryAutomaticSiteAsksTheGate() throws {
        for (file, function, gate) in PointerWalkTripwire.gates {
            let source = PointerWalkTripwire.stripComments(
                try String(contentsOf: PointerWalkTripwire.appRoot.appendingPathComponent(file), encoding: .utf8))
            let body = try XCTUnwrap(PointerWalkTripwire.body(of: function, in: source), "\(file) \(function)")
            XCTAssertTrue(body.contains(gate), "\(file) \(function) must hold on `\(gate)`")
        }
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
