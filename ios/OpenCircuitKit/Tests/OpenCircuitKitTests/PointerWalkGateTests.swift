import XCTest
@testable import OpenCircuitKit

/// Decision 102: every AUTOMATIC request that can walk the ring's one resume pointer answers to the
/// session's sleep window OR the overnight clock floor, not the window alone. Every fixture is
/// synthetic: rounded clock times, invented windows and walks, all before the test runs.
final class PointerWalkGateTests: XCTestCase {

    private var utc: Calendar = {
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

    /// The gate as an app site asks it: the window says awake, the clock decides.
    private func holdsAwake(_ now: String, walk: String? = nil) -> Bool {
        let clock = OvernightQuiet.suppressAutomaticHistoryOpen(now: at(now), morningWalkAt: walk.map(at), calendar: utc)
        return PointerWalkGate.holds(inSleepWindow: false, clockQuiet: clock)
    }

    // MARK: - The rule (102a)

    func testTheGateIsTheWindowOrTheFloor() {
        XCTAssertFalse(PointerWalkGate.holds(inSleepWindow: false, clockQuiet: false))
        XCTAssertTrue(PointerWalkGate.holds(inSleepWindow: false, clockQuiet: true))
        XCTAssertTrue(PointerWalkGate.holds(inSleepWindow: true, clockQuiet: false))
        XCTAssertTrue(PointerWalkGate.holds(inSleepWindow: true, clockQuiet: true))
    }

    func testOnlyAFloorHoldIsTheFloorsOwn() {
        XCTAssertFalse(PointerWalkGate.heldByFloorOnly(inSleepWindow: false, clockQuiet: false))
        XCTAssertTrue(PointerWalkGate.heldByFloorOnly(inSleepWindow: false, clockQuiet: true))
        XCTAssertFalse(PointerWalkGate.heldByFloorOnly(inSleepWindow: true, clockQuiet: false))
        XCTAssertFalse(PointerWalkGate.heldByFloorOnly(inSleepWindow: true, clockQuiet: true),
                       "the window would have held it anyway")
    }

    func testTheKeepaliveKeepsTheLinkWarmWithoutWalkingWhileHeld() {
        XCTAssertEqual(PointerWalkGate.keepaliveCommand(held: true), Command.statusQuery)
        XCTAssertEqual(PointerWalkGate.keepaliveCommand(held: false), Command.fetch)
        XCTAssertEqual(PointerWalkGate.keepaliveCommand(held: true), [0xD0, 0x00, 0x00])
        XCTAssertEqual(PointerWalkGate.keepaliveCommand(held: false), [0x07, 0x00, 0x00])
    }

    // MARK: - Each emitter's whole decision (102i-3)

    private let idle = PointerWalkGate.LinkState(ready: true, syncing: false, monitoring: false, livePreparing: false,
                                                 workoutHolding: false, calibrationCapturing: false)

    /// Every busy flag on its own, each a link some other owner holds.
    private var busyLinks: [PointerWalkGate.LinkState] {
        var out: [PointerWalkGate.LinkState] = []
        for keyPath in [\PointerWalkGate.LinkState.syncing, \.monitoring, \.livePreparing, \.workoutHolding,
                        \.calibrationCapturing] {
            var l = idle
            l[keyPath: keyPath] = true
            out.append(l)
        }
        return out
    }

    func testTheKeepaliveDecisionAsksTheWindowAndTheFloor() {
        XCTAssertEqual(PointerWalkGate.keepaliveCommand(inSleepWindow: false, clockQuiet: true), Command.statusQuery,
                       "the floor holds what the window lets through")
        XCTAssertEqual(PointerWalkGate.keepaliveCommand(inSleepWindow: true, clockQuiet: false), Command.statusQuery)
        XCTAssertEqual(PointerWalkGate.keepaliveCommand(inSleepWindow: true, clockQuiet: true), Command.statusQuery)
        XCTAssertEqual(PointerWalkGate.keepaliveCommand(inSleepWindow: false, clockQuiet: false), Command.fetch)
    }

    func testTheStatusRefreshDecision() {
        XCTAssertEqual(PointerWalkGate.statusRefresh(link: idle, inSleepWindow: false, clockQuiet: false), .request)
        XCTAssertEqual(PointerWalkGate.statusRefresh(link: idle, inSleepWindow: false, clockQuiet: true), .deferHeld)
        XCTAssertEqual(PointerWalkGate.statusRefresh(link: idle, inSleepWindow: true, clockQuiet: false), .deferHeld)
        for link in busyLinks {
            for (w, c) in [(false, false), (false, true), (true, false)] {
                XCTAssertEqual(PointerWalkGate.statusRefresh(link: link, inSleepWindow: w, clockQuiet: c), .deferBusy,
                               "\(link): busy is answered before the gate")
            }
        }
        var down = idle
        down.ready = false
        XCTAssertEqual(PointerWalkGate.statusRefresh(link: down, inSleepWindow: false, clockQuiet: false), .waitNotReady)
        XCTAssertTrue(PointerWalkGate.StatusRefreshAction.deferHeld.askedGate)
        XCTAssertTrue(PointerWalkGate.StatusRefreshAction.request.askedGate)
        XCTAssertFalse(PointerWalkGate.StatusRefreshAction.deferBusy.askedGate)
        XCTAssertFalse(PointerWalkGate.StatusRefreshAction.waitNotReady.askedGate)
    }

    func testTheAutoMeasureDecision() {
        XCTAssertTrue(PointerWalkGate.autoMeasureMayStart(link: idle, inSleepWindow: false, clockQuiet: false))
        XCTAssertFalse(PointerWalkGate.autoMeasureMayStart(link: idle, inSleepWindow: false, clockQuiet: true))
        XCTAssertFalse(PointerWalkGate.autoMeasureMayStart(link: idle, inSleepWindow: true, clockQuiet: false))
        for link in busyLinks {
            XCTAssertFalse(PointerWalkGate.autoMeasureMayStart(link: link, inSleepWindow: false, clockQuiet: false), "\(link)")
        }
        var down = idle
        down.ready = false
        XCTAssertFalse(PointerWalkGate.autoMeasureMayStart(link: down, inSleepWindow: false, clockQuiet: false))
    }

    func testTheBackgroundStepDecision() {
        func step(syncing: Bool = false, allowLivePoll: Bool = true, started: Bool = false,
                  window: Bool = false, clock: Bool = false) -> PointerWalkGate.BackgroundStep {
            PointerWalkGate.backgroundStep(syncing: syncing, allowLivePoll: allowLivePoll, startedLiveRead: started,
                                           inSleepWindow: window, clockQuiet: clock)
        }
        XCTAssertEqual(step(), .startLiveRead)
        XCTAssertEqual(step(clock: true), .exitQuiet, "the floor holds what the window lets through")
        XCTAssertEqual(step(window: true), .exitQuiet)
        XCTAssertEqual(step(syncing: true), .wait, "the drain is still running")
        XCTAssertEqual(step(syncing: true, clock: true), .wait)
        XCTAssertEqual(step(allowLivePoll: false), .exitDrained, "a short window never polls")
        XCTAssertEqual(step(allowLivePoll: false, clock: true), .exitDrained)
        XCTAssertEqual(step(started: true), .wait, "the live read already runs")
        XCTAssertEqual(step(started: true, clock: true), .wait)
        XCTAssertTrue(PointerWalkGate.BackgroundStep.exitQuiet.askedGate)
        XCTAssertTrue(PointerWalkGate.BackgroundStep.startLiveRead.askedGate)
        XCTAssertFalse(PointerWalkGate.BackgroundStep.wait.askedGate)
        XCTAssertFalse(PointerWalkGate.BackgroundStep.exitDrained.askedGate)
    }

    func testTheOpenLiveReadDecision() {
        XCTAssertFalse(PointerWalkGate.openLiveReadHeld(inSleepWindow: false, clockQuiet: false))
        XCTAssertTrue(PointerWalkGate.openLiveReadHeld(inSleepWindow: false, clockQuiet: true))
        XCTAssertTrue(PointerWalkGate.openLiveReadHeld(inSleepWindow: true, clockQuiet: false))
    }

    // MARK: - Clock boundaries with the window reading awake

    func testEveningBeforeNineIsLeftToTheWindow() {
        XCTAssertFalse(holdsAwake("10-06 20:59"))
    }

    func testFromNineToSevenAnAwakeWindowIsHeld() {
        XCTAssertTrue(holdsAwake("10-06 21:00"))
        XCTAssertTrue(holdsAwake("10-07 03:00"))
        XCTAssertTrue(holdsAwake("10-07 06:59"))
        XCTAssertTrue(holdsAwake("10-07 06:59", walk: "10-07 06:30"), "a walk before seven is still the night")
    }

    func testTheLieInHoldsUntilAWalk() {
        XCTAssertTrue(holdsAwake("10-07 07:00"))
        XCTAssertTrue(holdsAwake("10-07 07:30"))
        XCTAssertTrue(holdsAwake("10-07 10:59"))
        XCTAssertFalse(holdsAwake("10-07 07:00", walk: "10-07 07:00"))
        XCTAssertFalse(holdsAwake("10-07 07:30", walk: "10-07 07:20"))
        XCTAssertFalse(holdsAwake("10-07 10:59", walk: "10-07 07:20"))
    }

    func testAStaleWalkDoesNotReleaseTheLieIn() {
        XCTAssertTrue(holdsAwake("10-07 08:30", walk: "10-06 08:00"), "yesterday's walk")
        XCTAssertTrue(holdsAwake("10-07 08:30", walk: "10-07 06:50"), "a walk before 07:00")
        XCTAssertTrue(holdsAwake("10-07 08:30", walk: "10-07 09:00"), "a walk after now")
    }

    func testFromElevenAnAwakeWindowWalksAsBefore() {
        XCTAssertFalse(holdsAwake("10-07 11:00"))
        XCTAssertFalse(holdsAwake("10-07 12:00"))
        XCTAssertFalse(holdsAwake("10-07 12:00", walk: "10-06 08:00"))
    }

    func testTheWindowStillHoldsByDay() {
        let clock = OvernightQuiet.suppressAutomaticHistoryOpen(now: at("10-07 12:00"), morningWalkAt: nil, calendar: utc)
        XCTAssertFalse(clock)
        XCTAssertTrue(PointerWalkGate.holds(inSleepWindow: true, clockQuiet: clock))
    }

    // MARK: - The window reads awake mid-sleep; the floor holds

    func testAPoisonedLearnedWindowWithAWalkLatchIsHeldAtThree() {
        // A learner pulled early by mis-staged nights: 20:00 → 02:30, so the earliest wake is 01:00 and
        // the +6 h ceiling 07:00. A short walk at 02:00 set the latch. At 03:00 the window reads awake.
        let now = at("10-07 03:00")
        let poisoned = DateInterval(start: at("10-06 20:00"), end: at("10-07 02:30"))
        let inWindow = SleepWindowGate.isInSleepWindow(now: now, nightWindow: poisoned, isExplicit: false,
                                                       morningWakeConfirmedAt: at("10-07 02:00"), fallback: { nil })
        XCTAssertFalse(inWindow, "precondition: the window alone lets an automatic 0x07 through")
        let clock = OvernightQuiet.suppressAutomaticHistoryOpen(now: now, morningWalkAt: nil, calendar: utc)
        XCTAssertTrue(PointerWalkGate.holds(inSleepWindow: inWindow, clockQuiet: clock))
        XCTAssertEqual(PointerWalkGate.keepaliveCommand(held: PointerWalkGate.holds(inSleepWindow: inWindow, clockQuiet: clock)),
                       Command.statusQuery)
    }

    func testANilWindowWithNoFallbackIsHeldOvernight() {
        let now = at("10-07 03:00")
        let inWindow = SleepWindowGate.isInSleepWindow(now: now, nightWindow: nil, isExplicit: false,
                                                       morningWakeConfirmedAt: nil, fallback: { nil })
        XCTAssertFalse(inWindow)
        XCTAssertTrue(holdsAwake("10-07 03:00"))
    }

    // MARK: - pointer-quiet breadcrumbs (102d)

    func testAFloorHoldLogsOnceAtItsStartAndOnceAtItsEndWithTheCount() {
        var holds = PointerQuietHolds()
        XCTAssertEqual(holds.record(.keepalive, inSleepWindow: false, clockQuiet: true, lieIn: false),
                       "hold keepalive floor=overnight")
        for _ in 0..<9 {
            XCTAssertNil(holds.record(.keepalive, inSleepWindow: false, clockQuiet: true, lieIn: false),
                         "never one line per keepalive tick")
        }
        XCTAssertEqual(holds.heldCount(.keepalive), 10)
        XCTAssertEqual(holds.record(.keepalive, inSleepWindow: false, clockQuiet: false, lieIn: false),
                       "end keepalive held=10 by=release")
        XCTAssertNil(holds.record(.keepalive, inSleepWindow: false, clockQuiet: false, lieIn: false))
        XCTAssertEqual(holds.heldCount(.keepalive), 0)
    }

    func testTheWindowTakingOverEndsTheFloorsHold() {
        var holds = PointerQuietHolds()
        XCTAssertNil(holds.record(.autoMeasure, inSleepWindow: true, clockQuiet: true, lieIn: false),
                     "the window alone holds it: not the floor's hold")
        XCTAssertEqual(holds.record(.autoMeasure, inSleepWindow: false, clockQuiet: true, lieIn: true),
                       "hold auto-measure floor=lie-in")
        XCTAssertEqual(holds.record(.autoMeasure, inSleepWindow: true, clockQuiet: true, lieIn: true),
                       "end auto-measure held=1 by=window")
    }

    func testEachEmitterKindKeepsItsOwnHold() {
        var holds = PointerQuietHolds()
        for emitter in PointerWalkGate.Emitter.allCases {
            XCTAssertEqual(holds.record(emitter, inSleepWindow: false, clockQuiet: true, lieIn: false),
                           "hold \(emitter.rawValue) floor=overnight")
        }
        XCTAssertNil(holds.record(.deviceStatusRefresh, inSleepWindow: false, clockQuiet: true, lieIn: false))
        XCTAssertEqual(holds.heldCount(.deviceStatusRefresh), 2)
        XCTAssertEqual(holds.heldCount(.backgroundLiveRead), 1)
    }

    func testHoldsSurviveARelaunch() throws {
        var holds = PointerQuietHolds()
        _ = holds.record(.openLiveRead, inSleepWindow: false, clockQuiet: true, lieIn: false)
        _ = holds.record(.openLiveRead, inSleepWindow: false, clockQuiet: true, lieIn: false)
        var restored = try JSONDecoder().decode(PointerQuietHolds.self, from: JSONEncoder().encode(holds))
        XCTAssertNil(restored.record(.openLiveRead, inSleepWindow: false, clockQuiet: true, lieIn: false),
                     "a new session inside the same hold does not log a second start")
        XCTAssertEqual(restored.record(.openLiveRead, inSleepWindow: false, clockQuiet: false, lieIn: false),
                       "end open-live-read held=3 by=release")
    }

    func testEmitterNamesAreStable() {
        XCTAssertEqual(PointerWalkGate.Emitter.allCases.map(\.rawValue),
                       ["keepalive", "status-refresh", "auto-measure", "background-live-read", "open-live-read"])
    }
}

/// 102d's `sleep-window:` breadcrumb: `SleepWindowGate.resolve` names the branch `isInSleepWindow` took.
final class SleepWindowBranchTests: XCTestCase {

