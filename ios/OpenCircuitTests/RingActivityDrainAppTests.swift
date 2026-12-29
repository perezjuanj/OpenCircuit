import XCTest
import OpenCircuitKit
@testable import OpenCircuit

// Decision 110 (#441), app side: the retry's thin call site (pinned by source, since a `RingSession`
// needs a real `CBPeripheral`), the 110d breadcrumb fields and their two exports, and the 110c boundary
// read. The decision itself is `RingActivityDrain`, tested row by row in the Kit. Every fixture is
// synthetic: rounded clock times on a past October day, UTC.

private let utc = TimeZone(identifier: "UTC")!

/// `"MM-dd HH:mm"` in October 2026, UTC.
private func at(_ s: String) -> Date {
    let f = MachineFormat.dateFormatter("yyyy-MM-dd HH:mm", timeZone: utc)
    return f.date(from: "2026-\(s)")!
}

@MainActor
final class RingActivityDrainAppTests: XCTestCase {
    private let suite = "RingActivityDrainAppTests"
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

    private static func source() throws -> String {
        PointerWalkTripwire.stripComments(
            try String(contentsOf: PointerWalkTripwire.appRoot.appendingPathComponent("BLE/RingSession.swift"), encoding: .utf8))
    }

    private static func body(_ function: String) throws -> String {
        try XCTUnwrap(PointerWalkTripwire.body(of: function, in: try source()), function)
    }

    // MARK: 110b the call site

    /// The retry opens the all-day channel through the `allDayOnly` plan and nothing else: no sleep
    /// channel, no sleep pointer, no backlog driver, no continuation, and no write of its own.
    func testTheRetryPassesAllDayOnlyAndNeverTouchesTheSleepChannel() throws {
        let retry = try Self.body("retryAllDayForActivitySession")
        XCTAssertTrue(retry.contains("allDayOnly: true"), "the retry's plan is the all-day-only plan")
        XCTAssertTrue(retry.contains("HistoryDrainPlan.steps("))
        XCTAssertTrue(retry.contains("await drainChannel(channel: step.channel, label: step.label, allowContinuation: false)"))
        for banned in ["syncChannelSleep", "sleepStep", "syncChannelSport", "sportStep", "Command.", "write(",
                       "drainStep(", "pullBeforeOpen", "SleepBacklogDriver", "drainBacklogRound", "sportStart",
                       "allDayOnly: false", "allowContinuation: true", "performHistoryDrain", "syncHistory("] {
            XCTAssertFalse(retry.contains(banned), "the retry must not reach `\(banned)`")
        }
        XCTAssertEqual(PointerWalkTripwire.matches(in: retry).count, 0, "no pointer walker of its own: it reuses classified ones")
    }

    /// Everything that reaches the ring comes after the decision says retry, so a ring with no open
    /// session (or a fresh archive, or the floor) gets exactly the base's writes.
    func testNothingReachesTheRingBeforeTheDecisionSaysRetry() throws {
        let retry = try Self.body("retryAllDayForActivitySession")
        let decide = try XCTUnwrap(retry.range(of: "RingActivityDrain.decide("))
        let guardRetry = try XCTUnwrap(retry.range(of: "guard case .retry(let key) = decision, !Task.isCancelled else {"))
        let ask = try XCTUnwrap(retry.range(of: "_ = await backlogAsk(inDrain: true)"))
        let open = try XCTUnwrap(retry.range(of: "await drainChannel("))
        XCTAssertLessThan(decide.lowerBound, guardRetry.lowerBound)
        XCTAssertLessThan(guardRetry.lowerBound, ask.lowerBound, "the pre-drain ask only on a retry")
        XCTAssertLessThan(ask.lowerBound, open.lowerBound, "the workout prime's order: ask, then open (110a)")
        XCTAssertFalse(retry[..<guardRetry.lowerBound].contains("await"), "no suspension, so no write, before the verdict")
    }

