import XCTest
import OpenCircuitKit
@testable import OpenCircuit

// Decision 103's app side: the pending state's persistence, the 103d breadcrumbs and their two
// exports, and the drain wiring `SleepBacklogDriver`'s Kit tests can't see (a `RingSession` needs a
// real `CBPeripheral`). Every fixture is synthetic: rounded clock times on a past October day, UTC.

private let utc = TimeZone(identifier: "UTC")!

/// `"MM-dd HH:mm"` in October 2026, UTC.
private func at(_ s: String) -> Date {
    let f = MachineFormat.dateFormatter("yyyy-MM-dd HH:mm", timeZone: utc)
    return f.date(from: "2026-\(s)")!
}

private func epochRecord(at date: Date) -> BulkRecord {
    let c = UInt32(Int(date.timeIntervalSince1970) - Command.syncEpoch)
    var raw = [UInt8](repeating: 0, count: BulkRecord.length)
    raw[0] = UInt8(c >> 24); raw[1] = UInt8((c >> 16) & 0xff); raw[2] = UInt8((c >> 8) & 0xff); raw[3] = UInt8(c & 0xff)
    return BulkRecord(raw)!
}

@MainActor
final class RingBacklogTests: XCTestCase {
    private let suite = "RingBacklogTests"
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    // MARK: 103b persistence

    func testThePendingBacklogSurvivesARelaunchPerRingAndClears() {
        let pending = BacklogPending(newestEpoch: at("10-14 02:00"), setAt: at("10-14 06:15"))
        EpochArchiveStore(namespace: "ring-a", defaults).setBacklogPending(pending)

        XCTAssertEqual(EpochArchiveStore(namespace: "ring-a", defaults).backlogPending, pending,
                       "a new store (a relaunch) reads it back")
        XCTAssertNil(EpochArchiveStore(namespace: "ring-b", defaults).backlogPending, "another ring's state is its own")
        XCTAssertNotNil(defaults.data(forKey: "sleep.backlogPending.ring-a"), "UserDefaults, next to the drain clock")

        EpochArchiveStore(namespace: "ring-a", defaults).setBacklogPending(nil)
        XCTAssertNil(EpochArchiveStore(namespace: "ring-a", defaults).backlogPending)
    }

    // MARK: 103d breadcrumbs

    private func trace() -> HistoryChannelTrace {
        var t = HistoryChannelTrace(label: "sleep", channel: Command.syncChannelSleep)
        t.sawSyncAck = true
        t.page4CCount = 3
        t.endMarkerCount = 1
        t.recordsAtStart = 0
        t.recordsAtEnd = 4
        t.exitReason = .endMarker
        return t
    }

    func testTheDrainBreadcrumbNamesTheDeliveredSpanAndAJump() {
        let withHole = RingSession.drainBreadcrumb(
            trigger: "auto", trace: trace(), corruptPages: 0,
            delivered: [at("10-14 03:00"), at("10-14 03:02"), at("10-14 07:05"), at("10-14 07:07")], timeZone: utc)
        XCTAssertEqual(withHole, "trigger=auto label=sleep outcome=complete ack=true 4c=3 4cBad=0 47=0 47ArchiveFailed=0 4d=0 sport=0 50=1"
                       + " added=4 round=0 nudges=0 first=03:00 last=07:07 jump=03:02>07:05")

        let whole = RingSession.drainBreadcrumb(
            trigger: "manual", trace: trace(), corruptPages: 0,
            delivered: [at("10-14 03:00"), at("10-14 03:02"), at("10-14 03:05")], timeZone: utc)
        XCTAssertTrue(whole.hasSuffix(" first=03:00 last=03:05 jump=-"), whole)

        var empty = trace()
        empty.recordsAtEnd = 0
        XCTAssertTrue(RingSession.drainBreadcrumb(trigger: "auto", trace: empty, corruptPages: 0, delivered: [], timeZone: utc)
            .hasSuffix(" nudges=0 first=- last=- jump=-"))
    }

