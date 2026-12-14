import SwiftData
import XCTest
import OpenCircuitKit
@testable import OpenCircuit

// Decision 114: after a time-zone change the day rows (and the body-age history) are re-keyed to the
// zone in force now. The trigger, the SwiftData apply, both ingest paths, the sentinel repair and the
// readers that fold day keys. All fixtures synthetic, rounded and in the past; the zones are fixed
// offsets with no DST in December (UTC-6, UTC-5 and a second UTC-5), plus New York for the DST case.
@MainActor
final class DayKeyReconcileStoreTests: XCTestCase {

    private var container: ModelContainer!
    private var store: LocalStore!
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var historyDir: URL!
    private var history: BodyAgeHistoryStore!
    private var savedZone: TimeZone!
    private var savedDefaults: (@MainActor () -> UserDefaults)!
    private var savedHistory: (@MainActor () -> BodyAgeHistoryStore)!
    private let ownership = OwnershipOverride()

    private let west = DayKeyReconcileStoreTests.calendar("America/Regina")   // UTC-6
    private let east = DayKeyReconcileStoreTests.calendar("America/Bogota")   // UTC-5
    private let eastTwin = DayKeyReconcileStoreTests.calendar("America/Lima") // UTC-5
    private let dst = DayKeyReconcileStoreTests.calendar("America/New_York")
    private let strapTimeline = SyncDeviceID.timeline(for: .zeppOS(model: ""), identityID: "0000D114-0000-4000-8000-000000000114")