    /// 110h(a): the retry's bare ask goes out only when the channel this drain really opened last was
    /// all-day. In the background `[all-day, sleep]` order that ask would follow the SLEEP open, i.e. be a
    /// sleep-pointer ask outside decision 103's rules. The channel is recorded where `drainChannel` sends
    /// the open, reset per drain, and the ask is unreachable except through the Kit's rule.
    func testTheRetryNeverAsksAfterASleepOpen() throws {
        let retry = try Self.body("retryAllDayForActivitySession")
        XCTAssertTrue(retry.contains("let asks = RingActivityDrain.retryAsks(afterLastOpened: drainLastOpenedChannel)"))
        let asks = retry.components(separatedBy: "\n").filter { $0.contains("backlogAsk(") }
            .map { $0.trimmingCharacters(in: .whitespaces) }
        XCTAssertEqual(asks, ["if asks { _ = await backlogAsk(inDrain: true) }"], "every ask is behind the rule")
        let rule = try XCTUnwrap(retry.range(of: "let asks = RingActivityDrain.retryAsks("))
        let ask = try XCTUnwrap(retry.range(of: "if asks {"))
        let open = try XCTUnwrap(retry.range(of: "await drainChannel("))
        XCTAssertLessThan(rule.lowerBound, ask.lowerBound)
        XCTAssertLessThan(ask.lowerBound, open.lowerBound, "read before the retry's own open overwrites it")

        let channel = try Self.body("drainChannel")
        let set = try XCTUnwrap(channel.range(of: "drainLastOpenedChannel = channel"))
        let writes = try XCTUnwrap(channel.range(of: "for cmd in [Command.status0, open, Command.fetch] {"))
        XCTAssertLessThan(set.lowerBound, writes.lowerBound, "recorded before the open goes on the wire")

        let drain = try Self.body("performHistoryDrain")
        let reset = try XCTUnwrap(drain.range(of: "drainLastOpenedChannel = nil"))
        let plan = try XCTUnwrap(drain.range(of: "for step in plan where mayOpen {"))
        XCTAssertLessThan(reset.lowerBound, plan.lowerBound, "a drain never reads the previous drain's channel")

        let source = try Self.source()
        XCTAssertEqual(source.components(separatedBy: "drainLastOpenedChannel = ").count - 1, 2,
                       "set only where the open is sent, and reset per drain")
        // Whole lines, not substrings: a condition wrapped around the assignment (e.g. skipping the
        // sleep open) keeps the substring and the count, and would let the ask follow a sleep open.
        let assignments = source.components(separatedBy: "\n")
            .filter { $0.contains("drainLastOpenedChannel = ") && !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        XCTAssertEqual(assignments.map { $0.trimmingCharacters(in: .whitespaces) }.sorted(),
                       ["drainLastOpenedChannel = channel", "drainLastOpenedChannel = nil"],
                       "unconditional assignments only")
        // And at the same nesting depth as the open writes, so no multi-line `if` can wrap it.
        let lines = channel.components(separatedBy: "\n")
        let setLine = try XCTUnwrap(lines.first { $0.trimmingCharacters(in: .whitespaces) == "drainLastOpenedChannel = channel" })
        let writesLine = try XCTUnwrap(lines.first { $0.contains("for cmd in [Command.status0, open, Command.fetch] {") })
        XCTAssertEqual(setLine.prefix { $0 == " " }.count, writesLine.prefix { $0 == " " }.count,
                       "recorded at the open's own depth, not inside a branch")
        XCTAssertFalse(RingActivityDrain.retryAsks(afterLastOpened: Command.syncChannelSleep))
        XCTAssertFalse(RingActivityDrain.retryAsks(afterLastOpened: Command.syncChannelSport))
        XCTAssertTrue(RingActivityDrain.retryAsks(afterLastOpened: Command.syncChannelAllDay))
    }

    /// The decision's inputs are the ones 110b names, and the floor is the keepalive's own hold (the
    /// retry's bare ask is the keepalive's `07 00 00`, as decision 103c's asks are).
    func testTheRetryAsksTheKitDecisionWithTheNamedInputs() throws {
        let retry = try Self.body("retryAllDayForActivitySession")
        for input in ["automatic: request == .automatic && !allDayOnly",
                      "allDayOutcome: outcome",
                      "let outcome = RingActivityDrain.allDayOutcome(drainTraces)",
                      "descriptorMode: lastDescriptorMode",
                      "correction: ringClock.correction,",
                      "isSpent: { retries.isSpent(ring: ring, key: $0, now: now) },",
                      "backgroundSecondsRemaining: inBackground ? UIApplication.shared.backgroundTimeRemaining : nil",
                      "newestEpoch: { [self] in RingActivityDrain.newestEpoch(epochArchiveStore.load() + bulkRecords) }",
                      "pointerQuiet: { [self] in holdsAutomaticPointerWalk(.keepalive) })",
                      "retries.noteDrain(ring: ring, allDayOutcome: outcome)",
                      "retries.noteRetry(ring: ring, key: key, delivered: bulkRecords.count > recordsBefore, now: Date())"] {
            XCTAssertTrue(retry.contains(input), "missing: \(input)")
        }
    }

    /// The retry runs inside the drain, after the plan and the backlog driver and before the commit, so
    /// its pages land in this drain's `finalizeSync`; and only when the drain was allowed to open.
    func testTheRetryRunsAfterThePlanAndBeforeTheCommit() throws {
        let drain = try Self.body("performHistoryDrain")
        let finish = try XCTUnwrap(drain.range(of: "backlog.finish()"))
        let retry = try XCTUnwrap(drain.range(of: "if mayOpen { await retryAllDayForActivitySession(request: request, allDayOnly: allDayOnly) }"))
        let summary = try XCTUnwrap(drain.range(of: "lastDrainSummary = Self.drainSummary("))
        let finalize = try XCTUnwrap(drain.range(of: "finalizeSync()"))
        XCTAssertLessThan(finish.lowerBound, retry.lowerBound)
        XCTAssertLessThan(retry.lowerBound, summary.lowerBound, "the summary counts the retry's records")
        XCTAssertLessThan(summary.lowerBound, finalize.lowerBound)
        XCTAssertEqual(drain.components(separatedBy: "retryAllDayForActivitySession(").count - 1, 1)
        XCTAssertEqual(try Self.source().components(separatedBy: "retryAllDayForActivitySession(").count - 1, 2,
                       "declared once, called once")
    }

    /// Its own `history-drain` line says `trigger=activity-retry`, and the drain's trigger is restored
    /// for the commit's evidence.
    func testTheRetryNamesItsOwnBreadcrumbAndRestoresTheTrigger() throws {
        let retry = try Self.body("retryAllDayForActivitySession")
        let set = try XCTUnwrap(retry.range(of: "historySyncTrigger = RingActivityDrain.retryTrigger"))
        let open = try XCTUnwrap(retry.range(of: "await drainChannel("))
        let restore = try XCTUnwrap(retry.range(of: "historySyncTrigger = trigger"))
        XCTAssertLessThan(set.lowerBound, open.lowerBound)
        XCTAssertLessThan(open.lowerBound, restore.lowerBound)
        XCTAssertEqual(RingActivityDrain.retryTrigger, "activity-retry")
    }

    // MARK: 110d breadcrumbs

    private func trace() -> HistoryChannelTrace {
        var t = HistoryChannelTrace(label: "all-day", channel: Command.syncChannelAllDay)
        t.sawSyncAck = true
        t.endMarkerCount = 1
        t.exitReason = .endMarker
        return t
    }

    func testEveryDrainBreadcrumbGainsTheActivityAndModeFields() throws {
        let fields = RingActivityDrain.breadcrumbFields(activity: .open, mode: 0x03)
        let line = RingSession.drainBreadcrumb(trigger: "auto", trace: trace(), corruptPages: 0, delivered: [],
                                               timeZone: utc, activity: fields)
        XCTAssertEqual(line, "trigger=auto label=all-day outcome=empty ack=true 4c=0 4cBad=0 47=0 47ArchiveFailed=0 4d=0 sport=0 50=1"
                       + " added=0 round=0 nudges=0 first=- last=- jump=- act=open mode=0x03")
        let finish = try Self.body("finishActiveDrainTrace")
        XCTAssertTrue(finish.contains("activity: drainActivityFields())"), "the production line always carries them")
        let fieldsBody = try Self.body("drainActivityFields")
        XCTAssertTrue(fieldsBody.contains("mode: lastDescriptorMode)"))
        XCTAssertTrue(fieldsBody.contains("RingActivityDrain.activity(RingActivityEventLedger.load(), ring: peripheral.identifier.uuidString,"))
    }

    func testTheRetryLineAndTheNewFieldsReachTheActivityLogAndTheDiagnosticsExports() {
        let observability = ObservabilityStore(defaults)
        var retried = trace()
        retried.page4CCount = 16
        retried.recordsAtEnd = 90
        let detail = RingSession.drainBreadcrumb(
            trigger: RingActivityDrain.retryTrigger, trace: retried, corruptPages: 0,
            delivered: [at("10-14 09:00"), at("10-14 12:00")], timeZone: utc,
            activity: RingActivityDrain.breadcrumbFields(activity: .open, mode: 0x06))
        observability.recordMetricEvent(source: "history-drain", detail: detail, at: at("10-14 13:00"))
        let records = observability.metricRecords()

        let expected = "trigger=activity-retry label=all-day outcome=complete ack=true 4c=16 4cBad=0 47=0 47ArchiveFailed=0 4d=0 sport=0 50=1"
            + " added=90 round=0 nudges=0 first=09:00 last=12:00 jump=09:00>12:00 act=open mode=0x06"
        let activity = ActivityLogExport.machineLines(periodLabel: "24h", records: [], metricRecords: records,
                                                      now: at("10-14 14:00"), timeZone: utc)
        XCTAssertTrue(activity.contains("[2026-10-14 13:00] history-drain: \(expected)"), "\(activity)")

        let fmt = MachineFormat.dateFormatter("yyyy-MM-dd HH:mm", timeZone: utc)
        let diagnostics = DiagnosticsReport.historyDrainSection(records) { $0.map(fmt.string(from:)) ?? "—" }
        XCTAssertTrue(diagnostics.contains("  2026-10-14 13:00  history-drain  \(expected)"), "\(diagnostics)")
    }

    // MARK: 110c the boundary read

    func testTheBoundaryReadWritesOnlyTheStatusQueryAndOnlyWhenTheKitSaysSo() throws {
        let read = try Self.body("boundaryReadIfDue")
        XCTAssertTrue(read.contains("guard RingActivityDrain.boundaryReadDue("))
        XCTAssertTrue(read.contains("write(Command.statusQuery)"))
        XCTAssertEqual(read.components(separatedBy: "write(").count - 1, 1, "one write, the 0xD0")
        XCTAssertTrue(read.contains("foreground: foreground,"))
        XCTAssertTrue(read.contains("let foreground = UIApplication.shared.applicationState == .active"))
        XCTAssertTrue(read.contains("inSleepWindow: isInSleepWindow,"))
        XCTAssertEqual(PointerWalkTripwire.matches(in: read).count, 0, "the boundary read never walks the pointer")
        let loop = try Self.body("startActivityBoundaryReads")
        XCTAssertTrue(loop.contains("RingActivityDrain.nextBoundaryCheck(after: now, correction: self.ringClock.correction)"))
        XCTAssertTrue(try Self.body("startKeepalive").contains("startActivityBoundaryReads()"))
        XCTAssertTrue(try Self.body("invalidate").contains("activityBoundaryTask?.cancel(); activityBoundaryTask = nil"))
    }
}