    /// 22:00 UTC on a past October evening.
    private let t0: Date = {
        var c = DateComponents(year: 2026, month: 10, day: 6, hour: 22)
        c.timeZone = TimeZone(identifier: "UTC")
        return Calendar(identifier: .gregorian).date(from: c)!
    }()
    private func h(_ hours: Double) -> Date { t0.addingTimeInterval(hours * 3600) }
    /// A learned window 0 h → 9.5 h: earliest wake at 8 h, ceiling at 14 h.
    private var learned: DateInterval { DateInterval(start: h(0), end: h(9.5)) }

    private func branch(_ now: Date, window: DateInterval?, explicit: Bool = false, latch: Date? = nil,
                        fallback: DateInterval? = nil) -> SleepWindowGate.Branch {
        SleepWindowGate.resolve(now: now, nightWindow: window, isExplicit: explicit,
                                morningWakeConfirmedAt: latch, fallback: { fallback }).branch
    }

    func testEveryBranchIsNamed() {
        let explicit = DateInterval(start: h(0), end: h(8))
        XCTAssertEqual(branch(h(4), window: explicit, explicit: true), .explicitIn)
        XCTAssertEqual(branch(h(9), window: explicit, explicit: true), .explicitOut)
        XCTAssertEqual(branch(h(1), window: DateInterval(start: h(0), end: h(1))), .learnedTrimmedAway)
        XCTAssertEqual(branch(h(-1), window: learned), .learnedBeforeStart)
        XCTAssertEqual(branch(h(4), window: learned), .learnedDeepNight)
        XCTAssertEqual(branch(h(9), window: learned), .learnedPastEarliestWakeHeld)
        XCTAssertEqual(branch(h(9), window: learned, latch: h(8.5)), .learnedWalkLatch)
        XCTAssertEqual(branch(h(14), window: learned), .learnedCeiling)
        XCTAssertEqual(branch(h(4), window: nil, fallback: learned), .fallbackIn)
        XCTAssertEqual(branch(h(12), window: nil, fallback: learned), .fallbackOut)
        XCTAssertEqual(branch(h(4), window: nil), .noWindow)
    }