    private static func calendar(_ id: String) -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: id)!
        return c
    }

    override func setUpWithError() throws {
        container = try ModelContainer(
            for: StoredSample.self, StoredCursor.self, StoredSleepSummary.self, StoredDaily.self, StoredNap.self,
            StoredPeriodEntry.self, StoredDaytimeTemp.self, StoredStepSample.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        store = LocalStore(container.mainContext)
        suiteName = "DayKeyReconcileStoreTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        historyDir = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName)
        history = BodyAgeHistoryStore(url: historyDir.appendingPathComponent(BodyAgeHistoryStore.fileName))
        savedZone = NSTimeZone.default
        savedDefaults = LocalStore.dayKeyDefaults
        savedHistory = LocalStore.dayKeyBodyAgeHistory
        let d = defaults!, h = history!
        LocalStore.dayKeyDefaults = { d }
        LocalStore.dayKeyBodyAgeHistory = { h }
    }

    override func tearDownWithError() throws {
        NSTimeZone.default = savedZone
        LocalStore.dayKeyDefaults = savedDefaults
        LocalStore.dayKeyBodyAgeHistory = savedHistory
        ownership.restore()
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: historyDir)
        container = nil
    }

    // MARK: Fixtures

    private func at(_ cal: Calendar, _ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ min: Int = 0) -> Date {
        cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }

    private func strapMinute(_ start: Date, _ steps: Int) -> QuantitySample {
        QuantitySample(kind: .steps, start: start, end: start.addingTimeInterval(60), value: Double(steps))
    }

    private func useZone(_ cal: Calendar) { NSTimeZone.default = cal.timeZone }

    private func recordZone(_ cal: Calendar) {
        defaults.set(cal.timeZone.identifier, forKey: DayKeyDefaults.timeZoneIdentifierKey)
    }

    private func dailies() throws -> [(day: Date, steps: Int)] {
        try store.context.fetch(FetchDescriptor<StoredDaily>(sortBy: [SortDescriptor(\.day)])).map { ($0.day, $0.steps) }
    }

    private func steps(on day: Date) throws -> Int? {
        try dailies().first { $0.day == day }?.steps
    }

    private func grandTotal() throws -> Int { try dailies().reduce(0) { $0 + $1.steps } }

    private func insertRow(_ day: Date, _ steps: Int, updatedAt: Date? = nil) {
        store.context.insert(StoredDaily(day: day, steps: steps, updatedAt: updatedAt ?? day))
    }

    private func insertSample(_ start: Date, _ delta: Int, span: TimeInterval = 60) {
        store.context.insert(StoredStepSample(start: start, end: start.addingTimeInterval(span), delta: delta))
    }

    /// The reported shape as master stores it: the morning keyed at the UTC-6 midnight, the evening at
    /// the UTC-5 one, and a late minute of the day before that falls between the two midnights.
    private func insertWestToEastSplit() throws {
        insertSample(at(west, 2025, 12, 9, 12), 800)
        insertSample(at(west, 2025, 12, 9, 23, 30), 200)
        insertSample(at(west, 2025, 12, 10, 9), 7_200)
        insertSample(at(east, 2025, 12, 10, 18), 1_200)
        insertRow(at(west, 2025, 12, 9), 1_000)
        insertRow(at(west, 2025, 12, 10), 7_200)
        insertRow(at(east, 2025, 12, 10), 1_200)
        try store.context.save()
    }

    private var splitNow: Date { at(east, 2025, 12, 10, 20) }

    private func dayKeyBreadcrumbs() -> [MetricRecord] {
        ObservabilityStore(defaults).metricRecords().filter { $0.source == LocalStore.dayKeyBreadcrumbSource }
    }

    // MARK: Ingest paths reconcile first (114b (2))

    /// The strap path in a process that never showed UI: the morning was ingested in UTC-6, the phone is
    /// now in UTC-5, and the evening's minutes arrive. Before the fix the evening started a second row
    /// for the date and the exact-key read showed only it.
    func testStrapIngestAfterAZoneChangeReconcilesFirstAndTodayShowsTheWholeDay() throws {
        ownership.install(.strapOwnsAllTime)
        useZone(west)
        recordZone(west)
        let morning = [strapMinute(at(west, 2025, 12, 9, 12), 800), strapMinute(at(west, 2025, 12, 9, 23, 30), 200),
                       strapMinute(at(west, 2025, 12, 10, 9), 7_200)]
        XCTAssertEqual(try store.ingestHelioStepMinutes(morning, device: strapTimeline, now: at(west, 2025, 12, 10, 12)), 3)

        useZone(east)
        XCTAssertEqual(try store.ingestHelioStepMinutes([strapMinute(at(east, 2025, 12, 10, 18), 1_200)],
                                                        device: strapTimeline, now: splitNow), 1)

        XCTAssertEqual(try dailies().map(\.day), [at(east, 2025, 12, 9), at(east, 2025, 12, 10)])
        XCTAssertEqual(try store.todaySteps(day: splitNow), 8_600)
        XCTAssertEqual(try steps(on: at(east, 2025, 12, 9)), 800)
        XCTAssertEqual(try grandTotal(), 9_400)
        XCTAssertEqual(defaults.string(forKey: DayKeyDefaults.timeZoneIdentifierKey), "America/Bogota")
    }

    /// The ring path: the live descriptor stamps a reading with its arrival, so the fixtures sit a few
    /// days before the real clock (the reconcile uses it as `now`).
    func testRingIngestAfterAZoneChangeReconcilesFirstAndTodayShowsTheWholeDay() throws {
        ownership.install(DeviceOwnershipLog(entries: []))
        useZone(west)
        recordZone(west)
        let day = west.date(byAdding: .day, value: -3, to: west.startOfDay(for: Date()))!
        let morning = day.addingTimeInterval(9 * 3_600)
        try store.addDailySteps(7_200, day: morning, windowStart: morning.addingTimeInterval(-600))

        useZone(east)
        let evening = day.addingTimeInterval(19 * 3_600)   // 20:00 in UTC-5
        try store.addDailySteps(1_200, day: evening, windowStart: evening.addingTimeInterval(-600))

        XCTAssertEqual(try dailies().count, 1)
        XCTAssertEqual(try store.todaySteps(day: evening), 8_400)
        XCTAssertEqual(try dailies().first?.day, east.startOfDay(for: evening))
    }

    // MARK: The trends read behind the Today tiles (114j(1))

    /// A trends load issued before any reconcile ran (the launch race): the load reconciles first, so
    /// its points show the whole day, not one zone's part. The day sits a few days back because the
    /// trends load reads the real clock.
    func testATrendsReadBeforeTheReconcileShowsTheWholeDay() async throws {
        useZone(east)
        recordZone(west)
        let day = east.date(byAdding: .day, value: -3, to: east.startOfDay(for: Date()))!
        let oldMidnight = west.startOfDay(for: day.addingTimeInterval(12 * 3_600))   // day + 1 h
        insertSample(oldMidnight.addingTimeInterval(8 * 3_600), 7_200)
        insertSample(day.addingTimeInterval(18 * 3_600), 1_200)
        insertRow(oldMidnight, 7_200)
        insertRow(day, 1_200)
        try store.context.save()

        let trends = await TrendsData.loadAsync(container: container, tempUnitRaw: TemperatureUnit.celsius.rawValue)
        XCTAssertEqual(trends.points.first { $0.date == day }?.steps, 8_400)
        XCTAssertEqual(defaults.string(forKey: DayKeyDefaults.timeZoneIdentifierKey), "America/Bogota")
        XCTAssertEqual(try dailies().map(\.day), [day])
    }

    // MARK: The trigger (114b)

    func testFirstRunWithNoStoredZoneRepairsOnceAndTheSecondRunDoesNothing() throws {
        try insertWestToEastSplit()
        XCTAssertNil(defaults.string(forKey: DayKeyDefaults.timeZoneIdentifierKey))
        // Master's read: the exact key sees only the evening.
        XCTAssertEqual(try steps(on: east.startOfDay(for: splitNow)), 1_200)

        XCTAssertEqual(store.reconcileDayKeysIfZoneChanged(now: splitNow, calendar: east), .reconciled(changed: true))
        XCTAssertEqual(try dailies().map(\.day), [at(east, 2025, 12, 9), at(east, 2025, 12, 10)])
        XCTAssertEqual(try steps(on: at(east, 2025, 12, 10)), 8_600)
        XCTAssertEqual(try steps(on: at(east, 2025, 12, 9)), 800)
        XCTAssertEqual(try grandTotal(), 9_400)
        XCTAssertEqual(defaults.string(forKey: DayKeyDefaults.timeZoneIdentifierKey), "America/Bogota")

        var saves = 0
        XCTAssertEqual(store.reconcileDayKeysIfZoneChanged(now: splitNow, calendar: east, save: { _ in saves += 1 }),
                       .sameZone)
        XCTAssertEqual(saves, 0)
        XCTAssertFalse(store.context.hasChanges)
    }

    func testADSTChangeInsideOneZoneNeverReconciles() throws {
        recordZone(dst)
        // A key no reconcile would leave where it is: proof that nothing ran.
        insertRow(at(dst, 2025, 11, 2, 12), 800)
        try store.context.save()
        XCTAssertEqual(store.reconcileDayKeysIfZoneChanged(now: at(dst, 2025, 11, 3, 9), calendar: dst), .sameZone)
        XCTAssertEqual(store.reconcileDayKeysIfZoneChanged(now: at(dst, 2025, 3, 10, 9), calendar: dst), .sameZone)
        XCTAssertEqual(try dailies().map(\.day), [at(dst, 2025, 11, 2, 12)])
        XCTAssertTrue(dayKeyBreadcrumbs().isEmpty)
    }

    func testTwoZonesWithEqualOffsetsReconcileToANoOp() throws {
        recordZone(east)
        insertSample(at(east, 2025, 12, 9, 12), 800)
        insertSample(at(east, 2025, 12, 10, 9), 7_200)
        insertRow(at(east, 2025, 12, 9), 800)
        insertRow(at(east, 2025, 12, 10), 7_200)
        try store.context.save()
        var saves = 0
        XCTAssertEqual(store.reconcileDayKeysIfZoneChanged(now: splitNow, calendar: eastTwin, save: { _ in saves += 1 }),
                       .reconciled(changed: false))
        XCTAssertEqual(saves, 0)
        XCTAssertEqual(try dailies().map(\.steps), [800, 7_200])
        XCTAssertEqual(defaults.string(forKey: DayKeyDefaults.timeZoneIdentifierKey), "America/Lima")
        XCTAssertTrue(dayKeyBreadcrumbs().isEmpty)
    }

    func testAFailedSaveKeepsEveryRowAndLeavesTheZoneUnrecorded() throws {
        recordZone(west)
        try insertWestToEastSplit()
        struct SaveFailed: Error {}
        XCTAssertEqual(store.reconcileDayKeysIfZoneChanged(now: splitNow, calendar: east, save: { _ in throw SaveFailed() }),
                       .failed)
        XCTAssertEqual(try dailies().map(\.day), [at(west, 2025, 12, 9), at(east, 2025, 12, 10), at(west, 2025, 12, 10)])
        XCTAssertEqual(try grandTotal(), 9_400)
        XCTAssertEqual(defaults.string(forKey: DayKeyDefaults.timeZoneIdentifierKey), "America/Regina")
        XCTAssertTrue(dayKeyBreadcrumbs().isEmpty)

        // The next call does the repair.
        XCTAssertEqual(store.reconcileDayKeysIfZoneChanged(now: splitNow, calendar: east), .reconciled(changed: true))
        XCTAssertEqual(try steps(on: at(east, 2025, 12, 10)), 8_600)
    }

    // MARK: The re-key (114c)

    func testRestoredRowsWithNoSamplesAreMovedAndTheirTotalsKept() throws {
        // A wipe-restore re-inserts rollups and no samples.
        recordZone(west)
        insertRow(at(west, 2025, 12, 9), 1_000)
        insertRow(at(west, 2025, 12, 10), 7_200)
        insertRow(at(east, 2025, 12, 10), 1_200)
        try store.context.save()
        XCTAssertEqual(store.reconcileDayKeysIfZoneChanged(now: splitNow, calendar: east), .reconciled(changed: true))
        XCTAssertEqual(try dailies().map(\.day), [at(east, 2025, 12, 9), at(east, 2025, 12, 10)])
        XCTAssertEqual(try steps(on: at(east, 2025, 12, 9)), 1_000)
        XCTAssertEqual(try steps(on: at(east, 2025, 12, 10)), 8_400)
        XCTAssertEqual(try grandTotal(), 9_400)
        XCTAssertEqual(dayKeyBreadcrumbs().map(\.detail), ["zone change rows=3->2 recomputed=0 moved=2 fallback=yes"])
    }

    func testRowsOlderThanRetentionMoveToTheNearestMidnightAndCollisionsSum() throws {
        recordZone(west)
        insertRow(at(west, 2025, 10, 1), 7_200)
        insertRow(at(east, 2025, 10, 1), 1_200)
        insertRow(at(west, 2025, 10, 5), 800)
        try store.context.save()
        XCTAssertEqual(store.reconcileDayKeysIfZoneChanged(now: splitNow, calendar: east), .reconciled(changed: true))
        XCTAssertEqual(try dailies().map(\.day), [at(east, 2025, 10, 1), at(east, 2025, 10, 5)])
        XCTAssertEqual(try dailies().map(\.steps), [8_400, 800])
    }

    // MARK: What reads or edits the rows afterwards

    func testTheSentinelRepairStillFindsAndSubtractsItsRowsAfterAReconcile() async throws {
        recordZone(west)
        // A strap sentinel minute (one minute on the minute grid, 255) in the old zone's morning.
        try insertWestToEastSplit()
        let sentinelStart = at(west, 2025, 12, 10, 10)
        insertSample(sentinelStart, 255)
        let morning = try XCTUnwrap(store.context.fetch(FetchDescriptor<StoredDaily>()).first { $0.day == at(west, 2025, 12, 10) })
        morning.steps += 255
        try store.context.save()

        XCTAssertEqual(store.reconcileDayKeysIfZoneChanged(now: splitNow, calendar: east), .reconciled(changed: true))
        XCTAssertEqual(try steps(on: at(east, 2025, 12, 10)), 8_855)

        useZone(east)
        let repairDefaults = UserDefaults(suiteName: suiteName + ".repair")!
        defer { repairDefaults.removePersistentDomain(forName: suiteName + ".repair") }
        let outcome = await StrapStepSentinelRepair(store: store, health: NoHealth(), defaults: repairDefaults).run()
        XCTAssertEqual(outcome.rowsDeleted, 1)
        XCTAssertEqual(try steps(on: at(east, 2025, 12, 10)), 8_600)
        XCTAssertEqual(try grandTotal(), 9_400)
    }

    func testBodyAgeLoaderStepsPerDayLoseNoRowAfterAReconcile() throws {
        useZone(east)
        try insertWestToEastSplit()
        let from = at(east, 2025, 11, 20)
        // Master: the two rows of the 10th fold onto one key by assignment, so one of them is lost.
        let before = BodyAgeLoader.fetch(container: container, from: from, now: splitNow,
                                         ownership: DeviceOwnershipLog(entries: []), workouts: []).stepsByDay
        XCTAssertNotEqual(before[at(east, 2025, 12, 10)], 8_600)

        store.reconcileDayKeysIfZoneChanged(now: splitNow, calendar: east)
        let after = BodyAgeLoader.fetch(container: container, from: from, now: splitNow,
                                        ownership: DeviceOwnershipLog(entries: []), workouts: []).stepsByDay
        XCTAssertEqual(after[at(east, 2025, 12, 10)], 8_600)
        XCTAssertEqual(after[at(east, 2025, 12, 9)], 800)
        XCTAssertEqual(after.values.reduce(0, +), 9_400)
    }

    // MARK: Body age history (114d)

    private func computedDay(_ date: Date, raw: Double, rhr: Double = 60) -> BodyAgeComputedDay {
        BodyAgeComputedDay(date: date, result: BodyAge.DayResult(rawEstimate: raw, rhr: rhr, pa: 40), sex: .female, age: 40)
    }

    private func entry(_ date: Date, raw: Double, shown: Double) -> BodyAgeHistoryEntry {
        BodyAgeHistoryEntry(date: date, rawEstimate: raw, shown: shown, rhr: 60, pa: 40, sex: .female, age: 40)
    }

    func testAZoneChangeAddsNoSecondBodyAgeEntryForOneDate() throws {
        // Two days computed in UTC-6.
        history.update(with: [computedDay(at(west, 2025, 12, 8), raw: 36), computedDay(at(west, 2025, 12, 9), raw: 38)])
        XCTAssertEqual(history.load().count, 2)
        recordZone(west)

        // The phone is now in UTC-5; the loader's next pass computes the 9th (same inputs) and the 10th.
        store.reconcileDayKeysIfZoneChanged(now: splitNow, calendar: east)
        let merged = history.update(with: [computedDay(at(east, 2025, 12, 9), raw: 38),
                                           computedDay(at(east, 2025, 12, 10), raw: 40)])
        XCTAssertEqual(merged.map(\.date), [at(east, 2025, 12, 8), at(east, 2025, 12, 9), at(east, 2025, 12, 10)])
        // The chain stepped once per date: the 10th from the 9th, the 9th from the 8th.
        XCTAssertEqual(merged[2].shown, BodyAge.smoothed(previous: merged[1].shown, raw: 40, age: 40), accuracy: 1e-9)
        XCTAssertEqual(merged[1].shown, BodyAge.smoothed(previous: merged[0].shown, raw: 38, age: 40), accuracy: 1e-9)
        XCTAssertEqual(dayKeyBreadcrumbs().map(\.detail), ["zone change rows=0->0 recomputed=0 moved=0 fallback=no body-age=2"])
    }

    func testABodyAgeCollisionKeepsTheEntryComputedInTheCurrentZoneAndChainsOnce() throws {
        let entries = [entry(at(east, 2025, 12, 8), raw: 36, shown: 36),
                       entry(at(west, 2025, 12, 9), raw: 50, shown: 37),
                       entry(at(east, 2025, 12, 9), raw: 38, shown: 39),
                       entry(at(east, 2025, 12, 10), raw: 40, shown: 41)]
        let out = BodyAgeHistory.rekeyed(entries, calendar: east)
        XCTAssertEqual(out.map(\.date), [at(east, 2025, 12, 8), at(east, 2025, 12, 9), at(east, 2025, 12, 10)])
        XCTAssertEqual(out[1].rawEstimate, 38, "the entry computed in the current zone stays")
        XCTAssertEqual(out[1].shown, BodyAge.smoothed(previous: 36, raw: 38, age: 40), accuracy: 1e-9)
        XCTAssertEqual(out[2].shown, BodyAge.smoothed(previous: out[1].shown, raw: 40, age: 40), accuracy: 1e-9)

        // Neither computed here: the later key stays (UTC-7's midnight is after UTC-6's).
        let mountain = Self.calendar("America/Phoenix")
        let neither = [entry(at(west, 2025, 12, 9), raw: 50, shown: 50), entry(at(mountain, 2025, 12, 9), raw: 38, shown: 38)]
        let kept = BodyAgeHistory.rekeyed(neither, calendar: east)
        XCTAssertEqual(kept.map(\.date), [at(east, 2025, 12, 9)])
        XCTAssertEqual(kept.first?.rawEstimate, 38)

        // No collision: keys move, values stay.
        let moved = BodyAgeHistory.rekeyed([entry(at(west, 2025, 12, 9), raw: 50, shown: 44)], calendar: east)
        XCTAssertEqual(moved, [entry(at(east, 2025, 12, 9), raw: 50, shown: 44)])
    }

    // MARK: Breadcrumb (114f)

    func testOneBreadcrumbWhenSomethingChangedNoneOtherwiseAndNoStepValue() throws {
        recordZone(west)
        try insertWestToEastSplit()
        store.reconcileDayKeysIfZoneChanged(now: splitNow, calendar: east)
        store.reconcileDayKeysIfZoneChanged(now: splitNow, calendar: east)       // same zone
        store.reconcileDayKeysIfZoneChanged(now: splitNow, calendar: eastTwin)   // equal offset: nothing moves
        let lines = dayKeyBreadcrumbs().map(\.detail)
        XCTAssertEqual(lines, ["zone change rows=3->2 recomputed=2 moved=0 fallback=no"])
        for value in ["800", "1000", "1200", "7200", "8600", "9400"] {
            XCTAssertFalse(lines.joined().contains(value), value)
        }
    }
}

/// Health has nothing to delete (the sentinel row in these fixtures was never mirrored).
@MainActor
private final class NoHealth: StrapStepSentinelHealthDeleting {
    func deleteSentinelStepSample(start: Date, end: Date) async -> Bool { true }
}

/// Decision 114j(3): with no test installing its own, the day-key trigger never reaches the host
/// app's standard defaults or its real body-age history.
@MainActor
final class DayKeyTestHostDefaultsTests: XCTestCase {
    func testTheTestHostStubsTheDayKeyEnvironment() {
        XCTAssertFalse(LocalStore.dayKeyDefaults() === UserDefaults.standard)
        XCTAssertEqual(LocalStore.dayKeyBodyAgeHistory().url, TestHostDefaults.historyURL)
        XCTAssertNotEqual(LocalStore.dayKeyBodyAgeHistory().url, BodyAgeHistoryStore.standard.url)
    }
}