    func testTheOrphanBreadcrumbNamesTheBankedRange() {
        let detail = RingSession.orphanBreadcrumb(banked: [epochRecord(at: at("10-14 02:10")), epochRecord(at: at("10-14 02:12"))],
                                                  pages: 1, syncing: false, monitoring: false, timeZone: utc)
        XCTAssertEqual(detail, "banked=2 pages=1 syncing=false monitoring=false first=02:10 last=02:12 jump=-")
    }

    func testTheBacklogAndDrainBreadcrumbsReachTheActivityLogAndTheDiagnosticsExports() {
        let observability = ObservabilityStore(defaults)
        RingBacklogBreadcrumbs.record("set lag=95m reason=budget", into: observability, at: at("10-14 06:20"))
        RingBacklogBreadcrumbs.record("clear lag=12m reason=caught-up", into: observability, at: at("10-14 07:00"))
        observability.recordMetricEvent(
            source: "history-orphan",
            detail: RingSession.orphanBreadcrumb(banked: [epochRecord(at: at("10-14 02:10"))], pages: 1, syncing: false,
                                                 monitoring: false, timeZone: utc),
            at: at("10-14 06:30"))
        let records = observability.metricRecords()

        let activity = ActivityLogExport.machineLines(periodLabel: "24h", records: [], metricRecords: records,
                                                      now: at("10-14 12:00"), timeZone: utc)
        XCTAssertTrue(activity.contains("[2026-10-14 06:20] backlog: set lag=95m reason=budget"), "\(activity)")
        XCTAssertTrue(activity.contains("[2026-10-14 07:00] backlog: clear lag=12m reason=caught-up"), "\(activity)")
        XCTAssertTrue(activity.contains(
            "[2026-10-14 06:30] history-orphan: banked=1 pages=1 syncing=false monitoring=false first=02:10 last=02:10 jump=-"),
                      "\(activity)")

        let fmt = MachineFormat.dateFormatter("yyyy-MM-dd HH:mm", timeZone: utc)
        let diagnostics = DiagnosticsReport.historyDrainSection(records) { $0.map(fmt.string(from:)) ?? "—" }
        XCTAssertEqual(diagnostics.first, "# History drains & burst decodes (latest 3 of 3)")
        XCTAssertTrue(diagnostics.contains("  2026-10-14 07:00  backlog  clear lag=12m reason=caught-up"), "\(diagnostics)")
        XCTAssertTrue(diagnostics.contains("  2026-10-14 06:20  backlog  set lag=95m reason=budget"), "\(diagnostics)")

        // The ring's diagnostics bundle prints the section (`build` needs a live `RingSession`).
        let build = Self.body("build", in: "Diagnostics/DiagnosticsReport.swift")
        XCTAssertTrue(build?.contains("historyDrainSection(observability.metricRecords()") ?? false)
    }

    func testAnEmptyDrainSectionReadsAsBefore() {
        XCTAssertEqual(DiagnosticsReport.historyDrainSection([]) { _ in "—" },
                       ["# History drains & burst decodes (latest 0 of 0)", "  (no drain events recorded)"])
    }

    // MARK: Wiring the Kit tests can't see

    private static func body(_ function: String, in file: String) -> String? {
        let source = try? String(contentsOf: PointerWalkTripwire.appRoot.appendingPathComponent(file), encoding: .utf8)
        return PointerWalkTripwire.body(of: function, in: PointerWalkTripwire.stripComments(source ?? ""))
    }