    func testTheBranchAgreesWithIsInSleepWindowEverywhere() {
        let explicit = DateInterval(start: h(0), end: h(8))
        let cases: [(DateInterval?, Bool, Date?, DateInterval?)] = [
            (explicit, true, nil, nil), (learned, false, nil, nil), (learned, false, h(8.5), nil),
            (learned, false, h(-1), nil), (DateInterval(start: h(0), end: h(1)), false, nil, nil),
            (nil, false, nil, learned), (nil, false, nil, nil),
        ]
        for (window, isExplicit, latch, fallback) in cases {
            var t = h(-2)
            while t <= h(16) {
                let r = SleepWindowGate.resolve(now: t, nightWindow: window, isExplicit: isExplicit,
                                                morningWakeConfirmedAt: latch, fallback: { fallback })
                XCTAssertEqual(r.isInWindow, r.branch.isInWindow)
                XCTAssertEqual(r.isInWindow,
                               SleepWindowGate.isInSleepWindow(now: t, nightWindow: window, isExplicit: isExplicit,
                                                               morningWakeConfirmedAt: latch, fallback: { fallback }))
                t = t.addingTimeInterval(15 * 60)
            }
        }
    }

    func testTheBreadcrumbCarriesTheBranchAndTheBoundsAsClockTimes() {
        let utc = TimeZone(identifier: "UTC")!
        let r = SleepWindowGate.resolve(now: h(4), nightWindow: learned, isExplicit: false,
                                        morningWakeConfirmedAt: nil, fallback: { nil })
        let start = MachineFormat.dateFormatter("HH:mm", timeZone: utc).string(from: h(0))
        let end = MachineFormat.dateFormatter("HH:mm", timeZone: utc).string(from: h(9.5))
        XCTAssertEqual(r.breadcrumb(timeZone: utc), "in=1 branch=learned-deep-night window=\(start)-\(end)")
        let none = SleepWindowGate.resolve(now: h(4), nightWindow: nil, isExplicit: false,
                                           morningWakeConfirmedAt: nil, fallback: { nil })
        XCTAssertEqual(none.breadcrumb(timeZone: utc), "in=0 branch=no-window window=none")
    }
}
