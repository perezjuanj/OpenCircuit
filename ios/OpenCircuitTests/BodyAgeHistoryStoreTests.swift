import XCTest
import OpenCircuitKit
@testable import OpenCircuit

/// Body age history (#426, decision 105d). SYNTHETIC values on fixed past days.
final class BodyAgeHistoryStoreTests: XCTestCase {

    private let cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()
    private var day0: Date { cal.date(from: DateComponents(year: 2025, month: 1, day: 1))! }
    private func day(_ n: Int) -> Date { cal.date(byAdding: .day, value: n, to: day0)! }

    private func computed(_ n: Int, raw: Double, rhr: Double = 55, pa: Double = 3.75,
                          age: Int = 40, sex: BiologicalSex = .male) -> BodyAgeComputedDay {
        BodyAgeComputedDay(date: day(n), result: .init(rawEstimate: raw, rhr: rhr, pa: pa), sex: sex, age: age)
    }

    private var dir: URL!
    private var store: BodyAgeHistoryStore { BodyAgeHistoryStore(url: dir.appendingPathComponent(BodyAgeHistoryStore.fileName)) }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("body-age-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testTheHistoryKeepsAtMost400EntriesDroppingTheOldest() throws {
        let days = (0..<405).map { computed($0, raw: 40) }
        let merged = BodyAgeHistory.merging([], computed: days)
        XCTAssertEqual(merged.count, 400)
        XCTAssertEqual(merged.first?.date, day(5))
        XCTAssertEqual(merged.last?.date, day(404))
        try store.save(BodyAgeHistory.merging([], computed: days) + [])
        XCTAssertEqual(store.load().count, 400)
        // One more day drops the oldest again.
        let next = BodyAgeHistory.merging(merged, computed: [computed(405, raw: 40)])
        XCTAssertEqual(next.count, 400)
        XCTAssertEqual(next.first?.date, day(6))
    }

    func testTheWriteIsAtomicAndReplacesTheWholeFile() throws {
        try store.save(BodyAgeHistory.merging([], computed: (0..<30).map { computed($0, raw: 40) }))
        try store.save(BodyAgeHistory.merging([], computed: [computed(0, raw: 41)]))
        let loaded = store.load()
        XCTAssertEqual(loaded.count, 1, "the second write replaced the file, not appended to it")
        XCTAssertEqual(loaded.first?.rawEstimate, 41)
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(names, [BodyAgeHistoryStore.fileName], "no temporary file left beside it")
    }

    func testTheBackfillRunsOldestFirstSoTheSmoothingIsSeeded() {
        // Handed newest first: the merge still chains from the oldest day.
        let merged = BodyAgeHistory.merging([], computed: [computed(2, raw: 30), computed(1, raw: 40), computed(0, raw: 50)])
        XCTAssertEqual(merged.map(\.date), [day(0), day(1), day(2)])
        XCTAssertEqual(merged[0].shown, 50, "the first value is the first estimate")
        XCTAssertEqual(merged[1].shown, 50 + 0.12 * (40 - 50), accuracy: 1e-9)
        XCTAssertEqual(merged[2].shown, merged[1].shown + 0.12 * (30 - merged[1].shown), accuracy: 1e-9)
    }

    func testAStoredDayIsNotRecomputedUnlessItsInputsChanged() {
        let stored = BodyAgeHistory.merging([], computed: [computed(0, raw: 40), computed(1, raw: 42)])
        // Same rhr and pa, a different estimate (a later build's maths): kept as stored.
        let same = BodyAgeHistory.merging(stored, computed: [computed(0, raw: 45), computed(1, raw: 47)])
        XCTAssertEqual(same, stored)
        // Day 0's resting HR changed (a late sync): it is recomputed, and day 1's shown value follows it.
        let changed = BodyAgeHistory.merging(stored, computed: [computed(0, raw: 38, rhr: 52)])
        XCTAssertEqual(changed[0].rawEstimate, 38)
        XCTAssertEqual(changed[0].rhr, 52)
        XCTAssertEqual(changed[1].rawEstimate, 42, "day 1's own estimate is kept")
        XCTAssertEqual(changed[1].shown, 38 + 0.12 * (42 - 38), accuracy: 1e-9)
        // A changed activity index recomputes too.
        let paChanged = BodyAgeHistory.merging(stored, computed: [computed(1, raw: 39, pa: 7.5)])
        XCTAssertEqual(paChanged[1].rawEstimate, 39)
        XCTAssertEqual(paChanged[0], stored[0])
    }

    /// Decision 105g: an age change (a birthday, an edit) keeps the smoothing chain: no jump.
    func testAChangedAgeKeepsTheSmoothingSoTheNumberMovesAtMostTwelvePercent() {
        let merged = BodyAgeHistory.merging([], computed: [computed(0, raw: 40), computed(1, raw: 52, age: 50)])
        XCTAssertEqual(merged[1].shown, 40 + 0.12 * (52 - 40), accuracy: 1e-9)
        XCTAssertLessThanOrEqual(abs(merged[1].shown - merged[0].shown), 0.12 * abs(52 - merged[0].shown) + 1e-9)
    }

    /// Decision 105g: a sex change switches the coefficient set, so the smoothing starts again.
    func testAChangedSexStartsTheSmoothingAgain() {
        let merged = BodyAgeHistory.merging([], computed: [computed(0, raw: 40), computed(1, raw: 46, sex: .female)])
        XCTAssertEqual(merged[1].shown, 46)
    }

    func testACorruptFileStartsEmptyWithoutCrashing() throws {
        try Data("{ not json".utf8).write(to: store.url)
        XCTAssertEqual(store.load(), [])
        let merged = store.update(with: [computed(0, raw: 40)])
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(store.load().count, 1, "the next update writes a good file over it")
    }

    func testAMissingFileReadsEmpty() {
        XCTAssertEqual(store.load(), [])
    }
}
