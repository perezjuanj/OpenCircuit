import AppIntents
import OpenCircuitKit
import SwiftData
import XCTest
@testable import OpenCircuit

/// `PeriodLogIntent.swift` — the "Log Period" / "End Period" shortcuts applied to a real (in-memory)
/// store. The Kit suite (`PeriodQuickLogRuleTests`) pins WHICH decision is made; these pin that the
/// decision reaches the store through the sheet's write path without one row too many, without
/// erasing anything the user typed, and without Apple Health churn when nothing changed.
///
/// Synthetic dates only.
@MainActor
final class PeriodLogIntentTests: XCTestCase {
    private var containers: [ModelContainer] = []
    private var savedToggle: Any?

    private let cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/New_York")!
        return c
    }()

    private var now: Date { cal.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 15))! }
    private func day(_ offset: Int) -> Date {
        cal.date(byAdding: .day, value: offset, to: cal.startOfDay(for: now))!
    }

    override func setUp() {
        super.setUp()
        savedToggle = UserDefaults.standard.object(forKey: HeadacheEngine.womensHealthEnabledKey)
        UserDefaults.standard.removeObject(forKey: HeadacheEngine.womensHealthEnabledKey)
    }

    override func tearDown() {
        if let savedToggle {
            UserDefaults.standard.set(savedToggle, forKey: HeadacheEngine.womensHealthEnabledKey)
        } else {
            UserDefaults.standard.removeObject(forKey: HeadacheEngine.womensHealthEnabledKey)
        }
        containers.removeAll()
        super.tearDown()
    }

    private func makeStore() throws -> LocalStore {
        let container = try ModelContainer(
            for: StoredSample.self, StoredCursor.self,
            StoredSleepSummary.self, StoredDaily.self, StoredNap.self,
            StoredPeriodEntry.self, StoredDaytimeTemp.self, StoredStepSample.self,
            StoredHeadacheEntry.self, StoredHeadacheRisk.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        containers.append(container)
        return LocalStore(container.mainContext)
    }

    private var toggleOn: Bool {
        UserDefaults.standard.bool(forKey: HeadacheEngine.womensHealthEnabledKey)
    }

    // MARK: Log Period

    func testFirstLogStartsAnOpenPeriodTodayWithTheDefaultFlowAndRevealsTheCalendar() throws {
        let store = try makeStore()
        let decision = try PeriodQuickLog.logToday(flowLevelRaw: nil, now: now, store: store, calendar: cal)
        XCTAssertEqual(decision, .start(day: day(0)))
        let rows = try store.allPeriodEntries()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].start, day(0))
        XCTAssertNil(rows[0].end)
        XCTAssertEqual(rows[0].flowLevelRaw, 2)
        XCTAssertFalse(rows[0].healthWritten, "the existing flush must pick it up")
        XCTAssertTrue(toggleOn)
    }

    func testAStatedFlowIsStored() throws {
        let store = try makeStore()
        try PeriodQuickLog.logToday(flowLevelRaw: PeriodFlowChoice.heavy.flowLevelRaw, now: now,
                                    store: store, calendar: cal)
        XCTAssertEqual(try store.allPeriodEntries().map(\.flowLevelRaw), [3])
    }

    func testLoggingAgainTheSameDayNeverAddsARowOrTouchesHealth() throws {
        let store = try makeStore()
        try store.savePeriodEntry(start: day(-2), end: nil, flowLevelRaw: 1,
                                  symptoms: ["Cramps"], notes: "typed by hand")
        try store.recordPeriodEntryHK(start: day(-2), hkSampleUUIDs: ["a", "b", "c"], finalized: true)

        let decision = try PeriodQuickLog.logToday(flowLevelRaw: nil, now: now, store: store, calendar: cal)
        XCTAssertEqual(decision, .alreadyLogged(start: day(-2)))
        let rows = try store.allPeriodEntries()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].flowLevelRaw, 1, "an unstated flow never overwrites the logged one")
        XCTAssertEqual(rows[0].symptoms, ["Cramps"])
        XCTAssertEqual(rows[0].notes, "typed by hand")
        XCTAssertTrue(rows[0].healthWritten, "nothing changed, so no Apple Health rewrite")
    }

    func testAStatedDifferentFlowUpdatesTheLoggedPeriodAndRewritesHealth() throws {
        let store = try makeStore()
        try store.savePeriodEntry(start: day(-1), end: nil, flowLevelRaw: 1,
                                  symptoms: ["Bloating"], notes: "n")
        try store.recordPeriodEntryHK(start: day(-1), hkSampleUUIDs: ["a", "b"], finalized: true)

        try PeriodQuickLog.logToday(flowLevelRaw: 3, now: now, store: store, calendar: cal)
        let rows = try store.allPeriodEntries()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].flowLevelRaw, 3)
        XCTAssertEqual(rows[0].symptoms, ["Bloating"])
        XCTAssertEqual(rows[0].notes, "n")
        XCTAssertFalse(rows[0].healthWritten)
        XCTAssertEqual(rows[0].hkSampleUUIDs, ["a", "b"], "kept so the flush can delete the stale samples")
    }

    func testAPeriodThatEndedYesterdayIsExtendedKeepingWhatWasTyped() throws {
        let store = try makeStore()
        try store.savePeriodEntry(start: day(-4), end: day(-1), flowLevelRaw: 2,
                                  symptoms: ["Cramps"], notes: "kept")
        let decision = try PeriodQuickLog.logToday(flowLevelRaw: nil, now: now, store: store, calendar: cal)
        XCTAssertEqual(decision, .extend(start: day(-4), toDay: day(0)))
        let rows = try store.allPeriodEntries()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].end, day(0))
        XCTAssertEqual(rows[0].flowLevelRaw, 2)
        XCTAssertEqual(rows[0].symptoms, ["Cramps"])
        XCTAssertEqual(rows[0].notes, "kept")
        XCTAssertFalse(rows[0].healthWritten)
    }

    // MARK: End Period

    func testEndSetsTodayAsTheLastDayAndKeepsEverythingElse() throws {
        let store = try makeStore()
        try store.savePeriodEntry(start: day(-3), end: nil, flowLevelRaw: 3,
                                  symptoms: ["Fatigue"], notes: "x")
        let decision = try PeriodQuickLog.endToday(now: now, store: store, calendar: cal)
        XCTAssertEqual(decision, .end(start: day(-3), onDay: day(0)))
        let rows = try store.allPeriodEntries()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].end, day(0))
        XCTAssertEqual(rows[0].flowLevelRaw, 3)
        XCTAssertEqual(rows[0].symptoms, ["Fatigue"])
        XCTAssertEqual(rows[0].notes, "x")
        XCTAssertTrue(toggleOn)
    }

    func testEndWithNothingInProgressWritesNothing() throws {
        let store = try makeStore()
        try store.savePeriodEntry(start: day(-10), end: day(-6), flowLevelRaw: 2, symptoms: [], notes: "")
        try store.recordPeriodEntryHK(start: day(-10), hkSampleUUIDs: ["a"], finalized: true)
        XCTAssertEqual(try PeriodQuickLog.endToday(now: now, store: store, calendar: cal), .nothingToEnd)
        let rows = try store.allPeriodEntries()
        XCTAssertEqual(rows.map(\.end), [day(-6)])
        XCTAssertTrue(rows[0].healthWritten)
        XCTAssertFalse(toggleOn, "nothing was stored, so nothing is revealed")
    }

    func testEndRefusesAnOpenPeriodOlderThanTheAutoExtendCap() throws {
        let store = try makeStore()
        let start = day(-CyclePredictor.maxAutoExtendPeriodDays)
        try store.savePeriodEntry(start: start, end: nil, flowLevelRaw: 2, symptoms: [], notes: "")
        XCTAssertEqual(try PeriodQuickLog.endToday(now: now, store: store, calendar: cal),
                       .openTooLong(start: start))
        XCTAssertNil(try store.allPeriodEntries()[0].end)
    }

    // MARK: Intent shape and copy

    func testFlowChoicesMatchTheSheet() {
        for choice in PeriodFlowChoice.allCases {
            let level = PeriodLogSheet.FlowLevel(rawValue: choice.flowLevelRaw)
            XCTAssertNotNil(level, "\(choice)")
        }
        XCTAssertEqual(PeriodFlowChoice.allCases.map(\.flowLevelRaw), [1, 2, 3])
        XCTAssertEqual(PeriodQuickLog.defaultFlowLevelRaw, StoredPeriodEntry().flowLevelRaw)
    }

    func testTheIntentsRunInTheBackgroundButNeedAnUnlockedPhone() {
        XCTAssertFalse(LogPeriodIntent.openAppWhenRun)
        XCTAssertFalse(EndPeriodIntent.openAppWhenRun)
        // Their dialogs say whether a period is logged, so they must ask for an unlock. Set
        // explicitly in the intents: the SDK default measured `.alwaysAllowed`.
        XCTAssertEqual(String(describing: LogPeriodIntent.authenticationPolicy),
                       String(describing: IntentAuthenticationPolicy.requiresAuthentication))
        XCTAssertEqual(String(describing: EndPeriodIntent.authenticationPolicy),
                       String(describing: IntentAuthenticationPolicy.requiresAuthentication))
    }

    func testTheDialogNamesTheDefaultFlowOnlyWhenItWasUsed() throws {
        try XCTSkipUnless(Locale.preferredLanguages.first?.hasPrefix("en") ?? true)
        let started = PeriodQuickLogCopy.logDialog(.start(day: day(0)), statedFlowRaw: nil)
        XCTAssertTrue(started.contains("(the default)"), started)
        XCTAssertTrue(started.contains("Medium"), started)
        let stated = PeriodQuickLogCopy.logDialog(.start(day: day(0)), statedFlowRaw: 3)
        XCTAssertFalse(stated.contains("default"), stated)
        XCTAssertTrue(stated.contains("Heavy"), stated)
        let already = PeriodQuickLogCopy.logDialog(.alreadyLogged(start: day(-2)), statedFlowRaw: nil)
        XCTAssertFalse(already.contains("Flow"), already)
    }
}
