import SwiftData
import XCTest
@testable import OpenCircuit

// The one-time repair of the strap's `ff` "no reading" step minutes stored as 255 real steps
// (StrapStepSentinelRepair): dailies corrected, rows deleted, ring rows untouched, exactly-once,
// and the Health-delete failure path keeps retry state without ever double-subtracting. All
// synthetic fixtures and an isolated UserDefaults suite.

@MainActor
final class StrapStepSentinelRepairTests: XCTestCase {

    private var container: ModelContainer!
    private var store: LocalStore!
    private var defaults: UserDefaults!
    private var suiteName: String!

    /// 2026-09-20T00:40:00Z — divisible by 60, so rows built on it sit on the minute grid.
    private let t0: TimeInterval = 1_789_864_800

    override func setUpWithError() throws {
        container = try ModelContainer(
            for: StoredStepSample.self, StoredDaily.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        store = LocalStore(container.mainContext)
        suiteName = "StrapStepSentinelRepairTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        container = nil
    }

    // MARK: Fixtures

    @MainActor
    private final class FakeDeleter: StrapStepSentinelHealthDeleting {
        var calls: [(start: Date, end: Date)] = []
        var succeeds = true
        func deleteSentinelStepSample(start: Date, end: Date) async -> Bool {
            calls.append((start, end))
            return succeeds
        }
    }

    private func repair(_ deleter: FakeDeleter) -> StrapStepSentinelRepair {
        StrapStepSentinelRepair(store: store, health: deleter, defaults: defaults)
    }

    /// A strap-shaped row: exactly one minute on the minute grid (what `ingestHelioStepMinutes` writes).
    @discardableResult
    private func strapRow(at start: TimeInterval, delta: Int, written: Bool = false) -> StoredStepSample {
        let row = StoredStepSample(start: Date(timeIntervalSince1970: start),
                                   end: Date(timeIntervalSince1970: start + 60),
                                   delta: delta, healthWritten: written)
        store.context.insert(row)
        return row
    }

    /// A ring-shaped row: `addDailySteps` stamps `end` with the arrival `Date()`, so spans aren't
    /// whole minutes on whole-minute starts.
    private func ringRow(start: TimeInterval, end: TimeInterval, delta: Int) {
        store.context.insert(StoredStepSample(start: Date(timeIntervalSince1970: start),
                                              end: Date(timeIntervalSince1970: end),
                                              delta: delta, healthWritten: true))
    }

    private func insertDaily(at t: TimeInterval, steps: Int) {
        store.context.insert(StoredDaily(day: Calendar.current.startOfDay(for: Date(timeIntervalSince1970: t)),
                                         steps: steps))
    }

    private func dailySteps(at t: TimeInterval) throws -> Int? {
        let day = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: t))
        return try store.context.fetch(FetchDescriptor<StoredDaily>(predicate: #Predicate { $0.day == day }))
            .first?.steps
    }

    private func remainingRows() throws -> [(start: Date, delta: Int)] {
        try store.context.fetch(FetchDescriptor<StoredStepSample>(sortBy: [SortDescriptor(\.start)]))
            .map { ($0.start, $0.delta) }
    }

    // MARK: Tests

    func testRepairsDailiesDeletesSentinelRowsAndLeavesTheRestAlone() async throws {
        strapRow(at: t0, delta: 255, written: true)              // mirrored sentinel
        strapRow(at: t0 + 60, delta: 255)                        // not yet mirrored
        strapRow(at: t0 + 120, delta: 255, written: true)        // mirrored sentinel
        strapRow(at: t0 + 180, delta: 97, written: true)         // a real strap minute
        ringRow(start: t0 + 241, end: t0 + 301, delta: 255)      // ring: off-grid start
        ringRow(start: t0 + 300, end: t0 + 1_200, delta: 255)    // ring: 15-minute span
        insertDaily(at: t0, steps: 3 * 255 + 97 + 255 + 255)     // everything above, one local day
        try store.context.save()

        let deleter = FakeDeleter()
        let outcome = await repair(deleter).run()

        XCTAssertEqual(outcome, StrapStepSentinelRepair.Outcome(rowsDeleted: 3, healthDeletesPending: 0))
        // The day lost exactly the three sentinel rows.
        XCTAssertEqual(try dailySteps(at: t0), 97 + 255 + 255)
        // Only the sentinel strap rows were deleted; the real strap minute and both ring rows stay.
        XCTAssertEqual(try remainingRows().map(\.delta), [97, 255, 255])
        // Health deletes: ONLY the mirrored rows, each by its exact minute.
        XCTAssertEqual(deleter.calls.map(\.start), [Date(timeIntervalSince1970: t0),
                                                    Date(timeIntervalSince1970: t0 + 120)])
        XCTAssertEqual(deleter.calls.map { $0.end.timeIntervalSince($0.start) }, [60, 60])
        XCTAssertTrue(defaults.bool(forKey: StrapStepSentinelRepairDefaults.doneKey))
        XCTAssertNil(defaults.array(forKey: StrapStepSentinelRepairDefaults.pendingHealthKey))
    }

    func testSecondRunIsANoOp() async throws {
        strapRow(at: t0, delta: 255, written: true)
        insertDaily(at: t0, steps: 255)
        try store.context.save()

        let deleter = FakeDeleter()
        _ = await repair(deleter).run()
        XCTAssertEqual(try dailySteps(at: t0), 0)
        XCTAssertEqual(deleter.calls.count, 1)

        // A 255-shaped row appearing AFTER the repair can only be legitimate data (the fixed
        // mapping caps strap minutes at 254), so the latched flag must leave it alone.
        strapRow(at: t0 + 600, delta: 255, written: true)
        insertDaily(at: t0 + 90_000, steps: 10)   // another day, untouched either way
        try store.context.save()

        let outcome = await repair(deleter).run()
        XCTAssertEqual(outcome, StrapStepSentinelRepair.Outcome(rowsDeleted: 0, healthDeletesPending: 0))
        XCTAssertEqual(deleter.calls.count, 1, "the second run must not delete anything else")
        XCTAssertEqual(try remainingRows().count, 1)
        XCTAssertEqual(try dailySteps(at: t0), 0, "no double subtraction")
    }

    func testHealthDeleteFailureKeepsRetryStateAndNeverDoubleSubtracts() async throws {
        strapRow(at: t0, delta: 255, written: true)
        strapRow(at: t0 + 60, delta: 255, written: true)
        insertDaily(at: t0, steps: 510)
        try store.context.save()

        let failing = FakeDeleter()
        failing.succeeds = false
        let first = await repair(failing).run()

        // Local repair landed regardless of Health…
        XCTAssertEqual(first.rowsDeleted, 2)
        XCTAssertEqual(try dailySteps(at: t0), 0)
        XCTAssertEqual(try remainingRows().count, 0)
        XCTAssertTrue(defaults.bool(forKey: StrapStepSentinelRepairDefaults.doneKey))
        // …the first failure stops the drain (no query storm), and BOTH minutes stay owed.
        XCTAssertEqual(failing.calls.count, 1)
        XCTAssertEqual(first.healthDeletesPending, 2)
        XCTAssertEqual(defaults.array(forKey: StrapStepSentinelRepairDefaults.pendingHealthKey) as? [TimeInterval],
                       [t0, t0 + 60])

        // Next launch, Health is back: the drain finishes and clears its state. The store and the
        // day are NOT touched again.
        let working = FakeDeleter()
        let second = await repair(working).run()
        XCTAssertEqual(second, StrapStepSentinelRepair.Outcome(rowsDeleted: 0, healthDeletesPending: 0))
        XCTAssertEqual(working.calls.map(\.start), [Date(timeIntervalSince1970: t0),
                                                    Date(timeIntervalSince1970: t0 + 60)])
        XCTAssertNil(defaults.array(forKey: StrapStepSentinelRepairDefaults.pendingHealthKey))
        XCTAssertEqual(try dailySteps(at: t0), 0, "retrying the Health delete must not subtract again")
    }

    func testDailyIsFlooredAtZero() async throws {
        // A day whose total already drifted below the sentinel sum (edited, or partially re-synced):
        // the subtraction floors at 0 rather than going negative.
        strapRow(at: t0, delta: 255)
        insertDaily(at: t0, steps: 200)
        try store.context.save()

        _ = await repair(FakeDeleter()).run()
        XCTAssertEqual(try dailySteps(at: t0), 0)
    }

    func testSentinelRowWithNoDailyRowJustDeletes() async throws {
        strapRow(at: t0, delta: 255)
        try store.context.save()

        let outcome = await repair(FakeDeleter()).run()
        XCTAssertEqual(outcome.rowsDeleted, 1)
        XCTAssertEqual(try remainingRows().count, 0)
        XCTAssertNil(try dailySteps(at: t0))
    }

    func testCleanStoreJustLatchesTheFlag() async throws {
        let deleter = FakeDeleter()
        let outcome = await repair(deleter).run()
        XCTAssertEqual(outcome, StrapStepSentinelRepair.Outcome(rowsDeleted: 0, healthDeletesPending: 0))
        XCTAssertTrue(defaults.bool(forKey: StrapStepSentinelRepairDefaults.doneKey))
        XCTAssertTrue(deleter.calls.isEmpty)
    }
}