    /// 103b: the pull runs before the drain adopts orphans (so what it banks lands in this sync) and
    /// before any open, and the plan only runs when the pull let it.
    func testTheDrainPullsAPendingBacklogBeforeAnyOpen() throws {
        let drain = try XCTUnwrap(Self.body("performHistoryDrain", in: "BLE/RingSession.swift"))
        let pull = try XCTUnwrap(drain.range(of: "await backlog.pullBeforeOpen()"))
        let adopt = try XCTUnwrap(drain.range(of: "bankUnattributedRecords(restage: false)"))
        let steps = try XCTUnwrap(drain.range(of: "for step in plan where mayOpen {"))
        let drainStep = try XCTUnwrap(drain.range(of: "await backlog.drainStep(step, continuationAllowed: continuationAllowed)"))
        let finish = try XCTUnwrap(drain.range(of: "backlog.finish()"))
        let finalize = try XCTUnwrap(drain.range(of: "finalizeSync()"))
        XCTAssertLessThan(pull.lowerBound, adopt.lowerBound)
        XCTAssertLessThan(adopt.lowerBound, steps.lowerBound)
        XCTAssertLessThan(steps.lowerBound, drainStep.lowerBound)
        XCTAssertLessThan(drainStep.lowerBound, finish.lowerBound)
        XCTAssertLessThan(finish.lowerBound, finalize.lowerBound)
        XCTAssertTrue(drain.contains("automatic: request != .manual"), "only a manual Sync asks without the floor")
        XCTAssertFalse(drain.contains("DrainContinuation.shouldReopen"), "the reopen loop lives in the driver now")

        let source = PointerWalkTripwire.stripComments(
            try String(contentsOf: PointerWalkTripwire.appRoot.appendingPathComponent("BLE/RingSession.swift"), encoding: .utf8))
        XCTAssertTrue(source.contains("await self?.performHistoryDrain(request: request)"),
                      "manual, automatic and Sleep Focus drains all pass their request, so all of them pull first")
    }

    /// While a pull runs, the orphan bank collects what it banked and does not re-stage under every
    /// ask; the drain that follows stages the union once.
    func testAPullBanksThroughTheOrphanPathWithoutRestagingPerAsk() throws {
        let bank = try XCTUnwrap(Self.body("bankUnattributedRecords", in: "BLE/RingSession.swift"))
        XCTAssertTrue(bank.contains("if backlogPulling { backlogPullBanked += banked }"))
        XCTAssertTrue(bank.contains("if restage, !syncing, !backlogPulling { restageFromArchive() }"))
        let drain = try XCTUnwrap(Self.body("performHistoryDrain", in: "BLE/RingSession.swift"))
        let on = try XCTUnwrap(drain.range(of: "backlogPulling = true"))
        let pull = try XCTUnwrap(drain.range(of: "await backlog.pullBeforeOpen()"))
        let off = try XCTUnwrap(drain.range(of: "backlogPulling = false"))
        let bankAll = try XCTUnwrap(drain.range(of: "bankUnattributedRecords(restage: false)"))
        XCTAssertLessThan(on.lowerBound, pull.lowerBound, "flagged for the whole pull, not per ask")
        XCTAssertLessThan(pull.lowerBound, off.lowerBound)
        XCTAssertLessThan(off.lowerBound, bankAll.lowerBound, "the drain's own bank takes whatever the last ask left")
        XCTAssertFalse(drain[off.upperBound..<bankAll.lowerBound].contains("await"), "nothing can arrive in between")
        let source = PointerWalkTripwire.stripComments(
            try String(contentsOf: PointerWalkTripwire.appRoot.appendingPathComponent("BLE/RingSession.swift"), encoding: .utf8))
        XCTAssertTrue(source.contains("let drainOpen = (self.syncing && !self.backlogPulling) || self.livePreparing"),
                      "a pulled page never joins a drain buffer, though the pull shows as syncing")
        let ask = try XCTUnwrap(Self.body("backlogAsk", in: "BLE/RingSession.swift"))
        XCTAssertTrue(ask.contains("guard write(Command.fetch) else { return nil }"))
        XCTAssertTrue(ask.contains("bankUnattributedRecords(restage: false)"))
    }
}
